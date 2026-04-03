require("socket")
require("strings")
local https = require("ssl.https")
local json = require("parse")
local sha = require("sha2")

local search_endpoint = "https://api.whereisdi.com/items/di_location?fields=date_created,location.*&sort=-date_created&limit=1&filter[server][_eq]="
local location_endpoint = "https://api.whereisdi.com/items/di_location"
local user_endpoint = "https://api.whereisdi.com/users"
local mireu_endpoint = "https://api.whereisdi.com/items/di_location?fields=date_created&sort=-date_created&limit=1&filter[location][_in]=00000031000001200000000000000003,00000031000001210000000100000003,00000031000001230000000200000003&filter[server][_eq]="
local debug = false

local function dump(o)
    if type(o) == 'table' then
       local s = '{ '
       for k,v in pairs(o) do
          if type(k) ~= 'number' then k = '"'..k..'"' end
          s = s .. '['..k..'] = ' .. dump(v) .. ','
       end
       return s .. '} '
    else
       return tostring(o)
    end
 end

local M = { }

function M.login(player, server_id, server_name, async_https)
    local user = sha.sha256(player.."@"..server_name)
    local player_hash = string.sub(user, 1, 42)
    local token = sha.sha256(user)
    local body = '{"first_name":"Player '..player_hash..'", "server":"'..server_id..'", "email":"'..user..'", "token":"'..token..'", "role":"8a1a1e19-4eb4-4779-8c1a-4024f40ed4b4"}'
    
    post(user_endpoint, "", body, async_https)
end

function M.get_di_location(server)
    local message = ''
    local timestamp = 0
    local endpoint = search_endpoint..server

    local code, body = get(endpoint)

    if code == 200 then
        local result = json.parse(body)
        result = result.data
        if next(result) ~= nil then
            -- Not Nil
            result = result[1]
            local age = request_age(result["date_created"])
            local max_age = result["location"]["max_age"]

            if age > max_age then
                message = "Location unknown (no recent data received)"
            else
                message = result["location"]["en_us"]
                timestamp = convert_to_timestamp(result["date_created"])
            end
        else -- Nil
            message = "No location results available."
        end
    else -- not 200
        message = "Unable to contact location server."
    end

    return message, timestamp;
end

function M.get_mireu(server)
    local message = ''
    local endpoint = mireu_endpoint..server
    
    local code, body = get(endpoint)

    if code == 200 then
        local result = json.parse(body)
        result = result.data
        if next(result) ~= nil then
            -- Not Nil
            result = result[1]
            local age = request_age(result["date_created"])

            -- Convert to time stamp
            message = "Mireu last defeated "..disp_time(age).." ago."
        else -- Nil
            message = "Unable to get last Mireu death time."
        end
    else -- not 200
        message = "Unable to contact location server."
    end

    return message;
end

function M.post_di_location(player, server, location, async_https)
    local user = sha.sha256(player.."@"..res.servers[server].name)
    local player_hash = string.sub(user, 1, 42)
    local token = sha.sha256(user)
    location = location:gsub("%W","")
    local body = '{"player":"Player '..player_hash..'", "server":"'..server..'", "location":"'..location..'"}'

    post(location_endpoint, token, body, async_https)
end

-- API Functions

function get(url)
    local body, code, headers, status = https.request(url)
    return code, body    
end

function post(endpoint, token, body, async_https)
    if debug then
        log("Body: "..body)
    end

    endpoint_header = {
        ["User-Agent"] = "whereisdi/".._addon.version,
        ["Content-Type"] = "application/json",
        ["Content-Length"] = tostring(body:len()),
    };

    if token ~= nil then
        endpoint_header["Authorization"] = "Bearer "..token
    end

    local res, code, response_headers = async_https.request(endpoint,
    {
        method = "POST";
        headers = endpoint_header;
        body = body;
        on_success = function(status, headers, body)
            if debug then
                log("Status: "..status)
                log("Response Body: "..body)
            end
        end,
        on_error = function(err)
            log("Request failed:", err)
        end,        
    })
end

function convert_to_timestamp(date)
    local request = date
    local pattern = "(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):(%d+)%.(%d+)"
    local xyear, xmonth, xday, xhour, xminute, xseconds, xmillies, xoffset = request:match(pattern)
    local convertedTimestamp = os.time({year = xyear, month = xmonth, day = xday, hour = xhour, min = xminute, sec = xseconds})
    local timezone = os.date('%z')
    local signum, hours, minutes = timezone:match '([+-])(%d%d)(%d%d)'

    if signum == '+' then
        convertedTimestamp = convertedTimestamp + (hours * 60 * 60) + (minutes * 60)
    else
        convertedTimestamp = convertedTimestamp - (hours * 60 * 60) - (minutes * 60)
    end

    return convertedTimestamp
end

function request_age(r_date)
    local convertedTimestamp = convert_to_timestamp(r_date)
    local now = os.time()

    return os.difftime(now, convertedTimestamp)
end

function disp_time(time)
    local days = math.floor(time/86400)
    local hours = math.floor(math.mod(time, 86400)/3600)
    local minutes = math.floor(math.mod(time,3600)/60)
    local seconds = math.floor(math.mod(time,60))
    return string.format("%d days, %d hours, %d minutes, %d seconds", days, hours, minutes, seconds)
end  

return M
