# lane-files

Gestor de archivos para [LaneTK](https://github.com/Ansmoun/LaneTK).
Navegación en vista de iconos o lista, sidebar con secciones
colapsables y dispositivos, panel de vista previa, papelera, diálogos
de progreso para copiar/mover/pegar y menú contextual.

Forma parte del ecosistema del entorno
[Lane](https://github.com/Ansmoun/Lane) pero es autónomo: puede
instalarse sin el entorno completo, siempre que LaneTK esté presente.

## Requisitos

- LuaJIT
- LaneTK en `/opt/lanetk` o clonado en `~/proyectos/lanetk`
- Servidor X
- `xdg-open` para abrir archivos

## Instalación

```sh
git clone https://github.com/Ansmoun/lane-files.git
cd lane-files
sudo tools/install.sh
```

El install copia el .desktop a `~/.local/share/applications/` para que
aparezca en el menú de aplicaciones.

## Uso

```sh
/opt/lane-files/run app.lua              # abre en $HOME
/opt/lane-files/run app.lua /ruta/ini    # abre en la ruta indicada
```

O desde el working tree:

```sh
./run app.lua [ruta]
```

### Modo selector

La misma app funciona como selector de archivos o directorios para
otras aplicaciones (por ejemplo, el diálogo "abrir con" de lane-files
mismo o un launcher):

```sh
/opt/lane-files/run app.lua --pick-file          # selector de archivo
/opt/lane-files/run app.lua --pick-dir           # selector de directorio
/opt/lane-files/run app.lua --pick-file /ruta    # selector con ruta inicial
```

En modo selector, la ventana muestra botones Aceptar/Cancelar y `Enter`
sobre un elemento lo selecciona. La ruta elegida se imprime a stdout y
el proceso termina con código 0. Si el usuario cancela, termina con
código 1.

## Licencia

GPL-3.0. Ver [LICENSE](LICENSE).
