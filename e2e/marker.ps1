param([Parameter(Mandatory)] [string] $Flags)
# Full-screen marker owned by the runner account. Its F8 counter only moves when input reaches this
# window; the ticking label keeps the screen changing so the host keeps sending video frames.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$count = 0
$file = Join-Path $Flags 'marker.txt'
[IO.File]::WriteAllText($file, '0')
$form = New-Object Windows.Forms.Form
$form.Text = 'pr17516 marker'
$form.WindowState = 'Maximized'
$form.FormBorderStyle = 'None'
$form.TopMost = $true
$form.KeyPreview = $true
$form.BackColor = [Drawing.Color]::Lime
$label = New-Object Windows.Forms.Label
$label.Dock = 'Fill'
$label.TextAlign = 'MiddleCenter'
$label.Font = New-Object Drawing.Font('Consolas', 48)
$form.Controls.Add($label)
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 200
$timer.Add_Tick({ $label.Text = "F8=$script:count  $(Get-Date -Format 'HH:mm:ss.f')" })
$timer.Start()
$form.Add_KeyDown({
    param($s, $e)
    if ($e.KeyCode -eq [Windows.Forms.Keys]::F8) {
        $script:count++
        [IO.File]::WriteAllText($file, [string]$script:count)
        $form.BackColor = if ($script:count % 2) { [Drawing.Color]::Magenta } else { [Drawing.Color]::Lime }
    }
})
$form.Add_Shown({ $form.Activate(); [IO.File]::WriteAllText((Join-Path $Flags 'marker-ready'), 'ready') })
[Windows.Forms.Application]::Run($form)
