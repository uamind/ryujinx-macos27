using System;
using System.Runtime.InteropServices;
using System.Threading;

internal static unsafe class Program
{
    [DllImport("libSystem.B.dylib")] private static extern int pthread_create(out IntPtr t, IntPtr attr, IntPtr fn, IntPtr arg);
    [DllImport("libSystem.B.dylib")] private static extern int pthread_join(IntPtr t, IntPtr ret);

    private static void Boom(int depth) { int* p = (int*)0; *p = 0x41 + depth; }

    private static void ManagedNull() { string s = null; Console.Error.WriteLine(s.Length); }

    private static int Main(string[] args)
    {
        string mode = args.Length > 0 ? args[0] : "throw";
        Console.Error.WriteLine($"[repro] mode={mode} runtime={Environment.Version}");
        Console.Error.Flush();

        switch (mode)
        {
            case "throw": throw new InvalidOperationException("managed-baseline-OK");
            case "nullref": ManagedNull(); break;
            case "segv": Boom(0); break;
            case "trap": Native.trap_now(); break;
            case "brk": Native.brk_now(); break;
            case "abort": Native.abort_now(); break;
            case "guestjump": Native.call_null(); break;
            case "manythreads":
                for (int i = 0; i < 8; i++)
                {
                    var t = new Thread(() => { try { Boom(1); } catch (Exception e) { Console.Error.WriteLine($"caught {e.GetType().Name}"); } });
                    t.Start(); t.Join();
                }
                break;
            default: Console.Error.WriteLine("unknown"); return 2;
        }
        Console.Error.WriteLine("[repro] completed without fatal error");
        return 0;
    }
}

internal static class Native
{
    [DllImport("librepro-native.dylib", EntryPoint = "trap_now")] public static extern void trap_now();
    [DllImport("librepro-native.dylib", EntryPoint = "brk_now")] public static extern void brk_now();
    [DllImport("librepro-native.dylib", EntryPoint = "abort_now")] public static extern void abort_now();
    [DllImport("librepro-native.dylib", EntryPoint = "call_null")] public static extern void call_null();
}
