/*
 * Termux/Android: hard links are denied by SELinux in app storage, so link(2) fails
 * with EACCES. renameat2(RENAME_NOREPLACE) gives the same atomic "publish only if
 * absent" guarantee. Returns 0 or a positive errno.
 */
#define _GNU_SOURCE
#include <node_api.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <unistd.h>
#include <sys/syscall.h>
#include <linux/fs.h>

static int read_path(napi_env env, napi_value value, char *out) {
  size_t len = 0;
  if (napi_get_value_string_utf8(env, value, out, PATH_MAX, &len) != napi_ok) return EINVAL;
  if (len >= PATH_MAX - 1) return ENAMETOOLONG;
  return 0;
}

static napi_value rename_no_replace(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2];
  napi_value result;
  char from[PATH_MAX], to[PATH_MAX];
  int err = 0;
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 2) err = EINVAL;
  if (!err) err = read_path(env, argv[0], from);
  if (!err) err = read_path(env, argv[1], to);
  if (!err && syscall(SYS_renameat2, AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE) != 0) err = errno;
  napi_create_int32(env, err, &result);
  return result;
}

NAPI_MODULE_INIT() {
  napi_value fn;
  napi_create_function(env, "renameNoReplace", NAPI_AUTO_LENGTH, rename_no_replace, NULL, &fn);
  napi_set_named_property(env, exports, "renameNoReplace", fn);
  return exports;
}
