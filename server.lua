local server = require("http").server.new()
local _, astraTasks = pcall(require, "utils")
local fs = require("fs")
local clock = require("datetime")
local airtable = require("utils/airtable")
local url = require("utils/urlparams")
local auth = require("utils/auth")
local log = require("utils/logging")
local db = require("utils/db")
local admin = require("utils/admin")
local requestlog = require("utils/requestlog")
local platform = require("utils/platform")
local coins = require("utils/coins")
local integration = require("utils/integration")


local NOT_IMPLEMENTED = {
    error = "Not yet implemented — the Airtable field(s) this endpoint relied on were removed in a base migration and no replacement has been wired up yet"
}

local function notImplemented(res)
    res:set_status_code(501)
    return NOT_IMPLEMENTED
end

-- Distinguishes "no key sent" (legitimate anonymous access) from "a key was sent but it doesn't
-- validate" (should be a hard 401, not a silent downgrade to the public response shape).
local function keyProvided(req)
    local h = req:headers().authorization
    return h ~= nil and h ~= ""
end

local function lookupFailed(res, message)
    res:set_status_code(502)
    return {error = message}
end

local function unauthorized(res)
    res:set_status_code(401)
    return {error = "Unauthorized"}
end

local CLUBS_REFRESH_INTERVAL_MS = 60 * 1000
local CLUBS_MAX_STALENESS_SECONDS = 5 * 60
local PROFILE_CACHE_SECONDS = 60
local clubsSnapshot = { records = nil, byName = nil, byId = nil, refreshedAt = 0, refreshing = false }
local platformSnapshot = { map = nil, byName = nil, refreshedAt = 0, refreshing = false }
local profileCache = {}

local function lowerTrim(value)
    if type(value) ~= "string" then
        return nil
    end
    return value:gsub("^%s+", ""):gsub("%s+$", ""):lower()
end

local function isDormant(record)
    return lowerTrim(record.fields.status) == "dormant"
end

local function httpUrl(value)
    if type(value) == "string" and value:lower():match("^https?://") then
        return value
    end
    return nil
end

local function fetchClubs()
    local records = airtable.list_all_records("Clubs", nil, {}).records
    local byName = {}
    local byId = {}
    for _, club in ipairs(records) do
        local name = lowerTrim(club.fields.club_name)
        if name and not byName[name] then
            byName[name] = club
        end
        byId[club.id] = club
    end
    return records, byName, byId
end

local function loadClubsSnapshot()
    local ok, records, byName, byId = pcall(fetchClubs)
    if ok then
        clubsSnapshot.records = records
        clubsSnapshot.byName = byName
        clubsSnapshot.byId = byId
        clubsSnapshot.refreshedAt = os.time()
    else
        print({ error = "clubs_snapshot_refresh_failed", message = airtable.isFailure(records) and "airtable_request_failed" or tostring(records) })
    end
end

local function loadPlatformSnapshot()
    local ok, map, err = pcall(platform.mapPins)
    if ok and map then
        local byName = {}
        for _, pin in ipairs(map.pins) do
            local name = lowerTrim(pin.name)
            if name and not byName[name] then
                byName[name] = pin
            end
        end
        platformSnapshot.map = map
        platformSnapshot.byName = byName
        platformSnapshot.refreshedAt = os.time()
    else
        print({ error = "platform_map_refresh_failed", message = ok and err or tostring(map) })
    end
end

local function refreshClubsSnapshot()
    if not clubsSnapshot.refreshing then
        clubsSnapshot.refreshing = true
        loadClubsSnapshot()
        clubsSnapshot.refreshing = false
    end
    if not platformSnapshot.refreshing then
        platformSnapshot.refreshing = true
        loadPlatformSnapshot()
        platformSnapshot.refreshing = false
    end
end

local function currentClubs()
    if not clubsSnapshot.records then
        loadClubsSnapshot()
    elseif os.time() - clubsSnapshot.refreshedAt > CLUBS_MAX_STALENESS_SECONDS then
        loadClubsSnapshot()
    end
    if os.time() - clubsSnapshot.refreshedAt > CLUBS_MAX_STALENESS_SECONDS then
        return nil
    end
    return clubsSnapshot
end

local function currentPlatformMap()
    if not platformSnapshot.map or os.time() - platformSnapshot.refreshedAt > CLUBS_MAX_STALENESS_SECONDS then
        loadPlatformSnapshot()
    end
    if os.time() - platformSnapshot.refreshedAt > CLUBS_MAX_STALENESS_SECONDS then
        return nil
    end
    return platformSnapshot
end

local function publicProfile(handle)
    local now = os.time()
    local cached = profileCache[handle]
    if cached and now < cached.expiresAt then
        return cached.profile
    end
    local profile, err = platform.clubProfile(handle)
    if not profile and err ~= "not_public" and err ~= "not_found" then
        return nil, err
    end
    profileCache[handle] = { profile = profile, expiresAt = now + PROFILE_CACHE_SECONDS }
    return profile
end

local function clubByName(name)
    local key = lowerTrim(name)
    if not key then
        return nil
    end
    local snapshot = currentClubs()
    if snapshot then
        return snapshot.byName[key]
    end
    return airtable.list_records("Clubs", nil, {filterByFormula = airtable.safeFormula("club_name", name)}).records[1]
end

local function clubById(id)
    if type(id) ~= "string" or id == "" then
        return nil
    end
    local snapshot = currentClubs()
    if snapshot and snapshot.byId[id] then
        return snapshot.byId[id]
    end
    return airtable.get_record("Clubs", id)
end

local function withPlatformMemberCount(club)
    local fields = {}
    for key, value in pairs(club.fields) do
        fields[key] = value
    end
    local leaders = type(fields.rel_leaders) == "table" and #fields.rel_leaders or 0
    fields.member_count = (tonumber(fields.member_count) or 0) + leaders
    local copy = {}
    for key, value in pairs(club) do
        copy[key] = value
    end
    copy.fields = fields
    return copy
end

local function inParallel(jobs)
    local results = {}
    if type(astraTasks) == "table" and astraTasks.spawn_task then
        local ok, err = pcall(function()
            local handles = {}
            for i, job in ipairs(jobs) do
                handles[i] = astraTasks.spawn_task(function()
                    local jobOk, value = pcall(job)
                    results[i] = {ok = jobOk, value = value}
                end)
            end
            for _, handle in ipairs(handles) do
                handle:await()
            end
        end)
        if not ok then
            print({ error = "parallel_jobs_failed", message = tostring(err) })
        end
    end
    local values = {}
    for i, job in ipairs(jobs) do
        if not results[i] then
            results[i] = {ok = true, value = job()}
        end
        if not results[i].ok then
            error(results[i].value, 0)
        end
        values[i] = results[i].value
    end
    return values
end

local RATE_LIMIT_WINDOW_SECONDS = 60
local RATE_LIMIT_MAX_REQUESTS = 10
local RATE_LIMIT_NEAR_LIMIT_REQUESTS = 8
local RATE_LIMIT_STRIKE_THRESHOLD = 3
local RATE_LIMIT_BLOCK_SECONDS = 600
local rateLimitState = {}

local function clientIp(req)
    local headers = req:headers()
    if headers["cf-connecting-ip"] and headers["cf-connecting-ip"] ~= "" then
        return headers["cf-connecting-ip"]
    end
    local forwarded = headers["x-forwarded-for"]
    if forwarded and forwarded ~= "" then
        local first = forwarded:match("^%s*([^,]+)")
        if first then
            return first
        end
    end
    local ok, address = pcall(function()
        return req:ip_address():address()
    end)
    if ok and type(address) == "string" and address ~= "" then
        return address
    end
    return "unknown"
end

local function isRateLimited(ip)
    local now = os.time()
    local entry = rateLimitState[ip]

    if entry and entry.blockedUntil and now < entry.blockedUntil then
        return true
    end

    if not entry or now - entry.windowStart >= RATE_LIMIT_WINDOW_SECONDS then
        local strikes = entry and entry.strikes or 0
        if entry and entry.count >= RATE_LIMIT_NEAR_LIMIT_REQUESTS then
            strikes = strikes + 1
        else
            strikes = 0
        end
        local blockedUntil = nil
        if strikes >= RATE_LIMIT_STRIKE_THRESHOLD then
            blockedUntil = now + RATE_LIMIT_BLOCK_SECONDS
        end
        rateLimitState[ip] = { windowStart = now, count = 1, strikes = strikes, blockedUntil = blockedUntil }
        return blockedUntil ~= nil
    end

    entry.count = entry.count + 1
    return entry.count > RATE_LIMIT_MAX_REQUESTS
end

local function keyPermsOrNil(header)
    local ok, perms = pcall(auth.checkKey, header)
    if ok then
        return perms
    end
    if auth.isLookupFailure(perms) then
        return nil
    end
    error(perms, 0)
end

local function rateLimited(handler)
    return function(req, res)
        if not keyPermsOrNil(req:headers().authorization) then
            if isRateLimited(clientIp(req)) then
                res:set_status_code(429)
                return {error = "Too many requests"}
            end
        end
        return handler(req, res)
    end
end

local REQUEST_LOG_RETENTION_DAYS = tonumber(os.getenv("REQUEST_LOG_RETENTION_DAYS")) or 90
local REQUEST_LOG_FLUSH_INTERVAL_MS = 2000
local PRUNE_INTERVAL_SECONDS = 60 * 60
local nextPruneAt = 0

local function pruneExpiredData()
    local now = os.time()
    if now < nextPruneAt then
        return
    end
    nextPruneAt = now + PRUNE_INTERVAL_SECONDS
    requestlog.prune(REQUEST_LOG_RETENTION_DAYS)
    admin.pruneSessions()
end

local function nowMs()
    return clock.new():get_epoch_milliseconds()
end

local function statusTracking(res)
    local tracker = { status = 200 }
    tracker.res = setmetatable({}, {
        __index = function(_, name)
            local member = res[name]
            if type(member) ~= "function" then
                return member
            end
            return function(_, ...)
                if name == "set_status_code" then
                    tracker.status = ...
                end
                return member(res, ...)
            end
        end
    })
    return tracker
end

local function recorded(handler)
    return function(req, res)
        local started = nowMs()
        local header = req:headers().authorization
        local keyRow = nil
        local authState = "none"
        local tracker = statusTracking(res)
        if header ~= nil and header ~= "" then
            local identified, row = pcall(auth.identify, header)
            if identified then
                keyRow = row
                authState = row and "valid" or "invalid"
            else
                authState = "unchecked"
            end
        end
        local ok, result = pcall(handler, req, tracker.res)
        if not ok then
            if airtable.isFailure(result) then
                tracker.res:set_status_code(502)
                result = {error = "Airtable lookup failed"}
            elseif auth.isLookupFailure(result) then
                tracker.res:set_status_code(503)
                result = {error = "API key lookup failed, send the request again"}
            else
                print({ error = "handler_failed", path = req:uri():match("^[^?]*"), message = tostring(result) })
                tracker.res:set_status_code(500)
                result = {error = "Internal server error"}
            end
        end

        local uri = req:uri()
        pcall(requestlog.record, {
            key_id = keyRow and keyRow.id,
            key_name = keyRow and keyRow.name,
            auth_state = authState,
            method = req:method(),
            path = uri:match("^[^?]*"),
            query = uri:match("%?(.*)$"),
            status = tracker.status,
            duration_ms = nowMs() - started,
            ip = clientIp(req),
        })

        pcall(pruneExpiredData)

        return result
    end
end

local rawGet = server.get
local rawPost = server.post
local rawDelete = server.delete

function server:get(path, callback, config)
    return rawGet(self, path, recorded(rateLimited(callback)), config)
end

function server:post(path, callback, config)
    return rawPost(self, path, recorded(rateLimited(callback)), config)
end

function server:delete(path, callback, config)
    return rawDelete(self, path, recorded(rateLimited(callback)), config)
end


-----------------
-- GET RECORDS --
-----------------


local docsPages = {
    page = fs.read_file("docs.html"),
    spec = fs.read_file("openapi.yaml"),
}

local function docsFile(body, contentType)
    return function(_, res)
        res:set_header("Content-Type", contentType)
        res:set_header("Cache-Control", "no-cache")
        return body
    end
end

rawGet(server, "/", docsFile(docsPages.page, "text/html; charset=utf-8"))
rawGet(server, "/openapi.yaml", docsFile(docsPages.spec, "text/yaml; charset=utf-8"))


-- CLUB MANAGEMENT

local function retired(res)
    res:set_status_code(410)
    return {error = "Club levels were retired: the Clubs platform has no levels"}
end

local function notDormantClubs(snapshot)
    local clubs = {}
    for _, club in ipairs(snapshot.records) do
        if not isDormant(club) then
            table.insert(clubs, club)
        end
    end
    return clubs
end

server:get("/clubs", function(req, res)
    log.request(req:uri(), req:headers())
    local snapshot = currentClubs()
    if not snapshot then
        return lookupFailed(res, "Failed to load clubs")
    end
    return {totalClubs = #notDormantClubs(snapshot)}
end)

server:get("/clubs/map", function(req, res)
    log.request(req:uri(), req:headers())
    res:set_header("Access-Control-Allow-Origin", "*")
    local map = currentPlatformMap()
    if not map then
        return lookupFailed(res, "Failed to load the club map from the Clubs platform")
    end
    local clubs = currentClubs()
    local result = {}
    for _, pin in ipairs(map.map.pins) do
        local club = clubs and clubs.byName[lowerTrim(pin.name)] or nil
        local fields = {
            club_name = pin.name,
            venue_lat_fuzz = pin.lat,
            venue_lng_fuzz = pin.lng,
            club_status = club and club.fields.status or nil,
            place = pin.place,
            country = pin.country,
            ship_count = pin.shipCount,
        }
        if pin.linkable and pin.handle then
            fields.profile_url = platform.profileUrl(pin.handle)
            fields.club_website = club and httpUrl(club.fields.club_website) or nil
        end
        table.insert(result, {id = club and club.id or pin.id, fields = fields})
    end
    return result
end)

server:get("/clubs/country", function(req, res)
    log.request(req:uri(), req:headers())
    local params = url.parse_query(req:uri())
    if params.country == nil then
        return {error = "Missing country parameter"}
    end
    local snapshot = currentClubs()
    if not snapshot then
        return lookupFailed(res, "Failed to load clubs")
    end
    local country = lowerTrim(url.strip_quotes(params.country))
    local count = 0
    for _, club in ipairs(notDormantClubs(snapshot)) do
        if lowerTrim(club.fields.venue_addr_country) == country then
            count = count + 1
        end
    end
    return {clubs = count}
end)

server:get("/clubs/level", function(req, res)
    log.request(req:uri(), req:headers())
    return retired(res)
end)

local function publicClub(name)
    local map = currentPlatformMap()
    if not map then
        return nil, "map_unavailable"
    end
    local pin = map.byName[lowerTrim(name)]
    if not pin then
        return nil
    end
    local club = clubByName(name)
    local fields = {
        club_name = pin.name,
        status = club and club.fields.status or nil,
        place = pin.place,
        venue_addr_country = pin.country,
        ship_count = pin.shipCount,
    }
    local profile = nil
    if pin.linkable and pin.handle then
        local err
        profile, err = publicProfile(pin.handle)
        if err then
            return nil, err
        end
    end
    if profile then
        fields.profile_url = platform.profileUrl(pin.handle)
        fields.club_website = httpUrl(profile.website)
        fields.member_count = platform.num(profile.memberCount)
    end
    return {id = club and club.id or pin.id, fields = fields}, nil, pin, profile
end

server:get("/club", function(req, res)
    log.request(req:uri(), req:headers())
    local params = url.parse_query(req:uri())
    if params.name == nil then
        return {error = "Missing name parameter"}
    end
    local name = url.strip_quotes(params.name)
    if auth.checkRead(req:headers().authorization) then
        local club = clubByName(name)
        if club == nil then
            return {club_name = nil}
        end
        return withPlatformMemberCount(club)
    elseif keyProvided(req) then
        return unauthorized(res)
    else
        local club, err = publicClub(name)
        if err then
            return lookupFailed(res, "Failed to load this club from the Clubs platform")
        end
        if club == nil then
            return {club_name = nil}
        end
        return club
    end
end)

server:get("/club/ambassador", function(req)
    log.request(req:uri(), req:headers())
    local params = url.parse_query(req:uri())
    if params.name == nil then
        return {error = "Missing name parameter"}
    end
    local formula = airtable.safeFormula("club_name", params.name)
    local fields = {"rel_ambassador"}
    local club = airtable.list_records("Clubs", nil, {filterByFormula = formula, timeZone = "America/New_York", fields = fields}).records[1]
    if club == nil then
        return {error = "Club not found"}
    end
    local ambassadorId = club.fields.rel_ambassador
    if ambassadorId == nil then
        return {error = "No ambassador assigned"}
    end
    local ambassador = airtable.get_record("Ambassadors", ambassadorId[1])
    if ambassador == nil then
        return {error = "Ambassador not found"}
    end
    local pfp = ambassador.fields.pfp and ambassador.fields.pfp[1] and ambassador.fields.pfp[1].thumbnails and ambassador.fields.pfp[1].thumbnails.full.url or nil
    return {email = ambassador.fields.email, slackId = ambassador.fields.slack_id, pfp = pfp}
end)

-- LEADER MANAGEMENT

local ACTIVE_MEMBER_FORMULA = 'NOT(OR(LOWER({status}) = "pending", LOWER({status}) = "dormant"))'
local CO_LEADER_FORMULA = 'LOWER({member_type}) = "co-leader"'

local function activeMember(formula)
    return "AND(" .. formula .. ", " .. ACTIVE_MEMBER_FORMULA .. ")"
end

local function isActiveMember(record)
    local status = lowerTrim(record.fields.status)
    return status ~= "pending" and status ~= "dormant"
end

local function isCoLeader(record)
    return lowerTrim(record.fields.member_type) == "co-leader" and isActiveMember(record)
end

local function firstString(value)
    if type(value) == "table" then
        value = value[1]
    end
    if type(value) == "string" and value ~= "" then
        return value
    end
    return nil
end

local function findLeader(leaderField, memberField, value)
    local lookups = inParallel({
        function()
            return airtable.list_all_records("Leaders", nil, {
                filterByFormula = airtable.safeFormula(leaderField, value),
                fields = {"rel_clubs", "name_first", "name_last"},
            })
        end,
        function()
            return airtable.list_all_records("Members", nil, {
                filterByFormula = "AND(" .. airtable.safeFormula(memberField, value) .. ", " .. CO_LEADER_FORMULA .. ", " .. ACTIVE_MEMBER_FORMULA .. ")",
                fields = {"rel_club", "name", "name_first", "name_last"},
            })
        end,
    })
    for _, leader in ipairs(lookups[1].records) do
        local clubId = firstString(leader.fields.rel_clubs)
        if clubId then
            return {role = "leader", record = leader, clubId = clubId}
        end
    end
    for _, member in ipairs(lookups[2].records) do
        local clubId = firstString(member.fields.rel_club)
        if clubId then
            return {role = "co-leader", record = member, clubId = clubId}
        end
    end
    return nil
end

local function leaderClub(found)
    local club = found and clubById(found.clubId) or nil
    if club == nil then
        return {club_name = nil, club_status = nil}
    end
    return {club_name = club.fields.club_name, club_status = club.fields.status, role = found.role}
end

server:get("/leader", function(req, res)
    log.request(req:uri(), req:headers())
    if not auth.checkRead(req:headers().authorization) then
        return unauthorized(res)
    end
    local params = url.parse_query(req:uri())
    if params.email == nil then
        return {error = "Missing email parameter"}
    end
    return leaderClub(findLeader("contact_email", "email", params.email))
end)

server:get("/leader/slack", function(req, res)
    log.request(req:uri(), req:headers())
    if not auth.checkRead(req:headers().authorization) then
        return unauthorized(res)
    end
    local params = url.parse_query(req:uri())
    if params.slackid == nil then
        return {error = "Missing slackid parameter"}
    end
    return leaderClub(findLeader("contact_slack", "contact_slack", params.slackid))
end)

server:get("/leader/name", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkRead(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.email == nil then
            return {error = "Missing email parameter"}
        end
        local found = findLeader("contact_email", "email", params.email)
        if found == nil then
            return {error = "Leader not found"}
        end
        local first = found.record.fields.name_first
        local last = found.record.fields.name_last
        local name
        if first and last then
            name = first .. " " .. last
        else
            name = first or last or found.record.fields.name
        end
        return {name = name}
    else
        return unauthorized(res)
    end
end)

-- SHIP MANAGEMENT

local SHIPS_BASE_ID = os.getenv("AIRTABLE_SHIPS_BASE_ID") or "appy6uGh9OPj0UNHI"
local SHIPS_TABLE = os.getenv("AIRTABLE_SHIPS_TABLE") or "tbljTb95aUfOBKTDB"
local PROJECTS_BASE_ID = os.getenv("AIRTABLE_PROJECTS_BASE_ID") or "appVyKAQSUBy89iHC"
local PROJECTS_TABLE = os.getenv("AIRTABLE_PROJECTS_TABLE") or "tblMkD50oDTqK4UoM"
local EXTERNAL_SHIPS_BASE_ID = os.getenv("AIRTABLE_EXTERNAL_SHIPS_BASE_ID") or "appjszEqjvby2C4tQ"
local EXTERNAL_SHIPS_TABLE = os.getenv("AIRTABLE_EXTERNAL_SHIPS_TABLE") or "tblKWtcTm5Ojj1Lz2"
local APPROVED_SHIP_FORMULA = 'OR({Status} = "Approved", {Status} = "Submitted")'

local function tagged(records, source)
    for _, record in ipairs(records) do
        record.source = source
    end
    return records
end

local function clubShips(club)
    local name = club.fields.club_name
    local hasId = type(club.id) == "string" and club.id:match("^rec%w+$")
    local lookups = inParallel({
        function()
            return airtable.list_all_records(PROJECTS_TABLE, nil, {
                filterByFormula = "AND(" .. airtable.safeFormula("Club", name) .. ", " .. APPROVED_SHIP_FORMULA .. ")",
                timeZone = "America/New_York",
            }, PROJECTS_BASE_ID)
        end,
        function()
            if not hasId then
                return {records = {}}
            end
            return airtable.list_all_records(EXTERNAL_SHIPS_TABLE, nil, {
                filterByFormula = 'FIND("' .. club.id .. '", ARRAYJOIN({rel_club}))',
                timeZone = "America/New_York",
            }, EXTERNAL_SHIPS_BASE_ID)
        end,
    })
    local ships = tagged(lookups[1].records, "platform")
    for _, ship in ipairs(tagged(lookups[2].records, "external")) do
        table.insert(ships, ship)
    end
    return ships
end

local function publicShips(profile)
    local ships = {}
    if type(profile.ships) ~= "table" then
        return ships
    end
    for _, ship in ipairs(profile.ships) do
        if type(ship) == "table" then
            table.insert(ships, {
                id = platform.str(ship.id),
                source = "platform",
                fields = {
                    Title = platform.str(ship.title),
                    Description = platform.str(ship.description),
                    ["Playable URL"] = httpUrl(ship.playableUrl),
                    Workshop = platform.str(ship.workshopTitle),
                    ["Approved At"] = platform.str(ship.approvedAt),
                },
            })
        end
    end
    return ships
end

server:get("/ships", function(req, res)
    log.request(req:uri(), req:headers())
    local params = url.parse_query(req:uri())
    if params.club_name == nil then
        return {error = "Missing club_name parameter"}
    end
    local name = url.strip_quotes(params.club_name)
    if auth.checkRead(req:headers().authorization) then
        local club = clubByName(name)
        if club == nil then
            return {}
        end
        return clubShips(club)
    elseif keyProvided(req) then
        return unauthorized(res)
    else
        local club, err, _, profile = publicClub(name)
        if err then
            return lookupFailed(res, "Failed to load this club from the Clubs platform")
        end
        if club == nil or profile == nil then
            return {}
        end
        return publicShips(profile)
    end
end)

-- MEMBER MANAGEMENT

server:get("/member/ships", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkRead(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.email == nil then
            return {error = "Missing email parameter"}
        end
        local formula = airtable.safeFormula("Email", params.email)
        local ships = airtable.list_all_records(SHIPS_TABLE, nil, {filterByFormula = formula, timeZone = "America/New_York"}, SHIPS_BASE_ID)
        if not ships then
            return lookupFailed(res, "Failed to look up ships")
        end
        return ships.records
    else
        return unauthorized(res)
    end
end)

local function findMember(field, value, fields)
    local formula = activeMember(airtable.safeFormula(field, value))
    return airtable.list_records("Members", nil, {filterByFormula = formula, timeZone = "America/New_York", fields = fields}).records[1]
end

server:get("/member", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkRead(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.name == nil then
            return {error = "Missing name parameter"}
        end
        local member = findMember("name", params.name, {"name", "club_name (from rel_club)", "email"})
        if member == nil then
            return {error = "Member not found"}
        end
        local clubName = member.fields["club_name (from rel_club)"]
        local name = clubName and clubName[1] or nil
        local email = member.fields.email
        return {name = name, email = email}
    else
        return unauthorized(res)
    end
end)

server:get("/member/email", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkRead(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.email == nil then
            return {error = "Missing email parameter"}
        end
        local member = findMember("email", params.email, {"name", "club_name (from rel_club)"})
        if member == nil then
            return {error = "Member not found"}
        end
        local clubName = member.fields["club_name (from rel_club)"]
        return {club_name = clubName and clubName[1] or nil}
    else
        return unauthorized(res)
    end
end)

server:get("/member/name", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkRead(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.email == nil then
            return {error = "Missing email parameter"}
        end
        local member = findMember("email", params.email, {"name"})
        if member == nil then
            return {error = "Member not found"}
        end
        return {name = member.fields.name}
    else
        return unauthorized(res)
    end
end)

server:get("/member/slack", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkRead(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.slackid == nil then
            return {error = "Missing slackid parameter"}
        end
        local member = findMember("contact_slack", params.slackid, {"name", "club_name (from rel_club)"})
        if member == nil then
            return {error = "Member not found"}
        end
        local clubName = member.fields["club_name (from rel_club)"]
        return {club_name = clubName and clubName[1] or nil}
    else
        return unauthorized(res)
    end
end)

-- PERSON LOOKUP

local function fieldMatches(value, target)
    if type(value) == "string" then
        return value:lower() == target
    end
    if type(value) == "table" then
        for _, item in ipairs(value) do
            if type(item) == "string" and item:lower() == target then
                return true
            end
        end
    end
    return false
end

local function firstMatching(records, field, value, accept)
    if not value then
        return nil
    end
    local target = value:lower()
    for _, record in ipairs(records) do
        if fieldMatches(record.fields[field], target) and (not accept or accept(record)) then
            return record
        end
    end
    return nil
end

local MAX_PERSON_EMAILS = 20

local function anyOfFormula(conditions)
    local parts = {}
    for _, condition in ipairs(conditions) do
        table.insert(parts, airtable.safeFormula(condition[1], condition[2]))
    end
    if #parts == 1 then
        return parts[1]
    end
    return "OR(" .. table.concat(parts, ", ") .. ")"
end

local function personEmails(params)
    local emails = {}
    local seen = {}
    local raw = {}
    if params.email then
        table.insert(raw, url.strip_quotes(params.email))
    end
    if params.emails then
        for entry in url.strip_quotes(params.emails):gmatch("[^,]+") do
            table.insert(raw, entry)
        end
    end
    for _, entry in ipairs(raw) do
        local email = entry:gsub("^%s+", ""):gsub("%s+$", "")
        if email ~= "" and not seen[email:lower()] then
            seen[email:lower()] = true
            table.insert(emails, email)
        end
    end
    return emails
end

server:get("/person", function(req, res)
    log.request(req:uri(), req:headers())
    if not auth.checkRead(req:headers().authorization) then
        return unauthorized(res)
    end
    local params = url.parse_query(req:uri())
    local emails = personEmails(params)
    local slackId = params.slackid and url.strip_quotes(params.slackid) or nil
    if slackId == "" then
        slackId = nil
    end
    if #emails == 0 and not slackId then
        res:set_status_code(400)
        return {error = "Provide a slackid, an email, or a comma-separated emails list"}
    end
    if #emails > MAX_PERSON_EMAILS then
        res:set_status_code(400)
        return {error = "At most " .. MAX_PERSON_EMAILS .. " emails per request"}
    end

    local leaderConditions = {}
    local memberConditions = {}
    if slackId then
        table.insert(leaderConditions, {"contact_slack", slackId})
        table.insert(memberConditions, {"contact_slack", slackId})
    end
    for _, email in ipairs(emails) do
        table.insert(leaderConditions, {"contact_email", email})
        table.insert(memberConditions, {"email", email})
    end

    local lookups = inParallel({
        function()
            return airtable.list_all_records("Leaders", nil, {
                filterByFormula = anyOfFormula(leaderConditions),
                timeZone = "America/New_York",
                fields = {"contact_email", "contact_slack", "rel_clubs", "club_name (from rel_clubs)"},
            })
        end,
        function()
            return airtable.list_all_records("Members", nil, {
                filterByFormula = activeMember(anyOfFormula(memberConditions)),
                timeZone = "America/New_York",
                fields = {"email", "contact_slack", "name", "member_type", "status", "club_name (from rel_club)"},
            })
        end,
    })
    local leaders, members = lookups[1], lookups[2]
    if not leaders or not members then
        return lookupFailed(res, "Failed to look up this person in Airtable")
    end

    local matches = {leader = {}, member = {}}
    local function hasClub(record)
        return firstString(record.fields.rel_clubs) ~= nil
    end
    local function matchLeader(leaderField, memberField, value)
        local found = {}
        local record = firstMatching(leaders.records, leaderField, value, hasClub)
        if record then
            found = {record = record, clubName = firstString(record.fields["club_name (from rel_clubs)"]), role = "leader"}
        else
            record = firstMatching(members.records, memberField, value, isCoLeader)
            if record then
                found = {record = record, clubName = firstString(record.fields["club_name (from rel_club)"]), role = "co-leader"}
            end
        end
        table.insert(matches.leader, found)
        return #matches.leader
    end
    local function matchMember(field, value)
        local record = firstMatching(members.records, field, value)
        local clubName = record and firstString(record.fields["club_name (from rel_club)"]) or nil
        table.insert(matches.member, {record = record, clubName = clubName})
        return #matches.member
    end

    local leaderSlack, memberSlack
    local leaderByEmail, memberByEmail = {}, {}
    if slackId then
        leaderSlack = matchLeader("contact_slack", "contact_slack", slackId)
        memberSlack = matchMember("contact_slack", slackId)
    end
    for _, email in ipairs(emails) do
        leaderByEmail[email] = matchLeader("contact_email", "email", email)
        memberByEmail[email] = matchMember("email", email)
    end

    local clubNames = {}
    local clubNameSeen = {}
    for _, role in ipairs({"leader", "member"}) do
        for _, found in ipairs(matches[role]) do
            if found.clubName and not clubNameSeen[found.clubName:lower()] then
                clubNameSeen[found.clubName:lower()] = true
                table.insert(clubNames, found.clubName)
            end
        end
    end

    local clubsByName = {}
    local missingClubNames = {}
    if #clubNames > 0 then
        local snapshotFresh = os.time() - clubsSnapshot.refreshedAt <= CLUBS_MAX_STALENESS_SECONDS
        local snapshot = snapshotFresh and clubsSnapshot.byName or {}
        for _, name in ipairs(clubNames) do
            local record = snapshot[lowerTrim(name)]
            if record then
                clubsByName[name:lower()] = record
            else
                table.insert(missingClubNames, name)
            end
        end
    end
    if #missingClubNames > 0 then
        local clubConditions = {}
        for _, name in ipairs(missingClubNames) do
            table.insert(clubConditions, {"club_name", name})
        end
        local clubRecords = airtable.list_all_records("Clubs", nil, {
            filterByFormula = anyOfFormula(clubConditions),
            timeZone = "America/New_York",
        })
        if not clubRecords then
            return lookupFailed(res, "Failed to look up this person's clubs in Airtable")
        end
        for _, record in ipairs(clubRecords.records) do
            local name = firstString(record.fields.club_name)
            if name and not clubsByName[name:lower()] then
                clubsByName[name:lower()] = record
            end
        end
    end

    local function leaderResult(index)
        local found = matches.leader[index]
        if not found.record then
            return {found = false}
        end
        local club = found.clubName and clubsByName[found.clubName:lower()] or nil
        return {
            found = true,
            club_name = found.clubName,
            club_status = club and club.fields.status or nil,
            role = found.role,
        }
    end

    local function memberResult(index)
        local found = matches.member[index]
        if not found.record then
            return {found = false}
        end
        return {found = true, club_name = found.clubName}
    end

    local result = {leader = {}, member = {}, clubs = {}}
    if slackId then
        result.leader.by_slack = leaderResult(leaderSlack)
        result.member.by_slack = memberResult(memberSlack)
    end
    if #emails > 0 then
        result.leader.by_email = {}
        result.member.by_email = {}
        for _, email in ipairs(emails) do
            result.leader.by_email[email] = leaderResult(leaderByEmail[email])
            result.member.by_email[email] = memberResult(memberByEmail[email])
            local member = matches.member[memberByEmail[email]]
            if not result.member_name and member.record and member.clubName then
                result.member_name = member.record.fields.name
            end
        end
    end
    for _, name in ipairs(clubNames) do
        local record = clubsByName[name:lower()]
        if record then
            result.clubs[name] = withPlatformMemberCount(record)
        end
    end
    return result
end)

server:delete("/member", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkWrite(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.name == nil then
            return {error = "Missing name parameter"}
        end
        local formula = airtable.safeFormula("name", params.name)
        local member = airtable.list_records("Members", nil, {filterByFormula = formula}).records[1]
        if member == nil then
            return {error = "Member not found"}
        end
        local result = airtable.delete_record("Members", member.id)
        if result and result.deleted then
            return {deleted = true, id = result.id}
        else
            return lookupFailed(res, "Failed to delete member")
        end
    else
        return unauthorized(res)
    end
end)

server:post("/member", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkWrite(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.name == nil then
            return {error = "Missing name parameter"}
        end
        local formula = airtable.safeFormula("name", params.name)
        local member = airtable.list_records("Members", nil, {filterByFormula = formula}).records[1]
        if member == nil then
            return {error = "Member not found"}
        end
        local updates = {}
        if params.new_name then
            updates["name"] = url.strip_quotes(params.new_name)
        end
        if params.new_email then
            updates["email"] = url.strip_quotes(params.new_email)
        end
        if next(updates) == nil then
            return {error = "No updates provided"}
        end
        local updated = airtable.update_record("Members", member.id, updates)
        if updated then
            return {name = updated.fields.name, email = updated.fields.email}
        else
            return lookupFailed(res, "Failed to update member")
        end
    else
        return unauthorized(res)
    end
end)

server:post("/member/create", function(req, res)
    log.request(req:uri(), req:headers())
    return notImplemented(res)
end)


server:get("/members", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkRead(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.club_name == nil then
            return {error = "Missing club_name parameter"}
        end
        local formula = airtable.safeFormula("club_name", params.club_name)
        local club = airtable.list_records("Clubs", nil, {filterByFormula = formula, timeZone = "America/New_York", fields = {"club_name"}}).records[1]
        if club == nil then
            return {error = "Club not found"}
        end
        local memberFormula = activeMember(airtable.safeFormula("club_name (from rel_club)", params.club_name))
        local memberResult = airtable.list_all_records("Members", nil, {filterByFormula = memberFormula, fields = {"name"}})
        if not memberResult then
            return lookupFailed(res, "Failed to look up club members")
        end
        local memberNames = {}
        for _, member in ipairs(memberResult.records) do
            if member.fields.name then
                table.insert(memberNames, member.fields.name)
            end
        end
        return {members = memberNames}
    else
        return unauthorized(res)
    end
end)

-- LEVEL/STATUS MANAGEMENT

server:get("/level", function(req, res)
    log.request(req:uri(), req:headers())
    return retired(res)
end)

server:get("/status", function(req)
    log.request(req:uri(), req:headers())
    local params = url.parse_query(req:uri())
    if params.club_name == nil then
        return {error = "Missing club_name parameter"}
    end
    local formula = airtable.safeFormula("club_name", params.club_name)
    local fields = {"status"}
    local status = airtable.list_records("Clubs", nil, {filterByFormula = formula, timeZone = "America/New_York", fields = fields}).records[1]
    if status == nil then
        return {status = "No club found"}
    end
    return {status = status.fields.status}
end)

server:get("/dormant", function(req)
    log.request(req:uri(), req:headers())
    local params = url.parse_query(req:uri())
    if params.club_name == nil then
        return {error = "Missing club_name parameter"}
    end
    local formula = airtable.safeFormula("club_name", params.club_name)
    local fields = {"status"}
    local club = airtable.list_records("Clubs", nil, {filterByFormula = formula, timeZone = "America/New_York", fields = fields}).records[1]
    if club == nil then
        return {error = "Club not found"}
    end
    return {club_name = url.strip_quotes(params.club_name), dormant = isDormant(club)}
end)

------------------
-- POST RECORDS --
------------------

-- LEADER MANAGEMENT

server:post("/leader", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkWrite(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        local email = params.email
        local new_email = params.new_email
        if email == nil or new_email == nil then
            return {error = "Missing email"}
        end
        local formula = airtable.safeFormula("contact_email", email)
        local leader = airtable.list_records("Leaders", nil, {filterByFormula = formula}).records[1]
        if leader == nil then
            return {error = "Leader not found"}
        end
        local id = leader.id
        local updateLeader = airtable.update_record("Leaders", id, {contact_email = url.strip_quotes(new_email)})
        return {new_email = updateLeader.fields.contact_email}
    else
        return unauthorized(res)
    end
end)

server:post("/leader/change", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkWrite(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        local club_name = params.club
        local new_email = params.new_email
        local old_email = params.old_email

        if club_name == nil or new_email == nil or old_email == nil then
            return {error = "Missing parameters (club, new_email, old_email)"}
        end

        local club_name_clean = url.strip_quotes(club_name)
        local new_email_clean = url.strip_quotes(new_email)
        local old_email_clean = url.strip_quotes(old_email)

        -- 1. Find the club to link
        local clubFormula = airtable.safeFormula("club_name", club_name_clean)
        local clubData = airtable.list_records("Clubs", nil, {filterByFormula = clubFormula})
        if not clubData or not clubData.records or #clubData.records == 0 then
            return {error = "Club not found"}
        end
        local club_id = clubData.records[1].id

        -- 2. Create the new leader record linked to the club
        local new_leader_fields = {
            ["contact_email"] = new_email_clean,
            ["rel_clubs"] = { club_id }
        }
        local created_leader = airtable.create_record("Leaders", new_leader_fields)
        if not created_leader then
            return lookupFailed(res, "Failed to create new leader record")
        end

        -- 3. Clear the old leader's club relations
        local oldFormula = airtable.safeFormula("contact_email", old_email_clean)
        local oldData = airtable.list_records("Leaders", nil, {filterByFormula = oldFormula})
        if oldData and oldData.records and #oldData.records > 0 then
            airtable.update_record("Leaders", oldData.records[1].id, {
                ["rel_clubs"] = {}
            })
        end

        return {
            success = true,
            new_leader_id = created_leader.id
        }
    else
        return unauthorized(res)
    end
end)

-- LEVEL/STATUS MANAGEMENT

server:post("/status", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkWrite(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        local status = params.status
        local club_name = params.club_name
        if status == nil or club_name == nil then
            return {error = "Missing parameters"}
        end
        local formula = airtable.safeFormula("club_name", club_name)
        local club = airtable.list_records("Clubs", nil, {filterByFormula = formula}).records[1]
        if club == nil then
            return {error = "Club not found"}
        end
        local id = club.id
        local updateClub = airtable.update_record("Clubs", id, {status = url.strip_quotes(status)})
        return {new_status = updateClub.fields.status}
    else
        return unauthorized(res)
    end
end)

server:post("/level", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkWrite(req:headers().authorization) then
        return retired(res)
    else
        return unauthorized(res)
    end
end)

server:post("/dormant", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkWrite(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        local club_name = params.club_name
        local dormant = params.dormant
        if club_name == nil or dormant == nil then
            return {error = "Missing parameters (club_name, dormant)"}
        end
        local dormantClean = url.strip_quotes(dormant)
        if dormantClean ~= "true" and dormantClean ~= "false" then
            return {error = "Invalid dormant value, must be true or false"}
        end
        local formula = airtable.safeFormula("club_name", club_name)
        local club = airtable.list_records("Clubs", nil, {filterByFormula = formula}).records[1]
        if club == nil then
            return {error = "Club not found"}
        end
        local newStatus = dormantClean == "true" and "Dormant" or "Active"
        local updateClub = airtable.update_record("Clubs", club.id, {status = newStatus})
        return {club_name = url.strip_quotes(club_name), dormant = updateClub.fields.status == "Dormant"}
    else
        return unauthorized(res)
    end
end)

-- API KEY MANAGEMENT

server:post("/key/create", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkAdmin(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.name == nil or params.perms == nil then
            return {error = "Missing parameters (name, perms)"}
        end
        local name = url.strip_quotes(params.name)
        local perms = url.strip_quotes(params.perms)
        if not auth.isDelegablePerms(perms) then
            return {success = false, error = "invalid_perms (must be read or write; admin keys can only be created on the dashboard)"}
        end
        local actor = "api key: " .. auth.getKeyName(req:headers().authorization)
        local created, err = auth.createKey(name, perms)
        if created then
            admin.audit(actor, "key.create", created, "perms: " .. created.perms)
            return {success = true, key = created.key, name = created.name, perms = created.perms}
        else
            res:set_status_code(500)
            return {success = false, error = err or "Failed to create key"}
        end
    else
        return unauthorized(res)
    end
end)

server:post("/key/revoke", function(req, res)
    log.request(req:uri(), req:headers())
    if auth.checkAdmin(req:headers().authorization) then
        local params = url.parse_query(req:uri())
        if params.key == nil then
            return {success = false}
        end
        local actor = "api key: " .. auth.getKeyName(req:headers().authorization)
        local revoked = auth.revokeKey(url.strip_quotes(params.key))
        if revoked then
            admin.audit(actor, "key.delete", revoked, "revoked via /key/revoke")
            return {success = true, owner_email = revoked.name or ""}
        else
            return {success = false}
        end
    else
        return unauthorized(res)
    end
end)

---------------
-- DASHBOARD --
---------------

local ADMIN_REQUEST_HEADER = "clubapi-admin"
local MAX_KEY_NAME_LENGTH = 200

local ADMIN_ERRORS = {
    email_taken = "That email already belongs to someone",
    not_removable = "Everyone needs at least one email, and a superadmin's emails can't be removed",
    invalid_role = "Role must be superadmin, admin or keyholder",
}

local adminPages = {
    login = fs.read_file("admin/login.html"),
    dashboard = fs.read_file("admin/dashboard.html"),
}

local function html(res, body)
    res:set_header("Content-Type", "text/html; charset=utf-8")
    res:set_header("Cache-Control", "no-store")
    res:set_header("X-Frame-Options", "DENY")
    return body
end

local function redirect(res, location)
    res:set_status_code(302)
    res:set_header("Location", location)
    return ""
end

local function failure(res, status, message)
    res:set_status_code(status)
    return {error = message}
end

local function jsonBody(req)
    local ok, body = pcall(function()
        return req:body():json()
    end)
    if ok and type(body) == "table" then
        return body
    end
    return {}
end

local function keyName(value)
    if type(value) ~= "string" then
        return nil
    end
    local name = value:gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" or #name > MAX_KEY_NAME_LENGTH then
        return nil
    end
    return name
end

local function sameId(a, b)
    return a ~= nil and b ~= nil and tostring(a) == tostring(b)
end

-- Owner filter for a view capability: nil means every key, otherwise only the actor's own.
local function viewScope(ctx, capability)
    if admin.can(ctx.actor, capability) == "all" then
        return nil
    end
    return ctx.actor.id
end

local function managedKey(ctx, res, id)
    local key = auth.getKeyById(id)
    if not key then
        return nil, failure(res, 404, "Key not found")
    end
    if key.program_id ~= nil then
        return nil, failure(res, 403, "Coins keys are managed on the Programs page")
    end
    local scope = admin.can(ctx.actor, "manage_keys")
    if scope == "all" or (scope == "own" and sameId(key.owner_admin_id, ctx.actor.id)) then
        return key
    end
    return nil, failure(res, 403, "You can only manage your own keys")
end

local function auditAs(ctx, action, key, detail)
    local note = detail
    if ctx.impersonating then
        local suffix = "viewing as " .. tostring(ctx.actor.name)
        note = note and (note .. " (" .. suffix .. ")") or suffix
    end
    admin.audit(ctx.email, action, key, note)
end

local function adminOnly(handler, options)
    options = options or {}
    return function(req, res)
        res:set_header("Cache-Control", "no-store")
        local ctx = admin.session(req)
        if not ctx then
            return failure(res, 401, "Not signed in")
        end
        if options.mutating and req:headers()["x-requested-with"] ~= ADMIN_REQUEST_HEADER then
            return failure(res, 403, "Missing admin request header")
        end
        if options.can and not admin.can(ctx.actor, options.can) then
            return failure(res, 403, "Your role can't do that")
        end
        if options.realCan and not admin.can(ctx.real, options.realCan) then
            return failure(res, 403, "Your role can't do that")
        end
        return handler(req, res, ctx)
    end
end

local function validOwner(value)
    if value == nil or value == "" then
        return ""
    end
    if admin.exists(value) then
        return tostring(value)
    end
    return nil
end

local DEV_LOGIN = admin.devLoginEnabled()
if DEV_LOGIN then
    adminPages.login = adminPages.login:gsub("<!%-%- dev%-login %-%->", function()
        return '<a class="dev" href="/admin/dev-login">Dev login (local only)</a>'
    end)
end

local function dashboardPage(req, res)
    if admin.session(req) then
        return html(res, adminPages.dashboard)
    end
    return html(res, adminPages.login)
end

for _, path in ipairs({
    "/dashboard",
    "/dashboard/keys",
    "/dashboard/programs",
    "/dashboard/programs/{id}",
    "/dashboard/requests",
    "/dashboard/people",
    "/dashboard/audit",
}) do
    rawGet(server, path, dashboardPage)
end

rawGet(server, "/admin", function(_, res)
    return redirect(res, "/dashboard")
end)

-- Local testing only: signs in as any existing person without Hack Club Auth. The route isn't even
-- registered unless ADMIN_DEV_LOGIN is on and PUBLIC_URL and DATABASE_URL are both local (see
-- admin.devLoginEnabled), and it also turns away connections that don't come from this machine.
if DEV_LOGIN then
    print("WARNING: /admin/dev-login is enabled. Anyone who can reach this server can sign in as any admin.")

    local function escapeHtml(value)
        return (tostring(value):gsub("[&<>\"']", {
            ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&#39;",
        }))
    end

    rawGet(server, "/admin/dev-login", function(req, res)
        local ok, peer = pcall(function()
            return req:ip_address():address()
        end)
        if not admin.isLoopbackAddress(ok and peer or nil) then
            return failure(res, 403, "Dev login only works on localhost")
        end

        local requested = url.strip_quotes(url.parse_query(req:uri()).email)
        if not requested then
            local links = {}
            for _, person in ipairs(admin.listAdmins() or {}) do
                local email = person.emails[1]
                if email then
                    table.insert(links, '<li><a href="/admin/dev-login?email=' .. escapeHtml(admin.urlEncode(email)) .. '">'
                        .. escapeHtml(person.name) .. "</a> (" .. escapeHtml(person.role) .. ", " .. escapeHtml(email) .. ")</li>")
                end
            end
            if #links == 0 then
                table.insert(links, "<li>Nobody yet. Run <code>astra run scripts/seed.lua</code> first.</li>")
            end
            return html(res, "<!doctype html><meta charset=\"utf-8\"><title>Dev login</title>"
                .. "<body style=\"font-family: system-ui; max-width: 480px; margin: 48px auto; line-height: 1.8\">"
                .. "<h1>Dev login</h1><p>Sign in as:</p><ul>" .. table.concat(links) .. "</ul></body>")
        end

        local email = admin.normalizeEmail(requested)
        if not email or not admin.findByEmail(email) then
            return redirect(res, "/dashboard?error=not_allowed")
        end
        local session = admin.createSession(email)
        if not session then
            return redirect(res, "/dashboard?error=auth_failed")
        end
        res:set_header("Set-Cookie", admin.cookieHeader(admin.SESSION_COOKIE, session, admin.SESSION_TTL_SECONDS))
        return redirect(res, "/dashboard")
    end)
end

rawGet(server, "/admin/login", function(req, res)
    if not admin.isConfigured() then
        return redirect(res, "/dashboard?error=not_configured")
    end
    local stateToken = admin.randomToken()
    if not stateToken then
        return redirect(res, "/dashboard?error=auth_failed")
    end
    res:set_header("Set-Cookie", admin.cookieHeader(admin.STATE_COOKIE, stateToken, admin.STATE_TTL_SECONDS))
    return redirect(res, admin.authorizeUrl(stateToken))
end)

rawGet(server, "/admin/callback", function(req, res)
    local params = url.parse_query(req:uri())
    if params.error then
        return redirect(res, "/dashboard?error=auth_failed")
    end
    local code = url.strip_quotes(params.code)
    local returnedState = url.strip_quotes(params.state)
    local expectedState = admin.readCookie(req, admin.STATE_COOKIE)
    if not code or not returnedState or not expectedState or returnedState ~= expectedState then
        return redirect(res, "/dashboard?error=state_mismatch")
    end

    local accessToken, idTokenOrErr = admin.exchangeCode(code)
    if not accessToken then
        print({ error = "admin_login_failed", reason = idTokenOrErr })
        return redirect(res, "/dashboard?error=auth_failed")
    end
    local user, claimsErr = admin.claimsFromIdToken(idTokenOrErr)
    if not user then
        local userErr
        user, userErr = admin.fetchUser(accessToken)
        if not user then
            print({ error = "admin_login_failed", reason = userErr, id_token = claimsErr })
            return redirect(res, "/dashboard?error=auth_failed")
        end
    end
    if user.email_verified == false then
        return redirect(res, "/dashboard?error=unverified")
    end
    local email = admin.normalizeEmail(user.email)
    if not email or not admin.findByEmail(email) then
        print({ error = "admin_login_rejected", reason = "email_not_an_admin" })
        return redirect(res, "/dashboard?error=not_allowed")
    end

    local session = admin.createSession(email)
    if not session then
        return redirect(res, "/dashboard?error=auth_failed")
    end
    res:set_header("Set-Cookie", admin.cookieHeader(admin.SESSION_COOKIE, session, admin.SESSION_TTL_SECONDS))
    return redirect(res, "/dashboard")
end)

rawPost(server, "/admin/logout", adminOnly(function(req, res, ctx)
    admin.destroySession(req)
    admin.audit(ctx.email, "logout")
    res:set_header("Set-Cookie", admin.cookieHeader(admin.SESSION_COOKIE, "", 0))
    return {success = true}
end, {mutating = true}))

rawGet(server, "/admin/api/me", adminOnly(function(_, _, ctx)
    return {
        email = ctx.email,
        admin_id = ctx.actor.id,
        name = ctx.actor.name,
        role = ctx.actor.role,
        capabilities = admin.capabilities(ctx.actor.role),
        impersonating = ctx.impersonating,
        real_name = ctx.real.name,
        real_role = ctx.real.role,
    }
end))

rawPost(server, "/admin/api/impersonate", adminOnly(function(req, res, ctx)
    local target = jsonBody(req).id
    if not admin.exists(target) then
        return failure(res, 404, "Person not found")
    end
    if not admin.setImpersonation(req, target) then
        return failure(res, 500, "Couldn't start impersonating")
    end
    admin.audit(ctx.email, "impersonate.start", nil, "admin #" .. tostring(target))
    return {success = true}
end, {mutating = true, realCan = "impersonate"}))

rawPost(server, "/admin/api/impersonate/stop", adminOnly(function(req, res, ctx)
    if not admin.setImpersonation(req, nil) then
        return failure(res, 500, "Couldn't stop impersonating")
    end
    if ctx.impersonating then
        admin.audit(ctx.email, "impersonate.stop", nil, "was viewing as " .. tostring(ctx.actor.name))
    end
    return {success = true}
end, {mutating = true, realCan = "impersonate"}))

rawGet(server, "/admin/api/overview", adminOnly(function(_, res, ctx)
    local overview = requestlog.overview(viewScope(ctx, "view_requests"))
    if not overview then
        return failure(res, 500, "Couldn't load overview")
    end
    return overview
end, {can = "view_requests"}))

rawGet(server, "/admin/api/keys", adminOnly(function(_, res, ctx)
    local keys = auth.listKeys(viewScope(ctx, "view_keys"))
    if not keys then
        return failure(res, 500, "Couldn't load keys")
    end
    -- Only a role that could reveal the whole key anyway gets more than its first few characters.
    if not admin.can(ctx.actor, "reveal_keys") then
        for _, key in ipairs(keys) do
            key.key_suffix = nil
            key.created_by_name = nil
        end
    end
    return {keys = keys}
end, {can = "view_keys"}))

rawPost(server, "/admin/api/keys/create", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local name = keyName(body.name)
    if not name then
        return failure(res, 400, "Name is required (max " .. MAX_KEY_NAME_LENGTH .. " characters)")
    end

    if admin.can(ctx.actor, "grant_admin_perms") then
        if not auth.isValidPerms(body.perms) then
            return failure(res, 400, "Perms must be read, write, or admin")
        end
    elseif not auth.isDelegablePerms(body.perms) then
        return failure(res, 403, "You can only create read or write keys")
    end

    local owner = ctx.actor.id
    if admin.can(ctx.actor, "assign_keys") then
        owner = validOwner(body.owner_id)
        if owner == nil then
            return failure(res, 400, "Owner must be someone on the People list")
        end
    end

    local created, err = auth.createKey(name, body.perms, owner, ctx.real.id)
    if not created then
        return failure(res, 500, err or "Failed to create key")
    end
    auditAs(ctx, "key.create", created, "perms: " .. created.perms)
    return {id = created.id, name = created.name, perms = created.perms, key = created.key}
end, {mutating = true, can = "create_keys"}))

rawPost(server, "/admin/api/keys/rotate", adminOnly(function(req, res, ctx)
    local key, denied = managedKey(ctx, res, jsonBody(req).id)
    if not key then
        return denied
    end
    local rotated = auth.rotateKeyById(key.id)
    if not rotated then
        return failure(res, 500, "Failed to rotate key")
    end
    auditAs(ctx, "key.rotate", rotated)
    return {id = rotated.id, name = rotated.name, perms = rotated.perms, key = rotated.key}
end, {mutating = true, can = "manage_keys"}))

rawPost(server, "/admin/api/keys/perms", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local key, denied = managedKey(ctx, res, body.id)
    if not key then
        return denied
    end
    if admin.can(ctx.actor, "grant_admin_perms") then
        if not auth.isValidPerms(body.perms) then
            return failure(res, 400, "Perms must be read, write, or admin")
        end
    else
        if key.perms == "admin" then
            return failure(res, 403, "Only a superadmin can change an admin key's perms")
        end
        if not auth.isDelegablePerms(body.perms) then
            return failure(res, 403, "You can only set read or write")
        end
    end
    local updated = auth.setPermsById(key.id, body.perms)
    if not updated then
        return failure(res, 500, "Failed to update perms")
    end
    auditAs(ctx, "key.perms", updated, tostring(updated.old_perms) .. " -> " .. updated.perms)
    return {id = updated.id, name = updated.name, perms = updated.perms}
end, {mutating = true, can = "manage_keys"}))

rawPost(server, "/admin/api/keys/rename", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local name = keyName(body.name)
    if not name then
        return failure(res, 400, "Name is required (max " .. MAX_KEY_NAME_LENGTH .. " characters)")
    end
    local key, denied = managedKey(ctx, res, body.id)
    if not key then
        return denied
    end
    local renamed = auth.renameKeyById(key.id, name)
    if not renamed then
        return failure(res, 500, "Failed to rename key")
    end
    auditAs(ctx, "key.rename", renamed, tostring(renamed.old_name) .. " -> " .. renamed.name)
    return {id = renamed.id, name = renamed.name, perms = renamed.perms}
end, {mutating = true, can = "manage_keys"}))

rawPost(server, "/admin/api/keys/delete", adminOnly(function(req, res, ctx)
    local key, denied = managedKey(ctx, res, jsonBody(req).id)
    if not key then
        return denied
    end
    local deleted = auth.deleteKeyById(key.id)
    if not deleted then
        return failure(res, 500, "Failed to delete key")
    end
    auditAs(ctx, "key.delete", deleted, "perms: " .. deleted.perms)
    return {success = true, id = deleted.id}
end, {mutating = true, can = "manage_keys"}))

rawPost(server, "/admin/api/keys/owner", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local owner = validOwner(body.owner_id)
    if owner == nil then
        return failure(res, 400, "Owner must be someone on the People list")
    end
    local current = auth.getKeyById(body.id)
    if current and current.program_id ~= nil then
        return failure(res, 403, "A coins key belongs to its program's manager; change the manager on the Programs page")
    end
    local updated, err = auth.setOwnerById(body.id, owner)
    if not updated then
        return failure(res, err == "invalid_id" and 400 or 404, "Key not found")
    end
    auditAs(ctx, "key.owner", updated, owner == "" and "unassigned" or ("admin #" .. owner))
    return {id = updated.id, owner_admin_id = updated.owner_admin_id}
end, {mutating = true, can = "assign_keys"}))

rawPost(server, "/admin/api/keys/reveal", adminOnly(function(req, res, ctx)
    local revealed = auth.revealKeyById(jsonBody(req).id)
    if not revealed then
        return failure(res, 404, "Key not found")
    end
    auditAs(ctx, "key.reveal", revealed)
    return {id = revealed.id, name = revealed.name, perms = revealed.perms, key = revealed.key}
end, {mutating = true, can = "reveal_keys"}))

rawGet(server, "/admin/api/requests", adminOnly(function(req, res, ctx)
    local params = url.parse_query(req:uri())
    local rows, limit = requestlog.list({
        owner = viewScope(ctx, "view_requests"),
        key = url.strip_quotes(params.key),
        status = url.strip_quotes(params.status),
        path = url.strip_quotes(params.path),
        before = url.strip_quotes(params.before),
        limit = url.strip_quotes(params.limit),
    })
    if not rows then
        return failure(res, 500, "Couldn't load requests")
    end
    local nextBefore = nil
    if #rows == limit then
        nextBefore = rows[#rows].id
    end
    return {requests = rows, next_before = nextBefore}
end, {can = "view_requests"}))

rawGet(server, "/admin/api/audit", adminOnly(function(_, res)
    local entries = admin.auditLog()
    if not entries then
        return failure(res, 500, "Couldn't load audit log")
    end
    return {entries = entries}
end, {can = "view_audit"}))

rawGet(server, "/admin/api/admins", adminOnly(function(_, res)
    local admins = admin.listAdmins()
    if not admins then
        return failure(res, 500, "Couldn't load admins")
    end
    return {admins = admins}
end, {can = "manage_people"}))

rawPost(server, "/admin/api/admins/create", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local name = admin.normalizeName(body.name)
    local email = admin.normalizeEmail(body.email)
    if not name or not email then
        return failure(res, 400, "A name and a valid email are required")
    end
    if not admin.isAssignableRole(body.role) then
        return failure(res, 400, ADMIN_ERRORS.invalid_role)
    end
    local created, err = admin.createAdmin(name, email, body.role)
    if not created then
        return failure(res, err == "email_taken" and 409 or 500, ADMIN_ERRORS[err] or "Failed to add person")
    end
    auditAs(ctx, "admin.create", nil, created.name .. " <" .. email .. "> as " .. created.role)
    return {id = created.id, name = created.name, role = created.role}
end, {mutating = true, can = "manage_people"}))

rawPost(server, "/admin/api/admins/role", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    if not admin.isAssignableRole(body.role) then
        return failure(res, 400, ADMIN_ERRORS.invalid_role)
    end
    local updated = admin.setRole(body.id, body.role)
    if not updated then
        return failure(res, 404, "Person not found (a superadmin's role can't be changed)")
    end
    auditAs(ctx, "admin.role", nil, updated.name .. ": " .. tostring(updated.old_role) .. " -> " .. updated.role)
    return {id = updated.id, name = updated.name, role = updated.role}
end, {mutating = true, can = "manage_people"}))

rawPost(server, "/admin/api/admins/rename", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local name = admin.normalizeName(body.name)
    if not name then
        return failure(res, 400, "A name is required")
    end
    local renamed = admin.renameAdmin(body.id, name)
    if not renamed then
        return failure(res, 404, "Person not found")
    end
    auditAs(ctx, "admin.rename", nil, "admin #" .. tostring(renamed.id) .. " -> " .. renamed.name)
    return {id = renamed.id, name = renamed.name}
end, {mutating = true, can = "manage_people"}))

rawPost(server, "/admin/api/admins/delete", adminOnly(function(req, res, ctx)
    local removed = admin.removeAdmin(jsonBody(req).id)
    if not removed then
        return failure(res, 404, "Person not found (a superadmin can't be removed)")
    end
    auditAs(ctx, "admin.delete", nil, removed.name)
    return {success = true, id = removed.id}
end, {mutating = true, can = "manage_people"}))

rawPost(server, "/admin/api/admins/emails/add", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local email = admin.normalizeEmail(body.email)
    if not email then
        return failure(res, 400, "A valid email is required")
    end
    local added, err = admin.addEmail(body.id, email)
    if not added then
        return failure(res, err == "email_taken" and 409 or 404, ADMIN_ERRORS[err] or "Person not found")
    end
    auditAs(ctx, "admin.email.add", nil, email .. " -> admin #" .. tostring(added.admin_id))
    return {email = added.email, admin_id = added.admin_id}
end, {mutating = true, can = "manage_people"}))

rawPost(server, "/admin/api/admins/emails/remove", adminOnly(function(req, res, ctx)
    local email = admin.normalizeEmail(jsonBody(req).email)
    if not email then
        return failure(res, 400, "A valid email is required")
    end
    local removed, err = admin.removeEmail(email)
    if not removed then
        return failure(res, 409, ADMIN_ERRORS[err] or "Couldn't remove that email")
    end
    auditAs(ctx, "admin.email.remove", nil, email .. " from admin #" .. tostring(removed.admin_id))
    return {success = true}
end, {mutating = true, can = "manage_people"}))

local COINS_SYNC_INTERVAL_MS = 10 * 60 * 1000
local COINS_SYNC_PAGE_SIZE = 500
local COINS_SYNC_MAX_PAGES = 20
local COINS_HISTORY_PAGE_SIZE = 50
local ADMIN_ENTRIES_PAGE_SIZE = 100
local MAX_PAID_NOTE_LENGTH = 300
local coinsSyncing = false

local function coinsError(res, status, code, message, extra)
    res:set_status_code(status)
    local body = {error = message, code = code}
    for key, value in pairs(extra or {}) do
        if key ~= "status" and key ~= "code" and key ~= "message" then
            body[key] = value
        end
    end
    return body
end

local function coinsCaller(req, res)
    local keyRow = auth.identify(req:headers().authorization)
    if not keyRow then
        return nil, nil, unauthorized(res)
    end
    if keyRow.program_id == nil then
        return nil, nil, coinsError(res, 403, "not_a_coins_key", "This key can't award or revoke coins")
    end
    local program = coins.programById(keyRow.program_id)
    if not program or program.archived_at then
        return nil, nil, coinsError(res, 403, "program_inactive", "This key's program is no longer active")
    end
    return keyRow, program
end

local function coinsInput(req)
    local input = {}
    for name, value in pairs(url.parse_query(req:uri())) do
        input[name] = url.strip_quotes(value)
    end
    for name, value in pairs(jsonBody(req)) do
        input[name] = value
    end
    return input
end

local function platformClub(data)
    if type(data) == "table" and type(data.club) == "table" then
        return data.club
    end
    return {}
end

local function coinsMovement(kind)
    return function(req, res)
        local keyRow, program, denied = coinsCaller(req, res)
        if not keyRow then
            return denied
        end
        local input, invalid = coins.validAward(coinsInput(req))
        if not input then
            return coinsError(res, 422, "invalid_request", invalid)
        end

        local send = kind == "revoke" and integration.revoke or integration.award
        local data, err, status = send({
            club = input.club,
            club_id = input.club_id,
            amount = input.amount,
            program = program.slug,
            program_name = program.name,
            external_id = input.external_id,
            reason = input.reason,
            dry_run = input.dry_run,
        })
        if not data then
            return coinsError(res, err.status, err.code, err.message, err)
        end

        local club = platformClub(data)
        if input.dry_run and data.duplicate ~= true then
            return {
                dry_run = true,
                club = {id = club.airtable_record_id or club.id, name = club.name},
                amount = kind == "revoke" and -input.amount or input.amount,
                balance_before = data.balance_before,
                balance_after = data.balance_after,
            }
        end

        local amount = math.abs(tonumber(data.amount) or input.amount)
        if kind == "revoke" then
            amount = -amount
        end
        local entry = {
            platform_entry_id = data.entry_id,
            program_id = program.id,
            key_id = keyRow.id,
            kind = kind,
            club_id = club.airtable_record_id,
            club_platform_id = club.id,
            club_name = club.name,
            amount = amount,
            reason = input.reason,
            external_id = input.external_id,
            created_at = data.created_at,
        }
        local recorded = tonumber(data.entry_id) and coins.recordEntry(entry)
        if not recorded then
            print({ error = "coins_record_failed", program = program.slug, external_id = input.external_id })
        end

        local answer = coins.publicEntry(recorded or {
            id = nil,
            kind = kind,
            external_id = input.external_id,
            club_id = club.airtable_record_id,
            club_name = club.name,
            amount = amount,
            reason = input.reason,
            created_at = data.created_at,
        })
        answer.given_after = data.given_after
        local applied = data.applied == true or data.revoked == true
        if applied then
            res:set_status_code(201)
        else
            res:set_status_code(status == 201 and 201 or 200)
            answer.already_done = true
        end
        return answer
    end
end

server:post("/coins/award", coinsMovement("award"))
server:post("/coins/revoke", coinsMovement("revoke"))

server:get("/coins/given", function(req, res)
    local keyRow, program, denied = coinsCaller(req, res)
    if not keyRow then
        return denied
    end
    local input = coinsInput(req)
    local club = input.club ~= "" and input.club or nil
    local clubId = input.club_id ~= "" and input.club_id or nil
    if (club == nil) == (clubId == nil) then
        return coinsError(res, 422, "invalid_request", "Send exactly one of club (the club's name) or club_id")
    end
    local data, err = integration.given(program.slug, club, clubId)
    if not data then
        return coinsError(res, err.status, err.code, err.message, err)
    end
    local found = platformClub(data)
    return {
        club = {id = found.airtable_record_id or found.id, name = found.name},
        awarded = data.awarded,
        revoked = data.revoked,
        given = data.given,
    }
end)

server:get("/coins/history", function(req, res)
    local keyRow, program, denied = coinsCaller(req, res)
    if not keyRow then
        return denied
    end
    local input = coinsInput(req)
    local rows = coins.listEntries(program.id, {club = input.club or input.club_id, before = input.cursor}, COINS_HISTORY_PAGE_SIZE)
    if not rows then
        return coinsError(res, 500, "history_unavailable", "Couldn't load the history")
    end
    local entries = {}
    for _, row in ipairs(rows) do
        table.insert(entries, coins.publicEntry(row))
    end
    local nextCursor = nil
    if #rows == COINS_HISTORY_PAGE_SIZE then
        nextCursor = rows[#rows].id
    end
    return {entries = entries, next_cursor = nextCursor}
end)

local function syncCoinEntries()
    if coinsSyncing or not integration.configured() then
        return
    end
    coinsSyncing = true
    local ok, err = pcall(function()
        for _, program in ipairs(coins.programsToSync() or {}) do
            local after = tonumber(program.synced_after) or 0
            for _ = 1, COINS_SYNC_MAX_PAGES do
                local data = integration.entries(program.slug, string.format("%d", after), COINS_SYNC_PAGE_SIZE)
                if not data or type(data.entries) ~= "table" then
                    break
                end
                for _, entry in ipairs(data.entries) do
                    local entryId = tonumber(entry.id)
                    if entryId and type(entry.external_id) == "string" and entry.external_id ~= "" then
                        local club = type(entry.club) == "table" and entry.club or {}
                        local kind = entry.type == "program_revoke" and "revoke" or "award"
                        local amount = math.abs(tonumber(entry.amount) or 0)
                        coins.recordEntry({
                            platform_entry_id = string.format("%d", entryId),
                            program_id = program.id,
                            kind = kind,
                            club_id = club.airtable_record_id,
                            club_platform_id = club.id,
                            club_name = club.name,
                            amount = kind == "revoke" and -amount or amount,
                            reason = coins.stripProgramPrefix(entry.reason, program.name),
                            external_id = entry.external_id,
                            created_at = entry.created_at,
                        })
                        if entryId > after then
                            after = entryId
                        end
                    end
                end
                coins.setSyncedAfter(program.id, string.format("%d", after))
                local nextAfter = tonumber(data.next_after)
                if not nextAfter then
                    break
                end
                if nextAfter > after then
                    after = nextAfter
                end
            end
        end
    end)
    coinsSyncing = false
    if not ok then
        print({ error = "coins_sync_failed", message = tostring(err) })
    end
end

local PROGRAM_ERRORS = {
    slug_taken = "Another program already uses that slug",
    key_exists = "This program already has a key. Rotate it instead.",
}

local function adminProgram(res, id)
    local program = coins.getProgram(id)
    if not program then
        return nil, failure(res, 404, "Program not found")
    end
    return program
end

local function programDetail(program)
    return program.name .. " (" .. program.slug .. ")"
end

rawGet(server, "/admin/api/coins/status", adminOnly(function()
    local status = integration.status
    return {
        configured = integration.configured(),
        last_success_at = status.last_success_at,
        last_error = status.last_error,
        last_error_at = status.last_error_at,
    }
end, {can = "manage_programs"}))

rawPost(server, "/admin/api/coins/test", adminOnly(function(_, res, ctx)
    local data, err = integration.entries("connection-test", "0", 1)
    auditAs(ctx, "coins.test", nil, data and "connected" or err.message)
    if not data then
        return failure(res, err.status == 503 and 503 or 502, err.message)
    end
    return {success = true}
end, {mutating = true, can = "manage_programs"}))

rawGet(server, "/admin/api/programs", adminOnly(function(_, res)
    local programs = coins.listPrograms()
    if not programs then
        return failure(res, 500, "Couldn't load programs")
    end
    return {programs = programs}
end, {can = "manage_programs"}))

rawGet(server, "/admin/api/programs/get", adminOnly(function(req, res)
    local program, missing = adminProgram(res, url.strip_quotes(url.parse_query(req:uri()).id))
    if not program then
        return missing
    end
    return {program = program}
end, {can = "manage_programs"}))

rawPost(server, "/admin/api/programs/create", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local fields, invalid = coins.programFields(body, true)
    if not fields then
        return failure(res, 400, invalid)
    end
    if validOwner(fields.manager_id) == nil then
        return failure(res, 400, "Pick the manager from the People list")
    end
    local created, err = coins.createProgram(fields, ctx.real.id)
    if not created then
        return failure(res, err == "slug_taken" and 409 or 500, PROGRAM_ERRORS[err] or "Couldn't create the program")
    end
    auditAs(ctx, "program.create", nil, programDetail(created) .. ", approved by " .. fields.poc)
    return {id = created.id, slug = created.slug, name = created.name}
end, {mutating = true, can = "manage_programs"}))

rawPost(server, "/admin/api/programs/update", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local program, missing = adminProgram(res, body.id)
    if not program then
        return missing
    end
    local fields, invalid = coins.programFields(body, false)
    if not fields then
        return failure(res, 400, invalid)
    end
    if validOwner(fields.manager_id) == nil then
        return failure(res, 400, "Pick the manager from the People list")
    end
    local updated = coins.updateProgram(program.id, fields)
    if not updated then
        return failure(res, 500, "Couldn't save the program")
    end
    if not sameId(program.manager_admin_id, updated.manager_admin_id) then
        auth.setProgramKeyOwner(program.id, fields.manager_id)
    end
    auditAs(ctx, "program.update", nil, programDetail(updated))
    return {id = updated.id}
end, {mutating = true, can = "manage_programs"}))

rawPost(server, "/admin/api/programs/archive", adminOnly(function(req, res, ctx)
    local program, missing = adminProgram(res, jsonBody(req).id)
    if not program then
        return missing
    end
    local archived = coins.archiveProgram(program.id)
    if not archived then
        return failure(res, 409, "This program is already archived")
    end
    auth.deleteProgramKey(program.id)
    auditAs(ctx, "program.archive", nil, programDetail(archived) .. ", key deleted")
    return {success = true}
end, {mutating = true, can = "manage_programs"}))

rawPost(server, "/admin/api/programs/key", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local program, missing = adminProgram(res, body.id)
    if not program then
        return missing
    end
    if program.archived_at then
        return failure(res, 409, "Archived programs can't have a key")
    end
    local access = body.access
    if access == "" then
        access = nil
    end
    if access ~= nil and not auth.isDelegablePerms(access) then
        return failure(res, 400, "Extra access must be read or write")
    end
    local created, err = auth.createProgramKey(program.name .. " (coins)", program.id, program.manager_admin_id, ctx.real.id, access)
    if not created then
        return failure(res, err == "key_exists" and 409 or 500, PROGRAM_ERRORS[err] or "Couldn't create the key")
    end
    auditAs(ctx, "key.create", created, "coins key for " .. programDetail(program) .. (access and (" with " .. access .. " access") or ""))
    return {id = created.id, name = created.name, perms = created.perms, key = created.key}
end, {mutating = true, can = "manage_programs"}))

rawPost(server, "/admin/api/programs/key/rotate", adminOnly(function(req, res, ctx)
    local program, missing = adminProgram(res, jsonBody(req).id)
    if not program then
        return missing
    end
    local existing = auth.programKey(program.id)
    if not existing then
        return failure(res, 404, "This program has no key yet")
    end
    local rotated = auth.rotateKeyById(existing.id)
    if not rotated then
        return failure(res, 500, "Couldn't rotate the key")
    end
    auditAs(ctx, "key.rotate", rotated, "coins key for " .. programDetail(program))
    return {id = rotated.id, name = rotated.name, perms = rotated.perms, key = rotated.key}
end, {mutating = true, can = "manage_programs"}))

rawGet(server, "/admin/api/programs/entries", adminOnly(function(req, res)
    local params = url.parse_query(req:uri())
    local program, missing = adminProgram(res, url.strip_quotes(params.id))
    if not program then
        return missing
    end
    local rows = coins.listEntries(program.id, {
        status = url.strip_quotes(params.status),
        club = url.strip_quotes(params.club),
        from = url.strip_quotes(params.from),
        to = url.strip_quotes(params.to),
        before = url.strip_quotes(params.before),
    }, ADMIN_ENTRIES_PAGE_SIZE)
    if not rows then
        return failure(res, 500, "Couldn't load entries")
    end
    local nextBefore = nil
    if #rows == ADMIN_ENTRIES_PAGE_SIZE then
        nextBefore = rows[#rows].id
    end
    return {program = program, entries = rows, next_before = nextBefore}
end, {can = "manage_programs"}))

rawPost(server, "/admin/api/programs/paid", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local program, missing = adminProgram(res, body.id)
    if not program then
        return missing
    end
    local note = type(body.note) == "string" and body.note:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if #note > MAX_PAID_NOTE_LENGTH then
        return failure(res, 400, "The note can be at most " .. MAX_PAID_NOTE_LENGTH .. " characters")
    end
    local entryIds = type(body.entry_ids) == "table" and body.entry_ids or {}
    local result = coins.markPaid(program.id, entryIds, body.all_owed == true, ctx.email, note)
    if not result then
        return failure(res, 500, "Couldn't mark those as paid")
    end
    if result.count > 0 then
        auditAs(ctx, "coins.paid", nil, programDetail(program) .. ": " .. result.count .. " rows, " ..
            result.coins .. " coins" .. (note ~= "" and (", " .. note) or ""))
    end
    return result
end, {mutating = true, can = "manage_programs"}))

rawPost(server, "/admin/api/programs/owed", adminOnly(function(req, res, ctx)
    local body = jsonBody(req)
    local program, missing = adminProgram(res, body.id)
    if not program then
        return missing
    end
    local entryIds = type(body.entry_ids) == "table" and body.entry_ids or {}
    local result = coins.markOwed(program.id, entryIds)
    if not result then
        return failure(res, 500, "Couldn't mark those as owed")
    end
    if result.count > 0 then
        auditAs(ctx, "coins.unpaid", nil, programDetail(program) .. ": " .. result.count .. " rows, " .. result.coins .. " coins")
    end
    return result
end, {mutating = true, can = "manage_programs"}))

rawGet(server, "/admin/api/programs/export", adminOnly(function(req, res)
    local params = url.parse_query(req:uri())
    local program, missing = adminProgram(res, url.strip_quotes(params.id))
    if not program then
        return missing
    end
    local csv = coins.entriesCsv(program.id, {
        status = url.strip_quotes(params.status),
        club = url.strip_quotes(params.club),
        from = url.strip_quotes(params.from),
        to = url.strip_quotes(params.to),
    })
    if not csv then
        return failure(res, 500, "Couldn't export entries")
    end
    res:set_header("Content-Type", "text/csv; charset=utf-8")
    res:set_header("Content-Disposition", 'attachment; filename="' .. program.slug .. '-coins.csv"')
    return csv
end, {can = "manage_programs"}))

db.migrate()
pruneExpiredData()
local intervalOk, intervalErr = pcall(function()
    astraTasks.spawn_interval(refreshClubsSnapshot, CLUBS_REFRESH_INTERVAL_MS)
end)
if not intervalOk then
    print({ error = "clubs_refresh_interval_failed", message = tostring(intervalErr) })
end
local warmupOk, warmupErr = pcall(function()
    astraTasks.spawn_task(refreshClubsSnapshot)
end)
if not warmupOk then
    print({ error = "clubs_snapshot_warmup_failed", message = tostring(warmupErr) })
end
local coinsSyncOk, coinsSyncErr = pcall(function()
    astraTasks.spawn_interval(syncCoinEntries, COINS_SYNC_INTERVAL_MS)
end)
if not coinsSyncOk then
    print({ error = "coins_sync_interval_failed", message = tostring(coinsSyncErr) })
end
local logFlushOk, logFlushErr = pcall(function()
    astraTasks.spawn_interval(requestlog.flush, REQUEST_LOG_FLUSH_INTERVAL_MS)
end)
if logFlushOk then
    requestlog.flushInBackground()
else
    print({ error = "request_log_flush_interval_failed", message = tostring(logFlushErr) })
end

server.port = os.getenv("PORT")
server.hostname = os.getenv("HOST")
print("Server running on port " .. server.port .. " at " .. server.hostname)
server:run()
