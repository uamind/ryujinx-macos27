/*
 * interposer.c — macOS 27.3 / .NET 11 EXC_GUARD 取证用 DYLD interposer（只取证，不修复）
 *
 * 结论前提（t7）：
 *   - 伪造 thread_set_state 成 KERN_SUCCESS 不是修复。coreclr 的
 *     MachExceptionInfo::RestoreState 是把 PC 写回故障指令的唯一路径；跳过它再 resume，
 *     故障线程会卡在 while(TRUE) sched_yield()，崩溃变成挂死（实测 IMS_FAKE=all 即挂死）。
 *   - 因此本 interposer 默认**不做任何伪造**，只观测与定位。
 *
 * 观测点：
 *  (A) thread_set_state：记录调用者函数（RestoreState=forward 路径 / SEHExceptionThread=通知路径）、
 *      flavor、目标线程；对 RestoreState 额外解码其 this（x20）指向的 MachExceptionInfo：
 *      exception type / codeCnt / code[0] / code[1]（= fault 地址）。
 *  (B) thread_swap_exception_ports：记录异常端口安装与前置 handler（实测恒为 0）。
 *  (C) mach_msg：仅当 IMS_TRACE_MSG=1 时，拦截 msgh_id==2 的 forward 请求并 dump 载荷。
 *
 * 原函数指针只能取自 __DATA,__interpose 表项第二字段（注入 dylib 在镜像首位，dlsym 全部
 * 返回被 interpose 的地址，实测）。
 *
 * 环境变量：
 *   IMS_LOG=/path              日志（默认 /tmp/ims.interposer.log）
 *   IMS_VERBOSE=1              记录每次 thread_set_state（含通知路径）
 *   IMS_ABORT_ON_RESTORE=1     一旦命中 RestoreState 调用点，dump 后立即退出（exit 139），
 *                              用于把「静默消失」变成一个可定位的终点
 *   IMS_TRACE_MSG=1            启用 mach_msg 观测（默认关；开启有扰动运行时的风险，见报告）
 *   IMS_ABORT_ON_FORWARD=1     配合 TRACE_MSG：看到 msgh_id==2 的发送就 dump + 退出
 *   IMS_FAKE=off|restore|all   仅用于对照实验；默认 off。all 会挂死，仅供复现失败模式
 */

#define _DARWIN_C_SOURCE 1
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <dlfcn.h>
#include <sys/time.h>

#include <mach/mach.h>
#include <mach/mach_types.h>
#include <mach/mach_vm.h>
#include <mach/thread_act.h>
#include <mach/message.h>
#include <mach/exception_types.h>
#include <mach/port.h>
#include <mach/arm/thread_status.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>

struct ims_ent { const void *r; const void *e; };
extern struct ims_ent ims_i_tss, ims_i_swap, ims_i_msg;

static int g_fd = -1;
static int g_verbose = 0;
static int g_abort_restore = 0;
static int g_trace_msg = 0;
static int g_abort_forward = 0;
static int g_fake_mode = 0;          /* 0=off 3=restore 2=all（仅对照实验） */
static pid_t g_pid = 0;
static double g_t0 = 0;
static uintptr_t g_coreclr_lo = 0, g_coreclr_hi = 0;
static char g_buf[4096];

static void log_emit(const char *fmt, ...)
{
    if (g_fd < 0) return;
    va_list ap; va_start(ap, fmt);
    int n = vsnprintf(g_buf, sizeof(g_buf), fmt, ap);
    va_end(ap);
    if (n > 0) { if (n > (int)sizeof(g_buf)) n = (int)sizeof(g_buf); ssize_t w = write(g_fd, g_buf, (size_t)n); (void)w; }
}
static double now_s(void) { struct timeval tv; gettimeofday(&tv, NULL); return (double)tv.tv_sec + tv.tv_usec / 1e6; }

static void describe_addr(uintptr_t addr, char *out, size_t outsz)
{
    Dl_info info;
    if (addr && dladdr((void *)addr, &info) && info.dli_fname) {
        const char *b = strrchr(info.dli_fname, '/'); b = b ? b + 1 : info.dli_fname;
        snprintf(out, outsz, "%s+0x%lx", b, (unsigned long)(addr - (uintptr_t)info.dli_fbase));
    } else snprintf(out, outsz, "0x%lx", (unsigned long)addr);
}
static const char *flavor_name(int f, char *t, size_t n)
{
    switch (f) {
    case 6:  return "ARM_THREAD_STATE64";
    case 17: return "ARM_NEON_STATE64";
    case 15: return "ARM_DEBUG_STATE64";
    case 4:  return "ARM_THREAD_STATE";
    default: snprintf(t, n, "flavor%d", f); return t;
    }
}
static const char *exc_name(int e)
{
    switch (e) {
    case EXC_BAD_ACCESS: return "EXC_BAD_ACCESS";
    case EXC_BAD_INSTRUCTION: return "EXC_BAD_INSTRUCTION";
    case EXC_ARITHMETIC: return "EXC_ARITHMETIC";
    case EXC_EMULATION: return "EXC_EMULATION";
    case EXC_SOFTWARE: return "EXC_SOFTWARE";
    case EXC_BREAKPOINT: return "EXC_BREAKPOINT";
    case EXC_SYSCALL: return "EXC_SYSCALL";
    case EXC_MACH_SYSCALL: return "EXC_MACH_SYSCALL";
    case EXC_RPC_ALERT: return "EXC_RPC_ALERT";
    case EXC_CRASH: return "EXC_CRASH";
    case EXC_RESOURCE: return "EXC_RESOURCE";
    case EXC_GUARD: return "EXC_GUARD";
    case EXC_CORPSE_NOTIFY: return "EXC_CORPSE_NOTIFY";
    default: return "EXC_?";
    }
}
static int safe_read(uintptr_t addr, void *buf, size_t len)
{
    mach_vm_size_t out = 0;
    kern_return_t kr = mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)addr,
                                              (mach_vm_size_t)len, (mach_vm_address_t)buf, &out);
    return kr == KERN_SUCCESS && out == len;
}
static const char *coreclr_func(uintptr_t off)
{
    if (off >= 0x371f9c && off < 0x372064) return "MachExceptionInfo::RestoreState";
    if (off >= 0x371764 && off < 0x371f9c) return "SEHExceptionThread";
    if (off >= 0x370da4 && off < 0x371000) return "CONTEXT_SetThreadContextOnPort";
    return NULL;
}
static void find_coreclr_range(void)
{
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || !strstr(name, "libcoreclr.dylib")) continue;
        const struct mach_header_64 *h = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!h) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        uintptr_t lo = (uintptr_t)h, hi = lo;
        const struct load_command *lc = (const struct load_command *)(h + 1);
        for (uint32_t c = 0; c < h->ncmds; c++) {
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *s = (const struct segment_command_64 *)lc;
                uintptr_t end = (uintptr_t)(s->vmaddr + s->vmsize + slide);
                if (end > hi) hi = end;
            }
            lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
        }
        g_coreclr_lo = lo; g_coreclr_hi = hi;
        return;
    }
}

/* ---------------- (A) thread_set_state ---------------- */
typedef kern_return_t (*fn_tss)(thread_t, int, thread_state_t, mach_msg_type_number_t);
kern_return_t ims_tss_c(uint64_t *ctx);

__attribute__((naked, used))
kern_return_t my_thread_set_state(thread_t thread, int flavor, thread_state_t state,
                                  mach_msg_type_number_t count)
{
    __asm__ volatile(
        "sub  sp, sp, #96\n"
        "stp  x0, x1, [sp, #0]\n"
        "stp  x2, x3, [sp, #16]\n"
        "str  x20, [sp, #32]\n"
        "str  x30, [sp, #40]\n"
        "mov  x0, sp\n"
        "bl   _ims_tss_c\n"
        "ldr  x20, [sp, #32]\n"
        "ldr  x30, [sp, #40]\n"
        "add  sp, sp, #96\n"
        "ret\n"
    );
}

kern_return_t ims_tss_c(uint64_t *ctx)
{
    thread_t thread = (thread_t)ctx[0];
    int flavor = (int)(int32_t)ctx[1];
    thread_state_t state = (thread_state_t)ctx[2];
    mach_msg_type_number_t count = (mach_msg_type_number_t)ctx[3];
    uintptr_t x20 = (uintptr_t)ctx[4];
    uintptr_t ra = (uintptr_t)ctx[5];

    if (!g_coreclr_lo) find_coreclr_range();

    Dl_info info; info.dli_fbase = NULL; info.dli_fname = NULL;
    dladdr((void *)ra, &info);
    int in_coreclr = g_coreclr_lo && ra >= g_coreclr_lo && ra < g_coreclr_hi;
    const char *fn = NULL;
    if (in_coreclr && info.dli_fbase) fn = coreclr_func(ra - (uintptr_t)info.dli_fbase);
    int is_restore = fn && !strcmp(fn, "MachExceptionInfo::RestoreState");

    /* RestoreState 里 x20 = this = MachExceptionInfo*：直接解出真实异常类型与 fault 信息 */
    int decoded = 0;
    int32_t et = -1, cc = -1;
    int64_t c0 = 0, c1 = 0;
    if (is_restore && x20) {
        struct { int32_t et, cc; int64_t c0, c1; } rec;
        if (safe_read(x20, &rec, sizeof rec) && rec.et >= 0 && rec.et <= 13 && rec.cc >= 0 && rec.cc <= 2) {
            et = rec.et; cc = rec.cc; c0 = rec.c0; c1 = rec.c1; decoded = 1;
        }
    }

    int should_log = g_verbose || is_restore || decoded || g_fake_mode;
    if (should_log) {
        char where[200], fname[32];
        describe_addr(ra, where, sizeof(where));
        log_emit("[%9.3f] TSS tid=%u flavor=%d(%s) cnt=%u caller=%s fn=%s",
                 now_s() - g_t0, (unsigned)thread, flavor,
                 flavor_name(flavor, fname, sizeof(fname)), (unsigned)count,
                 where, fn ? fn : "?");

        arm_thread_state64_t st;
        mach_msg_type_number_t sc = ARM_THREAD_STATE64_COUNT;
        memset(&st, 0, sizeof st);
        if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&st, &sc) == KERN_SUCCESS) {
            char pcs[200];
            describe_addr((uintptr_t)st.__pc, pcs, sizeof(pcs));
            log_emit(" tp_pc=%s lr=0x%llx sp=0x%llx",
                     pcs, (unsigned long long)st.__lr, (unsigned long long)st.__sp);
        }
        if (decoded)
            log_emit(" ** EXC=%d(%s) codeCnt=%d code0=0x%llx code1=0x%llx **",
                     et, exc_name(et), cc, (unsigned long long)c0, (unsigned long long)c1);
        else if (x20)
            log_emit(" x20=0x%lx", (unsigned long)x20);

        const char *act = "PASSTHRU";
        if (g_fake_mode == 2 || (g_fake_mode == 3 && is_restore)) act = "FAKE KERN_SUCCESS";
        log_emit(" -> %s\n", act);

        if (is_restore && g_abort_restore) {
            log_emit("[%9.3f] ABORT-ON-RESTORE：已捕获 forward 路径，按配置终止\n", now_s() - g_t0);
            _exit(139);
        }
    }

    if (g_fake_mode == 2 || (g_fake_mode == 3 && is_restore)) return KERN_SUCCESS;

    fn_tss real = (fn_tss)ims_i_tss.e;
    if ((const void *)real == (const void *)&my_thread_set_state) return KERN_FAILURE;
    return real(thread, flavor, state, count);
}

/* ---------------- (B) thread_swap_exception_ports ---------------- */
typedef kern_return_t (*fn_swap)(thread_t, exception_mask_t, mach_port_t, exception_behavior_t,
                                 thread_state_flavor_t, exception_mask_array_t,
                                 mach_msg_type_number_t *, exception_handler_array_t,
                                 exception_behavior_array_t, thread_state_flavor_array_t);
kern_return_t my_thread_swap_exception_ports(thread_t thread, exception_mask_t masks,
                                             mach_port_t new_port, exception_behavior_t behavior,
                                             thread_state_flavor_t flavor,
                                             exception_mask_array_t old_masks,
                                             mach_msg_type_number_t *old_count,
                                             exception_handler_array_t old_handlers,
                                             exception_behavior_array_t old_behaviors,
                                             thread_state_flavor_array_t old_flavors)
{
    fn_swap real = (fn_swap)ims_i_swap.e;
    if ((const void *)real == (const void *)&my_thread_swap_exception_ports) return KERN_FAILURE;
    kern_return_t kr = real(thread, masks, new_port, behavior, flavor, old_masks, old_count,
                            old_handlers, old_behaviors, old_flavors);
    mach_msg_type_number_t n = old_count ? *old_count : 0;
    log_emit("[%9.3f] SWAP tid=%u masks=0x%x new=%u behavior=0x%x kr=%d prev=%u",
             now_s() - g_t0, (unsigned)thread, (unsigned)masks, (unsigned)new_port,
             (unsigned)behavior, (int)kr, (unsigned)n);
    for (mach_msg_type_number_t i = 0; i < n && i < 8; i++)
        log_emit(" prev[%u]=%u", (unsigned)i, (unsigned)old_handlers[i]);
    log_emit("\n");
    return kr;
}

/* ---------------- (C) mach_msg（默认关） ---------------- */
typedef mach_msg_return_t (*fn_mm)(mach_msg_header_t *, mach_msg_option_t, mach_msg_size_t,
                                   mach_msg_size_t, mach_port_t, mach_msg_timeout_t, mach_port_t);

mach_msg_return_t my_mach_msg(mach_msg_header_t *msg, mach_msg_option_t option,
                              mach_msg_size_t send_size, mach_msg_size_t rcv_size,
                              mach_port_t rcv_name, mach_msg_timeout_t timeout, mach_port_t notify)
{
    fn_mm real = (fn_mm)ims_i_msg.e;
    if ((const void *)real == (const void *)&my_mach_msg) return MACH_SEND_INVALID_DEST;
    if (!g_trace_msg) return real(msg, option, send_size, rcv_size, rcv_name, timeout, notify);

    if (msg && (option & MACH_SEND_MSG) && msg->msgh_id == 2) {
        const uint8_t *p = (const uint8_t *)msg;
        int32_t et = 0, cc = 0; int64_t c0 = 0, c1 = 0;
        memcpy(&et, p + 0x28, 4); memcpy(&cc, p + 0x2C, 4);
        memcpy(&c0, p + 0x30, 8); memcpy(&c1, p + 0x38, 8);
        log_emit("[%9.3f] FORWARD-SEND id=2 size=%u remote=%u local=%u exception=%d(%s) codeCnt=%d code0=0x%llx code1=0x%llx\n",
                 now_s() - g_t0, msg->msgh_size, (unsigned)msg->msgh_remote_port,
                 (unsigned)msg->msgh_local_port, et, exc_name(et), cc,
                 (unsigned long long)c0, (unsigned long long)c1);
        if (g_abort_forward) { log_emit("ABORT-ON-FORWARD\n"); _exit(139); }
    }
    return real(msg, option, send_size, rcv_size, rcv_name, timeout, notify);
}

__attribute__((constructor))
static void ims_init(void)
{
    g_pid = getpid(); g_t0 = now_s();
    const char *p = getenv("IMS_LOG");
    if (!p || !*p) p = "/tmp/ims.interposer.log";
    g_fd = open(p, O_WRONLY | O_CREAT | O_APPEND, 0644);
    const char *fm = getenv("IMS_FAKE");
    if (fm) { if (!strcmp(fm, "all")) g_fake_mode = 2; else if (!strcmp(fm, "restore")) g_fake_mode = 3; }
    if (getenv("IMS_VERBOSE")) g_verbose = atoi(getenv("IMS_VERBOSE"));
    if (getenv("IMS_ABORT_ON_RESTORE")) g_abort_restore = atoi(getenv("IMS_ABORT_ON_RESTORE"));
    if (getenv("IMS_TRACE_MSG")) g_trace_msg = atoi(getenv("IMS_TRACE_MSG"));
    if (getenv("IMS_ABORT_ON_FORWARD")) g_abort_forward = atoi(getenv("IMS_ABORT_ON_FORWARD"));
    log_emit("=== ims interposer (observe-only) pid=%d fake=%d verbose=%d abort_restore=%d trace_msg=%d ===\n",
             (int)g_pid, g_fake_mode, g_verbose, g_abort_restore, g_trace_msg);
}

__attribute__((used)) struct ims_ent ims_i_tss
    __attribute__((section("__DATA,__interpose"))) =
    { (const void *)(uintptr_t)&my_thread_set_state, (const void *)(uintptr_t)&thread_set_state };
__attribute__((used)) struct ims_ent ims_i_swap
    __attribute__((section("__DATA,__interpose"))) =
    { (const void *)(uintptr_t)&my_thread_swap_exception_ports, (const void *)(uintptr_t)&thread_swap_exception_ports };
__attribute__((used)) struct ims_ent ims_i_msg
    __attribute__((section("__DATA,__interpose"))) =
    { (const void *)(uintptr_t)&my_mach_msg, (const void *)(uintptr_t)&mach_msg };
