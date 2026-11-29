-- archive: extraccion y compresion de archivos comprimidos.
--
-- El trabajo pesado lo hacen las herramientas del sistema (tar,
-- unzip, 7z, gzip, xz, bzip2) corriendo en un proceso aparte, con
-- setsid: sesion nueva, sin heredar el event loop de la app. El
-- script escribe un log con cada elemento procesado (tar -v, unzip,
-- 7z imprimen una linea por entrada) y un archivo .done al
-- terminar. Un handle en Lua poll-ea con wc -l / tail -1 y expone
-- el mismo contrato de estado que tab.ops_async, asi el dialogo de
-- progreso sirve para los dos.
--
-- Regla de extraccion (la de los FM serios): si el archivo tiene
-- mas de una entrada de primer nivel, se extrae a una subcarpeta
-- con el nombre del archivo (sin extension), para no desparramar
-- 200 archivos sueltos en la carpeta. Si tiene una sola entrada, se
-- extrae directo al destino.
--
-- API:
--   M.is_archive(path)               -> bool
--   M.extract(paths, dst_dir, opts)  -> handle, err
--   M.compress(paths, dst, opts)     -> handle, err
--       opts.srv  (no requerido: el motor no usa timers)
--       opts.on_done = function(errors) (opcional)
--   handle:tick()   -> estado
--   handle:status() -> estado
--   handle:is_done() -> bool
--   handle:cancel() -> aborta (kill al grupo de procesos) y limpia
--
-- Estado (compatible con progress_dialog):
--   done_items, total_items, bytes_done, total_bytes, current,
--   current_done, current_total, done, cancelled, errors

local log = require("lib.log")

local M = {}

local function shq(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function exists(p)
    local f = io.open(p, "r")
    if f then f:close() return true end
    return false
end

local function is_dir(p)
    local h = io.popen("test -d " .. shq(p) .. " && echo Y")
    if not h then return false end
    local out = h:read("*l")
    h:close()
    return out == "Y"
end

local function basename(p)
    return p:match("[^/]+$") or p
end

local function join(d, n)
    if d == "/" then return "/" .. n end
    return d .. "/" .. n
end

-- Nombre unico: "archivo (1)", "(2)"...
local function unique_dir(dst_dir, name)
    local candidate = join(dst_dir, name)
    if not exists(candidate) then return candidate end
    for i = 1, 100 do
        candidate = join(dst_dir, string.format("%s (%d)", name, i))
        if not exists(candidate) then return candidate end
    end
    return nil
end

-- ── Deteccion de tipo ─────────────────────────────────────────────

-- kind: "tar" | "zip" | "7z" | "gz" | "bz2" | "xz" | nil
function M.kind(path)
    path = tostring(path):lower()
    if path:match("%.tar%.gz$") or path:match("%.tgz$") then return "tar" end
    if path:match("%.tar%.bz2$") or path:match("%.tbz2$") then return "tar" end
    if path:match("%.tar%.xz$")  or path:match("%.txz$") then return "tar" end
    if path:match("%.tar%.zst$") or path:match("%.tzst$") then return "tar" end
    if path:match("%.tar$") then return "tar" end
    if path:match("%.zip$") then return "zip" end
    if path:match("%.7z$")  then return "7z" end
    if path:match("%.rar$") then return "7z" end
    if path:match("%.gz$")  then return "gz" end
    if path:match("%.bz2$") then return "bz2" end
    if path:match("%.xz$")  then return "xz" end
    return nil
end

function M.is_archive(path)
    return M.kind(path) ~= nil
end

-- ── Preparacion de trabajos ───────────────────────────────────────

local function count_lines(cmd)
    local h = io.popen(cmd .. " 2>/dev/null")
    if not h then return 0, {} end
    local n = 0
    local first = {}
    for line in h:lines() do
        n = n + 1
        if n <= 64 then first[#first + 1] = line end
    end
    h:close()
    return n, first
end

-- Entradas de primer nivel (para la regla de no-desparramar).
local function top_level_entries(kind, path)
    local cmd
    if kind == "tar" then
        cmd = "tar -tf " .. shq(path)
    elseif kind == "zip" then
        cmd = "unzip -Z1 " .. shq(path) .. " || zipinfo -1 " .. shq(path)
    elseif kind == "7z" then
        cmd = "7z l -ba " .. shq(path)
    else
        return { basename(path) }
    end
    local _, lines = count_lines(cmd .. " | cut -d/ -f1 | sort -u")
    return lines
end

-- Nombre de salida de un single-file (doc.txt.gz -> doc.txt).
local function single_out_name(path)
    return basename(path):gsub("%.[^.]+$", "")
end

-- Devuelve { cmd = ..., target = ... } para un archivo, o nil, err.
-- target es la carpeta destino (extract) y sirve para cancel/limpieza.
local function build_extract_job(src, dst_dir)
    local kind = M.kind(src)
    if not kind then
        return nil, "formato no soportado: " .. basename(src)
    end
    if not exists(src) then
        return nil, "no existe: " .. src
    end

    local job = { src = src, kind = kind }

    if kind == "gz" or kind == "bz2" or kind == "xz" then
        local out = join(dst_dir, single_out_name(src))
        local tool = (kind == "gz") and "gzip" or (kind == "bz2") and "bzip2" or "xz"
        job.cmd = tool .. " -dc " .. shq(src) .. " > " .. shq(out)
        job.target = dst_dir
        return job
    end

    local tops = top_level_entries(kind, src)
    local target = dst_dir
    if #tops > 1 then
        local stem = basename(src)
        if kind == "tar" then
            stem = stem:gsub("%.tar%..*$", ""):gsub("%.%w+$", "")
        else
            stem = stem:gsub("%.%w+$", "")
        end
        target = unique_dir(dst_dir, stem)
        if not target then
            return nil, "sin nombre libre para extraer " .. basename(src)
        end
        job.created_target = target
    end
    job.target = target

    if kind == "tar" then
        -- La subcarpeta del stem no existe todavia: crearla antes
        -- de -C. mkdir -p no daña si target es el propio dst_dir.
        job.cmd = "mkdir -p " .. shq(target) .. " && tar -xaf "
            .. shq(src) .. " -C " .. shq(target)
    elseif kind == "zip" then
        job.cmd = "mkdir -p " .. shq(target) .. " && unzip -o "
            .. shq(src) .. " -d " .. shq(target)
    elseif kind == "7z" then
        job.cmd = "mkdir -p " .. shq(target) .. " && 7z x -y -o"
            .. shq(target) .. " " .. shq(src)
    end
    return job
end

local function build_compress_jobs(paths, dst, fmt)
    local jobs = {}
    for _, src in ipairs(paths) do
        if not exists(src) then
            return nil, "no existe: " .. src
        end
    end

    local parent = paths[1]:match("^(.*)/[^/]+$") or "/"
    local names = {}
    for _, p in ipairs(paths) do names[#names + 1] = shq(basename(p)) end
    local namelist = table.concat(names, " ")

    if fmt == "zip" then
        jobs[#jobs + 1] = {
            cmd = "cd " .. shq(parent) .. " && rm -f " .. shq(dst)
                .. " && zip -r " .. shq(dst) .. " " .. namelist,
            target = dst,
        }
    else
        -- tar autodetecta por extension con -a: .tar.gz/.tar.xz/...
        jobs[#jobs + 1] = {
            cmd = "cd " .. shq(parent) .. " && tar -caf " .. shq(dst)
                .. " " .. namelist,
            target = dst,
        }
    end
    return jobs
end

-- ── Motor comun ───────────────────────────────────────────────────

-- Ejecuta los comandos en un proceso aparte y devuelve el handle.
local function run_jobs(title, jobs, expected_total)
    local base = "/tmp/lane-archive-"
        .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
    local log_file  = base .. ".log"
    local done_file = base .. ".done"
    local err_file  = base .. ".err"
    local pid_file  = base .. ".pid"

    local f = io.open(base .. ".sh", "w")
    if not f then return nil, "no se pudo escribir " .. base .. ".sh" end
    f:write("#!/bin/sh\n")
    f:write("echo $$ > " .. shq(pid_file) .. "\n")
    for _, j in ipairs(jobs) do
        f:write(j.cmd .. " >> " .. shq(log_file) .. " 2>> " .. shq(err_file) .. "\n")
        f:write("if [ $? -ne 0 ]; then echo '" .. title .. " fallo' >> "
            .. shq(err_file) .. "\nfi\n")
    end
    f:write("echo done > " .. shq(done_file) .. "\n")
    f:close()

    os.execute("chmod +x " .. shq(base .. ".sh"))
    os.execute("setsid -f sh -c " .. shq(base .. ".sh >/dev/null 2>&1") .. " &")

    local state = {
        done_items    = 0,
        total_items   = expected_total or 0,
        bytes_done    = 0,
        total_bytes   = 0,
        current       = "",
        current_done  = 0,
        current_total = 0,
        done          = false,
        cancelled     = false,
        errors        = {},
    }

    local handle

    local function cleanup()
        for _, p in ipairs({ log_file, done_file, err_file, pid_file,
                             base .. ".sh" }) do
            os.remove(p)
        end
    end

    local function read_errors()
        local ef = io.open(err_file, "r")
        if not ef then return end
        local n = 0
        for line in ef:lines() do
            n = n + 1
            if n <= 50 then
                state.errors[#state.errors + 1] = line
            end
        end
        ef:close()
        if n > 50 then
            state.errors[#state.errors + 1] = "... y " .. (n - 50) .. " más"
        end
    end

    handle = {
        mode = title,
        total_items = state.total_items,
        _created_targets = {},
    }

    function handle:tick()
        if state.done then return state end

        if handle._cancel_requested then
            local pf = io.open(pid_file, "r")
            if pf then
                local pid = tonumber(pf:read("*l"))
                pf:close()
                if pid and pid > 1 then
                    -- setsid: el script es lider de su grupo. El
                    -- -pid mata al grupo entero (script + tar/unzip).
                    os.execute("kill -TERM -" .. pid .. " 2>/dev/null")
                end
            end
            state.cancelled = true
            state.done = true
            read_errors()
            for _, t in ipairs(handle._created_targets or {}) do
                os.execute("rm -rf " .. shq(t) .. " 2>/dev/null")
            end
            cleanup()
            return state
        end

        -- Progreso: nro de lineas del log y ultima entrada.
        local h = io.popen("wc -l " .. shq(log_file)
            .. " 2>/dev/null; tail -c 2000 " .. shq(log_file) .. " 2>/dev/null")
        if h then
            local cnt = tonumber(h:read("*l"))
            if cnt then state.done_items = cnt end
            local cur = h:read("*a") or ""
            cur = cur:match("([^\n]+)\n?$") or ""
            state.current = cur
            h:close()
        end

        if exists(done_file) then
            state.done = true
            state.done_items = state.total_items > 0
                and state.total_items or state.done_items
            read_errors()
            cleanup()
        end
        return state
    end

    function handle:status()  return state end
    function handle:is_done() return state.done end
    function handle:cancel()  handle._cancel_requested = true end

    return handle
end

-- ── API ───────────────────────────────────────────────────────────

-- Extrae cada archivo de paths dentro de dst_dir (aplicando la
-- regla de subcarpeta cuando corresponde).
function M.extract(paths, dst_dir, opts)
    opts = opts or {}
    if not dst_dir or dst_dir == "" then
        return nil, "directorio destino vacio"
    end
    if not is_dir(dst_dir) then
        return nil, "destino no es directorio: " .. dst_dir
    end
    if #paths == 0 then return nil, "nada que extraer" end

    local jobs, total = {}, 0
    local created = {}
    for _, src in ipairs(paths) do
        local job, err = build_extract_job(src, dst_dir)
        if not job then
            return nil, err
        end
        if job.created_target then
            created[#created + 1] = job.created_target
        end
        -- Total estimado: entradas del archivo.
        local kind = job.kind
        if kind == "gz" or kind == "bz2" or kind == "xz" then
            total = total + 1
        else
            local n = select(1, count_lines(
                (kind == "tar" and "tar -tf " .. shq(src))
                or (kind == "zip" and "unzip -Z1 " .. shq(src) .. " || zipinfo -1 " .. shq(src))
                or ("7z l -ba " .. shq(src))))
            total = total + (n > 0 and n or 1)
        end
        jobs[#jobs + 1] = job
    end

    local handle, err = run_jobs("Extraccion", jobs, total)
    if handle then handle._created_targets = created end
    return handle, err
end

-- Comprime los paths en dst (ruta completa del archivo a crear).
-- fmt: "tar.gz" | "tar.xz" | "tar.bz2" | "tar" | "zip" (default
-- "tar.gz"). La extension de dst decide el filtro de tar con -a.
function M.compress(paths, dst, opts)
    opts = opts or {}
    if not dst or dst == "" then return nil, "nombre de archivo vacio" end
    if #paths == 0 then return nil, "nada que comprimir" end

    local fmt = opts.format
    if not fmt then
        if dst:match("%.zip$") then fmt = "zip"
        elseif dst:match("%.tar%.xz$") then fmt = "tar.xz"
        elseif dst:match("%.tar%.bz2$") then fmt = "tar.bz2"
        else fmt = "tar.gz" end
    end
    if fmt == "tar" and not dst:match("%.tar$") then dst = dst .. ".tar" end

    if exists(dst) then return nil, "ya existe: " .. dst end

    local jobs, err = build_compress_jobs(paths, dst, fmt)
    if not jobs then return nil, err end

    -- Total estimado: archivos dentro de los origenes.
    local total = 0
    for _, src in ipairs(paths) do
        local n = select(1, count_lines(
            "find " .. shq(src) .. " 2>/dev/null"))
        total = total + (n > 0 and n or 1)
    end

    local handle = run_jobs("Compresion", jobs, total)
    return handle
end

return M
