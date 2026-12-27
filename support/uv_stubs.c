/* libuv is not linked: the benchmarks never use these file-metadata/tempfile calls. */
#include <uv.h>
#include <stdlib.h>
#include <string.h>
const char *uv_strerror(int e) { return strerror(-e); }
void uv_fs_req_cleanup(uv_fs_t *r) { (void)r; }
int uv_os_tmpdir(char *b, size_t *s) { (void)b; (void)s; abort(); }
int uv_fs_unlink(uv_loop_t *l, uv_fs_t *r, const char *p, uv_fs_cb c) { abort(); }
int uv_fs_mkdtemp(uv_loop_t *l, uv_fs_t *r, const char *p, uv_fs_cb c) { abort(); }
int uv_fs_mkstemp(uv_loop_t *l, uv_fs_t *r, const char *p, uv_fs_cb c) { abort(); }
int uv_fs_stat(uv_loop_t *l, uv_fs_t *r, const char *p, uv_fs_cb c) { abort(); }
int uv_fs_lstat(uv_loop_t *l, uv_fs_t *r, const char *p, uv_fs_cb c) { abort(); }
int uv_fs_link(uv_loop_t *l, uv_fs_t *r, const char *p, const char *q, uv_fs_cb c) { abort(); }
