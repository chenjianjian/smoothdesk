// Probe a named section object from the caller's session.
//   shmcheck open  <name> read|write   -> exit code = Win32 error of OpenFileMappingW (0 = opened)
//   shmcheck sddl  <name>              -> prints owner/DACL/label SDDL, exit code = Win32 error
//   shmcheck lowil open <name> read|write
//        re-runs "open" at Low integrity with the caller's own token and returns its exit code
//        (MSDN "Designing Applications to Run at a Low Integrity Level" pattern).
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class ShmCheck {
    const uint FILE_MAP_WRITE = 0x2, FILE_MAP_READ = 0x4, READ_CONTROL = 0x20000;
    const uint OWNER = 0x1, DACL = 0x4, LABEL = 0x10;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr OpenFileMappingW(uint access, bool inherit, string name);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr h);
    [DllImport("advapi32.dll")]
    static extern uint GetSecurityInfo(IntPtr h, int type, uint info, out IntPtr owner, out IntPtr group,
        out IntPtr dacl, out IntPtr sacl, out IntPtr sd);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool ConvertSecurityDescriptorToStringSecurityDescriptorW(IntPtr sd, uint rev, uint info,
        out IntPtr str, out uint len);

    [StructLayout(LayoutKind.Sequential)] struct SID_AND_ATTRIBUTES { public IntPtr Sid; public uint Attributes; }
    [StructLayout(LayoutKind.Sequential)] struct TOKEN_MANDATORY_LABEL { public SID_AND_ATTRIBUTES Label; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr p, uint access, out IntPtr tok);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool DuplicateTokenEx(IntPtr tok, uint access, IntPtr sa, int level, int type, out IntPtr dup);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool ConvertStringSidToSidW(string sid, out IntPtr psid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool SetTokenInformation(IntPtr tok, int cls, IntPtr info, uint len);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessAsUserW(IntPtr tok, string app, StringBuilder cmd, IntPtr pa, IntPtr ta,
        bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] static extern bool GetExitCodeProcess(IntPtr h, out uint code);

    static int Open(string name, string mode) {
        uint access = mode == "write" ? (FILE_MAP_READ | FILE_MAP_WRITE) : FILE_MAP_READ;
        IntPtr h = OpenFileMappingW(access, false, name);
        if (h == IntPtr.Zero) return Marshal.GetLastWin32Error();
        CloseHandle(h);
        return 0;
    }

    static int Sddl(string name) {
        IntPtr h = OpenFileMappingW(READ_CONTROL, false, name);
        if (h == IntPtr.Zero) return Marshal.GetLastWin32Error();
        try {
            IntPtr o, g, d, s, sd;
            uint err = GetSecurityInfo(h, 6 /* SE_KERNEL_OBJECT */, OWNER | DACL | LABEL, out o, out g, out d, out s, out sd);
            if (err != 0) return (int)err;
            IntPtr str; uint len;
            if (!ConvertSecurityDescriptorToStringSecurityDescriptorW(sd, 1, OWNER | DACL | LABEL, out str, out len)) {
                int e = Marshal.GetLastWin32Error();
                LocalFree(sd);
                return e;
            }
            Console.WriteLine(Marshal.PtrToStringUni(str));
            LocalFree(str);
            LocalFree(sd);
            return 0;
        } finally { CloseHandle(h); }
    }

    static int LowIl(string[] rest) {
        IntPtr tok, dup, sid;
        // TOKEN_DUPLICATE | TOKEN_QUERY | TOKEN_ADJUST_DEFAULT | TOKEN_ASSIGN_PRIMARY
        if (!OpenProcessToken(GetCurrentProcess(), 0x2 | 0x8 | 0x80 | 0x1, out tok)) return 1000 + Marshal.GetLastWin32Error();
        if (!DuplicateTokenEx(tok, 0x02000000, IntPtr.Zero, 2, 1, out dup)) return 2000 + Marshal.GetLastWin32Error();
        if (!ConvertStringSidToSidW("S-1-16-4096", out sid)) return 3000 + Marshal.GetLastWin32Error();
        var tml = new TOKEN_MANDATORY_LABEL();
        tml.Label.Sid = sid; tml.Label.Attributes = 0x20; // SE_GROUP_INTEGRITY
        int size = Marshal.SizeOf(tml);
        IntPtr buf = Marshal.AllocHGlobal(size);
        Marshal.StructureToPtr(tml, buf, false);
        if (!SetTokenInformation(dup, 25 /* TokenIntegrityLevel */, buf, (uint)(size + 12))) return 4000 + Marshal.GetLastWin32Error();
        var si = new STARTUPINFO(); si.cb = Marshal.SizeOf(si);
        PROCESS_INFORMATION pi;
        string self = System.Reflection.Assembly.GetExecutingAssembly().Location;
        var cmd = new StringBuilder("\"" + self + "\" " + string.Join(" ", rest));
        if (!CreateProcessAsUserW(dup, null, cmd, IntPtr.Zero, IntPtr.Zero, false, 0x08000000, IntPtr.Zero, null, ref si, out pi))
            return 5000 + Marshal.GetLastWin32Error();
        WaitForSingleObject(pi.hProcess, 30000);
        uint code;
        GetExitCodeProcess(pi.hProcess, out code);
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        return (int)code;
    }

    public static int Main(string[] args) {
        try {
            if (args.Length >= 3 && args[0] == "open") return Open(args[1], args[2]);
            if (args.Length >= 2 && args[0] == "sddl") return Sddl(args[1]);
            if (args.Length >= 4 && args[0] == "lowil") {
                string[] rest = new string[args.Length - 1];
                Array.Copy(args, 1, rest, 0, rest.Length);
                return LowIl(rest);
            }
            Console.Error.WriteLine("usage: shmcheck open|sddl|lowil ...");
            return 87;
        } catch (Exception e) {
            Console.Error.WriteLine(e);
            return 9999;
        }
    }
}
