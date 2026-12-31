--[[--
Update over the internet, only when asked for. Loaded on demand.
The repository's files.txt has "version X" and then "sha256 size name" for each
file. Everything is downloaded and checked before any installed file changes.
]]
local M = {
    REPO = "idontknowtocodeanything/memoria.koplugin",
    BRANCH = "main",
    MAX_BYTES = 256 * 1024,
    TIMEOUT = 15,
    CA_FILE = "data/ca-bundle.crt", -- KOReader's, relative to its folder
}

--- Whether the certificate was issued for this server.
function M.certFor(cert, host)
    for _, ext in pairs(cert and cert:extensions() or {}) do
        for _, name in ipairs(type(ext) == "table" and ext.dNSName or {}) do
            name = name:lower()
            if name == host or (name:sub(1, 2) == "*." and host:match("^[^.]+(%..+)$") == name:sub(2)) then return true end
        end
    end
    return false
end

-- KOReader's own https accepts any certificate. This downloads code, so the
-- server has to prove who it is.
local function connection()
    local socket, ssl = require("socket"), require("ssl")
    local conn = { sock = socket.try(socket.tcp()) }
    function conn:settimeout() return self.sock:settimeout(M.TIMEOUT) end
    function conn:connect(host, port)
        self.sock:settimeout(M.TIMEOUT)
        socket.try(self.sock:connect(host, port))
        self.sock = socket.try(ssl.wrap(self.sock, {
            mode = "client", protocol = "any", options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
            verify = "peer", cafile = M.CA_FILE,
        }))
        self.sock:sni(host)
        self.sock:settimeout(M.TIMEOUT)
        local ok, err = self.sock:dohandshake()
        if ok then ok = M.certFor(self.sock:getpeercertificate(), host) end
        socket.try(ok or nil, (not err or err:find("certificate")) and "certificado" or err)
        return 1
    end
    return setmetatable(conn, { __index = function(_, k)
        return function(self, ...) return self.sock[k](self.sock, ...) end
    end })
end

--- One file of the repository, or nil and a message for the person.
function M.get(name)
    local parts, size = {}, 0
    local ok, res, code = pcall(function()
        return require("socket.http").request{
            url = string.format("https://raw.githubusercontent.com/%s/%s/%s", M.REPO, M.BRANCH, name),
            port = 443,
            create = connection,
            redirect = false,
            sink = function(chunk)
                size = size + #(chunk or "")
                if size > M.MAX_BYTES then return nil, "grande" end
                if chunk then parts[#parts + 1] = chunk end
                return 1
            end,
        }
    end)
    if ok and res and code == 200 then return table.concat(parts) end
    if ok and res and code == 404 then return nil, "A atualização não foi encontrada no servidor." end
    if code == "certificado" then
        return nil, "Não foi possível confirmar a identidade do servidor. Confira a data e a hora do Kindle ou tente em outra rede."
    end
    return nil, "Não foi possível baixar. Confira o Wi-Fi e tente de novo."
end

--- Is version `a` newer than `b`?
function M.newer(a, b)
    local x, y = tostring(a):gmatch("%d+"), tostring(b):gmatch("%d+")
    while true do
        local p, q = x(), y()
        if not (p or q) then return false end
        p, q = tonumber(p or 0), tonumber(q or 0)
        if p ~= q then return p > q end
    end
end

--- files.txt as { version, files = { { sha, size, name } } }.
function M.parse(text)
    local list, have = { files = {} }, {}
    for line in text:gmatch("[^\r\n]+") do
        local v = line:match("^version ([%d.]+)$")
        local sha, size, name = line:match("^(%x+) (%d+) ([%w_]+%.lua)$")
        if v then list.version = v
        elseif sha and #sha == 64 then
            list.files[#list.files + 1] = { sha = sha:lower(), size = tonumber(size), name = name }
            have[name] = true
        else return nil end -- cut short, or not the list
    end
    return list.version and have["main.lua"] and have["_meta.lua"] and list or nil
end

--- The published list, or nil and a message.
function M.check()
    local text, err = M.get("files.txt")
    if not text then return nil, err end
    local list = M.parse(text)
    if not list then return nil, "A resposta do servidor não faz sentido. Tente mais tarde." end
    return list
end

local function write(path, data)
    local f = io.open(path, "wb")
    if not f then return false end
    local ok = f:write(data) and f:flush()
    pcall(function() require("ffi/util").fsyncOpenedFile(f) end)
    return f:close() and ok
end

--- Installs `list` in `dir`. true, or nil and a message; on an error before
--- the swap the installed files are untouched.
function M.install(list, dir)
    local tmp = {}
    local function drop(msg)
        for _, p in ipairs(tmp) do os.remove(p) end
        return nil, msg .. "\n\nNada foi mudado."
    end
    for _, f in ipairs(list.files) do
        local data, err = M.get(f.name)
        if not data then return drop(err) end
        -- the server may still be handing out an older copy of one of the files
        if #data ~= f.size or require("ffi/sha2").sha256(data) ~= f.sha or not loadstring(data) then
            return drop("O arquivo " .. f.name .. " chegou diferente do esperado. Tente de novo em alguns minutos.")
        end
        tmp[#tmp + 1] = dir .. "/" .. f.name .. ".novo"
        if not write(tmp[#tmp], data) then return drop("Não foi possível gravar. Veja se há espaço livre no aparelho.") end
    end
    -- main.lua last: it is what uses the others
    table.sort(list.files, function(a, b) return a.name ~= "main.lua" and (b.name == "main.lua" or a.name < b.name) end)
    for _, f in ipairs(list.files) do
        if not os.rename(dir .. "/" .. f.name .. ".novo", dir .. "/" .. f.name) then
            return nil, "A troca dos arquivos parou no meio. Instale de novo pelo cabo antes de reiniciar o KOReader."
        end
    end
    pcall(function() require("ffi/util").fsyncDirectory(dir) end)
    return true
end

return M
