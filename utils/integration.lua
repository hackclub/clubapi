local http = require("http")
local json = require("serde").json

local integration = {}

local DEFAULT_URL = "https://clubs.hackclub.com"

integration.status = {
	last_success_at = nil,
	last_error = nil,
	last_error_at = nil,
	token_expires_at = nil,
}

local function baseUrl()
	local configured = os.getenv("PLATFORM_API_URL")
	if not configured or configured == "" then
		configured = DEFAULT_URL
	end
	return (configured:gsub("/+$", "")) .. "/api/integrations/v1"
end

local function token()
	local secret = os.getenv("PLATFORM_API_TOKEN")
	if secret and secret ~= "" then
		return secret
	end
	return nil
end

local function urlEncode(value)
	return (tostring(value):gsub("[^%w%-%._~]", function(c)
		return string.format("%%%02X", string.byte(c))
	end))
end

local function query(params)
	local parts = {}
	for _, pair in ipairs(params) do
		if pair[2] ~= nil and pair[2] ~= "" then
			table.insert(parts, urlEncode(pair[1]) .. "=" .. urlEncode(pair[2]))
		end
	end
	if #parts == 0 then
		return ""
	end
	return "?" .. table.concat(parts, "&")
end

local function now()
	return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function noteFailure(message)
	integration.status.last_error = message
	integration.status.last_error_at = now()
end

local function headerValue(res, name)
	local ok, headers = pcall(function()
		return res:headers()
	end)
	if not ok or type(headers) ~= "table" then
		return nil
	end
	for key, value in pairs(headers) do
		if type(key) == "string" and key:lower() == name then
			if type(value) == "table" then
				value = value[1]
			end
			if type(value) == "string" and value ~= "" then
				return value
			end
		end
	end
	return nil
end

local UNAVAILABLE = {
	status = 503,
	code = "coins_unavailable",
	message = "Coins aren't available right now. HQ has been told; try again later.",
}

local UNREACHABLE = {
	status = 502,
	code = "platform_unreachable",
	message = "Couldn't reach the Clubs platform. Send the same request again with the same external_id.",
}

function integration.configured()
	return token() ~= nil
end

local function call(method, path, body)
	local secret = token()
	if not secret then
		return nil, {
			status = 503,
			code = "coins_unavailable",
			message = "Coins aren't set up on clubapi yet.",
		}
	end

	local request = {
		url = baseUrl() .. path,
		method = method,
		headers = {
			["Authorization"] = "Bearer " .. secret,
			["Accept"] = "application/json",
		},
	}
	if body ~= nil then
		request.headers["Content-Type"] = "application/json"
		request.body = json.encode(body)
	end

	local ok, res = pcall(function()
		return http.request(request):execute()
	end)
	if not ok or not res then
		noteFailure("request failed: " .. tostring(res))
		return nil, UNREACHABLE
	end

	local expires = headerValue(res, "x-token-expires-at")
	if expires then
		integration.status.token_expires_at = expires
	end

	local status = res:status_code()
	local decoded, data = pcall(function()
		local text = res:body() and res:body():text() or ""
		return json.decode(text)
	end)
	if not decoded or type(data) ~= "table" then
		data = nil
	end

	if status >= 200 and status < 300 then
		if not data then
			noteFailure("status " .. status .. " with a body that isn't JSON")
			return nil, UNREACHABLE
		end
		integration.status.last_success_at = now()
		return data, nil, status
	end

	local err = data and type(data.error) == "table" and data.error or {}
	if status == 401 or status == 403 then
		noteFailure("platform refused the token (" .. status .. " " .. tostring(err.code) .. ")")
		return nil, UNAVAILABLE
	end
	if status == 429 then
		noteFailure("rate limited by the platform")
		return nil, {
			status = 429,
			code = "rate_limited",
			message = "Too many coin requests right now. Wait a moment and send the same request again.",
		}
	end
	if status >= 500 or not data then
		noteFailure("platform answered " .. status)
		return nil, UNREACHABLE
	end

	local failure = {
		status = status,
		code = type(err.code) == "string" and err.code or "platform_error",
		message = type(err.message) == "string" and err.message or ("The Clubs platform answered " .. status),
	}
	for key, value in pairs(data) do
		if key ~= "error" then
			failure[key] = value
		end
	end
	return nil, failure
end

function integration.award(body)
	return call("POST", "/coins/awards", body)
end

function integration.revoke(body)
	return call("POST", "/coins/revokes", body)
end

function integration.given(program, clubName, clubId)
	return call("GET", "/coins/given" .. query({ { "program", program }, { "club", clubName }, { "club_id", clubId } }))
end

function integration.entries(program, after, limit)
	return call("GET", "/coins/entries" .. query({
		{ "program", program },
		{ "after", tostring(after or 0) },
		{ "limit", tostring(limit or 200) },
	}))
end

function integration.lookup(clubName, clubId)
	return call("GET", "/clubs/lookup" .. query({ { "name", clubName }, { "id", clubId } }))
end

return integration
