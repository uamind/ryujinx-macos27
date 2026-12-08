/* probe_suspend.c — 测试 thread_set_state 是否要求目标线程已 suspend */
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <mach/mach.h>
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>

static void say(const char *f, ...) { va_list a; va_start(a,f); vfprintf(stderr,f,a); va_end(a); fflush(stderr); }
static void *spin(void *x) { (void)x; for (;;) usleep(100000); return NULL; }

int main(int argc, char **argv) {
    const char *m = argc > 1 ? argv[1] : "suspended";
    setvbuf(stdout, NULL, _IONBF, 0);
    say("=== probe_suspend mode=%s pid=%d ===\n", m, getpid());
    pthread_t th; pthread_create(&th, NULL, spin, NULL); usleep(300000);
    mach_port_t tp = pthread_mach_thread_np(th);

    if (!strcmp(m, "suspended")) {
        kern_return_t kr = thread_suspend(tp);
        say("thread_suspend(child)=%s (%d)\n", mach_error_string(kr), kr);
        arm_thread_state64_t st; memset(&st,0,sizeof st);
        mach_msg_type_number_t c = ARM_THREAD_STATE64_COUNT;
        kr = thread_get_state(tp, ARM_THREAD_STATE64, (thread_state_t)&st, &c);
        say("thread_get_state=%s pc=0x%llx\n", mach_error_string(kr), (unsigned long long)st.__pc);
        say("thread_set_state(suspended child) ...\n");
        kr = thread_set_state(tp, ARM_THREAD_STATE64, (thread_state_t)&st, ARM_THREAD_STATE64_COUNT);
        say("RESULT=%s (%d)  <-- SURVIVED\n", mach_error_string(kr), kr);
        thread_resume(tp);
        say("still alive after resume\n");
        return 0;
    }
    if (!strcmp(m, "selfsuspend")) {
        mach_port_t sp = mach_thread_self();
        kern_return_t kr = thread_suspend(sp);
        say("thread_suspend(self)=%s (%d)\n", mach_error_string(kr), kr);
        arm_thread_state64_t st; memset(&st,0,sizeof st);
        mach_msg_type_number_t c = ARM_THREAD_STATE64_COUNT;
        kr = thread_get_state(sp, ARM_THREAD_STATE64, (thread_state_t)&st, &c);
        say("thread_get_state=%s\n", mach_error_string(kr));
        say("thread_set_state(self suspended) ...\n");
        kr = thread_set_state(sp, ARM_THREAD_STATE64, (thread_state_t)&st, ARM_THREAD_STATE64_COUNT);
        say("RESULT=%s (%d) <-- SURVIVED\n", mach_error_string(kr), kr);
        thread_resume(sp);
        return 0;
    }
    say("unknown\n"); return 2;
}
