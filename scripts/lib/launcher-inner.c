// launcher-inner.c — macOS 27 兼容的间接启动器：
// 可执行代码全部放在 Contents/Resources/app（codesign 不把它当嵌套代码），
// 本 launcher 位于 Contents/MacOS/Ryujinx，负责 exec 真正的 apphost。
// 这样自包含多文件发布（含被替换的 libcoreclr.dylib）既能被签名，也能被验证。
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    char exe[4096];
    uint32_t size = sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) != 0) return 1;

    char real[4096];
    if (!realpath(exe, real)) return 1;
    char *slash = strrchr(real, '/');
    if (!slash) return 1;
    *slash = 0;                       // .../Ryujinx.app/Contents/MacOS

    char apppath[8192], inner[8192], dyld[16384];
    snprintf(apppath, sizeof(apppath), "%s/../Resources/app", real);
    char realapp[4096];
    if (!realpath(apppath, realapp)) {
        fprintf(stderr, "launcher: missing payload dir %s\n", apppath);
        return 1;
    }
    snprintf(inner, sizeof(inner), "%s/Ryujinx", realapp);
    if (access(inner, X_OK) != 0) {
        fprintf(stderr, "launcher: payload apphost not executable: %s\n", inner);
        return 1;
    }
    snprintf(dyld, sizeof(dyld), "%s:%s/../Frameworks", realapp, real);
    setenv("DYLD_FALLBACK_LIBRARY_PATH", dyld, 1);

    char **args = calloc((size_t)argc + 1, sizeof(char *));
    if (!args) return 1;
    args[0] = inner;
    for (int i = 1; i < argc; i++) args[i] = argv[i];
    execv(inner, args);
    perror("launcher: execv");
    return 1;
}
