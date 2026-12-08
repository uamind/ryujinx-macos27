/*
 * probe_mach.c — Mach exception-port / mach_port_guard probe (macOS 27.3 / arm64)
 *
 * 背景：coreclr 的 MachMessage::GetExceptionInfo() == msg+0x28，
 *       MachMessage::GetThread() == 消息里 inline 的 thread port 名，
 *       说明它解析的是 __Request__exception_raise_t（exc 子系统, 32-bit codes）。
 *       MachExceptionInfo::RestoreState(threadPort) 会对该 port 调用
 *       thread_set_state(flavor=6/17/15)。若该 port 被 guard，内核直接 EXC_GUARD。
 *
 * 用法：./probe_mach <mode>
 *   self      : 对 mach_thread_self() get/set state（基线）
 *   calib     : mach_port_guard(0,strict) 后 thread_set_state（复现签名）
 *   excmsg    : 线程级 exception port -> 真实 EXC_BAD_ACCESS -> handler 里对
 *               消息携带的 thread port 做 get/set state
 *   taskmsg   : 同上，task 级 exception port
 *   sendforward: 自己给自己发 msgh_id=2 的 "forward" 消息，观察 GetPorts/解析路径
 */
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <mach/mach.h>
#include <mach/exc.h>
#include <mach/thread_act.h>
#include <mach/port.h>
#include <mach/arm/thread_status.h>

static void say(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    vfprintf(stderr, fmt, ap); va_end(ap); fflush(stderr);
}

static const char *exc_name(int e) {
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

/* ---- 观察某个 port 名在内核里的 guard 状态：用 thread_get_state 的返回码 + 是否能存活 ---- */
static void probe_thread_port(mach_port_t p, const char *tag) {
    arm_thread_state64_t st; memset(&st, 0, sizeof st);
    mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
    say("[%s] thread_get_state(port=%u) ...\n", tag, p);
    kern_return_t kr = thread_get_state(p, ARM_THREAD_STATE64, (thread_state_t)&st, &cnt);
    say("[%s] thread_get_state=%s (%d) pc=0x%llx\n", tag,
        mach_error_string(kr), kr, (unsigned long long)st.__pc);
    say("[%s] thread_set_state(port=%u) <== coreclr RestoreState 的动作\n", tag, p);
    kr = thread_set_state(p, ARM_THREAD_STATE64, (thread_state_t)&st, ARM_THREAD_STATE64_COUNT);
    say("[%s] thread_set_state=%s (%d)  <-- SURVIVED\n", tag, mach_error_string(kr), kr);
}

static int mode_self(void) {
    mach_port_t tp = mach_thread_self();
    say("mach_thread_self=%u\n", tp);
    probe_thread_port(tp, "self");
    return 0;
}

static int mode_calib(void) {
    mach_port_t p = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &p);
    say("allocate=%s port=%u\n", mach_error_string(kr), p);
    mach_port_insert_right(mach_task_self(), p, p, MACH_MSG_TYPE_MAKE_SEND);
    kr = mach_port_guard(mach_task_self(), p, 0, 1);
    say("mach_port_guard(guard=0,strict=1)=%s (%d)\n", mach_error_string(kr), kr);
    probe_thread_port(p, "calib");
    return 0;
}

static void *handler_thread(void *arg) {
    mach_port_t port = (mach_port_t)(uintptr_t)arg;
    __Request__exception_raise_t msg;
    memset(&msg, 0, sizeof msg);
    say("[handler] waiting on port %u\n", port);
    kern_return_t kr = mach_msg(&msg.Head, MACH_RCV_MSG, 0, sizeof msg, port,
                                MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    say("[handler] recv=%s (%d) id=%u size=%u bits=0x%x remote=%u local=%u\n",
        mach_error_string(kr), kr, msg.Head.msgh_id, msg.Head.msgh_size,
        msg.Head.msgh_bits, msg.Head.msgh_remote_port, msg.Head.msgh_local_port);
    if (kr != KERN_SUCCESS) return NULL;
    say("[handler] exception=%d (%s) codeCnt=%u code0=0x%x code1=0x%x thread=%u task=%u\n",
        msg.exception, exc_name(msg.exception), msg.codeCnt, msg.code[0], msg.code[1],
        msg.thread.name, msg.task.name);
    probe_thread_port(msg.thread.name, "excmsg");
    return NULL;
}

static int fault_and_report(int task_level) {
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    say("allocate=%s port=%u\n", mach_error_string(kr), port);
    mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);

    exception_mask_t mask = EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION |
                            EXC_MASK_ARITHMETIC | EXC_MASK_BREAKPOINT;
    if (task_level) {
        kr = task_set_exception_ports(mach_task_self(), mask, port,
                                      EXCEPTION_DEFAULT, THREAD_STATE_NONE);
        say("task_set_exception_ports=%s (%d)\n", mach_error_string(kr), kr);
    } else {
        kr = thread_set_exception_ports(mach_thread_self(), mask, port,
                                        EXCEPTION_DEFAULT, THREAD_STATE_NONE);
        say("thread_set_exception_ports=%s (%d)\n", mach_error_string(kr), kr);
    }

    pthread_t th;
    pthread_create(&th, NULL, handler_thread, (void *)(uintptr_t)port);
    usleep(300000);
    say("triggering real fault: store to 0x0 ...\n");
    volatile int *p = (volatile int *)0;
    *p = 0x4141;
    say("NOT REACHED\n");
    return 0;
}

int main(int argc, char **argv) {
    const char *m = argc > 1 ? argv[1] : "self";
    setvbuf(stdout, NULL, _IONBF, 0);
    say("=== probe_mach mode=%s pid=%d ===\n", m, getpid());
    if (!strcmp(m, "self")) return mode_self();
    if (!strcmp(m, "calib")) return mode_calib();
    if (!strcmp(m, "excmsg")) return fault_and_report(0);
    if (!strcmp(m, "taskmsg")) return fault_and_report(1);
    say("unknown mode\n"); return 2;
}
