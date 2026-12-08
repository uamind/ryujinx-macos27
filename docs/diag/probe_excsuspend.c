/*
 * probe_excsuspend.c — 判定 thread_set_state 的放行条件
 *
 * 假设（来自 t7 在 .NET 进程里的观测）：目标线程若正被「内核异常投递」挂起，
 * thread_set_state 会被允许；而运行中/用户 suspend 的线程会被 guard 直接打死。
 *
 * 做法：装线程级异常口 -> 主线程故意访存 0 -> handler 收到消息（此时内核已把故障线程挂起）
 *       -> 对消息里的 thread port 调 thread_get_state / thread_set_state
 * 结果解读：
 *   打印 SURVIVED  => 假设成立（异常挂起态放行）
 *   进程被 SIGKILL  => 假设不成立（仍被 guard）
 */
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <mach/mach.h>
#include <mach/exc.h>
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>

static void say(const char *f, ...) { va_list a; va_start(a, f); vfprintf(stderr, f, a); va_end(a); fflush(stderr); }

static void *handler(void *arg)
{
    mach_port_t port = (mach_port_t)(uintptr_t)arg;
    union { __Request__exception_raise_t m; char raw[4096]; } buf;
    memset(&buf, 0, sizeof buf);

    kern_return_t kr = mach_msg(&buf.m.Head, MACH_RCV_MSG, 0, sizeof buf, port,
                                MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    say("[handler] recv=%s id=%u exception=%d codeCnt=%u thread_port=%u\n",
        mach_error_string(kr), buf.m.Head.msgh_id, buf.m.exception, buf.m.codeCnt,
        buf.m.thread.name);
    if (kr != KERN_SUCCESS) return NULL;

    mach_port_t tp = buf.m.thread.name;
    arm_thread_state64_t st; memset(&st, 0, sizeof st);
    mach_msg_type_number_t c = ARM_THREAD_STATE64_COUNT;
    kr = thread_get_state(tp, ARM_THREAD_STATE64, (thread_state_t)&st, &c);
    say("[handler] thread_get_state(port=%u)=%s pc=0x%llx\n", tp, mach_error_string(kr),
        (unsigned long long)st.__pc);

    say("[handler] thread_set_state(port=%u) <== 关键测试\n", tp);
    kr = thread_set_state(tp, ARM_THREAD_STATE64, (thread_state_t)&st, ARM_THREAD_STATE64_COUNT);
    say("[handler] RESULT=%s (%d)  <-- SURVIVED: 异常挂起态放行\n", mach_error_string(kr), kr);
    /* 故意不回 reply，故障线程会一直挂起；直接退出避免看起来像挂死 */
    _exit(0);
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    say("=== probe_excsuspend pid=%d ===\n", getpid());

    mach_port_t port = MACH_PORT_NULL;
    mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);

    exception_mask_t mask = EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION |
                            EXC_MASK_ARITHMETIC | EXC_MASK_BREAKPOINT;
    kern_return_t kr = thread_set_exception_ports(mach_thread_self(), mask, port,
                                                  EXCEPTION_DEFAULT, THREAD_STATE_NONE);
    say("thread_set_exception_ports=%s port=%u\n", mach_error_string(kr), port);

    pthread_t th;
    pthread_create(&th, NULL, handler, (void *)(uintptr_t)port);
    usleep(300000);

    say("triggering fault: store to 0x0\n");
    volatile int *p = (volatile int *)0;
    *p = 0x4141;
    say("NOT REACHED\n");
    return 0;
}
