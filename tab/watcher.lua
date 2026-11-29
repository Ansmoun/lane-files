-- watcher: vigilancia inotify del directorio visible.
--
-- PCManFM/Thunar actualizan la vista solos cuando algo cambia en la
-- carpeta (otra app escribe, se descomprime un tar, se borra por
-- fuera...). lane-files no lo hacia: la vista quedaba vieja hasta
-- refrescar a mano. Este modulo cierra esa brecha.
--
-- Un fd de inotify por TabView, registrado en el Server con
-- add_fd (mismo mecanismo que el PTY de laneter). Los eventos se
-- acumulan y el consumidor refresca con debounce (150 ms): si un
-- tar descomprime 500 archivos, se refresca UNA vez al final, no
-- 500 veces en el medio.
--
-- API:
--   w = W.new()
--   w:watch(path, on_change) -- cambia el dir vigilado (o nil = nada)
--                             -- on_change(dir_path) se llama una vez
--                             -- por rafaga de eventos
--   w:drain()                -- bool: hubo eventos de cambio; el
--                             -- consumidor la usa para decidir si
--                             -- dispara el debounce
--   w:release()              -- saca el watch y cierra el fd
--   w.fd                     -- el fd para Server:add_fd

local ffi = require("bindings.cdef.inotify")

local M = {}

-- Mascara de eventos: cualquier cosa que cambie el contenido del
-- directorio (o los metadatos visibles). IN_MODIFY entra tambien:
-- con debounce no cuesta, y cubre archivos grandes que crecen.
local MASK =
    0x00000008  -- IN_CLOSE_WRITE
    + 0x00000004  -- IN_ATTRIB
    + 0x00000020  -- IN_MODIFY
    + 0x00000100  -- IN_CREATE
    + 0x00000200  -- IN_DELETE
    + 0x00000040  -- IN_MOVED_FROM
    + 0x00000080  -- IN_MOVED_TO
    + 0x00000400  -- IN_DELETE_SELF (el dir vigilado fue borrado)

local EV_STRUCT = 16   -- sizeof(struct inotify_event) sin name

function M.new()
    local fd = ffi.C.inotify_init()
    if fd < 0 then return nil, "inotify_init fallo" end
    -- Non-blocking: drain() relee hasta agotar; en bloqueante, la
    -- segunda read se quedaria esperando eventos que nunca llegan.
    -- F_SETFL = 4, O_NONBLOCK = 2048 (Linux x86_64).
    ffi.C.fcntl(fd, 4, 2048)
    return setmetatable({
        fd     = fd,
        wd     = -1,
        path   = nil,
        on_change = nil,
    }, { __index = M })
end

-- Vuelve a apuntar el watch. path nil = deja de vigilar.
function M:watch(path, on_change)
    if self.wd >= 0 then
        ffi.C.inotify_rm_watch(self.fd, self.wd)
        self.wd = -1
    end
    self.on_change = on_change or self.on_change
    self.path = path
    if not path then return true end
    self.wd = ffi.C.inotify_add_watch(self.fd, path, MASK)
    if self.wd < 0 then
        self.path = nil
        return false
    end
    return true
end

-- Lee TODOS los eventos pendientes (drain) y avisa al consumidor
-- una vez por rafaga. Devuelve true si hubo algun evento.
function M:drain()
    local any = false
    local buf = ffi.new("char[?]", 65536)
    while true do
        local n = ffi.C.read(self.fd, buf, 65536)
        if n <= 0 then break end
        local off = 0
        while off < n do
            local ev = ffi.cast("struct inotify_event *", buf + off)
            off = off + EV_STRUCT + ev.len
            any = true
        end
    end
    return any
end

-- Saca el watch y cierra el fd. Idempotente. El consumidor debe
-- ademas Server:remove_fd(self.fd) (esta en tab_view.destroy).
function M:release()
    if self.wd >= 0 then
        ffi.C.inotify_rm_watch(self.fd, self.wd)
        self.wd = -1
    end
    if self.fd and self.fd >= 0 then
        ffi.C.close(self.fd)
        self.fd = -1
    end
    self.path = nil
    self.on_change = nil
end

return M
