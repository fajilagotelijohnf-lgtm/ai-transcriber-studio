$ErrorActionPreference = 'Stop'
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Run with powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File tests\Test-Snapshots.ps1' }
$root = Split-Path -Parent $PSScriptRoot
$path = Join-Path $root 'resources\Transcriber-UI.ps1'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$fixture = Join-Path $root ('test-results\snapshots-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)

# Compile the ScreenTools block (the second Add-Type in the UI script) on its own.
$source = [IO.File]::ReadAllText($path)
$marker = $source.IndexOf("PSTypeName]'ScreenTools.HotkeyWindow'")
if ($marker -lt 0) { throw 'ScreenTools block not found' }
$m = [regex]::Match($source.Substring($marker), "-TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
if (-not $m.Success) { throw 'ScreenTools block body not found' }
$dll = Join-Path $fixture 'ScreenTools.Test.dll'
Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing' -TypeDefinition $m.Groups[1].Value -OutputAssembly $dll
Add-Type -Path $dll

$script:pass = 0; $script:fail = 0
function Check([string]$Name, [scriptblock]$Body) {
    try { & $Body; $script:pass++; Write-Output ('PASS ' + $Name) }
    catch { $script:fail++; Write-Output ('FAIL ' + $Name + ': ' + $_.Exception.Message) }
}
function Require([bool]$c, [string]$msg) { if (-not $c) { throw $msg } }
function New-Fill([int]$w, [int]$h, [System.Drawing.Color]$color) {
    $b = New-Object System.Drawing.Bitmap($w, $h, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($b); try { $g.Clear($color) } finally { $g.Dispose() }
    return $b
}
$script:timing = New-Object Collections.ArrayList

Check 'thumb diff detects change' {
    $a = New-Fill 640 360 ([System.Drawing.Color]::FromArgb(20, 20, 20))
    $b = New-Fill 640 360 ([System.Drawing.Color]::FromArgb(230, 230, 230))
    $c = New-Fill 640 360 ([System.Drawing.Color]::FromArgb(20, 20, 20))
    try {
        $ta = [ScreenTools.ScreenCapture]::Thumb($a); $tb = [ScreenTools.ScreenCapture]::Thumb($b); $tc = [ScreenTools.ScreenCapture]::Thumb($c)
        Require ($ta.Length -eq 64 * 36) ('thumb is 64x36 grayscale, got ' + $ta.Length)
        $d = [ScreenTools.ScreenCapture]::ThumbDiff($ta, $tb)
        Require ($d -gt 6) ('different fills gave diff ' + $d)
        $same = [ScreenTools.ScreenCapture]::ThumbDiff($ta, $tc)
        Require ($same -lt 0.5) ('identical bitmaps gave diff ' + $same)
        Require ([ScreenTools.ScreenCapture]::ThumbDiff($ta, $null) -ge 255) 'a missing thumb counts as fully changed'
    } finally { $a.Dispose(); $b.Dispose(); $c.Dispose() }
}

Check 'black detection' {
    $black = New-Fill 800 600 ([System.Drawing.Color]::Black)
    $dark = New-Fill 800 600 ([System.Drawing.Color]::FromArgb(7, 7, 7))
    $grey = New-Fill 800 600 ([System.Drawing.Color]::FromArgb(40, 40, 40))
    $mostly = New-Fill 800 600 ([System.Drawing.Color]::Black)
    $g = [System.Drawing.Graphics]::FromImage($mostly); try { $g.FillRectangle([System.Drawing.Brushes]::White, 0, 0, 800, 60) } finally { $g.Dispose() }   # 10% bright
    try {
        Require ([ScreenTools.ScreenCapture]::IsMostlyBlack($black)) 'black must be black'
        Require ([ScreenTools.ScreenCapture]::IsMostlyBlack($dark)) 'luma 7 is below 8'
        Require (-not [ScreenTools.ScreenCapture]::IsMostlyBlack($grey)) 'luma 40 is not black'
        Require (-not [ScreenTools.ScreenCapture]::IsMostlyBlack($mostly)) '10% bright pixels is not black'
        Require ([ScreenTools.ScreenCapture]::IsMostlyBlack($null)) 'null counts as black (nothing captured)'
    } finally { $black.Dispose(); $dark.Dispose(); $grey.Dispose(); $mostly.Dispose() }
}

Check 'monitor capture saves jpeg at 1600 wide' {
    $screen = [System.Windows.Forms.Screen]::AllScreens[0]
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $bmp = [ScreenTools.ScreenCapture]::CaptureMonitor(0)
    $tCapture = $sw.ElapsedMilliseconds
    Require ($null -ne $bmp) 'CaptureMonitor(0) returned null'
    $out = Join-Path $fixture 'monitor0.jpg'
    try {
        Require ($bmp.Width -eq $screen.Bounds.Width -and $bmp.Height -eq $screen.Bounds.Height) ('capture size ' + $bmp.Width + 'x' + $bmp.Height + ' vs screen ' + $screen.Bounds.Width + 'x' + $screen.Bounds.Height)
        $sw.Restart(); $thumb = [ScreenTools.ScreenCapture]::Thumb($bmp); $tThumb = $sw.ElapsedMilliseconds
        $sw.Restart(); [void][ScreenTools.ScreenCapture]::IsMostlyBlack($bmp); $tBlack = $sw.ElapsedMilliseconds
        $sw.Restart(); [ScreenTools.ScreenCapture]::SaveJpeg($bmp, $out, 1600, 80); $tSave = $sw.ElapsedMilliseconds
        Require ([IO.File]::Exists($out)) 'jpeg was not written'
        $bytes = [IO.File]::ReadAllBytes($out)
        Require ($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xD8) 'file is not a JPEG'
        $ms = New-Object IO.MemoryStream(, $bytes)
        $img = [System.Drawing.Image]::FromStream($ms)
        try {
            $expect = [Math]::Min(1600, $bmp.Width)
            Require ($img.Width -eq $expect) ('jpeg is ' + $img.Width + ' wide, expected ' + $expect)
            Require ([Math]::Abs($img.Height - [Math]::Round($bmp.Height * $expect / [double]$bmp.Width)) -le 1) 'aspect ratio changed'
        } finally { $img.Dispose(); $ms.Dispose() }
        [void]$script:timing.Add(('{0}x{1}: capture {2} ms, thumb {3} ms, black-check {4} ms, jpeg save {5} ms, total {6} ms' -f $bmp.Width, $bmp.Height, $tCapture, $tThumb, $tBlack, $tSave, ($tCapture + $tThumb + $tBlack + $tSave)))
    } finally { if ($null -ne $bmp) { $bmp.Dispose() }; Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }   # ruling 17: never keep a capture of the real screen
    Require ($null -eq [ScreenTools.ScreenCapture]::CaptureMonitor(99)) 'an out-of-range monitor must return null'
}

Check 'list windows includes a test form' {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'ATS-SNAP-TEST'; $f.StartPosition = 'Manual'; $f.Location = New-Object System.Drawing.Point(80, 80)
    $f.Size = New-Object System.Drawing.Size(420, 300); $f.BackColor = [System.Drawing.Color]::FromArgb(200, 60, 60)
    $f.ShowInTaskbar = $true
    try {
        $f.Show(); 1..10 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
        $list = [ScreenTools.ScreenCapture]::ListWindows()
        $hit = @($list | Where-Object { $_.Title -eq 'ATS-SNAP-TEST' })
        Require ($hit.Count -eq 1) ('test form listed ' + $hit.Count + ' times')
        Require ($hit[0].Handle -eq $f.Handle) 'listed handle differs'
        Require ($hit[0].ExeName -match '(?i)powershell') ('exe name was ' + $hit[0].ExeName)
        $bmp = [ScreenTools.ScreenCapture]::CaptureWindow($f.Handle)
        Require ($null -ne $bmp) 'CaptureWindow returned null'
        try {
            Require ($bmp.Width -ge 300 -and $bmp.Height -ge 200) ('size ' + $bmp.Width + 'x' + $bmp.Height)
            Require (-not [ScreenTools.ScreenCapture]::IsMostlyBlack($bmp)) 'window capture is black'
        } finally { $bmp.Dispose() }
        # Our own main window is hidden from the list.
        [ScreenTools.ScreenCapture]::OwnHandle = $f.Handle
        $after = @([ScreenTools.ScreenCapture]::ListWindows() | Where-Object { $_.Title -eq 'ATS-SNAP-TEST' })
        [ScreenTools.ScreenCapture]::OwnHandle = [IntPtr]::Zero
        Require ($after.Count -eq 0) 'OwnHandle must be excluded from the list'
        $f.WindowState = 'Minimized'; 1..6 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
        Require ($null -eq [ScreenTools.ScreenCapture]::CaptureWindow($f.Handle)) 'a minimized window returns null'
    } finally { [ScreenTools.ScreenCapture]::OwnHandle = [IntPtr]::Zero; $h = $f.Handle; $f.Close(); $f.Dispose() }
    Require ($null -eq [ScreenTools.ScreenCapture]::CaptureWindow($h)) 'a closed window returns null'
}

Check 'window target matching: exe first, then title, else none' {
    function W($t, $e) { $w = New-Object ScreenTools.WindowInfo; $w.Handle = [IntPtr]1; $w.Title = $t; $w.ExeName = $e; return $w }
    $list = [ScreenTools.WindowInfo[]]@((W 'Zoom Meeting' 'Zoom.exe'), (W 'Chat - Team' 'Teams.exe'), (W 'Standup' 'Teams.exe'))
    $r = [ScreenTools.ScreenCapture]::FindWindow($list, 'Teams.exe', 'Standup'); Require ($r.Title -eq 'Standup') 'exact exe+title'
    $r = [ScreenTools.ScreenCapture]::FindWindow($list, 'teams.exe', 'Renamed'); Require ($r.Title -eq 'Chat - Team') 'same exe, title changed: first window of that exe'
    $r = [ScreenTools.ScreenCapture]::FindWindow($list, 'gone.exe', 'Zoom Meeting'); Require ($r.ExeName -eq 'Zoom.exe') 'exe gone: match by title'
    Require ($null -eq [ScreenTools.ScreenCapture]::FindWindow($list, 'gone.exe', 'nothing')) 'no match is null'
}

Check 'title escaping for window_title regex and filter arg' {
    $e = [ScreenTools.ScreenCapture]::EscapeFilterValue('a\b''c:d,e[f]g;h=i')
    Require ($e -eq 'a\\b\''c\:d\,e\[f\]g\;h\=i') ('filter escape gave ' + $e)
    $re = [ScreenTools.ScreenCapture]::GfxWindowTitleArg('Doc (1).txt - [Notepad]')
    $plain = (($re -replace '\\(.)', '$1') -replace '\\(.)', '$1') -replace '\\(.)', '$1'
    Require ($plain -eq '^Doc (1).txt - [Notepad]$') ('round trip gave ' + $plain)
    Require ($re -notmatch '[\x22]') 'no double quote may reach the command line'
    $q = [ScreenTools.ScreenCapture]::GfxWindowTitleArg('say "hi"')
    Require ($q -notmatch '[\x22]') 'double quotes are neutralised'
}

Check 'main monitor is the primary screen, not AllScreens[0]' {
    $o = [ScreenTools.ScreenCapture]::PrimaryFirstOrder([bool[]]@($false, $true, $false))
    Require (($o -join ',') -eq '1,0,2') ('order was ' + ($o -join ','))
    $o = [ScreenTools.ScreenCapture]::PrimaryFirstOrder([bool[]]@($true))
    Require (($o -join ',') -eq '0') 'single screen'
    $o = [ScreenTools.ScreenCapture]::PrimaryFirstOrder([bool[]]@($true, $false))
    Require (($o -join ',') -eq '0,1') 'primary already first'
}

Check 'save policy: change or 120 s' {
    Require ([ScreenTools.ScreenCapture]::ShouldSave(6.5, 5)) 'diff 6.5 saves'
    Require (-not [ScreenTools.ScreenCapture]::ShouldSave(6.0, 5)) 'diff exactly 6.0 does not save'
    Require (-not [ScreenTools.ScreenCapture]::ShouldSave(1, 119)) 'unchanged at 119 s does not save'
    Require ([ScreenTools.ScreenCapture]::ShouldSave(0, 120)) 'unchanged at 120 s saves'
}

# ---- the UI functions, extracted from the script and run against stubs ----
$a = $source.IndexOf('#  SNAPSHOTS'); $z = $source.IndexOf('function Reset-LiveFeed {')
if ($a -lt 0 -or $z -le $a) { throw 'Snapshot function section not found' }
$funcText = $source.Substring($a, $z - $a)
$eng = [regex]::Match($source, "Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
$engDll = Join-Path $fixture 'AudioEngine.SnapTest.dll'
Add-Type -TypeDefinition $eng.Groups[1].Value -OutputAssembly $engDll
Add-Type -Path $engDll
$script:toasts = New-Object Collections.ArrayList
function Show-Toast([string]$Text) { [void]$script:toasts.Add($Text) }
$script:childProcs = New-Object Collections.ArrayList
$WhisperDir = $fixture
function Start-Child {
    param([string]$FilePath, [string]$Arguments, [switch]$Redirect)
    $r = New-Object AudioEngine.ProcRunner
    if (-not $r.Start($FilePath, $Arguments, $WhisperDir, [bool]$Redirect)) { throw $r.Error }
    [void]$script:childProcs.Add($r); return $r
}
$ff = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue
$script:FfmpegPath = if ($ff) { $ff.Source } else { (Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Recurse -Filter ffmpeg.exe -ErrorAction SilentlyContinue | Select-Object -First 1).FullName }
$script:tempDir = $fixture
$cmbSnapTarget = New-Object System.Windows.Forms.ComboBox
$chkSnap = New-Object System.Windows.Forms.CheckBox
$btnSnapshot = New-Object System.Windows.Forms.Button
$snapTimer = New-Object System.Windows.Forms.Timer
$snapJobTimer = New-Object System.Windows.Forms.Timer
$snapJobTimer.Interval = 200
$snapJobTimer.Add_Tick({ try { if (-not (Receive-SnapFallback)) { $snapJobTimer.Stop() } } catch { $snapJobTimer.Stop() } })
. ([scriptblock]::Create($funcText))
# The target list cuts long window titles with the drawing helper Get-WordCut (Ruling 28: no ellipsis).
$wc = [regex]::Match($source, '(?ms)^function Get-WordCut \{.*?^\}')
if (-not $wc.Success) { throw 'Get-WordCut not found' }
. ([scriptblock]::Create($wc.Value))

$tf = New-Object System.Windows.Forms.Form
$tf.Text = 'ATS-SNAP-UI (test) [1]'; $tf.StartPosition = 'Manual'; $tf.Location = New-Object System.Drawing.Point(120, 120)
$tf.Size = New-Object System.Drawing.Size(420, 300); $tf.BackColor = [System.Drawing.Color]::FromArgb(40, 120, 200)
$tf.Show(); 1..10 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
$script:recordingSessionActive = $true
$script:liveSessionDir = Join-Path $fixture 'session'
$script:liveLatestSnapshot = ''
$script:snapThumb = $null; $script:snapLastSave = [DateTime]::MinValue; $script:snapFails = 0; $script:snapToastShown = $false; $script:snapJob = $null
try {
    Check 'target list: Main monitor first, saved window re-matched, unknown falls back to Main monitor' {
        Update-SnapTargets 'window:powershell.exe|ATS-SNAP-UI (test) [1]'
        Require ($script:snapTargets[0].Label -eq 'Main Monitor') 'first entry is Main monitor'
        $screens = [System.Windows.Forms.Screen]::AllScreens.Count
        $mon = @($script:snapTargets | Where-Object Kind -eq 'monitor').Count
        Require ($mon -eq $screens) ("monitor entries $mon vs screens $screens (Monitor 2... only when more than one)")
        $e = Get-SnapEntry
        Require ($e.Kind -eq 'window' -and $e.Title -eq $tf.Text) 'saved window is selected'
        Require ($cmbSnapTarget.Items[$cmbSnapTarget.SelectedIndex] -eq ($tf.Text + ' ' + [char]0x2014 + ' ' + $e.Exe)) 'label is <Title> - <exe>'
        $tf2 = $tf.Text
        Update-SnapTargets 'window:nosuchapp.exe|no such window'
        Require ((Get-SnapEntry).Key -eq 'monitor:0') 'unknown window falls back to Main monitor'
        Update-SnapTargets 'window:POWERSHELL.EXE|a title that changed'
        Require ((Get-SnapEntry).Kind -eq 'window') 're-match by exe when the title changed'
        Update-SnapTargets ('window:powershell.exe|' + $tf2)
    }
    Check 'saved window target survives an app start before the window exists' {
        $savedSettings = $script:Settings
        $key = 'window:ats-meeting.exe|ATS-SNAP-LATER'   # not running yet; found by title once the window opens
        $script:Settings = @{ SnapshotTarget = $key }; $script:snapSavedKey = $key; $script:recordingSessionActive = $false
        $lf = $null
        try {
            Update-SnapTargets $script:snapSavedKey   # Form.Shown: the meeting app is not running yet
            Require ((Get-SnapEntry).Key -eq 'monitor:0') 'a missing window shows Main monitor'
            Require ($script:snapSavedKey -eq $key -and $script:Settings.SnapshotTarget -eq $key) 'the fallback replaced the saved choice'
            Require ((Resolve-SnapTargetForRecording) -ceq ('Cannot find ATS-SNAP-LATER; capturing the main monitor for now.')) 'Record start note while the window is missing'
            $lf = New-Object System.Windows.Forms.Form
            $lf.Text = 'ATS-SNAP-LATER'; $lf.StartPosition = 'Manual'; $lf.Location = New-Object System.Drawing.Point(600, 140); $lf.Size = New-Object System.Drawing.Size(300, 200)
            $lf.Show(); 1..10 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
            Require ($null -eq (Resolve-SnapTargetForRecording)) 'Record start must find the window once it exists'
            Require ((Get-SnapEntry).Title -eq 'ATS-SNAP-LATER') 'Record start did not select the saved window'
            Update-SnapTargets 'monitor:0'
            Update-SnapTargets   # DropDown refresh retries the saved key
            Require ((Get-SnapEntry).Title -eq 'ATS-SNAP-LATER') 'DropDown refresh did not retry the saved window'
            $cmbSnapTarget.SelectedIndex = 0; Save-SnapPick   # the user picks Main monitor
            Require ($script:snapSavedKey -eq 'monitor:0' -and $script:Settings.SnapshotTarget -eq 'monitor:0') 'a real pick is not saved'
            Require ($source -match '\$cmbSnapTarget\.Add_SelectedIndexChanged\(\{\s*if \(\$script:snapRebuilding\) \{ return \}\s*Save-SnapPick') 'combo change does not call Save-SnapPick'
            Require ($source -match '\$script:Settings\.SnapshotTarget = \[string\]\$script:snapSavedKey') 'closing does not save the saved key'
            Require ($source -match "\`$script:snapSavedKey = \[string\]\`$script:Settings\['SnapshotTarget'\]") 'startup does not load the saved key'
            $rec = $source.IndexOf('Resolve-SnapTargetForRecording', $source.IndexOf('$btnRecord.Add_Click('))
            Require ($rec -gt 0 -and $rec -lt $source.IndexOf('Start-Snapshots', $rec) -and $rec -lt $source.IndexOf('Start-ScreenRecording -Target', $rec)) 'Record start does not retry the saved target before capture starts'
        } finally {
            if ($lf) { $lf.Close(); $lf.Dispose() }
            $script:snapSavedKey = $null; $script:Settings = $savedSettings; $script:recordingSessionActive = $true
            Update-SnapTargets ('window:powershell.exe|' + $tf.Text)
        }
    }
    Check 'Record start: a window picked this run that has since closed falls back to Main monitor with the note' {
        # Ruling 31: the user picked window A, A closed before Record. Record start must not re-add
        # the dead entry (silent failed captures); it says so and uses Main monitor for this recording.
        $savedSettings = $script:Settings
        $script:Settings = @{ SnapshotTarget = '' }; $script:snapSavedKey = ''
        $gf = New-Object System.Windows.Forms.Form
        $gf.Text = 'ATS-SNAP-GONE'; $gf.StartPosition = 'Manual'; $gf.Location = New-Object System.Drawing.Point(640, 160); $gf.Size = New-Object System.Drawing.Size(300, 200)
        try {
            $gf.Show(); 1..10 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
            $script:recordingSessionActive = $false
            Update-SnapTargets 'window:powershell.exe|ATS-SNAP-GONE'
            $e = Get-SnapEntry
            Require ($e.Title -eq 'ATS-SNAP-GONE') 'the test window is listed'
            # Another process's window (this test's windows all share powershell.exe, which would re-match by exe).
            $e.Exe = 'ats-gone.exe'; $e.Key = 'window:ats-gone.exe|ATS-SNAP-GONE'
            Save-SnapPick   # the user picks A
            $key = 'window:ats-gone.exe|ATS-SNAP-GONE'
            Require ($script:snapSavedKey -eq $key) 'the pick is saved'
            $gf.Close(); $gf.Dispose(); $gf = $null
            1..5 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
            $script:recordingSessionActive = $true   # Record start: capture has already begun
            $note = Resolve-SnapTargetForRecording
            Require ($note -ceq ('Cannot find ATS-SNAP-GONE; capturing the main monitor for now.')) "Record start note for a closed window (got '$note')"
            Require ((Get-SnapEntry).Key -eq 'monitor:0') 'Record start kept the closed window as the target'
            Require ($script:snapSavedKey -eq $key -and $script:Settings.SnapshotTarget -eq $key) 'the fallback replaced the saved choice'
            # Mid-recording a DropDown refresh still keeps a chosen window that is alive but not listed.
            $hf = New-Object System.Windows.Forms.Form
            $hf.Text = 'ATS-SNAP-HIDDEN'; $hf.StartPosition = 'Manual'; $hf.Location = New-Object System.Drawing.Point(640, 160); $hf.Size = New-Object System.Drawing.Size(300, 200)
            try {
                $hf.Show(); 1..10 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
                Update-SnapTargets 'window:powershell.exe|ATS-SNAP-HIDDEN'
                $h = Get-SnapEntry; $h.Exe = 'ats-hidden.exe'; $h.Key = 'window:ats-hidden.exe|ATS-SNAP-HIDDEN'; Save-SnapPick
                $hf.Hide(); 1..5 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
                Require ($null -eq (Resolve-SnapTargetForRecording) -and (Get-SnapEntry).Title -eq 'ATS-SNAP-HIDDEN') 'Record start dropped a live (hidden) window'
                Update-SnapTargets
                Require ((Get-SnapEntry).Title -eq 'ATS-SNAP-HIDDEN') 'mid-recording refresh dropped the chosen window'
            } finally { $hf.Close(); $hf.Dispose() }
        } finally {
            if ($gf) { $gf.Close(); $gf.Dispose() }
            $script:snapSavedKey = $null; $script:Settings = $savedSettings; $script:recordingSessionActive = $true
            Update-SnapTargets ('window:powershell.exe|' + $tf.Text)
        }
    }
    Check 'tick saves snap_HHmmss.jpg, skips an unchanged frame, manual forces a unique name' {
        Invoke-SnapshotTick
        $dir = Join-Path $script:liveSessionDir 'snapshots'
        $files = @(Get-ChildItem -LiteralPath $dir -Filter 'snap_*.jpg')
        Require ($files.Count -eq 1 -and $files[0].Name -match '^snap_\d{6}\.jpg$') ('first tick: ' + ($files.Name -join ','))
        Require ($script:liveLatestSnapshot -eq $files[0].FullName) 'liveLatestSnapshot is the saved path'
        Invoke-SnapshotTick
        Require (@(Get-ChildItem -LiteralPath $dir -Filter 'snap_*.jpg').Count -eq 1) 'unchanged frame is not saved again'
        $script:toasts.Clear()
        Invoke-SnapshotTick -Manual
        $files = @(Get-ChildItem -LiteralPath $dir -Filter 'snap_*.jpg')
        Require ($files.Count -eq 2) 'manual snapshot saves even when unchanged'
        Require ($files.Name -contains ([IO.Path]::GetFileName($script:liveLatestSnapshot))) 'latest points at the new file'
        Require ($script:toasts.Count -eq 1 -and $script:toasts[0] -like 'Snapshot*') ('toast: ' + ($script:toasts -join '|'))
        Require ([System.Windows.Forms.Clipboard]::ContainsImage()) 'manual snapshot copies the image to the clipboard'
        $n = Get-SnapPath; Require ($n -match 'snap_\d{6}(_\d+)?\.jpg$') 'path shape'
        Set-Content -LiteralPath $n -Value 'x'; $n2 = Get-SnapPath
        Require ($n2 -ne $n -and $n2 -match '_\d+\.jpg$' -and -not [IO.File]::Exists($n2)) ('name collision gets a _N suffix, got ' + $n2)
    }
    Check 'minimized window: silent until 3 misses, then exactly one toast; recovers' {
        $script:snapFails = 0; $script:snapToastShown = $false; $script:toasts.Clear()
        $tf.WindowState = 'Minimized'; 1..8 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
        Invoke-SnapshotTick; Invoke-SnapshotTick
        Require ($script:toasts.Count -eq 0) 'no toast after 2 misses'
        Invoke-SnapshotTick; Invoke-SnapshotTick; Invoke-SnapshotTick
        Require ($script:toasts.Count -eq 1 -and $script:toasts[0] -eq ('Could Not Capture ' + $tf.Text)) ('toasts: ' + ($script:toasts -join '|'))
        $tf.WindowState = 'Normal'; 1..8 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
        Invoke-SnapshotTick
        Require ($script:snapFails -eq 0) 'a good capture resets the failure count'
    }
    Check 'ffmpeg gfxcapture fallback: launched, polled, never waited on' {
        if (-not $script:FfmpegPath) { throw 'no ffmpeg found for the fallback test' }
        $before = @(Get-ChildItem -LiteralPath (Join-Path $script:liveSessionDir 'snapshots') -Filter 'snap_*.jpg').Count
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Require (Start-SnapFallback -Entry (Get-SnapEntry) -Force $true -Clipboard $false) 'fallback did not start'
        Require ($sw.ElapsedMilliseconds -lt 1500) ('Start-SnapFallback blocked for ' + $sw.ElapsedMilliseconds + ' ms')
        $limit = [Diagnostics.Stopwatch]::StartNew()
        while (Receive-SnapFallback) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100; if ($limit.Elapsed.TotalSeconds -gt 25) { throw 'fallback never finished' } }
        $after = @(Get-ChildItem -LiteralPath (Join-Path $script:liveSessionDir 'snapshots') -Filter 'snap_*.jpg').Count
        Require ($after -eq $before + 1) ('fallback saved no frame (failures=' + $script:snapFails + ')')
        Require ($script:childProcs.Count -eq 0) 'finished fallback runner must be removed from childProcs'
    }
    Check 'manual fallback is polled with auto snapshots off (job timer), file + toast arrive, no lingering runner' {
        $chkSnap.Checked = $false; $snapTimer.Stop()
        $script:toasts.Clear()
        $dir = Join-Path $script:liveSessionDir 'snapshots'
        $before = @(Get-ChildItem -LiteralPath $dir -Filter 'snap_*.jpg').Count
        Require (Start-SnapFallback -Entry (Get-SnapEntry) -Force $true -Clipboard $true) 'fallback did not start'
        Require ($snapJobTimer.Enabled) 'the job timer must run without the 5 s timer'
        $pid1 = $script:snapJob.Runner.Id
        $limit = [Diagnostics.Stopwatch]::StartNew()
        while ($null -ne $script:snapJob) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100; if ($limit.Elapsed.TotalSeconds -gt 30) { throw 'job never completed on the job timer' } }
        Require (@(Get-ChildItem -LiteralPath $dir -Filter 'snap_*.jpg').Count -eq $before + 1) 'no file arrived'
        Require ($script:toasts -contains 'Snapshot Saved and Copied') ('toasts: ' + ($script:toasts -join '|'))
        Require (-not $snapJobTimer.Enabled) 'job timer stops when the job ends'
        Require ($script:childProcs.Count -eq 0) 'runner left in childProcs'
        $gone = $false; 1..30 | ForEach-Object { if (-not $gone) { if (-not (Get-Process -Id $pid1 -ErrorAction SilentlyContinue)) { $gone = $true } else { Start-Sleep -Milliseconds 100 } } }
        Require $gone 'ffmpeg is still running'
    }
    Check 'unticking Snapshots clears a pending job' {
        Require (Start-SnapFallback -Entry (Get-SnapEntry) -Force $true -Clipboard $false) 'fallback did not start'
        $pid2 = $script:snapJob.Runner.Id
        Clear-SnapJob
        Require ($null -eq $script:snapJob -and -not $snapJobTimer.Enabled -and $script:childProcs.Count -eq 0) 'job not cleared'
        Start-Sleep -Milliseconds 800
        Require (-not (Get-Process -Id $pid2 -ErrorAction SilentlyContinue)) 'ffmpeg survived Clear-SnapJob'
    }
    Check 'black window: manual toasts while pending, backoff after 3 black results' {
        $bf = New-Object System.Windows.Forms.Form
        $bf.Text = 'ATS-SNAP-BLACK'; $bf.StartPosition = 'Manual'; $bf.Location = New-Object System.Drawing.Point(560, 120)
        $bf.FormBorderStyle = 'None'; $bf.Size = New-Object System.Drawing.Size(300, 200); $bf.BackColor = [System.Drawing.Color]::Black
        try {
            $bf.Show(); 1..10 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
            Update-SnapTargets 'window:powershell.exe|ATS-SNAP-BLACK'
            Require ((Get-SnapEntry).Title -eq 'ATS-SNAP-BLACK') 'black window not selected'
            $script:snapBlackFails = 0; $script:snapBackoffUntil = [DateTime]::MinValue; $script:toasts.Clear()
            for ($n = 1; $n -le 3; $n++) {
                Invoke-SnapshotTick -Manual
                Require ($null -ne $script:snapJob) ('black capture must start the fallback (round ' + $n + ')')
                if ($n -eq 1) {
                    Invoke-SnapshotTick -Manual
                    Require ($script:toasts -contains 'One Moment, Still Taking the Snapshot') 'manual while pending must toast, not drop'
                }
                $limit = [Diagnostics.Stopwatch]::StartNew()
                while ($null -ne $script:snapJob) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100; if ($limit.Elapsed.TotalSeconds -gt 30) { throw 'job never completed' } }
                Require ($script:snapBlackFails -eq $n) ('black fails ' + $script:snapBlackFails + ' after round ' + $n)
                Require ($script:childProcs.Count -eq 0) 'runner left in childProcs'
            }
            Require ($script:snapBackoffUntil -gt [DateTime]::Now.AddSeconds(50)) 'a 60 s backoff must be set after 3 black results'
            Invoke-SnapshotTick
            Require ($null -eq $script:snapJob) 'no fallback may start during the backoff'
        } finally { Clear-SnapJob; $bf.Close(); $bf.Dispose() }
    }
} finally {
    $tf.Close(); $tf.Dispose()
    foreach ($r in @($script:childProcs)) { try { $r.Kill(); $r.Dispose() } catch { } }
}

Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
foreach ($t in $script:timing) { Write-Output ('TIMING ' + $t) }
Write-Output ('SNAPSHOTS RESULT {0} passed, {1} failed' -f $script:pass, $script:fail)
if ($script:fail) { exit 1 }
