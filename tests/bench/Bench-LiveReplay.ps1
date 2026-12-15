<#
.SYNOPSIS
  Live v2 replay benchmark and Goal 1 judge (spec section 6, plan Task 5).

.DESCRIPTION
  Replay mode: plays 16 kHz mono 16-bit WAV pieces at 1x wall clock through the real
  LiveTranscriber, a real whisper-server (shipped arguments, VAD) and a LiveStore, then
  prints one BENCH line and a GOAL1 line.
    -Wav <path>             the whole file
    -Wav <path>@<from>      from <from> seconds to the end
    -Wav <path>@<from>-<to> from <from> to <to> seconds
    Several pieces: pass an array (-Wav a,b) when calling the script in process, or separate
    them with ";" in one -Wav value (needed with powershell -File, which passes strings).
  Pieces play in order with 1 s of silence between them; -Repeat plays the whole list that
  many times (also 1 s of silence between repeats).
  Outputs go to test-results\bench\<yyyyMMdd-HHmmss>-<label>\ (live-metrics.csv,
  transcript.md, summary.json, server.log). The LiveStore pointer file is in that folder
  too. No audio is written anywhere.

  -AnalyzeCsv <path>: no replay. Reads any v2 live-metrics.csv and prints the BENCH line
  (without the jitter part) and the GOAL1 line.

  -SelfTest: checks the percentile method and the CSV analysis.

  Percentiles (pinned): the median of an even count is the mean of the two middle values;
  p95/p99 are nearest-rank, sorted[ceil(p/100*n)-1].
  pauseToCommit, <=4s and flat use only rows with forced=0; note rows are skipped.
  Flat: with >= 20 min of audio, the median pauseToCommitMs of rows ending in the last
  10 min minus that of the first 10 min; with less, last third minus first third.
  Goal 1: firstText median <= 2000, pauseToCommit median <= 2000 and p95 <= 4000,
  |flat| <= 1000 (ms).
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [string[]]$Wav,
    [int]$Repeat = 1,
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs\AI Transcriber Studio'),
    [string]$Model = 'small',
    [int]$Threads = 0,
    [int]$PauseMs = 600,
    [int]$MaxUtteranceMs = 8000,
    [int]$PartialMs = 1000,
    [string]$Language = 'taglish',
    [string]$Label = 'bench',
    [switch]$SelfTest,
    [string]$AnalyzeCsv
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$benchRoot = Join-Path $root 'test-results\bench'
$inv = [Globalization.CultureInfo]::InvariantCulture
$Rate = 16000
$Delta = [string][char]0x0394

# ------------------------------------------------------------------ statistics

function Get-Median {
    param([double[]]$Values)
    if ($null -eq $Values -or $Values.Count -eq 0) { return $null }
    $s = [double[]]$Values.Clone(); [Array]::Sort($s)
    $n = $s.Count
    if ($n % 2 -eq 1) { return $s[($n - 1) / 2] }
    return ($s[$n / 2 - 1] + $s[$n / 2]) / 2.0
}

# Nearest-rank: sorted[ceil(p/100*n)-1].
function Get-Percentile {
    param([double[]]$Values, [double]$Percent)
    if ($null -eq $Values -or $Values.Count -eq 0) { return $null }
    $s = [double[]]$Values.Clone(); [Array]::Sort($s)
    $n = $s.Count
    $i = [int][Math]::Ceiling(($Percent * $n) / 100.0) - 1
    if ($i -lt 0) { $i = 0 }
    if ($i -gt $n - 1) { $i = $n - 1 }
    return $s[$i]
}

# Data rows of a v2 live-metrics.csv (note rows, with an empty utteranceEndSample, are skipped).
function Read-MetricsCsv {
    param([string]$Path)
    $all = [IO.File]::ReadAllLines($Path)
    if ($all.Count -eq 0) { throw 'empty metrics file' }
    $head = $all[0].Trim([char]0xFEFF).Split(',')
    $ix = @{}
    for ($i = 0; $i -lt $head.Count; $i++) { $ix[$head[$i].Trim()] = $i }
    foreach ($need in 'utteranceEndSample', 'firstTextDelayMs', 'pauseToCommitMs', 'forced') {
        if (-not $ix.ContainsKey($need)) { throw "not a v2 live-metrics.csv: column '$need' is missing" }
    }
    # A field of the current row ($f) as a number; -1 when it is missing or empty.
    $num = {
        param($name)
        $k = $ix[$name]
        if ($k -ge $f.Count -or $f[$k].Trim() -eq '') { return [double]-1 }
        return [double]::Parse($f[$k].Trim(), $inv)
    }
    $rows = New-Object System.Collections.ArrayList
    for ($r = 1; $r -lt $all.Count; $r++) {
        $line = $all[$r]
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $f = $line.Split(',')
        $end = if ($f.Count -gt $ix.utteranceEndSample) { $f[$ix.utteranceEndSample].Trim() } else { '' }
        if ($end -eq '') { continue }
        [void]$rows.Add([pscustomobject]@{
            EndSample     = [long]::Parse($end, $inv)
            FirstText     = (& $num 'firstTextDelayMs')
            PauseToCommit = (& $num 'pauseToCommitMs')
            Forced        = ((& $num 'forced') -eq 1)
        })
    }
    return $rows.ToArray()
}

function Get-BenchStats {
    param($Rows)
    $rows = @($Rows)
    $first = [double[]]@($rows | Where-Object { $_.FirstText -ge 0 } | ForEach-Object { $_.FirstText })
    $unforced = @($rows | Where-Object { -not $_.Forced -and $_.PauseToCommit -ge 0 })
    $pause = [double[]]@($unforced | ForEach-Object { $_.PauseToCommit })
    $forced = @($rows | Where-Object { $_.Forced })
    $forcedPause = [double[]]@($forced | Where-Object { $_.PauseToCommit -ge 0 } | ForEach-Object { $_.PauseToCommit })
    $total = [long]0
    foreach ($r in $rows) { if ($r.EndSample -gt $total) { $total = $r.EndSample } }
    $tenMin = [long](10 * 60 * $Rate)
    if ($total -ge 2 * $tenMin) { $firstTo = $tenMin; $lastFrom = $total - $tenMin; $flatMode = '10min' }
    else { $firstTo = [long]($total / 3); $lastFrom = [long]($total * 2 / 3); $flatMode = 'thirds' }
    $flatFirst = [double[]]@($unforced | Where-Object { $_.EndSample -le $firstTo } | ForEach-Object { $_.PauseToCommit })
    $flatLast = [double[]]@($unforced | Where-Object { $_.EndSample -gt $lastFrom } | ForEach-Object { $_.PauseToCommit })
    $mFirst = Get-Median $flatFirst; $mLast = Get-Median $flatLast
    $flat = if ($null -ne $mFirst -and $null -ne $mLast) { $mLast - $mFirst } else { $null }
    return [pscustomobject]@{
        Rows             = $rows.Count
        AudioSec         = $total / [double]$Rate
        FirstTextMedian  = (Get-Median $first)
        FirstTextP95     = (Get-Percentile $first 95)
        Unforced         = $unforced.Count
        PauseMedian      = (Get-Median $pause)
        PauseP95         = (Get-Percentile $pause 95)
        Within4s         = @($pause | Where-Object { $_ -le 4000 }).Count
        Forced           = $forced.Count
        ForcedMedian     = (Get-Median $forcedPause)
        FlatMode         = $flatMode
        FlatFirstMedian  = $mFirst
        FlatLastMedian   = $mLast
        FlatDelta        = $flat
    }
}

function Format-Ms {
    param($Value, [switch]$Signed)
    if ($null -eq $Value) { return 'n/a' }
    $r = [Math]::Round([double]$Value, [MidpointRounding]::AwayFromZero)
    $t = $r.ToString('0', $inv)
    if ($Signed -and $r -gt 0) { $t = '+' + $t }
    return $t
}

function Format-BenchLine {
    param([string]$Name, [string]$ThreadText, $Stats, $LateP99)
    $s = $Stats
    $line = 'BENCH {0} t={1} firstText med {2} p95 {3} | pauseToCommit med {4} p95 {5} | <=4s {6}/{7} | forced {8} med {9} | flat {10} {11}' -f `
        $Name, $ThreadText, (Format-Ms $s.FirstTextMedian), (Format-Ms $s.FirstTextP95), (Format-Ms $s.PauseMedian), (Format-Ms $s.PauseP95),
        $s.Within4s, $s.Unforced, $s.Forced, (Format-Ms $s.ForcedMedian), $Delta, (Format-Ms $s.FlatDelta -Signed)
    if ($PSBoundParameters.ContainsKey('LateP99')) { $line += ' | late p99 ' + (Format-Ms $LateP99) }
    return $line
}

# The Goal 1 limits that fail (empty = pass).
function Get-Goal1Misses {
    param($Stats)
    $m = New-Object System.Collections.ArrayList
    $s = $Stats
    if ($null -eq $s.FirstTextMedian) { [void]$m.Add('firstText med n/a') }
    elseif ($s.FirstTextMedian -gt 2000) { [void]$m.Add('firstText med ' + (Format-Ms $s.FirstTextMedian) + ' > 2000') }
    if ($null -eq $s.PauseMedian) { [void]$m.Add('pauseToCommit med n/a') }
    elseif ($s.PauseMedian -gt 2000) { [void]$m.Add('pauseToCommit med ' + (Format-Ms $s.PauseMedian) + ' > 2000') }
    if ($null -eq $s.PauseP95) { [void]$m.Add('pauseToCommit p95 n/a') }
    elseif ($s.PauseP95 -gt 4000) { [void]$m.Add('pauseToCommit p95 ' + (Format-Ms $s.PauseP95) + ' > 4000') }
    if ($null -eq $s.FlatDelta) { [void]$m.Add('flat n/a') }
    elseif ([Math]::Abs($s.FlatDelta) -gt 1000) { [void]$m.Add('flat ' + (Format-Ms $s.FlatDelta -Signed) + ' outside +-1000') }
    return $m.ToArray()
}

function Format-Goal1Line {
    param($Stats)
    $m = @(Get-Goal1Misses $Stats)
    if ($m.Count -eq 0) { return 'GOAL1 PASS' }
    return 'GOAL1 MISS ' + ($m -join '; ')
}

# ------------------------------------------------------------------ self-test

if ($SelfTest) {
    $fails = New-Object System.Collections.ArrayList
    function Assert-Equal($name, $expected, $actual) {
        if ($null -eq $actual -or [double]$expected -ne [double]$actual) { [void]$fails.Add("$name expected $expected got $actual") }
    }
    $v = 1..20
    Assert-Equal '1..20 median' 10.5 (Get-Median $v)
    Assert-Equal '1..20 p95' 19 (Get-Percentile $v 95)
    Assert-Equal '@(5) median' 5 (Get-Median @(5))
    Assert-Equal '@(5) p95' 5 (Get-Percentile @(5) 95)
    Assert-Equal '1..4 median' 2.5 (Get-Median @(1, 2, 3, 4))
    Assert-Equal '1..4 p95' 4 (Get-Percentile @(1, 2, 3, 4) 95)

    $dir = Join-Path $benchRoot ('selftest-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($dir)
    try {
        $csv = Join-Path $dir 'live-metrics.csv'
        $lines = @(
            'utteranceEndSample,commitDelayMs,firstTextDelayMs,engine,audioSec,serverMs,queueWaitMs,partialsSkipped,pauseToCommitMs,forced,note',
            '160000,900,800,local,2.00,300,0,0,1000,0,',
            '320000,4100,900,local,2.00,300,0,1,4000,0,',
            '400000,9500,700,local,8.00,300,0,0,9000,1,',
            ',,,local,,,,,,,warning shown; lag 5 s',
            '480000,4200,1000,local,2.00,300,0,0,4001,0,'
        )
        [IO.File]::WriteAllText($csv, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
        $rows = @(Read-MetricsCsv $csv)
        Assert-Equal 'data rows (note row skipped)' 4 $rows.Count
        $s = Get-BenchStats $rows
        Assert-Equal '<=4s count' 2 $s.Within4s
        Assert-Equal '<=4s of' 3 $s.Unforced
        Assert-Equal 'forced count' 1 $s.Forced
        Assert-Equal 'forced median' 9000 $s.ForcedMedian
        Assert-Equal 'pauseToCommit p95' 4001 $s.PauseP95

        $out = @(& powershell -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -AnalyzeCsv $csv -Label selftest 2>&1 | ForEach-Object { [string]$_ })
        $bench = @($out | Where-Object { $_ -like 'BENCH *' })
        $goalIndex = -1
        for ($i = 0; $i -lt $out.Count; $i++) { if ($out[$i] -like 'GOAL1 *') { $goalIndex = $i; break } }
        if ($bench.Count -ne 1) { [void]$fails.Add('AnalyzeCsv printed no BENCH line: ' + ($out -join ' | ')) }
        elseif ($goalIndex -lt 0 -or $out[$goalIndex] -notlike 'GOAL1 MISS*') { [void]$fails.Add('AnalyzeCsv did not print GOAL1 MISS: ' + ($out -join ' | ')) }
        elseif ([Array]::IndexOf($out, $bench[0]) -gt $goalIndex) { [void]$fails.Add('GOAL1 came before BENCH') }
        elseif ($bench[0] -like '*late p99*') { [void]$fails.Add('AnalyzeCsv BENCH line has a jitter part: ' + $bench[0]) }
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    if ($fails.Count -eq 0) { 'SELFTEST PASS'; exit 0 }
    foreach ($f in $fails) { "FAIL $f" }
    'SELFTEST FAIL'
    exit 1
}

# ------------------------------------------------------------------ analyze a CSV

if ($AnalyzeCsv) {
    $rows = @(Read-MetricsCsv $AnalyzeCsv)
    $stats = Get-BenchStats $rows
    $t = if ($Threads -gt 0) { [string]$Threads } else { '?' }
    $name = if ($PSBoundParameters.ContainsKey('Label')) { $Label } else { [IO.Path]::GetFileName([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($AnalyzeCsv))) }
    Format-BenchLine -Name $name -ThreadText $t -Stats $stats
    Format-Goal1Line $stats
    exit 0
}

# ------------------------------------------------------------------ replay

if (-not $Wav -or $Wav.Count -eq 0) { throw 'Give -Wav <path>[@from[-to]] (one or more), -AnalyzeCsv <path> or -SelfTest.' }
if ($Repeat -lt 1) { throw '-Repeat must be 1 or more.' }

# 16 kHz mono 16-bit PCM samples of one WAV, from FromSec to ToSec (ToSec <= 0 = to the end).
function Read-WavPcm {
    param([string]$Path, [double]$FromSec, [double]$ToSec)
    $leaf = [IO.Path]::GetFileName($Path)
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $br = New-Object IO.BinaryReader($fs)
        $ascii = [Text.Encoding]::ASCII
        if ($ascii.GetString($br.ReadBytes(4)) -ne 'RIFF') { throw "$leaf is not a RIFF file" }
        [void]$br.ReadUInt32()
        if ($ascii.GetString($br.ReadBytes(4)) -ne 'WAVE') { throw "$leaf is not a WAVE file" }
        $fmtOk = $false; $data = $null
        while ($fs.Position + 8 -le $fs.Length) {
            $id = $ascii.GetString($br.ReadBytes(4)); $len = [long]$br.ReadUInt32()
            $left = $fs.Length - $fs.Position
            if ($id -eq 'fmt ') {
                $format = $br.ReadUInt16(); $channels = $br.ReadUInt16(); $rate = $br.ReadUInt32()
                [void]$br.ReadUInt32(); [void]$br.ReadUInt16(); $bits = $br.ReadUInt16()
                if (($format -ne 1 -and $format -ne 0xFFFE) -or $channels -ne 1 -or $rate -ne 16000 -or $bits -ne 16) {
                    throw "$leaf must be 16 kHz mono 16-bit PCM (format $format, $channels ch, $rate Hz, $bits bit)"
                }
                $fmtOk = $true
                $fs.Position += ($len - 16)
            } elseif ($id -eq 'data') {
                if ($len -eq 0 -or $len -gt $left) { $len = $left }
                $data = $br.ReadBytes([int]$len)
                break
            } else {
                $fs.Position += $len
            }
            if ($len % 2 -eq 1 -and $fs.Position -lt $fs.Length) { $fs.Position += 1 }
        }
        if (-not $fmtOk) { throw "$leaf has no fmt chunk" }
        if ($null -eq $data) { throw "$leaf has no data chunk" }
    } finally { $fs.Dispose() }
    $n = [int]($data.Length / 2)
    $from = [int][Math]::Min($n, [Math]::Max(0, [Math]::Round($FromSec * $Rate)))
    $to = if ($ToSec -gt 0) { [int][Math]::Min($n, [Math]::Round($ToSec * $Rate)) } else { $n }
    if ($to -le $from) { throw "$leaf has no audio between $FromSec s and $ToSec s" }
    $pcm = New-Object 'int16[]' ($to - $from)
    [Buffer]::BlockCopy($data, $from * 2, $pcm, 0, ($to - $from) * 2)
    return , $pcm
}

# --- build the replay PCM
$pieces = New-Object System.Collections.ArrayList
foreach ($spec in @($Wav | ForEach-Object { $_ -split ";" } | Where-Object { $_.Trim() })) {
    $m = [regex]::Match($spec, '^(?<p>.+?)@(?<f>\d+(?:\.\d+)?)(?:-(?<t>\d+(?:\.\d+)?))?$')
    $path = $spec; $from = 0.0; $to = 0.0
    if ($m.Success) {
        $path = $m.Groups['p'].Value
        $from = [double]::Parse($m.Groups['f'].Value, $inv)
        if ($m.Groups['t'].Success) { $to = [double]::Parse($m.Groups['t'].Value, $inv) }
    }
    $full = [IO.Path]::GetFullPath($path)
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "WAV not found: $path" }
    $pcm = Read-WavPcm -Path $full -FromSec $from -ToSec $to
    [void]$pieces.Add([pscustomobject]@{ Name = [IO.Path]::GetFileName($full); FromSec = $from; ToSec = $to; Pcm = $pcm })
}
$silence = $Rate
$count = $pieces.Count * $Repeat
$total = (($pieces | ForEach-Object { [long]$_.Pcm.Length } | Measure-Object -Sum).Sum * $Repeat) + [long]$silence * ($count - 1)
if ($total -gt [int]::MaxValue) { throw 'replay too long' }
$replay = New-Object 'int16[]' ([int]$total)
$joins = New-Object System.Collections.ArrayList
$pos = 0
for ($r = 0; $r -lt $Repeat; $r++) {
    foreach ($p in $pieces) {
        if ($pos -gt 0) { $pos += $silence; [void]$joins.Add($pos) }
        [Array]::Copy($p.Pcm, 0, $replay, $pos, $p.Pcm.Length)
        $pos += $p.Pcm.Length
    }
}
foreach ($p in $pieces) { $p.Pcm = $null }
$audioSec = $total / [double]$Rate

# --- compile the AudioEngine block and the bench types
$uiPath = Join-Path $root 'resources\Transcriber-UI.ps1'
$source = [IO.File]::ReadAllText($uiPath)
[void][IO.Directory]::CreateDirectory($benchRoot)
if (-not ([Management.Automation.PSTypeName]'AudioEngine.LiveTranscriber').Type) {
    $match = [regex]::Match($source, "Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
    if (-not $match.Success) { throw 'AudioEngine block not found in Transcriber-UI.ps1' }
    $engineDll = Join-Path $benchRoot 'AudioEngine.Bench.dll'
    try { if (Test-Path -LiteralPath $engineDll) { Remove-Item -LiteralPath $engineDll -Force } }
    catch { $engineDll = Join-Path $benchRoot ('AudioEngine.Bench-' + [guid]::NewGuid().ToString('N') + '.dll') }
    Add-Type -TypeDefinition $match.Groups[1].Value -OutputAssembly $engineDll
    Add-Type -Path $engineDll
} else {
    $engineDll = [AudioEngine.LiveTranscriber].Assembly.Location
}
if (-not ([Management.Automation.PSTypeName]'LiveBench.BenchAudio').Type) {
Add-Type -ReferencedAssemblies $engineDll -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;

namespace LiveBench
{
    // Serves the PCM at 1x wall clock from Begin(): Available = min(len, elapsedMs*16).
    public sealed class BenchAudio : AudioEngine.ILiveAudio
    {
        readonly short[] _pcm;
        readonly Stopwatch _sw = new Stopwatch();
        public BenchAudio(short[] pcm) { _pcm = pcm; }
        public void Begin() { _sw.Start(); }
        public long Length { get { return _pcm.Length; } }
        public long Available
        {
            get { long a = _sw.ElapsedMilliseconds * 16L; return a > _pcm.Length ? _pcm.Length : a; }
        }
        public bool Ended { get { return Available == _pcm.Length; } }
        public int Read(long from, short[] dst, int count)
        {
            long av = Available;
            if (from < 0 || count <= 0 || from >= av) return 0;
            int n = (int)Math.Min(Math.Min((long)count, av - from), (long)dst.Length);
            Array.Copy(_pcm, from, dst, 0, n);
            return n;
        }
    }

    // A normal-priority thread sleeps 20 ms per loop and records how late each wake-up is (ms).
    public sealed class JitterProbe
    {
        readonly List<double> _late = new List<double>();
        readonly object _lock = new object();
        Thread _t;
        volatile bool _stop;

        public void Start()
        {
            _t = new Thread(Run);
            _t.IsBackground = true;
            _t.Priority = ThreadPriority.Normal;
            _t.Name = "JitterProbe";
            _t.Start();
        }

        void Run()
        {
            Stopwatch sw = Stopwatch.StartNew();
            while (!_stop)
            {
                long t0 = sw.ElapsedTicks;
                Thread.Sleep(20);
                double ms = (sw.ElapsedTicks - t0) * 1000.0 / Stopwatch.Frequency - 20.0;
                lock (_lock) _late.Add(ms > 0 ? ms : 0.0);
            }
        }

        public double[] Stop()
        {
            _stop = true;
            if (_t != null) _t.Join(2000);
            lock (_lock) return _late.ToArray();
        }
    }
}
'@
}

# --- the app's own helpers, taken from the UI script's AST
$tokens = $null; $parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($uiPath, [ref]$tokens, [ref]$parseErrors)
foreach ($fn in 'ConvertTo-CmdArg', 'Get-FreeLoopbackPort', 'Get-LiveServerArgs', 'Get-LiveServerThreads', 'Get-LiveLanguageLabel') {
    $node = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | Where-Object Name -eq $fn | Select-Object -First 1
    if ($null -eq $node) { throw "function $fn not found in Transcriber-UI.ps1" }
    . ([scriptblock]::Create($node.Extent.Text))
}
$vadMatch = [regex]::Match($source, "\`$script:LiveVadFile\s*=\s*'([^']+)'")
$capMatch = [regex]::Match($source, '\$script:LiveThreadsAutoCap\s*=\s*(\d+)')
if (-not $vadMatch.Success -or -not $capMatch.Success) { throw 'LiveVadFile or LiveThreadsAutoCap not found in Transcriber-UI.ps1' }
$script:LiveThreadsAutoCap = [int]$capMatch.Groups[1].Value
$vadFile = $vadMatch.Groups[1].Value

if ($Threads -le 0) {
    # Same rule as the app: Threads = min(12, physical cores - 1), then the LiveThreads auto cap.
    $appThreads = 4
    try {
        $cores = (Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property NumberOfCores -Sum).Sum
        if ($cores -gt 0) { $appThreads = [Math]::Max(1, [Math]::Min(12, $cores - 1)) }
        else { $appThreads = [Math]::Max(1, [int]([Environment]::ProcessorCount / 2)) }
    } catch { $appThreads = [Math]::Max(1, [int]([Environment]::ProcessorCount / 2)) }
    $Threads = Get-LiveServerThreads -Threads $appThreads -Setting 0
}

$exe = Join-Path $InstallDir 'whisper-server.exe'
$modelPath = Join-Path $InstallDir ('ggml-' + $Model + '.bin')
$vadPath = Join-Path $InstallDir $vadFile
foreach ($f in $exe, $modelPath, $vadPath) { if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw ('missing in -InstallDir: ' + [IO.Path]::GetFileName($f)) } }

$safeLabel = ($Label -replace '[^A-Za-z0-9._-]', '_')
$outDir = Join-Path $benchRoot ((Get-Date).ToString('yyyyMMdd-HHmmss', $inv) + '-' + $safeLabel)
for ($k = 2; Test-Path -LiteralPath $outDir; $k++) { $outDir = Join-Path $benchRoot ((Get-Date).ToString('yyyyMMdd-HHmmss', $inv) + '-' + $safeLabel + '-' + $k) }
[void][IO.Directory]::CreateDirectory($outDir)
$metricsPath = Join-Path $outDir 'live-metrics.csv'
$serverLog = Join-Path $outDir 'server.log'
$utf8 = New-Object Text.UTF8Encoding($false)

$port = Get-FreeLoopbackPort
$serverArgs = Get-LiveServerArgs -ModelPath $modelPath -VadPath $vadPath -Port $port -Threads $Threads
"replay $Label : $([Math]::Round($audioSec, 1)) s of audio ($($pieces.Count) piece(s) x $Repeat), model $Model, threads $Threads, pause $PauseMs, max $MaxUtteranceMs, partial $PartialMs, language $Language"

$srv = New-Object AudioEngine.ProcRunner
$store = $null; $t = $null; $gate = $null; $probe = $null
try {
    if (-not $srv.Start($exe, $serverArgs, $InstallDir, $true)) { throw ('whisper-server did not start: ' + $srv.Error) }
    $client = New-Object AudioEngine.WhisperServerClient(('http://127.0.0.1:' + $port), 30000)
    $load = [Diagnostics.Stopwatch]::StartNew()
    while (-not $client.IsHealthy(500)) {
        if ($srv.HasExited) { throw ('whisper-server exited while loading: ' + $srv.DrainError()) }
        if ($load.ElapsedMilliseconds -gt 120000) { throw 'whisper-server did not answer /health within 120 s' }
        Start-Sleep -Milliseconds 200
    }
    $loadMs = $load.ElapsedMilliseconds

    $info = New-Object AudioEngine.LiveSessionInfo
    $info.StartLocal = [DateTime]::Now
    $info.Model = $Model
    $info.LanguageLabel = Get-LiveLanguageLabel $Language.ToLowerInvariant()
    $info.Engine = 'server'
    $info.MasterWav = ''
    $info.FinalTranscript = ''
    $store = New-Object AudioEngine.LiveStore($outDir, $info, (Join-Path $outDir 'current-session.json'))

    $o = New-Object AudioEngine.LiveOptions
    $o.LanguageMode = $Language.ToLowerInvariant()
    $o.Vocabulary = ''
    $o.PartialIntervalMs = $PartialMs
    $o.MaxUtteranceMs = $MaxUtteranceMs
    $o.PauseMs = $PauseMs
    $o.EngineName = 'local'
    $o.MetricsCsvPath = $metricsPath
    $o.StartLocal = $info.StartLocal

    $audio = New-Object LiveBench.BenchAudio(, $replay)
    $gate = New-Object AudioEngine.LiveBackendGate($client)
    $t = New-Object AudioEngine.LiveTranscriber($audio, $gate, $store, $o)
    $probe = New-Object LiveBench.JitterProbe
    $probe.Start()
    $wall = [Diagnostics.Stopwatch]::StartNew()
    $audio.Begin()
    $t.Start()
    $nextReport = 60
    while (-not $audio.Ended) {
        Start-Sleep -Milliseconds 500
        $text = $srv.DrainError() + $srv.DrainOutput()
        if ($text) { [IO.File]::AppendAllText($serverLog, $text, $utf8) }
        if ($srv.HasExited) { throw 'whisper-server exited during the replay' }
        $sec = $audio.Available / [double]$Rate
        if ($sec -ge $nextReport) {
            '  {0,6:0} / {1:0} s  queued {2}  delay {3:0.0} s  failures {4}' -f $sec, $audioSec, $t.QueuedCommits, $t.DelaySeconds, $t.ConsecutiveFailures
            $nextReport += 60
        }
    }
    $stopOk = $t.Stop(10000)
    $late = $probe.Stop(); $probe = $null
    $wallSec = $wall.Elapsed.TotalSeconds
    $skipped = $t.PartialsSkippedTotal
    $lastError = $t.LastError
    $store.Finish('', 'bench replay')
} finally {
    if ($null -ne $probe) { [void]$probe.Stop() }
    if ($null -ne $t) { try { [void]$t.Stop(0) } catch { }; try { $t.Dispose() } catch { } }
    if ($null -ne $gate) { try { $gate.Close() } catch { } }
    if ($null -ne $store) { try { $store.Dispose() } catch { } }
    try { $text = $srv.DrainError() + $srv.DrainOutput(); if ($text) { [IO.File]::AppendAllText($serverLog, $text, $utf8) } } catch { }
    $srv.Kill(); $srv.WaitForExit(5000); $srv.Dispose()
}

$rows = @(Read-MetricsCsv $metricsPath)
$stats = Get-BenchStats $rows
$lateP99 = Get-Percentile $late 99
$benchLine = Format-BenchLine -Name $Label -ThreadText ([string]$Threads) -Stats $stats -LateP99 $lateP99
$goalLine = Format-Goal1Line $stats

$summary = [ordered]@{
    label            = $Label
    model            = $Model
    threads          = $Threads
    pauseMs          = $PauseMs
    maxUtteranceMs   = $MaxUtteranceMs
    partialMs        = $PartialMs
    language         = $Language
    repeat           = $Repeat
    pieces           = @($pieces | ForEach-Object { [ordered]@{ name = $_.Name; fromSec = $_.FromSec; toSec = $_.ToSec } })
    silenceJoinsSec  = @($joins | ForEach-Object { [Math]::Round($_ / [double]$Rate, 3) })
    audioSec         = [Math]::Round($audioSec, 3)
    wallSec          = [Math]::Round($wallSec, 3)
    serverLoadMs     = $loadMs
    stopComplete     = [bool]$stopOk
    partialsSkipped  = $skipped
    lastError        = $lastError
    rows             = $stats.Rows
    firstTextMedianMs = $stats.FirstTextMedian
    firstTextP95Ms   = $stats.FirstTextP95
    pauseToCommitMedianMs = $stats.PauseMedian
    pauseToCommitP95Ms = $stats.PauseP95
    within4s         = $stats.Within4s
    unforced         = $stats.Unforced
    forced           = $stats.Forced
    forcedMedianMs   = $stats.ForcedMedian
    flatMode         = $stats.FlatMode
    flatFirstMedianMs = $stats.FlatFirstMedian
    flatLastMedianMs = $stats.FlatLastMedian
    flatDeltaMs      = $stats.FlatDelta
    lateP99Ms        = $lateP99
    lateSamples      = @($late).Count
    bench            = $benchLine
    goal1            = $goalLine
}
[IO.File]::WriteAllText((Join-Path $outDir 'summary.json'), ($summary | ConvertTo-Json -Depth 5), $utf8)
$benchLine
$goalLine
'output: ' + $outDir
