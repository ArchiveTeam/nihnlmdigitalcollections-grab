local urlparse = require("socket.url")
local http = require("socket.http")
local cjson = require("cjson")
local utf8 = require("utf8")
local basexx = require("basexx")
local openssl_digest = require("openssl.digest")

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local concurrency = tonumber(os.getenv("concurrency"))
local cookie_file = os.getenv("cookie_file")

math.randomseed(os.time())

local item_type = nil
local item_name = nil
local item_value = nil

local url_count = 0
local tries = 0
local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local logged_response = false
local status_code = 0

local discovered_outlinks = {}
local discovered_items = {}
local bad_items = {}
local ids = {}

local retry_url = false
local context = {}

local item_patterns = {
  ["^https?://(collections%.nlm%.nih%.gov/captions/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/dc/.*%-pgimg%-[0-9]+)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/docpdfview/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/ext/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/guidance/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/install/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/jpg/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/jp2/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/master/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/mp3/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/mp4/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/ocr/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/pdf/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/pdfdownload/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/pdfview/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/preview/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/readme/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/screenshots/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/thumb/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/transcript/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/txt/.*)$"]="asset",
  ["^https?://(collections%.nlm%.nih%.gov/vtt/.*)$"]="asset",
  ["^https?://(iiif%.nlm%.nih%.gov/iiif/2/nlm:nlmuid%-[0-9a-zA-Z:_%-]+)"]="asset",
  ["^https?://collections%.nlm%.nih%.gov.-(nlm:nlmuid%-[0-9a-zA-Z:_%-]+)"]="id"
}

abort_item = function(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if not bad_items[item] then
    io.stdout:write("Aborting item " .. item .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

kill_grab = function(item)
  io.stdout:write("Aborting crawling.\n")
  io.stdout:flush()
  killgrab = true
end

read_file = function(file)
  if file then
    local f = assert(io.open(file, "rb"))
    local data = f:read("*all")
    f:close()
    return data
  else
    return ""
  end
end

processed = function(url)
  if downloaded[url] or addedtolist[url] then
    return true
  end
  return false
end

discover_item = function(target, item)
  if item ~= item_name and not target[item] then
    target[item] = true
    return true
  end
  return false
end

url_encode = function(value)
  return string.gsub(value, "([^0-9a-zA-Z%-_%.~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end)
end

percent_encode_url = function(newurl)
  return string.gsub(newurl, "(.)", function(c)
    local b = string.byte(c)
    if b < 32 or b > 126 then
      return string.format("%%%02X", b)
    end
    return c
  end)
end

find_item = function(url)
  local decoded = urlparse.unescape(url)
  local found = nil
  for pattern, name in pairs(item_patterns) do
    local value = string.match(decoded, pattern)
    if value then
      if name == "asset" then
        return {
          ["value"]=url_encode(value),
          ["type"]=name
        }
      end
      found = {
        ["value"]=value,
        ["type"]=name
      }
    end
  end
  return found
end

set_item = function(url)
  if ids[string.lower(url)] then
    return nil
  end
  local found = find_item(url)
  if found then
    local new_item_type = found["type"]
    local new_item_value = found["value"]
    local new_item_name = new_item_type .. ":" .. new_item_value
    if new_item_name ~= item_name then
      ids = {}
      context = {
        ["digests"]={},
        ["warc_digests"]={}
      }
      item_value = new_item_value
      item_type = new_item_type
      ids[string.lower(url)] = true
      abortgrab = false
      tries = 0
      retry_url = false
      item_name = new_item_name
      print("Archiving item " .. item_name)
    end
  end
end

allowed = function(url, parenturl)
  local lower = string.lower(url)
  if ids[lower] then
    return true
  end

  if (
    item_type == "id"
    and string.match(item_value, "%-img$")
    and string.gsub(lower, "^http://", "https://") == "https://collections.nlm.nih.gov/jpg/" .. string.lower(item_value)
  ) then
    return false
  end

  local found = find_item(url)
  if parenturl
    and (status_code == 301 or status_code == 302)
    and processed(parenturl)
    and (
      item_type == "asset"
      or string.match(lower, "^https?://collections%.nlm%.nih%.gov[/%?:]")
      or string.match(lower, "^https?://resource%.nlm%.nih%.gov[/%?:]")
    ) then
    if found and found["type"] == "id" then
      discover_item(discovered_items, "id:" .. found["value"])
    end
    return true
  elseif found then
    local new_item = found["type"] .. ":" .. found["value"]
    if new_item ~= item_name then
      discover_item(discovered_items, new_item)
      return false
    end
    return true
  end

  local host = string.match(lower, "^https?://([^/%?:]+)")
  if host
    and host ~= "collections.nlm.nih.gov"
    and host ~= "catalog.nlm.nih.gov"
    and host ~= "iiif.nlm.nih.gov"
    and host ~= "resource.nlm.nih.gov"
    and host ~= "wsearch.nlm.nih.gov" then
    discover_item(discovered_outlinks, string.match(percent_encode_url(url), "^([^%s]+)"))
  end

  return false
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

decode_codepoint = function(newurl)
  newurl = string.gsub(
    newurl, "\\[uU]([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])",
    function(s)
      return utf8.char(tonumber(s, 16))
    end
  )
  return newurl
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}
  local html = nil

  downloaded[url] = true

  if abortgrab then
    return {}
  end

  local function check(newurl, headers, body_data, method)
    if not newurl then
      newurl = ""
    end
    if not string.match(newurl, "^https?://") then
      return nil
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "[%s\\]") then
      return nil
    end
    local origurl = url
    if string.len(url) == 0
      or string.len(newurl) == 0 then
      return nil
    end
    local url = string.match(newurl, "^([^#]+)")
    local url_ = url
    while string.match(url_, "&amp;") do
      url_ = string.gsub(url_, "&amp;", "&")
    end
    local key = (method or "GET") .. "\0" .. url_ .. "\0" .. tostring(body_data)
    if not processed(key)
      and (body_data or not processed(url_))
      and allowed(url_, origurl) then
      headers = headers or {}
      if context["waf_token"]
        and string.match(url_, "^https?://collections%.nlm%.nih%.gov[/%?:]") then
        headers["Cookie"] = "aws-waf-token=" .. context["waf_token"]
      end
      local url_data = {
        url=url_,
        headers=headers
      }
      if body_data then
        url_data["body_data"] = body_data
        url_data["method"] = method or "POST"
      end
      table.insert(urls, url_data)
      addedtolist[key] = true
      if not body_data then
        addedtolist[url_] = true
        addedtolist[url] = true
      end
      return true
    end
  end

  local function checknewurl(newurl)
    if not newurl then
      newurl = ""
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^https?:////") then
      check(string.gsub(newurl, ":////", "://"))
    elseif string.match(newurl, "^https?://") then
      check(newurl)
    elseif string.match(newurl, "^https?:\\/\\?/") then
      check(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^\\/\\/") then
      checknewurl(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^//") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^\\/") then
      checknewurl(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^/") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^%.%./") then
      if string.match(url, "^https?://[^/]+/[^/]+/") then
        check(urlparse.absolute(url, newurl))
      else
        checknewurl(string.match(newurl, "^%.%.(/.+)$"))
      end
    elseif string.match(newurl, "^%./") then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function checknewshorturl(newurl)
    if not newurl then
      newurl = ""
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "^%?") then
      check(urlparse.absolute(url, newurl))
    elseif not (
      string.match(newurl, "^https?:\\?/\\?//?/?")
      or string.match(newurl, "^[/\\]")
      or string.match(newurl, "^%./")
      or string.match(newurl, "^[jJ]ava[sS]cript:")
      or string.match(newurl, "^[mM]ail[tT]o:")
      or string.match(newurl, "^vine:")
      or string.match(newurl, "^android%-app:")
      or string.match(newurl, "^ios%-app:")
      or string.match(newurl, "^data:")
      or string.match(newurl, "^irc:")
      or string.match(newurl, "^%${")
    ) then
      check(urlparse.absolute(url, newurl))
    end
  end

  if url == context["waf_url"] and not context["waf_token"] then
    check(context["waf_script_url"])
    return urls
  end
  if url == context["waf_script_url"] and status_code == 200 then
    context["waf_script"] = read_file(file)
    check(context["waf_inputs_url"])
    return urls
  end
  if url == context["waf_inputs_url"] and status_code == 200 then
    local script_file = item_dir .. "/" .. warc_file_base .. ".js"
    local output_file = assert(io.open(script_file, "wb"))
    output_file:write([[
window = new (require("jsdom").JSDOM)("", {
  runScripts: "outside-only",
  url: ]] .. cjson.encode(context["waf_url"]) .. [[,
}).window;
window.crypto.subtle = require("crypto").webcrypto.subtle;
window.fetch = (url, { body }) => (
  console.log(JSON.stringify({ fields: Array.from(body), url })),
  window.close()
);
window.eval(]] .. cjson.encode(context["waf_script"] .. "\nAwsWafIntegration.getToken()") .. [[);]])
    output_file:close()
    context["waf_script"] = nil
    local process = assert(io.popen("timeout 30 node " .. script_file .. " 2>/dev/null"))
    local request = cjson.decode(string.match(process:read("*all"), "^[^\n]+"))
    process:close()
    os.remove(script_file)
    local boundary = "----geckoformboundary"
    for _ = 1, 32 do
      boundary = boundary .. string.format("%x", math.random(0, 15))
    end
    local body = ""
    for _, field in ipairs(request["fields"]) do
      body = body .. "--" .. boundary .. "\r\n"
        .. "Content-Disposition: form-data; name=\"" .. field[1] .. "\"\r\n\r\n"
        .. field[2] .. "\r\n"
    end
    body = body .. "--" .. boundary .. "--\r\n"
    local verify_url = request["url"]
    context["waf_verify_url"] = verify_url
    ids[string.lower(verify_url)] = true
    check(
      verify_url,
      {
        ["Content-Type"]="multipart/form-data; boundary=" .. boundary,
        ["Origin"]=string.match(context["waf_url"], "^(https?://[^/]+)"),
        ["Referer"]=context["waf_url"]
      },
      body
    )
    return urls
  end
  if url == context["waf_verify_url"] and status_code == 200 then
    local token = cjson.decode(read_file(file))["token"]
    if not token then
      error("No token found.")
    end
    context["waf_token"] = token
    check(context["waf_url"], nil, "", "GET")
    return urls
  end

  if item_type == "asset" and status_code == 200 then
    local newurl = string.gsub(url, "^http://collections%.nlm%.nih%.gov/", "https://collections.nlm.nih.gov/")
    ids[string.lower(newurl)] = true
    check(newurl)
    if string.match(url, "^https?://iiif%.nlm%.nih%.gov/iiif/2/.+/info%.json") then
      local json = cjson.decode(read_file(file))
      local base = json["@id"]
      if type(base) ~= "string"
        or not string.match(base, "^https?://iiif%.nlm%.nih%.gov/iiif/2/") then
        abort_item()
        return urls
      end
      base = string.gsub(base, "/$", "")
      local identifier = string.match(base, "^https?://iiif%.nlm%.nih%.gov/iiif/2/(nlm:nlmuid%-[0-9a-zA-Z:_%-]+)$")
      if identifier then
        local routes = {
          "jp2",
          "jpg",
          "thumb"
        }
        local page = string.match(identifier, "%-pgimg%-[0-9]+$")
        if page then
          table.insert(routes, "dc")
          table.insert(routes, "ocr")
        end
        for _, route in ipairs(routes) do
          local representation = "https://collections.nlm.nih.gov/" .. route .. "/" .. identifier
          if route == "jpg" then
            ids[string.lower(representation)] = true
          end
          check(representation)
        end
      end
      local width = json["width"]
      local height = json["height"]
      local images = {
        base .. "/full/90,/0/default.jpg",
        base .. "/full/200,/0/default.jpg",
        base .. "/full/full/0/default.jpg",
        base .. "/full/1000,1000/0/default.jpg"
      }
      for _, size in ipairs(json["sizes"] or {}) do
        table.insert(images, base .. "/full/" .. size["width"] .. ",/0/default.jpg")
      end
      local limit_width, limit_height = width, height
      if width > 1000 or height > 1000 then
        if width > height then
          limit_width = 1000
          limit_height = math.floor(height * 1000 / width)
        else
          limit_width = math.floor(width * 1000 / height)
          limit_height = 1000
        end
      end
      table.insert(images, base .. "/full/" .. limit_width .. "," .. limit_height .. "/0/default.jpg")
      for _, tile in ipairs(json["tiles"] or {}) do
        local tile_width = tile["width"]
        local tile_height = tile["height"] or tile_width
        for _, scale in ipairs(tile["scaleFactors"]) do
          for y = 0, height - 1, tile_height * scale do
            for x = 0, width - 1, tile_width * scale do
              local area_width = math.min(tile_width * scale, width - x)
              local area_height = math.min(tile_height * scale, height - y)
              table.insert(
                images,
                base .. "/" .. x .. "," .. y .. "," .. area_width .. "," .. area_height
                  .. "/" .. math.max(1, math.floor(area_width / scale)) .. ","
                  .. math.max(1, math.floor(area_height / scale)) .. "/0/default.jpg"
              )
            end
          end
        end
      end
      for _, image in ipairs(images) do
        check(image)
      end
    end
    return urls
  end

  if allowed(url) and status_code == 200 then
    html = read_file(file)
    if string.match(url, "^https?://collections%.nlm%.nih%.gov/bookviewer%?PID=nlm:nlmuid%-[0-9a-zA-Z:_%-]+$") then
      check((string.gsub(url, "PID=nlm:", "PID=nlm%%3A")))
    end
    local base = "https://collections.nlm.nih.gov/catalog/" .. item_value
    for _, suffix in ipairs({".json", ".xml", ".dc_xml", ".oai_dc_xml"}) do
      check(base .. suffix)
    end
    local nlmuid = string.match(item_value, "^nlm:nlmuid%-(.+)%-[a-z]+$")
    local resolver = "http://resource.nlm.nih.gov/" .. nlmuid
    ids[string.lower(resolver)] = true
    check(resolver)
    local search = "https://wsearch.nlm.nih.gov/ws/query?db=digitalCollections&term=" .. url_encode("dc:identifier:" .. nlmuid) .. "&retmax=10"
    ids[string.lower(search)] = true
    check(search)
    check("https://collections.nlm.nih.gov/dc/" .. item_value)
    check("https://collections.nlm.nih.gov/thumb/" .. item_value)
    if string.match(item_value, "%-leaf$") then
      check("https://collections.nlm.nih.gov/bookviewer?PID=" .. item_value)
      check("https://collections.nlm.nih.gov/iiif/" .. item_value .. "/manifest")
    elseif string.match(item_value, "%-img$") then
      check("https://iiif.nlm.nih.gov/iiif/2/" .. item_value)
    elseif string.match(item_value, "%-pdf$") then
      check("https://collections.nlm.nih.gov/preview/" .. item_value)
    end
    if string.match(url, "^https?://collections%.nlm%.nih%.gov/iiif/.+/manifest") then
      if string.match(url, "/manifest$") then
        check(url .. ".json")
      end
      local json = cjson.decode(html)
      for _, sequence in ipairs(json["sequences"] or {}) do
        for _, canvas in ipairs(sequence["canvases"] or {}) do
          for _, image in ipairs(canvas["images"] or {}) do
            local service = image["resource"] and image["resource"]["service"]
            if service and service["@id"] then
              check(service["@id"])
            elseif service then
              for _, entry in ipairs(service) do
                if entry["@id"] then
                  check(entry["@id"])
                end
              end
            end
          end
        end
      end
      return urls
    end
    local file_url = string.match(url, "^https?://collections%.nlm%.nih%.gov/pdfjs/web/viewer%.html%?.*file=([^&]+)")
    if file_url then
      checknewurl(urlparse.unescape(file_url))
      return urls
    end
    for _, element in ipairs({"struct", "structOH"}) do
      local structure = string.match(html, "%$%([\"']#" .. element .. "[\"']%)%.load%([\"']([^\"']+)")
      if structure then
        structure = urlparse.absolute(url, structure)
        if structure == "https://collections.nlm.nih.gov/displaystruct/" .. item_value then
          check(structure)
        end
      end
    end
    if string.match(url, "^https?://collections%.nlm%.nih%.gov/displaystruct/") then
      for value in string.gmatch(html, "(nlm:nlmuid%-[0-9a-zA-Z:_%-]+)") do
        local value_type = string.match(value, "%-([a-z]+)$")
        if value_type and not ({
          ["bk"]=true,
          ["doc"]=true,
          ["img"]=true,
          ["leaf"]=true,
          ["mvpart"]=true,
          ["mvset"]=true,
          ["oh"]=true,
          ["ohset"]=true,
          ["pdf"]=true,
          ["root"]=true,
          ["sw"]=true,
          ["vid"]=true
        })[value_type] then
          error("Found unknown item type.")
        elseif value_type then
          discover_item(discovered_items, "id:" .. value)
        end
      end
    end
    for manifest in string.gmatch(html, "[mM]anifest=([^&\"'<>%s]+)") do
      checknewurl(urlparse.unescape(manifest))
    end

    for newurl in string.gmatch(string.gsub(html, "&quot;", "\""), "([^\"]+)") do
      checknewurl(newurl)
    end
    for newurl in string.gmatch(string.gsub(html, "&#039;", "'"), "([^']+)") do
      checknewurl(newurl)
    end
    for newurl in string.gmatch(html, "[^%-]href='([^']+)'") do
      checknewshorturl(newurl)
    end
    for newurl in string.gmatch(html, "[^%-]href=\"([^\"]+)\"") do
      checknewshorturl(newurl)
    end
    for newurl in string.gmatch(html, ":%s*url%(([^%)]+)%)") do
      checknewurl(newurl)
    end
    html = string.gsub(html, "&gt;", ">")
    html = string.gsub(html, "&lt;", "<")
    for newurl in string.gmatch(html, ">%s*([^<%s]+)") do
      checknewurl(newurl)
    end
  end

  return urls
end

wget.callbacks.dedup_response = function(url, digest)
  if context["digests"][url] then
    local checked = digest == context["digests"][url]
    context["digests"][url] = checked
    if checked then
      context["warc_digests"][digest] = true
    end
  end
end

wget.callbacks.write_to_warc = function(url, http_stat)
  status_code = http_stat["statcode"]
  set_item(url["url"])
  local verifying = context["digests"][url["url"]]
  if not verifying then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
  end
  logged_response = true
  if not item_name then
    error("No item name found.")
  end
  local headers = http_stat["response_headers"]["headers"]
  if url["url"] == context["waf_script_url"]
    or url["url"] == context["waf_inputs_url"]
    or url["url"] == context["waf_verify_url"] then
    retry_url = status_code ~= 200
    if not retry_url then
      tries = 0
    end
    return false
  end
  if status_code == 202
    and string.match(url["url"], "^https?://collections%.nlm%.nih%.gov[/%?:]")
    and headers["x-amzn-waf-action"]
    and headers["x-amzn-waf-action"][1] == "challenge" then
    local data = read_file(http_stat["local_file"])
    local challenge = string.match(data, "<script[^>]+src=[\"'](https://[^\"']+/challenge%.js)[\"']")
    if not challenge
      or not string.match(challenge, "^https://[0-9a-zA-Z%.%-]+%.awswaf%.com/") then
      error("Could not find data.")
    end
    context["waf_token"] = nil
    context["waf_url"] = url["url"]
    context["waf_script_url"] = challenge
    context["waf_inputs_url"] = string.gsub(challenge, "/challenge%.js$", "/inputs?client=browser")
    ids[string.lower(challenge)] = true
    ids[string.lower(context["waf_inputs_url"])] = true
    retry_url = false
    tries = 0
    return false
  end
  if status_code ~= 200
    and status_code ~= 301
    and status_code ~= 302
    and not (
      status_code == 404
      and item_type == "id"
      and string.match(url["url"], "^https?://collections%.nlm%.nih%.gov/displaystruct/")
    )
    and not (
      status_code == 500
      and string.match(url["url"], "^https?://collections%.nlm%.nih%.gov/thumb/.*%-pgimg%-[0-9]+$")
    ) then
    retry_url = true
    return false
  end
  if status_code == 200
    and http_stat["len"] == 0
    and not string.match(url["url"], "^https?://collections%.nlm%.nih%.gov/ocr/.*%-pgimg%-[0-9]+$") then
    retry_url = true
    return false
  end
  if abortgrab then
    print("Not writing to WARC.")
    return false
  end
  if status_code == 200
    and (
      item_type == "asset"
      or string.match(url["url"], "^https?://collections%.nlm%.nih%.gov/catalog/[^%?]+%.json$")
      or string.match(url["url"], "^https?://collections%.nlm%.nih%.gov/catalog/[^%?]+[._]xml$")
      or string.match(url["url"], "^https?://collections%.nlm%.nih%.gov/dc/")
      or string.match(url["url"], "^https?://collections%.nlm%.nih%.gov/iiif/.+/manifest")
      or string.match(url["url"], "^https?://wsearch%.nlm%.nih%.gov/ws/query[%?]")
    ) then
    local etag = headers["etag"] and headers["etag"][1]
    local data_sync = headers["x-amz-meta-user-agent"] and headers["x-amz-meta-user-agent"][1]
    local expected = nil
    local parts = nil
    if etag and data_sync and string.match(data_sync, "^aws%-datasync/") then
      expected, parts = string.match(etag, "^\"([0-9a-fA-F]+)%-([0-9]+)\"$")
      parts = tonumber(parts)
      expected = expected or string.match(etag, "^\"([0-9a-fA-F]+)\"$")
    end
    local sha1 = openssl_digest.new("sha1")
    local md5 = nil
    if expected and string.len(expected) == 32 then
      md5 = openssl_digest.new("md5")
    end
    local file = assert(io.open(http_stat["local_file"], "rb"))
    local count = 0
    while true do
      local data = file:read(16 * 1024 * 1024)
      if not data then
        break
      end
      sha1:update(data)
      if md5 and parts then
        md5:update(openssl_digest.new("md5"):final(data))
        count = count + 1
      elseif md5 then
        md5:update(data)
      end
    end
    file:close()
    local warc_digest = "sha1:" .. basexx.to_base32(sha1:final())
    if md5 and (not parts or parts == count) then
      local actual = basexx.to_hex(md5:final())
      expected = string.upper(expected)
      if parts then
        expected = expected .. "-" .. parts
        actual = actual .. "-" .. count
      end
      if actual ~= expected then
        error("File does not match etag.")
      end
    else
      if not context["digests"][url["url"]] then
        context["digests"][url["url"]] = warc_digest
        retry_url = true
        return false
      elseif context["digests"][url["url"]] ~= warc_digest then
        error("Repeated downloads did not match hash.")
      end
    end
    context["digests"][url["url"]] = warc_digest
    if verifying then
      io.stdout:write("(verified)\n")
      io.stdout:flush()
    end
  end
  retry_url = false
  tries = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  status_code = http_stat["statcode"]

  if not logged_response then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
  end
  logged_response = false

  if killgrab then
    return wget.actions.ABORT
  end

  set_item(url["url"])
  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    abort_item()
    return wget.actions.EXIT
  end

  if status_code == 200
    and retry_url
    and (
      http_stat["len"] > 0
      or string.match(url["url"], "^https?://collections%.nlm%.nih%.gov/ocr/.*%-pgimg%-[0-9]+$")
    ) then
    return wget.actions.CONTINUE
  elseif status_code == 0 or retry_url then
    io.stdout:write("Server returned bad response. ")
    io.stdout:flush()
    tries = tries + 1
    local maxtries = 3
    if tries > maxtries then
      io.stdout:write(" Skipping.\n")
      io.stdout:flush()
      tries = 0
      abort_item()
      return wget.actions.EXIT
    end
    local sleep_time = math.random(
      math.floor(math.pow(2, tries-0.5)),
      math.floor(math.pow(2, tries))
    )
    io.stdout:write("Sleeping " .. sleep_time .. " seconds.\n")
    io.stdout:flush()
    os.execute("sleep " .. sleep_time)
    return wget.actions.CONTINUE
  else
    downloaded[url["url"]] = true
  end

  if status_code == 301 or status_code == 302 then
    local newloc = urlparse.absolute(url["url"], http_stat["newloc"])
    if processed(newloc) or not allowed(newloc, url["url"]) then
      tries = 0
      return wget.actions.EXIT
    end
    ids[string.lower(newloc)] = true
  end

  tries = 0

  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_download_time)
  for _, checked in pairs(context["digests"]) do
    if checked ~= true and not context["warc_digests"][checked] then
      error("WARC digest does not match downloaded data.")
    end
  end
  local function submit_backfeed(items, key)
    local tries = 0
    local maxtries = 5
    while tries < maxtries do
      if killgrab then
        return false
      end
      local body, code, headers, status = http.request(
        "https://legacy-api.arpa.li/backfeed/legacy/" .. key,
        items .. "\0"
      )
      if code == 200 and body ~= nil and cjson.decode(body)["status_code"] == 200 then
        io.stdout:write(string.match(body, "^(.-)%s*$") .. "\n")
        io.stdout:flush()
        return nil
      end
      io.stdout:write("Failed to submit discovered URLs." .. tostring(code) .. tostring(body) .. "\n")
      io.stdout:flush()
      os.execute("sleep " .. math.floor(math.pow(2, tries)))
      tries = tries + 1
    end
    kill_grab()
    error()
  end

  if context["waf_token"] then
    local file = assert(io.open(cookie_file, "w"))
    file:write(".collections.nlm.nih.gov\tTRUE\t/\tTRUE\t0\taws-waf-token\t" .. context["waf_token"] .. "\n")
    file:close()
  end

  local file = io.open(item_dir .. "/" .. warc_file_base .. "_bad-items.txt", "w")
  for url, _ in pairs(bad_items) do
    file:write(url .. "\n")
  end
  file:close()
  for key, data in pairs({
    ["nihnlmdigitalcollections-5kuvyiznbn38img9"] = discovered_items,
    ["urls-g01san5uzdmngr0e"] = discovered_outlinks
  }) do
    print("queuing for", string.match(key, "^(.+)%-"))
    local items = nil
    local count = 0
    for item, _ in pairs(data) do
      print("found item", item)
      if items == nil then
        items = item
      else
        items = items .. "\0" .. item
      end
      count = count + 1
      if count == 1000 then
        submit_backfeed(items, key)
        items = nil
        count = 0
      end
    end
    if items ~= nil then
      submit_backfeed(items, key)
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  if abortgrab then
    abort_item()
  end
  return exit_status
end
