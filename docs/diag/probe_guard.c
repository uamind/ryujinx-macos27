/* probe_guard.c — 判定 thread_set_state 的 guard 是否与线程归属/签名/权限相关 */
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <mach/mach.h>
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>

static void say(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt); vfprintf(stderr, fmt, ap); va_end(ap); fflush(stderr);
}

static void trial(mach_port_t p, const char *tag) {
    arm_thread_state64_t st; memset(&st, 0, sizeof st);
    mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
    kern_return_t kr = thread_get_state(p, ARM_THREAD_STATE64, (thread_state_t)&st, &cnt);
    say("[%s] thread_get_state(port=%u) = %s (%d)\n", tag, p, mach_error_string(kr), kr);
    say("[%s] calling thread_set_state(port=%u) ...\n", tag, p);
    kr = thread_set_state(p, ARM_THREAD_STATE64, (thread_state_t)&st, ARM_THREAD_STATE64_COUNT);
    say("[%s] thread_set_state = %s (%d)  <-- SURVIVED\n", tag, mach_error_string(kr), kr);
}

static void *child_fn(void *a) { (void)a; for (;;) usleep(100000); return NULL; }

int main(int argc, char **argv) {
    const char *m = argc > 1 ? argv[1] : "self";
    setvbuf(stdout, NULL, _IONBF, 0);
    say("=== probe_guard mode=%s pid=%d geteuid=%d ===\n", m, getpid(), geteuid());
    if (!strcmp(m, "self")) { trial(mach_thread_self(), "self"); return 0; }
    if (!strcmp(m, "pthread")) {
        pthread_t th; pthread_create(&th, NULL, child_fn, NULL); usleep(300000);
        mach_port_t tp = pthread_mach_thread_np(th);
        say("child thread port=%u self=%u\n", tp, mach_thread_self());
        trial(tp, "pthread"); return 0;
    }
    if (!strcmp(m, "flavor15")) {   /* ARM_DEBUG_STATE64 单独测试 */
        mach_port_t tp = mach_thread_self();
        arm_debug_state64_t dbg; memset(&dbg, 0, sizeof dbg);
        say("calling thread_set_state(flavor=ARM_DEBUG_STATE64) ...\n");
        kern_return_t kr = thread_set_state(tp, ARM_DEBUG_STATE64, (thread_state_t)&dbg, ARM_DEBUG_STATE64_COUNT);
        say("flavor15 = %s (%d) SURVIVED\n", mach_error_string(kr), kr); return 0;
    }
    say("unknown\n"); return 2;
}
