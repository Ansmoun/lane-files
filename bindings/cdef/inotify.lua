-- cdef para inotify (glibc). Lo usan tab/watcher.lua para el
-- auto-refresh de la carpeta visible.

local ffi = require("ffi")

ffi.cdef[[
struct inotify_event {
    int         wd;
    unsigned int mask;
    unsigned int cookie;
    unsigned int len;
    char        name[];
};

int inotify_init(void);
int inotify_add_watch(int fd, const char *pathname, unsigned int mask);
int inotify_rm_watch(int fd, int wd);
int close(int fd);
long read(int fd, void *buf, unsigned long count);
int fcntl(int fd, int cmd, int arg);
]]

return ffi
