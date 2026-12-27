local driver = require("database")
local tasks = require("utils")

local db = {}

local POOL_SIZE = math.max(1, math.floor(tonumber(os.getenv("DATABASE_POOL_SIZE")) or 5))
local BUSY_RETRY_MS = 5
local BUSY_TIMEOUT_MS = 10000
local STALE_CLAIM_SECONDS = 5
local REFILL_INTERVAL_SECONDS = 5
local UNREACHABLE_SECONDS = 5
local UNREACHABLE_ERRORS = {
    "PoolTimedOut",
    "PoolClosed",
    "error communicating with database",
    "error connecting",
    "Connection refused",
    "connection refused",
}

local slots = {}
local nextSlot = 0
local filling = false
local lastFillAt = nil
local unreachableUntil = nil

local ROLE_CHECK = "CONSTRAINT admins_role_check CHECK (role IN ('superadmin', 'admin', 'keyholder'))"

local MIGRATIONS = {
    "CREATE TABLE IF NOT EXISTS api_keys (key text PRIMARY KEY, name text, perms text NOT NULL)",
    "ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS id bigserial",
    "CREATE UNIQUE INDEX IF NOT EXISTS api_keys_id_idx ON api_keys (id)",
    "ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS created_at timestamptz",
    "ALTER TABLE api_keys ALTER COLUMN created_at SET DEFAULT now()",
    "ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS rotated_at timestamptz",
    "CREATE TABLE IF NOT EXISTS api_requests (" ..
        "id bigserial PRIMARY KEY, " ..
        "key_id bigint, " ..
        "key_name text, " ..
        "auth_state text NOT NULL, " ..
        "method text NOT NULL, " ..
        "path text NOT NULL, " ..
        "query text, " ..
        "status integer NOT NULL, " ..
        "duration_ms integer, " ..
        "ip text, " ..
        "created_at timestamptz NOT NULL DEFAULT now())",
    "CREATE INDEX IF NOT EXISTS api_requests_created_at_idx ON api_requests (created_at)",
    "CREATE INDEX IF NOT EXISTS api_requests_key_id_idx ON api_requests (key_id, id)",
    "CREATE TABLE IF NOT EXISTS admin_sessions (" ..
        "token_hash text PRIMARY KEY, " ..
        "email text NOT NULL, " ..
        "created_at timestamptz NOT NULL DEFAULT now(), " ..
        "expires_at timestamptz NOT NULL)",
    "CREATE TABLE IF NOT EXISTS admins (" ..
        "id bigserial PRIMARY KEY, " ..
        "name text NOT NULL, " ..
        "is_superadmin boolean NOT NULL DEFAULT false, " ..
        "role text NOT NULL DEFAULT 'admin' " .. ROLE_CHECK .. ", " ..
        "created_at timestamptz NOT NULL DEFAULT now())",
    "CREATE TABLE IF NOT EXISTS admin_emails (" ..
        "email text PRIMARY KEY, " ..
        "admin_id bigint NOT NULL REFERENCES admins (id) ON DELETE CASCADE, " ..
        "created_at timestamptz NOT NULL DEFAULT now())",
    "CREATE INDEX IF NOT EXISTS admin_emails_admin_id_idx ON admin_emails (admin_id)",
    "ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS owner_admin_id bigint REFERENCES admins (id) ON DELETE SET NULL",
    "ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS created_by_admin_id bigint REFERENCES admins (id) ON DELETE SET NULL",
    "ALTER TABLE admin_sessions ADD COLUMN IF NOT EXISTS impersonate_admin_id bigint REFERENCES admins (id) ON DELETE SET NULL",
    "CREATE TABLE IF NOT EXISTS admin_audit (" ..
        "id bigserial PRIMARY KEY, " ..
        "actor_email text NOT NULL, " ..
        "action text NOT NULL, " ..
        "key_id bigint, " ..
        "key_name text, " ..
        "detail text, " ..
        "created_at timestamptz NOT NULL DEFAULT now())",
    -- Roles replace the old admins.is_superadmin boolean. Existing non-superadmins become admins,
    -- which keeps what they can do unchanged. is_superadmin stays in sync for one more release so the
    -- previous version still works during a rollout or a rollback; drop it in a later release.
    "ALTER TABLE admins ADD COLUMN IF NOT EXISTS is_superadmin boolean NOT NULL DEFAULT false",
    "ALTER TABLE admins ADD COLUMN IF NOT EXISTS role text",
    "UPDATE admins SET role = CASE WHEN is_superadmin THEN 'superadmin' ELSE 'admin' END WHERE role IS NULL",
    "ALTER TABLE admins ALTER COLUMN role SET DEFAULT 'admin'",
    "ALTER TABLE admins ALTER COLUMN role SET NOT NULL",
    "ALTER TABLE admins DROP CONSTRAINT IF EXISTS admins_role_check",
    "ALTER TABLE admins ADD " .. ROLE_CHECK,
    "DROP INDEX IF EXISTS admins_single_superadmin_role_idx",
    "UPDATE admins SET is_superadmin = (role = 'superadmin') WHERE is_superadmin IS DISTINCT FROM (role = 'superadmin')",
    "DROP INDEX IF EXISTS admins_single_superadmin_idx",
    "CREATE TABLE IF NOT EXISTS coin_programs (" ..
        "id bigserial PRIMARY KEY, " ..
        "slug text NOT NULL UNIQUE, " ..
        "name text NOT NULL, " ..
        "hcb_org text, " ..
        "poc text NOT NULL, " ..
        "approved_on date, " ..
        "manager_admin_id bigint REFERENCES admins (id) ON DELETE SET NULL, " ..
        "created_by_admin_id bigint REFERENCES admins (id) ON DELETE SET NULL, " ..
        "synced_after bigint NOT NULL DEFAULT 0, " ..
        "archived_at timestamptz, " ..
        "created_at timestamptz NOT NULL DEFAULT now())",
    "ALTER TABLE api_keys ADD COLUMN IF NOT EXISTS program_id bigint REFERENCES coin_programs (id) ON DELETE SET NULL",
    "CREATE UNIQUE INDEX IF NOT EXISTS api_keys_program_idx ON api_keys (program_id) WHERE program_id IS NOT NULL",
    "CREATE TABLE IF NOT EXISTS coin_entries (" ..
        "id bigserial PRIMARY KEY, " ..
        "platform_entry_id bigint NOT NULL UNIQUE, " ..
        "program_id bigint NOT NULL REFERENCES coin_programs (id) ON DELETE RESTRICT, " ..
        "key_id bigint, " ..
        "kind text NOT NULL CHECK (kind IN ('award', 'revoke')), " ..
        "club_id text, " ..
        "club_platform_id text, " ..
        "club_name text, " ..
        "amount integer NOT NULL, " ..
        "reason text, " ..
        "external_id text NOT NULL, " ..
        "created_at timestamptz NOT NULL, " ..
        "recorded_at timestamptz NOT NULL DEFAULT now(), " ..
        "paid_at timestamptz, " ..
        "paid_by text, " ..
        "paid_note text)",
    "CREATE INDEX IF NOT EXISTS coin_entries_program_idx ON coin_entries (program_id, id)",
}

function db.open(options)
    local connStr = os.getenv("DATABASE_URL")
    if not connStr or connStr == "" then
        print({ error = "missing_database_url", message = "DATABASE_URL not set in environment or .env file" })
        return nil
    end

    local ok, connection = pcall(driver.new, "postgres", connStr, options)
    if not ok or not connection then
        print({ error = "database_connection_failed", message = connection })
        return nil
    end
    return connection
end

local function isBusy(err)
    return tostring(err):find("error borrowing userdata", 1, true) ~= nil
end

local function isUnreachable(err)
    local text = tostring(err)
    for _, pattern in ipairs(UNREACHABLE_ERRORS) do
        if text:find(pattern, 1, true) then
            return true
        end
    end
    return false
end

local function pause(ms)
    tasks.spawn_timeout(function() end, ms):await()
end

local function fill()
    filling = true
    lastFillAt = os.time()
    local ok, err = pcall(function()
        while #slots < POOL_SIZE do
            local handle = db.open({ max_connections = 1 })
            if not handle then
                break
            end
            if #slots < POOL_SIZE then
                slots[#slots + 1] = { handle = handle, claimedAt = nil }
            else
                pcall(handle.close, handle)
            end
        end
    end)
    filling = false
    if not ok then
        print({ error = "database_pool_fill_failed", message = tostring(err) })
    end
end

local function shouldFill()
    if filling or #slots >= POOL_SIZE then
        return false
    end
    return lastFillAt == nil or os.time() - lastFillAt >= REFILL_INTERVAL_SECONDS
end

local function claim()
    local now = os.time()
    local count = #slots
    for _ = 1, count do
        nextSlot = nextSlot % count + 1
        local slot = slots[nextSlot]
        if not slot.claimedAt or now - slot.claimedAt >= STALE_CLAIM_SECONDS then
            slot.claimedAt = now
            return slot
        end
    end
    return nil
end

local function run(method, sql, params)
    local waited = 0
    while true do
        local slot = claim()
        if slot then
            local ok, result = pcall(slot.handle[method], slot.handle, sql, params)
            if ok then
                slot.claimedAt = nil
                return result
            end
            if not isBusy(result) then
                slot.claimedAt = nil
                if isUnreachable(result) then
                    unreachableUntil = os.time() + UNREACHABLE_SECONDS
                end
                error(result, 0)
            end
        else
            if waited >= BUSY_TIMEOUT_MS then
                error("timed out waiting for a free database connection", 0)
            end
            pause(BUSY_RETRY_MS)
            waited = waited + BUSY_RETRY_MS
        end
    end
end

local pooled = {}

function pooled:execute(sql, params)
    return run("execute", sql, params)
end

function pooled:query_one(sql, params)
    return run("query_one", sql, params)
end

function pooled:query_all(sql, params)
    return run("query_all", sql, params)
end

function db.get()
    if unreachableUntil and os.time() < unreachableUntil then
        return nil
    end
    if shouldFill() then
        fill()
    end
    if #slots == 0 then
        return nil
    end
    return pooled
end

function db.migrate()
    local connection = db.get()
    if not connection then
        return false
    end

    for _, statement in ipairs(MIGRATIONS) do
        local ok, err = pcall(function()
            connection:execute(statement, {})
        end)
        if not ok then
            print({ error = "migration_failed", statement = statement, message = tostring(err) })
            return false
        end
    end

    return true
end

return db
