// librepro-native.dylib — 制造各种原生故障
#include <stdlib.h>
#include <signal.h>

void trap_now(void)  { __builtin_trap(); }              // EXC_BREAKPOINT / SIGILL
void brk_now(void)   { __asm__ volatile("brk #1"); }     // EXC_BREAKPOINT
void abort_now(void) { abort(); }                        // SIGABRT
void call_null(void) { void (*f)(void) = (void(*)(void))0; f(); }  // EXC_BAD_ACCESS at 0 (instruction fetch)
