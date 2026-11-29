-- ops_async: copias/movidas EN PROCESO, con progreso real.
--
-- La version anterior escribia un script shell con cp/mv por par y
-- un archivo de estado que la UI poll-eaba. Problemas:
--   - El progreso por bytes era falso: sumaba el tamanio completo
--     de cada archivo recien terminado. Un archivo grande se
--     quedaba en 0% hasta que cp acababa.
--   - Cancelar hacia pkill del script, pero el cp en curso seguia
--     copiando como huerfano.
--   - Los errores solo se sabian al final.
--
-- Ahora el motor corre dentro del proceso, dirigido por un timer
-- del event loop de LaneTK. Cada tick copia un presupuesto fijo de
-- bytes (con tope de tiempo) y devuelve el control: progreso por
-- byte real, velocidad, ETA, cancelacion efectiva (cierra fds y
-- borra el archivo parcial) y UI siempre fluida.
--
-- Para mover dentro del mismo filesystem se intenta primero
-- os.rename (atomico e instantaneo); si falla (filesystems
-- distintos) se cae a copiar + borrar.
--
-- API:
--   handle, err = M.start(mode, paths, dst_dir, opts)
--       mode = "copy" | "move"
--       paths = array de paths origen
--       dst_dir = directorio destino
--       opts.overwrite = true -> pisar existentes (default:
--                                renombrar a "archivo (1).ext")
--       opts.srv = Server (requerido: timer del event loop)
--   handle:tick()     -> estado (mismo objeto que :status())
--   handle:status()   -> estado
--   handle:is_done()  -> bool
--   handle:cancel()   -> aborta en el proximo tick y limpia
--
-- Estado:
--   done_items, total_items, bytes_done, total_bytes, current,
--   current_done, current_total, speed_bps, eta_sec,
--   done, cancelled, errors

local ffi   = require("ffi")
local fs    = require("tab.fs")
local timer = require("lib.timer")
local log   = require("lib.log")

ffi.cdef[[
int open(const char *path, int flags, unsigned int mode);
int close(int fd);
long read(int fd, void *buf, unsigned long count);
long write(int fd, const void *buf, unsigned long count);
int mkdir(const char *path, unsigned int mode);
int unlink(const char *path);
int rmdir(const char *path);
const char *strerror(int errnum);
]]

local O_RDONLY  = 0x00
local O_WRONLY  = 0x01
local O_CREAT   = 0x40
local O_TRUNC   = 0x200
local DIR_MODE  = 0x1ED   -- 0755
local FILE_MODE = 0x1A4   -- 0644

local CHUNK        = 256 * 1024
local BUDGET_BYTES = 4 * 1024 * 1024
local BUDGET_MS    = 25
local TICK_MS      = 15

local M = {}

local function basename(p)
    return p:match("[^/]+$") or p
end

local function join(d, n)
    if d == "/" then return "/" .. n end
    return d .. "/" .. n
end

local function exists(p)
    local f = io.open(p, "r")
    if f then f:close() return true end
    return false
end

local function is_dir(p)
    local h = io.popen("test -d "
        .. "'" .. p:gsub("'", "'\\''") .. "' && echo Y")
    if not h then return false end
    local out = h:read("*l")
    h:close()
    return out == "Y"
end

local function file_size(p)
    local f = io.open(p, "rb")
    if not f then return 0 end
    local sz = f:seek("end")
    f:close()
    return sz or 0
end

-- Nombre unico en dst_dir: "archivo (1).ext", "(2)", ...
local function unique_dest(dst_dir, name)
    local candidate = join(dst_dir, name)
    if not exists(candidate) then return candidate end
    local base, ext = name:match("^(.*)(%.[^.]+)$")
    if not base then base = name; ext = "" end
    for i = 1, 100 do
        candidate = join(dst_dir, string.format("%s (%d)%s", base, i, ext))
        if not exists(candidate) then return candidate end
    end
    return nil
end

-- Recorre path recursivamente. dirs: rutas relativas, padres antes
-- que hijos. files: { rel, size }.
local function walk_dir(path, rel, dirs, files, errors)
    local ok, entries = pcall(fs.list_dir, path)
    if not ok or type(entries) ~= "table" then
        errors[#errors + 1] = (rel ~= "" and rel or path)
            .. ": no se pudo listar"
        return
    end
    for _, e in ipairs(entries) do
        local rel2 = (rel == "") and e.name or (rel .. "/" .. e.name)
        if e.is_dir then
            dirs[#dirs + 1] = rel2
            walk_dir(e.path, rel2, dirs, files, errors)
        else
            files[#files + 1] = { rel = rel2, size = e.size or 0 }
        end
    end
end

function M.start(mode, paths, dst_dir, opts)
    opts = opts or {}
    local srv = opts.srv
    if not dst_dir or dst_dir == "" then
        return nil, "directorio destino vacio"
    end
    if not is_dir(dst_dir) then
        return nil, "destino no es directorio: " .. dst_dir
    end
    if mode ~= "copy" and mode ~= "move" then
        return nil, "modo invalido: " .. tostring(mode)
    end
    if not srv then
        return nil, "falta opts.srv (timer del event loop)"
    end

    local errors = {}

    -- 1) Construir la cola de trabajos.
    --    kind: "mkdir" (rapido) | "file" (copia por trozos)
    --          | "rmdirs" (solo move-fallback) | "renamed" (ya hecho)
    local jobs = {}
    local total_files = 0
    local total_bytes = 0

    for _, src in ipairs(paths) do
        local name = basename(src)
        local dst
        if opts.overwrite then
            dst = (dst_dir == "/") and ("/" .. name)
                or (dst_dir .. "/" .. name)
        else
            dst = unique_dest(dst_dir, name)
            if not dst then
                errors[#errors + 1] = name .. ": sin nombre libre en destino"
                goto continue
            end
        end

        -- move: rename atomico primero (mismo filesystem).
        if mode == "move" and os.rename(src, dst) then
            jobs[#jobs + 1] = { kind = "renamed", name = name }
            total_files = total_files + 1
            goto continue
        end

        if is_dir(src) then
            local dirs, files = {}, {}
            walk_dir(src, "", dirs, files, errors)
            jobs[#jobs + 1] = { kind = "mkdir", dst = dst }
            for _, d in ipairs(dirs) do
                jobs[#jobs + 1] = { kind = "mkdir", dst = join(dst, d) }
            end
            for _, f in ipairs(files) do
                jobs[#jobs + 1] = {
                    kind = "file",
                    src  = join(src, f.rel),
                    dst  = join(dst, f.rel),
                    size = f.size,
                    name = basename(f.rel),
                }
                total_bytes = total_bytes + f.size
                total_files = total_files + 1
            end
            if mode == "move" then
                -- Tras copiar todo el par, borrar los directorios
                -- de origen: hijos primero y la raiz al final.
                local rmpaths = {}
                for i = #dirs, 1, -1 do
                    rmpaths[#rmpaths + 1] = join(src, dirs[i])
                end
                rmpaths[#rmpaths + 1] = src
                jobs[#jobs + 1] = { kind = "rmdirs", paths = rmpaths }
            end
        else
            local sz = file_size(src)
            jobs[#jobs + 1] = {
                kind = "file",
                src  = src,
                dst  = dst,
                size = sz,
                name = name,
            }
            total_bytes = total_bytes + sz
            total_files = total_files + 1
        end
        ::continue::
    end

    -- 2) Handle + estado.
    local handle
    local state = {
        done_items    = 0,
        total_items   = total_files,
        bytes_done    = 0,
        total_bytes   = total_bytes,
        current       = "",
        current_done  = 0,
        current_total = 0,
        speed_bps     = 0,
        eta_sec       = nil,
        done          = false,
        cancelled     = false,
        errors        = errors,
    }

    local buf = ffi.new("char[?]", CHUNK)
    local idx = 1
    local fd_src, fd_dst = -1, -1
    local cur_job = nil
    local cur_done = 0
    local completed_bytes = 0
    local last_t = timer.now_ms()
    local last_b = 0
    local tm = nil

    local function close_fds()
        if fd_src >= 0 then ffi.C.close(fd_src); fd_src = -1 end
        if fd_dst >= 0 then ffi.C.close(fd_dst); fd_dst = -1 end
        cur_job = nil
        cur_done = 0
    end

    local function record_err(prefix, job)
        errors[#errors + 1] = (job and job.name or "?") .. ": " .. prefix
            .. " (" .. ffi.string(ffi.C.strerror(ffi.errno())) .. ")"
        log.warn("files", "ops: %s", errors[#errors])
    end

    local function finish()
        close_fds()
        state.done = true
        if tm then tm:cancel(); tm = nil end
    end

    local function tick()
        if state.done then return state end

        if handle._cancel_requested then
            -- Cancelar: cerrar fds y borrar el archivo parcial.
            if fd_dst >= 0 then
                ffi.C.close(fd_dst); fd_dst = -1
                if cur_job and cur_job.kind == "file" then
                    ffi.C.unlink(cur_job.dst)
                end
            end
            if fd_src >= 0 then ffi.C.close(fd_src); fd_src = -1 end
            cur_job = nil
            cur_done = 0
            state.cancelled = true
            finish()
            return state
        end

        local t0 = timer.now_ms()
        local budget = BUDGET_BYTES

        while jobs[idx] do
            local j = jobs[idx]

            if j.kind == "renamed" then
                state.done_items = state.done_items + 1
                idx = idx + 1

            elseif j.kind == "mkdir" then
                ffi.C.mkdir(j.dst, DIR_MODE)  -- EEXIST se ignora
                idx = idx + 1

            elseif j.kind == "rmdirs" then
                -- Hijos primero: vienen en orden inverso.
                for _, p in ipairs(j.paths) do
                    ffi.C.rmdir(p)
                end
                idx = idx + 1

            elseif j.kind == "file" then
                if not cur_job then
                    fd_src = ffi.C.open(j.src, O_RDONLY, 0)
                    if fd_src < 0 then
                        record_err("no se pudo abrir el origen", j)
                        idx = idx + 1
                        goto next_job
                    end
                    fd_dst = ffi.C.open(j.dst,
                        O_WRONLY + O_CREAT + O_TRUNC, FILE_MODE)
                    if fd_dst < 0 then
                        record_err("no se pudo abrir el destino", j)
                        ffi.C.close(fd_src); fd_src = -1
                        idx = idx + 1
                        goto next_job
                    end
                    cur_job = j
                    cur_done = 0
                    state.current = j.name
                end

                -- Sin presupuesto, soltar el control: el mismo job
                -- se retoma en el proximo tick (los fds quedan
                -- abiertos). Sin este guard, el while exterior
                -- re-entraria a este job con budget <= 0 y giraria
                -- infinito.
                if budget <= 0 then goto out_of_time end

                while budget > 0 do
                    local n = ffi.C.read(fd_src, buf, CHUNK)
                    if n < 0 then
                        record_err("error de lectura", cur_job)
                        ffi.C.unlink(cur_job.dst)
                        close_fds()
                        idx = idx + 1
                        break
                    elseif n == 0 then
                        -- Archivo completo.
                        ffi.C.close(fd_src); fd_src = -1
                        ffi.C.close(fd_dst); fd_dst = -1
                        if mode == "move" then
                            ffi.C.unlink(cur_job.src)
                        end
                        completed_bytes = completed_bytes + cur_job.size
                        state.done_items = state.done_items + 1
                        cur_job = nil
                        cur_done = 0
                        idx = idx + 1
                        break
                    end
                    local off = 0
                    while off < n do
                        local w = ffi.C.write(fd_dst, buf + off, n - off)
                        if w <= 0 then
                            record_err("error de escritura", cur_job)
                            ffi.C.close(fd_src); fd_src = -1
                            ffi.C.close(fd_dst); fd_dst = -1
                            ffi.C.unlink(cur_job.dst)
                            cur_job = nil
                            cur_done = 0
                            idx = idx + 1
                            goto next_job
                        end
                        off = off + w
                    end
                    cur_done = cur_done + n
                    budget = budget - n
                    if timer.now_ms() - t0 >= BUDGET_MS then
                        goto out_of_time
                    end
                end
                ::next_job::
            end
        end

        ::out_of_time::

        -- Progreso agregado.
        state.current_done = cur_done
        state.current_total = cur_job and cur_job.size or 0
        state.bytes_done = completed_bytes + cur_done

        -- Velocidad (EMA) y ETA.
        local now = timer.now_ms()
        local dt = now - last_t
        if dt >= 200 then
            local db = state.bytes_done - last_b
            last_t = now
            last_b = state.bytes_done
            local inst = db / (dt / 1000)
            if state.speed_bps == 0 then
                state.speed_bps = inst
            else
                state.speed_bps = state.speed_bps * 0.7 + inst * 0.3
            end
            if state.speed_bps > 0 and state.total_bytes > 0 then
                state.eta_sec =
                    (state.total_bytes - state.bytes_done) / state.speed_bps
            end
        end

        if not jobs[idx] then
            finish()
        end
        return state
    end

    handle = {
        mode              = mode,
        total_items       = total_files,
        total_bytes       = total_bytes,
        _cancel_requested = false,

        tick    = function() return tick() end,
        status  = function() return state end,
        is_done = function() return state.done end,
        cancel  = function() handle._cancel_requested = true end,
    }

    tm = srv:add_timer(TICK_MS, tick)
    return handle
end

return M
