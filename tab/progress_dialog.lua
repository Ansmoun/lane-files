-- progress_dialog: pantalla de "Pasando archivos".
--
-- Diseno:
--   Titulo con la cantidad de elementos.
--   Nombre del archivo en curso.
--   Barra global + linea con % / bytes / velocidad / ETA.
--   Barra fina con el progreso del archivo en curso.
--   Al terminar: resumen y, si hubo errores, la lista.
--   Cancelar aborta la operacion (borra el archivo parcial);
--   Cerrar aparece cuando termino.
--
-- El motor (ops_async) corre en un timer propio del event loop;
-- este dialogo solo lee el estado cada 100 ms.

local Window = require("lib.window")
local W      = require("lib.widgets")
local Area   = require("lib.area")
local cairo  = require("lib.cairo")
local log    = require("lib.log")
local xcb    = require("lib.xcb")

local M = {}

local _current = nil

local WIN_W, WIN_H = 500, 232
local PAD = 22

-- Barra de progreso horizontal dibujada con cairo directo.
local Bar = setmetatable({}, { __index = Area })
Bar.__index = Bar

-- thickness: alto de la barra. 14 la principal, 6 la del archivo.
function Bar.new(thickness, color_fill)
    local self = setmetatable(Area.new({}), Bar)
    self.pct = 0
    self.h = thickness
    self.color_fill = color_fill or { 0.35, 0.65, 0.45 }
    self.min_h, self.max_h = thickness, thickness
    self.min_w, self.max_w = 60, 10000
    return self
end

function Bar:set_pct(v)
    if v < 0 then v = 0 end
    if v > 1 then v = 1 end
    if math.abs(v - self.pct) < 0.002 then return end
    self.pct = v
    self:damage()
end

function Bar:draw(cr)
    local x, y = self.x0, self.y0
    local w, h = self:getWidth(), self.h
    local r = h / 2
    cairo.set_rgb(cr, 0.14, 0.14, 0.17)
    cairo.rounded_rect(cr, x, y, w, h, r)
    cairo.fill(cr)
    local pw = w * self.pct
    if pw > 0.5 then
        cairo.set_rgb(cr, self.color_fill[1],
            self.color_fill[2], self.color_fill[3])
        cairo.rounded_rect(cr, x, y, pw, h, r)
        cairo.fill(cr)
    end
    cairo.set_rgb(cr, 0.30, 0.30, 0.36)
    cairo.set_line_width(cr, 1)
    cairo.rounded_rect(cr, x + 0.5, y + 0.5, w - 1, h - 1, r)
    cairo.stroke(cr)
end

local function human_bytes(n)
    n = n or 0
    if n < 1024 then return n .. " B" end
    if n < 1024 * 1024 then return string.format("%.1f KB", n / 1024) end
    if n < 1024 * 1024 * 1024 then
        return string.format("%.1f MB", n / (1024 * 1024))
    end
    return string.format("%.2f GB", n / (1024 * 1024 * 1024))
end

local function human_time(sec)
    if not sec or sec ~= sec or sec < 0 then return "" end
    sec = math.floor(sec + 0.5)
    if sec < 60 then return sec .. " s" end
    local m = math.floor(sec / 60)
    local s = sec % 60
    if m < 60 then return string.format("%d min %02d s", m, s) end
    return string.format("%d h %02d min", math.floor(m / 60), m % 60)
end

-- opts:
--   parent_win  Window padre
--   srv         Server
--   theme       Tabla de tema
--   handle      Handle de ops_async
--   mode        "copy" | "move"
--   on_done(errors)   llamada al terminar (una sola vez)
--   on_cancel()       llamada si el usuario cancela
function M.show(opts)
    if _current then _current:close() end

    local parent  = opts.parent_win
    local srv     = opts.srv
    local T       = opts.theme
    local handle  = opts.handle
    local mode    = opts.mode or "copy"
    local on_done = opts.on_done
    local on_cancel = opts.on_cancel

    local VERBS = {
        copy     = "Copiando",
        move     = "Pasando",
        extract  = "Extrayendo",
        compress = "Comprimiendo",
    }
    local verb = VERBS[mode] or VERBS.copy
    local total_items = (handle and handle.total_items) or 0
    local title = string.format("%s %d %s", verb,
        total_items,
        total_items == 1 and "elemento" or "elementos")

    local win
    local state = { done = false }
    local btn_action = "cancel"   -- "cancel" | "close"
    local close_dialog
    local finish
    local timer_h

    local bar = Bar.new(14)
    local file_bar = Bar.new(6, { 0.34, 0.52, 0.70 })

    local pct_lbl = W.Text.new {
        text = "0%",
        font = "DejaVu Sans Bold 12",
        align = "right", valign = "center",
        r = T.fg_rgb[1], g = T.fg_rgb[2], b = T.fg_rgb[3],
    }
    local current_lbl = W.Text.new {
        text = "",
        font = "DejaVu Sans Bold 10",
        align = "left", valign = "center",
        r = T.fg_rgb[1], g = T.fg_rgb[2], b = T.fg_rgb[3],
    }
    local detail_lbl = W.Text.new {
        text = "",
        font = "DejaVu Sans Mono 9",
        align = "left", valign = "center",
        r = T.muted_rgb[1], g = T.muted_rgb[2], b = T.muted_rgb[3],
    }
    local errors_lbl = W.Text.new {
        text = "",
        font = "DejaVu Sans Mono 9",
        align = "left", valign = "top",
        r = 0.92, g = 0.45, b = 0.45,
    }

    local btn = W.Button.new {
        text = "Cancelar",
        font = "DejaVu Sans 10",
        padding_x = 18, padding_y = 6,
        corner_radius = 4,
        color_normal  = { 0.40, 0.18, 0.18 },
        color_hover   = { 0.52, 0.24, 0.24 },
        color_pressed = { 0.28, 0.12, 0.12 },
        color_border  = { 0.62, 0.32, 0.32 },
        color_text    = { 0.95, 0.95, 0.95 },
        on_click = function()
            if btn_action == "close" then
                close_dialog()
            else
                if handle then handle:cancel() end
                if on_cancel then on_cancel() end
                close_dialog()
            end
        end,
    }

    close_dialog = function()
        if timer_h then timer_h:cancel() timer_h = nil end
        _current = nil
        if win and not win.destroyed then
            pcall(xcb.ungrab_pointer, srv.conn)
            win:close("progress")
            win = nil
        end
    end

    local function update()
        if not handle then return end
        local st = handle:tick()

        local pct = 0
        if st.total_bytes and st.total_bytes > 0 then
            pct = math.min(1, (st.bytes_done or 0) / st.total_bytes)
        elseif (st.total_items or 0) > 0 then
            pct = math.min(1, (st.done_items or 0) / st.total_items)
        end
        bar:set_pct(pct)
        pct_lbl:set_text(string.format("%d%%", math.floor(pct * 100 + 0.5)))

        local name = st.current or ""
        if #name > 52 then name = name:sub(1, 49) .. "..." end
        current_lbl:set_text(name)

        file_bar:set_pct((st.current_total or 0) > 0
            and ((st.current_done or 0) / st.current_total) or 0)

        local parts = {
            string.format("%d / %d", st.done_items or 0,
                st.total_items or 0),
            string.format("%s de %s", human_bytes(st.bytes_done),
                human_bytes(st.total_bytes)),
        }
        if st.speed_bps and st.speed_bps > 0 then
            parts[#parts + 1] = human_bytes(st.speed_bps) .. "/s"
        end
        if st.eta_sec and st.eta_sec > 0 and st.eta_sec < 86400 then
            parts[#parts + 1] = "faltan " .. human_time(st.eta_sec)
        end
        detail_lbl:set_text(table.concat(parts, "  ·  "))
    end

    finish = function()
        if state.done then return end
        state.done = true
        btn_action = "close"
        btn:set_text("Cerrar")
        btn:set_colors({
            normal  = { 0.30, 0.55, 0.35 },
            hover   = { 0.38, 0.65, 0.42 },
            pressed = { 0.22, 0.42, 0.28 },
            border  = { 0.45, 0.65, 0.50 },
        })
        local st = handle and handle:status() or {}
        local nerr = #(st.errors or {})
        if st.cancelled then
            current_lbl:set_text("Operación cancelada")
        elseif nerr > 0 then
            current_lbl:set_text(string.format(
                "Completado con %d error(es)", nerr))
            -- Mostrar hasta los primeros 3 errores.
            local shown = {}
            for i = 1, math.min(3, nerr) do
                shown[i] = st.errors[i]
            end
            local etext = table.concat(shown, "\n")
            if nerr > 3 then
                etext = etext .. string.format("\n... y %d más", nerr - 3)
            end
            errors_lbl:set_text(etext)
        else
            current_lbl:set_text("Completado")
        end
        bar:set_pct(1)
        file_bar:set_pct(1)
        pct_lbl:set_text(st.cancelled and "" or "100%")
        detail_lbl:set_text(string.format("%d de %d elementos",
            st.done_items or 0, st.total_items or 0))
        if win then win:damage_all() end
        if on_done then on_done(st.errors or {}) end
        -- Sin errores se cierra solo tras un momento. Con errores
        -- (o cancelado) queda abierto para que el usuario los lea.
        if nerr == 0 and not st.cancelled then
            srv:add_timeout(900, function()
                if win and not win.destroyed then close_dialog() end
            end)
        end
    end

    local title_lbl = W.Text.new {
        text = title,
        font = "DejaVu Sans Bold 12",
        align = "left", valign = "center",
        r = T.fg_rgb[1], g = T.fg_rgb[2], b = T.fg_rgb[3],
    }

    local inner = W.Group.new {
        orientation = "vertical",
        spacing = 10,
        padding = PAD,
        children = {
            { widget = title_lbl, weight = 0 },
            { widget = current_lbl, weight = 0 },
            { widget = W.Group.new {
                orientation = "horizontal",
                spacing = 10,
                children = {
                    { widget = bar, weight = 1 },
                    { widget = pct_lbl, weight = 0 },
                },
              }, weight = 0 },
            { widget = detail_lbl, weight = 0 },
            { widget = file_bar, weight = 0 },
            { widget = errors_lbl, weight = 1 },
            { widget = W.Group.new {
                orientation = "horizontal",
                spacing = 8,
                children = {
                    { widget = W.Text.new { text = "", min_width = 1 }, weight = 1 },
                    { widget = btn, weight = 0 },
                },
              }, weight = 0 },
        },
    }

    local px = math.floor((parent.width  - WIN_W) / 2)
    local py = math.floor((parent.height - WIN_H) / 2)
    if px < 10 then px = 10 end
    if py < 10 then py = 10 end

    win = Window.new(srv, {
        parent_window = parent,
        kind = "child",
        width = WIN_W, height = WIN_H,
        x = px, y = py,
        disable_q_close = true,
        title = title,
        on_draw = function(cr, cw, ch)
            local bg  = T.bg_card_rgb or T.bg_rgb
            local sep = T.separator_rgb or { 0.2, 0.2, 0.2 }
            cairo.set_rgb(cr, bg[1], bg[2], bg[3])
            cairo.rectangle(cr, 0, 0, cw, ch)
            cairo.fill(cr)
            cairo.set_rgb(cr, sep[1], sep[2], sep[3])
            cairo.set_line_width(cr, 1)
            cairo.rectangle(cr, 0.5, 0.5, cw - 1, ch - 1)
            cairo.stroke(cr)
        end,
        on_key = function(key)
            if key.pressed and key.name == "Escape" then
                if btn_action == "close" then
                    close_dialog()
                else
                    if handle then handle:cancel() end
                    if on_cancel then on_cancel() end
                    close_dialog()
                end
            end
        end,
        on_mouse = function(mx, my, button)
            if button ~= 1 then return end
            if mx < 0 or my < 0 or mx >= WIN_W or my >= WIN_H then
                -- Click fuera solo cierra si ya termino. Durante la
                -- operacion no se cierra para no cancelar por
                -- accidente.
                if state.done then close_dialog() end
            end
        end,
    })

    win:set_root(inner)
    xcb.grab_pointer(srv.conn, win.id)

    timer_h = srv:add_timer(100, function()
        if not win or win.destroyed then
            if timer_h then timer_h:cancel() timer_h = nil end
            return
        end
        if state.done then return end
        update()
        if handle and handle:is_done() then
            finish()
        end
    end)

    update()

    _current = { close = close_dialog }
    log.info("progress", "abierto: %s", title)
end

-- track: monitorizacion de una operacion SIN abrir el dialogo
-- de entrada. Se usa para operaciones que suelen ser rapidas
-- (extraccion de un tar chico, pegar 3 archivos): la vista se
-- refresca igual al terminar y el dialogo SOLO aparece si la
-- operacion tarda mas de grace_ms.
--
-- opts:
--   parent_win, srv, theme   (los mismos de M.show)
--   handle                   handle con tick/is_done/status/cancel
--   mode                     "copy" | "move" | "extract" | "compress"
--   refresh                  function() llamado SIEMPRE al terminar
--                            (y otra vez 150 ms despues, por los
--                            filesystems que reflejan el cambio
--                            unos ms tarde)
--   on_done / on_cancel      callbacks optativos (solo si el
--                            dialogo llego a abrirse)
--   threshold_bytes          bajo este total nunca se abre dialogo
--                            (default 1 MB)
--   grace_ms                 default 400
function M.track(opts)
    local srv    = opts.srv
    local handle = opts.handle
    if not srv or not handle then return end

    local timer = require("lib.timer")
    local threshold = opts.threshold_bytes or (1024 * 1024)
    local grace     = opts.grace_ms or 400
    -- Los handles de archvos (tar/zip) no traen total_bytes; su
    -- tamano es en items. Solo lo consideramos pequeño si ambos
    -- indicadores dicen que es trivial.
    local small_op  = (handle.total_bytes or 0) < threshold
        and (handle.total_items or 0) <= 1
    local shown     = false
    local start_t   = timer.now_ms()

    local function done_refresh()
        local errors = handle:status().errors or {}
        for _, e in ipairs(errors) do
            log.warn("files", "ops: %s", e)
        end
        if opts.refresh then
            opts.refresh()
            local w = opts.parent_win
            if w then
                srv:add_timeout(150, function()
                    if w and not w.destroyed then opts.refresh() end
                end)
            end
        end
    end

    local poll_tm
    poll_tm = srv:add_timer(60, function()
        if handle:is_done() then
            poll_tm:cancel()
            done_refresh()
            return
        end
        if shown or small_op then return end
        if (timer.now_ms() - start_t) < grace then return end
        shown = true
        M.show {
            parent_win = opts.parent_win,
            srv        = srv,
            theme      = opts.theme,
            handle     = handle,
            mode       = opts.mode,
            on_done    = opts.on_done,
            on_cancel  = opts.on_cancel,
        }
    end)
end

function M.close_current()
    if _current then _current:close() end
end

return M
