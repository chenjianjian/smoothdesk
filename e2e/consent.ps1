param([Parameter(Mandatory)] [string] $Status)
# Run as the standard host user: ask for elevation so Windows shows the UAC prompt on the
# secure desktop, then record whether the prompt was approved or canceled.
$req = New-Object Diagnostics.ProcessStartInfo("$env:SystemRoot\System32\cmd.exe", '/d /c exit 0')
$req.UseShellExecute = $true
$req.Verb = 'runas'
try {
    $p = [Diagnostics.Process]::Start($req)
    $p.WaitForExit()
    [IO.File]::WriteAllText($Status, 'approved')
} catch {
    $c = $_.Exception.GetBaseException()
    if ($c -is [ComponentModel.Win32Exception] -and $c.NativeErrorCode -eq 1223) {
        [IO.File]::WriteAllText($Status, 'canceled')
    } else {
        [IO.File]::WriteAllText($Status, "failed: $($c.GetType().Name) $($c.Message)")
    }
}
