param(
    [Parameter(Mandatory)] [string] $Build,
    [Parameter(Mandatory)] [ValidateSet('logon', 'direct', 'secure')] [string] $Case,
    [int] $Cycles = 3
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
function Step($n) { Write-Output "`n===== $n  $(Get-Date -Format o)" }
$isBase = $Build -like '*-base'
$fail = New-Object System.Collections.Generic.List[string]
function Expect([bool] $ok, [string] $what) {
    if ($ok) { Write-Output "PASS $what" } else { Write-Output "FAIL $what"; $script:fail.Add($what) }
}

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
public static class Lw {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessWithLogonW(string user, string domain, string pw, int logonFlags,
        string app, StringBuilder cmd, int flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] static extern bool GetExitCodeProcess(IntPtr h, out uint code);
    // Same flags as RustDesk's create_process_with_logon: LOGON_WITH_PROFILE, CREATE_UNICODE_ENVIRONMENT.
    static PROCESS_INFORMATION Spawn(string user, string pw, string cmd, string cwd, bool hide) {
        var si = new STARTUPINFO(); si.cb = Marshal.SizeOf(si);
        if (hide) { si.dwFlags = 1; si.wShowWindow = 0; } // STARTF_USESHOWWINDOW, SW_HIDE
        PROCESS_INFORMATION pi;
        if (!CreateProcessWithLogonW(user, ".", pw, 1, null, new StringBuilder(cmd), 0x400, IntPtr.Zero, cwd, ref si, out pi))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        return pi;
    }
    public static int Start(string user, string pw, string cmd, string cwd, bool hide) {
        var pi = Spawn(user, pw, cmd, cwd, hide);
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        return pi.dwProcessId;
    }
    public static int Run(string user, string pw, string cmd, string cwd) {
        var pi = Spawn(user, pw, cmd, cwd, true);
        WaitForSingleObject(pi.hProcess, 60000);
        uint code; GetExitCodeProcess(pi.hProcess, out code);
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        return (int)code;
    }
}
'@

Step "setup: build=$Build case=$Case cycles=$Cycles image=$env:ImageOS $env:ImageVersion"
$src = (Get-Content build\source-sha.txt -Raw).Trim()
Write-Output "source commit: $src"
$work = 'C:\e2e'
$flags = "$work\flags"
New-Item -ItemType Directory -Force $work, $flags | Out-Null
Copy-Item e2e\* $work -Force
icacls $flags /grant '*S-1-1-0:(OI)(CI)M' | Out-Null
Add-Type -Path e2e\shmcheck.cs -OutputType ConsoleApplication -OutputAssembly "$work\shmcheck.exe"
icacls $work /grant '*S-1-1-0:(OI)(CI)RX' | Out-Null
$check = "$work\shmcheck.exe"

$pol = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
Set-ItemProperty $pol PromptOnSecureDesktop ([int]($Case -eq 'secure'))
Get-ItemProperty $pol | Select-Object EnableLUA, ConsentPromptBehaviorAdmin, ConsentPromptBehaviorUser, PromptOnSecureDesktop | Format-List
Write-Output "runner token: $(whoami) $((whoami /groups) -match 'Mandatory Label' | ForEach-Object { ($_ -split '\s{2,}')[0] })"
Write-Output "runner session: $((Get-Process -Id $PID).SessionId)"

function New-TestUser($name, [bool]$admin) {
    $pw = 'Aa1!' + [guid]::NewGuid().ToString('N')
    Write-Output "::add-mask::$pw" | Out-Host
    New-LocalUser -Name $name -Password (ConvertTo-SecureString $pw -AsPlainText -Force) -PasswordNeverExpires | Out-Null
    if ($admin) { Add-LocalGroupMember -Group Administrators -Member $name }
    [Lw]::Run($name, $pw, 'cmd.exe /c exit', 'C:\Windows') | Out-Null
    return $pw
}
# logon/secure: a standard user runs RustDesk and a separate admin's credentials elevate it.
# direct: an admin with a split UAC token runs RustDesk and approves its own elevation.
$mainUser = if ($Case -eq 'direct') { 'e2ecarol' } else { 'e2ealice' }
$mainPw = New-TestUser $mainUser ($Case -eq 'direct')
$mainSid = (Get-LocalUser $mainUser).SID.Value
$env:BOB_USER = 'e2ebob'
$env:BOB_PW = New-TestUser 'e2ebob' $true
$malloryPw = New-TestUser 'e2emallory' $false
$env:RD_PW = 'Rd' + [guid]::NewGuid().ToString('N').Substring(0, 12)
Write-Output "::add-mask::$env:RD_PW"
Write-Output "main user $mainUser sid=$mainSid"

$home_ = "C:\Users\$mainUser"
$cfg = "$home_\AppData\Roaming\RustDesk\config"
New-Item -ItemType Directory -Force $cfg | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)
[IO.File]::WriteAllText("$cfg\RustDesk.toml", "password = '$env:RD_PW'`n", $utf8)
[IO.File]::WriteAllText("$cfg\RustDesk2.toml", @"
[options]
direct-server = 'Y'
custom-rendezvous-server = '127.0.0.1'
verification-method = 'use-permanent-password'
approve-mode = 'password'
"@, $utf8)
$dir = "$home_\AppData\Local\rustdesk"
New-Item -ItemType Directory -Force $dir | Out-Null
Copy-Item build\* $dir -Recurse
$exe = "$dir\rustdesk.exe"

# Legacy handoff directory, pre-created by an admin so only a later privileged DACL write can change it.
$legacy = "$env:ProgramData\RustDesk\portable_service_shmem"
New-Item -ItemType Directory -Force $legacy | Out-Null
$legacyBefore = (Get-Acl -LiteralPath $legacy).Sddl
Write-Output "legacy dir DACL before: $legacyBefore"
$tempDirs = @("$home_\AppData\Local\Temp\shared_memory-rs", 'C:\Users\e2ebob\AppData\Local\Temp\shared_memory-rs',
    'C:\Windows\Temp\shared_memory-rs', 'C:\Windows\SystemTemp\shared_memory-rs')
foreach ($t in $tempDirs) { Write-Output "before: $t exists=$(Test-Path -LiteralPath $t)" }

Step 'marker (runner account, full screen)'
$marker = Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$work\marker.ps1`" -Flags `"$flags`"" -PassThru
$deadline = (Get-Date).AddSeconds(40)
while (-not (Test-Path "$flags\marker-ready") -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
Expect (Test-Path "$flags\marker-ready") 'marker window shown'

Step "start RustDesk as $mainUser"
$mainPid = [Lw]::Start($mainUser, $mainPw, "`"$exe`"", "$home_", $false)
$deadline = (Get-Date).AddSeconds(120)
while (-not (Get-NetTCPConnection -LocalPort 21118 -State Listen -ErrorAction SilentlyContinue)) {
    if ((Get-Date) -gt $deadline) { Write-Output 'RustDesk did not open the direct access port'; break }
    Start-Sleep 2
}
Start-Sleep 5
function Show-Procs {
    Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe'" | ForEach-Object {
        $o = Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid
        "pid=$($_.ProcessId) ppid=$($_.ParentProcessId) s=$($_.SessionId) owner=$($o.Sid) handles=$($_.HandleCount) cmd=$($_.CommandLine)"
    }
}
Show-Procs

function Get-Helper {
    Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe'" | Where-Object {
        $_.CommandLine -match '--run-as-system' -and $_.CommandLine -match '--portable-service-shmem-name='
    } | Where-Object { (Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid).Sid -eq 'S-1-5-18' }
}
function Get-MappingName([string] $launch) {
    if (-not $isBase) { return "Local\RustDesk.$launch" }
    $flink = Join-Path $legacy "shared_memory$launch"
    if (Test-Path -LiteralPath $flink) { return (Get-Content -LiteralPath $flink -Raw).Trim() }
    return $null
}
function Open-As([string] $who, [string] $name, [string] $mode) {
    switch ($who) {
        'admin' { & $check open $name $mode | Out-Null; return $LASTEXITCODE }
        'mallory' { return [Lw]::Run('e2emallory', $malloryPw, "`"$check`" open $name $mode", $work) }
        'owner' { return [Lw]::Run($mainUser, $mainPw, "`"$check`" open $name $mode", $work) }
        'owner-low' { return [Lw]::Run($mainUser, $mainPw, "`"$check`" lowil open $name $mode", $work) }
    }
}

$history = @()
$results = @()
for ($i = 1; $i -le $Cycles; $i++) {
    Step "cycle $i"
    $probeArgs = @('-u', "$work\probe.py", '--mode', $(if ($Case -eq 'direct') { 'direct' } else { 'logon' }),
        '--cycle', $i, '--flags', $flags)
    if ($i -eq 1) { $probeArgs += '--control' }
    if ($Case -eq 'secure' -and $i -eq 1) { $probeArgs += '--secure' }
    if ($i -eq $Cycles) { $probeArgs += @('--soak', 60) }
    $probe = Start-Process python -ArgumentList $probeArgs -NoNewWindow -PassThru `
        -RedirectStandardOutput "$work\probe-$i.out" -RedirectStandardError "$work\probe-$i.err"
    $deadline = (Get-Date).AddSeconds(150)
    while (-not (Test-Path "$flags\running-$i") -and -not $probe.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
    $running = Test-Path "$flags\running-$i"
    Expect $running "cycle $i portable service running"
    $deadline = (Get-Date).AddSeconds(60)
    while ($running -and -not (Test-Path "$flags\input-done-$i") -and -not $probe.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
    $helper = @(Get-Helper)
    Show-Procs
    if ($running -and $helper.Count -ge 1) {
        $h = $helper[0]
        $launch = [regex]::Match($h.CommandLine, '--portable-service-shmem-name=([A-Za-z0-9_-]+)').Groups[1].Value
        $launcherPid = [int][regex]::Match($launch, '_(\d+)_[0-9a-f]{16}_[0-9a-f]{8}$').Groups[1].Value
        $launcher = Get-CimInstance Win32_Process -Filter "ProcessId=$launcherPid"
        Expect ($helper.Count -eq 1) "cycle $i exactly one SYSTEM helper (saw $($helper.Count))"
        Expect ($null -ne $launcher -and $h.SessionId -eq $launcher.SessionId) "cycle $i helper session $($h.SessionId) = launcher session $($launcher.SessionId)"
        $name = Get-MappingName $launch
        Write-Output "cycle $i launch=$launch mapping=$name launcher=$launcherPid handles=$($launcher.HandleCount)"
        Expect ($null -ne $name -and (Open-As admin $name read) -eq 0) "cycle $i mapping is open while the helper runs"
        foreach ($old in $history) {
            $code = Open-As admin $old read
            Expect ($code -eq 2) "cycle $i previous mapping $old released (open -> $code)"
        }
        if ($i -eq 1 -and $null -ne $name) {
            $sddl = (& $check sddl $name) -join ''
            Write-Output "mapping SDDL: $sddl"
            $codes = [ordered]@{}
            foreach ($who in 'mallory', 'owner-low', 'owner') {
                foreach ($mode in 'read', 'write') { $codes["$who-$mode"] = Open-As $who $name $mode }
            }
            Write-Output ("open results (0=opened, 5=denied): " + (($codes.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '))
            if (-not $isBase) {
                $d = [regex]::Match($sddl, 'D:([A-Z]*)((\([^)]*\))*)')
                $aces = [regex]::Matches($d.Groups[2].Value, '\(([A-Z]+);[^;]*;[^;]*;[^;]*;[^;]*;([^;)]+)\)') |
                    ForEach-Object { "$($_.Groups[1].Value):$($_.Groups[2].Value)" }
                Expect ($d.Groups[1].Value -match 'P') 'mapping DACL is protected'
                $want = @('A:SY', 'A:BA', "A:$mainSid") | Sort-Object
                Expect ((($aces | Sort-Object) -join ',') -eq ($want -join ',')) "mapping DACL is exactly SY, BA, $mainUser (got $($aces -join ','))"
                Expect ($codes['mallory-read'] -eq 5 -and $codes['mallory-write'] -eq 5) 'another standard user cannot open the mapping'
                Expect ($codes['owner-low-write'] -eq 5) "the owner's Low-integrity process cannot open it for write"
            }
            $legacyNow = if (Test-Path -LiteralPath $legacy) { (Get-Acl -LiteralPath $legacy).Sddl } else { '<missing>' }
            Write-Output "legacy dir DACL while running: $legacyNow"
            Write-Output "legacy dir files: $((Get-ChildItem -LiteralPath $legacy -Force -ErrorAction SilentlyContinue | ForEach-Object Name) -join ', ')"
            if (-not $isBase) {
                Expect ($legacyNow -eq $legacyBefore) 'SYSTEM helper left the legacy ProgramData directory DACL alone'
                Expect (-not (Get-ChildItem -LiteralPath $legacy -Force -ErrorAction SilentlyContinue)) 'no handoff file in the legacy directory'
            }
            foreach ($t in $tempDirs) {
                $e = Test-Path -LiteralPath $t
                Write-Output "while running: $t exists=$e"
                if (-not $isBase) { Expect (-not $e) "no shared_memory-rs backing directory $t" }
            }
        }
        $history += $name
    }
    New-Item -ItemType File -Force "$flags\checks-done-$i" | Out-Null

    if ($Case -eq 'secure' -and $i -eq 1 -and $running) {
        Step 'secure desktop: UAC prompt for the standard user'
        $status = "$flags\consent-status.txt"
        [Lw]::Start($mainUser, $mainPw, "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$work\consent.ps1`" -Status `"$status`"", $work, $true) | Out-Null
        $deadline = (Get-Date).AddSeconds(40)
        while (-not (Get-Process consent -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
        $consentSeen = [bool](Get-Process consent -ErrorAction SilentlyContinue)
        Expect $consentSeen 'consent.exe (UAC prompt on the secure desktop) appeared'
        New-Item -ItemType File -Force "$flags\consent-up-1" | Out-Null
        $deadline = (Get-Date).AddSeconds(90)
        while (-not (Test-Path "$flags\esc-sent-1") -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
        $deadline = (Get-Date).AddSeconds(40)
        while (-not (Test-Path $status) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
        $outcome = if (Test-Path $status) { Get-Content $status -Raw } else { '<none>' }
        Expect ($outcome -eq 'canceled') "remote Esc canceled the secure-desktop prompt (outcome: $outcome)"
        Start-Sleep 2
        Expect (-not (Get-Process consent -ErrorAction SilentlyContinue)) 'consent.exe exited'
        New-Item -ItemType File -Force "$flags\secure-done-1" | Out-Null
    }

    if (-not $probe.WaitForExit(240000)) { Write-Output 'probe timed out'; Stop-Process -Id $probe.Id -Force }
    $json = Get-Content "$work\probe-$i.out" -ErrorAction SilentlyContinue | Where-Object { $_ -like '{*' } | Select-Object -Last 1
    Write-Output "probe: $json"
    Get-Content "$work\probe-$i.err" -ErrorAction SilentlyContinue | Select-Object -Last 20
    $r = if ($json) { $json | ConvertFrom-Json } else { [pscustomobject]@{ error = 'no probe output' } }
    $results += $r
    if ($i -eq 1) {
        Write-Output "control: F8 before elevation reached the elevated marker = $($r.pre_elevation_f8_reached_marker)"
    }
    Expect ([bool]$r.f8_via_helper) "cycle $i F8 reached the elevated marker through the helper"
    Expect ($r.frames_8s_after_running -gt 0) "cycle $i video frames after portable service started ($($r.frames_8s_after_running) in 8 s)"
    Expect ($null -eq $r.error) "cycle $i probe finished without error ($($r.error))"
    if ($i -eq $Cycles) {
        $b = @($r.soak_frames_per_10s)
        Write-Output "soak: frames per 10 s = $($b -join ',')"
        Expect ($b.Count -ge 6 -and -not ($b | Where-Object { $_ -le 0 })) 'video kept flowing in every 10 s window of a 60 s soak'
        Expect ([bool]$r.portable_still_running -and [bool]$r.f8_after_soak) 'portable service and helper input still work after the soak'
    }
    if ($Case -eq 'secure' -and $i -eq 1) {
        Write-Output "secure: frames during prompt=$($r.frames_during_consent) after=$($r.frames_after_consent)"
        Expect ([bool]$r.f8_after_consent) 'F8 still reaches the marker after the secure desktop closed'
        Expect ($r.frames_after_consent -gt 0) 'video resumed after the secure desktop closed'
    }
    if ($running -and $helper.Count -ge 1) {
        $hp = $helper[0].ProcessId
        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Process -Id $hp -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
        Expect (-not (Get-Process -Id $hp -ErrorAction SilentlyContinue)) "cycle $i helper exited after the session closed"
    }
    Start-Sleep 3
}

Step 'stop the launcher'
$launcherHandles = Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe'" | ForEach-Object { "pid=$($_.ProcessId) handles=$($_.HandleCount)" }
Write-Output "before stop: $($launcherHandles -join '; ')"
Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe'" | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep 5
Expect (-not (Get-Process rustdesk -ErrorAction SilentlyContinue)) 'no rustdesk process left'
if ($history.Count -gt 0) {
    $last = $history[-1]
    $code = Open-As admin $last read
    Expect ($code -eq 2) "final mapping released after the launcher stopped (open -> $code)"
}
$legacyAfter = if (Test-Path -LiteralPath $legacy) { (Get-Acl -LiteralPath $legacy).Sddl } else { '<missing>' }
Write-Output "legacy dir DACL after: $legacyAfter"
if ($isBase) { Write-Output "BASE legacy dir DACL rewritten by the run: $($legacyAfter -ne $legacyBefore)" }
foreach ($t in $tempDirs) { Write-Output "after: $t exists=$(Test-Path -LiteralPath $t)" }
Stop-Process -Id $marker.Id -Force -ErrorAction SilentlyContinue

Step 'logs'
$roots = @("$home_\AppData\Roaming\RustDesk\log", 'C:\Users\e2ebob\AppData\Roaming\RustDesk\log',
    'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\log',
    'C:\Windows\System32\config\systemprofile\AppData\Roaming\RustDesk\log',
    'C:\Windows\SysWOW64\config\systemprofile\AppData\Roaming\RustDesk\log')
$files = foreach ($r in $roots) { if (Test-Path -LiteralPath $r) { Get-ChildItem -LiteralPath $r -Recurse -File -Force } }
$pattern = 'portable|shared memory|shmem|mapping|capturer|panicked|switch desktop'
foreach ($f in $files) {
    Write-Output "---- $($f.FullName)"
    Get-Content $f.FullName | Select-String -Pattern $pattern | Select-Object -First 80 | ForEach-Object { $_.Line }
}
$all = ($files | ForEach-Object { Get-Content $_.FullName }) -join "`n"
$panics = ([regex]::Matches($all, 'panicked')).Count
$shmErr = ([regex]::Matches($all, 'Failed to (create|open existing) portable service shared memory|invalid writable view|mapping already exists')).Count
Expect ($panics -eq 0) "no panics in RustDesk logs ($panics)"
Expect ($shmErr -eq 0) "no shared-memory errors in RustDesk logs ($shmErr)"

Step 'summary'
$ok = @($results | Where-Object { $_.portable_running }).Count
Write-Output ("RESULT build={0} case={1} cycles={2} running={3} failures={4}" -f $Build, $Case, $Cycles, $ok, $fail.Count)
$fail | ForEach-Object { Write-Output "  failed: $_" }
if ($fail.Count -gt 0 -and -not $isBase) { exit 1 }
exit 0
