/*
 * Ryujinx macOS launcher (arm64, adhoc-signed)
 *
 * The rebuilt bundle is a normal framework-dependent .NET app:
 *
 *   Ryujinx.app/Contents/MacOS/Ryujinx            <- this launcher
 *   Ryujinx.app/Contents/Resources/app/           <- Ryujinx assemblies + runtimeconfig
 *   Ryujinx.app/Contents/Resources/dotnet/        <- private .NET runtime (host + shared)
 *   Ryujinx.app/Contents/Frameworks/              <- native deps (MoltenVK, SDL3, Skia, ...)
 *
 * macOS 27 + .NET 11 needs three things a plain apphost cannot express:
 *   1. DOTNET_ROOT must point at the private runtime (LaunchServices has no env).
 *   2. DYLD_FALLBACK_LIBRARY_PATH must cover Frameworks/ so that the bare-name
 *      dlopen("libMoltenVK.dylib") from the managed Vulkan backend resolves when
 *      the working directory is "/".
 *   3. Output must go somewhere visible: launched from Finder there is no tty,
 *      and the interesting failures happen before the app can open its own log.
 *
 * Removed 2026-12-05: the DOTNET_/COMPlus_EnableMachExceptions settings. They are
 * not consumed by .NET 11 (the only real knob is PAL_MachExceptionMode) and never
 * prevented the macOS 27 EXC_GUARD kill (see reports/runtime/byte-patch-validation.md).
 *
 * Optional environment:
 *   RYUJINX_CONSOLE_LOG=/path     override the console log location
 *   RYUJINX_CRASH_DUMPS=1         enable .NET minidumps in the log directory
 *   RYUJINX_DOTNET_ROOT=/path     override the private runtime location
 *   RYUJINX_MACH_EXCEPTIONS=pal7  forensic only: sets PAL_MachExceptionMode=7,
 *                                 which disables mach exception translation
 *                                 (process exits 139 with no managed exception text)
 */

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define LOG_ROTATE_BYTES (20 * 1024 * 1024)

static void log_line(int fd, const char *fmt, ...)
{
    /* Best-effort: formatted output is only used for the launch banner and for
       reporting exec failures, so a partial write is acceptable. */
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n > 0) {
        size_t want = (size_t)n < sizeof(buf) ? (size_t)n : sizeof(buf);
        ssize_t ignored = write(fd, buf, want);
        (void)ignored;
    }
}

static int open_console_log(char *path, size_t path_len)
{
    const char *override = getenv("RYUJINX_CONSOLE_LOG");
    if (override && *override) {
        snprintf(path, path_len, "%s", override);
        char *slash = strrchr(path, '/');
        if (slash) {
            *slash = '\0';
            mkdir(path, 0755); /* may already exist */
            *slash = '/';
        }
    } else {
        const char *home = getenv("HOME");
        if (!home || !*home)
            return -1;
        char dir[PATH_MAX];
        snprintf(dir, sizeof(dir), "%s/Library/Logs/Ryujinx", home);
        mkdir(dir, 0755);
        snprintf(path, path_len, "%s/console.log", dir);

        struct stat st;
        if (stat(path, &st) == 0 && st.st_size > LOG_ROTATE_BYTES) {
            char old[PATH_MAX];
            snprintf(old, sizeof(old), "%s/console.1.log", dir);
            rename(path, old);
        }
    }

    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    return fd;
}

int main(int argc, char **argv)
{
    char exe[PATH_MAX];
    uint32_t size = (uint32_t)sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) != 0)
        return 126;

    char resolved[PATH_MAX];
    if (!realpath(exe, resolved))
        return 126;

    /* resolved = <app>/Contents/MacOS/Ryujinx */
    char *slash = strrchr(resolved, '/');
    if (!slash)
        return 126;
    *slash = '\0'; /* <app>/Contents/MacOS */

    char contents[PATH_MAX], contents_real[PATH_MAX];
    snprintf(contents, sizeof(contents), "%s/..", resolved);
    if (!realpath(contents, contents_real))
        return 126;

    char dotnet_root[PATH_MAX], dotnet[PATH_MAX], app_dir[PATH_MAX], dll[PATH_MAX];
    char frameworks[PATH_MAX], dyld_path[PATH_MAX * 2], runtimeconfig[PATH_MAX];

    const char *dotnet_override = getenv("RYUJINX_DOTNET_ROOT");
    if (dotnet_override && *dotnet_override)
        snprintf(dotnet_root, sizeof(dotnet_root), "%s", dotnet_override);
    else
        snprintf(dotnet_root, sizeof(dotnet_root), "%s/Resources/dotnet", contents_real);

    snprintf(dotnet, sizeof(dotnet), "%s/dotnet", dotnet_root);
    snprintf(app_dir, sizeof(app_dir), "%s/Resources/app", contents_real);
    snprintf(dll, sizeof(dll), "%s/Ryujinx.dll", app_dir);
    snprintf(frameworks, sizeof(frameworks), "%s/Frameworks", contents_real);
    snprintf(runtimeconfig, sizeof(runtimeconfig), "%s/Ryujinx.runtimeconfig.json", app_dir);

    if (access(dotnet, X_OK) != 0) {
        fprintf(stderr, "Ryujinx launcher: private runtime not executable: %s (%s)\n",
                dotnet, strerror(errno));
        return 126;
    }
    if (access(dll, R_OK) != 0) {
        fprintf(stderr, "Ryujinx launcher: managed entrypoint missing: %s (%s)\n",
                dll, strerror(errno));
        return 126;
    }
    if (access(runtimeconfig, R_OK) != 0) {
        fprintf(stderr, "Ryujinx launcher: runtimeconfig missing: %s\n", runtimeconfig);
        return 126;
    }

    /* 1. Private runtime, never fall back to a system-wide install. */
    setenv("DOTNET_ROOT", dotnet_root, 1);
    setenv("DOTNET_MULTILEVEL_LOOKUP", "0", 1);

    /* 2. Native libraries live in Frameworks/; keep the app dir as a second
          search path for assembly-adjacent native shims. */
    snprintf(dyld_path, sizeof(dyld_path), "%s:%s", frameworks, app_dir);
    setenv("DYLD_FALLBACK_LIBRARY_PATH", dyld_path, 1);

    /* 3. Forensic instrumentation only. PAL_MachExceptionMode=7 turns the
          otherwise invisible EXC_GUARD kill into an ordinary SIGSEGV with a real
          fault address, at the cost of losing managed exception translation.
          Do not enable it for normal play. */
    const char *mach_mode = getenv("RYUJINX_MACH_EXCEPTIONS");
    int mach_mode_pal7 = (mach_mode && strcmp(mach_mode, "pal7") == 0);
    if (mach_mode_pal7) {
        setenv("PAL_MachExceptionMode", "7", 1);
    }

    /* 4. Make failures observable before the app can initialize its own logging. */
    char log_path[PATH_MAX];
    int log_fd = open_console_log(log_path, sizeof(log_path));

    if (getenv("RYUJINX_CRASH_DUMPS")) {
        if (!getenv("DOTNET_DbgEnableMiniDump"))
            setenv("DOTNET_DbgEnableMiniDump", "1", 1);
        if (!getenv("DOTNET_DbgMiniDumpType"))
            setenv("DOTNET_DbgMiniDumpType", "2", 1); /* full dump */
        if (!getenv("DOTNET_DbgMiniDumpName")) {
            static char dump[PATH_MAX];
            const char *home = getenv("HOME");
            snprintf(dump, sizeof(dump), "%s/Library/Logs/Ryujinx/crash.%%p.dmp",
                     (home && *home) ? home : "/tmp");
            setenv("DOTNET_DbgMiniDumpName", dump, 1);
        }
    }

    if (log_fd >= 0) {
        char stamp[64];
        time_t now = time(NULL);
        struct tm tm;
        localtime_r(&now, &tm);
        strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &tm);

        log_line(log_fd, "==== Ryujinx launch %s ====\n", stamp);
        log_line(log_fd, "bundle:   %s\n", contents_real);
        log_line(log_fd, "runtime:  %s\n", dotnet_root);
        if (mach_mode_pal7) {
            log_line(log_fd, "PAL_MachExceptionMode=7 (forensic: managed exception translation disabled)\n");
        } else if (mach_mode && *mach_mode) {
            log_line(log_fd, "ignored RYUJINX_MACH_EXCEPTIONS=%s (only 'pal7' is supported)\n", mach_mode);
        }
        fsync(log_fd);

        dup2(log_fd, STDOUT_FILENO);
        dup2(log_fd, STDERR_FILENO);
        if (log_fd > STDERR_FILENO)
            close(log_fd);
    }

    char **args = calloc((size_t)argc + 2, sizeof(char *));
    if (!args)
        return 127;
    args[0] = dotnet;
    args[1] = dll;
    for (int i = 1; i < argc; i++)
        args[i + 1] = argv[i];
    args[argc + 1] = NULL;

    execv(dotnet, args);

    /* exec failed: report on stderr (already redirected to the log if possible). */
    fprintf(stderr, "Ryujinx launcher: execv(%s) failed: %s\n", dotnet, strerror(errno));
    return 127;
}
