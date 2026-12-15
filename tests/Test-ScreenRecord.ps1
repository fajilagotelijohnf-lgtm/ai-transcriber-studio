$ErrorActionPreference = 'Stop'
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Run with powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File tests\Test-ScreenRecord.ps1' }
$root = Split-Path -Parent $PSScriptRoot
$path = Join-Path $root 'resources\Transcriber-UI.ps1'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$fixture = Join-Path $root ('test-results\screen-rec-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$source = [IO.File]::ReadAllText($path)

# ---- FFmpeg: a copy of the bundled build under test-results first, then PATH. Never skip. ----
function Get-FfmpegMajor([string]$Exe) {
    try { $v = (& $Exe -hide_banner -version 2>$null | Select-Object -First 1) } catch { return 0 }
    $m = [regex]::Match([string]$v, 'ffmpeg version n?(\d+)\.')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return 0
}
$candidates = New-Object Collections.ArrayList
if ($env:ATS_TEST_FFMPEG) { [void]$candidates.Add($env:ATS_TEST_FFMPEG) }
Get-ChildItem -LiteralPath (Join-Path $root 'test-results') -Recurse -Depth 2 -Filter 'ffmpeg.exe' -ErrorAction SilentlyContinue |
    Where-Object { $_.Length -gt 10MB } | Sort-Object LastWriteTime -Descending | ForEach-Object { [void]$candidates.Add($_.FullName) }
$onPath = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue
if ($onPath) { [void]$candidates.Add($onPath.Source) }
$ffmpeg = $null
foreach ($c in $candidates) { if ((Test-Path -LiteralPath $c) -and (Get-FfmpegMajor $c) -ge 8) { $ffmpeg = $c; break } }
if (-not $ffmpeg) {
    Write-Output 'FAIL no FFmpeg 8 or newer found (set ATS_TEST_FFMPEG, keep a bundled copy under test-results, or put ffmpeg on PATH)'
    Write-Output 'SCREEN RECORD RESULT 0 passed, 1 failed'
    exit 1
}
Write-Output ('FFMPEG ' + $ffmpeg + ' (major ' + (Get-FfmpegMajor $ffmpeg) + ')')

# ---- compile both C# blocks the way the app does ----
$eng = [regex]::Match($source, "Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
$engDll = Join-Path $fixture 'AudioEngine.ScreenRecTest.dll'
Add-Type -TypeDefinition $eng.Groups[1].Value -OutputAssembly $engDll
Add-Type -Path $engDll
$marker = $source.IndexOf("PSTypeName]'ScreenTools.HotkeyWindow'")
if ($marker -lt 0) { throw 'ScreenTools block not found' }
$m = [regex]::Match($source.Substring($marker), "-TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
$stDll = Join-Path $fixture 'ScreenTools.ScreenRecTest.dll'
Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing' -TypeDefinition $m.Groups[1].Value -OutputAssembly $stDll
Add-Type -Path $stDll

$script:pass = 0; $script:fail = 0
function Check([string]$Name, [scriptblock]$Body) {
    try { & $Body; $script:pass++; Write-Output ('PASS ' + $Name) }
    catch { $script:fail++; Write-Output ('FAIL ' + $Name + ': ' + $_.Exception.Message) }
}
function Require([bool]$c, [string]$msg) { if (-not $c) { throw $msg } }
function Invoke-Ff([string]$ArgLine) {
    $r = New-Object AudioEngine.ProcRunner
    try {
        if (-not $r.Start($ffmpeg, $ArgLine, $fixture, $true)) { throw $r.Error }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $r.HasExited) { if ($sw.Elapsed.TotalSeconds -gt 60) { $r.Kill(); throw 'ffmpeg timed out' }; Start-Sleep -Milliseconds 20 }
        return [pscustomobject]@{ Code = $r.ExitCode; Err = $r.DrainError(); Out = $r.DrainOutput() }
    } finally { $r.Dispose() }
}
function Get-MediaInfo([string]$File) { return (Invoke-Ff ('-hide_banner -i "' + $File + '"')).Err }
function New-TestWav([string]$File, [double]$Seconds, [double]$ClickAt) {
    $expr = if ($ClickAt -ge 0) { "if(between(t,$ClickAt,$($ClickAt + 0.05)),0.8*sin(2*PI*1000*t),0)" } else { '0.2*sin(2*PI*440*t)' }
    $r = Invoke-Ff ('-hide_banner -loglevel error -y -f lavfi -i "aevalsrc=''' + $expr + ''':s=16000:d=' + $Seconds + '" -ac 1 -c:a pcm_s16le "' + $File + '"')
    if ($r.Code -ne 0) { throw ('wav fixture: ' + $r.Err) }
}
function New-TestMkv([string]$File, [double]$Seconds) {
    $r = Invoke-Ff ('-hide_banner -loglevel error -y -f lavfi -i testsrc=s=320x240:r=5:d=' + $Seconds + ' -c:v libx264 -preset ultrafast -pix_fmt yuv420p "' + $File + '"')
    if ($r.Code -ne 0) { throw ('mkv fixture: ' + $r.Err) }
}
# First silence_end in the audio of a file = where the click starts on the output timeline.
function Get-ClickTime([string]$File) {
    $r = Invoke-Ff ('-hide_banner -nostats -i "' + $File + '" -map 0:a -af silencedetect=noise=-30dB:d=0.05 -f null -')
    $m = [regex]::Match($r.Err, 'silence_end: ([\d\.]+)')
    if (-not $m.Success) { throw ('no click found in ' + $File) }
    return [double]::Parse($m.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
}

# ---- the UI functions, extracted from the script and run against stubs ----
$a = $source.IndexOf('#  SCREEN RECORDING'); $z = $source.IndexOf('#  SNAPSHOTS')
if ($a -lt 0 -or $z -le $a) { Write-Output 'FAIL screen recording section not found in the UI script'; Write-Output 'SCREEN RECORD RESULT 0 passed, 1 failed'; exit 1 }
$funcText = $source.Substring($a, $z - $a)
$WhisperDir = Join-Path $fixture 'app'   # no bundled ffmpeg here: PATH / FfmpegPath wins
[void][IO.Directory]::CreateDirectory($WhisperDir)
$script:FfmpegPath = $ffmpeg
$script:toasts = New-Object Collections.ArrayList
$script:feed = New-Object Collections.ArrayList
function Show-Toast([string]$Text) { [void]$script:toasts.Add($Text) }
function Add-Line($Box, [string]$Text, $Color) { [void]$script:feed.Add($Text) }
$txtLiveFeed = $null
$chkScreenRec = New-Object System.Windows.Forms.CheckBox
$screenTimer = New-Object System.Windows.Forms.Timer
$script:finalizing = $false
$script:recordingSessionActive = $false
$script:finalPassActive = $false   # final pass jobs live outside this section
. ([scriptblock]::Create($funcText))

function Step-Until([scriptblock]$Done, [double]$Seconds, [string]$What) {
    $limit = [Diagnostics.Stopwatch]::StartNew()
    while (-not (& $Done)) {
        $t = [Diagnostics.Stopwatch]::StartNew()
        Step-ScreenJobs
        $script:maxTickMs = [Math]::Max($script:maxTickMs, $t.ElapsedMilliseconds)
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 100
        if ($limit.Elapsed.TotalSeconds -gt $Seconds) { throw ('timed out waiting for ' + $What) }
    }
}
$script:maxTickMs = 0
$allowed = @('h264_qsv', 'h264_nvenc', 'h264_amf', 'h264_mf', 'libx264')

Check 'source: settings, checkbox, stop order and closing are wired' {
    Require ($source.Contains("RecordScreen = `$false")) 'RecordScreen default $false missing from settings'
    Require ($source.Contains('$script:Settings.RecordScreen = [bool]$chkScreenRec.Checked')) 'RecordScreen is not saved at close'
    Require ($source -match '\$chkScreenRec = New-AppCheck -Text ''I-record din ang screen \(\.mp4\)''') 'checkbox text'
    Require ($source.Contains('$secCapture.Controls.Add($chkScreenRec)')) 'checkbox not in the Capture section of Settings'
    $start = $source.IndexOf('$btnRecord.Add_Click(')
    $stop = $source.IndexOf('# ---------------- stop ----------------', $start)
    $startPart = $source.Substring($start, $stop - $start)
    Require ($startPart.IndexOf('StartRecording(') -lt $startPart.IndexOf('Start-ScreenRecording ')) 'screen recording must start after audio capture'
    $rq = $source.IndexOf('Request-ScreenStop', $stop); $sr = $source.IndexOf('[AudioEngine.CoreAudio]::StopRecording()', $stop)
    Require ($rq -gt $stop -and $rq -lt $sr) 'q must be sent before the audio stop and the live drain'
    $closing = $source.Substring($source.IndexOf('$form.Add_FormClosing('))
    Require ($closing.IndexOf('Stop-ScreenRecording -Closing') -gt 0 -and $closing.IndexOf('Stop-ScreenRecording -Closing') -lt $closing.IndexOf('Stop-Children')) 'FormClosing must stop screen ffmpeg before Stop-Children'
    Require ($source.Contains('Update-ScreenSlowHint $lag')) 'the slow hint is not fed the lag from the live feed'
}

Check 'encoder table is the global-constraint order' {
    $names = @($script:ScreenEncoders | ForEach-Object { $_.Name })
    Require (($names -join ',') -eq ($allowed -join ',')) ('order was ' + ($names -join ','))
    Require ($script:ScreenEncoders[4].Args -match '^-c:v libx264 -preset ultrafast') 'libx264 must use -preset ultrafast'
}

Check 'ProcRunner stdin quits ffmpeg gracefully' {
    $mkv = Join-Path $fixture 'stdin.mkv'
    $r = New-Object AudioEngine.ProcRunner
    try {
        Require ($r.StartWithInput($ffmpeg, ('-hide_banner -nostats -y -re -f lavfi -i testsrc=s=320x240:r=5 -t 60 -c:v libx264 -preset ultrafast -pix_fmt yuv420p "' + $mkv + '"'), $fixture)) $r.Error
        Start-Sleep -Milliseconds 1500
        Require (-not $r.HasExited) ('ffmpeg ended early: ' + $r.DrainError())
        Require ($r.WriteInput('q')) 'WriteInput(q) failed'
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $r.HasExited -and $sw.Elapsed.TotalSeconds -lt 5) { Start-Sleep -Milliseconds 25 }
        Require $r.HasExited ('ffmpeg ignored q for ' + [int]$sw.Elapsed.TotalSeconds + ' s')
        Require ($r.ExitCode -eq 0) ('exit code ' + $r.ExitCode)
    } finally { $r.Kill(); $r.Dispose() }
    $info = Get-MediaInfo $mkv
    Require ($info -match 'Stream #0:0.*Video: h264') ('mkv not playable: ' + $info)
}

Check 'encoder probe returns a usable encoder, cached; starting it never blocks' {
    $script:screenEncoder = $null
    $p = New-ScreenEncoderProbe $ffmpeg
    $sw = [Diagnostics.Stopwatch]::StartNew(); $p.Start(); $startMs = $sw.ElapsedMilliseconds
    Require ($startMs -lt 300) ('probe Start blocked ' + $startMs + ' ms')
    Require ($p.Wait(60000)) 'probe did not finish'
    $e = Get-ScreenEncoder
    Require ($allowed -contains $e) ('probe returned [' + $e + ']; log: ' + $p.Log)
    Require ($script:screenEncoder -eq $e) 'not cached in $script:screenEncoder'
    $sw.Restart(); $again = Get-ScreenEncoder
    Require ($again -eq $e -and $sw.ElapsedMilliseconds -lt 50) 'second call must come from the cache'
    $script:chosenEncoder = $e
    Write-Output ('INFO encoder on this PC: ' + $e)
    # The probe for a bogus build reports none (index -1), never throws.
    $bad = New-Object AudioEngine.EncoderProbe((Join-Path $fixture 'missing-ffmpeg.exe'), [string[]]@('-version'), 5000)
    $bad.Start(); Require ($bad.Wait(10000)) 'bad probe hung'
    Require ($bad.Result -eq -1) 'a missing ffmpeg must give no encoder'
}

Check 'bundled ffmpeg next to the app wins over PATH' {
    $saved = $WhisperDir
    try {
        $WhisperDir = Join-Path $fixture 'bundled'; [void][IO.Directory]::CreateDirectory($WhisperDir)
        Require ((Get-ScreenFfmpeg) -eq $ffmpeg) 'without a bundled copy the resolved FfmpegPath is used'
        [IO.File]::WriteAllText((Join-Path $WhisperDir 'ffmpeg.exe'), 'stub')
        Require ((Get-ScreenFfmpeg) -eq (Join-Path $WhisperDir 'ffmpeg.exe')) 'bundled copy not preferred'
    } finally { $WhisperDir = $saved }
}

Check 'DXGI output index is resolved from the monitor device name (ruling 21)' {
    $screens = [System.Windows.Forms.Screen]::AllScreens
    for ($i = 0; $i -lt $screens.Count; $i++) {
        $adapter = -1
        $idx = [ScreenTools.DxgiOutputs]::FindOutput($screens[$i].DeviceName, [ref]$adapter)
        Require ($idx -ge 0 -and $adapter -ge 0) ('screen ' + $screens[$i].DeviceName + ' not found among DXGI outputs: ' + (([ScreenTools.DxgiOutputs]::List()) -join '; '))
        $r = Resolve-DdaOutput -ScreenIndex $i
        if ($adapter -eq 0) { Require ($r.Index -eq $idx -and -not $r.Note) ('screen ' + $i + ' resolved to ' + $r.Index + ' / ' + $r.Note) }
        else { Require ($r.Index -eq 0 -and $r.Note) 'a monitor on another adapter falls back to 0 with a note' }
    }
    $adapter = -1
    Require ([ScreenTools.DxgiOutputs]::FindOutput('\\.\NO-SUCH-DISPLAY', [ref]$adapter) -eq -1) 'unknown device name must be -1'
    $r = Resolve-DdaOutput -ScreenIndex 99
    Require ($r.Index -eq 0 -and $r.Note -match 'output_idx=0') ('unresolved monitor must fall back to 0 with a note, got ' + $r.Index + ' / ' + $r.Note)
    Write-Output ('INFO DXGI outputs: ' + (([ScreenTools.DxgiOutputs]::List()) -join '; '))
}

Check 'record args: ddagrab for a monitor, gfxcapture for a window, 5 fps, encoder options, mkv out' {
    $primary = [Array]::IndexOf([System.Windows.Forms.Screen]::AllScreens, [System.Windows.Forms.Screen]::PrimaryScreen)
    $mon = [pscustomobject]@{ Kind = 'monitor'; Index = $primary; Exe = ''; Title = ''; Hwnd = [IntPtr]::Zero; Key = 'monitor:0'; Label = 'Main monitor'; Short = 'Main monitor' }
    $out = Join-Path $fixture 'Recording_x_screen.mkv'
    $n = (Resolve-DdaOutput -ScreenIndex $primary).Index
    $line = Get-ScreenRecordArgs -Target $mon -Encoder 'libx264' -OutPath $out
    Require ($line.Contains('-f lavfi -i "ddagrab=output_idx=' + $n + ':framerate=5,hwdownload,format=bgra"')) ('monitor graph: ' + $line)
    Require ($line.Contains('-c:v libx264 -preset ultrafast')) ('encoder options: ' + $line)
    Require ($line.Contains('-use_wallclock_as_timestamps 1')) 'wall-clock timestamps give the start time'
    Require ($line -notmatch '-nostdin') 'stdin must stay open for q'
    Require ($line.EndsWith('"' + $out + '"')) ('output: ' + $line)
    $win = [pscustomobject]@{ Kind = 'window'; Index = 0; Exe = 'Zoom.exe'; Title = 'Zoom Meeting (1) [x]'; Hwnd = [IntPtr]::Zero; Key = ''; Label = ''; Short = '' }
    $line = Get-ScreenRecordArgs -Target $win -Encoder 'h264_qsv' -OutPath $out
    $graph = 'gfxcapture=window_title=' + [ScreenTools.ScreenCapture]::GfxWindowTitleArg('Zoom Meeting (1) [x]') + ':max_framerate=5,hwdownload,format=bgra'
    Require ($line.Contains('-f lavfi -i "' + $graph + '"')) ('window graph (no live hwnd: title fallback): ' + $line)
    Require ($line.Contains('-c:v h264_qsv')) 'qsv encoder'
    $f = New-Object System.Windows.Forms.Form; $f.Text = 'ATS-HWND-ARGS'
    try {
        $f.Show(); [System.Windows.Forms.Application]::DoEvents()
        $live = [pscustomobject]@{ Kind = 'window'; Index = 0; Exe = 'powershell.exe'; Title = 'ATS-HWND-ARGS'; Hwnd = $f.Handle; Key = ''; Label = ''; Short = '' }
        $line = Get-ScreenRecordArgs -Target $live -Encoder 'libx264' -OutPath $out
        Require ($line.Contains('-f lavfi -i "gfxcapture=hwnd=' + $f.Handle.ToInt64() + ':max_framerate=5,hwdownload,format=bgra"')) ('live window must use hwnd=: ' + $line)
        $h = $f.Handle
    } finally { $f.Close(); $f.Dispose() }
    $dead = [pscustomobject]@{ Kind = 'window'; Index = 0; Exe = 'powershell.exe'; Title = 'ATS-HWND-ARGS'; Hwnd = $h; Key = ''; Label = ''; Short = '' }
    Require ((Get-ScreenRecordArgs -Target $dead -Encoder 'libx264' -OutPath $out).Contains('gfxcapture=window_title=')) 'a closed window falls back to the title regex'
    $help = (Invoke-Ff '-hide_banner -h filter=gfxcapture').Out
    Require ($help -match '(?m)^\s+hwnd\s+<uint64>') ('bundled ffmpeg has no hwnd option: ' + $help.Substring(0, [Math]::Min(300, $help.Length)))
}

Check 'screen start time is read from the wall-clock start in ffmpeg output' {
    $t = Get-ScreenStartUtc "Input #0, lavfi, from 'ddagrab=...':`r`n  Duration: N/A, start: 1797041965.622776, bitrate: N/A`r`n"
    Require ($null -ne $t) 'not parsed'
    $expect = (New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)).AddTicks(17970419656227760)
    Require ([Math]::Abs(($t - $expect).TotalMilliseconds) -lt 1) ('parsed ' + $t.ToString('o'))
    Require ($t.Kind -eq [DateTimeKind]::Utc) 'must be UTC'
    Require ($null -eq (Get-ScreenStartUtc 'Duration: N/A, start: 0.000000, bitrate')) 'a zero start is not a wall clock'
    Require ($null -eq (Get-ScreenStartUtc 'nothing here')) 'missing start is $null'
}

Check 'mux joins video and wav' {
    $mkv = Join-Path $fixture 'mux2.mkv'; $wav = Join-Path $fixture 'mux2.wav'; $mp4 = Join-Path $fixture 'mux2.mp4'
    New-TestMkv $mkv 2; New-TestWav $wav 2 -1
    $r = Join-ScreenAndAudio -Video $mkv -Audio $wav -OffsetSeconds 0 -OutPath $mp4
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $r.HasExited) { if ($sw.Elapsed.TotalSeconds -gt 60) { $r.Kill(); throw 'mux hung' }; Start-Sleep -Milliseconds 25 }
    Require ($r.ExitCode -eq 0) ('mux exit ' + $r.ExitCode + ': ' + $r.DrainError())
    $r.Dispose()
    $info = Get-MediaInfo $mp4
    Require ($info -match 'Video: h264') ('no video stream: ' + $info)
    Require ($info -match 'Audio: aac') ('no audio stream: ' + $info)
}

Check 'mux aligns the audio by the screen start offset within 0.1 s (ruling 20)' {
    $mkv = Join-Path $fixture 'sync.mkv'; $wav = Join-Path $fixture 'sync.wav'
    New-TestMkv $mkv 3; New-TestWav $wav 6 3.0   # click 3.0 s after the audio started
    foreach ($case in @(@{ Off = 1.25; Expect = 1.75 }, @{ Off = -0.75; Expect = 3.75 }, @{ Off = 0.0; Expect = 3.0 })) {
        $mp4 = Join-Path $fixture ('sync_' + $case.Off + '.mp4')
        $r = Join-ScreenAndAudio -Video $mkv -Audio $wav -OffsetSeconds $case.Off -OutPath $mp4
        while (-not $r.HasExited) { Start-Sleep -Milliseconds 25 }
        Require ($r.ExitCode -eq 0) ('mux exit ' + $r.ExitCode + ': ' + $r.DrainError()); $r.Dispose()
        $info = Get-MediaInfo $mp4
        $vs = [regex]::Match($info, 'start: ([\d\.]+)')
        Require ($vs.Success -and [double]::Parse($vs.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture) -lt 0.1) ('video must start at 0: ' + $info)
        $click = Get-ClickTime $mp4
        Require ([Math]::Abs($click - $case.Expect) -le 0.1) ('offset ' + $case.Off + ': click at ' + $click + ' s, expected ' + $case.Expect)
    }
}

Check 'delay over 15 s while recording the screen: toast exactly once' {
    $script:toasts.Clear(); $script:screenSlowHintShown = $false
    $script:screenRec = @{ State = 'recording' }
    Update-ScreenSlowHint 14.9
    Require ($script:toasts.Count -eq 0) 'no toast at 14.9 s'
    Update-ScreenSlowHint 15.5; Update-ScreenSlowHint 30
    Require ($script:toasts.Count -eq 1 -and $script:toasts[0] -eq ('Bumabagal ang transcription ' + [char]0x2014 + ' subukang i-off ang screen recording.')) ('toasts: ' + ($script:toasts -join '|'))
    $script:screenRec = $null; $script:screenSlowHintShown = $false
    Update-ScreenSlowHint 40
    Require ($script:toasts.Count -eq 1) 'no toast without a screen recording'
}

Check 'no usable encoder: toast and record without screen' {
    $script:toasts.Clear(); $script:screenEncoder = ''
    $chkScreenRec.Checked = $true
    $win = [pscustomobject]@{ Kind = 'window'; Index = 0; Exe = 'x.exe'; Title = 'x'; Hwnd = [IntPtr]::Zero; Key = ''; Label = ''; Short = '' }
    Start-ScreenRecording -Target $win -Dest $fixture -Stamp 'noenc' -Wav (Join-Path $fixture 'noenc.wav') -AudioStartUtc ([DateTime]::UtcNow)
    Require ($null -eq $script:screenRec -and $script:screenJobs.Count -eq 0) 'no job may start'
    Require ($script:toasts.Count -eq 1 -and $script:toasts[0] -match 'audio lang') ('toasts: ' + ($script:toasts -join '|'))
    $script:screenEncoder = $script:chosenEncoder
}

$tf = New-Object System.Windows.Forms.Form
$tf.Text = 'ATS-SCREEN-REC (test) [1]'; $tf.StartPosition = 'Manual'; $tf.Location = New-Object System.Drawing.Point(140, 140)
$tf.Size = New-Object System.Drawing.Size(420, 300); $tf.BackColor = [System.Drawing.Color]::FromArgb(40, 160, 90)
$tf.Show(); 1..10 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
$winTarget = [pscustomobject]@{ Kind = 'window'; Index = 0; Exe = 'powershell.exe'; Title = $tf.Text; Hwnd = $tf.Handle; Key = ''; Label = ''; Short = '' }
# gfxcapture only delivers frames when the window changes: keep it changing like a meeting window.
$flip = New-Object System.Windows.Forms.Timer
$flip.Interval = 150
$flip.Add_Tick({ $tf.BackColor = if ($tf.BackColor.G -eq 160) { [System.Drawing.Color]::FromArgb(40, 90, 160) } else { [System.Drawing.Color]::FromArgb(40, 160, 90) } })
$flip.Start()
try {
    Check 'record start (probing first) -> q at Stop -> mux only after the final pass -> mp4, mkv deleted; UI never blocks' {
        $script:screenEncoder = $null; $script:toasts.Clear(); $script:feed.Clear(); $script:maxTickMs = 0
        $chkScreenRec.Checked = $true
        $wav = Join-Path $fixture 'Recording_ui.wav'
        New-TestWav $wav 12 -1
        $script:recordingSessionActive = $true
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Start-ScreenRecording -Target $winTarget -Dest $fixture -Stamp 'ui' -Wav $wav -AudioStartUtc ([DateTime]::UtcNow.AddSeconds(-0.5))
        Require ($sw.ElapsedMilliseconds -lt 300) ('Start-ScreenRecording blocked ' + $sw.ElapsedMilliseconds + ' ms')
        Require ($null -ne $script:screenRec -and $script:screenRec.State -eq 'probing') ('first use probes first, state ' + $script:screenRec.State)
        Require $screenTimer.Enabled 'the poll timer must run'
        $job = $script:screenRec
        Step-Until { $job.State -eq 'recording' -and $null -ne $job.StartUtc } 60 'recording with a parsed start time'
        Require ($allowed -contains $script:screenEncoder) 'encoder cached by the async probe'
        Require ([IO.Path]::GetFileName($job.Mkv) -eq 'Recording_ui_screen.mkv') ('mkv name ' + $job.Mkv)
        Require ($job.StartUtc -gt $job.LaunchUtc.AddSeconds(-1) -and $job.StartUtc -lt $job.LaunchUtc.AddSeconds(10)) 'start time is near the launch'
        $hold = [Diagnostics.Stopwatch]::StartNew(); Step-Until { $hold.Elapsed.TotalSeconds -gt 2 } 5 'some recording'
        $script:finalizing = $true   # the final pass is running
        $sw.Restart(); Request-ScreenStop
        Require ($sw.ElapsedMilliseconds -lt 300) ('Request-ScreenStop blocked ' + $sw.ElapsedMilliseconds + ' ms')
        Require ($null -eq $script:screenRec) 'active job cleared at Stop'
        Step-Until { $job.State -eq 'waitmux' } 7 'ffmpeg to quit after q'
        Require ($job.ExitCode -eq 0) ('ffmpeg exit after q: ' + $job.ExitCode)
        1..5 | ForEach-Object { Step-ScreenJobs; Start-Sleep -Milliseconds 50 }
        Require ($job.State -eq 'waitmux') 'mux must wait for the final transcript'
        # Spec 5.7: the mux also waits while the next recording runs or any final pass job runs.
        foreach ($flag in @('finalizing', 'recordingSessionActive', 'finalPassActive')) {
            $script:finalizing = $false; $script:recordingSessionActive = $false; $script:finalPassActive = $false
            Set-Variable -Scope Script -Name $flag -Value $true
            1..5 | ForEach-Object { Step-ScreenJobs; Start-Sleep -Milliseconds 50 }
            Require ($job.State -eq 'waitmux') ('mux started while ' + $flag + ' was true')
            Require (-not (Test-ScreenMuxAllowed)) ('Test-ScreenMuxAllowed true while ' + $flag + ' was true')
        }
        $script:finalizing = $false; $script:recordingSessionActive = $false; $script:finalPassActive = $false
        Require (Test-ScreenMuxAllowed) 'Test-ScreenMuxAllowed false with all three flags false'
        Step-Until { $script:screenJobs.Count -eq 0 } 60 'mux to finish'
        $mp4 = Join-Path $fixture 'Recording_ui.mp4'
        Require ([IO.File]::Exists($mp4)) ('no mp4; feed: ' + ($script:feed -join ' | '))
        Require (-not [IO.File]::Exists($job.Mkv)) 'mkv must be deleted after a good mux'
        $info = Get-MediaInfo $mp4
        Require ($info -match 'Video: h264' -and $info -match 'Audio: aac') ('mp4 streams: ' + $info)
        Require (@($script:feed | Where-Object { $_ -like ('Screen recording saved: *' + 'Recording_ui.mp4') }).Count -eq 1) ('feed: ' + ($script:feed -join ' | '))
        Require ($script:maxTickMs -lt 300) ('a tick took ' + $script:maxTickMs + ' ms')
        Require (-not $screenTimer.Enabled) 'timer stops when no job is left'
        Write-Output ('INFO max tick ' + $script:maxTickMs + ' ms; offset ' + $job.Offset + ' s')
    }

    Check 'mux failure keeps the mkv and removes the partial mp4' {
        $script:feed.Clear()
        $bad = Join-Path $fixture 'Recording_bad_screen.mkv'; [IO.File]::WriteAllText($bad, 'not a video')
        $wav = Join-Path $fixture 'Recording_bad.wav'; New-TestWav $wav 2 -1
        $job = New-ScreenJob -Target $winTarget -Dest $fixture -Stamp 'bad' -Wav $wav -AudioStartUtc ([DateTime]::UtcNow)
        $job.State = 'waitmux'; $job.StartUtc = $job.AudioStartUtc
        [void]$script:screenJobs.Add($job); $script:finalizing = $false
        Step-Until { $script:screenJobs.Count -eq 0 } 30 'failed mux to finish'
        Require ([IO.File]::Exists($bad)) 'mkv must be kept when the mux fails'
        Require (-not [IO.File]::Exists((Join-Path $fixture 'Recording_bad.mp4'))) 'no mp4 on failure'
        Require (-not [IO.File]::Exists($job.Part)) 'partial mp4 removed'
        Require (@($script:feed | Where-Object { $_ -like '*kept*Recording_bad_screen.mkv*' }).Count -eq 1) ('feed: ' + ($script:feed -join ' | '))
    }

    Check 'closing mid-recording: q/kill, keep the mkv, no mux' {
        $script:feed.Clear()
        $wav = Join-Path $fixture 'Recording_close.wav'; New-TestWav $wav 4 -1
        Start-ScreenRecording -Target $winTarget -Dest $fixture -Stamp 'close' -Wav $wav -AudioStartUtc ([DateTime]::UtcNow)
        $job = $script:screenRec
        Step-Until { $job.State -eq 'recording' -and $null -ne $job.StartUtc } 30 'recording'
        Start-Sleep -Milliseconds 1200
        $procId = $job.Runner.Id
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Stop-ScreenRecording -Closing
        Require ($sw.ElapsedMilliseconds -lt 3000) ('closing took ' + $sw.ElapsedMilliseconds + ' ms')
        Require ($script:screenJobs.Count -eq 0 -and $null -eq $script:screenRec -and -not $screenTimer.Enabled) 'jobs cleared'
        $gone = $false; 1..30 | ForEach-Object { if (-not $gone) { if (-not (Get-Process -Id $procId -ErrorAction SilentlyContinue)) { $gone = $true } else { Start-Sleep -Milliseconds 100 } } }
        Require $gone 'ffmpeg still running after close'
        Require ([IO.File]::Exists($job.Mkv)) 'mkv must be left behind'
        Require (-not [IO.File]::Exists((Join-Path $fixture 'Recording_close.mp4'))) 'no mux at close'
        Require ((Get-MediaInfo $job.Mkv) -match 'Video: h264') 'kept mkv is playable'
    }

    Check 'static window with the keepalive (ruling 22): q exits gracefully, the mp4 ends on the final image' {
        $flip.Stop(); $script:feed.Clear(); $script:maxTickMs = 0
        $tf.BackColor = [System.Drawing.Color]::FromArgb(30, 120, 200)
        1..5 | ForEach-Object { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
        $wav = Join-Path $fixture 'Recording_static.wav'; New-TestWav $wav 12 -1
        Start-ScreenRecording -Target $winTarget -Dest $fixture -Stamp 'static' -Wav $wav -AudioStartUtc ([DateTime]::UtcNow)
        $job = $script:screenRec
        Step-Until { $job.State -eq 'recording' -and $null -ne $job.StartUtc } 30 'recording'
        Require ($job.Hwnd -eq $tf.Handle) 'the job must hold the live window handle'
        Require ($job.Log -match 'gfxcapture=hwnd=' + $tf.Handle.ToInt64()) 'gfxcapture must target the hwnd'
        $hold = [Diagnostics.Stopwatch]::StartNew(); Step-Until { $hold.Elapsed.TotalSeconds -gt 1 } 5 'blue frames'
        $tf.BackColor = [System.Drawing.Color]::FromArgb(200, 60, 60)   # the final image, then nothing changes
        $hold.Restart(); Step-Until { $hold.Elapsed.TotalSeconds -gt 6.5 } 10 'a static stretch longer than the 5 s keepalive'
        Request-ScreenStop
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Step-Until { $job.State -ne 'stopping' } 10 'ffmpeg to quit'
        Require (-not $job.Killed -and $job.ExitCode -eq 0 -and $sw.Elapsed.TotalSeconds -lt 5) ('not graceful: ' + $sw.Elapsed.TotalSeconds + ' s, killed=' + $job.Killed + ', exit ' + $job.ExitCode)
        Write-Output ('INFO static window: q honoured after ' + [Math]::Round($sw.Elapsed.TotalSeconds, 2) + ' s')
        Step-Until { $script:screenJobs.Count -eq 0 } 30 'the mux'
        $mp4 = Join-Path $fixture 'Recording_static.mp4'
        Require ([IO.File]::Exists($mp4)) ('no mp4; feed: ' + ($script:feed -join ' | '))
        $frames = [int][regex]::Match((Invoke-Ff ('-hide_banner -i "' + $mp4 + '" -map 0:v -f null -')).Err, 'frame=\s*(\d+)').Groups[1].Value
        Require ($frames -ge 3) ('only ' + $frames + ' frames (first, final image, keepalive)')
        $png = Join-Path $fixture 'static_last.png'
        [void](Invoke-Ff ('-hide_banner -loglevel error -y -i "' + $mp4 + '" -update 1 "' + $png + '"'))
        $bmp = New-Object System.Drawing.Bitmap($png)
        try { $px = $bmp.GetPixel([int]($bmp.Width / 2), [int]($bmp.Height / 2)) } finally { $bmp.Dispose() }
        Require ($px.R -gt 150 -and $px.B -lt 110) ('last frame is not the final image: ' + $px)
        Require ($script:maxTickMs -lt 300) ('a tick took ' + $script:maxTickMs + ' ms')
        Write-Output ('INFO static window mp4: ' + $frames + ' frames, last pixel ' + $px.R + ',' + $px.G + ',' + $px.B)
    }

    Check 'window that still does not repaint: ended after 5 s with the honest feed line' {
        $script:feed.Clear()
        $wav = Join-Path $fixture 'Recording_stuck.wav'; New-TestWav $wav 10 -1
        Start-ScreenRecording -Target $winTarget -Dest $fixture -Stamp 'stuck' -Wav $wav -AudioStartUtc ([DateTime]::UtcNow)
        $job = $script:screenRec
        Step-Until { $job.State -eq 'recording' -and $null -ne $job.StartUtc } 30 'recording'
        $job.Hwnd = [IntPtr]::Zero   # no keepalive: stands in for a window that ignores the repaint
        Start-Sleep -Milliseconds 1200
        Request-ScreenStop
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Step-Until { $job.State -ne 'stopping' } 10 'the 5 s kill'
        Require ($sw.Elapsed.TotalSeconds -ge 4.5 -and $job.Killed) ('left stopping after ' + $sw.Elapsed.TotalSeconds + ' s, killed=' + $job.Killed)
        Step-Until { $script:screenJobs.Count -eq 0 } 30 'the job to finish'
        $line = '[warning] Hindi gumalaw ang window ' + [char]0x2014 + ' maaaring kulang ang huling bahagi ng screen recording'
        Require (@($script:feed | Where-Object { $_ -eq $line }).Count -eq 1) ('feed: ' + ($script:feed -join ' | '))
        $outcome = @($script:feed | Where-Object { $_ -like 'Screen recording saved:*' -or $_ -like '*is kept:*' -or $_ -like '*produced no video*' })
        Require ($outcome.Count -eq 1) ('one outcome line expected, feed: ' + ($script:feed -join ' | '))
        Write-Output ('INFO stuck window outcome: ' + $outcome[0])
        $flip.Start()
    }

    Check 'early exit with frames but no parsed start: kept and muxed at the launch time (ruling 23)' {
        $script:feed.Clear()
        $wav = Join-Path $fixture 'Recording_early.wav'; New-TestWav $wav 4 -1
        $job = New-ScreenJob -Target $winTarget -Dest $fixture -Stamp 'early' -Wav $wav -AudioStartUtc ([DateTime]::UtcNow.AddSeconds(-1))
        New-TestMkv $job.Mkv 2
        $r = New-Object AudioEngine.ProcRunner
        Require ($r.StartWithInput((Join-Path $env:WINDIR 'System32\cmd.exe'), '/c exit 1', $fixture)) $r.Error
        $job.Runner = $r; $job.LaunchUtc = [DateTime]::UtcNow; $job.State = 'recording'   # StartUtc stays $null
        [void]$script:screenJobs.Add($job); $script:screenRec = $job
        Step-Until { $job.State -ne 'recording' } 10 'the early exit'
        Require ($job.State -eq 'exited' -and [IO.File]::Exists($job.Mkv)) ('state ' + $job.State + '; feed: ' + ($script:feed -join ' | '))
        Request-ScreenStop
        Step-Until { $script:screenJobs.Count -eq 0 } 30 'the mux'
        Require ([IO.File]::Exists((Join-Path $fixture 'Recording_early.mp4'))) ('no mp4; feed: ' + ($script:feed -join ' | '))
        Require (@($script:feed | Where-Object { $_ -like '*aligned to the launch time*' }).Count -eq 1) 'launch-time fallback not reported'
    }

    Check 'empty mkv = Matroska header without a cluster; anything else goes to the mux' {
        $full = Join-Path $fixture 'full.mkv'; New-TestMkv $full 1
        $bytes = [IO.File]::ReadAllBytes($full); $cut = -1
        for ($i = 0; $i + 3 -lt $bytes.Length; $i++) { if ($bytes[$i] -eq 0x1F -and $bytes[$i + 1] -eq 0x43 -and $bytes[$i + 2] -eq 0xB6 -and $bytes[$i + 3] -eq 0x75) { $cut = $i; break } }
        Require ($cut -gt 0) 'no cluster in a real mkv'
        $head = Join-Path $fixture 'head.mkv'; [IO.File]::WriteAllBytes($head, $bytes[0..($cut - 1)])
        $text = Join-Path $fixture 'text.mkv'; [IO.File]::WriteAllText($text, 'not a video')
        Require (-not (Test-ScreenMkvEmpty $full)) 'a real mkv is not empty'
        Require (Test-ScreenMkvEmpty $head) ('a header-only mkv (' + $cut + ' bytes) is empty')
        Require (-not (Test-ScreenMkvEmpty $text)) 'an unknown file is not treated as empty (the mux decides and keeps it)'
        Require (Test-ScreenMkvEmpty (Join-Path $fixture 'missing.mkv')) 'a missing file is empty'
    }

    Check 'real ddagrab capture of the primary monitor: q, exit 0, playable (deleted after, ruling 17)' {
        $primary = [Array]::IndexOf([System.Windows.Forms.Screen]::AllScreens, [System.Windows.Forms.Screen]::PrimaryScreen)
        $mon = [pscustomobject]@{ Kind = 'monitor'; Index = $primary; Exe = ''; Title = ''; Hwnd = [IntPtr]::Zero; Key = 'monitor:0'; Label = 'Main monitor'; Short = 'Main monitor' }
        $mkv = Join-Path $fixture 'dda_screen.mkv'
        $r = New-Object AudioEngine.ProcRunner
        try {
            Require ($r.StartWithInput($ffmpeg, (Get-ScreenRecordArgs -Target $mon -Encoder $script:chosenEncoder -OutPath $mkv), $fixture)) $r.Error
            $launch = [DateTime]::UtcNow
            $err = ''; $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.Elapsed.TotalSeconds -lt 2.5 -and -not $r.HasExited) { Start-Sleep -Milliseconds 100; $err += $r.DrainError() }
            Require (-not $r.HasExited) ('ddagrab ended early: ' + $err + $r.DrainError())
            Require ($r.WriteInput('q')) 'q not written'
            $sw.Restart(); while (-not $r.HasExited -and $sw.Elapsed.TotalSeconds -lt 5) { Start-Sleep -Milliseconds 25 }
            $err += $r.DrainError()
            Require ($r.HasExited -and $r.ExitCode -eq 0) ('exit ' + $r.ExitCode + ': ' + $err)
            $st = Get-ScreenStartUtc $err
            Require ($null -ne $st -and $st -gt $launch.AddSeconds(-1) -and $st -lt $launch.AddSeconds(5)) ('wall-clock start ' + $st + ' vs launch ' + $launch.ToString('o'))
            Require ((Get-MediaInfo $mkv) -match 'Video: h264') 'dda mkv not playable'
        } finally { $r.Kill(); $r.Dispose(); Remove-Item -LiteralPath $mkv -Force -ErrorAction SilentlyContinue }
    }
} finally {
    try { Stop-ScreenRecording -Closing } catch { }
    $flip.Stop(); $flip.Dispose()
    $tf.Close(); $tf.Dispose()
}

Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
Write-Output ('SCREEN RECORD RESULT {0} passed, {1} failed' -f $script:pass, $script:fail)
if ($script:fail) { exit 1 }
