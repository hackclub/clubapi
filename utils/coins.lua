local db = require("utils/db")

local coins = {}

coins.MAX_AMOUNT = 10000
coins.MAX_REASON_LENGTH = 500
coins.MAX_EXTERNAL_ID_LENGTH = 120
coins.MAX_PROGRAM_NAME_LENGTH = 80
coins.MAX_PROGRAM_FIELD_LENGTH = 100

local ENTRY_COLUMNS = "e.id, e.platform_entry_id, e.kind, e.external_id, e.club_id, e.club_name, e.amount, e.reason, " ..
    "e.created_at, e.paid_at, e.paid_by, e.paid_note, e.key_id"

local PROGRAM_SELECT = "SELECT p.id, p.slug, p.name, p.hcb_org, p.poc, p.approved_on::text AS approved_on, " ..
    "p.manager_admin_id, m.name AS manager_name, p.archived_at, p.created_at, p.synced_after, " ..
    "k.id AS key_id, left(k.key, 6) AS key_prefix, k.rotated_at AS key_rotated_at, " ..
    "coalesce(t.awarded, 0) AS awarded, coalesce(t.revoked, 0) AS revoked, coalesce(t.net, 0) AS net, " ..
    "coalesce(t.paid, 0) AS paid, coalesce(t.owed, 0) AS owed, coalesce(t.owed_rows, 0) AS owed_rows, " ..
    "t.last_activity " ..
    "FROM coin_programs p " ..
    "LEFT JOIN admins m ON m.id = p.manager_admin_id " ..
    "LEFT JOIN api_keys k ON k.program_id = p.id " ..
    "LEFT JOIN (SELECT program_id, " ..
    "sum(amount) FILTER (WHERE amount > 0)::bigint AS awarded, " ..
    "(-sum(amount) FILTER (WHERE amount < 0))::bigint AS revoked, " ..
    "sum(amount)::bigint AS net, " ..
    "sum(amount) FILTER (WHERE paid_at IS NOT NULL)::bigint AS paid, " ..
    "sum(amount) FILTER (WHERE paid_at IS NULL)::bigint AS owed, " ..
    "count(*) FILTER (WHERE paid_at IS NULL) AS owed_rows, " ..
    "max(created_at) AS last_activity " ..
    "FROM coin_entries GROUP BY program_id) t ON t.program_id = p.id "

local function validId(id)
    local text = tostring(id or "")
    if text:match("^%d+$") then
        return text
    end
    return nil
end

local function trim(value)
    if type(value) ~= "string" then
        return nil
    end
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function boundedText(value, maxLength, required, allowLineBreaks)
    local text = trim(value)
    if text == nil or text == "" then
        if required then
            return nil, false
        end
        return "", true
    end
    local stripped = allowLineBreaks and text:gsub("[\r\n\t]", "") or text
    if #text > maxLength or stripped:find("[%c]") then
        return nil, false
    end
    return text, true
end

local function validClubId(value)
    return value:match("^rec%w+$") ~= nil and #value == 17
        or value:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

local function query(sql, params)
    local conn = db.get()
    if not conn then
        return nil
    end
    local ok, rows = pcall(function()
        return conn:query_all(sql, params)
    end)
    if not ok then
        print({ error = "coins_query_failed", message = tostring(rows) })
        return nil
    end
    return rows or {}
end

local function queryOne(sql, params)
    local rows = query(sql, params)
    if not rows then
        return nil
    end
    return rows[1]
end

function coins.validSlug(slug)
    return type(slug) == "string" and slug:match("^[a-z0-9][a-z0-9%-]+$") ~= nil and #slug >= 2 and #slug <= 40
end

function coins.validDate(value)
    return type(value) == "string" and value:match("^%d%d%d%d%-%d%d%-%d%d$") ~= nil
end

function coins.programFields(body, requireSlug)
    local fields = {}
    local ok
    fields.name, ok = boundedText(body.name, coins.MAX_PROGRAM_NAME_LENGTH, true)
    if not ok then
        return nil, "Name is required (at most " .. coins.MAX_PROGRAM_NAME_LENGTH .. " characters)"
    end
    fields.poc, ok = boundedText(body.poc, coins.MAX_PROGRAM_FIELD_LENGTH, true)
    if not ok then
        return nil, "The approving HQ POC is required (at most " .. coins.MAX_PROGRAM_FIELD_LENGTH .. " characters)"
    end
    fields.hcb_org, ok = boundedText(body.hcb_org, coins.MAX_PROGRAM_FIELD_LENGTH, false)
    if not ok then
        return nil, "The HCB org can be at most " .. coins.MAX_PROGRAM_FIELD_LENGTH .. " characters"
    end
    local approved = trim(body.approved_on) or ""
    if approved ~= "" and not coins.validDate(approved) then
        return nil, "The approval date must look like 2026-12-12"
    end
    fields.approved_on = approved
    local manager = body.manager_id
    if manager ~= nil and manager ~= "" and not validId(manager) then
        return nil, "Pick the manager from the People list"
    end
    fields.manager_id = validId(manager) or ""
    if requireSlug then
        local slug = trim(body.slug)
        if not coins.validSlug(slug) then
            return nil, "The slug must be 2 to 40 lowercase letters, digits or dashes, starting with a letter or digit"
        end
        fields.slug = slug
    end
    return fields
end

function coins.listPrograms()
    return query(PROGRAM_SELECT .. "ORDER BY p.archived_at IS NOT NULL, coalesce(t.owed, 0) DESC, p.name", {})
end

function coins.getProgram(id)
    local programId = validId(id)
    if not programId then
        return nil
    end
    return queryOne(PROGRAM_SELECT .. "WHERE p.id = $1::bigint", { programId })
end

function coins.programById(id)
    local programId = validId(id)
    if not programId then
        return nil
    end
    return queryOne("SELECT id, slug, name, archived_at FROM coin_programs WHERE id = $1::bigint", { programId })
end

function coins.createProgram(fields, createdById)
    local conn = db.get()
    if not conn then
        return nil, "no_database_connection"
    end
    local ok, row = pcall(function()
        return conn:query_one(
            "INSERT INTO coin_programs (slug, name, hcb_org, poc, approved_on, manager_admin_id, created_by_admin_id) " ..
            "VALUES ($1, $2, NULLIF($3, ''), $4, NULLIF($5, '')::date, NULLIF($6, '')::bigint, NULLIF($7, '')::bigint) " ..
            "ON CONFLICT (slug) DO NOTHING RETURNING id, slug, name",
            {
                fields.slug, fields.name, fields.hcb_org, fields.poc, fields.approved_on, fields.manager_id,
                validId(createdById) or "",
            }
        )
    end)
    if not ok then
        print({ error = "coins_program_create_failed", message = tostring(row) })
        return nil, "insert_failed"
    end
    if type(row) ~= "table" or row.id == nil then
        return nil, "slug_taken"
    end
    return row
end

function coins.updateProgram(id, fields)
    local programId = validId(id)
    if not programId then
        return nil
    end
    return queryOne(
        "UPDATE coin_programs SET name = $2, hcb_org = NULLIF($3, ''), poc = $4, " ..
        "approved_on = NULLIF($5, '')::date, manager_admin_id = NULLIF($6, '')::bigint " ..
        "WHERE id = $1::bigint RETURNING id, slug, name, manager_admin_id",
        { programId, fields.name, fields.hcb_org, fields.poc, fields.approved_on, fields.manager_id }
    )
end

function coins.archiveProgram(id)
    local programId = validId(id)
    if not programId then
        return nil
    end
    return queryOne(
        "UPDATE coin_programs SET archived_at = now() WHERE id = $1::bigint AND archived_at IS NULL RETURNING id, slug, name",
        { programId }
    )
end

function coins.recordEntry(entry)
    return queryOne(
        "INSERT INTO coin_entries AS e (platform_entry_id, program_id, key_id, kind, club_id, club_platform_id, club_name, " ..
        "amount, reason, external_id, created_at) " ..
        "VALUES ($1::bigint, $2::bigint, NULLIF($3, '')::bigint, $4, NULLIF($5, ''), NULLIF($6, ''), NULLIF($7, ''), " ..
        "$8::int, NULLIF($9, ''), $10, coalesce(NULLIF($11, '')::timestamptz, now())) " ..
        "ON CONFLICT (platform_entry_id) DO UPDATE SET key_id = coalesce(e.key_id, EXCLUDED.key_id) " ..
        "RETURNING " .. ENTRY_COLUMNS,
        {
            tostring(entry.platform_entry_id),
            tostring(entry.program_id),
            validId(entry.key_id) or "",
            entry.kind,
            entry.club_id or "",
            entry.club_platform_id or "",
            entry.club_name or "",
            string.format("%d", entry.amount),
            entry.reason or "",
            entry.external_id,
            entry.created_at or "",
        }
    )
end

local function entryFilter(programId, filter)
    local status = filter.status
    if status ~= "owed" and status ~= "paid" then
        status = ""
    end
    local club = trim(filter.club) or ""
    local from = coins.validDate(filter.from) and filter.from or ""
    local to = coins.validDate(filter.to) and filter.to or ""
    return "WHERE e.program_id = $1::bigint " ..
        "AND ($2 = '' OR ($2 = 'owed' AND e.paid_at IS NULL) OR ($2 = 'paid' AND e.paid_at IS NOT NULL)) " ..
        "AND ($3 = '' OR e.club_id = $3 OR e.club_platform_id = $3 OR lower(e.club_name) = lower($3)) " ..
        "AND (NULLIF($4, '') IS NULL OR e.created_at >= $4::date) " ..
        "AND (NULLIF($5, '') IS NULL OR e.created_at < $5::date + 1) ",
        { programId, status, club, from, to }
end

function coins.listEntries(programId, filter, limit)
    local id = validId(programId)
    if not id then
        return nil
    end
    filter = filter or {}
    local where, params = entryFilter(id, filter)
    table.insert(params, validId(filter.before) or "")
    table.insert(params, string.format("%d", limit))
    return query(
        "SELECT " .. ENTRY_COLUMNS .. " FROM coin_entries e " .. where ..
        "AND (NULLIF($6, '') IS NULL OR e.id < $6::bigint) ORDER BY e.id DESC LIMIT $7::int",
        params
    )
end

function coins.markPaid(programId, entryIds, allOwed, email, note)
    local id = validId(programId)
    if not id then
        return nil
    end
    local ids = {}
    for _, entryId in ipairs(entryIds or {}) do
        local valid = validId(entryId)
        if valid then
            table.insert(ids, valid)
        end
    end
    if not allOwed and #ids == 0 then
        return { count = 0, coins = 0 }
    end
    local rows = query(
        "UPDATE coin_entries SET paid_at = now(), paid_by = $2, paid_note = NULLIF($3, '') " ..
        "WHERE program_id = $1::bigint AND paid_at IS NULL " ..
        "AND ($4 = 'all' OR id = ANY(string_to_array(NULLIF($5, ''), ',')::bigint[])) " ..
        "RETURNING id, amount",
        { id, email or "", note or "", allOwed and "all" or "", table.concat(ids, ",") }
    )
    if not rows then
        return nil
    end
    local total = 0
    for _, row in ipairs(rows) do
        total = total + (tonumber(row.amount) or 0)
    end
    return { count = #rows, coins = total }
end

function coins.markOwed(programId, entryIds)
    local id = validId(programId)
    if not id then
        return nil
    end
    local ids = {}
    for _, entryId in ipairs(entryIds or {}) do
        local valid = validId(entryId)
        if valid then
            table.insert(ids, valid)
        end
    end
    if #ids == 0 then
        return { count = 0, coins = 0 }
    end
    local rows = query(
        "UPDATE coin_entries SET paid_at = NULL, paid_by = NULL, paid_note = NULL " ..
        "WHERE program_id = $1::bigint AND paid_at IS NOT NULL AND id = ANY(string_to_array($2, ',')::bigint[]) " ..
        "RETURNING id, amount",
        { id, table.concat(ids, ",") }
    )
    if not rows then
        return nil
    end
    local total = 0
    for _, row in ipairs(rows) do
        total = total + (tonumber(row.amount) or 0)
    end
    return { count = #rows, coins = total }
end

local function csvField(value)
    if value == nil then
        return ""
    end
    local text = tostring(value)
    if text:find("^[=+%-@\t\r]") then
        text = "'" .. text
    end
    if text:find('[",\r\n]') then
        text = '"' .. text:gsub('"', '""') .. '"'
    end
    return text
end

function coins.entriesCsv(programId, filter)
    local rows = coins.listEntries(programId, filter, 50000)
    if not rows then
        return nil
    end
    local lines = { "date,club,club_id,type,coins,reason,external_id,status,paid_at,paid_by,paid_note" }
    for _, row in ipairs(rows) do
        table.insert(lines, table.concat({
            csvField(row.created_at),
            csvField(row.club_name),
            csvField(row.club_id),
            csvField(row.kind),
            csvField(row.amount),
            csvField(row.reason),
            csvField(row.external_id),
            csvField(row.paid_at and "paid" or "owed"),
            csvField(row.paid_at),
            csvField(row.paid_by),
            csvField(row.paid_note),
        }, ","))
    end
    return table.concat(lines, "\r\n") .. "\r\n"
end

function coins.programsToSync()
    return query("SELECT id, slug, name, synced_after FROM coin_programs ORDER BY id", {})
end

function coins.setSyncedAfter(programId, after)
    local id = validId(programId)
    local cursor = validId(after)
    if not id or not cursor then
        return nil
    end
    return queryOne(
        "UPDATE coin_programs SET synced_after = greatest(synced_after, $2::bigint) WHERE id = $1::bigint RETURNING synced_after",
        { id, cursor }
    )
end

function coins.validAward(input)
    local amount = tonumber(input.amount)
    if not amount or amount ~= math.floor(amount) or amount < 1 or amount > coins.MAX_AMOUNT then
        return nil, "amount must be a whole number from 1 to " .. coins.MAX_AMOUNT
    end
    local club = trim(input.club)
    local clubId = trim(input.club_id)
    if club == "" then
        club = nil
    end
    if clubId == "" then
        clubId = nil
    end
    if (club == nil) == (clubId == nil) then
        return nil, "Send exactly one of club (the club's name) or club_id"
    end
    if club and (#club > 200 or club:find("[%c]")) then
        return nil, "club is too long"
    end
    if clubId and not validClubId(clubId) then
        return nil, "club_id must be an Airtable record ID (rec followed by 14 letters or digits) or a club UUID"
    end
    local reason, reasonOk = boundedText(input.reason, coins.MAX_REASON_LENGTH, true, true)
    if not reasonOk then
        return nil, "reason is required (at most " .. coins.MAX_REASON_LENGTH .. " characters)"
    end
    local externalId, externalOk = boundedText(input.external_id, coins.MAX_EXTERNAL_ID_LENGTH, true)
    if not externalOk then
        return nil, "external_id is required (at most " .. coins.MAX_EXTERNAL_ID_LENGTH .. " characters, no control characters)"
    end
    local dryRun = input.dry_run == true or input.dry_run == "true" or input.dry_run == "1"
    return {
        club = club,
        club_id = clubId,
        amount = amount,
        reason = reason,
        external_id = externalId,
        dry_run = dryRun,
    }
end

function coins.stripProgramPrefix(reason, programName)
    if type(reason) ~= "string" or type(programName) ~= "string" then
        return reason
    end
    local prefix = programName .. ": "
    if reason:sub(1, #prefix) == prefix then
        return reason:sub(#prefix + 1)
    end
    return reason
end

function coins.publicEntry(row)
    return {
        id = row.id,
        type = row.kind,
        external_id = row.external_id,
        club = { id = row.club_id or row.club_platform_id, name = row.club_name },
        amount = tonumber(row.amount),
        reason = row.reason,
        created_at = row.created_at,
    }
end

return coins
