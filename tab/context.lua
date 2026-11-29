-- context: menú contextual de click derecho.
-- Construye la lista de items según el objeto bajo el cursor
-- (entrada, fondo) y las acciones disponibles en el portapapeles.

local M = {}

-- Construye los items del menú para una entrada concreta.
-- Devuelve array de tablas compatibles con W.ContextMenu.
--
-- opts:
--   on_open       -- function() abre la entrada
--   on_open_with  -- function() abre con diálogo (opcional, futuro)
--   on_copy       -- function()
--   on_cut        -- function()
--   on_rename     -- function()
--   on_trash      -- function()
--   on_delete     -- function()
--   on_copy_path  -- function()
--   on_properties -- function() (futuro)
--   can_paste     -- bool, hay algo en el portapapeles
--   is_dir        -- bool, la entrada es un directorio
function M.for_entry(opts)
    local items = {}

    items[#items + 1] = {
        label = "Abrir",
        on_click = opts.on_open,
    }
    if opts.is_dir and opts.on_open_new_tab then
        items[#items + 1] = {
            label = "Abrir en nueva ventana",
            on_click = opts.on_open_new_tab,
        }
    end

    items[#items + 1] = { sep = true }

    items[#items + 1] = {
        label = "Copiar",
        on_click = opts.on_copy,
    }
    items[#items + 1] = {
        label = "Cortar",
        on_click = opts.on_cut,
    }
    items[#items + 1] = {
        label = "Renombrar",
        on_click = opts.on_rename,
    }

    items[#items + 1] = { sep = true }

    -- "Abrir con..." solo tiene sentido para archivos, no para
    -- carpetas. En una carpeta la acción natural es navegar, no
    -- elegir aplicación.
    if not opts.is_dir then
        items[#items + 1] = {
            label = "Abrir con...",
            on_click = opts.on_open_with,
        }
    end

    -- Archivos comprimidos: extraer aquí / en otra carpeta.
    if opts.is_archive and opts.on_extract_here then
        items[#items + 1] = {
            label = "Extraer aquí",
            on_click = opts.on_extract_here,
        }
        if opts.on_extract_to then
            items[#items + 1] = {
                label = "Extraer en...",
                on_click = opts.on_extract_to,
            }
        end
    end

    -- Comprimir la selección (uno o varios).
    if opts.on_compress then
        items[#items + 1] = {
            label = "Comprimir...",
            on_click = opts.on_compress,
        }
    end

    -- Crear enlace simbólico (solo una entrada, como PCManFM).
    if opts.on_symlink and opts.single then
        items[#items + 1] = {
            label = "Crear enlace",
            on_click = opts.on_symlink,
        }
    end

    items[#items + 1] = { sep = true }
    items[#items + 1] = {
        label = "Copiar ruta",
        on_click = opts.on_copy_path,
    }
    items[#items + 1] = {
        label = "Propiedades",
        on_click = opts.on_properties,
    }

    items[#items + 1] = { sep = true }

    items[#items + 1] = {
        label = "Enviar a papelera",
        color = { 0.9, 0.5, 0.3 },
        on_click = opts.on_trash,
    }
    items[#items + 1] = {
        label = "Borrar permanentemente",
        color = { 0.9, 0.3, 0.3 },
        on_click = opts.on_delete,
    }

    return items
end

-- Items de "Ordenar por". Compartido por el menu Ver y el menu
-- contextual del fondo: ambos deben reflejar el criterio actual.
--
--   state    -- State del tab (sort_by, sort_desc)
--   refresh  -- function() para reordenar la vista
function M.sort_items(state, refresh)
    local function mark(c)
        return (state.sort_by == c) and "\xe2\x9c\x93 " or ""
    end
    local function set(c)
        return function()
            state.sort_by = c
            state.sort_desc = false
            if refresh then refresh() end
        end
    end
    return {
        { label = mark("name") .. "Nombre", on_click = set("name") },
        { label = mark("size") .. "Tamaño", on_click = set("size") },
        { label = mark("mtime") .. "Fecha de modificación",
          on_click = set("mtime") },
        { label = mark("type") .. "Tipo", on_click = set("type") },
        { sep = true },
        { label = (state.sort_desc and "\xe2\x9c\x93 " or "") .. "Descendente",
          on_click = function()
              state.sort_desc = not state.sort_desc
              if refresh then refresh() end
          end },
    }
end

-- Construye los items para el fondo (sin entrada bajo el cursor).
function M.for_background(opts)
    local items = {}

    items[#items + 1] = {
        label = "Pegar",
        enabled = opts.can_paste and true or false,
        on_click = opts.on_paste,
    }

    items[#items + 1] = { sep = true }

    items[#items + 1] = {
        label = "Crear carpeta",
        on_click = opts.on_mkdir,
    }
    items[#items + 1] = {
        label = "Crear archivo",
        on_click = opts.on_touch,
    }

    if opts.sort_submenu then
        items[#items + 1] = { sep = true }
        items[#items + 1] = {
            label = "Ordenar por",
            submenu = opts.sort_submenu,
        }
    end

    items[#items + 1] = { sep = true }

    items[#items + 1] = {
        label = "Abrir terminal aquí",
        on_click = opts.on_terminal,
    }

    items[#items + 1] = {
        label = "Refrescar",
        on_click = opts.on_refresh,
    }

    return items
end

return M
