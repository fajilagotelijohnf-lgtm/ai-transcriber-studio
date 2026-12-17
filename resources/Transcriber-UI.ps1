<#
================================================================================
 AI TRANSCRIBER STUDIO  -  Premium Edition
================================================================================
 Rebuilt audio + transcription core. Key fixes vs. previous version:

  [1] DEVICE DETECTION
      PROPVARIANT was declared 16 bytes; the real struct is 24 on x64.
      IPropertyStore::GetValue overran the stack and nulled the adjacent COM
      pointer, throwing NullReferenceException that an empty `catch {}`
      swallowed -> the device list silently came back empty.
      Now marshalled through a correctly sized native buffer + PropVariantClear.

  [2] VU METERS
      IAudioMeterInformation on a *capture* endpoint reports 0.0 unless a
      capture stream is open on that device (measured). The mic meter therefore
      never moved. A lightweight monitor stream now drives the mic meter, and
      while recording the meters read the real captured samples.

  [3] CRASHES
      Process.Exited fires on a ThreadPool thread, and invoking a PowerShell
      scriptblock delegate from there kills the host outright (reproduced: exit
      code 2, handler never ran, so isProcessingChunk stayed $true and live
      transcription stopped after a single chunk).

      Marshalling the event onto the UI thread with SynchronizingObject is not
      enough: the callback still arrives through Control.MarshaledInvoke, and
      when the message pump dispatches it while the runspace is already running
      another scriptblock, the process dies with no error at all. Windows Error
      Reporting named the pair exactly - System.Management.Automation.Runtime /
      System.Windows.Forms.Control.MarshaledInvoke.

      No PowerShell scriptblock is attached to a Process event anywhere now.
      Child processes run through the ProcRunner class below, which buffers
      output using C# delegates, and PowerShell only polls it from the UI
      thread. A DoEvents pump is also latched (UiBusy) so it cannot re-enter
      itself and overflow the stack.

  [4] AUDIO QUALITY
      The old loop called GetBuffer once per 20 ms sleep and zero-padded when
      nothing was ready. Measured loss: 62.3% (mic) / 42.7% (loopback).
      Now every queued packet is drained, streams are mixed from bounded
      queues (never zero-padded), and downsampling runs through a 4th-order
      anti-alias filter instead of bare linear interpolation. Loss: ~1%.

  [5] TRANSCRIPT QUALITY
      -oj emits no per-token data, so the confidence/Levenshtein pass was dead
      code. Now uses -ojf, filters special tokens, and pins English-only
      models to -l en instead of -l auto.
================================================================================
#>

# Deliberately not StrictMode: a typo should not take down a running recording.
# Risky operations are wrapped in try/catch and surfaced in the UI instead.
$ErrorActionPreference = 'Continue'

# --- High-DPI + visual styles must be set before any control is created ------
try {
    Add-Type -Namespace Native -Name Dpi -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
'@ -ErrorAction SilentlyContinue
    [void][Native.Dpi]::SetProcessDPIAware()
} catch {}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
# Must be set before any control exists on this thread, otherwise it throws and
# Application.ThreadException never fires, letting handler faults kill the app.
try {
    [System.Windows.Forms.Application]::SetUnhandledExceptionMode(
        [System.Windows.Forms.UnhandledExceptionMode]::CatchException)
} catch { }

# --- Paths -------------------------------------------------------------------
$WhisperDir = Split-Path -Parent $PSCommandPath
$WhisperExe = Join-Path $WhisperDir 'whisper-cli.exe'
$AppDataDir = Join-Path $env:APPDATA 'AITranscriberStudio'
$SettingsPath = Join-Path $AppDataDir 'settings.json'
if (-not (Test-Path $AppDataDir)) { [void](New-Item -ItemType Directory -Path $AppDataDir -Force) }

# --- One window per user -------------------------------------------------------
# A second window would run startup recovery on sessions the first one still owns and rewrite
# pending-save.json with only its own entries. So there is one window per set of data folders
# (settings and pending saves in APPDATA; the pointer, app.log and the Cloud key in LOCALAPPDATA):
# a named mutex per folder, named by a hash of the folder, so isolated test runs never collide.

# The mutex names for these folders: Local\AITranscriberStudio-<first 16 bytes of SHA-256 of the
# full lower-case path>, one per distinct folder (the path itself is not in the name).
function Get-SingleInstanceNames {
    param([string[]]$Folders)
    $names = New-Object System.Collections.ArrayList
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        foreach ($f in @($Folders)) {
            if ([string]::IsNullOrEmpty($f)) { continue }
            $full = ([IO.Path]::GetFullPath($f)).TrimEnd('\', '/').ToLowerInvariant()
            $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($full))
            $n = 'Local\AITranscriberStudio-' + ([BitConverter]::ToString($hash, 0, 16) -replace '-', '')
            if (-not $names.Contains($n)) { [void]$names.Add($n) }
        }
    } finally { $sha.Dispose() }
    return @($names)
}

# Takes every named mutex: the held ones (keep them until the window closes), or $null when another
# window holds one of them (nothing is kept then). A name that cannot be made is skipped: better a
# window than none. An abandoned mutex (that window's process died) counts as taken over.
function Enter-SingleInstance {
    param([string[]]$Names)
    $held = New-Object System.Collections.ArrayList
    foreach ($n in @($Names)) {
        $m = $null
        try { $m = New-Object System.Threading.Mutex($false, $n) } catch { continue }
        $got = $false
        try { $got = $m.WaitOne(0) }
        catch {
            $x = $_.Exception
            while ($null -ne $x -and $x -isnot [System.Threading.AbandonedMutexException]) { $x = $x.InnerException }
            $got = ($null -ne $x)
        }
        if (-not $got) {
            $m.Dispose()
            Exit-SingleInstance @($held)
            return $null
        }
        [void]$held.Add($m)
    }
    return , $held
}

function Exit-SingleInstance {
    param($Held)
    foreach ($m in @($Held)) {
        if ($null -eq $m) { continue }
        try { $m.ReleaseMutex() } catch { }
        try { $m.Dispose() } catch { }
    }
}

# A second launch: the open window comes to the front. When it cannot be found (say it is still
# starting) or Windows does not let it come forward, a notice says the app is already open. The
# notice is a MessageBox because the app's UI (and Show-AppPrompt) does not exist yet; a harness
# answers it with $script:PromptAnswers['already-open'] the way it answers Show-AppPrompt.
function Show-ExistingInstance {
    param([int]$WaitMs = 5000)
    $script:singleInstanceFound = $false
    $shown = $false
    try {
        if (-not ('AppInstance.Windows' -as [type])) {
            # Passed in a variable: the tests find the app's Add-Type blocks by their inline here-string.
            $appInstanceSource = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
namespace AppInstance {
    public static class Windows {
        delegate bool EnumProc(IntPtr hwnd, IntPtr lParam);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int max);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr hwnd, uint cmd);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hwnd);
        [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr hwnd, int cmd);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hwnd);
        // The first visible top-level window that has no owner, has exactly this title and belongs
        // to another process of the same program (powershell). IntPtr.Zero when there is none.
        public static IntPtr Find(string title, string processName, int exceptPid) {
            IntPtr found = IntPtr.Zero;
            EnumProc cb = delegate(IntPtr h, IntPtr l) {
                if (!IsWindowVisible(h) || GetWindow(h, 4) != IntPtr.Zero) return true;
                StringBuilder sb = new StringBuilder(256);
                GetWindowText(h, sb, sb.Capacity);
                if (!string.Equals(sb.ToString(), title, StringComparison.Ordinal)) return true;
                uint pid;
                GetWindowThreadProcessId(h, out pid);
                if ((int)pid == exceptPid) return true;
                try {
                    using (Process p = Process.GetProcessById((int)pid)) {
                        if (!string.Equals(p.ProcessName, processName, StringComparison.OrdinalIgnoreCase)) return true;
                    }
                } catch (Exception) { return true; }
                found = h;
                return false;
            };
            EnumWindows(cb, IntPtr.Zero);
            GC.KeepAlive(cb);
            return found;
        }
        // Restores a minimized window and asks for the foreground. False when Windows refused.
        public static bool Activate(IntPtr hwnd) {
            if (IsIconic(hwnd)) ShowWindowAsync(hwnd, 9);
            return SetForegroundWindow(hwnd);
        }
    }
}
'@
            Add-Type -TypeDefinition $appInstanceSource
        }
        $me = [Diagnostics.Process]::GetCurrentProcess()
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $h = [AppInstance.Windows]::Find('AI Transcriber Studio', $me.ProcessName, $me.Id)
            if ($h -ne [IntPtr]::Zero) {
                $script:singleInstanceFound = $true
                $shown = [AppInstance.Windows]::Activate($h)
                break
            }
            if ($clock.ElapsedMilliseconds -ge $WaitMs) { break }
            Start-Sleep -Milliseconds 250
        }
    } catch { }
    if (-not $shown) {
        if ($null -eq $script:PromptLog) { $script:PromptLog = New-Object System.Collections.ArrayList }
        [void]$script:PromptLog.Add('already-open')
        if ($null -eq $script:PromptAnswers -or -not $script:PromptAnswers.ContainsKey('already-open')) {
            [void][System.Windows.Forms.MessageBox]::Show('AI Transcriber Studio is already open. Use the window that is open now.',
                'AI Transcriber Studio', 'OK', 'Information')
        }
    }
    return $shown
}

$script:singleInstanceHeld = Enter-SingleInstance (Get-SingleInstanceNames @($AppDataDir, (Join-Path $env:LOCALAPPDATA 'AITranscriberStudio')))
if ($null -eq $script:singleInstanceHeld) {
    # Another window owns these folders: no startup recovery, no settings or pending-save writes.
    [void](Show-ExistingInstance)
    return
}

# ==============================================================================
#  AUDIO ENGINE
# ==============================================================================
if (-not ([System.Management.Automation.PSTypeName]'AudioEngine.CoreAudio').Type) {
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Globalization;
using System.Text;
using System.Diagnostics;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;

namespace AudioEngine
{
    /// <summary>
    /// Runs a child process and buffers its output entirely inside .NET.
    ///
    /// Attaching PowerShell scriptblocks to Process events is fatal here. Even
    /// with SynchronizingObject set, the event is delivered through
    /// Control.MarshaledInvoke, and if the message pump dispatches it while the
    /// runspace is already executing another scriptblock, the PowerShell
    /// runtime tears the process down - no exception, no error, just gone.
    /// (Confirmed in WER: System.Management.Automation.Runtime /
    /// System.Windows.Forms.Control.MarshaledInvoke.)
    ///
    /// The callbacks below are C# lambdas, so they are safe on any thread, and
    /// PowerShell only ever polls this object from the UI thread.
    /// </summary>
    public sealed class ProcRunner : IDisposable
    {
        Process _p;
        readonly StringBuilder _out = new StringBuilder();
        readonly StringBuilder _err = new StringBuilder();
        readonly object _lock = new object();
        volatile bool _started;
        volatile bool _outputClosed=true, _errorClosed=true;

        public string Error = "";
        StreamWriter _in;
        readonly object _inLock = new object();
        readonly object _suspendLock = new object();
        bool _suspended;

        [DllImport("ntdll.dll")] static extern int NtSuspendProcess(IntPtr processHandle);
        [DllImport("ntdll.dll")] static extern int NtResumeProcess(IntPtr processHandle);

        public bool Start(string exe, string args, string workDir, bool redirect)
        {
            return StartCore(exe, args, workDir, redirect, false);
        }

        // Like Start(..., true), plus a redirected stdin for WriteInput (FFmpeg's 'q').
        public bool StartWithInput(string exe, string args, string workDir)
        {
            return StartCore(exe, args, workDir, true, true);
        }

        // Writes to the child's stdin. False when stdin was not redirected, the
        // child has exited or the pipe is closed. Never blocks on a full pipe for
        // the few bytes it is used for.
        public bool WriteInput(string text)
        {
            lock (_inLock)
            {
                if (_in == null || _p == null) return false;
                try
                {
                    if (_p.HasExited) return false;
                    _in.Write(text);
                    _in.Flush();
                    return true;
                }
                catch { return false; }
            }
        }

        bool StartCore(string exe, string args, string workDir, bool redirect, bool input)
        {
            try
            {
                var psi = new ProcessStartInfo();
                psi.FileName = exe;
                psi.Arguments = args;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                if (!string.IsNullOrEmpty(workDir)) psi.WorkingDirectory = workDir;
                if (redirect)
                {
                    psi.RedirectStandardOutput = true;
                    psi.RedirectStandardError = true;
                    psi.StandardOutputEncoding = Encoding.UTF8;
                    psi.StandardErrorEncoding = Encoding.UTF8;
                }
                if (input) psi.RedirectStandardInput = true;
                _p = new Process();
                _p.StartInfo = psi;
                if (redirect)
                {
                    _outputClosed=false; _errorClosed=false;
                    _p.OutputDataReceived += delegate (object s, DataReceivedEventArgs e)
                    { if (e.Data == null) _outputClosed=true; else { lock (_lock) { AppendBounded(_out,e.Data); } } };
                    _p.ErrorDataReceived += delegate (object s, DataReceivedEventArgs e)
                    { if (e.Data == null) _errorClosed=true; else { lock (_lock) { AppendBounded(_err,e.Data); } } };
                }
                if (!_p.Start()) { Error = "Process failed to start."; return false; }
                ChildJob.Add(_p);   // dies with this process, even when the host is killed
                if (redirect) { _p.BeginOutputReadLine(); _p.BeginErrorReadLine(); }
                if (input) { lock (_inLock) { _in = _p.StandardInput; _in.AutoFlush = true; } }
                _started = true;
                return true;
            }
            catch (Exception ex) { Error = ex.Message; return false; }
        }

        static void AppendBounded(StringBuilder buffer,string line)
        {
            const int limit=262144;
            if(line.Length>limit)line=line.Substring(line.Length-limit);
            if(buffer.Length+line.Length+2>limit)buffer.Remove(0,Math.Min(buffer.Length,buffer.Length+line.Length+2-limit));
            buffer.AppendLine(line);
        }

        public bool HasExited
        {
            get { try { return _p == null || (_p.HasExited && _outputClosed && _errorClosed); } catch { return true; } }
        }

        public int ExitCode
        {
            get { try { return (_p != null && _p.HasExited) ? _p.ExitCode : -1; } catch { return -1; } }
        }

        public int Id { get { try { return _started && _p != null ? _p.Id : -1; } catch { return -1; } } }

        public string DrainOutput()
        {
            lock (_lock) { string s = _out.ToString(); _out.Length = 0; return s; }
        }

        public string DrainError()
        {
            lock (_lock) { string s = _err.ToString(); _err.Length = 0; return s; }
        }

        // Freezes the child (every thread) so a running final pass leaves the CPU to a
        // new recording. Only this runner's own process: whisper-cli and ffmpeg start no
        // children, and the shared ChildJob also holds the new recording's processes.
        // The child stays in the kill-on-close job, and Kill still ends it.
        // Idempotent: a second Suspend does not deepen the suspend count. False when
        // the child never started or has exited.
        public bool Suspend()
        {
            lock (_suspendLock)
            {
                try
                {
                    if (_p == null || !_started || _p.HasExited) return false;
                    if (_suspended) return true;
                    if (NtSuspendProcess(_p.Handle) != 0) return false;
                    _suspended = true;
                    return true;
                }
                catch { return false; }
            }
        }

        // Undoes Suspend. False when the child is not suspended by this runner.
        public bool Resume()
        {
            lock (_suspendLock)
            {
                if (!_suspended) return false;
                _suspended = false;
                try { return _p != null && NtResumeProcess(_p.Handle) == 0; }
                catch { return false; }
            }
        }

        public bool IsSuspended
        {
            get
            {
                lock (_suspendLock)
                {
                    if (!_suspended) return false;
                    try { return _p != null && !_p.HasExited; } catch { return false; }
                }
            }
        }

        public void Kill()
        {
            try { if (_p != null && !_p.HasExited) _p.Kill(); } catch { }
        }

        public void WaitForExit(int ms)
        {
            try { if (_p != null) _p.WaitForExit(ms); } catch { }
        }

        public void Dispose()
        {
            // Never leave a frozen child behind a disposed runner.
            Resume();
            lock (_inLock) { try { if (_in != null) _in.Dispose(); } catch { } _in = null; }
            try { if (_p != null) _p.Dispose(); } catch { }
            _p = null;
        }
    }

    // Finds the first FFmpeg argument line that exits 0 (the screen encoder
    // probe). Runs on its own background thread; the UI polls IsDone from a
    // WinForms timer, tests call Wait.
    public sealed class EncoderProbe
    {
        readonly string _exe;
        readonly string[] _args;
        readonly int _timeoutMs;
        readonly StringBuilder _log = new StringBuilder();
        Thread _thread;
        volatile bool _done;
        volatile bool _cancel;
        volatile int _result = -1;
        ProcRunner _current;

        public EncoderProbe(string exe, string[] argLines, int timeoutMs)
        {
            _exe = exe;
            _args = argLines ?? new string[0];
            _timeoutMs = timeoutMs > 0 ? timeoutMs : 10000;
        }

        public bool IsDone { get { return _done; } }
        public int Result { get { return _result; } }   // index into the argument lines, -1 = none worked
        public string Log { get { lock (_log) { return _log.ToString(); } } }

        public void Start()
        {
            if (_thread != null) return;
            _thread = new Thread(Run);
            _thread.IsBackground = true;
            _thread.Name = "EncoderProbe";
            _thread.Start();
        }

        public bool Wait(int ms)
        {
            Thread t = _thread;
            return t == null || t.Join(ms);
        }

        public void Cancel()
        {
            _cancel = true;
            ProcRunner r = _current;
            if (r != null) r.Kill();
        }

        void Note(string s) { lock (_log) { if (_log.Length < 16384) _log.AppendLine(s); } }

        void Run()
        {
            try
            {
                for (int i = 0; i < _args.Length && !_cancel; i++)
                {
                    if (RunOne(_args[i])) { _result = i; return; }
                }
            }
            catch (Exception ex) { Note(ex.Message); }
            finally { _done = true; }
        }

        bool RunOne(string args)
        {
            var r = new ProcRunner();
            _current = r;
            try
            {
                if (!r.Start(_exe, args, null, true)) { Note("start: " + r.Error); return false; }
                var sw = Stopwatch.StartNew();
                while (!r.HasExited)
                {
                    if (_cancel || sw.ElapsedMilliseconds > _timeoutMs) { r.Kill(); Note("timed out: " + args); return false; }
                    Thread.Sleep(15);
                }
                int code = r.ExitCode;
                string err = r.DrainError().Trim();
                Note(args + " -> exit " + code + (err.Length > 0 ? ": " + (err.Length > 400 ? err.Substring(0, 400) : err) : ""));
                return code == 0;
            }
            finally { _current = null; r.Dispose(); }
        }
    }

    public class AudioDeviceItem
    {
        public string Id { get; set; }
        public string Name { get; set; }
        public bool IsDefault { get; set; }
        public override string ToString() { return IsDefault ? Name + "   (Default)" : Name; }
    }

    internal enum SampleFormat { Unknown = 0, Float32 = 1, Pcm16 = 2, Pcm24 = 3, Pcm32 = 4 }

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceEnumerator
    {
        int EnumAudioEndpoints(int dataFlow, int dwStateMask, out IMMDeviceCollection ppDevices);
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppEndpoint);
        int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);
    }

    [Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceCollection
    {
        int GetCount(out int pcDevices);
        int Item(int nDevice, out IMMDevice ppDevice);
    }

    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDevice
    {
        int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
        int OpenPropertyStore(int stgmAccess, out IPropertyStore ppProperties);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
        int GetState(out int pdwState);
    }

    // GetValue takes a raw pointer: the caller allocates a correctly sized
    // PROPVARIANT. Declaring it as a managed struct is what corrupted the stack.
    [Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IPropertyStore
    {
        int GetCount(out int cProps);
        int GetAt(int iProp, IntPtr pkey);
        int GetValue(ref PropertyKey key, IntPtr pv);
        int SetValue(ref PropertyKey key, IntPtr pv);
        int Commit();
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct PropertyKey
    {
        public Guid fmtid;
        public uint pid;
        public PropertyKey(Guid guid, uint id) { fmtid = guid; pid = id; }
    }

    [Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IAudioMeterInformation { int GetPeakValue(out float pfPeak); }

    [Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IAudioClient
    {
        int Initialize(int ShareMode, int StreamFlags, long hnsBufferDuration, long hnsPeriodicity, IntPtr pFormat, ref Guid AudioSessionGuid);
        int GetBufferSize(out uint pNumBufferFrames);
        int GetStreamLatency(out long phnsLatency);
        int GetCurrentPadding(out uint pNumPaddingFrames);
        int IsFormatSupported(int ShareMode, IntPtr pFormat, out IntPtr ppClosestMatch);
        int GetMixFormat(out IntPtr ppDeviceFormat);
        int GetDevicePeriod(out long phnsDefaultDevicePeriod, out long phnsMinimumDevicePeriod);
        int Start();
        int Stop();
        int Reset();
        int SetEventHandle(IntPtr eventHandle);
        int GetService(ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object ppv);
    }

    [Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IAudioCaptureClient
    {
        int GetBuffer(out IntPtr ppData, out uint pNumFramesToRead, out int pdwFlags, out ulong pu64DevicePosition, out ulong pu64QPCPosition);
        int ReleaseBuffer(uint NumFramesRead);
        int GetNextPacketSize(out uint pNumFramesInNextPacket);
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    internal struct WaveFormatEx
    {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    // Transposed direct-form II biquad. Two cascaded sections give a
    // 4th-order Butterworth low-pass used as the anti-alias filter before
    // decimation to 16 kHz.
    internal sealed class Biquad
    {
        double b0, b1, b2, a1, a2, z1, z2;
        public static Biquad LowPass(double fs, double fc, double q)
        {
            var f = new Biquad();
            double w = 2.0 * Math.PI * fc / fs;
            double cw = Math.Cos(w), sw = Math.Sin(w);
            double alpha = sw / (2.0 * q);
            double a0 = 1.0 + alpha;
            f.b0 = ((1.0 - cw) / 2.0) / a0;
            f.b1 = (1.0 - cw) / a0;
            f.b2 = f.b0;
            f.a1 = (-2.0 * cw) / a0;
            f.a2 = (1.0 - alpha) / a0;
            return f;
        }
        public float Process(float x)
        {
            double y = b0 * x + z1;
            z1 = b1 * x - a1 * y + z2;
            z2 = b2 * x - a2 * y;
            return (float)y;
        }
    }

    // Removes DC bias, which otherwise eats headroom and skews the meters.
    internal sealed class DcBlocker
    {
        float x1, y1;
        public float Process(float x)
        {
            float y = x - x1 + 0.995f * y1;
            x1 = x; y1 = y;
            return y;
        }
    }

    internal sealed class CaptureStream : IDisposable
    {
        IMMDeviceEnumerator _en;
        IMMDevice _dev;
        IAudioClient _client;
        IAudioCaptureClient _cap;
        int _ch, _rate, _blockAlign;
        SampleFormat _fmt = SampleFormat.Unknown;
        Biquad _lpA, _lpB;
        DcBlocker _dc = new DcBlocker();
        double _phase;
        float _last;
        float[] _mono = new float[0];
        float[] _fbuf = new float[0];
        short[] _sbuf = new short[0];
        int[] _ibuf = new int[0];
        byte[] _bbuf = new byte[0];

        public readonly Queue<float> Out = new Queue<float>();
        public float Peak;
        public string Error = "";
        public bool IsOpen { get { return _cap != null; } }
        public string FormatInfo { get; private set; }

        static readonly Guid CLSID_MMDeviceEnumerator = new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E");
        static readonly Guid IID_IAudioClient = new Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
        static readonly Guid IID_IAudioCaptureClient = new Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317");
        static readonly Guid SUBTYPE_PCM = new Guid("00000001-0000-0010-8000-00aa00389b71");
        static readonly Guid SUBTYPE_IEEE_FLOAT = new Guid("00000003-0000-0010-8000-00aa00389b71");

        public bool Open(string devId, int dataFlow, bool loopback)
        {
            IntPtr pFmt = IntPtr.Zero;
            try
            {
                Type t = Type.GetTypeFromCLSID(CLSID_MMDeviceEnumerator);
                _en = (IMMDeviceEnumerator)Activator.CreateInstance(t);

                int hr;
                if (string.IsNullOrEmpty(devId) || devId == "default")
                    hr = _en.GetDefaultAudioEndpoint(dataFlow, 0, out _dev);
                else
                {
                    hr = _en.GetDevice(devId, out _dev);
                    // Fall back to the default endpoint if the saved device is gone.
                    if (hr != 0 || _dev == null) hr = _en.GetDefaultAudioEndpoint(dataFlow, 0, out _dev);
                }
                if (hr != 0 || _dev == null) { Error = "No audio endpoint available (hr=0x" + hr.ToString("X8") + ")"; return false; }

                Guid cid = IID_IAudioClient;
                object o;
                hr = _dev.Activate(ref cid, 23, IntPtr.Zero, out o);
                if (hr != 0 || o == null) { Error = "Device is busy or blocked (hr=0x" + hr.ToString("X8") + ")"; return false; }
                _client = (IAudioClient)o;

                hr = _client.GetMixFormat(out pFmt);
                if (hr != 0 || pFmt == IntPtr.Zero) { Error = "GetMixFormat failed (hr=0x" + hr.ToString("X8") + ")"; return false; }

                var wf = (WaveFormatEx)Marshal.PtrToStructure(pFmt, typeof(WaveFormatEx));
                _ch = wf.nChannels > 0 ? wf.nChannels : 2;
                _rate = (int)wf.nSamplesPerSec;
                _blockAlign = wf.nBlockAlign > 0 ? wf.nBlockAlign : (_ch * wf.wBitsPerSample / 8);

                // WAVE_FORMAT_EXTENSIBLE (0xFFFE) hides the real type in SubFormat
                // at offset 24. The old code just assumed 32-bit meant float.
                if (wf.wFormatTag == 0xFFFE && wf.cbSize >= 22)
                {
                    byte[] g = new byte[16];
                    Marshal.Copy(new IntPtr(pFmt.ToInt64() + 24), g, 0, 16);
                    Guid sub = new Guid(g);
                    if (sub == SUBTYPE_IEEE_FLOAT) _fmt = SampleFormat.Float32;
                    else if (sub == SUBTYPE_PCM)
                    {
                        if (wf.wBitsPerSample == 16) _fmt = SampleFormat.Pcm16;
                        else if (wf.wBitsPerSample == 24) _fmt = SampleFormat.Pcm24;
                        else if (wf.wBitsPerSample == 32) _fmt = SampleFormat.Pcm32;
                    }
                }
                else if (wf.wFormatTag == 3) _fmt = SampleFormat.Float32;
                else if (wf.wFormatTag == 1)
                {
                    if (wf.wBitsPerSample == 16) _fmt = SampleFormat.Pcm16;
                    else if (wf.wBitsPerSample == 24) _fmt = SampleFormat.Pcm24;
                    else if (wf.wBitsPerSample == 32) _fmt = SampleFormat.Pcm32;
                }
                if (_fmt == SampleFormat.Unknown)
                {
                    Error = "Unsupported mix format (tag=" + wf.wFormatTag + ", bits=" + wf.wBitsPerSample + ")";
                    return false;
                }
                FormatInfo = _rate + " Hz / " + _ch + " ch / " + _fmt;

                Guid session = Guid.Empty;
                int flags = loopback ? 0x00020000 : 0;   // AUDCLNT_STREAMFLAGS_LOOPBACK
                hr = _client.Initialize(0, flags, 10000000, 0, pFmt, ref session);
                if (hr != 0) { Error = "Initialize failed (hr=0x" + hr.ToString("X8") + ")"; return false; }

                Guid capId = IID_IAudioCaptureClient;
                object co;
                hr = _client.GetService(ref capId, out co);
                if (hr != 0 || co == null) { Error = "GetService failed (hr=0x" + hr.ToString("X8") + ")"; return false; }
                _cap = (IAudioCaptureClient)co;

                if (_rate != 16000)
                {
                    // Butterworth Q pair for a 4th-order cascade, cutoff below
                    // the 8 kHz Nyquist of the 16 kHz target rate.
                    double fc = Math.Min(7200.0, _rate * 0.45);
                    _lpA = Biquad.LowPass(_rate, fc, 0.54119610);
                    _lpB = Biquad.LowPass(_rate, fc, 1.30656296);
                }
                CheckResult(_client.Start(), "Start audio capture");
                return true;
            }
            catch (Exception ex) { Error = ex.Message; return false; }
            finally { if (pFmt != IntPtr.Zero) Marshal.FreeCoTaskMem(pFmt); }
        }

        public float TakePeak() { float p = Peak; Peak = 0f; return p; }
        internal static void CheckResult(int hr,string operation) {
            if(hr<0)throw new IOException(operation+" failed (HRESULT 0x"+hr.ToString("X8")+"). Check whether the audio device was disconnected or changed.",Marshal.GetExceptionForHR(hr));
        }

        // Drains every queued packet. The previous implementation read one
        // packet per 20 ms sleep, which discarded most of the audio.
        public void Drain(bool keep)
        {
            if (_cap == null) return;
            float peak = Peak;
            try
            {
                while (true)
                {
                    uint next;
                    CheckResult(_cap.GetNextPacketSize(out next), "Read audio packet size");
                    if (next == 0) break;

                    IntPtr pData; uint frames; int flags; ulong dpos, qpos;
                    int bufferStatus=_cap.GetBuffer(out pData, out frames, out flags, out dpos, out qpos);
                    CheckResult(bufferStatus, "Read audio buffer");
                    if(bufferStatus!=0)break;
                    try
                    {
                        int n = (int)frames;
                        if (n <= 0) continue;
                        if (_mono.Length < n) _mono = new float[n * 2];

                        if ((flags & 2) != 0 || pData == IntPtr.Zero) Array.Clear(_mono, 0, n);  // AUDCLNT_BUFFERFLAGS_SILENT
                        else ToMono(pData, n);

                        for (int i = 0; i < n; i++) { float a = _mono[i]; if (a < 0f) a = -a; if (a > peak) peak = a; }
                        Resample(n, keep);
                    }
                    finally { CheckResult(_cap.ReleaseBuffer(frames), "Release audio buffer"); }
                }
            }
            catch (Exception ex) { Error=ex.Message;throw; }
            Peak = peak;
        }

        void ToMono(IntPtr p, int frames)
        {
            int ch = _ch;
            int total = frames * ch;
            float inv = 1.0f / ch;
            switch (_fmt)
            {
                case SampleFormat.Float32:
                    if (_fbuf.Length < total) _fbuf = new float[total * 2];
                    Marshal.Copy(p, _fbuf, 0, total);
                    for (int f = 0; f < frames; f++)
                    {
                        float s = 0f; int b = f * ch;
                        for (int c = 0; c < ch; c++) s += _fbuf[b + c];
                        _mono[f] = s * inv;
                    }
                    break;
                case SampleFormat.Pcm16:
                    if (_sbuf.Length < total) _sbuf = new short[total * 2];
                    Marshal.Copy(p, _sbuf, 0, total);
                    for (int f = 0; f < frames; f++)
                    {
                        float s = 0f; int b = f * ch;
                        for (int c = 0; c < ch; c++) s += _sbuf[b + c] * (1f / 32768f);
                        _mono[f] = s * inv;
                    }
                    break;
                case SampleFormat.Pcm32:
                    if (_ibuf.Length < total) _ibuf = new int[total * 2];
                    Marshal.Copy(p, _ibuf, 0, total);
                    for (int f = 0; f < frames; f++)
                    {
                        double s = 0.0; int b = f * ch;
                        for (int c = 0; c < ch; c++) s += _ibuf[b + c] / 2147483648.0;
                        _mono[f] = (float)(s * inv);
                    }
                    break;
                case SampleFormat.Pcm24:
                    int bytes = frames * _blockAlign;
                    if (_bbuf.Length < bytes) _bbuf = new byte[bytes * 2];
                    Marshal.Copy(p, _bbuf, 0, bytes);
                    for (int f = 0; f < frames; f++)
                    {
                        double s = 0.0; int b = f * _blockAlign;
                        for (int c = 0; c < ch; c++)
                        {
                            int o = b + c * 3;
                            int v = _bbuf[o] | (_bbuf[o + 1] << 8) | ((sbyte)_bbuf[o + 2] << 16);
                            s += v / 8388608.0;
                        }
                        _mono[f] = (float)(s * inv);
                    }
                    break;
                default:
                    Array.Clear(_mono, 0, frames);
                    break;
            }
        }

        // Filter, then decimate to 16 kHz with a phase accumulator that carries
        // across packet boundaries (no clicks at packet seams).
        void Resample(int n, bool keep)
        {
            for (int i = 0; i < n; i++) _mono[i] = _dc.Process(_mono[i]);

            if (_rate == 16000)
            {
                if (keep) for (int i = 0; i < n; i++) Out.Enqueue(_mono[i]);
                return;
            }
            for (int i = 0; i < n; i++) _mono[i] = _lpB.Process(_lpA.Process(_mono[i]));

            double step = _rate / 16000.0;
            while (_phase < n)
            {
                int i = (int)_phase;
                double f = _phase - i;
                float a = (i == 0) ? _last : _mono[i - 1];
                float b = _mono[i];
                if (keep) Out.Enqueue((float)(a * (1.0 - f) + b * f));
                _phase += step;
            }
            _phase -= n;
            _last = _mono[n - 1];
        }

        public void Dispose()
        {
            try { if (_client != null) _client.Stop(); } catch { }
            try { if (_cap != null) Marshal.ReleaseComObject(_cap); } catch { }
            try { if (_client != null) Marshal.ReleaseComObject(_client); } catch { }
            try { if (_dev != null) Marshal.ReleaseComObject(_dev); } catch { }
            try { if (_en != null) Marshal.ReleaseComObject(_en); } catch { }
            _cap = null; _client = null; _dev = null; _en = null;
        }
    }

    // Spec 5.6: one Copy audio clip written by CoreAudio.BeginWriteRange on a worker thread.
    // The UI polls Done from a WinForms timer; the other fields are final once Done is true.
    public sealed class ClipJob
    {
        public volatile bool Done;
        public bool Ok;
        public string Path;
        public string Error;
        public long Written;
        public long Total;
    }

    public static class CoreAudio
    {
        static readonly Guid CLSID_MMDeviceEnumerator = new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E");
        static readonly Guid IID_IAudioMeterInformation = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064");
        static readonly PropertyKey PKEY_Device_FriendlyName = new PropertyKey(new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), 14);

        [DllImport("ole32.dll")] static extern int PropVariantClear(IntPtr pvar);

        public const int SampleRate = 16000;

        // ---------------- device enumeration ----------------
        public static string LastError = "";

        public static List<AudioDeviceItem> GetDevices(int dataFlow)
        {
            var list = new List<AudioDeviceItem>();
            IMMDeviceEnumerator en = null;
            IMMDeviceCollection col = null;
            IntPtr pv = IntPtr.Zero;
            try
            {
                Type t = Type.GetTypeFromCLSID(CLSID_MMDeviceEnumerator);
                if (t == null) { LastError = "MMDeviceEnumerator class not registered."; return list; }
                en = (IMMDeviceEnumerator)Activator.CreateInstance(t);

                string defId = "";
                IMMDevice defDev = null;
                if (en.GetDefaultAudioEndpoint(dataFlow, 0, out defDev) == 0 && defDev != null)
                {
                    defDev.GetId(out defId);
                    Marshal.ReleaseComObject(defDev);
                }

                int hr = en.EnumAudioEndpoints(dataFlow, 1, out col);   // DEVICE_STATE_ACTIVE
                if (hr != 0 || col == null) { LastError = "EnumAudioEndpoints failed (hr=0x" + hr.ToString("X8") + ")"; return list; }

                int count;
                col.GetCount(out count);

                // 32 bytes covers PROPVARIANT on x86 (16) and x64 (24).
                pv = Marshal.AllocCoTaskMem(32);

                for (int i = 0; i < count; i++)
                {
                    IMMDevice dev = null;
                    try
                    {
                        if (col.Item(i, out dev) != 0 || dev == null) continue;
                        string id;
                        if (dev.GetId(out id) != 0 || string.IsNullOrEmpty(id)) continue;

                        string name = "Audio Device";
                        IPropertyStore store = null;
                        try
                        {
                            if (dev.OpenPropertyStore(0, out store) == 0 && store != null)
                            {
                                for (int b = 0; b < 32; b++) Marshal.WriteByte(pv, b, 0);
                                PropertyKey key = PKEY_Device_FriendlyName;
                                if (store.GetValue(ref key, pv) == 0)
                                {
                                    short vt = Marshal.ReadInt16(pv, 0);
                                    IntPtr sp = Marshal.ReadIntPtr(pv, 8);
                                    if (vt == 31 && sp != IntPtr.Zero)   // VT_LPWSTR
                                    {
                                        string s = Marshal.PtrToStringUni(sp);
                                        if (!string.IsNullOrEmpty(s)) name = s;
                                    }
                                }
                                PropVariantClear(pv);
                            }
                        }
                        finally { if (store != null) Marshal.ReleaseComObject(store); }

                        list.Add(new AudioDeviceItem { Id = id, Name = name, IsDefault = (id == defId) });
                    }
                    finally { if (dev != null) Marshal.ReleaseComObject(dev); }
                }
                LastError = "";
            }
            catch (Exception ex) { LastError = ex.Message; }
            finally
            {
                if (pv != IntPtr.Zero) Marshal.FreeCoTaskMem(pv);
                if (col != null) { try { Marshal.ReleaseComObject(col); } catch { } }
                if (en != null) { try { Marshal.ReleaseComObject(en); } catch { } }
            }
            return list;
        }

        // ---------------- cached endpoint meter (render side) ----------------
        // Recreating an enumerator 15x/second was pure COM churn; these are
        // cached per device id and reused.
        static readonly Dictionary<string, IAudioMeterInformation> _meters = new Dictionary<string, IAudioMeterInformation>();
        static readonly Dictionary<string, IMMDevice> _meterDevs = new Dictionary<string, IMMDevice>();

        public static float GetRenderPeak(string deviceId)
        {
            if (string.IsNullOrEmpty(deviceId)) return 0f;
            try
            {
                IAudioMeterInformation meter;
                if (!_meters.TryGetValue(deviceId, out meter))
                {
                    Type t = Type.GetTypeFromCLSID(CLSID_MMDeviceEnumerator);
                    var en = (IMMDeviceEnumerator)Activator.CreateInstance(t);
                    IMMDevice dev = null;
                    try
                    {
                        if (en.GetDevice(deviceId, out dev) != 0 || dev == null) return 0f;
                        Guid iid = IID_IAudioMeterInformation;
                        object mo;
                        if (dev.Activate(ref iid, 23, IntPtr.Zero, out mo) != 0 || mo == null) return 0f;
                        meter = (IAudioMeterInformation)mo;
                        _meters[deviceId] = meter;
                        _meterDevs[deviceId] = dev;
                        dev = null;   // ownership moved into the cache
                    }
                    finally
                    {
                        if (dev != null) Marshal.ReleaseComObject(dev);
                        Marshal.ReleaseComObject(en);
                    }
                }
                float peak;
                if (meter.GetPeakValue(out peak) != 0) return 0f;
                return peak;
            }
            catch
            {
                ClearMeterCache();   // device probably went away
                return 0f;
            }
        }

        public static void ClearMeterCache()
        {
            foreach (var kv in _meters) { try { Marshal.ReleaseComObject(kv.Value); } catch { } }
            foreach (var kv in _meterDevs) { try { Marshal.ReleaseComObject(kv.Value); } catch { } }
            _meters.Clear();
            _meterDevs.Clear();
        }

        // ---------------- shared level state ----------------
        static float _sysPeak, _micPeak;
        public static float TakeSysPeak() { float v = _sysPeak; _sysPeak = 0f; return v; }
        public static float TakeMicPeak() { float v = _micPeak; _micPeak = 0f; return v; }

        // ---------------- mic monitor (drives the meter while idle) ----------
        static Thread _monThread;
        static volatile bool _monRunning;
        static volatile int _monGeneration;
        static readonly object _monLock = new object();
        public static string MonitorError = "";

        // Toggling the mic checkbox or switching tabs can restart the monitor
        // faster than a worker can open its endpoint. Each worker carries the
        // generation it was started for and exits as soon as that is stale, so a
        // thread whose Join timed out can never keep using a device the next
        // worker has already taken.
        public static void StartMonitor(string micDevId)
        {
            lock (_monLock)
            {
                StopMonitorLocked();
                int gen = ++_monGeneration;
                string dev = micDevId ?? "";
                _monRunning = true;
                var th = new Thread(delegate () { MonitorWorker(gen, dev); });
                th.IsBackground = true;
                th.Name = "MicMonitor";
                _monThread = th;
                th.Start();
            }
        }

        public static void StopMonitor()
        {
            lock (_monLock) { StopMonitorLocked(); }
        }

        static void StopMonitorLocked()
        {
            _monGeneration++;               // invalidates any worker still running
            _monRunning = false;
            var th = _monThread;
            _monThread = null;
            if (th != null && th.IsAlive) { try { th.Join(1500); } catch { } }
            _micPeak = 0f;
        }

        public static bool IsMonitoring { get { return _monRunning; } }

        static void MonitorWorker(int gen, string devId)
        {
            CaptureStream mic = null;
            try
            {
                mic = new CaptureStream();
                if (!mic.Open(devId, 1, false))
                {
                    if (gen == _monGeneration) MonitorError = mic.Error;
                    return;
                }
                if (gen != _monGeneration) return;          // superseded while opening
                MonitorError = "";
                while (_monRunning && gen == _monGeneration)
                {
                    mic.Drain(false);                       // level only, discard samples
                    float p = mic.TakePeak();
                    if (p > _micPeak) _micPeak = p;
                    Thread.Sleep(15);
                }
            }
            catch (Exception ex) { if (gen == _monGeneration) MonitorError = ex.Message; }
            finally { if (mic != null) mic.Dispose(); if(gen==_monGeneration){_monRunning=false;_monThread=null;} }
        }

        // ---------------- recording ----------------
        static Thread _recThread;
        static readonly object _recLifecycleLock = new object();
        static volatile bool _recRunning;
        static readonly object _wavLock = new object();
        static readonly object _tailLock = new object();
        static FileStream _wav;
        static long _dataBytes;
        static string _wavPath = "";

        const int TailSeconds = 120;
        static readonly short[] _tail = new short[SampleRate * TailSeconds];
        static long _totalSamples;
        static long _lastExportEnd;
        static long _recStartTicks;

        static string _recSysId, _recMicId;
        static bool _recSys, _recMic;
        static float _sysVol = 1f, _micVol = 1f;
        public static string RecordError = "";
        public static string StreamInfo = "";

        public static bool IsRecording { get { return _recRunning; } }
        public static long RecordedSamples { get { return Interlocked.Read(ref _totalSamples); } }
        public static DateTime RecordingStartUtc { get { return new DateTime(Interlocked.Read(ref _recStartTicks), DateTimeKind.Utc); } }

        public static void StartRecording(string outputDevId, string micDevId, bool recordSys, bool recordMic,
                                          float sysVol, float micVol, string wavFilePath)
        {
            lock (_recLifecycleLock)
            {
            if (_recThread != null && _recThread.IsAlive) throw new InvalidOperationException("The previous audio worker is still stopping. Wait before starting another session.");
            if (_recRunning) return;
            StopMonitor();

            _recSysId = outputDevId; _recMicId = micDevId;
            _recSys = recordSys; _recMic = recordMic;
            _sysVol = sysVol; _micVol = micVol;
            _wavPath = wavFilePath;
            RecordError = ""; StreamInfo = "";

            lock (_tailLock) { _totalSamples = 0; _lastExportEnd = 0; Array.Clear(_tail, 0, _tail.Length); }
            lock (_wavLock)
            {
                _dataBytes = 0;
                _wav = new FileStream(wavFilePath, FileMode.Create, FileAccess.Write, FileShare.Read, 1 << 16);
                _wav.Write(new byte[44], 0, 44);       // header patched on close
            }

            _recRunning = true;
            Interlocked.Exchange(ref _recStartTicks, DateTime.UtcNow.Ticks);
            _recThread = new Thread(RecordWorker);
            _recThread.IsBackground = true;
            _recThread.Name = "AudioRecorder";
            _recThread.Priority = ThreadPriority.AboveNormal;
            _recThread.Start();
            }
        }

        public static void StopRecording()
        {
            Thread th;
            lock (_recLifecycleLock) { _recRunning = false; th = _recThread; }
            if (th != null && th.IsAlive && !th.Join(2500)) throw new TimeoutException("The audio worker is still stopping. Wait and try again; a new recording has not been started.");
            lock (_recLifecycleLock) { if (_recThread == th) _recThread = null; }
            FinalizeRecordingFile();
            _sysPeak = 0f; _micPeak = 0f;
        }

        // Spec 5.5: after Save here moved the finished session's WAV, ReadSamples reads the
        // part outside the ring from the new path. Only between recordings, after the WAV is closed.
        public static void SetFinishedWavPath(string path)
        {
            lock (_recLifecycleLock)
            {
                if (_recRunning) throw new InvalidOperationException("The WAV path cannot change while recording.");
                lock (_wavLock)
                {
                    if (_wav != null) throw new InvalidOperationException("The WAV is still open.");
                    _wavPath = path ?? "";
                }
            }
        }

        static void FinalizeRecordingFile()
        {
            lock (_wavLock)
            {
                if (_wav != null)
                {
                    try
                    {
                        _wav.Flush();
                        _wav.Seek(0, SeekOrigin.Begin);
                        var bw = new BinaryWriter(_wav);
                        WriteWavHeader(bw, (int)_dataBytes, SampleRate, 1, 16);
                        bw.Flush();
                    }
                    catch (Exception ex) { RecordError += " WAV finalization failed: " + ex.Message; }
                    try { _wav.Dispose(); } catch { }
                    _wav = null;
                }
            }
        }

        static float SoftClip(float x)
        {
            // Gentle knee above 0.7 instead of the old hard clamp, which
            // squared off loud passages and added audible distortion.
            const float t = 0.7f;
            float a = x < 0f ? -x : x;
            if (a <= t) return x;
            float sign = x < 0f ? -1f : 1f;
            double over = (a - t) / (1.0 - t);
            return sign * (float)(t + (1.0 - t) * Math.Tanh(over));
        }

        static void RecordWorker()
        {
            CaptureStream sys = null, mic = null;
            short[] mix = new short[SampleRate];
            var errors = new List<string>();
            var info = new List<string>();
            try
            {
                if (_recSys)
                {
                    sys = new CaptureStream();
                    if (!sys.Open(_recSysId, 0, true)) { errors.Add("System audio: " + sys.Error); sys.Dispose(); sys = null; }
                    else info.Add("System " + sys.FormatInfo);
                }
                if (_recMic)
                {
                    mic = new CaptureStream();
                    if (!mic.Open(_recMicId, 1, false)) { errors.Add("Microphone: " + mic.Error); mic.Dispose(); mic = null; }
                    else info.Add("Mic " + mic.FormatInfo);
                }
                RecordError = string.Join(" | ", errors.ToArray());
                StreamInfo = string.Join("   |   ", info.ToArray());
                if (sys == null && mic == null)
                {
                    if (RecordError == "") RecordError = "No capture device could be opened.";
                    return;
                }

                // WASAPI loopback delivers no packets at all while nothing is
                // playing, so an empty system queue usually means real silence
                // rather than "not ready yet". Requiring a few consecutive empty
                // polls before treating a stream as silent keeps normal jitter
                // from pulling the two streams out of alignment.
                int sysIdle = 0, micIdle = 0;
                const int IdleTicks = 3;

                // Started only once the endpoints are actually open, so device
                // open latency is not charged to the recording.
                var clock = System.Diagnostics.Stopwatch.StartNew();

                while (_recRunning)
                {
                    if (sys != null) sys.Drain(true);
                    if (mic != null) mic.Drain(true);

                    if (sys != null) { float p = sys.TakePeak(); if (p > _sysPeak) _sysPeak = p; }
                    if (mic != null) { float p = mic.TakePeak(); if (p > _micPeak) _micPeak = p; }

                    int sc = (sys != null) ? sys.Out.Count : -1;
                    int mc = (mic != null) ? mic.Out.Count : -1;

                    sysIdle = (sc == 0) ? sysIdle + 1 : 0;
                    micIdle = (mc == 0) ? micIdle + 1 : 0;

                    // Independent clocks drift. Trim only when both sides are
                    // actually producing, otherwise a silent loopback stream
                    // would look like a huge negative drift and eat mic audio.
                    if (sc > 0 && mc > 0)
                    {
                        int drift = sc - mc;
                        if (drift > SampleRate) { int drop = drift - SampleRate / 2; for (int i = 0; i < drop; i++) sys.Out.Dequeue(); }
                        else if (drift < -SampleRate) { int drop = -drift - SampleRate / 2; for (int i = 0; i < drop; i++) mic.Out.Dequeue(); }
                        sc = sys.Out.Count; mc = mic.Out.Count;
                    }

                    int avail = PlanMix(sc, mc, sysIdle >= IdleTicks, micIdle >= IdleTicks);
                    if (avail > 0) MixAndWrite(sys, mic, avail, ref mix);
                    else
                    {
                        // Loopback emits nothing at all while playback is silent,
                        // so a system-audio-only session would lose that time and
                        // the recording would drift shorter than real time.
                        // Pad against the wall clock, but only while every stream
                        // is confirmed idle so real audio is never displaced.
                        bool allIdle = ((sys == null) || sysIdle >= IdleTicks)
                                    && ((mic == null) || micIdle >= IdleTicks);
                        if (allIdle)
                        {
                            long shouldHave = (long)(clock.Elapsed.TotalSeconds * SampleRate);
                            long deficit = shouldHave - Interlocked.Read(ref _totalSamples);
                            if (deficit > SampleRate / 20)                     // more than 50 ms behind
                                WriteSilence((int)Math.Min(deficit, SampleRate));
                        }
                    }
                    Thread.Sleep(10);
                }

                // Flush whatever is still queued so the tail of the session is kept.
                if (sys != null) sys.Drain(true);
                if (mic != null) mic.Drain(true);
                int restS = (sys != null) ? sys.Out.Count : -1;
                int restM = (mic != null) ? mic.Out.Count : -1;
                int rest = PlanMix(restS, restM, true, true);
                if (rest > 0) MixAndWrite(sys, mic, rest, ref mix);
            }
            catch (Exception ex) { RecordError = ex.Message; }
            finally
            {
                _recRunning = false;
                try { if (sys != null) sys.Dispose(); } catch { }
                try { if (mic != null) mic.Dispose(); } catch { }
                FinalizeRecordingFile();
                lock (_recLifecycleLock) { if (_recThread == Thread.CurrentThread) _recThread = null; }
            }
        }

        // Counts of -1 mean the stream is disabled. Returns how many samples can
        // be emitted now. A stream that is confirmed silent contributes silence
        // instead of stalling the mix; when neither side has data nothing is
        // written, because inventing samples is what stretched the old timeline.
        static int PlanMix(int sysCount, int micCount, bool sysSilent, bool micSilent)
        {
            if (sysCount >= 0 && micCount >= 0)
            {
                if (sysCount > 0 && micCount > 0) return Math.Min(sysCount, micCount);
                if (sysCount > 0 && micSilent) return sysCount;
                if (micCount > 0 && sysSilent) return micCount;
                return 0;
            }
            if (sysCount >= 0) return sysCount;
            if (micCount >= 0) return micCount;
            return 0;
        }

        static void MixAndWrite(CaptureStream sys, CaptureStream mic, int count, ref short[] mix)
        {
            if (mix.Length < count) mix = new short[count * 2];
            for (int i = 0; i < count; i++)
            {
                float s = (sys != null && sys.Out.Count > 0) ? sys.Out.Dequeue() * _sysVol : 0f;
                float m = (mic != null && mic.Out.Count > 0) ? mic.Out.Dequeue() * _micVol : 0f;
                mix[i] = (short)(SoftClip(s + m) * 32767f);
            }
            WriteSamples(mix, count);
        }

        static short[] _silence = new short[0];
        static void WriteSilence(int count)
        {
            if (count <= 0) return;
            if (_silence.Length < count) _silence = new short[count];
            else Array.Clear(_silence, 0, count);
            WriteSamples(_silence, count);
        }

        static void WriteSamples(short[] buf, int count)
        {
            byte[] bytes = new byte[count * 2];
            Buffer.BlockCopy(buf, 0, bytes, 0, bytes.Length);
            lock (_wavLock)
            {
                if (_wav != null) { _wav.Write(bytes, 0, bytes.Length); _dataBytes += bytes.Length; }
            }
            lock (_tailLock)
            {
                int cap = _tail.Length;
                for (int i = 0; i < count; i++) _tail[(int)((_totalSamples + i) % cap)] = buf[i];
                _totalSamples += count;
            }
        }

        // Returns the audio recorded since the previous call (with a small
        // overlap so words spanning a boundary are not lost), or null when
        // there is not enough new material yet.
        public static string ExportRecentChunk(string chunkWavPath, int secondsWindow)
        {
            short[] buf;
            lock (_tailLock)
            {
                long to = _totalSamples;
                long earliest = Math.Max(0, to - _tail.Length);
                long from = Math.Max(_lastExportEnd, earliest);
                if (to - from < SampleRate * 2) return null;                 // wait for >= 2 s
                long maxLen = (long)SampleRate * secondsWindow;
                if (to - from > maxLen) from = to - maxLen;

                int count = (int)(to - from);
                buf = new short[count];
                int cap = _tail.Length;
                for (int i = 0; i < count; i++) buf[i] = _tail[(int)((from + i) % cap)];

                _lastExportEnd = to - SampleRate / 2;                          // 0.5 s overlap
                if (_lastExportEnd < 0) _lastExportEnd = 0;
            }
            byte[] bytes = new byte[buf.Length * 2];
            Buffer.BlockCopy(buf, 0, bytes, 0, bytes.Length);
            SaveWavFile(chunkWavPath, bytes, SampleRate, 1, 16);
            return chunkWavPath;
        }

        // Non-destructive read of absolute samples [fromSample, fromSample+count).
        // Returns samples copied, 0 at/after the end, -1 = audio unavailable (no recording, or WAV unreadable right now).
        public static int ReadSamples(long fromSample, short[] dst, int count)
        {
            if (dst == null || count <= 0 || fromSample < 0) return 0;
            if (count > dst.Length) count = dst.Length;
            long total;
            lock (_tailLock)
            {
                total = _totalSamples;
                if (fromSample < total)
                {
                    int n = (int)Math.Min((long)count, total - fromSample);
                    if (fromSample >= total - _tail.Length)
                    {
                        int cap = _tail.Length;
                        for (int i = 0; i < n; i++) dst[i] = _tail[(int)((fromSample + i) % cap)];
                        return n;
                    }
                }
            }
            if (total > 0 && fromSample >= total) return 0;
            string path;
            lock (_wavLock) { path = _wav != null ? _wav.Name : _wavPath; }
            if (string.IsNullOrEmpty(path) || !File.Exists(path)) return -1;
            if (fromSample >= total) return 0;
            int want = (int)Math.Min((long)count, total - fromSample);
            byte[] bytes = new byte[want * 2];
            int got = 0;
            try
            {
                lock (_wavLock) { if (_wav != null) _wav.Flush(); }
                using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    fs.Seek(44 + 2 * fromSample, SeekOrigin.Begin);
                    while (got < bytes.Length)
                    {
                        int r = fs.Read(bytes, got, bytes.Length - got);
                        if (r <= 0) break;
                        got += r;
                    }
                }
            }
            catch (IOException) { return -1; }
            catch (UnauthorizedAccessException) { return -1; }
            int samples = got / 2;
            Buffer.BlockCopy(bytes, 0, dst, 0, samples * 2);
            return samples;
        }

        // Writes a 16 kHz mono 16-bit WAV of [fromSample, toSample), clamped to what is recorded.
        public static bool SnapshotRange(long fromSample, long toSample, string wavPath)
        {
            if (string.IsNullOrEmpty(wavPath)) return false;
            long total = RecordedSamples;
            if (fromSample < 0) fromSample = 0;
            if (toSample > total) toSample = total;
            if (toSample < fromSample) return false;
            long len = toSample - fromSample;
            if (len > int.MaxValue / 2 - 64) return false;
            short[] buf = new short[len];
            int done = 0;
            while (done < len)
            {
                short[] part = new short[Math.Min(SampleRate * 10L, len - done)];
                int n = ReadSamples(fromSample + done, part, part.Length);
                if (n <= 0) return false;
                Array.Copy(part, 0, buf, done, n);
                done += n;
            }
            byte[] bytes = new byte[len * 2];
            Buffer.BlockCopy(buf, 0, bytes, 0, bytes.Length);
            // A new clip never replaces a file (MCP get_audio_clip writes the same names).
            try { SaveWavFile(wavPath, bytes, SampleRate, 1, 16, true); }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
            return true;
        }

        // Spec 5.6: writes [from, to), clamped to [0, RecordedSamples], into a new
        // <dir>\<baseName>.wav (or _2 ... _1000) on a worker thread, in 10 s chunks through
        // ReadSamples, so it works while recording and after Stop. CreateNew: MCP get_audio_clip
        // writes the same names, and a file another writer owns is never replaced or deleted.
        // On failure it deletes only the file it created. A new recording ends the job, because
        // the samples would then belong to another session.
        public static ClipJob BeginWriteRange(long from, long to, string dir, string baseName)
        {
            ClipJob job = new ClipJob();
            long total = RecordedSamples;
            if (from < 0) from = 0;
            if (from > total) from = total;
            if (to > total) to = total;
            job.Total = Math.Max(0L, to - from);
            string error = null;
            if (string.IsNullOrEmpty(dir) || string.IsNullOrEmpty(baseName)) error = "No folder or name for the clip.";
            else if (job.Total <= 0) error = "The range holds no recorded audio.";
            else if (job.Total * 2 > int.MaxValue - 36) error = "The range is too long for one WAV file.";
            if (error != null) { job.Error = error; job.Done = true; return job; }
            long start = from;
            long generation = Interlocked.Read(ref _recStartTicks);
            Thread t = new Thread(delegate() { WriteRangeWorker(job, start, dir, baseName, generation); });
            t.IsBackground = true;
            t.Name = "ClipWriter";
            t.Start();
            return job;
        }

        static void WriteRangeWorker(ClipJob job, long from, string dir, string baseName, long generation)
        {
            FileStream fs = null;
            string path = null;
            bool complete = false;
            try
            {
                for (int n = 1; fs == null; n++)
                {
                    if (n > 1000) throw new IOException("No free file name for " + baseName + ".wav.");
                    string p = System.IO.Path.Combine(dir, n == 1 ? baseName + ".wav" : baseName + "_" + n.ToString(CultureInfo.InvariantCulture) + ".wav");
                    if (File.Exists(p)) continue;
                    try { fs = new FileStream(p, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 1 << 16); path = p; }
                    catch (IOException e)
                    {
                        // ERROR_FILE_EXISTS / ERROR_ALREADY_EXISTS: another writer took this name just now.
                        int code = e.HResult & 0xFFFF;
                        if (code != 80 && code != 183 && !File.Exists(p)) throw;
                    }
                }
                job.Path = path;
                using (fs)
                {
                    BinaryWriter bw = new BinaryWriter(fs);
                    WriteWavHeader(bw, (int)(job.Total * 2), SampleRate, 1, 16);
                    bw.Flush();
                    short[] buf = new short[SampleRate * 10];
                    byte[] bytes = new byte[buf.Length * 2];
                    long done = 0;
                    while (done < job.Total)
                    {
                        if (Interlocked.Read(ref _recStartTicks) != generation) throw new InvalidOperationException("A new recording started.");
                        int want = (int)Math.Min((long)buf.Length, job.Total - done);
                        int got = ReadSamples(from + done, buf, want);
                        if (got <= 0) throw new IOException("The recorded audio could not be read at sample " + (from + done).ToString(CultureInfo.InvariantCulture) + ".");
                        Buffer.BlockCopy(buf, 0, bytes, 0, got * 2);
                        fs.Write(bytes, 0, got * 2);
                        done += got;
                        Interlocked.Exchange(ref job.Written, done);
                    }
                    fs.Seek(0, SeekOrigin.Begin);
                    WriteWavHeader(bw, (int)(done * 2), SampleRate, 1, 16);   // patched to what was written
                    bw.Flush();
                }
                complete = true;
                job.Ok = true;
            }
            catch (Exception ex) { job.Error = ex.Message; }
            finally
            {
                if (!complete && path != null)
                {
                    try { fs.Dispose(); } catch (Exception) { }
                    try { File.Delete(path); } catch (Exception) { }   // only our own file, never a truncated wav
                }
                job.Done = true;
            }
        }

        static void WriteWavHeader(BinaryWriter bw, int dataBytes, int sampleRate, short channels, short bits)
        {
            int byteRate = sampleRate * channels * (bits / 8);
            short blockAlign = (short)(channels * (bits / 8));
            bw.Write(new char[] { 'R', 'I', 'F', 'F' });
            bw.Write(36 + dataBytes);
            bw.Write(new char[] { 'W', 'A', 'V', 'E' });
            bw.Write(new char[] { 'f', 'm', 't', ' ' });
            bw.Write(16);
            bw.Write((short)1);
            bw.Write(channels);
            bw.Write(sampleRate);
            bw.Write(byteRate);
            bw.Write(blockAlign);
            bw.Write(bits);
            bw.Write(new char[] { 'd', 'a', 't', 'a' });
            bw.Write(dataBytes);
        }

        static void SaveWavFile(string path, byte[] pcm, int sampleRate, short channels, short bits)
        {
            SaveWavFile(path, pcm, sampleRate, channels, bits, false);
        }

        // createNew: fail if the file exists, and delete only a file this call created when writing fails.
        static void SaveWavFile(string path, byte[] pcm, int sampleRate, short channels, short bits, bool createNew)
        {
            var fs = new FileStream(path, createNew ? FileMode.CreateNew : FileMode.Create, FileAccess.Write, FileShare.Read);
            bool complete = false;
            try
            {
                using (fs)
                using (var bw = new BinaryWriter(fs))
                {
                    WriteWavHeader(bw, pcm.Length, sampleRate, channels, bits);
                    bw.Write(pcm);
                }
                complete = true;
            }
            finally
            {
                if (createNew && !complete) { try { File.Delete(path); } catch (Exception) { } }
            }
        }

        // ---------------- text utility ----------------
        public static int Levenshtein(string s, string t)
        {
            if (string.IsNullOrEmpty(s)) return t == null ? 0 : t.Length;
            if (string.IsNullOrEmpty(t)) return s.Length;
            int n = s.Length, m = t.Length;
            int[] d0 = new int[m + 1];
            int[] d1 = new int[m + 1];
            for (int j = 0; j <= m; j++) d0[j] = j;
            for (int i = 0; i < n; i++)
            {
                d1[0] = i + 1;
                for (int j = 0; j < m; j++)
                {
                    int cost = (s[i] == t[j]) ? 0 : 1;
                    d1[j + 1] = Math.Min(Math.Min(d1[j] + 1, d0[j + 1] + 1), d0[j] + cost);
                }
                for (int j = 0; j <= m; j++) d0[j] = d1[j];
            }
            return d0[m];
        }
    }

    /// <summary>
    /// One kill-on-close job object for every child the app starts (whisper-server,
    /// whisper-cli, the screen, snapshot and mux FFmpeg). Its only handle lives in this
    /// process, so when powershell.exe ends for any reason (crash, Task Manager, logoff)
    /// Windows closes it and ends the children. Best effort: without a job the app
    /// still works and FormClosing still stops its children.
    /// </summary>
    public static class ChildJob
    {
        [StructLayout(LayoutKind.Sequential)]
        struct BasicLimits
        {
            public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass, SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct IoCounters { public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes; }
        [StructLayout(LayoutKind.Sequential)]
        struct ExtendedLimits
        {
            public BasicLimits Basic;
            public IoCounters Io;
            public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
        }
        const int JobObjectExtendedLimitInformation = 9;
        const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimits info, uint length);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr h);

        static readonly object _lock = new object();
        static IntPtr _job;
        static bool _tried;

        // The job handle (IntPtr.Zero when it could not be created). Never closed while the app runs.
        public static IntPtr Handle
        {
            get
            {
                lock (_lock)
                {
                    if (_tried) return _job;
                    _tried = true;
                    try
                    {
                        IntPtr h = CreateJobObject(IntPtr.Zero, null);
                        if (h == IntPtr.Zero) return IntPtr.Zero;
                        ExtendedLimits info = new ExtendedLimits();
                        info.Basic.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                        if (!SetInformationJobObject(h, JobObjectExtendedLimitInformation, ref info, (uint)Marshal.SizeOf(typeof(ExtendedLimits))))
                        {
                            CloseHandle(h);
                            return IntPtr.Zero;
                        }
                        _job = h;
                    }
                    catch (Exception) { _job = IntPtr.Zero; }
                    return _job;
                }
            }
        }

        public static bool Add(Process p)
        {
            try
            {
                IntPtr job = Handle;
                return job != IntPtr.Zero && p != null && AssignProcessToJobObject(job, p.Handle);
            }
            catch (Exception) { return false; }
        }
    }

    public enum SegmentKind { Start, Commit }

    public sealed class SegmentEvent
    {
        public SegmentKind Kind;
        public long FromSample;
        public long ToSample;
        public bool Forced;
    }

    public sealed class UtteranceSegmenter
    {
        const int FrameSize = 480;
        const int PreRoll = 3200;
        public const int Tail = 3200;   // a pause commit ends Tail samples after the speech (LiveTranscriber metrics use it)
        const int MinSpeechFrames = 3;
        const int CutWindow = 32000;
        readonly int _pauseFrames;
        readonly long _maxSamples;
        readonly short[] _frame = new short[FrameSize];
        int _fill;
        long _position;
        long _frameCount;
        double _noiseFloor = 0.002;
        int _run;
        long _runStart;
        long _openFrom = -1;
        long _lastSpeechEnd;
        int _silentFrames;
        long _lastCommitTo;
        readonly List<double> _histRms = new List<double>();
        readonly List<bool> _histSpeech = new List<bool>();
        long _histBase;   // frame index of _histRms[0]
        readonly long _base;   // absolute sample of frame 0: events carry absolute samples

        public UtteranceSegmenter(int pauseMs, int maxUtteranceMs) : this(pauseMs, maxUtteranceMs, 0) { }

        // Starts mid-stream (Task 23: the local engine taking over from Cloud): the first sample fed is startSample.
        public UtteranceSegmenter(int pauseMs, int maxUtteranceMs, long startSample)
        {
            _pauseFrames = Math.Max(1, (int)Math.Ceiling(pauseMs / 30.0));
            _maxSamples = (long)maxUtteranceMs * 16;
            if (startSample < 0) startSample = 0;
            _base = startSample;
            _position = startSample;
            _lastCommitTo = startSample;
            _lastSpeechEnd = startSample;
        }

        public long Position { get { return _position; } }
        public long OpenFrom { get { return _openFrom; } }

        public List<SegmentEvent> Feed(short[] buf, int count)
        {
            List<SegmentEvent> events = new List<SegmentEvent>();
            int i = 0;
            while (i < count)
            {
                int n = Math.Min(FrameSize - _fill, count - i);
                Array.Copy(buf, i, _frame, _fill, n);
                _fill += n; i += n; _position += n;
                if (_fill == FrameSize)
                {
                    _fill = 0;
                    ProcessFrame(events);
                }
            }
            return events;
        }

        public SegmentEvent Flush()
        {
            if (_openFrom < 0) return null;
            SegmentEvent e = new SegmentEvent();
            e.Kind = SegmentKind.Commit; e.FromSample = _openFrom; e.ToSample = _position; e.Forced = false;
            _lastCommitTo = _position;
            _openFrom = -1; _run = 0; _silentFrames = 0;
            return e;
        }

        void ProcessFrame(List<SegmentEvent> events)
        {
            long start = _base + _frameCount * FrameSize;
            long end = start + FrameSize;
            double sum = 0;
            for (int k = 0; k < FrameSize; k++) { double v = _frame[k] / 32768.0; sum += v * v; }
            double rms = Math.Sqrt(sum / FrameSize);
            bool speech = rms >= Math.Max(0.006, 3.0 * _noiseFloor);
            if (!speech)
            {
                _noiseFloor = _noiseFloor * 0.95 + rms * 0.05;
                if (_noiseFloor < 0.0005) _noiseFloor = 0.0005;
                if (_noiseFloor > 0.05) _noiseFloor = 0.05;
            }
            _histRms.Add(rms); _histSpeech.Add(speech);
            if (_histRms.Count > 128) { _histRms.RemoveAt(0); _histSpeech.RemoveAt(0); _histBase++; }
            _frameCount++;

            if (_openFrom < 0)
            {
                if (speech)
                {
                    if (_run == 0) _runStart = start;
                    _run++;
                    if (_run >= MinSpeechFrames)
                    {
                        _openFrom = Math.Max(_runStart - PreRoll, _lastCommitTo);
                        _lastSpeechEnd = end; _silentFrames = 0; _run = 0;
                        events.Add(MakeStart(_openFrom));
                    }
                }
                else _run = 0;
                return;
            }

            if (speech) { _lastSpeechEnd = end; _silentFrames = 0; }
            else
            {
                _silentFrames++;
                if (_silentFrames >= _pauseFrames)
                {
                    SegmentEvent c = new SegmentEvent();
                    c.Kind = SegmentKind.Commit; c.FromSample = _openFrom; c.Forced = false;
                    c.ToSample = Math.Min(_lastSpeechEnd + Tail, _position);
                    _lastCommitTo = c.ToSample;
                    _openFrom = -1; _run = 0; _silentFrames = 0;
                    events.Add(c);
                    return;
                }
            }

            if (end - _openFrom >= _maxSamples)
            {
                long cut = -1; double best = double.MaxValue;
                for (int h = 0; h < _histRms.Count; h++)
                {
                    long fs = _base + (_histBase + h) * FrameSize;
                    if (fs < end - CutWindow || fs <= _openFrom) continue;
                    if (_histRms[h] < best) { best = _histRms[h]; cut = fs; }
                }
                if (cut < 0) cut = start;
                SegmentEvent f = new SegmentEvent();
                f.Kind = SegmentKind.Commit; f.FromSample = _openFrom; f.ToSample = cut; f.Forced = true;
                events.Add(f);
                _lastCommitTo = cut;
                _openFrom = -1; _run = 0; _silentFrames = 0;
                // frames after the cut that are speech continue into a new utterance opened at the cut
                long lastSpeech = -1; int trailing = 0;
                for (int h = 0; h < _histRms.Count; h++)
                {
                    long fs = _base + (_histBase + h) * FrameSize;
                    if (fs < cut) continue;
                    if (_histSpeech[h]) { lastSpeech = fs + FrameSize; trailing = 0; } else trailing++;
                }
                if (lastSpeech >= 0)
                {
                    _openFrom = cut; _lastSpeechEnd = lastSpeech; _silentFrames = trailing;
                    events.Add(MakeStart(cut));
                }
            }
        }

        static SegmentEvent MakeStart(long from)
        {
            SegmentEvent s = new SegmentEvent();
            s.Kind = SegmentKind.Start; s.FromSample = from; s.ToSample = from; s.Forced = false;
            return s;
        }
    }

    public sealed class InferenceOptions { public string Language; public string Prompt; public int AudioCtx; public bool Vad = true;
        public bool Partial; public string ResponseFormat = "verbose_json"; public float TemperatureInc = 0f; public bool NoTimestamps; }
    public sealed class InferenceResult { public bool Ok; public string Text; public string LanguageCode; public string Error; public int ElapsedMs; }
    public interface IWhisperBackend { InferenceResult Transcribe(short[] pcm, int count, InferenceOptions o); }

    public static class LangCodes
    {
        public static string FromWhisperName(string nameOrCode)
        {
            if (nameOrCode == null) return null;
            string n = nameOrCode.Trim().ToLowerInvariant();
            if (n.Length == 0) return null;
            switch (n)
            {
                case "english": return "en";
                case "tagalog": return "tl";
                case "filipino": return "tl";
                case "spanish": return "es";
                case "japanese": return "ja";
                case "chinese": return "zh";
                case "korean": return "ko";
            }
            return n;
        }
    }

    public static class MiniJson
    {
        // Reads a string value of a top-level key of a JSON object; null when absent or not a string.
        public static string ReadTopLevelString(string json, string key)
        {
            if (json == null || key == null) return null;
            int i = 0, n = json.Length, depth = 0;
            while (i < n)
            {
                char c = json[i];
                if (c == '{' || c == '[') { depth++; i++; }
                else if (c == '}' || c == ']') { depth--; i++; }
                else if (c == '"')
                {
                    int end; string s = ReadString(json, i, out end);
                    i = end;
                    if (depth == 1 && s == key)
                    {
                        while (i < n && char.IsWhiteSpace(json[i])) i++;
                        if (i < n && json[i] == ':')
                        {
                            i++;
                            while (i < n && char.IsWhiteSpace(json[i])) i++;
                            if (i < n && json[i] == '"') { int e2; return ReadString(json, i, out e2); }
                            return null;
                        }
                    }
                }
                else i++;
            }
            return null;
        }

        static string ReadString(string j, int start, out int end)
        {
            StringBuilder sb = new StringBuilder();
            int i = start + 1;
            while (i < j.Length)
            {
                char c = j[i];
                if (c == '"') { end = i + 1; return sb.ToString(); }
                if (c == '\\' && i + 1 < j.Length)
                {
                    char e = j[i + 1]; i += 2;
                    switch (e)
                    {
                        case 'n': sb.Append('\n'); break;
                        case 'r': sb.Append('\r'); break;
                        case 't': sb.Append('\t'); break;
                        case 'b': sb.Append('\b'); break;
                        case 'f': sb.Append('\f'); break;
                        case 'u':
                            int cp;
                            if (i + 4 <= j.Length && int.TryParse(j.Substring(i, 4), System.Globalization.NumberStyles.HexNumber, System.Globalization.CultureInfo.InvariantCulture, out cp)) { sb.Append((char)cp); i += 4; }
                            break;
                        default: sb.Append(e); break;
                    }
                    continue;
                }
                sb.Append(c); i++;
            }
            end = j.Length;
            return sb.ToString();
        }
    }

    public sealed class WhisperServerClient : IWhisperBackend
    {
        readonly string _base; readonly int _timeoutMs;
        public WhisperServerClient(string baseUrl, int timeoutMs) { _base = baseUrl.TrimEnd('/'); _timeoutMs = timeoutMs; }

        public bool IsHealthy(int timeoutMs)
        {
            try
            {
                System.Net.HttpWebRequest req = (System.Net.HttpWebRequest)System.Net.WebRequest.Create(_base + "/health");
                req.Proxy = null; req.Timeout = timeoutMs; req.ReadWriteTimeout = timeoutMs; req.Method = "GET";
                Tune(req);
                using (System.Net.HttpWebResponse r = (System.Net.HttpWebResponse)req.GetResponse())
                    return (int)r.StatusCode == 200;
            }
            catch (System.Net.WebException we) { CloseResponse(we); return false; }
            catch (Exception) { return false; }
        }

        static void Tune(System.Net.HttpWebRequest req)
        {
            req.ServicePoint.Expect100Continue = false;
            if (req.ServicePoint.ConnectionLimit < 4) req.ServicePoint.ConnectionLimit = 4;
        }

        static int CloseResponse(System.Net.WebException we)
        {
            int code = 0;
            System.Net.HttpWebResponse hr = we.Response as System.Net.HttpWebResponse;
            if (hr != null) { code = (int)hr.StatusCode; }
            if (we.Response != null) { try { we.Response.Close(); } catch (Exception) { } }
            return code;
        }

        static void Field(Stream s, string boundary, string name, string value)
        {
            byte[] b = new UTF8Encoding(false).GetBytes("--" + boundary + "\r\nContent-Disposition: form-data; name=\"" + name + "\"\r\n\r\n" + value + "\r\n");
            s.Write(b, 0, b.Length);
        }

        public InferenceResult Transcribe(short[] pcm, int count, InferenceOptions o)
        {
            InferenceResult res = new InferenceResult();
            System.Diagnostics.Stopwatch sw = System.Diagnostics.Stopwatch.StartNew();
            try
            {
                if (o == null) o = new InferenceOptions();
                if (count > pcm.Length) count = pcm.Length;
                if (count < 0) count = 0;
                string boundary = "----ats" + Guid.NewGuid().ToString("N");
                MemoryStream body = new MemoryStream();
                byte[] fh = Encoding.ASCII.GetBytes("--" + boundary + "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n");
                body.Write(fh, 0, fh.Length);
                BinaryWriter bw = new BinaryWriter(body);
                int dataBytes = count * 2;
                bw.Write(new char[] { 'R', 'I', 'F', 'F' }); bw.Write(36 + dataBytes);
                bw.Write(new char[] { 'W', 'A', 'V', 'E' }); bw.Write(new char[] { 'f', 'm', 't', ' ' });
                bw.Write(16); bw.Write((short)1); bw.Write((short)1); bw.Write(16000); bw.Write(32000); bw.Write((short)2); bw.Write((short)16);
                bw.Write(new char[] { 'd', 'a', 't', 'a' }); bw.Write(dataBytes);
                for (int i = 0; i < count; i++) bw.Write(pcm[i]);
                bw.Flush();
                byte[] crlf = Encoding.ASCII.GetBytes("\r\n"); body.Write(crlf, 0, 2);
                Field(body, boundary, "response_format", string.IsNullOrEmpty(o.ResponseFormat) ? "verbose_json" : o.ResponseFormat);
                Field(body, boundary, "language", string.IsNullOrEmpty(o.Language) ? "auto" : o.Language);
                Field(body, boundary, "audio_ctx", o.AudioCtx.ToString(System.Globalization.CultureInfo.InvariantCulture));
                Field(body, boundary, "vad", o.Vad ? "true" : "false");
                if (!string.IsNullOrEmpty(o.Prompt)) Field(body, boundary, "prompt", o.Prompt);
                Field(body, boundary, "suppress_nst", "true");
                Field(body, boundary, "temperature_inc", o.TemperatureInc.ToString(System.Globalization.CultureInfo.InvariantCulture));
                if (o.NoTimestamps) Field(body, boundary, "no_timestamps", "true");
                byte[] end = Encoding.ASCII.GetBytes("--" + boundary + "--\r\n"); body.Write(end, 0, end.Length);
                byte[] payload = body.ToArray();

                System.Net.HttpWebRequest req = (System.Net.HttpWebRequest)System.Net.WebRequest.Create(_base + "/inference");
                req.Proxy = null; req.Timeout = _timeoutMs; req.ReadWriteTimeout = _timeoutMs; req.Method = "POST";
                req.ContentType = "multipart/form-data; boundary=" + boundary; req.ContentLength = payload.Length;
                Tune(req);
                using (Stream rs = req.GetRequestStream()) rs.Write(payload, 0, payload.Length);
                string text;
                using (System.Net.HttpWebResponse resp = (System.Net.HttpWebResponse)req.GetResponse())
                {
                    if ((int)resp.StatusCode != 200) { res.Error = "HTTP " + (int)resp.StatusCode; return res; }
                    using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) text = sr.ReadToEnd();
                }
                string t = MiniJson.ReadTopLevelString(text, "text");
                if (t == null) { res.Error = "unparsable response (no text)"; return res; }
                res.Text = t;
                res.LanguageCode = LangCodes.FromWhisperName(MiniJson.ReadTopLevelString(text, "language"));
                res.Ok = true;
            }
            catch (System.Net.WebException we)
            {
                res.Ok = false;
                int code = CloseResponse(we);
                res.Error = code != 0 ? "HTTP " + code : "WebException: " + we.Message;
            }
            catch (Exception ex) { res.Ok = false; res.Error = ex.GetType().Name + ": " + ex.Message; }
            finally { sw.Stop(); res.ElapsedMs = (int)sw.ElapsedMilliseconds; }
            return res;
        }
    }

    // EndSample: the end of the committed utterance (exclusive); 0 = unknown (fallback chunk lines).
    public sealed class LiveLine { public long StartSample; public long EndSample; public DateTime WallClock; public string Text; public string Lang; }

    // Copy audio ranges (spec 5.6), in samples of the 16 kHz master: 960000 per minute, 625 ticks per sample.
    public static class ClipRange
    {
        public const string OrderReason = "From must be earlier than To.";
        public const string OutsideReason = "The chosen time is outside the recording.";

        // The last N minutes, [max(0, total - N min), total]; N <= 0 is the whole recording.
        public static long[] Last(long total, int minutes)
        {
            if (total < 0) total = 0;
            if (minutes <= 0) return new long[] { 0, total };
            return new long[] { Math.Max(0L, total - (long)minutes * 960000L), total };
        }

        // The sample at wall-clock time t: floor((t - startLocal) / 625 ticks), negative before the start.
        public static long SampleAt(DateTime startLocal, DateTime t)
        {
            long ticks = (t - startLocal).Ticks;
            long q = ticks / 625;
            if (ticks % 625 != 0 && ticks < 0) q--;
            return q;
        }

        // null when [from, to) is a valid range of a recording with total samples, else the reason shown.
        public static string Check(long from, long to, long total)
        {
            if (from >= to) return OrderReason;
            if (from < 0 || to > total) return OutsideReason;
            return null;
        }

        // Lines first..last (inclusive): from the first line's start to the last line's own end when it is
        // known (after its start), else to the next line's start, else to the end of the recording.
        public static long[] FromLines(LiveLine[] lines, int first, int last, long total)
        {
            if (lines == null) throw new ArgumentNullException("lines");
            if (first < 0 || last < first || last >= lines.Length) throw new ArgumentOutOfRangeException("first");
            long from = lines[first].StartSample;
            LiveLine l = lines[last];
            long to;
            if (l.EndSample > l.StartSample) to = l.EndSample;
            else if (last + 1 < lines.Length) to = lines[last + 1].StartSample;
            else to = total;
            return new long[] { from, to };
        }
    }

    public sealed class LiveSessionInfo
    {
        public DateTime StartLocal; public string Model; public string LanguageLabel; public string Engine;
        public string MasterWav; public string FinalTranscript; public bool Finished;
        public bool Stopped;   // capture has stopped (status.json recording:false); the final pass may still run
    }

    // Lag (spec 5.2), on the audio clock: how far the newest text trails the audio. 0 when no speech is
    // pending (pendingFrom < 0), so silence never raises it. Otherwise now - max(end of the newest audio that
    // produced text, start of the oldest pending speech); bounding by the pending start keeps a silent gap
    // before new speech out of the lag.
    public static class LiveLag
    {
        public static double Seconds(long available, long lastTextEnd, long pendingFrom)
        {
            if (pendingFrom < 0) return 0.0;
            long d = available - Math.Max(lastTextEnd, pendingFrom);
            return d > 0 ? d / 16000.0 : 0.0;
        }
    }

    // Spec 5.2 delay warning, driven by the UI with the lag and a millisecond clock. Shows after lag > 15 s
    // for 20 s without a break; hides after lag < 5 s for 10 s without a break. Dismiss hides it at once and
    // keeps it hidden for 5 minutes, unless lag reaches the lag at dismiss + 15 s (then it shows at once).
    // When the 5 minutes end, the 20 s rule applies again, counted from the start of the unbroken run.
    // UI thread only.
    public sealed class LagWarning
    {
        const double HighSec = 15.0, LowSec = 5.0, WorseBySec = 15.0;
        const long ShowAfterMs = 20000, HideAfterMs = 10000, SuppressMs = 300000;
        bool _visible;
        bool _inHigh, _inLow;
        long _highSince, _lowSince;
        bool _suppressed;
        long _suppressUntil;
        double _dismissLag;

        public bool Visible { get { return _visible; } }

        // Returns "show" or "hide" when the banner should change, else "".
        public string Update(double lagSec, long nowMs)
        {
            if (lagSec > HighSec) { if (!_inHigh) { _inHigh = true; _highSince = nowMs; } }
            else _inHigh = false;
            if (lagSec < LowSec) { if (!_inLow) { _inLow = true; _lowSince = nowMs; } }
            else _inLow = false;
            if (_visible)
            {
                if (_inLow && nowMs - _lowSince >= HideAfterMs) { _visible = false; return "hide"; }
                return "";
            }
            if (_suppressed)
            {
                if (lagSec >= _dismissLag + WorseBySec) { _suppressed = false; _visible = true; return "show"; }
                if (nowMs < _suppressUntil) return "";
                _suppressed = false;
            }
            if (_inHigh && nowMs - _highSince >= ShowAfterMs) { _visible = true; return "show"; }
            return "";
        }

        public void Dismiss(double lagSec, long nowMs)
        {
            _visible = false;
            _suppressed = true;
            _suppressUntil = nowMs + SuppressMs;
            _dismissLag = lagSec;
        }

        // Pill colour: "ok" below 5 s, "busy" from 5 to 15 s inclusive, "error" above 15 s.
        public static string Tone(double lagSec)
        {
            if (lagSec < LowSec) return "ok";
            if (lagSec <= HighSec) return "busy";
            return "error";
        }
    }

    public static class LiveFormat
    {
        static readonly CultureInfo En = new CultureInfo("en-US");

        // The word-aligned prefix two consecutive partials agree on (null counts as ""). The common prefix is
        // kept whole when it is all of current or ends at a word boundary in both strings; otherwise it is cut
        // back to just after its last whitespace, or to "" when it has none.
        public static string StablePrefix(string previous, string current)
        {
            string a = previous ?? "", b = current ?? "";
            int n = Math.Min(a.Length, b.Length), c = 0;
            while (c < n && a[c] == b[c]) c++;
            if (c == b.Length) return b;
            bool aBoundary = c >= a.Length || char.IsWhiteSpace(a[c]);
            if (aBoundary && char.IsWhiteSpace(b[c])) return b.Substring(0, c);
            int k = c - 1;
            while (k >= 0 && !char.IsWhiteSpace(b[k])) k--;
            return k < 0 ? "" : b.Substring(0, k + 1);
        }

        // Returns the quoted, RFC 8259-escaped JSON string (null becomes "").
        public static string Json(string s)
        {
            StringBuilder sb = new StringBuilder((s == null ? 0 : s.Length) + 2);
            sb.Append('"');
            if (s != null)
            {
                for (int i = 0; i < s.Length; i++)
                {
                    char c = s[i];
                    switch (c)
                    {
                        case '"': sb.Append("\\\""); break;
                        case '\\': sb.Append("\\\\"); break;
                        case '\n': sb.Append("\\n"); break;
                        case '\r': sb.Append("\\r"); break;
                        case '\t': sb.Append("\\t"); break;
                        case '\b': sb.Append("\\b"); break;
                        case '\f': sb.Append("\\f"); break;
                        default:
                            if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                            else sb.Append(c);
                            break;
                    }
                }
            }
            sb.Append('"');
            return sb.ToString();
        }

        public static string ForAi(LiveSessionInfo info, LiveLine[] lines, string partial, int lastMinutes, DateTime nowLocal)
        {
            StringBuilder sb = new StringBuilder(4096);
            string range = lastMinutes <= 0 ? "whole meeting" : "last " + lastMinutes.ToString(CultureInfo.InvariantCulture) + " min";
            sb.Append("# Live meeting transcript (").Append(range).Append(") \u2014 ").Append(nowLocal.ToString("h:mm tt", En)).Append('\n');
            sb.Append("Language: ").Append(info.LanguageLabel).Append(" \u00b7 Model: ").Append(info.Model).Append(" \u00b7 live ASR, may contain errors\n");
            sb.Append('\n');
            DateTime cutoff = lastMinutes <= 0 ? DateTime.MinValue : nowLocal.AddMinutes(-lastMinutes);
            int count = 0;
            if (lines != null)
            {
                for (int i = 0; i < lines.Length; i++)
                {
                    LiveLine l = lines[i];
                    if (l == null || l.WallClock < cutoff) continue;
                    sb.Append('[').Append(l.WallClock.ToString("HH:mm:ss", CultureInfo.InvariantCulture)).Append("] ").Append(l.Text).Append('\n');
                    count++;
                }
            }
            if (!string.IsNullOrEmpty(partial))
            {
                sb.Append('[').Append(nowLocal.ToString("HH:mm:ss", CultureInfo.InvariantCulture)).Append("] (ongoing \u2014 may change) ").Append(partial).Append('\n');
                count++;
            }
            if (count == 0)
            {
                if (lines != null && lines.Length > 0 && lastMinutes > 0) sb.Append("(nothing new said in the last ").Append(lastMinutes.ToString(CultureInfo.InvariantCulture)).Append(" min)\n");
                else sb.Append("(nothing said yet)\n");
            }
            // Same status lines as LiveSession.Format (MCP); keep both byte-identical.
            if (info.Finished)
            {
                if (string.IsNullOrEmpty(info.FinalTranscript)) sb.Append("Status: recording finished\n");
                else sb.Append("Status: recording finished \u2014 final transcript: ").Append(info.FinalTranscript).Append('\n');
            }
            else if (info.Stopped) sb.Append("Status: recording stopped \u2014 final transcript in progress\n");
            return sb.ToString();
        }
    }

    public sealed class LiveStore : IDisposable
    {
        // Minimum gap between automatic status.json writes (tests set 0).
        public static int MinStatusIntervalMs = 1000;
        // After Stop the UI thread can be busy for minutes (final pass, transcript formatting),
        // so until Finish a thread-pool timer keeps status.json "updated" fresh: MCP reads an
        // unfinished session whose status.json is older than 30 s as ended without finishing.
        public static int HeartbeatMs = 2000;

        readonly object _lock = new object();      // in-memory state
        readonly object _fileLock = new object();  // serializes file writes
        readonly List<LiveLine> _lines = new List<LiveLine>();
        readonly LiveSessionInfo _info;
        readonly string _dir, _transcriptPath, _statusPath, _pointerPath;
        StreamWriter _writer;
        string _partial = "";
        double _delay, _lag; string _snapshot = ""; bool _recording = true;
        int _version;
        readonly Stopwatch _clock = Stopwatch.StartNew();
        long _lastStatusMs;
        bool _closed;
        bool _hasWrittenStatus;
        System.Threading.Timer _heartbeat;
        bool _disposed;

        public LiveStore(string sessionDir, LiveSessionInfo info, string pointerPath)
        {
            _info = info; _dir = sessionDir; _pointerPath = pointerPath;
            Directory.CreateDirectory(sessionDir);
            _transcriptPath = Path.Combine(sessionDir, "transcript.md");
            _statusPath = Path.Combine(sessionDir, "status.json");
            FileStream fs = new FileStream(_transcriptPath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
            _writer = new StreamWriter(fs, new UTF8Encoding(false));
            _writer.NewLine = "\n";
            _writer.Write("# Live transcript \u2014 " + info.StartLocal.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) + "\n");
            _writer.Write("Model: " + info.Model + " \u00b7 Engine: " + info.Engine + "\n\n");
            _writer.Flush();
            WriteStatus(true);
            WritePointer("recording");
        }

        public LiveSessionInfo Info { get { return _info; } }
        // A disposed store never writes status.json or the pointer again (Save here may have moved its folder).
        public bool IsDisposed { get { lock (_lock) return _disposed; } }
        public int Version { get { lock (_lock) return _version; } }
        public string Partial { get { lock (_lock) return _partial; } }

        public LiveLine[] Lines() { lock (_lock) return _lines.ToArray(); }

        public void Commit(LiveLine line)
        {
            if (line == null) return;
            string text = (line.Text ?? "").Replace("\r", " ").Replace("\n", " ").Trim();
            line.Text = text;
            line.WallClock = new DateTime(line.WallClock.Ticks - (line.WallClock.Ticks % TimeSpan.TicksPerSecond), line.WallClock.Kind);
            lock (_lock)
            {
                if (_info.Finished) return;
                _lines.Add(line);
                _partial = "";
                _version++;
                try
                {
                    if (_writer != null)
                    {
                        _writer.Write("[" + line.WallClock.ToString("HH:mm:ss", CultureInfo.InvariantCulture) + "] " + text + "\n");
                        _writer.Flush();
                    }
                }
                catch (IOException) { }
                catch (ObjectDisposedException) { }
            }
        }

        public void SetPartial(string text)
        {
            text = (text ?? "").Replace("\r", " ").Replace("\n", " ").Trim();
            lock (_lock)
            {
                if (_info.Finished || _partial == text) return;
                _partial = text; _version++;
            }
        }

        public void SetLanguageLabel(string label)
        {
            lock (_lock) { _info.LanguageLabel = label; _version++; }
        }

        public void UpdateStatus(double delaySec, string latestSnapshot, bool recording)
        {
            UpdateStatus(delaySec, 0.0, latestSnapshot, recording);
        }

        public void UpdateStatus(double delaySec, double lagSec, string latestSnapshot, bool recording)
        {
            bool force;
            lock (_lock)
            {
                if (_disposed) return;
                string snap = latestSnapshot ?? "";
                bool changed = _delay != delaySec || _lag != lagSec || _snapshot != snap || _recording != recording;
                force = _recording != recording || _snapshot != snap;
                _delay = delaySec; _lag = lagSec; _snapshot = snap; _recording = recording;
                _info.Stopped = !recording;
                if (changed) _version++;
                if (!recording && !_info.Finished && !_disposed && _heartbeat == null && HeartbeatMs > 0)
                    _heartbeat = new System.Threading.Timer(Heartbeat, null, HeartbeatMs, HeartbeatMs);
            }
            WriteStatus(force);
        }

        // Thread-pool timer callback (C# only): rewrites status.json while stopped but not finished.
        void Heartbeat(object state)
        {
            lock (_lock) { if (_disposed || _info.Finished || _recording) return; }
            try { WriteStatus(false); } catch (Exception) { }
        }

        void StopHeartbeat()
        {
            System.Threading.Timer t;
            lock (_lock) { t = _heartbeat; _heartbeat = null; }
            if (t != null) t.Dispose();
        }

        public void Finish(string finalTranscriptPath, string note)
        {
            lock (_lock)
            {
                _info.Finished = true;
                if (!string.IsNullOrEmpty(finalTranscriptPath)) _info.FinalTranscript = finalTranscriptPath;
                _recording = false; _info.Stopped = true;
                _partial = "";
                _version++;
                try
                {
                    if (_writer != null)
                    {
                        if (!_closed) { _writer.Write("\n--- recording finished ---\n"); _closed = true; }
                        if (!string.IsNullOrEmpty(note)) _writer.Write(note.Replace("\r", " ").Replace("\n", " ") + "\n");
                        if (!string.IsNullOrEmpty(finalTranscriptPath)) _writer.Write("Final transcript: " + finalTranscriptPath + "\n");
                        _writer.Flush();
                    }
                }
                catch (IOException) { }
            }
            StopHeartbeat();
            WriteStatus(true);
            // The pointer follows the newest recording: an older session whose final pass
            // ends after a newer Record never moves it back. Written when it is missing or
            // unreadable, or still names this session.
            if (!string.IsNullOrEmpty(_pointerPath))
            {
                string cur = ReadPointerDir(_pointerPath);
                if (cur == null || NormalDir(cur) == null || SameDir(cur, _dir)) WritePointer("finished");
            }
        }

        // True when the pointer file names sessionDir (full paths, case-insensitive, a
        // trailing separator ignored). False when it is missing, unreadable or names another.
        public static bool PointerNames(string pointerPath, string sessionDir)
        {
            if (string.IsNullOrEmpty(pointerPath) || string.IsNullOrEmpty(sessionDir)) return false;
            string cur = ReadPointerDir(pointerPath);
            return cur != null && SameDir(cur, sessionDir);
        }

        static bool SameDir(string a, string b)
        {
            string x = NormalDir(a), y = NormalDir(b);
            return x != null && y != null && string.Equals(x, y, StringComparison.OrdinalIgnoreCase);
        }

        static string NormalDir(string p)
        {
            if (string.IsNullOrEmpty(p)) return null;
            try
            {
                string f = Path.GetFullPath(p);
                string root = Path.GetPathRoot(f) ?? "";
                while (f.Length > root.Length && (f.EndsWith("\\") || f.EndsWith("/"))) f = f.Substring(0, f.Length - 1);
                return f;
            }
            catch (Exception) { return null; }
        }

        // The pointer's "sessionDir" string, or null when the file is missing or unreadable.
        static string ReadPointerDir(string pointerPath)
        {
            return ParsePointerDir(ReadPointerText(pointerPath));
        }

        static string ReadPointerText(string pointerPath)
        {
            string text = null;
            for (int i = 0; i < 3 && text == null; i++)
            {
                try
                {
                    if (!File.Exists(pointerPath)) return null;
                    using (FileStream fs = new FileStream(pointerPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    using (StreamReader r = new StreamReader(fs, Encoding.UTF8))
                        text = r.ReadToEnd();
                }
                catch (FileNotFoundException) { return null; }
                catch (DirectoryNotFoundException) { return null; }
                catch (IOException) { Thread.Sleep(20); }
                catch (UnauthorizedAccessException) { Thread.Sleep(20); }
            }
            return text;
        }

        static string ParsePointerDir(string text)
        {
            if (text == null) return null;
            int k = text.IndexOf("\"sessionDir\"", StringComparison.Ordinal);
            if (k < 0) return null;
            int i2 = k + 12;
            while (i2 < text.Length && char.IsWhiteSpace(text[i2])) i2++;
            if (i2 >= text.Length || text[i2] != ':') return null;
            i2++;
            while (i2 < text.Length && char.IsWhiteSpace(text[i2])) i2++;
            if (i2 >= text.Length || text[i2] != '"') return null;
            i2++;
            StringBuilder sb = new StringBuilder();
            while (i2 < text.Length)
            {
                char c = text[i2++];
                if (c == '"') return sb.ToString();
                if (c != '\\') { sb.Append(c); continue; }
                if (i2 >= text.Length) return null;
                char e = text[i2++];
                switch (e)
                {
                    case '"': sb.Append('"'); break;
                    case '\\': sb.Append('\\'); break;
                    case '/': sb.Append('/'); break;
                    case 'b': sb.Append('\b'); break;
                    case 'f': sb.Append('\f'); break;
                    case 'n': sb.Append('\n'); break;
                    case 'r': sb.Append('\r'); break;
                    case 't': sb.Append('\t'); break;
                    case 'u':
                        int code;
                        if (i2 + 4 > text.Length || !int.TryParse(text.Substring(i2, 4), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out code)) return null;
                        sb.Append((char)code); i2 += 4; break;
                    default: return null;
                }
            }
            return null;
        }

        public void Dispose()
        {
            StopHeartbeat();
            lock (_lock)
            {
                _disposed = true;
                if (_writer != null) { try { _writer.Dispose(); } catch (IOException) { } _writer = null; }
            }
        }

        static string Iso(DateTime d) { return d.ToString("yyyy-MM-dd'T'HH:mm:sszzz", CultureInfo.InvariantCulture); }

        void WriteStatus(bool force)
        {
            lock (_fileLock)
            {
            string json;
            lock (_lock)
            {
                if (_disposed) return;
                long now = _clock.ElapsedMilliseconds;
                if (!force && _hasWrittenStatus && now - _lastStatusMs < MinStatusIntervalMs) return;
                _lastStatusMs = now; _hasWrittenStatus = true;
                bool locked = _info.LanguageLabel != null && !_info.LanguageLabel.StartsWith("auto", StringComparison.OrdinalIgnoreCase);
                StringBuilder sb = new StringBuilder(512);
                sb.Append("{\n");
                sb.Append("  \"sessionStart\": ").Append(LiveFormat.Json(Iso(_info.StartLocal))).Append(",\n");
                sb.Append("  \"recording\": ").Append(_recording ? "true" : "false").Append(",\n");
                sb.Append("  \"finished\": ").Append(_info.Finished ? "true" : "false").Append(",\n");
                sb.Append("  \"language\": ").Append(LiveFormat.Json(_info.LanguageLabel)).Append(",\n");
                sb.Append("  \"languageLocked\": ").Append(locked ? "true" : "false").Append(",\n");
                sb.Append("  \"model\": ").Append(LiveFormat.Json(_info.Model)).Append(",\n");
                sb.Append("  \"engine\": ").Append(LiveFormat.Json(_info.Engine)).Append(",\n");
                sb.Append("  \"delaySeconds\": ").Append(_delay.ToString("0.0", CultureInfo.InvariantCulture)).Append(",\n");
                sb.Append("  \"lagSeconds\": ").Append(_lag.ToString("0.0", CultureInfo.InvariantCulture)).Append(",\n");
                sb.Append("  \"partial\": ").Append(LiveFormat.Json(_partial)).Append(",\n");
                sb.Append("  \"latestSnapshot\": ").Append(LiveFormat.Json(_snapshot)).Append(",\n");
                sb.Append("  \"masterWav\": ").Append(LiveFormat.Json(_info.MasterWav)).Append(",\n");
                sb.Append("  \"finalTranscript\": ").Append(LiveFormat.Json(_info.FinalTranscript)).Append(",\n");
                sb.Append("  \"transcriptPath\": ").Append(LiveFormat.Json(_transcriptPath)).Append(",\n");
                sb.Append("  \"updated\": ").Append(LiveFormat.Json(Iso(DateTime.Now))).Append("\n");
                sb.Append("}\n");
                json = sb.ToString();
            }
            try { WriteAtomic(_statusPath, json); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
        }

        void WritePointer(string status)
        {
            if (string.IsNullOrEmpty(_pointerPath)) return;
            lock (_lock) { if (_disposed) return; }
            lock (_fileLock) WritePointerFile(_pointerPath, _dir, status);
        }

        static bool WritePointerFile(string pointerPath, string sessionDir, string status)
        {
            string json = "{\"sessionDir\":" + LiveFormat.Json(sessionDir) + ",\"status\":" + LiveFormat.Json(status) + ",\"updated\":" + LiveFormat.Json(Iso(DateTime.Now)) + "}\n";
            try
            {
                string d = Path.GetDirectoryName(pointerPath);
                if (!string.IsNullOrEmpty(d)) Directory.CreateDirectory(d);
                WriteAtomic(pointerPath, json);
                return true;
            }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        // ---- After Save here (spec 5.5). The move starts only once the store is finished and
        // disposed, so these work on the files and never on a live store's state. ----

        const string EndMarkerLine = "--- recording finished ---";
        // Sessions recorded before the English sweep (Task 25b) end with this marker; it still counts.
        const string LegacyEndMarkerLine = "--- tapos na ang recording ---";
        const string FinalLinePrefix = "Final transcript: ";

        // Rewrites only the values of masterWav, finalTranscript, transcriptPath (<sessionDir>\transcript.md)
        // and latestSnapshot in <sessionDir>\status.json; every other byte and the key order stay. Atomic
        // (temp + File.Replace). False when status.json is missing, not a JSON object, or cannot be written.
        public static bool RewriteStatusPaths(string sessionDir, string masterWav, string finalTranscript, string latestSnapshot)
        {
            if (string.IsNullOrEmpty(sessionDir)) return false;
            List<KeyValuePair<string, string>> edits = new List<KeyValuePair<string, string>>();
            edits.Add(new KeyValuePair<string, string>("latestSnapshot", LiveFormat.Json(latestSnapshot ?? "")));
            edits.Add(new KeyValuePair<string, string>("masterWav", LiveFormat.Json(masterWav ?? "")));
            edits.Add(new KeyValuePair<string, string>("finalTranscript", LiveFormat.Json(finalTranscript ?? "")));
            edits.Add(new KeyValuePair<string, string>("transcriptPath", LiveFormat.Json(Path.Combine(sessionDir, "transcript.md"))));
            return EditStatusFile(Path.Combine(sessionDir, "status.json"), edits);
        }

        // Points current-session.json at newDir, only when it names oldDir now. Keeps its status and
        // refreshes "updated". False when the pointer is missing, unreadable, names another session
        // (a newer Record), or cannot be written.
        public static bool MovePointer(string pointerPath, string oldDir, string newDir)
        {
            if (string.IsNullOrEmpty(pointerPath) || string.IsNullOrEmpty(oldDir) || string.IsNullOrEmpty(newDir)) return false;
            string text = ReadPointerText(pointerPath);
            string cur = ParsePointerDir(text);
            if (cur == null || !SameDir(cur, oldDir)) return false;
            string status = "finished";
            try
            {
                Dictionary<string, object> o = JsonLite.Parse(text) as Dictionary<string, object>;
                object v;
                if (o != null && o.TryGetValue("status", out v) && v is string) status = (string)v;
            }
            catch (Exception) { }
            return WritePointerFile(pointerPath, newDir, status);
        }

        // Finish for a session that has no store in memory (startup recovery): the end marker once,
        // the note and "Final transcript: <path>" lines, status.json finished=true, recording=false
        // and finalTranscript (when given), and the pointer under Finish's rule (written only when it
        // is missing, unreadable or names this session). Best effort: IO errors are swallowed.
        public static void FinishExisting(string sessionDir, string finalTranscriptPath, string note, string pointerPath)
        {
            if (string.IsNullOrEmpty(sessionDir)) return;
            string md = Path.Combine(sessionDir, "transcript.md");
            try
            {
                byte[] raw = ReadAllShared(md);
                bool closed = false;
                if (raw != null)
                {
                    foreach (string row in new UTF8Encoding(false).GetString(raw).Split('\n'))
                    {
                        string r = row.TrimEnd('\r');
                        if (r == EndMarkerLine || r == LegacyEndMarkerLine) { closed = true; break; }
                    }
                }
                StringBuilder sb = new StringBuilder();
                if (!closed) sb.Append("\n" + EndMarkerLine + "\n");
                if (!string.IsNullOrEmpty(note)) sb.Append(OneLine(note)).Append('\n');
                if (!string.IsNullOrEmpty(finalTranscriptPath)) sb.Append(FinalLinePrefix).Append(OneLine(finalTranscriptPath)).Append('\n');
                if (sb.Length > 0 && Directory.Exists(sessionDir))
                {
                    byte[] add = new UTF8Encoding(false).GetBytes(sb.ToString());
                    using (FileStream fs = new FileStream(md, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete))
                        fs.Write(add, 0, add.Length);
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            List<KeyValuePair<string, string>> edits = new List<KeyValuePair<string, string>>();
            edits.Add(new KeyValuePair<string, string>("recording", "false"));
            edits.Add(new KeyValuePair<string, string>("finished", "true"));
            if (!string.IsNullOrEmpty(finalTranscriptPath)) edits.Add(new KeyValuePair<string, string>("finalTranscript", LiveFormat.Json(finalTranscriptPath)));
            EditStatusFile(Path.Combine(sessionDir, "status.json"), edits);
            if (!string.IsNullOrEmpty(pointerPath))
            {
                string cur = ReadPointerDir(pointerPath);
                if (cur == null || NormalDir(cur) == null || SameDir(cur, sessionDir)) WritePointerFile(pointerPath, sessionDir, "finished");
            }
        }

        // Replaces each line that is exactly "Final transcript: <oldPath>" with "Final transcript: <newPath>";
        // every other byte (BOM, line endings, the rest of the file) is kept. Temp + File.Replace.
        // False when no line matched or the file cannot be read or written.
        public static bool RewriteFinalTranscriptLine(string transcriptMd, string oldPath, string newPath)
        {
            if (string.IsNullOrEmpty(transcriptMd) || string.IsNullOrEmpty(oldPath) || string.IsNullOrEmpty(newPath)) return false;
            byte[] raw;
            try { raw = ReadAllShared(transcriptMd); }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
            if (raw == null) return false;
            UTF8Encoding utf8 = new UTF8Encoding(false);
            byte[] oldLine = utf8.GetBytes(FinalLinePrefix + oldPath), newLine = utf8.GetBytes(FinalLinePrefix + OneLine(newPath));
            MemoryStream ms = new MemoryStream(raw.Length + 64);
            int pos = 0;
            if (raw.Length >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF) { ms.Write(raw, 0, 3); pos = 3; }
            bool any = false;
            while (true)
            {
                int nl = Array.IndexOf(raw, (byte)'\n', pos);
                int end = nl < 0 ? raw.Length : nl;
                int content = end;
                if (content > pos && raw[content - 1] == (byte)'\r') content--;
                if (content - pos == oldLine.Length && BytesAt(raw, pos, oldLine))
                {
                    ms.Write(newLine, 0, newLine.Length);
                    ms.Write(raw, content, end - content);
                    any = true;
                }
                else ms.Write(raw, pos, end - pos);
                if (nl < 0) break;
                ms.WriteByte((byte)'\n');
                pos = nl + 1;
            }
            if (!any) return false;
            try { WriteAtomic(transcriptMd, ms.ToArray()); return true; }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        static bool BytesAt(byte[] raw, int pos, byte[] want)
        {
            for (int i = 0; i < want.Length; i++) if (raw[pos + i] != want[i]) return false;
            return true;
        }

        static string OneLine(string s) { return s.Replace("\r", " ").Replace("\n", " "); }

        // The whole file, read with every share mode; null when it does not exist.
        static byte[] ReadAllShared(string path)
        {
            for (int attempt = 0; ; attempt++)
            {
                try
                {
                    if (!File.Exists(path)) return null;
                    using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    {
                        MemoryStream ms = new MemoryStream();
                        fs.CopyTo(ms);
                        return ms.ToArray();
                    }
                }
                catch (FileNotFoundException) { return null; }
                catch (DirectoryNotFoundException) { return null; }
                catch (IOException) { if (attempt >= 4) throw; Thread.Sleep(40); }
                catch (UnauthorizedAccessException) { if (attempt >= 4) throw; Thread.Sleep(40); }
            }
        }

        // Replaces the values of the given top-level keys of a status.json in place (a key that is
        // missing is added at the end). Values are raw JSON. Keeps a BOM if there is one.
        static bool EditStatusFile(string statusPath, List<KeyValuePair<string, string>> edits)
        {
            try
            {
                byte[] raw = ReadAllShared(statusPath);
                if (raw == null) return false;
                bool bom = raw.Length >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF;
                UTF8Encoding utf8 = new UTF8Encoding(false);
                string text = utf8.GetString(raw, bom ? 3 : 0, raw.Length - (bom ? 3 : 0));
                int close;
                List<KeyValuePair<string, int[]>> spans = TopLevelSpans(text, out close);
                if (spans == null || spans.Count == 0) return false;
                // [start, end, replacement]: applied from the end so earlier offsets stay valid.
                List<KeyValuePair<int[], string>> reps = new List<KeyValuePair<int[], string>>();
                StringBuilder added = new StringBuilder();
                foreach (KeyValuePair<string, string> e in edits)
                {
                    bool found = false;
                    foreach (KeyValuePair<string, int[]> sp in spans)
                        if (sp.Key == e.Key) { reps.Add(new KeyValuePair<int[], string>(sp.Value, e.Value)); found = true; }
                    if (!found) added.Append(",\n  ").Append(LiveFormat.Json(e.Key)).Append(": ").Append(e.Value);
                }
                int lastEnd = spans[spans.Count - 1].Value[1];
                if (added.Length > 0) reps.Add(new KeyValuePair<int[], string>(new int[] { lastEnd, lastEnd }, added.ToString()));
                reps.Sort(delegate(KeyValuePair<int[], string> a, KeyValuePair<int[], string> b) { return b.Key[0].CompareTo(a.Key[0]); });
                StringBuilder sb = new StringBuilder(text);
                foreach (KeyValuePair<int[], string> r in reps)
                {
                    sb.Remove(r.Key[0], r.Key[1] - r.Key[0]);
                    sb.Insert(r.Key[0], r.Value);
                }
                byte[] body = utf8.GetBytes(sb.ToString());
                byte[] outBytes = body;
                if (bom)
                {
                    outBytes = new byte[body.Length + 3];
                    outBytes[0] = 0xEF; outBytes[1] = 0xBB; outBytes[2] = 0xBF;
                    Buffer.BlockCopy(body, 0, outBytes, 3, body.Length);
                }
                WriteAtomic(statusPath, outBytes);
                return true;
            }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        // The [start, end) span of each top-level value of a JSON object, in file order, and the
        // offset of its closing brace. Null when the text is not a JSON object.
        static List<KeyValuePair<string, int[]>> TopLevelSpans(string s, out int close)
        {
            close = -1;
            try { if (!(JsonLite.Parse(s) is Dictionary<string, object>)) return null; }
            catch (Exception) { return null; }
            List<KeyValuePair<string, int[]>> spans = new List<KeyValuePair<string, int[]>>();
            int i = 0;
            SkipJsonWs(s, ref i);
            i++;   // '{'
            while (true)
            {
                SkipJsonWs(s, ref i);
                if (s[i] == '}') { close = i; return spans; }
                int ks = i;
                SkipJsonString(s, ref i);
                string key = (string)JsonLite.Parse(s.Substring(ks, i - ks));
                SkipJsonWs(s, ref i);
                i++;   // ':'
                SkipJsonWs(s, ref i);
                int vs = i;
                SkipJsonValue(s, ref i);
                spans.Add(new KeyValuePair<string, int[]>(key, new int[] { vs, i }));
                SkipJsonWs(s, ref i);
                if (s[i] == ',') { i++; continue; }
                close = i;
                return spans;
            }
        }

        static void SkipJsonWs(string s, ref int i)
        {
            while (i < s.Length && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) i++;
        }

        static void SkipJsonString(string s, ref int i)
        {
            i++;   // opening quote
            while (s[i] != '"') i += s[i] == '\\' ? 2 : 1;
            i++;
        }

        static void SkipJsonValue(string s, ref int i)
        {
            char c = s[i];
            if (c == '"') { SkipJsonString(s, ref i); return; }
            if (c == '{' || c == '[')
            {
                int depth = 0;
                while (true)
                {
                    char d = s[i];
                    if (d == '"') { SkipJsonString(s, ref i); continue; }
                    if (d == '{' || d == '[') depth++;
                    else if (d == '}' || d == ']') { depth--; if (depth == 0) { i++; return; } }
                    i++;
                }
            }
            while (i < s.Length && s[i] != ',' && s[i] != '}' && s[i] != ']' && s[i] != ' ' && s[i] != '\t' && s[i] != '\r' && s[i] != '\n') i++;
        }

        static void WriteAtomic(string path, string content)
        {
            WriteAtomic(path, new UTF8Encoding(false).GetBytes(content));
        }

        static void WriteAtomic(string path, byte[] content)
        {
            string tmp = path + "." + Guid.NewGuid().ToString("N").Substring(0, 8) + ".tmp";
            File.WriteAllBytes(tmp, content);
            for (int i = 0; ; i++)
            {
                try
                {
                    if (File.Exists(path)) File.Replace(tmp, path, null); else File.Move(tmp, path);
                    return;
                }
                catch (Exception ex)
                {
                    if (!(ex is IOException) && !(ex is UnauthorizedAccessException)) { try { File.Delete(tmp); } catch (Exception) { } throw; }
                    if (i >= 4) { try { File.Delete(tmp); } catch (Exception) { } throw; }
                    Thread.Sleep(50);
                }
            }
        }
    }

    public interface ILiveAudio { long Available { get; } int Read(long from, short[] dst, int count); bool Ended { get; } }

    // The surface the UI drives for either live engine (spec 5.3 engine abstraction): LiveTranscriber (local
    // whisper-server) and CloudTranscriber (Soniox). Both write into the same LiveStore.
    public interface ILiveEngine
    {
        void Start();
        bool Stop(int drainMs);
        void Dispose();
        int ConsecutiveFailures { get; }
        string LastError { get; }
        double DelaySeconds { get; }
        double LagSeconds { get; }
        string LockedLanguage { get; }
        string LanguageLabel { get; }
        string EngineName { get; }
        void NoteMetric(string note);
        void SetLanguageMode(string mode);
    }

    public sealed class CoreAudioLiveAudio : ILiveAudio
    {
        public long Available { get { return CoreAudio.RecordedSamples; } }
        public int Read(long from, short[] dst, int count) { return CoreAudio.ReadSamples(from, dst, count); }
        public bool Ended { get { return !CoreAudio.IsRecording; } }
    }

    public sealed class LiveOptions
    {
        public string LanguageMode;            // "auto", "taglish", or a code
        public string Vocabulary;
        public int PartialIntervalMs = 1000;   // <= 0 disables partials
        public int MaxUtteranceMs = 8000;      // forced cut; also the longest partial clip
        public int PauseMs = 600;              // silence that commits an utterance
        public string EngineName = "local";    // live-metrics.csv "engine" column
        public string MetricsCsvPath;
        public DateTime StartLocal;            // recording start (local); LiveLine.WallClock = StartLocal + StartSample/16000 s
        public long StartSample;               // the first sample this engine reads (Task 23: Cloud -> Local resumes mid-recording)
    }

    /// <summary>
    /// Streams the recording through an IWhisperBackend on its own background thread:
    /// segments utterances, sends partials and commits (one request at a time, commits first),
    /// filters hallucinations, and writes committed lines to the LiveStore.
    /// Members read by the UI thread are lock- or Interlocked-published.
    /// </summary>
    public sealed class LiveTranscriber : ILiveEngine, IDisposable
    {
        public const string TaglishPrompt = "Okay, so yung meeting natin today is about the budget, tapos i-review natin yung timeline.";
        public const string FailedText = "[could not transcribe this part]";
        const int Rate = 16000;
        readonly int MaxPartialSamples;       // LiveOptions.MaxUtteranceMs in samples
        const int MaxCommitSamples = 60 * Rate;
        const int MinOpenForPartial = Rate;
        const int IdleMs = 20;
        const long MaxReadPerPass = 60L * Rate;
        const int PromptTail = 200;
        static readonly string[] Hallucinations = { "thank you for watching", "thanks for watching", "salamat sa panonood", "subscribe", "[music]", "(music)" };
        static readonly char[] WordPunct = ".,!?;:\"'()[]…".ToCharArray();

        sealed class Pending { public long From; public long To; public long EmittedMs; public bool Forced; }
        sealed class Timing { public long StartMs; public long FirstTextMs = -1; }

        readonly ILiveAudio _audio;
        readonly IWhisperBackend _backend;
        readonly LiveStore _store;
        readonly LiveOptions _o;
        readonly UtteranceSegmenter _seg;
        readonly string _engineName;
        readonly long _startSample;
        readonly Stopwatch _clock = Stopwatch.StartNew();
        readonly AutoResetEvent _wake = new AutoResetEvent(false);
        readonly object _stopGate = new object();   // serializes Start/Stop
        readonly object _commitLock = new object(); // guards _queue, _abandoned, _flushedForStop, and store writes vs Stop
        readonly object _langLock = new object();   // guards language state
        readonly Queue<Pending> _queue = new Queue<Pending>();
        readonly short[] _readBuf = new short[Rate];
        Thread _thread;

        // owned by the worker thread
        long _cursor;
        long _partialFrom = -1, _partialTo = -1;
        long _lastPartialMs; bool _anyPartial;
        string _committedTail = "";
        readonly Dictionary<long, Timing> _timing = new Dictionary<long, Timing>();
        int _skippedSinceRow;         // partials skipped since the previous metrics row
        long _lastSkipCountMs; bool _anySkip;
        long _afterCommitMs = -1;     // when the last commit request ended, until the next Step has checked it

        // metrics notes: queued by any thread, written by the worker only (or by Stop once the worker has ended)
        readonly object _noteLock = new object();
        readonly Queue<string> _notes = new Queue<string>();

        // language (under _langLock)
        string _mode;
        string _autoLocked;
        int _langGen;
        string _agreeLang; int _agreeCount;
        readonly Dictionary<string, long> _autoSamples = new Dictionary<string, long>();
        long _autoTotal;

        // published to other threads
        long _oldest = -1;            // Interlocked; oldest uncovered absolute sample, -1 = nothing pending
        long _lastTextEnd;            // Interlocked; end sample of the newest audio that produced text (partial or commit)
        long _pendingFrom = -1;       // Interlocked; start of the oldest pending speech (queue or open utterance), -1 = none
        int _failures;                // Interlocked
        int _partialsSkippedTotal;    // Interlocked; since Start
        volatile string _lastError;
        volatile bool _stopRequested;
        long _deadlineMs;             // Interlocked; set before _stopRequested
        bool _abandoned;              // under _commitLock: Stop has returned, no more store writes
        bool _flushedForStop;         // under _commitLock
        bool _stopShort;              // under _commitLock: the Stop flush could not read up to the end of the audio
        bool _stopDone, _stopResult;  // under _stopGate

        public LiveTranscriber(ILiveAudio audio, IWhisperBackend backend, LiveStore store, LiveOptions o)
        {
            if (audio == null) throw new ArgumentNullException("audio");
            if (backend == null) throw new ArgumentNullException("backend");
            if (store == null) throw new ArgumentNullException("store");
            if (o == null) throw new ArgumentNullException("o");
            _audio = audio; _backend = backend; _store = store; _o = o;
            _mode = NormalizeMode(o.LanguageMode);
            _startSample = Math.Max(0L, o.StartSample);
            _seg = new UtteranceSegmenter(o.PauseMs, o.MaxUtteranceMs, _startSample);
            _cursor = _startSample;
            _lastTextEnd = _startSample;
            MaxPartialSamples = o.MaxUtteranceMs * 16;
            _engineName = o.EngineName;
        }

        public string EngineName { get { return _engineName; } }
        // The first absolute sample this transcriber reads (LiveOptions.StartSample).
        public long StartSample { get { return _startSample; } }
        public int PartialsSkippedTotal { get { return Interlocked.CompareExchange(ref _partialsSkippedTotal, 0, 0); } }
        // Commits waiting, including the one being transcribed (it leaves the queue when it is done).
        public int QueuedCommits { get { lock (_commitLock) return _queue.Count; } }

        // Adds a note row to live-metrics.csv. Any thread may call it; the worker thread writes it.
        public void NoteMetric(string note)
        {
            if (string.IsNullOrEmpty(_o.MetricsCsvPath)) return;
            lock (_noteLock) _notes.Enqueue(note ?? "");
        }

        public string LockedLanguage { get { lock (_langLock) return LockedLocked(); } }
        public string LanguageLabel { get { lock (_langLock) return LabelLocked(); } }
        public int ConsecutiveFailures { get { return Interlocked.CompareExchange(ref _failures, 0, 0); } }
        // A restarted server starts with a clean count (failures against the dead one do not carry over).
        public void ResetFailures() { Interlocked.Exchange(ref _failures, 0); }
        public string LastError { get { return _lastError; } }

        public double DelaySeconds
        {
            get
            {
                long oldest = Interlocked.Read(ref _oldest);
                if (oldest < 0) return 0.0;
                long avail;
                try { avail = _audio.Available; } catch (Exception) { return 0.0; }
                double d = (avail - oldest) / (double)Rate;
                return d > 0 ? d : 0.0;
            }
        }

        // Spec 5.2 lag (LiveLag.Seconds); unlike DelaySeconds it stays low through a long healthy utterance.
        public double LagSeconds
        {
            get
            {
                long pending = Interlocked.Read(ref _pendingFrom);
                if (pending < 0) return 0.0;
                long avail;
                try { avail = _audio.Available; } catch (Exception) { return 0.0; }
                return LiveLag.Seconds(avail, Interlocked.Read(ref _lastTextEnd), pending);
            }
        }

        public void Start()
        {
            lock (_stopGate)
            {
                if (_thread != null || _stopDone) return;
                _store.SetLanguageLabel(LanguageLabel);
                Thread t = new Thread(Run);
                t.IsBackground = true;
                t.Name = "LiveTranscriber";
                _thread = t;
                t.Start();
            }
        }

        // Flushes the open utterance and drains queued commits for at most drainMs.
        // Returns true when everything was committed. Safe to call twice and from any thread.
        public bool Stop(int drainMs)
        {
            lock (_stopGate)
            {
                if (_stopDone) return _stopResult;
                if (drainMs < 0) drainMs = 0;
                Thread t = _thread;
                bool complete;
                if (t == null)
                {
                    lock (_commitLock) { _abandoned = true; }
                    complete = true;
                }
                else
                {
                    Interlocked.Exchange(ref _deadlineMs, _clock.ElapsedMilliseconds + drainMs);
                    _stopRequested = true;
                    try { _wake.Set(); } catch (Exception) { }
                    t.Join((int)Math.Min((long)drainMs + 250, int.MaxValue));
                    lock (_commitLock)
                    {
                        _abandoned = true;
                        complete = _flushedForStop && !_stopShort && _queue.Count == 0;
                    }
                }
                // The worker is the only writer while it runs; once it has ended, Stop writes the notes it left.
                if (t == null || !t.IsAlive) WriteNotes();
                _stopResult = complete; _stopDone = true;
                return complete;
            }
        }

        public void Dispose() { Stop(0); }

        public void SetLanguageMode(string mode)
        {
            string m = NormalizeMode(mode), label;
            lock (_langLock)
            {
                if (m == _mode) return;
                _mode = m; _langGen++;
                if (m == "auto") { _autoLocked = null; _agreeLang = null; _agreeCount = 0; _autoSamples.Clear(); _autoTotal = 0; }
                label = LabelLocked();
            }
            _store.SetLanguageLabel(label);
        }

        // ---------------- worker thread ----------------

        void Run()
        {
            while (true)
            {
                if (_stopRequested && (_clock.ElapsedMilliseconds >= Interlocked.Read(ref _deadlineMs) || IsAbandoned())) break;
                try
                {
                    if (!Step()) break;
                }
                catch (Exception ex)
                {
                    _lastError = "LiveTranscriber: " + ex.GetType().Name + ": " + ex.Message;
                    try { _wake.WaitOne(IdleMs); } catch (Exception) { }
                }
            }
            try { PublishOldest(false); } catch (Exception) { }
            WriteNotes();   // a note queued after the last Step (Stop may already have returned on a drain timeout)
        }

        // One pass of the loop. Returns false when the thread should exit (only after Stop).
        bool Step()
        {
            WriteNotes();
            if (_stopRequested)
            {
                bool flushed;
                lock (_commitLock) flushed = _flushedForStop;
                if (!flushed)
                {
                    long target = _audio.Available;
                    while (_cursor < target && ReadAudio(target)) { }
                    bool shortRead = _cursor < target;   // audio left unread: the live transcript ends early
                    SegmentEvent f = _seg.Flush();
                    if (f != null) Enqueue(f);
                    lock (_commitLock) { _flushedForStop = true; _stopShort = shortRead; }
                }
                Pending head = PeekQueue();
                if (head == null) return false;
                ProcessCommit(head);
                return true;
            }

            bool ended = _audio.Ended;          // read before Available: when ended, Available is final
            long avail = _audio.Available;
            long readMs = _clock.ElapsedMilliseconds;
            ReadAudio(avail);
            if (ended && _cursor >= avail)
            {
                SegmentEvent f = _seg.Flush();
                if (f != null) Enqueue(f);
            }

            // Order: read audio, then commit, then partial. Partials are never queued (spec 5.1.6): a partial is
            // skipped, and counted, when it is due while a commit waits, or when it became due while a commit
            // request was running. A request never overlaps another one here, because this one worker thread
            // makes one synchronous request at a time; the second case is found on the first Step after it.
            if (_afterCommitMs >= 0)
            {
                long commitEndMs = _afterCommitMs;
                _afterCommitMs = -1;
                if (PartialDueDuringCommit(commitEndMs, readMs)) CountSkippedPartial();
            }
            Pending p = PeekQueue();
            if (p != null)
            {
                if (PartialDue()) CountSkippedPartial();
                ProcessCommit(p);
                _afterCommitMs = _clock.ElapsedMilliseconds;
                return true;
            }
            if (PartialDue()) { SendPartial(); return true; }

            PublishOldest(false);
            _wake.WaitOne(IdleMs);
            return true;
        }

        bool ReadAudio(long target)
        {
            bool any = false;
            long limit = _cursor + MaxReadPerPass;
            if (target > limit) target = limit;
            while (_cursor < target)
            {
                int want = (int)Math.Min((long)_readBuf.Length, target - _cursor);
                int n = _audio.Read(_cursor, _readBuf, want);
                if (n <= 0) break;
                if (n > want) n = want;
                _cursor += n; any = true;
                List<SegmentEvent> evs = _seg.Feed(_readBuf, n);
                for (int i = 0; i < evs.Count; i++)
                {
                    SegmentEvent e = evs[i];
                    if (e.Kind == SegmentKind.Start)
                    {
                        if (!_timing.ContainsKey(e.FromSample)) { Timing t = new Timing(); t.StartMs = _clock.ElapsedMilliseconds; _timing[e.FromSample] = t; }
                    }
                    else Enqueue(e);
                }
            }
            return any;
        }

        void Enqueue(SegmentEvent e)
        {
            if (e.ToSample <= e.FromSample) { _timing.Remove(e.FromSample); return; }
            Pending p = new Pending();
            p.From = e.FromSample; p.To = e.ToSample; p.EmittedMs = _clock.ElapsedMilliseconds; p.Forced = e.Forced;
            lock (_commitLock) _queue.Enqueue(p);
        }

        Pending PeekQueue() { lock (_commitLock) return _queue.Count > 0 ? _queue.Peek() : null; }

        bool IsAbandoned() { lock (_commitLock) return _abandoned; }

        bool PastDeadline() { return _stopRequested && _clock.ElapsedMilliseconds >= Interlocked.Read(ref _deadlineMs); }

        bool PartialDue()
        {
            if (_o.PartialIntervalMs <= 0) return false;
            long open = _seg.OpenFrom;
            if (open < 0 || _cursor - open < MinOpenForPartial) return false;
            if (_anyPartial && _clock.ElapsedMilliseconds - _lastPartialMs < _o.PartialIntervalMs) return false;
            if (_partialFrom == open && _partialTo >= Math.Min(_cursor, open + MaxPartialSamples)) return false;
            return true;
        }

        // Called on the first Step after a commit request, once the audio that arrived during it has been read
        // (read from readMs on). True when a partial became due while the request ran: the partial interval had
        // passed by the time it ended, and an utterance long enough for a partial, and not already covered by
        // one, was open during it (still open now, or closed by the audio just read).
        bool PartialDueDuringCommit(long commitEndMs, long readMs)
        {
            if (_o.PartialIntervalMs <= 0) return false;
            if (_anyPartial && commitEndMs - _lastPartialMs < _o.PartialIntervalMs) return false;
            if (PartialDue()) return true;
            lock (_commitLock)
            {
                foreach (Pending q in _queue)
                {
                    if (q.EmittedMs < readMs || q.To - q.From < MinOpenForPartial) continue;
                    if (_partialFrom == q.From && _partialTo >= Math.Min(q.To, q.From + MaxPartialSamples)) continue;
                    return true;
                }
            }
            return false;
        }

        // Counts one skipped partial, at most once per PartialIntervalMs, so back-to-back commits (and the check
        // after each one) count one skipped partial per interval.
        void CountSkippedPartial()
        {
            long now = _clock.ElapsedMilliseconds;
            if (_anySkip && now - _lastSkipCountMs < _o.PartialIntervalMs) return;
            _anySkip = true; _lastSkipCountMs = now;
            _skippedSinceRow++;
            Interlocked.Increment(ref _partialsSkippedTotal);
        }

        void SendPartial()
        {
            long from = _seg.OpenFrom;
            int count = (int)Math.Min(_cursor - from, (long)MaxPartialSamples);
            _lastPartialMs = _clock.ElapsedMilliseconds; _anyPartial = true;
            int got;
            short[] pcm = ReadClip(from, count, out got);
            if (got <= 0) return;
            int gen;
            InferenceOptions opt = BuildOptions(got, true, out gen);
            PublishOldest(true);
            InferenceResult r = Call(pcm, got, opt);
            if (r.Ok)
            {
                NoteSuccess();
                _partialFrom = from; _partialTo = from + got;
                string text = Filter(r.Text, Rms(pcm, got));
                if (text != null)
                {
                    Interlocked.Exchange(ref _lastTextEnd, from + got);
                    lock (_commitLock) { if (!_abandoned) _store.SetPartial(text); }
                    Timing t;
                    if (_timing.TryGetValue(from, out t) && t.FirstTextMs < 0) t.FirstTextMs = _clock.ElapsedMilliseconds;
                }
            }
            else NoteFailure(r.Error);
            PublishOldest(false);
        }

        void ProcessCommit(Pending p)
        {
            try
            {
                int got;
                int want = (int)Math.Min(p.To - p.From, (long)MaxCommitSamples);
                short[] pcm = ReadClip(p.From, want, out got);
                // The master WAV can be briefly unreadable; retry before giving the utterance up.
                for (int attempt = 0; got <= 0 && attempt < 3 && !IsAbandoned() && !PastDeadline(); attempt++)
                {
                    Thread.Sleep(200);
                    pcm = ReadClip(p.From, want, out got);
                }
                string text = null, lang = null;
                bool failed = false;
                long firstSendMs = -1; int serverMs = 0;
                if (got <= 0) { failed = true; _lastError = "audio for the utterance at sample " + p.From.ToString(CultureInfo.InvariantCulture) + " is unavailable"; }
                else
                {
                    int gen;
                    InferenceOptions opt = BuildOptions(got, false, out gen);
                    PublishOldest(true);
                    firstSendMs = _clock.ElapsedMilliseconds;
                    InferenceResult r = Call(pcm, got, opt);
                    serverMs += r.ElapsedMs;
                    if (!r.Ok)
                    {
                        NoteFailure(r.Error);
                        if (!IsAbandoned() && !PastDeadline())
                        {
                            r = Call(pcm, got, opt);   // retry once
                            serverMs += r.ElapsedMs;
                            if (!r.Ok) NoteFailure(r.Error);
                        }
                    }
                    if (r.Ok)
                    {
                        NoteSuccess();
                        text = Filter(r.Text, Rms(pcm, got));
                        lang = r.LanguageCode;
                        if (string.IsNullOrEmpty(lang) && opt.Language != "auto") lang = opt.Language;
                        if (text != null) NoteLanguage(gen, opt.Language, r.LanguageCode, got);
                    }
                    else failed = true;
                }

                LiveLine line = null;
                if (failed) line = MakeLine(p.From, p.To, FailedText, null);
                else if (text != null) line = MakeLine(p.From, p.To, text, lang);
                bool stored = false;
                long storedAvail = -1;
                lock (_commitLock)
                {
                    if (!_abandoned)
                    {
                        if (line != null)
                        {
                            _store.Commit(line); stored = true;
                            Interlocked.Exchange(ref _lastTextEnd, p.To);   // failed lines too: the audio has its line
                            try { storedAvail = _audio.Available; } catch (Exception) { storedAvail = -1; }
                        }
                        else _store.SetPartial("");
                    }
                    if (_queue.Count > 0 && _queue.Peek() == p) _queue.Dequeue();
                }
                if (_partialFrom >= 0 && _partialFrom < p.To) { _partialFrom = -1; _partialTo = -1; }
                if (stored && !failed)
                {
                    _committedTail = (_committedTail + " " + text).Trim();
                    if (_committedTail.Length > PromptTail) _committedTail = _committedTail.Substring(_committedTail.Length - PromptTail);
                }
                if (stored) WriteMetric(p, got, serverMs, firstSendMs, storedAvail);
            }
            finally
            {
                lock (_commitLock) { if (_queue.Count > 0 && _queue.Peek() == p) _queue.Dequeue(); }
                _timing.Remove(p.From);
                PublishOldest(false);
            }
        }

        LiveLine MakeLine(long from, long to, string text, string lang)
        {
            LiveLine l = new LiveLine();
            l.StartSample = from;
            l.EndSample = to;
            l.WallClock = _o.StartLocal.AddTicks(from * TimeSpan.TicksPerSecond / Rate);
            l.Text = text; l.Lang = lang;
            return l;
        }

        short[] ReadClip(long from, int count, out int got)
        {
            got = 0;
            if (count <= 0) return new short[0];
            short[] pcm = new short[count];
            short[] tmp = null;
            while (got < count)
            {
                int want = count - got, n;
                if (got == 0) n = _audio.Read(from, pcm, want);
                else
                {
                    if (tmp == null) tmp = new short[want];
                    n = _audio.Read(from + got, tmp, want);
                    if (n > 0) Array.Copy(tmp, 0, pcm, got, Math.Min(n, want));
                }
                if (n <= 0) break;
                got += Math.Min(n, want);
            }
            return pcm;
        }

        InferenceResult Call(short[] pcm, int count, InferenceOptions opt)
        {
            InferenceResult r;
            try { r = _backend.Transcribe(pcm, count, opt); }
            catch (Exception ex) { r = new InferenceResult(); r.Ok = false; r.Error = ex.GetType().Name + ": " + ex.Message; }
            if (r == null) { r = new InferenceResult(); r.Ok = false; r.Error = "backend returned no result"; }
            return r;
        }

        void NoteSuccess() { Interlocked.Exchange(ref _failures, 0); }

        void NoteFailure(string error)
        {
            Interlocked.Increment(ref _failures);
            _lastError = string.IsNullOrEmpty(error) ? "backend failure" : error;
        }

        void PublishOldest(bool busy)
        {
            long oldest = long.MaxValue;
            long pending = long.MaxValue;   // lag: start of the oldest pending speech
            lock (_commitLock)
            {
                foreach (Pending p in _queue)
                {
                    if (p.From < pending) pending = p.From;
                    long a = Uncovered(p.From, p.To);
                    if (a >= 0 && a < oldest) oldest = a;
                }
            }
            long open = _seg.OpenFrom;
            if (open >= 0 && open < pending) pending = open;
            Interlocked.Exchange(ref _pendingFrom, pending == long.MaxValue ? -1 : pending);
            if (open >= 0 && _cursor > open)
            {
                long a = Uncovered(open, _cursor);
                if (a >= 0 && a < oldest) oldest = a;
            }
            if (busy && _cursor < oldest) oldest = _cursor;   // audio arriving while a request is in flight
            Interlocked.Exchange(ref _oldest, oldest == long.MaxValue ? -1 : oldest);
        }

        // First sample of [a, b) not covered by the latest partial, or -1 when fully covered.
        long Uncovered(long a, long b)
        {
            if (_partialFrom >= 0 && _partialFrom <= a && _partialTo > a) a = _partialTo;
            return a < b ? a : -1;
        }

        // ---------------- language and prompt ----------------

        static string NormalizeMode(string mode)
        {
            string m = (mode ?? "").Trim().ToLowerInvariant();
            if (m.Length == 0 || m == "auto") return "auto";
            if (m == "taglish") return "taglish";
            return LangCodes.FromWhisperName(m);
        }

        string LockedLocked()
        {
            if (_mode == "auto") return _autoLocked;
            if (_mode == "taglish") return "tl";
            return _mode;
        }

        string LabelLocked()
        {
            if (_mode == "taglish") return "Taglish (tl)";
            if (_mode == "auto")
            {
                if (_autoLocked == null) return "auto-detecting";
                if (_autoLocked == "tl") return "Taglish (tl) · auto";
                return LangName(_autoLocked) + " (" + _autoLocked + ") · auto";
            }
            return LangName(_mode) + " (" + _mode + ")";
        }

        internal static string LangName(string code)
        {
            switch (code)
            {
                case "en": return "English";
                case "tl": return "Filipino";
                case "es": return "Spanish";
                case "ja": return "Japanese";
                case "zh": return "Chinese";
                case "ko": return "Korean";
            }
            return code;
        }

        // Partials: json, no token timestamps, no VAD, and never "auto" (unlocked auto sends "tl"), so
        // language detection runs only on commits. Both kinds send temperature_inc=0 (no fallback re-decodes).
        InferenceOptions BuildOptions(int samples, bool partial, out int gen)
        {
            string lang; bool taglish;
            lock (_langLock)
            {
                gen = _langGen;
                if (_mode == "taglish") { lang = "tl"; taglish = true; }
                else if (_mode == "auto")
                {
                    if (_autoLocked == null) { lang = partial ? "tl" : "auto"; taglish = false; }
                    else { lang = _autoLocked; taglish = _autoLocked == "tl"; }
                }
                else { lang = _mode; taglish = false; }
            }
            InferenceOptions o = new InferenceOptions();
            o.Language = lang;
            o.AudioCtx = Math.Min(1500, (int)Math.Ceiling(samples / (double)Rate * 50.0) + 64);
            o.Partial = partial;
            o.Vad = !partial;
            o.ResponseFormat = partial ? "json" : "verbose_json";
            o.NoTimestamps = partial;
            o.TemperatureInc = 0f;
            StringBuilder sb = new StringBuilder();
            string vocab = (_o.Vocabulary ?? "").Trim();
            if (vocab.Length > 0) sb.Append(vocab);
            if (_committedTail.Length > 0) { if (sb.Length > 0) sb.Append(' '); sb.Append(_committedTail); }
            if (taglish) { if (sb.Length > 0) sb.Append(' '); sb.Append(TaglishPrompt); }
            o.Prompt = sb.ToString();
            return o;
        }

        // Auto mode: lock after >= 15 s of committed speech, or 3 consecutive agreeing commits. "tl" locks as Taglish.
        void NoteLanguage(int gen, string sent, string detected, int samples)
        {
            if (sent != "auto" || string.IsNullOrEmpty(detected)) return;
            string label = null;
            lock (_langLock)
            {
                if (gen != _langGen || _mode != "auto" || _autoLocked != null) return;
                if (detected == _agreeLang) _agreeCount++; else { _agreeLang = detected; _agreeCount = 1; }
                long have;
                _autoSamples.TryGetValue(detected, out have);
                _autoSamples[detected] = have + samples;
                _autoTotal += samples;
                string lockTo = null;
                if (_agreeCount >= 3) lockTo = detected;
                else if (_autoTotal >= 15L * Rate)
                {
                    long best = -1;
                    foreach (KeyValuePair<string, long> kv in _autoSamples) if (kv.Value > best) { best = kv.Value; lockTo = kv.Key; }
                }
                if (lockTo != null) { _autoLocked = lockTo; label = LabelLocked(); }
            }
            if (label != null) _store.SetLanguageLabel(label);
        }

        // ---------------- filtering ----------------

        static double Rms(short[] pcm, int count)
        {
            if (count <= 0) return 0.0;
            double sum = 0;
            for (int i = 0; i < count; i++) { double v = pcm[i] / 32768.0; sum += v * v; }
            return Math.Sqrt(sum / count);
        }

        // Returns the text to store, or null to drop it.
        static string Filter(string raw, double clipRms)
        {
            string t = (raw ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
            if (t.Length == 0 || string.Equals(t, "[BLANK_AUDIO]", StringComparison.OrdinalIgnoreCase)) return null;
            if (clipRms < 0.01)
            {
                string low = t.ToLowerInvariant();
                for (int i = 0; i < Hallucinations.Length; i++) if (low.Contains(Hallucinations[i])) return null;
            }
            return CollapseRepeats(t);
        }

        // One word repeated more than 6 times in a row is collapsed to 3 occurrences.
        static string CollapseRepeats(string t)
        {
            string[] w = t.Split(new char[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
            List<string> outw = new List<string>(w.Length);
            bool changed = false;
            int i = 0;
            while (i < w.Length)
            {
                string key = w[i].Trim(WordPunct).ToLowerInvariant();
                int j = i + 1;
                if (key.Length > 0) while (j < w.Length && w[j].Trim(WordPunct).ToLowerInvariant() == key) j++;
                int run = j - i;
                if (run > 6) { for (int k = 0; k < 3; k++) outw.Add(w[i + k]); changed = true; }
                else for (int k = i; k < j; k++) outw.Add(w[k]);
                i = j;
            }
            return changed ? string.Join(" ", outw.ToArray()) : t;
        }

        // ---------------- live-metrics.csv (written by the worker thread only) ----------------

        public const string MetricsHeader = "utteranceEndSample,commitDelayMs,firstTextDelayMs,engine,audioSec,serverMs,queueWaitMs,partialsSkipped,pauseToCommitMs,forced,note";

        // commitDelayMs runs from when the worker read the audio (EmittedMs), not from the pause;
        // pauseToCommitMs is the audio-clock measure: from where the speech ended (or the forced cut) to the
        // newest audio when the line was stored. queueWaitMs is empty when no request was sent.
        void WriteMetric(Pending p, int got, int serverMs, long firstSendMs, long storedAvail)
        {
            int skipped = _skippedSinceRow;
            _skippedSinceRow = 0;
            if (string.IsNullOrEmpty(_o.MetricsCsvPath)) return;
            try
            {
                CultureInfo ic = CultureInfo.InvariantCulture;
                long now = _clock.ElapsedMilliseconds;
                Timing t;
                long firstText = -1;
                if (_timing.TryGetValue(p.From, out t)) firstText = (t.FirstTextMs >= 0 ? t.FirstTextMs : now) - t.StartMs;
                long speechEnd = p.Forced ? p.To : Math.Max(p.From, p.To - UtteranceSegmenter.Tail);
                long pauseToCommit = storedAvail < 0 ? -1 : (storedAvail - speechEnd) * 1000 / Rate;
                StringBuilder sb = new StringBuilder(128);
                sb.Append(p.To.ToString(ic)).Append(',');
                sb.Append((now - p.EmittedMs).ToString(ic)).Append(',');
                sb.Append(firstText.ToString(ic)).Append(',');
                sb.Append(MetricField(_engineName)).Append(',');
                sb.Append((Math.Max(got, 0) / (double)Rate).ToString("0.00", ic)).Append(',');
                sb.Append(serverMs.ToString(ic)).Append(',');
                if (firstSendMs >= 0) sb.Append((firstSendMs - p.EmittedMs).ToString(ic));
                sb.Append(',');
                sb.Append(skipped.ToString(ic)).Append(',');
                sb.Append(pauseToCommit.ToString(ic)).Append(',');
                sb.Append(p.Forced ? "1" : "0").Append(',');
                AppendMetricRow(sb.ToString());
            }
            catch (Exception) { }
        }

        void WriteNotes()
        {
            while (true)
            {
                string note;
                lock (_noteLock) { if (_notes.Count == 0) return; note = _notes.Dequeue(); }
                try { AppendMetricRow(",,," + MetricField(_engineName) + ",,,,,,," + MetricField(note)); }
                catch (Exception) { }
            }
        }

        internal static string MetricField(string s)
        {
            return (s ?? "").Replace(',', ';').Replace('\r', ' ').Replace('\n', ' ');
        }

        void AppendMetricRow(string row)
        {
            string path = _o.MetricsCsvPath;
            if (string.IsNullOrEmpty(path)) return;
            bool header = !File.Exists(path) || new FileInfo(path).Length == 0;
            File.AppendAllText(path, (header ? MetricsHeader + "\n" : "") + row + "\n", new UTF8Encoding(false));
        }
    }

    public sealed class CloudOptions
    {
        // The script's only copy of the Soniox host: everything else reads this default.
        public string Endpoint = "wss://stt-rt.soniox.com/transcribe-websocket";
        public string Model = "stt-rt-v6";
        public string[] LanguageHints = { "tl", "en" };
        public int MaxEndpointDelayMs = 500;
        public int FrameMs = 100;              // one binary frame per 100 ms of audio (3200 bytes)
        public DateTime StartLocal;            // recording start (local); LiveLine.WallClock = StartLocal + StartSample * 625 ticks
        public long StartSample;               // the first sample this engine streams
        public string MetricsCsvPath;
        public int[] BackoffMs = { 1000, 2000, 5000 };
        public int GiveUpMs = 20000;
        public int WatchdogMs = 30000;
        public int ConnectTimeoutMs = 10000;
    }

    // The answer of CloudTranscriber.BeginTest (the key test button). Poll Done from a UI timer; Ok, Code and
    // Message are written before Done. Code: 0 when the key works, the HTTP or Soniox error code when Soniox
    // refused, -1 when Soniox could not be reached. Message is English and never holds the key.
    public sealed class CloudProbe { public volatile bool Done; public bool Ok; public int Code; public string Message; }

    /// <summary>
    /// Streams the recording to Soniox real-time STT over one ClientWebSocket (spec 5.3) and writes its tokens
    /// into the LiveStore: the pending finals plus the non-final text as the partial, and the finals up to each
    /// endpoint as one line. A sender thread reads ILiveAudio and sends 100 ms binary frames (one SendAsync in
    /// flight at a time); a receiver thread parses the replies. Both catch every exception into LastError and
    /// State. The API key is only ever in the Authorization header: every message this class keeps or writes
    /// goes through Redact. TLS is left at the system default (no SecurityProtocol change in the UI process).
    /// </summary>
    public sealed class CloudTranscriber : ILiveEngine, IDisposable
    {
        const int Rate = 16000;
        const int MaxFrameBytes = 2097144;     // Soniox limit per message
        const int MaxDrainMs = 10000;
        const int IdleMs = 20;
        const int MaxReconnects = 3;           // failed reconnects in a row before GaveUp (spec 5.3)
        const int HealthyMs = 10000;           // a connection that lived this long counts as working even without a reply

        // Key probe (the Settings test button) answers: English, safe to show, never holding the key.
        public const string ProbeOkText = "The key works.";
        public const string ProbeBadKeyText = "The Soniox key is wrong or expired.";
        public const string ProbeNoBalanceText = "The Soniox account has no balance left.";
        public const string ProbeRateLimitText = "Soniox rate limit reached; try again later.";
        public const string ProbeNetworkText = "Cannot reach Soniox. Check the internet connection.";
        public const string ProbeNoKeyText = "Enter a Soniox API key first.";
        const int ProbeFrames = 20;            // 2 s of silence in 100 ms frames

        sealed class Tok { public string Text; public long Start; public long End; public string Lang; }
        sealed class Conn
        {
            public System.Net.WebSockets.ClientWebSocket Ws;
            public long Base;                  // absolute sample at which this connection's audio began
            public Thread Receiver;
            public volatile bool Finished;     // {"finished":true} arrived
            public volatile bool Dead;         // the receiver has ended (error, close or finished)
            public volatile bool SentEnd;      // the empty text frame went out
            public volatile bool Opened;       // connected and the start message went out
            public long OpenedMs;              // engine clock when Opened was set
            public volatile bool GotReply;     // a reply that is not an error arrived
            public volatile bool Retired;      // the sender has given this connection up: its replies are ignored
            public volatile bool WatchdogClosed;   // aborted by the watchdog (no audio sent for WatchdogMs)
        }

        readonly ILiveAudio _audio;
        readonly LiveStore _store;
        readonly CloudOptions _o;
        readonly string _key;
        readonly int _frameSamples;
        readonly UtteranceSegmenter _seg = new UtteranceSegmenter(600, 8000);   // only to know whether speech is pending
        readonly object _stopGate = new object();    // serializes Start/Stop
        readonly object _lock = new object();        // token state, language, store writes vs Stop
        readonly object _metricsLock = new object();
        readonly AutoResetEvent _wake = new AutoResetEvent(false);
        readonly ManualResetEvent _receiverEvent = new ManualResetEvent(false);   // finished arrived, or the receiver ended
        readonly Stopwatch _clock = Stopwatch.StartNew();   // engine clock for the watchdog and connection ages
        Thread _sender;
        volatile Conn _conn;

        // sender thread only
        long _sent;                  // next absolute sample to send
        long _segFed;                // next absolute sample for the segmenter
        readonly short[] _tmp;

        // under _lock
        readonly List<Tok> _finals = new List<Tok>();   // final tokens since the last endpoint
        List<Tok> _nonFinals = new List<Tok>();
        long _uttFirstAvail = -1, _uttFirstStart = -1;   // Available when the utterance's first token arrived, and its start
        readonly Dictionary<string, int> _langCounts = new Dictionary<string, int>(StringComparer.Ordinal);
        string _label;
        bool _abandoned;             // Stop has finished: no more store writes

        // published to other threads
        long _sentSamples;           // Interlocked
        long _lastTokenEnd;          // Interlocked; end sample of the newest token received
        long _tokenPendingFrom = -1; // Interlocked; start of the first token not yet committed, -1 = none
        long _segOpen = -1;          // Interlocked; absolute start of the segmenter's open utterance, -1 = none
        long _firstUnfinal;          // Interlocked; end of the last final token
        long _flushTarget;           // Interlocked; Available when Stop was called
        int _failures;               // Interlocked
        int _authCode;               // Interlocked
        int _reconnects;             // Interlocked; reconnect attempts made since Start
        long _lastSendMs;            // Interlocked; engine clock of the last audio frame (or of the connection opening)
        volatile string _lastError;
        volatile string _state = "connecting";
        volatile bool _gaveUp;
        volatile bool _stopRequested;
        volatile bool _stopped;
        bool _stopDone, _stopResult; // under _stopGate

        public CloudTranscriber(ILiveAudio audio, LiveStore store, CloudOptions o, string apiKey)
        {
            if (audio == null) throw new ArgumentNullException("audio");
            if (store == null) throw new ArgumentNullException("store");
            if (o == null) throw new ArgumentNullException("o");
            if (string.IsNullOrEmpty(apiKey)) throw new ArgumentException("An API key is required.", "apiKey");
            _audio = audio; _store = store; _o = o; _key = apiKey;
            _frameSamples = Math.Min(Math.Max(1, o.FrameMs) * 16, MaxFrameBytes / 2);
            _tmp = new short[_frameSamples];
            _sent = o.StartSample; _segFed = o.StartSample;
            _lastTokenEnd = o.StartSample; _firstUnfinal = o.StartSample;
        }

        public string EngineName { get { return "cloud"; } }
        public double StreamedSeconds { get { return Interlocked.Read(ref _sentSamples) / (double)Rate; } }
        // True once the engine has stopped trying: a 401/402 refusal, 3 failed reconnects in a row, or GiveUpMs
        // without a connection. The UI then switches to the local engine (Task 23).
        public bool GaveUp { get { return _gaveUp; } }
        // Reconnect attempts made since Start (diagnostics and tests).
        public int ReconnectAttempts { get { return Interlocked.CompareExchange(ref _reconnects, 0, 0); } }
        // 401 or 402 when Soniox refused the key or the account; otherwise 0.
        public int AuthErrorCode { get { return Interlocked.CompareExchange(ref _authCode, 0, 0); } }
        // The end of the last final token: everything before it has final text.
        public long FirstUnfinalSample { get { return Interlocked.Read(ref _firstUnfinal); } }
        // connecting | streaming | reconnecting | failed | stopped
        public string State { get { return _state; } }
        public int ConsecutiveFailures { get { return Interlocked.CompareExchange(ref _failures, 0, 0); } }
        public string LastError { get { return _lastError; } }
        public string LockedLanguage { get { lock (_lock) return LockedLocked(); } }
        public string LanguageLabel { get { lock (_lock) return LabelLocked(); } }

        // Start of the oldest pending speech: the first uncommitted token, or the segmenter's open utterance.
        long PendingFrom()
        {
            long a = Interlocked.Read(ref _tokenPendingFrom), b = Interlocked.Read(ref _segOpen);
            if (a < 0) return b;
            if (b < 0) return a;
            return Math.Min(a, b);
        }

        // Spec 5.2 lag on the audio clock (LiveLag.Seconds), as for the local engine.
        public double LagSeconds
        {
            get
            {
                long p = PendingFrom();
                if (p < 0) return 0.0;
                long avail = SafeAvailable();
                if (avail < 0) return 0.0;
                return LiveLag.Seconds(avail, Interlocked.Read(ref _lastTokenEnd), p);
            }
        }

        public double DelaySeconds
        {
            get
            {
                if (PendingFrom() < 0) return 0.0;
                long avail = SafeAvailable();
                if (avail < 0) return 0.0;
                double d = (avail - FirstUnfinalSample) / (double)Rate;
                return d > 0 ? d : 0.0;
            }
        }

        // Adds a note row to live-metrics.csv (any thread).
        public void NoteMetric(string note)
        {
            if (string.IsNullOrEmpty(_o.MetricsCsvPath)) return;
            AppendMetricRow(",,," + LiveTranscriber.MetricField(EngineName) + ",,,,,,," + LiveTranscriber.MetricField(Redact(note)));
        }

        // Soniox gets its language hints once, in the start message, so a running stream cannot change
        // language; the label follows the languages the tokens report.
        public void SetLanguageMode(string mode) { }

        public void Start()
        {
            lock (_stopGate)
            {
                if (_sender != null || _stopDone) return;
                string label;
                lock (_lock) { _label = LabelLocked(); label = _label; }
                _store.SetLanguageLabel(label);
                Thread t = new Thread(Run);
                t.IsBackground = true;
                t.Name = "CloudTranscriber";
                _sender = t;
                Thread w = new Thread(Watch);
                w.IsBackground = true;
                w.Name = "CloudTranscriber watchdog";
                t.Start();
                w.Start();
            }
        }

        // Sends the audio up to the Available at call time, then the empty text frame, and reads until
        // {"finished":true} or min(drainMs, 10 s); commits finals left without an <end>; then closes the socket
        // (Abort on timeout) and disposes it. True only when finished arrived. Safe to call twice, any thread.
        // A reconnect waiting for its backoff is cancelled, and no reconnect starts once Stop was called.
        public bool Stop(int drainMs)
        {
            lock (_stopGate)
            {
                if (_stopDone) return _stopResult;
                if (drainMs < 0) drainMs = 0;
                if (drainMs > MaxDrainMs) drainMs = MaxDrainMs;
                Stopwatch sw = Stopwatch.StartNew();
                bool finished = false;
                Thread sender = _sender;
                Conn c = null;
                try
                {
                    Interlocked.Exchange(ref _flushTarget, SafeAvailable());
                    _stopRequested = true;
                    Thread.MemoryBarrier();   // pairs with Connect: either it sees the stop, or the _conn read below sees it
                    try { _wake.Set(); } catch (Exception) { }
                    if (sender != null)
                    {
                        sender.Join(Remaining(sw, drainMs));
                        c = _conn;
                        if (c != null && c.SentEnd)
                        {
                            while (!c.Finished && !c.Dead)
                            {
                                int left = Remaining(sw, drainMs);
                                if (left <= 0) break;
                                _receiverEvent.WaitOne(Math.Min(left, 50));
                            }
                            finished = c.Finished;
                            if (!finished && !c.Dead)
                                _lastError = "Soniox did not confirm the end of the stream within " + drainMs.ToString(CultureInfo.InvariantCulture) + " ms.";
                        }
                    }
                }
                catch (Exception ex) { _lastError = Redact("Soniox stop: " + Describe(ex)); }
                finally
                {
                    c = _conn;
                    if (c != null) CloseConnection(c, finished, Remaining(sw, drainMs));
                    if (sender != null) { try { sender.Join(250); } catch (Exception) { } }
                    string row = null;
                    try
                    {
                        lock (_lock)
                        {
                            if (!_abandoned)
                            {
                                row = CommitLocked(SafeAvailable());
                                _nonFinals.Clear();
                                _store.SetPartial("");
                            }
                            _abandoned = true;
                            Interlocked.Exchange(ref _tokenPendingFrom, -1);
                        }
                    }
                    catch (Exception ex) { _lastError = Redact("Soniox stop: " + Describe(ex)); }
                    _stopped = true;
                    Interlocked.Exchange(ref _segOpen, -1);
                    AppendMetricRow(row);
                    _state = "stopped";
                    _stopResult = finished; _stopDone = true;
                }
                return _stopResult;
            }
        }

        public void Dispose() { Stop(0); }

        static int Remaining(Stopwatch sw, int ms)
        {
            long left = ms - sw.ElapsedMilliseconds;
            return left > 0 ? (int)left : 0;
        }

        // CloseAsync after finished, else (or when the close handshake times out) Abort; always Dispose.
        void CloseConnection(Conn c, bool finished, int leftMs)
        {
            System.Net.WebSockets.ClientWebSocket ws = c.Ws;
            try
            {
                bool closed = false;
                if (finished)
                {
                    if (c.Receiver != null) c.Receiver.Join(Math.Max(leftMs, 250));
                    System.Net.WebSockets.WebSocketState st = ws.State;
                    if (st == System.Net.WebSockets.WebSocketState.Open || st == System.Net.WebSockets.WebSocketState.CloseReceived)
                    {
                        try { closed = ws.CloseAsync(System.Net.WebSockets.WebSocketCloseStatus.NormalClosure, "", CancellationToken.None).Wait(Math.Min(2000, Math.Max(250, leftMs))); }
                        catch (Exception) { closed = false; }
                    }
                    else closed = st == System.Net.WebSockets.WebSocketState.Closed;
                }
                if (!closed) { try { ws.Abort(); } catch (Exception) { } }
                if (c.Receiver != null) c.Receiver.Join(250);
            }
            catch (Exception) { }
            finally { try { ws.Dispose(); } catch (Exception) { } }
        }

        long SafeAvailable()
        {
            try { return _audio.Available; } catch (Exception) { return -1; }
        }

        string Redact(string s) { return RedactKey(s, _key); }

        static string RedactKey(string s, string key)
        {
            if (s == null || string.IsNullOrEmpty(key)) return s;
            return s.Replace(key, "[key]");
        }

        // One failure on a connection: recorded, and the sender thread decides whether to reconnect.
        void Fail(string message)
        {
            if (_stopRequested) return;   // errors after Stop come from closing the socket on purpose
            _lastError = Redact(message);
            Interlocked.Increment(ref _failures);
        }

        // The engine stops trying for good (State failed). A null reason keeps the LastError already set.
        void GiveUp(string reason)
        {
            if (_stopRequested) return;
            if (reason != null)
            {
                string prev = _lastError;
                _lastError = Redact(string.IsNullOrEmpty(prev) ? reason : reason + " Last error: " + prev);
            }
            _state = "failed";
            _gaveUp = true;
        }

        static string Describe(Exception ex)
        {
            List<string> parts = new List<string>();
            for (Exception e = ex; e != null && parts.Count < 3; e = e.InnerException)
            {
                if (e is AggregateException) continue;
                string m = (e.Message ?? "").Trim();
                if (m.Length > 0 && !parts.Contains(m)) parts.Add(m);
            }
            return parts.Count > 0 ? string.Join(": ", parts.ToArray()) : ex.GetType().Name;
        }

        // The HTTP status of a refused upgrade, from the exception chain; 0 when there is none.
        static int HttpStatus(Exception ex)
        {
            for (Exception e = ex; e != null; e = e.InnerException)
            {
                System.Net.WebException we = e as System.Net.WebException;
                if (we != null)
                {
                    System.Net.HttpWebResponse hr = we.Response as System.Net.HttpWebResponse;
                    if (hr != null) return (int)hr.StatusCode;
                }
                System.Text.RegularExpressions.Match m = System.Text.RegularExpressions.Regex.Match(e.Message ?? "", @"\((\d{3})\)|status code '(\d{3})'");
                if (m.Success) return int.Parse(m.Groups[1].Success ? m.Groups[1].Value : m.Groups[2].Value, CultureInfo.InvariantCulture);
            }
            return 0;
        }

        static void Wait(System.Threading.Tasks.Task t, int ms, string what)
        {
            if (!t.Wait(ms)) throw new TimeoutException("Soniox " + what + " timed out after " + ms.ToString(CultureInfo.InvariantCulture) + " ms.");
        }

        // Checked 2026-12-15 against docs.soniox.com/stt/api-reference/websocket-api,
        // docs.soniox.com/stt/rt/real-time-transcription and docs.soniox.com/stt/rt/endpoint-detection:
        // - raw 16-bit little-endian PCM is audio_format "pcm_s16le", with sample_rate and num_channels (the
        //   real-time page lists the pcm_* names; the API page's error text says "s16le", which is not one of them);
        // - max_endpoint_delay_ms takes 500-3000; the key goes only in the Authorization: Bearer header (the
        //   api_key field is deprecated);
        // - replies carry tokens (text, start_ms, end_ms, is_final, language); an endpoint is one final "<end>"
        //   token after the segment's finals; an error reply has error_code and error_message, then the server closes;
        // - the stream ends with an empty text frame (an empty binary frame does not end it); the last reply has
        //   "finished": true and the server then closes. A "finalize" message only flushes finals.
        static string StartMessage(CloudOptions o)
        {
            StringBuilder sb = new StringBuilder(256);
            sb.Append("{\"model\":").Append(JsonLite.Quote(o.Model));
            sb.Append(",\"audio_format\":\"pcm_s16le\",\"sample_rate\":16000,\"num_channels\":1");
            sb.Append(",\"language_hints\":[");
            string[] hints = o.LanguageHints ?? new string[0];
            for (int i = 0; i < hints.Length; i++) { if (i > 0) sb.Append(','); sb.Append(JsonLite.Quote(hints[i])); }
            sb.Append("],\"enable_language_identification\":true,\"enable_endpoint_detection\":true");
            sb.Append(",\"max_endpoint_delay_ms\":").Append(o.MaxEndpointDelayMs.ToString(CultureInfo.InvariantCulture));
            sb.Append('}');
            return sb.ToString();
        }

        // ---------------- sender thread ----------------

        // Connects, streams, and on a lost connection (a socket error, or a close before Stop) reconnects with
        // BackoffMs, resuming at FirstUnfinalSample (spec 5.3). Gives up (GaveUp, State failed) on a 401/402,
        // after MaxReconnects failed reconnects in a row, or after GiveUpMs without a connection. Never
        // reconnects once Stop was called.
        void Run()
        {
            try
            {
                Stopwatch lost = Stopwatch.StartNew();   // time without a connection: since Start, or since the last one ended
                int failed = 0;                          // reconnects in a row that gave no working connection
                bool retry = false;                      // the next connect is a reconnect
                bool now = false;                        // reconnect without a backoff (after a watchdog close)
                while (!_stopRequested)
                {
                    if (retry)
                    {
                        if (!now)
                        {
                            if (failed >= MaxReconnects)
                            {
                                GiveUp("Soniox: " + MaxReconnects.ToString(CultureInfo.InvariantCulture) + " reconnects failed.");
                                return;
                            }
                            _state = "reconnecting";
                            if (!WaitBackoff(BackoffAt(failed), lost)) return;
                        }
                        now = false;
                        Interlocked.Increment(ref _reconnects);
                        failed++;
                        _sent = FirstUnfinalSample;   // the new connection's audio, and its base, start here
                    }
                    long giveLeft = _o.GiveUpMs - lost.ElapsedMilliseconds;
                    if (retry && giveLeft <= 0) { GiveUp(NoConnectionText()); return; }
                    int connectMs = (int)Math.Max(1L, Math.Min((long)_o.ConnectTimeoutMs, giveLeft > 0 ? giveLeft : _o.ConnectTimeoutMs));
                    Conn c = Connect(_sent, connectMs);
                    if (c != null)
                    {
                        try { SendLoop(c); }
                        catch (Exception ex) { Fail("Soniox send failed: " + Describe(ex)); }
                        if (_stopRequested) return;
                        bool healthy = c.GotReply || _clock.ElapsedMilliseconds - c.OpenedMs >= HealthyMs;
                        bool watchdog = c.WatchdogClosed;
                        Retire(c);
                        if (healthy) failed = 0;
                        if (watchdog)
                        {
                            // Nothing to send: wait for new audio before opening another socket.
                            _state = "reconnecting";
                            if (!WaitForAudio(_sent)) return;
                            failed = 0;
                            now = true;
                        }
                        lost.Restart();
                    }
                    if (_stopRequested) return;
                    if (AuthErrorCode != 0) { GiveUp(null); return; }
                    retry = true;
                }
            }
            catch (Exception ex) { GiveUp("Soniox send failed: " + Describe(ex)); }
        }

        int BackoffAt(int i)
        {
            int[] b = _o.BackoffMs;
            if (b == null || b.Length == 0) return 0;
            return Math.Max(0, b[Math.Min(i, b.Length - 1)]);
        }

        string NoConnectionText()
        {
            return "Soniox: no connection for " + (_o.GiveUpMs / 1000.0).ToString("0.#", CultureInfo.InvariantCulture) + " s.";
        }

        // Waits out one backoff. False when Stop was requested, or when GiveUpMs ran out first (then GaveUp is set).
        bool WaitBackoff(int ms, Stopwatch lost)
        {
            Stopwatch sw = Stopwatch.StartNew();
            while (true)
            {
                if (_stopRequested) return false;
                long giveLeft = _o.GiveUpMs - lost.ElapsedMilliseconds;
                if (giveLeft <= 0) { GiveUp(NoConnectionText()); return false; }
                long left = ms - sw.ElapsedMilliseconds;
                if (left <= 0) return true;
                _wake.WaitOne((int)Math.Min(Math.Min(left, giveLeft), 50L));
            }
        }

        // After a watchdog close: waits until there is audio SendLoop would send past `sent` - a full frame,
        // or a tail once the capture has ended. A stalled capture leaves a sub-frame remainder that SendLoop
        // never sends; reconnecting for it would only reopen a socket the watchdog closes again.
        // False when Stop was requested.
        bool WaitForAudio(long sent)
        {
            while (!_stopRequested)
            {
                bool ended = false;
                try { ended = _audio.Ended; } catch (Exception) { }   // read before Available: when ended, Available is final
                long avail = SafeAvailable();
                if (avail - sent >= _frameSamples || (ended && avail > sent)) return true;
                _wake.WaitOne(100);
            }
            return false;
        }

        // Ends a lost connection for good: its replies are ignored from now on, the socket is aborted and
        // disposed, and the non-final text is dropped (the new connection hears that audio again). Pending
        // final tokens keep their absolute samples, so a line that spans the drop is committed once.
        void Retire(Conn c)
        {
            c.Retired = true;
            try { c.Ws.Abort(); } catch (Exception) { }
            try { if (c.Receiver != null) c.Receiver.Join(1000); } catch (Exception) { }
            try { c.Ws.Dispose(); } catch (Exception) { }
            lock (_lock)
            {
                if (_abandoned) return;
                _nonFinals.Clear();
                if (_finals.Count == 0) { _uttFirstAvail = -1; _uttFirstStart = -1; }
                PublishPendingLocked();
                long fu = Interlocked.Read(ref _firstUnfinal);
                if (Interlocked.Read(ref _lastTokenEnd) > fu) Interlocked.Exchange(ref _lastTokenEnd, fu);
                _store.SetPartial(PartialLocked());
            }
        }

        // Opens a connection whose audio starts at sample `from`, sends the start message and starts its
        // receiver. Returns null (LastError set, AuthErrorCode set on a 401/402) when it cannot.
        Conn Connect(long from, int timeoutMs)
        {
            if (_stopRequested) return null;
            System.Net.WebSockets.ClientWebSocket ws = new System.Net.WebSockets.ClientWebSocket();
            Conn c = new Conn();
            c.Ws = ws; c.Base = from;
            try { _receiverEvent.Reset(); } catch (Exception) { }   // an earlier connection's end must not wake Stop's drain wait
            _conn = c;
            Thread.MemoryBarrier();   // pairs with Stop: a Stop that missed this connection is seen here
            if (_stopRequested) { c.Dead = true; try { ws.Dispose(); } catch (Exception) { } return null; }
            if (_state != "reconnecting") _state = "connecting";
            try
            {
                ws.Options.SetRequestHeader("Authorization", "Bearer " + _key);
                Wait(ws.ConnectAsync(new Uri(_o.Endpoint), CancellationToken.None), timeoutMs, "connect");
                SendText(c, StartMessage(_o));
            }
            catch (Exception ex)
            {
                int code = HttpStatus(ex);
                if (code == 401 || code == 402) Interlocked.Exchange(ref _authCode, code);
                Fail(code > 0 ? "Soniox refused the connection (HTTP " + code.ToString(CultureInfo.InvariantCulture) + "): " + Describe(ex)
                              : "Soniox connection failed: " + Describe(ex));
                c.Retired = true;
                try { ws.Abort(); } catch (Exception) { }
                try { ws.Dispose(); } catch (Exception) { }
                c.Dead = true;
                _receiverEvent.Set();
                return null;
            }
            c.OpenedMs = _clock.ElapsedMilliseconds;
            Interlocked.Exchange(ref _lastSendMs, c.OpenedMs);
            c.Opened = true;
            Thread r = new Thread(delegate() { Receive(c); });
            r.IsBackground = true;
            r.Name = "CloudTranscriber receive";
            c.Receiver = r;
            r.Start();
            if (!_stopRequested) _state = "streaming";
            return c;
        }

        // ---------------- watchdog thread ----------------

        // Spec 5.3: the socket is never left open without audio. If no audio frame went out for WatchdogMs
        // while a connection is open (and Stop was not called), the connection is aborted.
        void Watch()
        {
            try
            {
                while (!_stopRequested && !_gaveUp && !_stopped)
                {
                    int wd = _o.WatchdogMs;
                    Thread.Sleep(wd > 0 ? Math.Max(10, Math.Min(250, wd / 4)) : 250);
                    if (wd <= 0 || _stopRequested) continue;
                    Conn c = _conn;
                    if (c == null || !c.Opened || c.Dead || c.Retired || c.WatchdogClosed) continue;
                    long idle = _clock.ElapsedMilliseconds - Interlocked.Read(ref _lastSendMs);
                    if (idle < wd) continue;
                    c.WatchdogClosed = true;
                    _lastError = "No audio was sent to Soniox for " + (wd / 1000.0).ToString("0.#", CultureInfo.InvariantCulture) + " s; the connection was closed.";
                    try { c.Ws.Abort(); } catch (Exception) { }
                }
            }
            catch (Exception ex) { _lastError = Redact("Soniox watchdog: " + Describe(ex)); }
        }

        void SendLoop(Conn c)
        {
            short[] pcm = new short[_frameSamples];
            byte[] bytes = new byte[_frameSamples * 2];
            while (true)
            {
                if (_stopRequested)
                {
                    long target = Interlocked.Read(ref _flushTarget);
                    while (_sent < target && !c.Dead) { if (!SendFrame(c, pcm, bytes, target)) break; }
                    if (!c.Dead) { SendText(c, ""); c.SentEnd = true; }
                    return;
                }
                if (c.Dead) return;
                bool ended = _audio.Ended;   // read before Available: when ended, Available is final
                long avail = _audio.Available;
                bool any = false;
                while (!_stopRequested && !c.Dead && avail - _sent >= _frameSamples) { if (!SendFrame(c, pcm, bytes, avail)) break; any = true; }
                if (ended && !_stopRequested && !c.Dead && _sent < avail && avail - _sent < _frameSamples)
                {
                    if (SendFrame(c, pcm, bytes, avail)) any = true;
                }
                if (!any) _wake.WaitOne(IdleMs);
            }
        }

        // Sends at most one frame of audio from _sent, not past `limit`. False when no audio could be read.
        bool SendFrame(Conn c, short[] pcm, byte[] bytes, long limit)
        {
            int want = (int)Math.Min((long)_frameSamples, limit - _sent);
            if (want <= 0) return false;
            int got = 0;
            while (got < want)
            {
                short[] dst = got == 0 ? pcm : _tmp;
                int n = _audio.Read(_sent + got, dst, want - got);
                if (n <= 0) break;
                if (n > want - got) n = want - got;
                if (got > 0) Array.Copy(_tmp, 0, pcm, got, n);
                got += n;
            }
            if (got <= 0) return false;
            FeedSegmenter(pcm, got, _sent);
            Buffer.BlockCopy(pcm, 0, bytes, 0, got * 2);
            Wait(c.Ws.SendAsync(new ArraySegment<byte>(bytes, 0, got * 2), System.Net.WebSockets.WebSocketMessageType.Binary, true, CancellationToken.None), _o.ConnectTimeoutMs, "send");
            _sent += got;
            Interlocked.Add(ref _sentSamples, got);
            Interlocked.Exchange(ref _lastSendMs, _clock.ElapsedMilliseconds);
            return true;
        }

        void SendText(Conn c, string text)
        {
            byte[] b = Encoding.UTF8.GetBytes(text ?? "");
            Wait(c.Ws.SendAsync(new ArraySegment<byte>(b), System.Net.WebSockets.WebSocketMessageType.Text, true, CancellationToken.None), _o.ConnectTimeoutMs, "send");
        }

        // Feeds audio at absolute sample `from` to the segmenter once (audio sent again is skipped).
        void FeedSegmenter(short[] pcm, int count, long from)
        {
            long skip = _segFed - from;
            if (skip >= count) return;
            short[] buf = pcm;
            int n = count;
            if (skip > 0) { n = (int)(count - skip); buf = new short[n]; Array.Copy(pcm, (int)skip, buf, 0, n); }
            _seg.Feed(buf, n);
            _segFed = from + count;
            long open = _seg.OpenFrom;
            if (!_stopped) Interlocked.Exchange(ref _segOpen, open < 0 ? -1 : _o.StartSample + open);
        }

        // ---------------- receiver thread ----------------

        void Receive(Conn c)
        {
            byte[] buf = new byte[16384];
            MemoryStream ms = new MemoryStream();
            try
            {
                while (true)
                {
                    ms.SetLength(0);
                    System.Net.WebSockets.WebSocketReceiveResult r;
                    do
                    {
                        r = c.Ws.ReceiveAsync(new ArraySegment<byte>(buf), CancellationToken.None).Result;
                        if (r.MessageType == System.Net.WebSockets.WebSocketMessageType.Close) break;
                        ms.Write(buf, 0, r.Count);
                        if (ms.Length > 16L * 1024 * 1024) throw new InvalidDataException("Soniox sent a reply larger than 16 MB.");
                    } while (!r.EndOfMessage);
                    if (r.MessageType == System.Net.WebSockets.WebSocketMessageType.Close)
                    {
                        if (!c.Finished && !c.Retired && !c.WatchdogClosed) Fail("Soniox closed the connection" + (string.IsNullOrEmpty(r.CloseStatusDescription) ? "." : ": " + r.CloseStatusDescription));
                        return;
                    }
                    if (r.MessageType != System.Net.WebSockets.WebSocketMessageType.Text) continue;
                    if (!Handle(c, Encoding.UTF8.GetString(ms.GetBuffer(), 0, (int)ms.Length))) return;
                    if (c.Finished) return;
                }
            }
            catch (Exception ex) { if (!c.Retired && !c.WatchdogClosed) Fail("Soniox connection lost: " + Describe(ex)); }
            finally
            {
                c.Dead = true;
                try { _receiverEvent.Set(); _wake.Set(); } catch (Exception) { }
            }
        }

        // One reply. Returns false when the connection is done with (an error reply).
        bool Handle(Conn c, string json)
        {
            if (c.Retired) return false;
            Dictionary<string, object> d = null;
            try { d = JsonLite.Parse(json) as Dictionary<string, object>; }
            catch (FormatException) { d = null; }
            if (d == null) { if (!_stopRequested) _lastError = "Soniox sent a reply that is not a JSON object."; return true; }
            object v;
            if (d.TryGetValue("error_code", out v) && v != null)
            {
                int code = ToInt(v);
                if (code == 401 || code == 402) Interlocked.Exchange(ref _authCode, code);
                Fail("Soniox error " + code.ToString(CultureInfo.InvariantCulture) + ": " + Str(d, "error_message"));
                return false;
            }
            string row = null;
            if (d.TryGetValue("tokens", out v))
            {
                List<object> toks = v as List<object>;
                if (toks != null && toks.Count > 0) row = OnTokens(c, toks);
            }
            c.GotReply = true;
            Interlocked.Exchange(ref _failures, 0);
            AppendMetricRow(row);
            if (Bool(d, "finished")) { c.Finished = true; _receiverEvent.Set(); }
            return true;
        }

        // Applies one reply's tokens: finals join the pending line, <end> commits it, non-finals replace the
        // previous non-finals. Absolute samples are fixed here (base + ms * 16). Returns metrics rows, or null.
        string OnTokens(Conn c, List<object> toks)
        {
            StringBuilder rows = null;
            lock (_lock)
            {
                if (_abandoned || c.Retired) return null;
                long avail = SafeAvailable();
                List<Tok> nonFinals = new List<Tok>();
                foreach (object o in toks)
                {
                    Dictionary<string, object> t = o as Dictionary<string, object>;
                    if (t == null) continue;
                    string text = Str(t, "text");
                    bool fin = Bool(t, "is_final");
                    if (text == "<end>")
                    {
                        if (!fin) continue;
                        string row = CommitLocked(avail);
                        if (row != null) { if (rows == null) rows = new StringBuilder(); else rows.Append('\n'); rows.Append(row); }
                        continue;
                    }
                    if (text.Length == 0 || text == "<fin>") continue;
                    Tok k = new Tok();
                    k.Text = text;
                    k.Start = c.Base + (long)Math.Round(Num(t, "start_ms") * 16.0);
                    k.End = c.Base + (long)Math.Round(Num(t, "end_ms") * 16.0);
                    if (k.End < k.Start) k.End = k.Start;
                    string lang = Str(t, "language");
                    k.Lang = lang.Length > 0 ? lang : null;
                    if (_uttFirstAvail < 0) { _uttFirstAvail = avail; _uttFirstStart = k.Start; }
                    if (k.End > Interlocked.Read(ref _lastTokenEnd)) Interlocked.Exchange(ref _lastTokenEnd, k.End);
                    if (fin)
                    {
                        _finals.Add(k);
                        if (k.Lang != null) { int n; _langCounts.TryGetValue(k.Lang, out n); _langCounts[k.Lang] = n + 1; }
                        if (k.End > Interlocked.Read(ref _firstUnfinal)) Interlocked.Exchange(ref _firstUnfinal, k.End);
                    }
                    else nonFinals.Add(k);
                }
                _nonFinals = nonFinals;
                PublishPendingLocked();
                _store.SetPartial(PartialLocked());
                string label = LabelLocked();
                if (label != _label) { _label = label; _store.SetLanguageLabel(label); }
            }
            return rows == null ? null : rows.ToString();
        }

        // The finals since the last endpoint become one line (trimmed; an empty line is skipped).
        // Returns its metrics row, or null.
        string CommitLocked(long avail)
        {
            long firstAvail = _uttFirstAvail, firstStart = _uttFirstStart;
            _uttFirstAvail = -1; _uttFirstStart = -1;
            if (_finals.Count == 0) return null;
            StringBuilder sb = new StringBuilder();
            Dictionary<string, int> langs = new Dictionary<string, int>(StringComparer.Ordinal);
            string lang = null; int best = 0;
            foreach (Tok k in _finals)
            {
                sb.Append(k.Text);
                if (k.Lang == null) continue;
                int n; langs.TryGetValue(k.Lang, out n); langs[k.Lang] = ++n;
                if (n > best) { best = n; lang = k.Lang; }
            }
            long start = _finals[0].Start, end = _finals[_finals.Count - 1].End;
            _finals.Clear();
            PublishPendingLocked();
            string text = sb.ToString().Trim();
            if (text.Length == 0) return null;
            LiveLine line = new LiveLine();
            line.StartSample = start;
            line.EndSample = end;
            line.WallClock = _o.StartLocal.AddTicks(start * 625);
            line.Text = text;
            line.Lang = lang;
            _store.Commit(line);
            return MetricRow(start, end, avail, firstAvail, firstStart);
        }

        string PartialLocked()
        {
            StringBuilder sb = new StringBuilder();
            foreach (Tok k in _finals) sb.Append(k.Text);
            foreach (Tok k in _nonFinals) sb.Append(k.Text);
            return sb.ToString().Trim();
        }

        void PublishPendingLocked()
        {
            long p = -1;
            if (_finals.Count > 0) p = _finals[0].Start;
            if (_nonFinals.Count > 0 && (p < 0 || _nonFinals[0].Start < p)) p = _nonFinals[0].Start;
            Interlocked.Exchange(ref _tokenPendingFrom, p);
        }

        // tl if any token was tl, else the most frequent language; null before any final token.
        string LockedLocked()
        {
            if (_langCounts.ContainsKey("tl")) return "tl";
            string code = null; int best = 0;
            foreach (KeyValuePair<string, int> kv in _langCounts) if (kv.Value > best) { best = kv.Value; code = kv.Key; }
            return code;
        }

        string LabelLocked()
        {
            if (_langCounts.ContainsKey("tl") && _langCounts.ContainsKey("en")) return "Taglish (tl)";
            string code = LockedLocked();
            if (code == null) return "auto-detecting";
            return LiveTranscriber.LangName(code) + " (" + code + ")";
        }

        static string Str(Dictionary<string, object> d, string k) { object v; return d.TryGetValue(k, out v) && v is string ? (string)v : ""; }
        static bool Bool(Dictionary<string, object> d, string k) { object v; return d.TryGetValue(k, out v) && v is bool && (bool)v; }
        static double Num(Dictionary<string, object> d, string k) { object v; return d.TryGetValue(k, out v) && v is double ? (double)v : 0.0; }

        static int ToInt(object v)
        {
            if (v is double) return (int)(double)v;
            string s = v as string;
            int n;
            if (s != null && int.TryParse(s, NumberStyles.Integer, CultureInfo.InvariantCulture, out n)) return n;
            return 0;
        }

        // ---------------- key probe ----------------

        // Tests a key with a short stream on a worker thread: connect with the key, the start message, 2 s of
        // silence in 100 ms frames, the empty text frame, then wait for {"finished":true} or an error reply.
        // Returns at once; the result appears in the returned CloudProbe (never throws, never shows the key).
        public static CloudProbe BeginTest(string endpoint, string apiKey)
        {
            CloudProbe p = new CloudProbe();
            if (string.IsNullOrEmpty(apiKey))
            {
                p.Ok = false; p.Code = 0; p.Message = ProbeNoKeyText; p.Done = true;
                return p;
            }
            string ep = string.IsNullOrEmpty(endpoint) ? new CloudOptions().Endpoint : endpoint;
            Thread t = new Thread(delegate() { RunProbe(p, ep, apiKey); });
            t.IsBackground = true;
            t.Name = "CloudProbe";
            t.Start();
            return p;
        }

        static void RunProbe(CloudProbe p, string endpoint, string key)
        {
            int code = -1;
            string detail = "";
            System.Net.WebSockets.ClientWebSocket ws = null;
            try
            {
                ws = new System.Net.WebSockets.ClientWebSocket();
                code = Probe(ws, endpoint, key, out detail);
            }
            catch (Exception ex) { code = -1; detail = Describe(ex); }
            finally
            {
                if (ws != null)
                {
                    try
                    {
                        System.Net.WebSockets.WebSocketState st = ws.State;
                        if (st == System.Net.WebSockets.WebSocketState.Open || st == System.Net.WebSockets.WebSocketState.CloseReceived)
                            ws.CloseOutputAsync(System.Net.WebSockets.WebSocketCloseStatus.NormalClosure, "", CancellationToken.None).Wait(1000);
                    }
                    catch (Exception) { }
                    try { ws.Abort(); } catch (Exception) { }
                    try { ws.Dispose(); } catch (Exception) { }
                }
                string msg;
                try { msg = ProbeText(code, detail, key); }
                catch (Exception) { msg = ProbeNetworkText; }
                p.Ok = code == 0;
                p.Code = code;
                p.Message = msg;
                p.Done = true;
            }
        }

        // 0 when the stream finished, the HTTP or Soniox error code, or -1 (not reachable, closed, no answer).
        static int Probe(System.Net.WebSockets.ClientWebSocket ws, string endpoint, string key, out string detail)
        {
            detail = "";
            CloudOptions o = new CloudOptions();
            ws.Options.SetRequestHeader("Authorization", "Bearer " + key);
            try { Wait(ws.ConnectAsync(new Uri(endpoint), CancellationToken.None), o.ConnectTimeoutMs, "connect"); }
            catch (Exception ex)
            {
                detail = Describe(ex);
                int status = HttpStatus(ex);
                return status > 0 ? status : -1;
            }
            ProbeReader rd = new ProbeReader(ws);
            int result;
            if (!TrySend(ws, Encoding.UTF8.GetBytes(StartMessage(o)), System.Net.WebSockets.WebSocketMessageType.Text, o.ConnectTimeoutMs, ref detail))
                return AfterSendFailure(rd, ref detail);
            byte[] silence = new byte[3200];   // 100 ms of 16 kHz mono PCM16
            for (int i = 0; i < ProbeFrames; i++)
            {
                if (!TrySend(ws, silence, System.Net.WebSockets.WebSocketMessageType.Binary, o.ConnectTimeoutMs, ref detail))
                    return AfterSendFailure(rd, ref detail);
                if (ProbeReplies(rd, 100, out result, ref detail)) return result;   // also paces the frames at 100 ms
            }
            if (!TrySend(ws, new byte[0], System.Net.WebSockets.WebSocketMessageType.Text, o.ConnectTimeoutMs, ref detail))
                return AfterSendFailure(rd, ref detail);
            if (ProbeReplies(rd, MaxDrainMs, out result, ref detail)) return result;
            detail = "Soniox did not finish the test stream.";
            return -1;
        }

        static bool TrySend(System.Net.WebSockets.ClientWebSocket ws, byte[] b, System.Net.WebSockets.WebSocketMessageType type, int ms, ref string detail)
        {
            try { Wait(ws.SendAsync(new ArraySegment<byte>(b), type, true, CancellationToken.None), ms, "send"); return true; }
            catch (Exception ex) { detail = Describe(ex); return false; }
        }

        // A send failed: Soniox may have sent its reason (an error reply) before closing, so read it if it is there.
        static int AfterSendFailure(ProbeReader rd, ref string detail)
        {
            try
            {
                int r;
                if (ProbeReplies(rd, 1000, out r, ref detail)) return r;
            }
            catch (Exception) { }
            return -1;
        }

        // Reads replies for up to waitMs. True (with result) on finished, an error reply or a close.
        static bool ProbeReplies(ProbeReader rd, int waitMs, out int result, ref string detail)
        {
            result = -1;
            Stopwatch sw = Stopwatch.StartNew();
            while (true)
            {
                int left = (int)Math.Max(0L, waitMs - sw.ElapsedMilliseconds);
                string json = rd.Next(left);
                if (json == null)
                {
                    if (rd.Closed) { detail = "Soniox closed the connection."; result = -1; return true; }
                    if (left <= 0 || sw.ElapsedMilliseconds >= waitMs) return false;
                    continue;
                }
                Dictionary<string, object> d = null;
                try { d = JsonLite.Parse(json) as Dictionary<string, object>; }
                catch (FormatException) { d = null; }
                if (d == null) continue;
                object v;
                if (d.TryGetValue("error_code", out v) && v != null)
                {
                    result = ToInt(v);
                    if (result == 0) result = -1;
                    detail = Str(d, "error_message");
                    return true;
                }
                if (Bool(d, "finished")) { result = 0; return true; }
            }
        }

        static string ProbeText(int code, string detail, string key)
        {
            switch (code)
            {
                case 0: return ProbeOkText;
                case 401: return ProbeBadKeyText;
                case 402: return ProbeNoBalanceText;
                case 429: return ProbeRateLimitText;
                case -1: return ProbeNetworkText;
            }
            return RedactKey("Soniox error " + code.ToString(CultureInfo.InvariantCulture) + ": " + (detail ?? ""), key);
        }

        // Keeps one ReceiveAsync outstanding so the probe can send and read on one thread.
        sealed class ProbeReader
        {
            readonly System.Net.WebSockets.ClientWebSocket _ws;
            readonly byte[] _buf = new byte[16384];
            readonly MemoryStream _ms = new MemoryStream();
            System.Threading.Tasks.Task<System.Net.WebSockets.WebSocketReceiveResult> _t;
            public bool Closed;

            public ProbeReader(System.Net.WebSockets.ClientWebSocket ws) { _ws = ws; }

            // The next whole text message, or null when none arrived within waitMs (Closed set if the server closed).
            public string Next(int waitMs)
            {
                Stopwatch sw = Stopwatch.StartNew();
                while (!Closed)
                {
                    if (_t == null) _t = _ws.ReceiveAsync(new ArraySegment<byte>(_buf), CancellationToken.None);
                    int left = (int)Math.Max(0L, waitMs - sw.ElapsedMilliseconds);
                    if (!_t.Wait(left)) return null;
                    System.Net.WebSockets.WebSocketReceiveResult r = _t.Result;
                    _t = null;
                    if (r.MessageType == System.Net.WebSockets.WebSocketMessageType.Close) { Closed = true; return null; }
                    _ms.Write(_buf, 0, r.Count);
                    if (_ms.Length > 16L * 1024 * 1024) throw new InvalidDataException("Soniox sent a reply larger than 16 MB.");
                    if (!r.EndOfMessage) continue;
                    string s = r.MessageType == System.Net.WebSockets.WebSocketMessageType.Text ? Encoding.UTF8.GetString(_ms.GetBuffer(), 0, (int)_ms.Length) : null;
                    _ms.SetLength(0);
                    if (s != null) return s;
                }
                return null;
            }
        }

        // ---------------- live-metrics.csv ----------------

        // The Task 2 columns: serverMs and queueWaitMs empty, partialsSkipped and forced 0;
        // pauseToCommitMs = commitDelayMs = the newest audio at commit minus the line's end.
        string MetricRow(long start, long end, long avail, long firstAvail, long firstStart)
        {
            if (string.IsNullOrEmpty(_o.MetricsCsvPath)) return null;
            CultureInfo ic = CultureInfo.InvariantCulture;
            long commitMs = avail < 0 ? -1 : (avail - end) * 1000 / Rate;
            long firstMs = (firstAvail < 0 || firstStart < 0) ? -1 : (firstAvail - firstStart) * 1000 / Rate;
            StringBuilder sb = new StringBuilder(96);
            sb.Append(end.ToString(ic)).Append(',');
            sb.Append(commitMs.ToString(ic)).Append(',');
            sb.Append(firstMs.ToString(ic)).Append(',');
            sb.Append(LiveTranscriber.MetricField(EngineName)).Append(',');
            sb.Append(((end - start) / (double)Rate).ToString("0.00", ic)).Append(',');
            sb.Append(",,");                     // serverMs, queueWaitMs
            sb.Append("0,");                     // partialsSkipped
            sb.Append(commitMs.ToString(ic)).Append(',');
            sb.Append("0,");                     // forced; the note stays empty
            return sb.ToString();
        }

        void AppendMetricRow(string rows)
        {
            string path = _o.MetricsCsvPath;
            if (string.IsNullOrEmpty(path) || rows == null) return;
            try
            {
                lock (_metricsLock)
                {
                    bool header = !File.Exists(path) || new FileInfo(path).Length == 0;
                    File.AppendAllText(path, (header ? LiveTranscriber.MetricsHeader + "\n" : "") + rows + "\n", new UTF8Encoding(false));
                }
            }
            catch (Exception) { }
        }
    }

    /// <summary>
    /// The backend a running LiveTranscriber talks to, with a swappable endpoint. When whisper-server
    /// dies, the UI clears the endpoint and restarts the server on a new port; while no endpoint is set,
    /// Transcribe waits (up to WaitMs) instead of failing, so queued commits are neither dropped nor
    /// marked failed during the restart. Close() releases every waiter for good.
    /// </summary>
    public sealed class LiveBackendGate : IWhisperBackend
    {
        readonly object _g = new object();
        IWhisperBackend _inner;
        bool _closed;
        public int WaitMs = 30000;

        public LiveBackendGate(IWhisperBackend inner) { _inner = inner; }

        public void SetInner(IWhisperBackend inner)
        {
            lock (_g) { if (_closed) return; _inner = inner; Monitor.PulseAll(_g); }
        }

        public void Close()
        {
            lock (_g) { _closed = true; _inner = null; Monitor.PulseAll(_g); }
        }

        // How long a failed request waits for the UI to swap in a restarted server (it checks every 250 ms).
        public int SwapWaitMs = 1000;

        public InferenceResult Transcribe(short[] pcm, int count, InferenceOptions o)
        {
            IWhisperBackend b = WaitForInner();
            if (b == null) return NotReady();
            InferenceResult r = b.Transcribe(pcm, count, o);
            if (r != null && r.Ok) return r;
            // A server that died mid-request is replaced by the UI moments later; send the
            // request to the new one instead of failing the utterance against the dead port.
            lock (_g)
            {
                Stopwatch sw = Stopwatch.StartNew();
                while (_inner == b && !_closed)
                {
                    long left = SwapWaitMs - sw.ElapsedMilliseconds;
                    if (left <= 0) break;
                    Monitor.Wait(_g, (int)Math.Min(left, int.MaxValue));
                }
                if (_closed || _inner == b) return r;
            }
            IWhisperBackend next = WaitForInner();
            if (next == null || next == b) return r;
            return next.Transcribe(pcm, count, o);
        }

        IWhisperBackend WaitForInner()
        {
            lock (_g)
            {
                Stopwatch sw = Stopwatch.StartNew();
                while (_inner == null && !_closed)
                {
                    long left = WaitMs - sw.ElapsedMilliseconds;
                    if (left <= 0) break;
                    Monitor.Wait(_g, (int)Math.Min(left, int.MaxValue));
                }
                return _closed ? null : _inner;
            }
        }

        InferenceResult NotReady()
        {
            bool closed;
            lock (_g) closed = _closed;
            InferenceResult r = new InferenceResult();
            r.Ok = false;
            r.Error = closed ? "live engine closed" : "live engine not ready";
            return r;
        }
    }

    /// <summary>
    /// A small JSON reader for the move journal and the cloud engine's tokens.
    /// Objects become Dictionary&lt;string,object&gt;, arrays List&lt;object&gt;, numbers
    /// double, plus string, bool and null. Bad input throws FormatException.
    /// </summary>
    public static class JsonLite
    {
        public static object Parse(string json)
        {
            if (json == null) throw new FormatException("json: null input");
            int i = 0;
            object v = ReadValue(json, ref i, 0);
            SkipWs(json, ref i);
            if (i != json.Length) throw new FormatException("json: extra text at " + i);
            return v;
        }

        static void SkipWs(string s, ref int i)
        {
            while (i < s.Length && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) i++;
        }

        static object ReadValue(string s, ref int i, int depth)
        {
            if (depth > 64) throw new FormatException("json: nested too deep");
            SkipWs(s, ref i);
            if (i >= s.Length) throw new FormatException("json: unexpected end");
            char c = s[i];
            if (c == '{')
            {
                Dictionary<string, object> o = new Dictionary<string, object>(StringComparer.Ordinal);
                i++; SkipWs(s, ref i);
                if (i < s.Length && s[i] == '}') { i++; return o; }
                while (true)
                {
                    SkipWs(s, ref i);
                    if (i >= s.Length || s[i] != '"') throw new FormatException("json: expected a key at " + i);
                    string key = ReadString(s, ref i);
                    SkipWs(s, ref i);
                    if (i >= s.Length || s[i] != ':') throw new FormatException("json: expected ':' at " + i);
                    i++;
                    o[key] = ReadValue(s, ref i, depth + 1);
                    SkipWs(s, ref i);
                    if (i < s.Length && s[i] == ',') { i++; continue; }
                    if (i < s.Length && s[i] == '}') { i++; return o; }
                    throw new FormatException("json: expected ',' or '}' at " + i);
                }
            }
            if (c == '[')
            {
                List<object> a = new List<object>();
                i++; SkipWs(s, ref i);
                if (i < s.Length && s[i] == ']') { i++; return a; }
                while (true)
                {
                    a.Add(ReadValue(s, ref i, depth + 1));
                    SkipWs(s, ref i);
                    if (i < s.Length && s[i] == ',') { i++; continue; }
                    if (i < s.Length && s[i] == ']') { i++; return a; }
                    throw new FormatException("json: expected ',' or ']' at " + i);
                }
            }
            if (c == '"') return ReadString(s, ref i);
            if (Word(s, ref i, "true")) return true;
            if (Word(s, ref i, "false")) return false;
            if (Word(s, ref i, "null")) return null;
            if (c == '-' || (c >= '0' && c <= '9'))
            {
                int start = i;
                i++;
                while (i < s.Length && ((s[i] >= '0' && s[i] <= '9') || s[i] == '.' || s[i] == 'e' || s[i] == 'E' || s[i] == '+' || s[i] == '-')) i++;
                double d;
                if (!double.TryParse(s.Substring(start, i - start), NumberStyles.Float, CultureInfo.InvariantCulture, out d))
                    throw new FormatException("json: bad number at " + start);
                return d;
            }
            throw new FormatException("json: unexpected '" + c + "' at " + i);
        }

        static bool Word(string s, ref int i, string w)
        {
            if (string.CompareOrdinal(s, i, w, 0, w.Length) != 0) return false;
            i += w.Length;
            return true;
        }

        static string ReadString(string s, ref int i)
        {
            i++; // opening quote
            StringBuilder sb = new StringBuilder();
            while (i < s.Length)
            {
                char c = s[i++];
                if (c == '"') return sb.ToString();
                if (c != '\\') { sb.Append(c); continue; }
                if (i >= s.Length) break;
                char e = s[i++];
                switch (e)
                {
                    case '"': sb.Append('"'); break;
                    case '\\': sb.Append('\\'); break;
                    case '/': sb.Append('/'); break;
                    case 'b': sb.Append('\b'); break;
                    case 'f': sb.Append('\f'); break;
                    case 'n': sb.Append('\n'); break;
                    case 'r': sb.Append('\r'); break;
                    case 't': sb.Append('\t'); break;
                    case 'u':
                        int code;
                        if (i + 4 > s.Length || !int.TryParse(s.Substring(i, 4), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out code))
                            throw new FormatException("json: bad \\u escape at " + i);
                        sb.Append((char)code);
                        i += 4;
                        break;
                    default: throw new FormatException("json: bad escape at " + i);
                }
            }
            throw new FormatException("json: unterminated string");
        }

        /// <summary>A JSON string literal, quotes included.</summary>
        public static string Quote(string v)
        {
            if (v == null) return "null";
            StringBuilder sb = new StringBuilder(v.Length + 2);
            sb.Append('"');
            foreach (char c in v)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                        else sb.Append(c);
                        break;
                }
            }
            sb.Append('"');
            return sb.ToString();
        }
    }

    /// <summary>Target names for a saved session set (spec 5.5).</summary>
    public static class SessionNames
    {
        static readonly string[] Reserved = {
            "CON", "PRN", "AUX", "NUL",
            "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
            "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9" };

        // Room for the longest path inside "<name> - Live": " - Live\snapshots\snap_HHmmss_NNN.jpg"
        // and " - Live\audio_HHmmss-HHmmss_HHmmss_NN.wav".
        const int LongestTail = 48;

        public static string Sanitize(string name)
        {
            if (name == null) name = "";
            char[] bad = Path.GetInvalidFileNameChars();
            StringBuilder sb = new StringBuilder(name.Length);
            foreach (char c in name) sb.Append(Array.IndexOf(bad, c) >= 0 ? '_' : c);
            string s = sb.ToString().Trim().TrimEnd('.', ' ');
            if (s.Length == 0) return "Meeting";
            int dot = s.IndexOf('.');
            string stem = dot < 0 ? s : s.Substring(0, dot);
            // Windows also treats "CON .txt" as CON, so compare without trailing spaces.
            string bare = stem.TrimEnd(' ');
            foreach (string r in Reserved)
            {
                if (string.Equals(bare, r, StringComparison.OrdinalIgnoreCase))
                    return s.Substring(0, bare.Length) + "_" + s.Substring(bare.Length);
            }
            return s;
        }

        /// <summary>
        /// The first of name, "name (2)" ... "name (99)" for which no folder\candidate+suffix
        /// exists (nor a leftover candidate.move.json). error: null, "toolong", or "other"
        /// when all 99 are taken.
        /// </summary>
        public static string Resolve(string folder, string name, string[] suffixes, out string error)
        {
            error = null;
            if (suffixes == null) suffixes = new string[0];
            for (int n = 1; n <= 99; n++)
            {
                string candidate = n == 1 ? name : name + " (" + n.ToString(CultureInfo.InvariantCulture) + ")";
                if (folder.Length + 1 + candidate.Length + LongestTail > 259) { error = "toolong"; return null; }
                bool taken = Taken(Path.Combine(folder, candidate + ".move.json"));
                for (int k = 0; k < suffixes.Length && !taken; k++)
                    taken = Taken(Path.Combine(folder, candidate + suffixes[k]));
                if (!taken) return candidate;
            }
            error = "other";
            return null;
        }

        static bool Taken(string p) { return File.Exists(p) || Directory.Exists(p); }
    }

    public sealed class MoveItem
    {
        public string Source;
        public string Target;
        public bool IsDirectory;
    }

    /// <summary>
    /// Moves a finished session set into a folder on its own thread (spec 5.5). Same volume:
    /// File.Move / Directory.Move, renamed back on failure. Cross volume: copy to .ats-part,
    /// verify length and SHA-256, place, then delete the sources. A journal next to the
    /// targets lets Recover finish or roll back after a crash: every file stays in its old
    /// or its new place, never neither. The UI polls Done; nothing here calls PowerShell.
    /// </summary>
    public sealed class SessionMove
    {
        // Test hooks: plain static fields read by the mover thread (never PowerShell delegates).
        public static bool ForceCrossVolume;
        public static long FreeBytesOverride = -1;
        public static int FailCopyAtIndex = -1;
        public static int FailHResult;
        public static int CrashAfterStep = -1;
        public static int[] RetryMs = { 100, 200, 400, 800, 1600 };

        public volatile bool Done;
        public bool Ok;
        public string ErrorKind;
        public string ErrorPath;
        public string ErrorMessage;
        /// <summary>Percent of the journal steps done, 0..100.</summary>
        public int Progress;

        const long SpareBytes = 16L * 1024 * 1024;
        const int HrDiskFull = unchecked((int)0x80070070);
        const int HrHandleDiskFull = unchecked((int)0x80070027);
        const int HrSharing = unchecked((int)0x80070020);
        const int HrLock = unchecked((int)0x80070021);
        const int HrAccess = unchecked((int)0x80070005);
        const string PartExt = ".ats-part";

        sealed class Entry
        {
            public string Src;
            public string Dst;
            public bool Dir;
            public bool IsDone;
        }

        static class Native
        {
            [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
            public static extern bool GetVolumePathNameW(string fileName, StringBuilder volumePath, int bufferLength);
            [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
            public static extern bool GetDiskFreeSpaceExW(string directory, out ulong freeForCaller, out ulong total, out ulong totalFree);
            [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
            public static extern bool MoveFileExW(string existing, string target, int flags);
        }

        readonly string _folder;
        readonly string _journal;
        readonly MoveItem[] _items;
        string _mode;
        string _phase;
        List<Entry> _entries;
        int _writes;
        int _stepsTotal;

        SessionMove(string folder, string journalPath, MoveItem[] items)
        {
            _folder = folder;
            _journal = journalPath;
            _items = items;
        }

        public static bool SameVolume(string a, string b)
        {
            string va = VolumeOf(a), vb = VolumeOf(b);
            return va != null && vb != null && string.Equals(va, vb, StringComparison.OrdinalIgnoreCase);
        }

        static string VolumeOf(string path)
        {
            try
            {
                string full = Path.GetFullPath(path);
                StringBuilder sb = new StringBuilder(1024);
                if (Native.GetVolumePathNameW(full, sb, sb.Capacity)) return sb.ToString();
                return Path.GetPathRoot(full);
            }
            catch (Exception) { return null; }
        }

        /// <summary>Free bytes for this user on the folder's volume; -1 when unknown.</summary>
        public static long FreeBytes(string folder)
        {
            long o = FreeBytesOverride;
            if (o >= 0) return o;
            ulong free, total, totalFree;
            try
            {
                if (Native.GetDiskFreeSpaceExW(folder, out free, out total, out totalFree))
                    return free > (ulong)long.MaxValue ? long.MaxValue : (long)free;
            }
            catch (Exception) { }
            return -1;
        }

        public static SessionMove Begin(string folder, string journalPath, MoveItem[] items)
        {
            SessionMove m = new SessionMove(folder, journalPath, items);
            Thread t = new Thread(m.Run);
            t.IsBackground = true;
            t.Name = "SessionMove";
            t.Start();
            return m;
        }

        // ---------------- the mover thread ----------------

        void Run()
        {
            try
            {
                if (!Preflight()) return;
                if (_mode == "rename") RunRename();
                else RunCopy();
            }
            catch (Exception ex)
            {
                Ok = false;
                if (ErrorKind == null) ErrorKind = Classify(ex);
                if (ErrorMessage == null) ErrorMessage = ex.Message;
            }
            finally
            {
                Done = true;
            }
        }

        void Fail(string kind, string path, string message)
        {
            Ok = false;
            ErrorKind = kind;
            ErrorPath = path;
            ErrorMessage = message;
        }

        bool Preflight()
        {
            if (string.IsNullOrEmpty(_folder) || string.IsNullOrEmpty(_journal) || _items == null || _items.Length == 0)
            { Fail("other", _folder, "nothing to move"); return false; }
            if (!Directory.Exists(_folder)) { Fail("missing", _folder, "folder not found"); return false; }
            string probe = Path.Combine(_folder, ".ats-write-" + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                using (FileStream fs = new FileStream(probe, FileMode.CreateNew, FileAccess.Write, FileShare.None)) { fs.WriteByte(0); }
                File.Delete(probe);
            }
            catch (Exception ex)
            {
                try { if (File.Exists(probe)) File.Delete(probe); } catch (Exception) { }
                string kind = Classify(ex);
                if (kind == "other" || kind == "inuse") kind = "denied";
                Fail(kind, _folder, ex.Message);
                return false;
            }
            if (File.Exists(_journal)) { Fail("other", _journal, "an earlier move into this folder is not finished"); return false; }
            bool cross = ForceCrossVolume;
            foreach (MoveItem it in _items)
            {
                if (it == null || string.IsNullOrEmpty(it.Source) || string.IsNullOrEmpty(it.Target))
                { Fail("other", null, "empty move item"); return false; }
                bool exists = it.IsDirectory ? Directory.Exists(it.Source) : File.Exists(it.Source);
                if (!exists) { Fail("other", it.Source, "source not found"); return false; }
                if (File.Exists(it.Target) || Directory.Exists(it.Target))
                { Fail("other", it.Target, "target already exists"); return false; }
                if (!SameVolume(it.Source, _folder)) cross = true;
            }
            _mode = cross ? "copy" : "rename";
            _entries = new List<Entry>();
            if (!cross)
            {
                foreach (MoveItem it in _items) _entries.Add(NewEntry(it.Source, it.Target, it.IsDirectory));
                _stepsTotal = 1 + _entries.Count;
                return true;
            }
            long total = 0;
            foreach (MoveItem it in _items)
            {
                if (!it.IsDirectory) { _entries.Add(NewEntry(it.Source, it.Target, false)); total += new FileInfo(it.Source).Length; }
                else total += ExpandDir(it.Source, it.Target);
            }
            long free = FreeBytes(_folder);
            if (free >= 0 && free < total + SpareBytes)
            { Fail("full", _folder, "not enough free space"); return false; }
            _stepsTotal = 3 * (1 + _entries.Count);
            return true;
        }

        static Entry NewEntry(string src, string dst, bool dir)
        {
            Entry e = new Entry();
            e.Src = src; e.Dst = dst; e.Dir = dir;
            return e;
        }

        // Pre-order: the directory, its files, then its subdirectories.
        long ExpandDir(string src, string dst)
        {
            _entries.Add(NewEntry(src, dst, true));
            long bytes = 0;
            string[] files = Directory.GetFiles(src);
            Array.Sort(files, StringComparer.OrdinalIgnoreCase);
            foreach (string f in files)
            {
                _entries.Add(NewEntry(f, Path.Combine(dst, Path.GetFileName(f)), false));
                bytes += new FileInfo(f).Length;
            }
            string[] dirs = Directory.GetDirectories(src);
            Array.Sort(dirs, StringComparer.OrdinalIgnoreCase);
            foreach (string d in dirs) bytes += ExpandDir(d, Path.Combine(dst, Path.GetFileName(d)));
            return bytes;
        }

        // Writes the journal; true when the CrashAfterStep hook says to stop here, as a
        // killed process would (no cleanup). Called with write=false it only checks the hook.
        bool Step(bool write)
        {
            if (write)
            {
                WriteJournal(_journal, _mode, _phase, _entries);
                _writes++;
                if (_stepsTotal > 0) Progress = Math.Min(100, _writes * 100 / _stepsTotal);
            }
            int k = CrashAfterStep;
            if (k >= 0 && _writes >= k)
            {
                Fail("crash", null, "test crash after " + _writes + " journal writes");
                return true;
            }
            return false;
        }

        void BeginPhase(string phase)
        {
            _phase = phase;
            foreach (Entry e in _entries) e.IsDone = false;
        }

        void Finish()
        {
            DeleteQuiet(_journal);
            DeleteQuiet(_journal + ".tmp");
            Progress = 100;
            Ok = true;
        }

        // ---- same volume ----

        void RunRename()
        {
            BeginPhase("rename");
            if (Step(false)) return;
            List<Entry> moved = new List<Entry>();
            try
            {
                if (Step(true)) return;
                foreach (Entry e in _entries)
                {
                    RenameWithRetry(e);
                    moved.Add(e);
                    e.IsDone = true;
                    if (Step(true)) return;
                }
            }
            catch (Exception ex)
            {
                if (ErrorKind == null) Fail(Classify(ex), ErrorPath, ex.Message);
                bool clean = true;
                for (int i = moved.Count - 1; i >= 0; i--)
                {
                    try { RenameOnce(moved[i].Dst, moved[i].Src, moved[i].Dir); }
                    catch (Exception) { clean = false; }
                }
                // A rollback that could not finish keeps the journal, so Recover can.
                if (clean) { DeleteQuiet(_journal); DeleteQuiet(_journal + ".tmp"); }
                else ErrorMessage += " (rollback incomplete; finished at next start)";
                return;
            }
            Finish();
        }

        static void RenameOnce(string src, string dst, bool dir)
        {
            if (dir) Directory.Move(src, dst);
            else File.Move(src, dst);
        }

        void RenameWithRetry(Entry e)
        {
            int[] waits = RetryMs ?? new int[0];
            for (int attempt = 0; ; attempt++)
            {
                try
                {
                    RenameOnce(e.Src, e.Dst, e.Dir);
                    return;
                }
                catch (UnauthorizedAccessException ex)
                {
                    // gaps 1.3: any open handle inside a folder makes Directory.Move fail with
                    // "access denied", and the preflight already proved the folder is writable.
                    if (!e.Dir) { Fail("denied", e.Src, ex.Message); throw; }
                    if (attempt >= waits.Length) { Fail("inuse", e.Src, ex.Message); throw; }
                }
                catch (IOException ex)
                {
                    string kind = Classify(ex);
                    // .NET Framework's Directory.Move reports ERROR_ACCESS_DENIED as an IOException
                    // with HResult 0x80070005 (same text as UnauthorizedAccessException): in use too.
                    if (e.Dir && kind == "denied") kind = "inuse";
                    if (kind != "inuse" && kind != "other") { Fail(kind, e.Src, ex.Message); throw; }
                    if (ex is FileNotFoundException || ex is DirectoryNotFoundException || IsAlreadyExists(ex))
                    { Fail("other", e.Src, ex.Message); throw; }
                    if (attempt >= waits.Length) { Fail("inuse", e.Src, ex.Message); throw; }
                }
                Thread.Sleep(Math.Max(0, waits[attempt]));
            }
        }

        static bool IsAlreadyExists(Exception ex)
        {
            int hr = ex.HResult;
            return hr == unchecked((int)0x800700B7) || hr == unchecked((int)0x80070050);
        }

        // ---- cross volume ----

        void RunCopy()
        {
            BeginPhase("copy");
            if (Step(false)) return;
            try
            {
                if (Step(true)) return;
                int fileIndex = 0;
                foreach (Entry e in _entries)
                {
                    if (e.Dir) Directory.CreateDirectory(e.Dst);
                    else { CopyVerified(e, fileIndex); fileIndex++; }
                    e.IsDone = true;
                    if (Step(true)) return;
                }
                BeginPhase("place");
                if (Step(true)) return;
                foreach (Entry e in _entries)
                {
                    if (!e.Dir)
                    {
                        ErrorPath = e.Dst;
                        File.Move(e.Dst + PartExt, e.Dst);
                        ErrorPath = null;
                    }
                    e.IsDone = true;
                    if (Step(true)) return;
                }
            }
            catch (Exception ex)
            {
                if (ErrorKind == null) Fail(Classify(ex), ErrorPath, ex.Message);
                // Mark the rollback in the journal before undoing anything: a journal that still
                // said "place" would make Recover finish a half-undone move forward. Phase copy
                // is what Recover rolls back.
                string failedPhase = _phase;
                _phase = "copy";
                bool marked = true;
                try { WriteJournal(_journal, _mode, _phase, _entries); }
                catch (Exception) { marked = false; }
                if (!marked && failedPhase != "copy")
                {
                    // The journal on disk still says place, and the files still match it:
                    // leave them for Recover to finish forward.
                    ErrorMessage += " (finished at next start)";
                    return;
                }
                if (RemoveCopies(_entries)) { DeleteQuiet(_journal); DeleteQuiet(_journal + ".tmp"); }
                else ErrorMessage += " (cleanup incomplete; rolled back at next start)";
                return;
            }
            BeginPhase("delete");
            if (Step(true)) return;
            string leftover = null, leftoverMsg = null;
            foreach (Entry e in DeleteOrder(_entries))
            {
                try
                {
                    if (e.Dir) { if (Directory.Exists(e.Src)) Directory.Delete(e.Src, false); }
                    else if (File.Exists(e.Src)) { File.SetAttributes(e.Src, FileAttributes.Normal); File.Delete(e.Src); }
                }
                catch (Exception ex)
                {
                    if (leftover == null) { leftover = e.Src; leftoverMsg = ex.Message; }
                }
                e.IsDone = true;
                if (Step(true)) return;
            }
            if (leftover != null)
            {
                // Both copies exist: the move is complete, the old copy stays. Never data loss.
                DeleteQuiet(_journal);
                DeleteQuiet(_journal + ".tmp");
                Fail("leftover", leftover, leftoverMsg);
                return;
            }
            Finish();
        }

        // Files in order, then directories deepest first.
        static List<Entry> DeleteOrder(List<Entry> entries)
        {
            List<Entry> order = new List<Entry>();
            foreach (Entry e in entries) if (!e.Dir) order.Add(e);
            for (int i = entries.Count - 1; i >= 0; i--) if (entries[i].Dir) order.Add(entries[i]);
            return order;
        }

        void CopyVerified(Entry e, int fileIndex)
        {
            string part = e.Dst + PartExt;
            ErrorPath = e.Src;
            byte[] srcHash;
            long length = 0;
            using (FileStream src = new FileStream(e.Src, FileMode.Open, FileAccess.Read, FileShare.Read, 81920))
            using (FileStream dst = new FileStream(part, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920))
            using (System.Security.Cryptography.SHA256 sha = System.Security.Cryptography.SHA256.Create())
            {
                byte[] buf = new byte[81920];
                bool injected = FailCopyAtIndex >= 0 && FailCopyAtIndex == fileIndex;
                int n;
                while ((n = src.Read(buf, 0, buf.Length)) > 0)
                {
                    dst.Write(buf, 0, n);
                    sha.TransformBlock(buf, 0, n, null, 0);
                    length += n;
                    if (injected) ThrowInjected();
                }
                if (injected) ThrowInjected();
                sha.TransformFinalBlock(buf, 0, 0);
                srcHash = sha.Hash;
                dst.Flush(true);
            }
            using (FileStream chk = new FileStream(part, FileMode.Open, FileAccess.Read, FileShare.Read, 81920))
            using (System.Security.Cryptography.SHA256 sha = System.Security.Cryptography.SHA256.Create())
            {
                if (chk.Length != length) throw new IOException("copy of " + Path.GetFileName(e.Src) + " has the wrong size");
                byte[] h = sha.ComputeHash(chk);
                for (int i = 0; i < h.Length; i++)
                    if (h[i] != srcHash[i]) throw new IOException("copy of " + Path.GetFileName(e.Src) + " does not match the original");
            }
            ErrorPath = null;
        }

        static void ThrowInjected()
        {
            int hr = FailHResult;
            if (hr == 0) throw new IOException("test copy failure");
            throw new IOException("test copy failure 0x" + hr.ToString("X8", CultureInfo.InvariantCulture), hr);
        }

        // Rolls a copy back: deletes this operation's parts and placed targets, then its (now
        // empty) target dirs. The sources are never touched, and a placed target is deleted only
        // while its source is still there with the same length; otherwise it is kept and the
        // rollback is not clean. True when nothing of ours is left.
        static bool RemoveCopies(List<Entry> entries)
        {
            bool clean = true;
            foreach (Entry e in entries)
            {
                if (e.Dir) continue;
                if (!DeleteQuiet(e.Dst + PartExt)) clean = false;
                if (!File.Exists(e.Dst)) continue;
                bool sourceKept;
                try { sourceKept = File.Exists(e.Src) && new FileInfo(e.Src).Length == new FileInfo(e.Dst).Length; }
                catch (Exception) { sourceKept = false; }
                if (!sourceKept || !DeleteQuiet(e.Dst)) clean = false;
            }
            for (int i = entries.Count - 1; i >= 0; i--)
            {
                Entry e = entries[i];
                if (!e.Dir || !Directory.Exists(e.Dst)) continue;
                try { Directory.Delete(e.Dst, false); } catch (Exception) { clean = false; }
            }
            return clean;
        }

        static bool DeleteQuiet(string path)
        {
            try
            {
                if (File.Exists(path)) { File.SetAttributes(path, FileAttributes.Normal); File.Delete(path); }
                return !File.Exists(path);
            }
            catch (Exception) { return false; }
        }

        static string Classify(Exception ex)
        {
            if (ex is PathTooLongException) return "toolong";
            if (ex is UnauthorizedAccessException) return "denied";
            if (ex is IOException)
            {
                int hr = ex.HResult;
                if (hr == HrDiskFull || hr == HrHandleDiskFull) return "full";
                if (hr == HrSharing || hr == HrLock) return "inuse";
                if (hr == HrAccess) return "denied";
            }
            return "other";
        }

        // ---------------- journal ----------------

        static void WriteJournal(string path, string mode, string phase, List<Entry> entries)
        {
            StringBuilder sb = new StringBuilder();
            sb.Append("{\"v\":1,\"mode\":").Append(JsonLite.Quote(mode));
            sb.Append(",\"phase\":").Append(JsonLite.Quote(phase)).Append(",\"items\":[");
            for (int i = 0; i < entries.Count; i++)
            {
                Entry e = entries[i];
                if (i > 0) sb.Append(',');
                sb.Append("{\"src\":").Append(JsonLite.Quote(e.Src));
                sb.Append(",\"dst\":").Append(JsonLite.Quote(e.Dst));
                sb.Append(",\"dir\":").Append(e.Dir ? "true" : "false");
                sb.Append(",\"done\":").Append(e.IsDone ? "true" : "false").Append('}');
            }
            sb.Append("]}");
            byte[] bytes = new UTF8Encoding(false).GetBytes(sb.ToString());
            string tmp = path + ".tmp";
            using (FileStream fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                fs.Write(bytes, 0, bytes.Length);
                fs.Flush(true);
            }
            // MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH
            if (!Native.MoveFileExW(tmp, path, 0x1 | 0x8))
                throw new IOException("journal write failed", Marshal.GetHRForLastWin32Error());
        }

        /// <summary>
        /// Finishes or rolls back a move a crash interrupted. Rename mode completes forward when
        /// the folder is writable, else rolls back. Copy mode rolls back in phase copy (a failed
        /// live run also marks its rollback as phase copy) and completes forward in phases place
        /// and delete. Afterwards no .ats-part is left and the journal is deleted. False (journal
        /// kept) when that could not be done, for example when a copy that should be in place is
        /// missing; error then says why. True with error "leftover" when every file is in place
        /// but an old copy stayed.
        /// </summary>
        public static bool Recover(string journalPath, out string error)
        {
            error = null;
            try
            {
                string folder = Path.GetDirectoryName(journalPath);
                if (!File.Exists(journalPath))
                {
                    if (!Directory.Exists(folder)) { error = "missing"; return false; }
                    DeleteQuiet(journalPath + ".tmp");
                    return true;
                }
                Dictionary<string, object> j = JsonLite.Parse(File.ReadAllText(journalPath, Encoding.UTF8)) as Dictionary<string, object>;
                if (j == null) throw new FormatException("journal is not an object");
                string mode = j["mode"] as string;
                string phase = j["phase"] as string;
                List<Entry> entries = new List<Entry>();
                foreach (object o in (List<object>)j["items"])
                {
                    Dictionary<string, object> d = (Dictionary<string, object>)o;
                    Entry e = NewEntry((string)d["src"], (string)d["dst"], (bool)d["dir"]);
                    e.IsDone = (bool)d["done"];
                    entries.Add(e);
                }
                bool ok;
                if (mode == "rename") ok = RecoverRename(folder, entries, out error);
                else if (mode == "copy") ok = RecoverCopy(phase, entries, out error);
                else throw new FormatException("journal mode '" + mode + "'");
                if (!ok) return false;
                DeleteQuiet(journalPath);
                DeleteQuiet(journalPath + ".tmp");
                if (File.Exists(journalPath)) { error = "other"; return false; }
                return true;
            }
            catch (Exception ex)
            {
                error = Classify(ex) + ": " + ex.Message;
                return false;
            }
        }

        static bool Writable(string folder)
        {
            string probe = Path.Combine(folder, ".ats-write-" + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                using (FileStream fs = new FileStream(probe, FileMode.CreateNew, FileAccess.Write, FileShare.None)) { fs.WriteByte(0); }
                File.Delete(probe);
                return true;
            }
            catch (Exception)
            {
                DeleteQuiet(probe);
                return false;
            }
        }

        static bool Exists(Entry e, string path)
        {
            return e.Dir ? Directory.Exists(path) : File.Exists(path);
        }

        static bool RecoverRename(string folder, List<Entry> entries, out string error)
        {
            error = null;
            if (Directory.Exists(folder) && Writable(folder))
            {
                try
                {
                    foreach (Entry e in entries)
                        if (Exists(e, e.Src) && !Exists(e, e.Dst)) RenameOnce(e.Src, e.Dst, e.Dir);
                    return true;
                }
                catch (Exception ex)
                {
                    error = Classify(ex) + ": " + ex.Message;
                    // Fall through: put everything back instead.
                }
            }
            bool clean = true;
            for (int i = entries.Count - 1; i >= 0; i--)
            {
                Entry e = entries[i];
                if (!Exists(e, e.Dst) || Exists(e, e.Src)) continue;
                try { RenameOnce(e.Dst, e.Src, e.Dir); }
                catch (Exception ex) { clean = false; if (error == null) error = Classify(ex) + ": " + ex.Message; }
            }
            if (clean) error = null;
            return clean;
        }

        static bool RecoverCopy(string phase, List<Entry> entries, out string error)
        {
            error = null;
            if (phase == "copy")
            {
                // Copies were not all verified yet, or a failed live run marked its rollback:
                // drop the copies, the sources are intact.
                if (RemoveCopies(entries)) return true;
                error = "other: could not remove the copies";
                return false;
            }
            if (phase != "place" && phase != "delete") { error = "other: journal phase '" + phase + "'"; return false; }
            // Every copy was verified before phase place began: finish forward.
            foreach (Entry e in entries)
            {
                if (e.Dir) { Directory.CreateDirectory(e.Dst); continue; }
                string part = e.Dst + PartExt;
                if (File.Exists(part))
                {
                    if (!File.Exists(e.Dst)) File.Move(part, e.Dst);
                    else if (File.Exists(e.Src)) File.Delete(part);
                }
            }
            // A source whose copy is not in place cannot move forward. Delete no source then:
            // the move is unfinished, not "moved with an old copy left"; the journal stays.
            foreach (Entry e in entries)
            {
                if (e.Dir || !File.Exists(e.Src)) continue;
                if (!File.Exists(e.Dst)) { error = "other: the copy of " + e.Src + " is missing"; return false; }
                if (new FileInfo(e.Dst).Length != new FileInfo(e.Src).Length)
                { error = "other: the copy of " + e.Src + " differs"; return false; }
            }
            string leftover = null;
            foreach (Entry e in DeleteOrder(entries))
            {
                try
                {
                    if (e.Dir)
                    {
                        if (Directory.Exists(e.Src)) Directory.Delete(e.Src, false);
                    }
                    else if (File.Exists(e.Src))
                    {
                        // Delete a source only when its copy is in place.
                        if (!File.Exists(e.Dst) || new FileInfo(e.Dst).Length != new FileInfo(e.Src).Length) { leftover = e.Src; continue; }
                        File.SetAttributes(e.Src, FileAttributes.Normal);
                        File.Delete(e.Src);
                    }
                }
                catch (Exception) { if (leftover == null) leftover = e.Src; }
            }
            foreach (Entry e in entries)
                if (!e.Dir && File.Exists(e.Dst + PartExt)) { error = "other: a partial copy is left"; return false; }
            if (leftover != null) error = "leftover";
            return true;
        }
    }
}
'@
}

# Second block: needs System.Windows.Forms, so it stays out of the AudioEngine block.
if (-not ([System.Management.Automation.PSTypeName]'ScreenTools.HotkeyWindow').Type) {
Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing' -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace ScreenTools
{
    // Message-only window that owns one global hotkey. WM_HOTKEY is counted in C#;
    // the UI polls TakePresses() from a timer, so no script runs on the message path.
    public sealed class HotkeyWindow : NativeWindow, IDisposable
    {
        const int WM_HOTKEY = 0x0312;
        static readonly IntPtr HWND_MESSAGE = new IntPtr(-3);
        [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
        [DllImport("user32.dll", SetLastError = true)] static extern bool UnregisterHotKey(IntPtr hWnd, int id);
        int _presses;
        int _id = -1;
        bool _disposed;

        public HotkeyWindow()
        {
            CreateParams cp = new CreateParams();
            cp.Parent = HWND_MESSAGE;
            CreateHandle(cp);
        }

        public bool Register(int id, uint modifiers, uint vk)
        {
            if (_disposed || Handle == IntPtr.Zero) return false;
            if (_id >= 0) { UnregisterHotKey(Handle, _id); _id = -1; }
            if (!RegisterHotKey(Handle, id, modifiers | 0x4000u, vk)) return false;   // MOD_NOREPEAT
            _id = id;
            return true;
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WM_HOTKEY) Interlocked.Increment(ref _presses);
            base.WndProc(ref m);
        }

        // Presses since the last call.
        public int TakePresses() { return Interlocked.Exchange(ref _presses, 0); }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            if (_id >= 0 && Handle != IntPtr.Zero) { UnregisterHotKey(Handle, _id); _id = -1; }
            if (Handle != IntPtr.Zero) DestroyHandle();
        }
    }

    public sealed class WindowInfo { public IntPtr Handle; public string Title; public string ExeName; }

    // Screen and window capture for the live snapshots. Everything here is
    // synchronous and runs on the caller's thread; the UI never waits on FFmpeg.
    public static class ScreenCapture
    {
        delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
        [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
        [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
        [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr h);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h, uint cmd);
        [DllImport("user32.dll")] static extern int GetWindowTextLength(IntPtr h);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, System.Text.StringBuilder sb, int max);
        [DllImport("user32.dll", EntryPoint = "GetWindowLongW")] static extern int GetWindowLong32(IntPtr h, int index);
        [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] static extern IntPtr GetWindowLongPtr64(IntPtr h, int index);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
        [DllImport("user32.dll")] static extern bool RedrawWindow(IntPtr h, IntPtr rect, IntPtr rgn, uint flags);

        // True when a Matroska file holds at least one Cluster (ID 1F 43 B6 75),
        // i.e. at least one frame; the first cluster follows the ~600-byte header.
        public static bool MkvHasFrames(string path)
        {
            try
            {
                using (var fs = new System.IO.FileStream(path, System.IO.FileMode.Open, System.IO.FileAccess.Read, System.IO.FileShare.ReadWrite | System.IO.FileShare.Delete))
                {
                    byte[] b = new byte[(int)Math.Min(fs.Length, 1 << 20)];
                    int n = 0, r;
                    while (n < b.Length && (r = fs.Read(b, n, b.Length - n)) > 0) n += r;
                    for (int i = 0; i + 3 < n; i++)
                        if (b[i] == 0x1F && b[i + 1] == 0x43 && b[i + 2] == 0xB6 && b[i + 3] == 0x75) return true;
                }
            }
            catch { }
            return false;
        }

        // True for a window handle that still exists.
        public static bool IsLiveWindow(IntPtr h) { return h != IntPtr.Zero && IsWindow(h); }

        // Keepalive for FFmpeg gfxcapture, which only delivers a frame when the
        // window repaints (and honours 'q' only on the next frame). Invalidates
        // the whole window with an erase: RDW_INVALIDATE | RDW_ERASE |
        // RDW_ALLCHILDREN | RDW_FRAME. Measured: without RDW_ERASE no frame came;
        // with it Notepad, charmap and a WinForms window in another process all
        // repainted and q exited within 0.8 s. No RDW_UPDATENOW: the paint is
        // posted, so a hung target can never block the caller.
        public static bool PokeWindow(IntPtr h)
        {
            if (h == IntPtr.Zero || !IsWindow(h)) return false;
            return RedrawWindow(h, IntPtr.Zero, IntPtr.Zero, 0x0001 | 0x0004 | 0x0080 | 0x0400);
        }
        [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out int value, int size);
        [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool QueryFullProcessImageName(IntPtr proc, uint flags, System.Text.StringBuilder sb, ref int size);

        const int GWL_EXSTYLE = -20;
        const long WS_EX_TOOLWINDOW = 0x80, WS_EX_APPWINDOW = 0x40000;
        const uint GW_OWNER = 4, PW_RENDERFULLCONTENT = 2;

        // The app's own main window, so the picker never offers it.
        public static IntPtr OwnHandle = IntPtr.Zero;

        static long ExStyle(IntPtr h)
        {
            return IntPtr.Size == 8 ? GetWindowLongPtr64(h, GWL_EXSTYLE).ToInt64() : (long)GetWindowLong32(h, GWL_EXSTYLE);
        }

        static string ExeOf(IntPtr h)
        {
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (pid == 0) return "";
            IntPtr p = OpenProcess(0x1000, false, pid);   // PROCESS_QUERY_LIMITED_INFORMATION
            if (p == IntPtr.Zero) return "";
            try
            {
                System.Text.StringBuilder sb = new System.Text.StringBuilder(520);
                int n = sb.Capacity;
                if (!QueryFullProcessImageName(p, 0, sb, ref n)) return "";
                return System.IO.Path.GetFileName(sb.ToString());
            }
            finally { CloseHandle(p); }
        }

        // Visible, titled, non-tool, un-owned, un-cloaked top-level windows, except OwnHandle.
        public static WindowInfo[] ListWindows()
        {
            System.Collections.Generic.List<WindowInfo> res = new System.Collections.Generic.List<WindowInfo>();
            EnumWindows(delegate (IntPtr h, IntPtr l)
            {
                try
                {
                    if (h == OwnHandle || !IsWindowVisible(h)) return true;
                    int len = GetWindowTextLength(h);
                    if (len <= 0) return true;
                    long ex = ExStyle(h);
                    if ((ex & WS_EX_TOOLWINDOW) != 0) return true;
                    if (GetWindow(h, GW_OWNER) != IntPtr.Zero && (ex & WS_EX_APPWINDOW) == 0) return true;
                    int cloaked = 0;
                    if (DwmGetWindowAttribute(h, 14, out cloaked, 4) == 0 && cloaked != 0) return true;
                    RECT r; if (!GetWindowRect(h, out r)) return true;
                    if (!IsIconic(h) && (r.Right - r.Left < 2 || r.Bottom - r.Top < 2)) return true;
                    System.Text.StringBuilder sb = new System.Text.StringBuilder(len + 2);
                    GetWindowText(h, sb, sb.Capacity);
                    string title = sb.ToString();
                    if (title.Length == 0 || title == "Program Manager") return true;
                    WindowInfo w = new WindowInfo(); w.Handle = h; w.Title = title; w.ExeName = ExeOf(h);
                    res.Add(w);
                }
                catch { }
                return true;
            }, IntPtr.Zero);
            return res.ToArray();
        }

        // Same exe (case-insensitive) with the same title, else the first window of that exe,
        // else a window with the same title from any exe, else null.
        public static WindowInfo FindWindow(WindowInfo[] list, string exe, string title)
        {
            if (list == null) return null;
            WindowInfo firstExe = null;
            if (!string.IsNullOrEmpty(exe))
            {
                foreach (WindowInfo w in list)
                {
                    if (string.Equals(w.ExeName, exe, StringComparison.OrdinalIgnoreCase))
                    {
                        if (title != null && w.Title == title) return w;
                        if (firstExe == null) firstExe = w;
                    }
                }
                if (firstExe != null) return firstExe;
            }
            if (!string.IsNullOrEmpty(title)) foreach (WindowInfo w in list) if (w.Title == title) return w;
            return null;
        }

        // PrintWindow with PW_RENDERFULLCONTENT. Null when the window is gone or minimized.
        public static System.Drawing.Bitmap CaptureWindow(IntPtr hwnd)
        {
            if (hwnd == IntPtr.Zero || !IsWindow(hwnd) || IsIconic(hwnd)) return null;
            RECT r; if (!GetWindowRect(hwnd, out r)) return null;
            int w = r.Right - r.Left, h = r.Bottom - r.Top;
            if (w < 2 || h < 2 || w > 16384 || h > 16384) return null;
            if (IsHungAppWindow(hwnd)) return null;   // PrintWindow would block on a hung app
            System.Drawing.Bitmap bmp = new System.Drawing.Bitmap(w, h, System.Drawing.Imaging.PixelFormat.Format32bppRgb);
            bool ok = false;
            try
            {
                using (System.Drawing.Graphics g = System.Drawing.Graphics.FromImage(bmp))
                {
                    IntPtr hdc = g.GetHdc();
                    try { ok = PrintWindow(hwnd, hdc, PW_RENDERFULLCONTENT); }
                    finally { g.ReleaseHdc(hdc); }
                }
            }
            catch { ok = false; }
            if (!ok) { bmp.Dispose(); return null; }
            return bmp;
        }

        // Screen indexes with the primary screen first and the others in their original order.
        // Monitor targets are stored as that ordinal (monitor:0 = primary, monitor:1 = first other screen, ...),
        // so Main monitor keeps meaning the primary screen even when AllScreens[0] is not it.
        public static int[] PrimaryFirstOrder(bool[] isPrimary)
        {
            System.Collections.Generic.List<int> order = new System.Collections.Generic.List<int>();
            if (isPrimary == null) return order.ToArray();
            for (int i = 0; i < isPrimary.Length; i++) if (isPrimary[i]) { order.Add(i); break; }
            for (int i = 0; i < isPrimary.Length; i++) if (order.Count == 0 || order[0] != i) order.Add(i);
            return order.ToArray();
        }

        public static System.Drawing.Bitmap CaptureMonitor(int index)
        {
            Screen[] all = Screen.AllScreens;
            if (index < 0 || index >= all.Length) return null;
            System.Drawing.Rectangle b = all[index].Bounds;
            if (b.Width < 1 || b.Height < 1) return null;
            System.Drawing.Bitmap bmp = new System.Drawing.Bitmap(b.Width, b.Height, System.Drawing.Imaging.PixelFormat.Format32bppRgb);
            try
            {
                using (System.Drawing.Graphics g = System.Drawing.Graphics.FromImage(bmp))
                    g.CopyFromScreen(b.Location, System.Drawing.Point.Empty, b.Size);
                return bmp;
            }
            catch { bmp.Dispose(); return null; }
        }

        // Samples a bitmap through one read-only lock, no copy of the pixel buffer.
        static T WithLock<T>(System.Drawing.Bitmap b, Func<Func<int, int, int>, T> body)
        {
            System.Drawing.Imaging.BitmapData d = b.LockBits(new System.Drawing.Rectangle(0, 0, b.Width, b.Height),
                System.Drawing.Imaging.ImageLockMode.ReadOnly, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
            try
            {
                long baseAddr = d.Scan0.ToInt64(); int stride = d.Stride;
                Func<int, int, int> luma = delegate (int x, int y)
                {
                    int v = Marshal.ReadInt32(new IntPtr(baseAddr + (long)y * stride + (long)x * 4));
                    return (299 * ((v >> 16) & 255) + 587 * ((v >> 8) & 255) + 114 * (v & 255)) / 1000;
                };
                return body(luma);
            }
            finally { b.UnlockBits(d); }
        }

        // More than 98% of 1000 sampled pixels below luma 8. A null bitmap counts as black.
        public static bool IsMostlyBlack(System.Drawing.Bitmap b)
        {
            if (b == null || b.Width < 1 || b.Height < 1) return true;
            int w = b.Width, h = b.Height;
            return WithLock<bool>(b, delegate (Func<int, int, int> luma)
            {
                int dark = 0, n = 0;
                for (int j = 0; j < 25; j++)
                    for (int i = 0; i < 40; i++)
                    {
                        if (luma((int)((i + 0.5) * w / 40.0), (int)((j + 0.5) * h / 25.0)) < 8) dark++;
                        n++;
                    }
                return dark * 100.0 / n > 98.0;
            });
        }

        // 64x36 grayscale, each cell the mean of a 4x4 sample grid.
        public static byte[] Thumb(System.Drawing.Bitmap b)
        {
            byte[] t = new byte[64 * 36];
            if (b == null || b.Width < 1 || b.Height < 1) return t;
            int w = b.Width, h = b.Height;
            return WithLock<byte[]>(b, delegate (Func<int, int, int> luma)
            {
                for (int ty = 0; ty < 36; ty++)
                    for (int tx = 0; tx < 64; tx++)
                    {
                        int sum = 0;
                        for (int sy = 0; sy < 4; sy++)
                            for (int sx = 0; sx < 4; sx++)
                                sum += luma((int)((tx + (sx + 0.5) / 4.0) * w / 64.0), (int)((ty + (sy + 0.5) / 4.0) * h / 36.0));
                        t[ty * 64 + tx] = (byte)(sum / 16);
                    }
                return t;
            });
        }

        // Mean absolute difference, 0..255. A missing or mismatched thumb is a full change.
        public static double ThumbDiff(byte[] a, byte[] b)
        {
            if (a == null || b == null || a.Length != b.Length || a.Length == 0) return 255.0;
            long s = 0;
            for (int i = 0; i < a.Length; i++) s += Math.Abs(a[i] - b[i]);
            return s / (double)a.Length;
        }

        // Save when the picture changed (diff above 6.0) or 120 s have passed since the last save.
        public static bool ShouldSave(double diff, double secondsSinceLastSave)
        {
            return diff > 6.0 || secondsSinceLastSave >= 120.0;
        }

        public static void SaveJpeg(System.Drawing.Bitmap b, string path, int maxWidth, long quality)
        {
            string dir = System.IO.Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir)) System.IO.Directory.CreateDirectory(dir);
            System.Drawing.Bitmap scaled = null;
            try
            {
                System.Drawing.Image src = b;
                if (maxWidth > 0 && b.Width > maxWidth)
                {
                    int h = Math.Max(1, (int)Math.Round(b.Height * (double)maxWidth / b.Width));
                    scaled = new System.Drawing.Bitmap(maxWidth, h, System.Drawing.Imaging.PixelFormat.Format24bppRgb);
                    using (System.Drawing.Graphics g = System.Drawing.Graphics.FromImage(scaled))
                    {
                        g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
                        g.DrawImage(b, new System.Drawing.Rectangle(0, 0, maxWidth, h));
                    }
                    src = scaled;
                }
                System.Drawing.Imaging.ImageCodecInfo codec = null;
                foreach (System.Drawing.Imaging.ImageCodecInfo c in System.Drawing.Imaging.ImageCodecInfo.GetImageEncoders())
                    if (c.MimeType == "image/jpeg") { codec = c; break; }
                if (codec == null) { src.Save(path, System.Drawing.Imaging.ImageFormat.Jpeg); return; }
                using (System.Drawing.Imaging.EncoderParameters ep = new System.Drawing.Imaging.EncoderParameters(1))
                {
                    ep.Param[0] = new System.Drawing.Imaging.EncoderParameter(System.Drawing.Imaging.Encoder.Quality, quality);
                    src.Save(path, codec, ep);
                }
            }
            finally { if (scaled != null) scaled.Dispose(); }
        }

        // Backslash-escapes the characters an FFmpeg filter argument treats specially.
        public static string EscapeFilterValue(string s)
        {
            if (s == null) return "";
            System.Text.StringBuilder sb = new System.Text.StringBuilder();
            foreach (char c in s)
            {
                if ("\\':,[];=".IndexOf(c) >= 0) sb.Append('\\');
                sb.Append(c);
            }
            return sb.ToString();
        }

        // The window_title= value for gfxcapture: the title as a literal regex, then filter-escaped twice.
        // A double quote cannot be passed on the command line, so it becomes a one-character wildcard.
        public static string GfxWindowTitleArg(string title)
        {
            if (title == null) title = "";
            System.Text.StringBuilder re = new System.Text.StringBuilder("^");
            foreach (char c in title)
            {
                if (c == '"') { re.Append('.'); continue; }
                if ("\\^$.|?*+()[]{}".IndexOf(c) >= 0) re.Append('\\');
                re.Append(c);
            }
            re.Append('$');   // anchored: the whole title, not any window containing it
            // Two levels: the filtergraph parser unescapes once, then the filter's option parser again.
            return EscapeFilterValue(EscapeFilterValue(re.ToString()));
        }
    }

    // DXGI output enumeration for FFmpeg ddagrab. ddagrab's output_idx is the
    // index passed to IDXGIAdapter::EnumOutputs on the adapter of its D3D11
    // device, and with no device given FFmpeg creates that device on the
    // default adapter (EnumAdapters index 0). Neither Screen.AllScreens nor
    // EnumDisplayDevices promise that order, so a monitor is matched by its GDI
    // device name (\\.\DISPLAYn), which DXGI_OUTPUT_DESC.DeviceName reports too.
    // Raw vtable calls keep this free of COM interface declarations.
    public static class DxgiOutputs
    {
        [DllImport("dxgi.dll")] static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr factory);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct OutputDesc
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
            public int Left, Top, Right, Bottom;
            public int AttachedToDesktop;
            public int Rotation;
            public IntPtr Monitor;
        }

        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int EnumFn(IntPtr self, uint index, out IntPtr item);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int DescFn(IntPtr self, out OutputDesc desc);

        // IUnknown (3) + IDXGIObject (4): IDXGIFactory::EnumAdapters, IDXGIAdapter::EnumOutputs and IDXGIOutput::GetDesc are all slot 7.
        const int Slot = 7;
        static readonly Guid IID_IDXGIFactory1 = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");

        static T Method<T>(IntPtr obj) where T : class
        {
            IntPtr vtbl = Marshal.ReadIntPtr(obj);
            IntPtr fn = Marshal.ReadIntPtr(vtbl, Slot * IntPtr.Size);
            return (T)(object)Marshal.GetDelegateForFunctionPointer(fn, typeof(T));
        }

        // Every output as (adapter, output, device name), in DXGI order.
        static List3 Enumerate()
        {
            var result = new List3();
            Guid iid = IID_IDXGIFactory1;
            IntPtr factory;
            if (CreateDXGIFactory1(ref iid, out factory) < 0 || factory == IntPtr.Zero) return result;
            try
            {
                EnumFn enumAdapters = Method<EnumFn>(factory);
                for (uint a = 0; a < 16; a++)
                {
                    IntPtr adapter;
                    if (enumAdapters(factory, a, out adapter) < 0 || adapter == IntPtr.Zero) break;
                    try
                    {
                        EnumFn enumOutputs = Method<EnumFn>(adapter);
                        for (uint o = 0; o < 32; o++)
                        {
                            IntPtr output;
                            if (enumOutputs(adapter, o, out output) < 0 || output == IntPtr.Zero) break;
                            try
                            {
                                OutputDesc d;
                                if (Method<DescFn>(output)(output, out d) >= 0) result.Add((int)a, (int)o, d.DeviceName ?? "");
                            }
                            finally { Marshal.Release(output); }
                        }
                    }
                    finally { Marshal.Release(adapter); }
                }
            }
            catch { }
            finally { Marshal.Release(factory); }
            return result;
        }

        sealed class List3
        {
            public readonly System.Collections.Generic.List<int> Adapters = new System.Collections.Generic.List<int>();
            public readonly System.Collections.Generic.List<int> Outputs = new System.Collections.Generic.List<int>();
            public readonly System.Collections.Generic.List<string> Names = new System.Collections.Generic.List<string>();
            public void Add(int a, int o, string n) { Adapters.Add(a); Outputs.Add(o); Names.Add(n); }
        }

        // The output index of the monitor with this GDI device name (Screen.DeviceName)
        // on its adapter, or -1 when no DXGI output has that name.
        public static int FindOutput(string deviceName, out int adapter)
        {
            adapter = -1;
            if (string.IsNullOrEmpty(deviceName)) return -1;
            List3 all = Enumerate();
            for (int i = 0; i < all.Names.Count; i++)
            {
                if (string.Equals(all.Names[i], deviceName, StringComparison.OrdinalIgnoreCase))
                {
                    adapter = all.Adapters[i];
                    return all.Outputs[i];
                }
            }
            return -1;
        }

        // "adapter/output name" for each output, for logs.
        public static string[] List()
        {
            List3 all = Enumerate();
            string[] s = new string[all.Names.Count];
            for (int i = 0; i < s.Length; i++) s[i] = all.Adapters[i] + "/" + all.Outputs[i] + " " + all.Names[i];
            return s;
        }
    }

    // Spec 5.4 transcript: the feed timer edits the RichTextBox with redraw off and puts the
    // user's scroll position back, so new text never moves the view or the selection.
    public static class FeedNative
    {
        const int WM_SETREDRAW = 0x000B;
        const int WM_VSCROLL = 0x0115;
        const int SB_BOTTOM = 7;
        const int EM_GETFIRSTVISIBLELINE = 0x00CE;
        const int EM_LINESCROLL = 0x00B6;
        const int EM_GETSCROLLPOS = 0x04DD;
        const int EM_SETSCROLLPOS = 0x04DE;

        [StructLayout(LayoutKind.Sequential)]
        struct POINT { public int X; public int Y; }

        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, ref POINT lParam);
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);

        public static System.Drawing.Point GetScrollPos(IntPtr hWnd)
        {
            POINT p = new POINT();
            SendMessage(hWnd, EM_GETSCROLLPOS, IntPtr.Zero, ref p);
            return new System.Drawing.Point(p.X, p.Y);
        }

        public static void SetScrollPos(IntPtr hWnd, int x, int y)
        {
            POINT p = new POINT();
            p.X = x; p.Y = y;
            SendMessage(hWnd, EM_SETSCROLLPOS, IntPtr.Zero, ref p);
        }

        public static void SetRedraw(IntPtr hWnd, bool on)
        {
            SendMessage(hWnd, WM_SETREDRAW, new IntPtr(on ? 1 : 0), IntPtr.Zero);
        }

        // Shows the end of the text without moving the caret or the selection.
        public static void ScrollToBottom(IntPtr hWnd)
        {
            SendMessage(hWnd, WM_VSCROLL, new IntPtr(SB_BOTTOM), IntPtr.Zero);
        }

        public static int FirstVisibleLine(IntPtr hWnd)
        {
            return SendMessage(hWnd, EM_GETFIRSTVISIBLELINE, IntPtr.Zero, IntPtr.Zero).ToInt32();
        }

        // Scrolls by whole display lines (negative = up).
        public static void ScrollLines(IntPtr hWnd, int lines)
        {
            SendMessage(hWnd, EM_LINESCROLL, IntPtr.Zero, new IntPtr(lines));
        }

        const int EM_SETSEL = 0x00B1;
        const int EM_GETOLEINTERFACE = 0x0400 + 60;
        const int tomSelStartActive = 1;
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, out IntPtr lParam);

        // True when the selection's active end (the end a drag, Shift+arrow or Shift+click moves) is
        // its start: an upward selection. Read from the TOM selection (ITextDocument through
        // EM_GETOLEINTERFACE); false when it cannot be read.
        public static bool SelectionStartActive(IntPtr hWnd)
        {
            IntPtr ole = IntPtr.Zero, doc = IntPtr.Zero;
            object rcw = null, sel = null;
            try
            {
                SendMessage(hWnd, EM_GETOLEINTERFACE, IntPtr.Zero, out ole);
                if (ole == IntPtr.Zero) return false;
                Guid iid = new Guid("8CC497C0-A1DF-11CE-8098-00AA0047BE5D");   // ITextDocument
                if (Marshal.QueryInterface(ole, ref iid, out doc) != 0 || doc == IntPtr.Zero) return false;
                rcw = Marshal.GetObjectForIUnknown(doc);
                sel = rcw.GetType().InvokeMember("Selection", System.Reflection.BindingFlags.GetProperty, null, rcw, null);
                if (sel == null) return false;
                object f = sel.GetType().InvokeMember("Flags", System.Reflection.BindingFlags.GetProperty, null, sel, null);
                return (Convert.ToInt32(f) & tomSelStartActive) != 0;
            }
            catch (Exception) { return false; }
            finally
            {
                if (sel != null && Marshal.IsComObject(sel)) Marshal.ReleaseComObject(sel);
                if (rcw != null && Marshal.IsComObject(rcw)) Marshal.ReleaseComObject(rcw);
                if (doc != IntPtr.Zero) Marshal.Release(doc);
                if (ole != IntPtr.Zero) Marshal.Release(ole);
            }
        }

        // Selects from anchor to active (EM_SETSEL keeps the order: active < anchor makes the start
        // the active end, as an upward drag leaves it).
        public static void SelectRange(IntPtr hWnd, int anchor, int active)
        {
            SendMessage(hWnd, EM_SETSEL, new IntPtr(anchor), new IntPtr(active));
        }
    }
}
'@
}

# Third block (live v2 5.3): the Cloud API key, kept with DPAPI. ProtectedData is in System.Security.dll,
# so it stays out of the AudioEngine block (mscorlib and System.dll only).
if (-not ([System.Management.Automation.PSTypeName]'CloudKey.KeyStore').Type) {
Add-Type -ReferencedAssemblies System.Security -TypeDefinition @'
using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace CloudKey
{
    // The Soniox API key at rest: DPAPI CurrentUser with a fixed entropy, in one file
    // (%LOCALAPPDATA%\AITranscriberStudio\cloud-key.bin). The plain key is never written anywhere.
    public static class KeyStore
    {
        static readonly byte[] Entropy = Encoding.UTF8.GetBytes("AITranscriberStudio.cloud-key.v1");

        // Encrypts and writes the key: a temp file next to it, then a rename over the old one.
        public static void Save(string path, string key)
        {
            if (string.IsNullOrEmpty(path)) throw new ArgumentException("No key path.");
            if (string.IsNullOrEmpty(key)) throw new ArgumentException("No key.");
            byte[] plain = Encoding.UTF8.GetBytes(key);
            byte[] data;
            try { data = ProtectedData.Protect(plain, Entropy, DataProtectionScope.CurrentUser); }
            finally { Array.Clear(plain, 0, plain.Length); }
            string full = Path.GetFullPath(path);
            string dir = Path.GetDirectoryName(full);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            string tmp = full + ".tmp";
            using (FileStream fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                fs.Write(data, 0, data.Length);
                fs.Flush(true);
            }
            if (File.Exists(full)) File.Replace(tmp, full, null);
            else File.Move(tmp, full);
        }

        // The key, or null when the file is missing or cannot be decrypted (another user, damaged).
        public static string Load(string path)
        {
            try
            {
                if (string.IsNullOrEmpty(path) || !File.Exists(path)) return null;
                byte[] plain = ProtectedData.Unprotect(File.ReadAllBytes(path), Entropy, DataProtectionScope.CurrentUser);
                try { return Encoding.UTF8.GetString(plain); }
                finally { Array.Clear(plain, 0, plain.Length); }
            }
            catch (Exception) { return null; }
        }

        public static bool Exists(string path)
        {
            try { return !string.IsNullOrEmpty(path) && File.Exists(path); }
            catch (Exception) { return false; }
        }

        // Deletes the key file (and a temp file a broken Save left). True when no key file is left.
        public static bool Delete(string path)
        {
            if (string.IsNullOrEmpty(path)) return true;
            bool ok = true;
            foreach (string f in new string[] { path, path + ".tmp" })
            {
                try { if (File.Exists(f)) File.Delete(f); }
                catch (Exception) { ok = false; }
            }
            return ok && !File.Exists(path);
        }
    }
}
'@
}


# ==============================================================================
#  SETTINGS
# ==============================================================================
$script:Settings = @{
    OutputDevice = ''; InputDevice = ''; UseSystem = $true; UseMic = $true
    LiveModel = ''; FinalModel = ''; FileModel = ''; Language = 'taglish'
    SaveFolder = [Environment]::GetFolderPath('Desktop'); Vocabulary = ''
    FileVocabulary = ''; SystemGain = 100; MicGain = 100
    CopyMinutes = 5   # Copy for AI range: 0 = whole meeting
    CopyAudioMinutes = 5     # live v2 5.6: Copy audio quick choice: 0 = whole meeting, 1, 5, 10 or 30
    UseSnapshots = $true; SnapshotTarget = 'monitor:0'   # monitor:<n> or window:<exe>|<title>
    RecordScreen = $false   # spec 5.8: optional low-fps screen recording, off by default
    LiveThreads = 0          # live v2 5.1.4: 0 = auto (min(LiveThreadsAutoCap, Threads)); 4-12 = fixed
    SmallPromptAnswer = ''   # live v2 5.1.1: '' = not asked yet, 'yes' or 'no' once answered (older settings hold 'oo'/'hindi'; any non-empty value counts as answered)
    LastSaveFolder = ''      # live v2 5.5: the folder of the last Save here; SaveFolder stays the recording default
    DeclinedFinals = ''      # live v2 5.7: session dirs whose startup final-pass offer got No, joined with |, last 50
    CloudNoticeAccepted = $false   # live v2 5.3: the Cloud notice was accepted once (the engine choice itself is never saved)
}

function Import-AppSettings {
    try {
        if (Test-Path $SettingsPath) {
            $raw = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            foreach ($p in $raw.PSObject.Properties) {
                if (-not $script:Settings.ContainsKey($p.Name)) { continue }
                if ($p.Name -eq 'Language') {
                    # The old combo saved item text; anything that is not a current code is auto.
                    $code = if ($p.Value -is [string]) { $p.Value.Trim().ToLowerInvariant() } else { '' }
                    $script:Settings.Language = if (@('auto', 'taglish', 'tl', 'en', 'es', 'ja', 'zh', 'ko') -contains $code) { $code } else { 'auto' }
                    continue
                }
                $expected = $script:Settings[$p.Name]
                if ($expected -is [bool] -and $p.Value -isnot [bool]) { continue }
                if ($expected -is [string] -and ($p.Value -isnot [string] -or $p.Value.Length -gt 32768)) { continue }
                if ($expected -is [int] -and ($p.Value -isnot [int] -or $p.Value -lt 0 -or $p.Value -gt 200)) { continue }
                $script:Settings[$p.Name] = $p.Value
            }
        }
    } catch { }
}

function Export-AppSettings {
    $temp = $SettingsPath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temp, ([pscustomobject]$script:Settings | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($true)))
        if ([IO.File]::Exists($SettingsPath)) { [IO.File]::Replace($temp, $SettingsPath, [NullString]::Value) }   # a plain $null becomes '' and throws
        else { [IO.File]::Move($temp, $SettingsPath) }
    } catch { }
    finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}
Import-AppSettings

# ==============================================================================
#  THEME
# ==============================================================================
function C ([int]$r, [int]$g, [int]$b) { [System.Drawing.Color]::FromArgb($r, $g, $b) }
function CA ([int]$a, [int]$r, [int]$g, [int]$b) { [System.Drawing.Color]::FromArgb($a, $r, $g, $b) }

$Theme = @{
    Page        = (C 244 246 250)
    Surface     = (C 255 255 255)
    Inset       = (C 248 250 252)
    Border      = (C 226 232 240)
    BorderMuted = (C 236 240 246)
    Ink         = (C 15 23 42)
    InkSoft     = (C 71 85 105)
    InkMuted    = (C 130 143 163)
    Navy        = (C 16 24 43)
    NavySoft    = (C 148 163 184)
    Accent      = (C 37 99 235)
    AccentDark  = (C 29 78 216)
    AccentSoft  = (C 239 246 255)
    Danger      = (C 220 38 38)
    DangerDark  = (C 185 28 28)
    Success     = (C 5 150 105)
    SuccessSoft = (C 236 253 245)
    Amber       = (C 217 119 6)
    AmberSoft   = (C 255 251 235)
}

$FontUI      = New-Object System.Drawing.Font('Segoe UI', 9)
$FontUISemi  = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$FontLabel   = New-Object System.Drawing.Font('Segoe UI Semibold', 8.25)
$FontTitle   = New-Object System.Drawing.Font('Segoe UI Semibold', 10.5)
$FontBrand   = New-Object System.Drawing.Font('Segoe UI Semibold', 15)
$FontBrandSub= New-Object System.Drawing.Font('Segoe UI', 8.5)
$FontBtn     = New-Object System.Drawing.Font('Segoe UI Semibold', 10.5)
$FontMono    = New-Object System.Drawing.Font('Cascadia Mono', 9.5)
if ($FontMono.Name -ne 'Cascadia Mono') { $FontMono = New-Object System.Drawing.Font('Consolas', 9.5) }
$FontMeter   = New-Object System.Drawing.Font('Segoe UI Semibold', 7.5)
# Icons are Segoe MDL2 Assets glyphs: emoji draw as boxes in GDI+ and GDI. Without the font
# ($FontIcon $null) only the text is drawn.
$FontIcon    = New-Object System.Drawing.Font('Segoe MDL2 Assets', 10)
if ($FontIcon.Name -ne 'Segoe MDL2 Assets') { $FontIcon = $null }

# ==============================================================================
#  DRAWING HELPERS
# ==============================================================================
function New-RoundedPath {
    param([System.Drawing.Rectangle]$Rect, [int]$Radius)
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [Math]::Max(1, $Radius * 2)
    if ($Rect.Width -le $d -or $Rect.Height -le $d) { $p.AddRectangle($Rect); return $p }
    $p.AddArc($Rect.X, $Rect.Y, $d, $d, 180, 90)
    $p.AddArc($Rect.Right - $d, $Rect.Y, $d, $d, 270, 90)
    $p.AddArc($Rect.Right - $d, $Rect.Bottom - $d, $d, $d, 0, 90)
    $p.AddArc($Rect.X, $Rect.Bottom - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

function Enable-DoubleBuffer($ctrl) {
    try {
        [System.Windows.Forms.Control].GetProperty('DoubleBuffered',
            [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($ctrl, $true, $null)
    } catch { }
}

# Paint coordinates use the original 96-DPI design space. Pixel-unit fonts
# follow the same Graphics transform as paths, avoiding a second DPI expansion
# of point-unit fonts. The shared cache keeps the meter repaint allocation-free
# for fonts and is disposed after the window closes.
$script:PaintFontCache = @{}
function Get-AppPaintFont([System.Drawing.Font]$Font) {
    $key = $Font.Name + '|' + $Font.SizeInPoints.ToString('R', [Globalization.CultureInfo]::InvariantCulture) + '|' + [int]$Font.Style + '|' + $Font.GdiCharSet + '|' + $Font.GdiVerticalFont
    if (-not $script:PaintFontCache.ContainsKey($key)) {
        $script:PaintFontCache[$key] = [Drawing.Font]::new($Font.FontFamily, [single]($Font.SizeInPoints * 96.0 / 72.0), $Font.Style, [Drawing.GraphicsUnit]::Pixel, $Font.GdiCharSet, $Font.GdiVerticalFont)
    }
    return $script:PaintFontCache[$key]
}

# A card is a panel painted as a rounded white surface with a hairline border and
# a soft drop shadow. Its BackColor matches the page so the corners read clean.
function New-Card {
    param([int]$X, [int]$Y, [int]$W, [int]$H, [string]$Title = '')
    $card = New-Object System.Windows.Forms.Panel
    $card.Location = [System.Drawing.Point]::new($X, $Y)
    $card.Size = [System.Drawing.Size]::new($W, $H)
    $card.BackColor = $Theme.Page
    Enable-DoubleBuffer $card
    $card | Add-Member -NotePropertyName CardTitle -NotePropertyValue $Title -Force
    $card.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $paintState = $g.Save()
        try {
            $paintScale = [single][Math]::Max(1.0, $script:UiScale)
            $g.PageUnit = [Drawing.GraphicsUnit]::Pixel
            $g.ScaleTransform($paintScale, $paintScale)
            $paintW = [single]($s.Width / $paintScale)
            $paintH = [single]($s.Height / $paintScale)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        # soft shadow: a few progressively lighter rounded outlines
        for ($i = 3; $i -ge 1; $i--) {
            $r = [System.Drawing.Rectangle]::new($i, $i + 1, $paintW - 1 - ($i * 2), $paintH - 1 - ($i * 2))
            $pth = New-RoundedPath $r 12
            $pen = New-Object System.Drawing.Pen((CA (10 * (4 - $i)) 15 23 42), 1)
            $g.DrawPath($pen, $pth); $pen.Dispose(); $pth.Dispose()
        }
        $rect = [System.Drawing.Rectangle]::new(0, 0, $paintW - 5, $paintH - 6)
        $path = New-RoundedPath $rect 12
        $br = New-Object System.Drawing.SolidBrush($Theme.Surface)
        $g.FillPath($br, $path); $br.Dispose()
        $pen = New-Object System.Drawing.Pen($Theme.Border, 1)
        $g.DrawPath($pen, $path); $pen.Dispose()
        $path.Dispose()
        if ($s.CardTitle) {
            $tb = New-Object System.Drawing.SolidBrush($Theme.Ink)
            $g.DrawString($s.CardTitle, (Get-AppPaintFont $FontTitle), $tb, 20, 16)
            $tb.Dispose()
            $lp = New-Object System.Drawing.Pen($Theme.BorderMuted, 1)
            $g.DrawLine($lp, 20, 44, $paintW - 25, 44)
            $lp.Dispose()
        }
    
        } finally { $g.Restore($paintState) }
    })
    return $card
}

function New-FieldLabel {
    param([string]$Text, [int]$X, [int]$Y)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = [System.Drawing.Point]::new($X, $Y)
    $l.AutoSize = $true
    $l.Font = $FontLabel
    $l.ForeColor = $Theme.InkMuted
    $l.BackColor = $Theme.Surface
    return $l
}

# Ruling 28 (owner, 2026-12-15): no text ever ends in an ellipsis. Text whose length is not known
# (a window title, a meeting name, an error) is cut to fit at a word boundary with no glyph, and
# the whole text goes in a tooltip. Get-FitText returns $Text when it fits $Width px on one line in
# $Font, else its longest start that ends at a word and fits (trailing , ; : - and dashes dropped);
# a first word wider than $Width is cut between characters.
function Get-FitText {
    param([string]$Text, [System.Drawing.Font]$Font, [int]$Width)
    $t = [string]$Text
    if ($t.Length -eq 0 -or $null -eq $Font -or $Width -le 0) { return $t }
    $flags = [System.Windows.Forms.TextFormatFlags]'NoPrefix, SingleLine'
    $big = [System.Drawing.Size]::new([int]::MaxValue, [int]::MaxValue)
    if ([System.Windows.Forms.TextRenderer]::MeasureText($t, $Font, $big, $flags).Width -le $Width) { return $t }
    $trim = [char[]]@(' ', ',', ';', ':', '-', [char]0x2013, [char]0x2014, [char]0xB7)
    $cut = $t
    while ($true) {
        $i = $cut.LastIndexOf(' ')
        if ($i -le 0) { break }
        $cut = $cut.Substring(0, $i).TrimEnd($trim)
        if ($cut.Length -eq 0) { break }
        if ([System.Windows.Forms.TextRenderer]::MeasureText($cut, $Font, $big, $flags).Width -le $Width) {
            # A cut that leaves a bracket open goes back to before the last unmatched opener's word.
            while ($cut.Length -gt 0) {
                $open = New-Object System.Collections.Generic.List[int]
                for ($k = 0; $k -lt $cut.Length; $k++) {
                    $ch = $cut[$k]
                    if ($ch -eq '(' -or $ch -eq '[') { $open.Add($k) }
                    elseif (($ch -eq ')' -or $ch -eq ']') -and $open.Count -gt 0) { $open.RemoveAt($open.Count - 1) }
                }
                if ($open.Count -eq 0) { break }
                $sp = $cut.LastIndexOf(' ', $open[$open.Count - 1])
                $cut = if ($sp -gt 0) { $cut.Substring(0, $sp).TrimEnd($trim) } else { '' }
            }
            if ($cut.Length -gt 0) { return $cut }
            break
        }
    }
    $word = $t.TrimStart()
    $sp = $word.IndexOf(' ')
    if ($sp -gt 0) { $word = $word.Substring(0, $sp) }
    $lo = 1; $hi = $word.Length
    while ($lo -lt $hi) {
        $mid = [int][Math]::Ceiling(($lo + $hi) / 2.0)
        if ([System.Windows.Forms.TextRenderer]::MeasureText($word.Substring(0, $mid), $Font, $big, $flags).Width -le $Width) { $lo = $mid } else { $hi = $mid - 1 }
    }
    return $word.Substring(0, $lo)
}

# $Text cut to at most $Max characters at the last word boundary (no glyph); a text with no space
# in its first $Max characters is cut at $Max.
function Get-WordCut {
    param([string]$Text, [int]$Max)
    $t = [string]$Text
    if ($t.Length -le $Max) { return $t }
    $i = $t.LastIndexOf(' ', [Math]::Min($Max, $t.Length - 1))
    $cut = if ($i -gt 0) { $t.Substring(0, $i) } else { $t.Substring(0, $Max) }
    $short = $cut.TrimEnd([char[]]@(' ', ',', ';', ':', '-', [char]0x2013, [char]0x2014, [char]0xB7))
    if ($short.Length -gt 0) { return $short }
    return $t.Substring(0, $Max)
}

# Shows $Text on a one-line label, cut to its width by Get-FitText; when cut, $ToolTip (if any)
# holds the whole text. The label keeps the whole text (FullText) and fits it again on a resize.
function Set-FitText {
    param($Label, [string]$Text, $ToolTip)
    if ($null -eq $Label -or $Label.IsDisposed) { return }
    if ($null -eq $Label.PSObject.Properties['FullText']) {
        $Label | Add-Member -NotePropertyName FullText -NotePropertyValue '' -Force
        $Label | Add-Member -NotePropertyName FitTip -NotePropertyValue $null -Force
        $Label.Add_SizeChanged({ param($s, $e) try { if ($null -ne $s.PSObject.Properties['FullText']) { Set-FitText $s ([string]$s.FullText) $s.FitTip } } catch { } })
    }
    $Label.FullText = [string]$Text
    $Label.FitTip = $ToolTip
    $shown = Get-FitText $Text $Label.Font ($Label.ClientSize.Width - $Label.Padding.Horizontal - 2)
    if ($Label.Text -cne $shown) { $Label.Text = $shown }
    if ($null -ne $ToolTip) {
        $tip = if ($shown -cne [string]$Text) { [string]$Text } else { '' }
        if ($ToolTip.GetToolTip($Label) -cne $tip) { $ToolTip.SetToolTip($Label, $tip) }
    }
}

# Ruling 32 F3: the Speakers and Mic combos hold device names of any length. The combo is owner
# drawn: the closed box shows the name cut at a word by Get-FitText (no glyph) with the whole name
# in $ToolTip, and the open list is as wide as its longest name (up to the screen's working area),
# so every row is whole. DrawItem, DropDown and SizeChanged are raised on the UI thread.
function Initialize-DeviceCombo {
    param($Combo, $ToolTip)
    $Combo.DrawMode = [System.Windows.Forms.DrawMode]::OwnerDrawFixed
    $Combo | Add-Member -NotePropertyName ClosedText -NotePropertyValue '' -Force
    $Combo | Add-Member -NotePropertyName FitTip -NotePropertyValue $ToolTip -Force
    $Combo.Add_DrawItem({ param($s, $e) try { Invoke-DeviceComboDraw $s $e } catch { } })
    $Combo.Add_DropDown({ param($s, $e) try { Update-DeviceComboFit $s } catch { } })
    $Combo.Add_SizeChanged({ param($s, $e) try { Update-DeviceComboFit $s } catch { } })
}

function Invoke-DeviceComboDraw {
    param($Combo, [System.Windows.Forms.DrawItemEventArgs]$E)
    $E.DrawBackground()
    if ($E.Index -lt 0 -or $E.Index -ge $Combo.Items.Count) {
        # No item (an emptied list): the closed box shows nothing, so no name is left in the tooltip.
        $S0 = [System.Windows.Forms.DrawItemState]
        if (($E.State -band $S0::ComboBoxEdit) -eq $S0::ComboBoxEdit) {
            if ($null -ne $Combo.PSObject.Properties['ClosedText']) { $Combo.ClosedText = '' }
            $tip0 = if ($null -ne $Combo.PSObject.Properties['FitTip']) { $Combo.FitTip } else { $null }
            if ($null -ne $tip0 -and $tip0.GetToolTip($Combo) -cne '') { $tip0.SetToolTip($Combo, '') }
        }
        return
    }
    $full = [string]$Combo.GetItemText($Combo.Items[$E.Index])
    $text = $full
    $S = [System.Windows.Forms.DrawItemState]
    if (($E.State -band $S::ComboBoxEdit) -eq $S::ComboBoxEdit) {
        $text = Get-FitText $full $E.Font $E.Bounds.Width
        if ($null -ne $Combo.PSObject.Properties['ClosedText']) { $Combo.ClosedText = $text }
        $tipper = if ($null -ne $Combo.PSObject.Properties['FitTip']) { $Combo.FitTip } else { $null }
        if ($null -ne $tipper) {
            $tip = if ($text -cne $full) { $full } else { '' }
            if ($tipper.GetToolTip($Combo) -cne $tip) { $tipper.SetToolTip($Combo, $tip) }
        }
    }
    $fore = if (($E.State -band $S::Disabled) -eq $S::Disabled) { [System.Drawing.SystemColors]::GrayText }
            elseif (($E.State -band $S::Selected) -eq $S::Selected) { [System.Drawing.SystemColors]::HighlightText }
            else { $Combo.ForeColor }
    $flags = [System.Windows.Forms.TextFormatFlags]'NoPrefix, SingleLine, VerticalCenter, Left'
    [System.Windows.Forms.TextRenderer]::DrawText($E.Graphics, $text, $E.Font, $E.Bounds, $fore, $flags)
}

# The open list's width: the longest name and the list's scroll bar, at least the combo's width,
# at most the working area of the combo's screen.
function Update-DeviceComboFit {
    param($Combo)
    if ($null -eq $Combo -or $Combo.IsDisposed) { return }
    $flags = [System.Windows.Forms.TextFormatFlags]'NoPrefix, SingleLine'
    $big = [System.Drawing.Size]::new([int]::MaxValue, [int]::MaxValue)
    $need = 0
    foreach ($it in $Combo.Items) {
        $tw = [System.Windows.Forms.TextRenderer]::MeasureText([string]$Combo.GetItemText($it), $Combo.Font, $big, $flags).Width
        if ($tw -gt $need) { $need = $tw }
    }
    $need += [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth + 4
    $cap = [System.Windows.Forms.Screen]::FromControl($Combo).WorkingArea.Width
    $w = [Math]::Max(1, [Math]::Min([Math]::Max($Combo.Width, $need), [Math]::Max($cap, $Combo.Width)))
    if ($Combo.DropDownWidth -ne $w) { $Combo.DropDownWidth = $w }
}

# Split-button arrow zone (right edge of a button with SplitArrow set), in
# physical pixels; the paint code draws the glyph centred in the same zone and
# the click handler uses it as the hit region.
function Get-SplitArrowZone {
    param([int]$Width, [int]$Height)
    $z = [int][Math]::Round(28 * [Math]::Max(1.0, [double]$script:UiScale))
    return [System.Drawing.Rectangle]::new($Width - $z, 0, $z, $Height)
}

# Where the arrow glyph lands (centred in the zone), in physical pixels.
function Get-SplitArrowGlyphBounds {
    param([int]$Width, [int]$Height, $Font)
    $zone = Get-SplitArrowZone $Width $Height
    $size = [System.Windows.Forms.TextRenderer]::MeasureText([string][char]0x25BE, $Font)
    $gw = [Math]::Min($size.Width, $zone.Width)
    return [System.Drawing.Rectangle]::new($zone.Left + [int](($zone.Width - $gw) / 2), [int](($Height - $size.Height) / 2), $gw, $size.Height)
}

# Spec 5.6 A: the Copy audio quick menu. Tag = minutes (0 = whole meeting); -1 opens the range
# dialog (Task 16). The remembered choice shows as the item's check mark.
function New-CopyAudioMenu {
    $m = New-Object System.Windows.Forms.ContextMenuStrip
    $opts = @(@('Last 1 min', 1), @('Last 5 min', 5), @('Last 10 min', 10), @('Last 30 min', 30), @('Whole Meeting', 0), @('Choose a Time Range', -1))
    foreach ($opt in $opts) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem($opt[0])
        $mi.Tag = [int]$opt[1]
        [void]$m.Items.Add($mi)
    }
    return $m
}

# The glyph a button draws left of its text, as @{ Text; Font }, or $null. A StateGlyph button
# (Record) draws a dot for 'Record' and a square for every other text, in its own font;
# otherwise the -Icon code point is drawn in Segoe MDL2 Assets when that font exists.
function Get-AppButtonGlyph {
    param($Button, [string]$Text = $null)
    if ($null -eq $Button) { return $null }
    $t = if ($PSBoundParameters.ContainsKey('Text')) { $Text } else { [string]$Button.Text }
    if ($Button.StateGlyph) {
        $ch = if ($t -eq 'Record') { [char]0x25CF } else { [char]0x25A0 }
        return @{ Text = [string]$ch; Font = $Button.Font }
    }
    if ($Button.Icon -and $null -ne $FontIcon) { return @{ Text = [string]$Button.Icon; Font = $FontIcon } }
    return $null
}

# Width in physical pixels of what a button draws: the glyph, a 4 px gap and the text
# (TextRenderer at the real font size). -Text measures another text the button can show.
function Get-AppButtonContentWidth {
    param($Button, [string]$Text = $null)
    $t = if ($PSBoundParameters.ContainsKey('Text')) { $Text } else { [string]$Button.Text }
    $w = [System.Windows.Forms.TextRenderer]::MeasureText($t, $Button.Font).Width
    $glyph = Get-AppButtonGlyph $Button $t
    if ($glyph) {
        $w += [System.Windows.Forms.TextRenderer]::MeasureText($glyph.Text, $glyph.Font).Width
        $w += [int][Math]::Round(4 * [Math]::Max(1.0, [double]$script:UiScale))
    }
    return [int]$w
}

# A button width that fits its glyph and text (or -Text) with 14 px each side, at least $Min logical.
function Get-AppButtonFitWidth {
    param($Button, [int]$Min, [double]$Scale, [string]$Text = $null)
    $c = if ($PSBoundParameters.ContainsKey('Text')) { Get-AppButtonContentWidth $Button $Text } else { Get-AppButtonContentWidth $Button }
    return [int][Math]::Max([Math]::Round($Min * $Scale), $c + [Math]::Round(28 * $Scale))
}

# Owner-drawn button with hover/press states; WinForms flat buttons cannot do
# rounded corners or a real hover tint on their own. -Icon is a Segoe MDL2 Assets
# code point drawn left of the text (only the text when the font is missing).
function New-AppButton {
    param(
        [string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H,
        [ValidateSet('Primary', 'Danger', 'Success', 'Ghost', 'Subtle')][string]$Kind = 'Primary',
        $Font = $null, [int]$Radius = 8, [string]$Icon = ''
    )
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = [System.Drawing.Point]::new($X, $Y)
    $b.Size = [System.Drawing.Size]::new($W, $H)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $Theme.Surface
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.Font = if ($Font) { $Font } else { $FontUISemi }
    $b.TabStop = $true
    $b | Add-Member -NotePropertyName Kind -NotePropertyValue $Kind -Force
    $b | Add-Member -NotePropertyName Hover -NotePropertyValue $false -Force
    $b | Add-Member -NotePropertyName Pressed -NotePropertyValue $false -Force
    $b | Add-Member -NotePropertyName Radius -NotePropertyValue $Radius -Force
    $b | Add-Member -NotePropertyName SplitArrow -NotePropertyValue $false -Force
    $b | Add-Member -NotePropertyName Icon -NotePropertyValue $Icon -Force
    $b | Add-Member -NotePropertyName StateGlyph -NotePropertyValue $false -Force
    Enable-DoubleBuffer $b
    $b.Add_MouseEnter({ $this.Hover = $true; $this.Invalidate() })
    $b.Add_MouseLeave({ $this.Hover = $false; $this.Pressed = $false; $this.Invalidate() })
    $b.Add_MouseDown({ $this.Pressed = $true; $this.Invalidate() })
    $b.Add_MouseUp({ $this.Pressed = $false; $this.Invalidate() })
    $b.Add_EnabledChanged({ $this.Invalidate() })
    $b.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $paintState = $g.Save()
        try {
            $paintScale = [single][Math]::Max(1.0, $script:UiScale)
            $g.PageUnit = [Drawing.GraphicsUnit]::Pixel
            $g.ScaleTransform($paintScale, $paintScale)
            $paintW = [single]($s.Width / $paintScale)
            $paintH = [single]($s.Height / $paintScale)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        $g.Clear($s.Parent.BackColor)
        $rect = [System.Drawing.Rectangle]::new(0, 0, $paintW - 1, $paintH - 1)
        $path = New-RoundedPath $rect $s.Radius

        $fill = $null; $fore = $null; $border = $null
        switch ($s.Kind) {
            'Primary' { $fill = if (-not $s.Enabled) { C 191 205 228 } elseif ($s.Pressed) { C 24 64 175 } elseif ($s.Hover) { $Theme.AccentDark } else { $Theme.Accent }; $fore = $Theme.Surface }
            'Danger'  { $fill = if (-not $s.Enabled) { C 228 191 191 } elseif ($s.Pressed) { C 153 27 27 } elseif ($s.Hover) { $Theme.DangerDark } else { $Theme.Danger }; $fore = $Theme.Surface }
            'Success' { $fill = if (-not $s.Enabled) { C 191 220 208 } elseif ($s.Pressed) { C 4 108 78 } elseif ($s.Hover) { C 4 120 87 } else { $Theme.Success }; $fore = $Theme.Surface }
            'Ghost'   { $fill = if ($s.Pressed) { C 226 232 240 } elseif ($s.Hover) { $Theme.Inset } else { $Theme.Surface }; $fore = if (-not $s.Enabled) { $Theme.InkMuted } else { $Theme.InkSoft }; $border = $Theme.Border }
            'Subtle'  { $fill = if ($s.Pressed) { C 219 234 254 } elseif ($s.Hover) { $Theme.AccentSoft } else { $Theme.Inset }; $fore = if (-not $s.Enabled) { $Theme.InkMuted } else { $Theme.Accent }; $border = $Theme.Border }
        }
        $br = New-Object System.Drawing.SolidBrush($fill)
        $g.FillPath($br, $path); $br.Dispose()
        if ($border) { $pen = New-Object System.Drawing.Pen($border, 1); $g.DrawPath($pen, $path); $pen.Dispose() }
        $path.Dispose()

        $sf = New-Object System.Drawing.StringFormat
        $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
        $tb = New-Object System.Drawing.SolidBrush($fore)
        $areaW = $paintW
        if ($s.SplitArrow) {
            $zoneW = [single]((Get-SplitArrowZone $s.Width $s.Height).Width / $paintScale)   # same zone the click uses
            $areaW = $paintW - $zoneW
            $g.DrawString([string][char]0x25BE, (Get-AppPaintFont $s.Font), $tb, [System.Drawing.RectangleF]::new($paintW - $zoneW, 0, $zoneW, $paintH), $sf)
            $divPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(110, $fore), 1)
            $g.DrawLine($divPen, [single]($paintW - $zoneW), [single]10, [single]($paintW - $zoneW), [single]($paintH - 10)); $divPen.Dispose()
        }
        $glyph = Get-AppButtonGlyph $s
        if ($glyph) {
            # The glyph and the text are centred together as one run.
            $gsf = New-Object System.Drawing.StringFormat
            $gsf.LineAlignment = 'Center'; $gsf.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
            $gFont = Get-AppPaintFont $glyph.Font; $tFont = Get-AppPaintFont $s.Font
            $gw = $g.MeasureString($glyph.Text, $gFont, [System.Drawing.PointF]::Empty, $gsf).Width
            $tw = $g.MeasureString($s.Text, $tFont, [System.Drawing.PointF]::Empty, $gsf).Width
            $x0 = [single][Math]::Max(0, ($areaW - ($gw + 4 + $tw)) / 2)
            $g.DrawString($glyph.Text, $gFont, $tb, [System.Drawing.RectangleF]::new($x0, 0, $gw + 1, $paintH), $gsf)
            $g.DrawString($s.Text, $tFont, $tb, [System.Drawing.RectangleF]::new($x0 + $gw + 4, 0, [Math]::Max(1, $areaW - $x0 - $gw - 4), $paintH), $gsf)
            $gsf.Dispose()
        } else {
            $g.DrawString($s.Text, (Get-AppPaintFont $s.Font), $tb, [System.Drawing.RectangleF]::new(0, 0, $areaW, $paintH), $sf)
        }
        $tb.Dispose(); $sf.Dispose()
    
        } finally { $g.Restore($paintState) }
    })
    return $b
}

# Ruling 32 F1: the wheel never changes a closed combo (scrolling Settings with the pointer over
# one changed the owner's Default Language). While its list is closed the notch is marked handled,
# so the native combo never sees it, and goes to the nearest ancestor that can scroll, as if the
# pointer were over that panel; with no such ancestor (the control bar) it does nothing. With the
# list open the combo keeps the notch and scrolls its list as usual. The MouseWheel event is raised
# from the combo's own window procedure, on the UI thread.
function Invoke-ComboWheel {
    param($Combo, [System.Windows.Forms.MouseEventArgs]$E)
    if ($null -eq $Combo -or $Combo.DroppedDown) { return }
    if ($E -is [System.Windows.Forms.HandledMouseEventArgs]) { $E.Handled = $true }
    $p = $Combo.Parent
    while ($null -ne $p -and -not ($p -is [System.Windows.Forms.ScrollableControl] -and $p.AutoScroll -and $p.VerticalScroll.Visible)) { $p = $p.Parent }
    if ($null -eq $p) { return }
    try {
        $at = $p.PointToClient($Combo.PointToScreen($E.Location))
        $fwd = New-Object System.Windows.Forms.HandledMouseEventArgs($E.Button, $E.Clicks, $at.X, $at.Y, $E.Delta)
        $onWheel = [System.Windows.Forms.Control].GetMethod('OnMouseWheel', [System.Reflection.BindingFlags]'NonPublic, Instance')
        [void]$onWheel.Invoke($p, [object[]]@([System.Windows.Forms.MouseEventArgs]$fwd))
    } catch { }   # the notch is already kept from the combo; a failed scroll is only a lost notch
}

# Every combo in the app is made here (Test-Layout checks it), so each one has the wheel guard.
function New-AppCombo {
    param([int]$X, [int]$Y, [int]$W)
    $c = New-Object System.Windows.Forms.ComboBox
    $c.Location = [System.Drawing.Point]::new($X, $Y)
    $c.Size = [System.Drawing.Size]::new($W, 26)
    $c.DropDownStyle = 'DropDownList'
    $c.FlatStyle = 'Flat'
    $c.Font = $FontUI
    $c.BackColor = $Theme.Inset
    $c.ForeColor = $Theme.Ink
    $c.Add_MouseWheel({ param($s, $e) Invoke-ComboWheel $s $e })
    return $c
}

function New-AppText {
    param([int]$X, [int]$Y, [int]$W, [string]$Value = '')
    # Never name a local here $t: PowerShell variable names are case-insensitive,
    # so $t and $Theme.<x> are easy to confuse and a careless rename once wrote
    # every one of these settings into the theme table instead of the control.
    $box = New-Object System.Windows.Forms.TextBox
    $box.Location = [System.Drawing.Point]::new($X, $Y)
    $box.Size = [System.Drawing.Size]::new($W, 26)
    $box.Font = $FontUI
    $box.BackColor = $Theme.Inset
    $box.ForeColor = $Theme.Ink
    $box.BorderStyle = 'FixedSingle'
    $box.Text = $Value
    return $box
}

# The Cloud key field's copy and cut keys: Ctrl+C, Ctrl+X (Shift too: the edit control copies on the
# same character), Ctrl+Insert and Shift+Delete. Ctrl+V and Shift+Insert (paste) are not.
function Test-CloudKeyCopyKey {
    param([System.Windows.Forms.Keys]$KeyData)
    $K = [System.Windows.Forms.Keys]
    $code = $KeyData -band $K::KeyCode
    $ctrl = ($KeyData -band $K::Control) -eq $K::Control
    $shift = ($KeyData -band $K::Shift) -eq $K::Shift
    $alt = ($KeyData -band $K::Alt) -eq $K::Alt
    if ($alt) { return $false }
    if ($code -eq $K::C -or $code -eq $K::X) { return $ctrl }
    if ($code -eq $K::Insert) { return ($ctrl -and -not $shift) }
    if ($code -eq $K::Delete) { return ($shift -and -not $ctrl) }
    return $false
}

# Spec 5.3: the key field is masked; paste (Ctrl+V and the menu) works. While masked, Windows'
# password edit refuses copy and cut; when shown, Switch-CloudKeyShown empties the menu and this
# KeyDown handler drops the copy keys, so the key never reaches the clipboard.
function Initialize-CloudKeyBox {
    param([System.Windows.Forms.TextBox]$Box)
    $Box.UseSystemPasswordChar = $true
    $Box.ShortcutsEnabled = $true
    $Box.Add_KeyDown({
        param($s, $e)
        if (Test-CloudKeyCopyKey $e.KeyData) { $e.SuppressKeyPress = $true; $e.Handled = $true }
    })
}

function New-AppCheck {
    param([string]$Text, [int]$X, [int]$Y, [bool]$Checked = $true)
    $k = New-Object System.Windows.Forms.CheckBox
    $k.Text = $Text
    $k.Location = [System.Drawing.Point]::new($X, $Y)
    $k.AutoSize = $true
    $k.Checked = $Checked
    $k.Font = $FontUISemi
    $k.ForeColor = $Theme.Ink
    $k.BackColor = $Theme.Surface
    $k.Cursor = [System.Windows.Forms.Cursors]::Hand
    return $k
}

# ------------------------------------------------------------------ VU meter --
# Gradient bar with segment ticks, peak-hold marker and a dB readout.
function New-VuMeter {
    param([int]$X, [int]$Y, [int]$W, [int]$H = 26)
    $m = New-Object System.Windows.Forms.PictureBox
    $m.Location = [System.Drawing.Point]::new($X, $Y)
    $m.Size = [System.Drawing.Size]::new($W, $H)
    $m.BackColor = $Theme.Surface
    $m | Add-Member -NotePropertyName Level -NotePropertyValue 0.0 -Force
    $m | Add-Member -NotePropertyName Peak -NotePropertyValue 0.0 -Force
    $m | Add-Member -NotePropertyName Hold -NotePropertyValue 0 -Force
    $m | Add-Member -NotePropertyName Muted -NotePropertyValue $false -Force
    Enable-DoubleBuffer $m
    $m.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $paintState = $g.Save()
        try {
            $paintScale = [single][Math]::Max(1.0, $script:UiScale)
            $g.PageUnit = [Drawing.GraphicsUnit]::Pixel
            $g.ScaleTransform($paintScale, $paintScale)
            $paintW = [single]($s.Width / $paintScale)
            $paintH = [single]($s.Height / $paintScale)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        $g.Clear($s.BackColor)

        $readout = 52
        $barW = $paintW - $readout
        $barH = $paintH
        if ($barW -lt 20) { return }
        $track = [System.Drawing.Rectangle]::new(0, 0, $barW - 1, $barH - 1)
        $tpath = New-RoundedPath $track 6

        $tb = New-Object System.Drawing.SolidBrush((C 241 245 249))
        $g.FillPath($tb, $tpath); $tb.Dispose()

        $lvl = [Math]::Max(0.0, [Math]::Min(1.0, $s.Level))
        if (-not $s.Muted -and $lvl -gt 0.001) {
            $fillW = [int](($barW - 2) * $lvl)
            if ($fillW -gt 0) {
                $old = $g.Clip
                $g.SetClip($tpath)
                $g.IntersectClip([System.Drawing.Rectangle]::new(1, 1, $fillW, $barH - 2))
                $grad = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                    [System.Drawing.Rectangle]::new(1, 1, [Math]::Max(1, $barW - 2), $barH - 2),
                    (C 16 185 129), (C 239 68 68), 0.0)
                $blend = New-Object System.Drawing.Drawing2D.ColorBlend 4
                $blend.Colors = @((C 16 185 129), (C 34 197 94), (C 245 158 11), (C 239 68 68))
                $blend.Positions = @(0.0, 0.6, 0.85, 1.0)
                $grad.InterpolationColors = $blend
                $g.FillRectangle($grad, 1, 1, $barW - 2, $barH - 2)
                $grad.Dispose()
                $g.Clip = $old
            }
        }
        # segment ticks
        $tickPen = New-Object System.Drawing.Pen((CA 40 255 255 255), 1)
        for ($x = 6; $x -lt $barW - 2; $x += 6) { $g.DrawLine($tickPen, $x, 1, $x, $barH - 2) }
        $tickPen.Dispose()

        if (-not $s.Muted -and $s.Peak -gt 0.02) {
            $px = [int](($barW - 2) * [Math]::Min(1.0, $s.Peak))
            if ($px -gt 1 -and $px -lt $barW - 2) {
                $pp = New-Object System.Drawing.Pen($Theme.Ink, 2)
                $g.DrawLine($pp, $px, 2, $px, $barH - 3)
                $pp.Dispose()
            }
        }
        $bp = New-Object System.Drawing.Pen($Theme.Border, 1)
        $g.DrawPath($bp, $tpath); $bp.Dispose()
        $tpath.Dispose()

        $txt = if ($s.Muted) { 'Off' }
               elseif ($lvl -le 0.0009) { '-inf' }
               else { '{0:0} dB' -f [Math]::Max(-60, 20 * [Math]::Log10($lvl)) }
        $col = if ($s.Muted) { $Theme.InkMuted } elseif ($lvl -gt 0.89) { $Theme.Danger } elseif ($lvl -gt 0.001) { $Theme.Ink } else { $Theme.InkMuted }
        $tbr = New-Object System.Drawing.SolidBrush($col)
        $sf = New-Object System.Drawing.StringFormat
        $sf.Alignment = 'Far'; $sf.LineAlignment = 'Center'
        $g.DrawString($txt, (Get-AppPaintFont $FontMeter), $tbr, [System.Drawing.RectangleF]::new($barW, 0, $readout - 2, $barH), $sf)
        $tbr.Dispose(); $sf.Dispose()
    
        } finally { $g.Restore($paintState) }
    })
    return $m
}

# Fast attack / slow release so speech reads naturally instead of flickering.
function Set-VuLevel {
    param($Meter, [double]$Value, [bool]$Muted = $false)
    if ($null -eq $Meter -or $Meter.IsDisposed) { return }
    $v = [Math]::Max(0.0, [Math]::Min(1.0, $Value))
    $Meter.Muted = $Muted
    if ($Muted) { $v = 0.0 }
    if ($v -ge $Meter.Level) { $Meter.Level = $v }
    else { $Meter.Level = $Meter.Level - (($Meter.Level - $v) * 0.35) }
    if ($v -gt $Meter.Peak) { $Meter.Peak = $v; $Meter.Hold = 14 }
    elseif ($Meter.Hold -gt 0) { $Meter.Hold = $Meter.Hold - 1 }
    else { $Meter.Peak = [Math]::Max(0.0, $Meter.Peak - 0.02) }
    $Meter.Invalidate()
}

# --------------------------------------------------------------- progress bar --
function New-ProgressBar {
    param([int]$X, [int]$Y, [int]$W, [int]$H = 10)
    $p = New-Object System.Windows.Forms.PictureBox
    $p.Location = [System.Drawing.Point]::new($X, $Y)
    $p.Size = [System.Drawing.Size]::new($W, $H)
    $p.BackColor = $Theme.Surface
    $p | Add-Member -NotePropertyName Value -NotePropertyValue 0.0 -Force
    $p | Add-Member -NotePropertyName Indeterminate -NotePropertyValue $false -Force
    $p | Add-Member -NotePropertyName Phase -NotePropertyValue 0.0 -Force
    Enable-DoubleBuffer $p
    $p.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $paintState = $g.Save()
        try {
            $paintScale = [single][Math]::Max(1.0, $script:UiScale)
            $g.PageUnit = [Drawing.GraphicsUnit]::Pixel
            $g.ScaleTransform($paintScale, $paintScale)
            $paintW = [single]($s.Width / $paintScale)
            $paintH = [single]($s.Height / $paintScale)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear($s.BackColor)
        $rect = [System.Drawing.Rectangle]::new(0, 0, $paintW - 1, $paintH - 1)
        $path = New-RoundedPath $rect ([int]($paintH / 2))
        $tb = New-Object System.Drawing.SolidBrush((C 233 238 245))
        $g.FillPath($tb, $path); $tb.Dispose()
        $old = $g.Clip
        $g.SetClip($path)
        if ($s.Indeterminate) {
            $w = [int]($paintW * 0.28)
            $x = [int](($paintW + $w) * $s.Phase) - $w
            $gr = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                [System.Drawing.Rectangle]::new($x, 0, [Math]::Max(1, $w), $paintH),
                $Theme.AccentSoft, $Theme.Accent, 0.0)
            $g.FillRectangle($gr, $x, 0, $w, $paintH); $gr.Dispose()
        } else {
            $fw = [int](($paintW) * [Math]::Max(0.0, [Math]::Min(1.0, $s.Value)))
            if ($fw -gt 0) {
                $gr = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                    [System.Drawing.Rectangle]::new(0, 0, [Math]::Max(1, $fw), $paintH),
                    $Theme.Accent, (C 96 165 250), 0.0)
                $g.FillRectangle($gr, 0, 0, $fw, $paintH); $gr.Dispose()
            }
        }
        $g.Clip = $old
        $path.Dispose()
    
        } finally { $g.Restore($paintState) }
    })
    return $p
}

# ----------------------------------------------------------------- status pill --
function New-StatusPill {
    param([int]$X, [int]$Y, [int]$W = 168, [int]$H = 28)
    $p = New-Object System.Windows.Forms.PictureBox
    $p.Location = [System.Drawing.Point]::new($X, $Y)
    $p.Size = [System.Drawing.Size]::new($W, $H)
    $p.BackColor = $Theme.Surface
    $p | Add-Member -NotePropertyName Caption -NotePropertyValue 'Idle' -Force
    $p | Add-Member -NotePropertyName Tone -NotePropertyValue 'idle' -Force
    $p | Add-Member -NotePropertyName Pulse -NotePropertyValue 0.0 -Force
    Enable-DoubleBuffer $p
    $p.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $paintState = $g.Save()
        try {
            $paintScale = [single][Math]::Max(1.0, $script:UiScale)
            $g.PageUnit = [Drawing.GraphicsUnit]::Pixel
            $g.ScaleTransform($paintScale, $paintScale)
            $paintW = [single]($s.Width / $paintScale)
            $paintH = [single]($s.Height / $paintScale)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        $g.Clear($s.BackColor)
        switch ($s.Tone) {
            'rec'   { $bg = C 254 242 242; $dot = $Theme.Danger;  $fg = C 153 27 27 }
            'error' { $bg = C 254 242 242; $dot = $Theme.Danger;  $fg = C 153 27 27 }
            'busy'  { $bg = $Theme.AmberSoft;  $dot = $Theme.Amber;   $fg = C 146 64 14 }
            'ok'    { $bg = $Theme.SuccessSoft;$dot = $Theme.Success; $fg = C 6 95 70 }
            default { $bg = C 241 245 249; $dot = C 148 163 184; $fg = $Theme.InkSoft }
        }
        $rect = [System.Drawing.Rectangle]::new(0, 0, $paintW - 1, $paintH - 1)
        $path = New-RoundedPath $rect ([int]($paintH / 2))
        $br = New-Object System.Drawing.SolidBrush($bg)
        $g.FillPath($br, $path); $br.Dispose(); $path.Dispose()
        $r = 4
        $cy = [int]($paintH / 2)
        if ($s.Tone -eq 'rec') {
            $halo = 4 + (4 * $s.Pulse)
            $hb = New-Object System.Drawing.SolidBrush((CA ([int](70 * (1 - $s.Pulse))) 220 38 38))
            $g.FillEllipse($hb, 12 - $halo, $cy - $halo, $halo * 2, $halo * 2); $hb.Dispose()
        }
        $db = New-Object System.Drawing.SolidBrush($dot)
        $g.FillEllipse($db, 12 - $r, $cy - $r, $r * 2, $r * 2); $db.Dispose()
        $tb = New-Object System.Drawing.SolidBrush($fg)
        $sf = New-Object System.Drawing.StringFormat
        $sf.LineAlignment = 'Center'
        $g.DrawString($s.Caption, (Get-AppPaintFont $FontLabel), $tb, [System.Drawing.RectangleF]::new(24, 0, $paintW - 28, $paintH), $sf)
        $tb.Dispose(); $sf.Dispose()
    
        } finally { $g.Restore($paintState) }
    })
    return $p
}

# Every caption the Live state pill shows (Get-ControlBarWidths sizes the pill for the widest).
# Ruling 19 fix round 1: one word each, so the control bar fits a 960 px window at 125% even
# with the vertical scroll bar the Finished panel brings; the long meaning is the pill tooltip.
function Get-StatePillCaptions {
    return @('Idle', 'Recording', 'Loading', 'Stopped', 'Finalizing', 'Complete', 'Failed', 'Cancelled')
}

function Get-StatePillTip {
    param([string]$Caption)
    switch ($Caption) {
        'Recording'  { return 'Recording the Meeting' }
        'Loading'    { return 'Loading the Speech Model' }
        'Stopped'    { return 'Capture Stopped: Finish the Recording' }
        'Finalizing' { return 'Making the Final Transcript' }
        'Complete'   { return 'Final Transcript Ready' }
        'Failed'     { return 'Final Transcript Failed' }
        'Cancelled'  { return 'Final Transcript Cancelled' }
    }
    return ''
}

# $Tip replaces the Live state pill's default tooltip (Get-StatePillTip), e.g. with the progress.
function Set-Pill {
    param($Pill, [string]$Caption, [ValidateSet('idle', 'rec', 'busy', 'ok', 'error')][string]$Tone = 'idle', [string]$Tip = '')
    if ($null -eq $Pill -or $Pill.IsDisposed) { return }
    $Pill.Caption = $Caption; $Pill.Tone = $Tone; $Pill.Invalidate()
    if ($null -ne $tipControlBar -and [object]::ReferenceEquals($Pill, $pillLive)) {
        $t = if ($Tip) { $Tip } else { Get-StatePillTip $Caption }
        if ($tipControlBar.GetToolTip($Pill) -cne $t) { $tipControlBar.SetToolTip($Pill, $t) }
    }
}

# Logical (96-DPI) width of text as a paint handler draws it: GDI+ with the pixel paint font.
$script:measureGraphics = $null
function Get-PaintTextWidth {
    param([string]$Text, [System.Drawing.Font]$Font)
    if ($null -eq $script:measureGraphics) {
        $script:measureBitmap = New-Object System.Drawing.Bitmap(1, 1)
        $script:measureGraphics = [System.Drawing.Graphics]::FromImage($script:measureBitmap)
        $script:measureGraphics.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    }
    $sf = New-Object System.Drawing.StringFormat
    $sf.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
    try { return [double]$script:measureGraphics.MeasureString($Text, (Get-AppPaintFont $Font), [System.Drawing.PointF]::Empty, $sf).Width }
    finally { $sf.Dispose() }
}

# The control bar's source summary as runs of @{ Text; Font; Off }: the MDL2 mic (E720) and
# speaker (E767) glyphs with 'Mic' and 'Speakers'; Compact keeps the glyphs only. Plain text when
# the icon font is missing. Off marks the runs of a source turned off in Settings > Audio (the
# paint greys and strikes them); the text, and so the width, is the same either way.
function Get-SourceSummaryRuns {
    param([bool]$Compact, [bool]$MicOn = $true, [bool]$SysOn = $true)
    $dot = [string][char]0xB7
    $sep = @{ Text = $dot; Font = $FontUI; Off = $false }
    if ($null -eq $FontIcon) {
        $spkWord = if ($Compact) { 'Spk' } else { 'Speakers' }
        return ,@(@{ Text = 'Mic'; Font = $FontUI; Off = -not $MicOn }, $sep, @{ Text = $spkWord; Font = $FontUI; Off = -not $SysOn })
    }
    $mic = @{ Text = [string][char]0xE720; Font = $FontIcon; Off = -not $MicOn }
    $spk = @{ Text = [string][char]0xE767; Font = $FontIcon; Off = -not $SysOn }
    if ($Compact) { return ,@($mic, $sep, $spk) }
    return ,@($mic, @{ Text = 'Mic'; Font = $FontUI; Off = -not $MicOn }, $sep, $spk, @{ Text = 'Speakers'; Font = $FontUI; Off = -not $SysOn })
}

# Which sources Record will capture: @{ Mic; Sys } from the Settings > Audio check boxes (on
# before they exist).
function Get-SourceStates {
    return @{
        Mic = ($null -eq $chkMic -or [bool]$chkMic.Checked)
        Sys = ($null -eq $chkSys -or [bool]$chkSys.Checked)
    }
}

# The source summary's accessible text and tooltip, and a repaint of it and the level dots.
# Runs when Settings > Audio turns a source on or off.
function Update-SourceSummary {
    if ($null -eq $lblSources -or $lblSources.IsDisposed) { return }
    $on = Get-SourceStates
    $dot = [string][char]0xB7
    $mic = if ($on.Mic) { 'Mic' } else { 'Mic Off' }
    $spk = if ($on.Sys) { 'Speakers' } else { 'Speakers Off' }
    $text = $mic + ' ' + $dot + ' ' + $spk
    if ($lblSources.Text -cne $text) { $lblSources.Text = $text }
    if ($null -ne $tipControlBar) {
        $tip = 'Records: ' + $(if ($on.Mic -and $on.Sys) { 'Mic and Speakers' } elseif ($on.Mic) { 'Mic Only (Speakers Off)' } elseif ($on.Sys) { 'Speakers Only (Mic Off)' } else { 'Nothing (Mic and Speakers Off)' }) + '. Change in Settings > Audio.'
        if ($tipControlBar.GetToolTip($lblSources) -cne $tip) { $tipControlBar.SetToolTip($lblSources, $tip) }
    }
    $lblSources.Invalidate()
    if ($null -ne $picLevels -and -not $picLevels.IsDisposed) { $picLevels.Invalidate() }
}

# Physical width of the source summary as its paint draws it (runs 3 px apart), plus a little room.
function Get-SourceSummaryWidth {
    param([bool]$Compact)
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $runs = Get-SourceSummaryRuns $Compact
    $w = 0.0
    foreach ($run in $runs) { $w += (Get-PaintTextWidth $run.Text $run.Font) + 3 }
    return [int][Math]::Ceiling(($w + 2) * $s)
}

# ==============================================================================
#  TOOL / MODEL DISCOVERY
# ==============================================================================

# Windows CreateProcess quoting. UseShellExecute is false so no shell is
# involved; the previous version stripped characters like & and | from the
# user's vocabulary, which corrupted legitimate text without adding safety.
function ConvertTo-CmdArg {
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $slashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { $slashes++; continue }
        if ($ch -eq '"') { [void]$sb.Append('\' * ($slashes * 2 + 1)); [void]$sb.Append('"'); $slashes = 0; continue }
        if ($slashes -gt 0) { [void]$sb.Append('\' * $slashes); $slashes = 0 }
        [void]$sb.Append($ch)
    }
    if ($slashes -gt 0) { [void]$sb.Append('\' * ($slashes * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Get-ModelCatalog {
    $models = @()
    try {
        $files = Get-ChildItem -LiteralPath $WhisperDir -Filter 'ggml-*.bin' -File -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -notmatch 'silero|vad' }
        foreach ($f in $files) {
            $base = $f.BaseName -replace '^ggml-', ''
            $isEn = $base -match '\.en$'
            $size = switch -Regex ($base) {
                '^tiny'   { 0 } '^base' { 1 } '^small' { 2 } '^medium' { 3 } '^large' { 4 } default { 5 }
            }
            $pretty = ($base -replace '\.en$', '')
            $pretty = $pretty.Substring(0, 1).ToUpper() + $pretty.Substring(1)
            $label = if ($isEn) { "$pretty (English Only)" } else { "$pretty (Multilingual)" }
            $mb = [Math]::Round($f.Length / 1MB)
            $models += [pscustomobject]@{
                File = $f.Name; Path = $f.FullName; IsEnglishOnly = $isEn
                Rank = $size; Display = "$label  -  $mb MB"
            }
        }
    } catch { }
    return @($models | Sort-Object Rank, File)
}

function Resolve-Ffmpeg {
    $candidates = @()
    $cmd = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    $candidates += (Join-Path $WhisperDir 'ffmpeg.exe')
    $candidates += "$env:LOCALAPPDATA\Microsoft\WinGet\Links\ffmpeg.exe"
    $candidates += "$env:ProgramFiles\ffmpeg\bin\ffmpeg.exe"
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    try {
        $pkg = Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Recurse -Filter 'ffmpeg.exe' -ErrorAction SilentlyContinue |
               Select-Object -First 1
        if ($pkg) { return $pkg.FullName }
    } catch { }
    return $null
}

$script:FfmpegPath = Resolve-Ffmpeg
$script:ModelCatalog = @(Get-ModelCatalog)

# Starts a child through the C# runner. Nothing here attaches a PowerShell
# scriptblock to a Process event - see the ProcRunner docs for why that is fatal.
function Start-Child {
    param([string]$FilePath, [string]$Arguments, [switch]$Redirect)
    $runner = New-Object AudioEngine.ProcRunner
    if (-not $runner.Start($FilePath, $Arguments, $WhisperDir, [bool]$Redirect)) {
        throw "Could not start $([System.IO.Path]::GetFileName($FilePath)): $($runner.Error)"
    }
    [void]$script:childProcs.Add($runner)
    return $runner
}


# ==============================================================================
#  SHELL
# ==============================================================================
$M      = 24
$FormW  = 1060
$FormH  = 1020
$CardW  = $FormW - ($M * 2) - 16
$HeadH  = 64    # live v2 5.4: one-row header (brand, tabs, Connect AI agent, Settings)
$TabH   = 0     # the tab strip is the right part of the header
$TopY   = $HeadH + $TabH
$CtrlH  = 64    # Live control bar (Record, timer, pills, sources, language)
$ActH   = 66    # Live action bar (Copy for AI, Copy audio, Snapshot)
$FeedTopY = 38  # the transcript's top inside $cardFeed, under the stream info caption
$LiveMinW = 616; $LiveMinH = 360   # Live canvas minimum; the control bar may need more width
$FileMinH = 858                    # File tab canvas minimum height (v1's)

$form = New-Object System.Windows.Forms.Form
$form.SuspendLayout()
$form.Text = 'AI Transcriber Studio'
$brandIcon = Join-Path $WhisperDir 'AITranscriber.exe'
if (Test-Path -LiteralPath $brandIcon) {
    [void][Reflection.Assembly]::LoadFrom($brandIcon)
    [AITranscriberInstaller.DesktopIdentity]::Apply()
    $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($brandIcon)
}
$form.ClientSize = [System.Drawing.Size]::new($FormW, $FormH)
$form.MinimumSize = [System.Drawing.Size]::new(640, 480)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $Theme.Page
$form.Font = $FontUI
$form.AutoScaleDimensions = [System.Drawing.SizeF]::new(96, 96)
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$form.KeyPreview = $true
Enable-DoubleBuffer $form

# ------------------------------------------------------------------- header --
$header = New-Object System.Windows.Forms.Panel
$header.Location = [System.Drawing.Point]::new(0, 0)
$header.Size = [System.Drawing.Size]::new($FormW, $HeadH)
$header.Anchor = 'Top,Left,Right'
$header.BackColor = $Theme.Navy
Enable-DoubleBuffer $header
$header.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
        $paintState = $g.Save()
        try {
            $paintScale = [single][Math]::Max(1.0, $script:UiScale)
            $g.PageUnit = [Drawing.GraphicsUnit]::Pixel
            $g.ScaleTransform($paintScale, $paintScale)
            $paintW = [single]($s.Width / $paintScale)
            $paintH = [single]($s.Height / $paintScale)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    # The brand part fades into plain navy where the tab strip (also navy) begins.
    $g.Clear($Theme.Navy)
    $stripX = if ($null -ne $tabStrip -and $tabStrip.Parent -eq $s) { [single]($tabStrip.Left / $paintScale) } else { $paintW }
    $gr = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
        [System.Drawing.RectangleF]::new(0, 0, [Math]::Max(1, $stripX), [Math]::Max(1, $paintH)),
        (C 30 41 66), $Theme.Navy, 0.0)
    $g.FillRectangle($gr, 0, 0, $stripX, $paintH); $gr.Dispose()

    # mark
    $mr = [System.Drawing.Rectangle]::new(26, 13, 38, 38)
    $mp = New-RoundedPath $mr 11
    $mg = New-Object System.Drawing.Drawing2D.LinearGradientBrush($mr, (C 59 130 246), (C 37 99 235), 45.0)
    $g.FillPath($mg, $mp); $mg.Dispose(); $mp.Dispose()
    # waveform glyph
    $pen = New-Object System.Drawing.Pen($Theme.Surface, 2)
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'
    $bars = @(8, 15, 20, 12, 6)
    for ($i = 0; $i -lt $bars.Count; $i++) {
        $x = 34 + ($i * 5)
        $h = $bars[$i]
        $g.DrawLine($pen, $x, 32 - ($h / 2), $x, 32 + ($h / 2))
    }
    $pen.Dispose()

    $tb = New-Object System.Drawing.SolidBrush($Theme.Surface)
    $g.DrawString('AI Transcriber Studio', (Get-AppPaintFont $FontBrand), $tb, 76, 8)
    $tb.Dispose()
    $sb = New-Object System.Drawing.SolidBrush((C 138 152 176))
    $g.DrawString('Live Capture and Transcription', (Get-AppPaintFont $FontBrandSub), $sb, 79, 36)
    $sb.Dispose()
    $lp = New-Object System.Drawing.Pen((C 38 50 76), 1)
    $g.DrawLine($lp, 0, $paintH - 1, $paintW, $paintH - 1)
    $lp.Dispose()

        } finally { $g.Restore($paintState) }
    })
$form.Controls.Add($header)

# --------------------------------------------------------------- tab strip --
# The navy right part of the one-row header (Update-HeaderLayout places it and its buttons).
$tabStrip = New-Object System.Windows.Forms.Panel
$tabStrip.Location = [System.Drawing.Point]::new(320, 0)
$tabStrip.Size = [System.Drawing.Size]::new($FormW - 320, $HeadH)
$tabStrip.Anchor = 'Top,Left,Right'
$tabStrip.BackColor = $Theme.Navy
$header.Controls.Add($tabStrip)

$btnTabLive = New-AppButton -Text 'Live Recorder' -X 0 -Y 15 -W 130 -H 34 -Kind 'Primary' -Radius 9
$btnTabFile = New-AppButton -Text 'File Transcriber' -X 138 -Y 15 -W 140 -H 34 -Kind 'Ghost' -Radius 9
$tabStrip.Controls.AddRange(@($btnTabLive, $btnTabFile))
# Spec 5.4: Settings (gear, MDL2 E713) opens $pnlSettings (Download / Manage Models is in its Models section).
$btnSettings = New-AppButton -Text 'Settings' -X ($FormW - 320 - $M - 112) -Y 15 -W 112 -H 34 -Kind 'Subtle' -Radius 9 -Icon ([string][char]0xE713)
$tabStrip.Controls.Add($btnSettings)
$btnConnectAgent = New-AppButton -Text 'Connect AI Agent' -X ($FormW - 320 - $M - 112 - 8 - 150) -Y 15 -W 150 -H 34 -Kind 'Subtle' -Radius 9
$tabStrip.Controls.Add($btnConnectAgent)
# Spec 5.5 chip: "Finished meetings (N)", hidden while there are none (Update-DoneList).
# Its menu lists the finished meetings; picking one shows it in the Finished panel.
$btnDoneList = New-AppButton -Text '' -X 294 -Y 15 -W 200 -H 34 -Kind 'Subtle' -Radius 9
$btnDoneList.Visible = $false
$tabStrip.Controls.Add($btnDoneList)
$mnuDoneList = New-Object System.Windows.Forms.ContextMenuStrip
$script:doneListOn = $false

# ------------------------------------------------------------------ panels --
$ContentH = $FormH - $TopY - $M
$contentViewport = New-Object System.Windows.Forms.Panel
$contentViewport.Location = [Drawing.Point]::new(0, $TopY)
$contentViewport.Size = [Drawing.Size]::new($FormW, $FormH - $TopY)
$contentViewport.Anchor = 'Top,Left,Right,Bottom'
$contentViewport.AutoScroll = $true
$contentViewport.BackColor = $Theme.Page
$form.Controls.Add($contentViewport)
$pnlLive = New-Object System.Windows.Forms.Panel
$pnlLive.Location = [System.Drawing.Point]::new($M, 0)
$pnlLive.Size = [System.Drawing.Size]::new($FormW - ($M * 2), $ContentH)
$pnlLive.Anchor = 'Top,Left'
$pnlLive.BackColor = $Theme.Page
$contentViewport.Controls.Add($pnlLive)

$pnlFile = New-Object System.Windows.Forms.Panel
$pnlFile.Location = [System.Drawing.Point]::new($M, 0)
$pnlFile.Size = [System.Drawing.Size]::new($FormW - ($M * 2), $ContentH)
$pnlFile.Anchor = 'Top,Left'
$pnlFile.BackColor = $Theme.Page
$pnlFile.Visible = $false
$contentViewport.Controls.Add($pnlFile)
$script:activeTab = 'live'   # set by Show-Tab; the viewport's scroll extent follows the shown tab

# ==============================================================================
#  TAB 1 - LIVE RECORDER
# ==============================================================================
# Live v2 5.4 "Focus": the control bar on top, the transcript card filling the rest and the
# action bar at the bottom. Update-LiveLayout places them (called from Update-AppLayout).
# -------------------------------------------------------------- control bar --
$pnlControl = New-Object System.Windows.Forms.Panel
$pnlControl.Location = [System.Drawing.Point]::new(0, 0)
$pnlControl.Size = [System.Drawing.Size]::new($CardW, $CtrlH)
$pnlControl.Anchor = 'Top,Left,Right'
$pnlControl.BackColor = $Theme.Page
$pnlLive.Controls.Add($pnlControl)

# Record is red and round; it paints a dot (Record) or a square (any other text) before its
# unchanged .Text. Ruling 19: the faces are one word (Record / Stop / Finish) so the control bar
# fits a narrow window; the long meaning is the tooltip (Get-RecordTip).
$btnRecord = New-AppButton -Text 'Record' -X 0 -Y 10 -W 104 -H 44 -Kind 'Danger' -Font $FontBtn -Radius 14
$btnRecord.StateGlyph = $true
$pnlControl.Controls.Add($btnRecord)

$lblDuration = New-Object System.Windows.Forms.Label
$lblDuration.Location = [System.Drawing.Point]::new(242, 14)
$lblDuration.Size = [System.Drawing.Size]::new(112, 36)
$lblDuration.TextAlign = 'MiddleLeft'
$lblDuration.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 18)
$lblDuration.ForeColor = $Theme.Ink
$lblDuration.BackColor = $Theme.Page
$lblDuration.Text = '00:00:00'
$pnlControl.Controls.Add($lblDuration)

$pillLive = New-StatusPill -X 366 -Y 18 -W 150 -H 28
$pillLive.BackColor = $Theme.Page
$pnlControl.Controls.Add($pillLive)

# Spec 5.2 lag pill ("Live 1.8 s"), shown only while recording. $pillLive stays the state pill.
$pillLag = New-StatusPill -X 524 -Y 18 -W 120 -H 28
$pillLag.BackColor = $Theme.Page
$pillLag.Caption = ''
$pillLag.Visible = $false
$pnlControl.Controls.Add($pillLag)

# Source summary "Mic . Speakers" with the MDL2 mic (E720) and speaker (E767) glyphs, drawn by
# its own paint from Get-SourceSummaryRuns; Compact (glyphs only) when the bar is narrow. A source
# turned off in Settings > Audio is greyed and struck through (Update-SourceSummary).
$lblSources = New-Object System.Windows.Forms.Label
$lblSources.AutoSize = $false
$lblSources.Text = 'Mic ' + [char]0xB7 + ' Speakers'
$lblSources.Location = [System.Drawing.Point]::new(700, 20)
$lblSources.Size = [System.Drawing.Size]::new(130, 24)
$lblSources.Font = $FontUI
$lblSources.ForeColor = $Theme.InkSoft
$lblSources.BackColor = $Theme.Page
$lblSources | Add-Member -NotePropertyName Compact -NotePropertyValue $false -Force
Enable-DoubleBuffer $lblSources
$lblSources.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $paintState = $g.Save()
    try {
        $paintScale = [single][Math]::Max(1.0, $script:UiScale)
        $g.PageUnit = [Drawing.GraphicsUnit]::Pixel
        $g.ScaleTransform($paintScale, $paintScale)
        $paintH = [single]($s.Height / $paintScale)
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
        $g.Clear($s.BackColor)
        $sf = New-Object System.Drawing.StringFormat
        $sf.LineAlignment = 'Center'; $sf.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        $br = New-Object System.Drawing.SolidBrush($s.ForeColor)
        $offBr = New-Object System.Drawing.SolidBrush($Theme.InkMuted)
        $offPen = New-Object System.Drawing.Pen($Theme.InkMuted, [single]1.2)
        $on = Get-SourceStates
        $runs = Get-SourceSummaryRuns $s.Compact $on.Mic $on.Sys   # one array (the function returns it whole)
        $x = [single]0
        for ($ri = 0; $ri -lt $runs.Count; $ri++) {
            $run = $runs[$ri]
            $f = Get-AppPaintFont $run.Font
            $w = $g.MeasureString($run.Text, $f, [System.Drawing.PointF]::Empty, $sf).Width
            $g.DrawString($run.Text, $f, $(if ($run.Off) { $offBr } else { $br }), [System.Drawing.RectangleF]::new($x, 0, $w + 1, $paintH), $sf)
            if ($run.Off) {
                # Struck through, joined to the next run of the same source.
                $x2 = $x + $w
                if ($ri + 1 -lt $runs.Count -and $runs[$ri + 1].Off) { $x2 += 3 }
                $g.DrawLine($offPen, $x + 1, [single]($paintH / 2), [single]($x2 - 1), [single]($paintH / 2))
            }
            $x += $w + 3
        }
        $br.Dispose(); $offBr.Dispose(); $offPen.Dispose(); $sf.Dispose()
    } finally { $g.Restore($paintState) }
})
$pnlControl.Controls.Add($lblSources)

# Two live level dots, mic then speakers (the order of $lblSources). $vuTimer feeds them the
# values it gives $vuMic/$vuSys through Update-LevelDots; Tag holds @(sys, mic).
$picLevels = New-Object System.Windows.Forms.PictureBox
$picLevels.Location = [System.Drawing.Point]::new(836, 20)
$picLevels.Size = [System.Drawing.Size]::new(28, 24)
$picLevels.BackColor = $Theme.Page
$picLevels.Tag = @(0.0, 0.0)
Enable-DoubleBuffer $picLevels
$picLevels.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $paintState = $g.Save()
    try {
        $paintScale = [single][Math]::Max(1.0, $script:UiScale)
        $g.PageUnit = [Drawing.GraphicsUnit]::Pixel
        $g.ScaleTransform($paintScale, $paintScale)
        $paintH = [single]($s.Height / $paintScale)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear($s.BackColor)
        $lv = @(0.0, 0.0)
        $t = @($s.Tag)
        if ($t.Count -ge 2) { $lv = @([double]$t[0], [double]$t[1]) }
        $vals = @($lv[1], $lv[0])
        $src = Get-SourceStates
        $srcOn = @($src.Mic, $src.Sys)
        $cy = $paintH / 2
        for ($i = 0; $i -lt 2; $i++) {
            $v = [Math]::Max(0.0, [Math]::Min(1.0, $vals[$i]))
            $cx = 7 + ($i * 13)
            if (-not $srcOn[$i]) {
                # A source turned off: an empty ring, not the grey dot of a quiet source.
                $rp = New-Object System.Drawing.Pen((C 203 213 225), [single]1.2)
                $g.DrawEllipse($rp, [single]($cx - 3.5), [single]($cy - 3.5), [single]7, [single]7); $rp.Dispose()
                continue
            }
            if ($v -gt 0.01) {
                $k = [Math]::Min(1.0, [Math]::Sqrt($v) * 1.6)
                $halo = 4 + (3 * $k)
                $hb = New-Object System.Drawing.SolidBrush((CA ([int](40 + (60 * $k))) 5 150 105))
                $g.FillEllipse($hb, [single]($cx - $halo), [single]($cy - $halo), [single]($halo * 2), [single]($halo * 2)); $hb.Dispose()
                $db = New-Object System.Drawing.SolidBrush($Theme.Success)
            } else { $db = New-Object System.Drawing.SolidBrush((C 203 213 225)) }
            $g.FillEllipse($db, [single]($cx - 4), [single]($cy - 4), [single]8, [single]8); $db.Dispose()
        }
    } finally { $g.Restore($paintState) }
})
$pnlControl.Controls.Add($picLevels)

function Update-LevelDots {
    param([double]$Sys, [double]$Mic)
    if ($null -eq $picLevels -or $picLevels.IsDisposed) { return }
    $picLevels.Tag = @($Sys, $Mic)
    $picLevels.Invalidate()
}

# Live v2 5.3 quick language selector; Settings > Language and vocabulary holds the default
# ($cmbDefaultLang, kept on the same code by Sync-LanguageCombos).
$cmbLang = New-AppCombo -X 870 -Y 19 -W 104
$script:LangCodes = @('taglish', 'tl', 'en', 'auto')   # same order as the items
# live v2 5.3: a saved v1 code outside the four quick choices is appended as a fifth item at startup
$script:LangExtraNames = @{es='Spanish';ja='Japanese';zh='Chinese';ko='Korean'}
[void]$cmbLang.Items.AddRange(@('Taglish', 'Tagalog', 'English', 'Auto'))
$cmbLang.SelectedIndex = 0
$pnlControl.Controls.Add($cmbLang)

# Small capture icons: camera (MDL2 E722) while Snapshots is on, screen (E7F4) while the screen
# recording is on (Update-CaptureIcons follows the two Settings checkboxes).
$lblCaptureIcons = New-Object System.Windows.Forms.Label
$lblCaptureIcons.AutoSize = $false
$lblCaptureIcons.Location = [System.Drawing.Point]::new(940, 20)
$lblCaptureIcons.Size = [System.Drawing.Size]::new(48, 24)
$lblCaptureIcons.TextAlign = 'MiddleRight'
$lblCaptureIcons.Font = if ($null -ne $FontIcon) { $FontIcon } else { $FontBrandSub }
$lblCaptureIcons.ForeColor = $Theme.InkSoft
$lblCaptureIcons.BackColor = $Theme.Page
$lblCaptureIcons.Text = ''
$pnlControl.Controls.Add($lblCaptureIcons)
$tipControlBar = New-Object System.Windows.Forms.ToolTip

# The Record button's tooltip for each face (Ruling 19); it follows every .Text change.
function Get-RecordTip {
    param([string]$Text)
    switch ($Text) {
        'Record' { return 'Start Recording' }
        'Stop'   { return 'Stop and Build the Final Transcript' }
        'Finish' { return 'Capture Stopped: Finish the Recording' }
    }
    return $Text
}
$btnRecord.Add_TextChanged({ param($s, $e) try { $tipControlBar.SetToolTip($s, (Get-RecordTip ([string]$s.Text))) } catch { } })
$tipControlBar.SetToolTip($btnRecord, (Get-RecordTip ([string]$btnRecord.Text)))

function Get-CaptureIconParts {
    param([bool]$Snap, [bool]$Screen)
    $parts = @()
    if ($Snap) { $parts += $(if ($null -ne $FontIcon) { [string][char]0xE722 } else { 'Snapshots' }) }
    if ($Screen) { $parts += $(if ($null -ne $FontIcon) { [string][char]0xE7F4 } else { 'Screen' }) }
    return ,$parts
}

# Physical width the icons need with both on (the bar keeps it, so nothing moves when they change).
function Get-CaptureIconsWidth {
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $text = (Get-CaptureIconParts $true $true) -join ' '
    return [int]([System.Windows.Forms.TextRenderer]::MeasureText($text, $lblCaptureIcons.Font).Width + [Math]::Round(4 * $s))
}

function Update-CaptureIcons {
    if ($null -eq $lblCaptureIcons) { return }
    $snap = ($null -ne $chkSnap -and $chkSnap.Checked)
    $screen = ($null -ne $chkScreenRec -and $chkScreenRec.Checked)
    $lblCaptureIcons.Text = (Get-CaptureIconParts $snap $screen) -join ' '
    $tips = @()
    if ($snap) { $tips += 'Snapshots On' }
    if ($screen) { $tips += 'Screen Recording On' }
    $tipControlBar.SetToolTip($lblCaptureIcons, ($tips -join ', '))
}

# --------------------------------------------------------------- banner area --
# Spec 5.4 banner area under the control bar: two independent rows, both hidden until needed.
# Update-FeedLayout stacks the visible rows and moves the transcript card down by their height.
# Row 1, the spec 5.2 warning. Lag mode: text, one optional action button and x. Offer mode
# (Task 14) adds the second button ($btnBannerAlt). A button with no text is hidden.
$BannerW = $CardW
$pnlBanner = New-Object System.Windows.Forms.Panel
$pnlBanner.Location = [System.Drawing.Point]::new(0, $CtrlH)
$pnlBanner.Size = [System.Drawing.Size]::new($BannerW, 40)
$pnlBanner.Anchor = 'Top,Left,Right'
$pnlBanner.BackColor = $Theme.AmberSoft
$pnlBanner.Visible = $false
$pnlLive.Controls.Add($pnlBanner)
$lblBanner = New-Object System.Windows.Forms.Label
$lblBanner.Location = [System.Drawing.Point]::new(12, 0)
$lblBanner.Size = [System.Drawing.Size]::new($BannerW - 340, 40)
$lblBanner.Anchor = 'Top,Left,Right'
$lblBanner.TextAlign = 'MiddleLeft'
$lblBanner.UseMnemonic = $false
$lblBanner.Font = $FontUI
$lblBanner.ForeColor = C 146 64 14
$lblBanner.BackColor = $Theme.AmberSoft
$pnlBanner.Controls.Add($lblBanner)
$btnBannerAlt = New-AppButton -Text '' -X ($BannerW - 320) -Y 6 -W 80 -H 28 -Kind 'Subtle'
$btnBannerAlt.Anchor = 'Top,Right'
$btnBannerAlt.Visible = $false
$pnlBanner.Controls.Add($btnBannerAlt)
$btnBannerAction = New-AppButton -Text '' -X ($BannerW - 232) -Y 6 -W 184 -H 28 -Kind 'Subtle'
$btnBannerAction.Anchor = 'Top,Right'
$btnBannerAction.Visible = $false
$pnlBanner.Controls.Add($btnBannerAction)
$btnBannerClose = New-AppButton -Text ([string][char]0xD7) -X ($BannerW - 40) -Y 6 -W 28 -H 28 -Kind 'Ghost'
$btnBannerClose.Anchor = 'Top,Right'
$pnlBanner.Controls.Add($btnBannerClose)
$script:feedBannerOn = $false

# Row 2, the note row: one line for short notes (copies, snapshots, screen recording), written only
# by Show-Toast and hidden by Hide-Toast after 2.5 s. A note never touches the warning row above it.
# Ruling 28: neither row cuts its text; a long text wraps and the row grows (Update-FeedLayout).
$lblToast = New-Object System.Windows.Forms.Label
$lblToast.Location = [System.Drawing.Point]::new(0, $CtrlH)
$lblToast.Size = [System.Drawing.Size]::new($BannerW, 32)
$lblToast.Anchor = 'Top,Left,Right'
$lblToast.AutoSize = $false
$lblToast.UseMnemonic = $false
$lblToast.TextAlign = 'MiddleLeft'
$lblToast.Font = $FontUI
$lblToast.ForeColor = $Theme.Ink
$lblToast.BackColor = $Theme.Surface
$lblToast.Visible = $false
$pnlLive.Controls.Add($lblToast)
$script:toastOn = $false
# A new text that needs another number of lines lays the rows out again (a same-height text does not).
$lblBanner.Add_TextChanged({ param($s, $e) try { if ($script:feedBannerOn -and $pnlBanner.Height -ne (Get-BannerRowHeight $s.Width)) { Update-FeedLayout } } catch { } })
$lblToast.Add_TextChanged({ param($s, $e) try { if ($script:toastOn -and $s.Height -ne (Get-NoteRowHeight $s.Width)) { Update-FeedLayout } } catch { } })

# ---------------------------------------------------------------- transcript --
$cardFeed = New-Card -X 0 -Y $CtrlH -W $CardW -H ($ContentH - $CtrlH - $ActH) -Title ''
$cardFeed.Anchor = 'Top,Left,Right,Bottom'
$pnlLive.Controls.Add($cardFeed)

# One-line muted caption at the top of the transcript card (stream info, or 'Audio kept.' and the
# failure). Set-FitText cuts a caption too long for the line at a word, with the whole text as its tooltip.
$lblStreamInfo = New-Object System.Windows.Forms.Label
$lblStreamInfo.Location = [System.Drawing.Point]::new(20, 12)
$lblStreamInfo.Size = [System.Drawing.Size]::new($CardW - 45, 20)
$lblStreamInfo.Anchor = 'Top,Left,Right'
$lblStreamInfo.Font = $FontBrandSub
$lblStreamInfo.UseMnemonic = $false
$lblStreamInfo.TextAlign = 'MiddleLeft'
$lblStreamInfo.ForeColor = $Theme.InkMuted
$lblStreamInfo.BackColor = $Theme.Surface
$cardFeed.Controls.Add($lblStreamInfo)

# A RichTextBox so the ongoing (partial) line can be drawn in gray. Read-only
# RichTextBoxes ignore SelectedText edits, so Add-Line and the feed timer lift
# ReadOnly for the instant they remove text.
$txtLiveFeed = New-Object System.Windows.Forms.RichTextBox
$txtLiveFeed.Location = [System.Drawing.Point]::new(20, $FeedTopY)
$txtLiveFeed.Size = [System.Drawing.Size]::new($CardW - 45, $ContentH - $CtrlH - $ActH - $FeedTopY - 20)
$txtLiveFeed.Anchor = 'Top,Left,Right,Bottom'
$txtLiveFeed.Multiline = $true
$txtLiveFeed.ScrollBars = 'Vertical'
$txtLiveFeed.DetectUrls = $false
$txtLiveFeed.ReadOnly = $true
$txtLiveFeed.BackColor = $Theme.Inset
$txtLiveFeed.ForeColor = $Theme.Ink
$txtLiveFeed.Font = $FontMono
$txtLiveFeed.BorderStyle = 'FixedSingle'
$cardFeed.Controls.Add($txtLiveFeed)

# Spec 5.4 / 5.6 C: floats over the transcript. "New lines" shows when lines arrive while the view
# is scrolled up (a click goes to the end). The selection bar sits next to the selected lines and
# offers Copy audio and Copy text; the right-click menu offers the same. Update-NewLinesPlace and
# Update-FeedSelection place them at run time.
$btnNewLines = New-AppButton -Text ([string][char]0x2193 + ' New Lines') -X 0 -Y 0 -W 120 -H 28 -Kind 'Primary'
$btnNewLines.Visible = $false
$cardFeed.Controls.Add($btnNewLines)
$btnNewLines.BringToFront()
$pnlSelBar = New-Object System.Windows.Forms.Panel
$pnlSelBar.BackColor = $Theme.Border
$pnlSelBar.Size = [System.Drawing.Size]::new(314, 30)
$pnlSelBar.Visible = $false
$btnSelAudio = New-AppButton -Text 'Copy Audio of Selection (1 Line)' -X 1 -Y 1 -W 220 -H 28 -Kind 'Primary'
$btnSelText = New-AppButton -Text 'Copy Text' -X 222 -Y 1 -W 91 -H 28 -Kind 'Subtle'
$pnlSelBar.Controls.AddRange(@($btnSelAudio, $btnSelText))
$cardFeed.Controls.Add($pnlSelBar)
$pnlSelBar.BringToFront()
$mnuFeed = New-Object System.Windows.Forms.ContextMenuStrip
$mnuFeedAudio = New-Object System.Windows.Forms.ToolStripMenuItem('Copy Audio of Selection')
$mnuFeedText = New-Object System.Windows.Forms.ToolStripMenuItem('Copy Text')
[void]$mnuFeed.Items.Add($mnuFeedAudio)
[void]$mnuFeed.Items.Add($mnuFeedText)
$txtLiveFeed.ContextMenuStrip = $mnuFeed

# "New lines" sits at the transcript's lower right, left of its scroll bar.
function Update-NewLinesPlace {
    if ($null -eq $btnNewLines -or $null -eq $txtLiveFeed) { return }
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $h = [int][Math]::Round(28 * $s)
    $w = [System.Windows.Forms.TextRenderer]::MeasureText($btnNewLines.Text, $btnNewLines.Font).Width + [int][Math]::Round(28 * $s)
    $pad = [int][Math]::Round(10 * $s)
    $x = $txtLiveFeed.Right - [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth - $pad - $w
    $y = $txtLiveFeed.Bottom - $pad - $h
    $btnNewLines.Bounds = [System.Drawing.Rectangle]::new([Math]::Max($txtLiveFeed.Left, $x), [Math]::Max($txtLiveFeed.Top, $y), $w, $h)
}

# Spec 5.5 "Finished" panel above the transcript, hidden until a Stop (or the chip) shows an
# entry. One panel serves every entry: Show-DoneEntry fills it, Update-FeedLayout lays it out
# under the stream info (rows from Update-DoneLayout) and shrinks the transcript.
$pnlDone = New-Object System.Windows.Forms.Panel
$pnlDone.Location = [System.Drawing.Point]::new(20, $FeedTopY)
$pnlDone.Size = [System.Drawing.Size]::new($CardW - 45, 170)
$pnlDone.Anchor = 'Top,Left,Right'
$pnlDone.BackColor = $Theme.SuccessSoft
$pnlDone.Visible = $false
$cardFeed.Controls.Add($pnlDone)
$lblDoneTitle = New-Object System.Windows.Forms.Label   # Ruling 28: never cut; Get-DoneMinWidth keeps room for the widest
$lblDoneTitle.UseMnemonic = $false
$lblDoneTitle.TextAlign = 'MiddleLeft'
$lblDoneTitle.Font = $FontTitle
$lblDoneTitle.ForeColor = C 4 120 87
$lblDoneTitle.BackColor = $Theme.SuccessSoft
$lblDoneCost = New-Object System.Windows.Forms.Label   # Task 25 fills it; shown only when cloud was used
$lblDoneCost.UseMnemonic = $false
$lblDoneCost.TextAlign = 'MiddleRight'
$lblDoneCost.Font = $FontUI
$lblDoneCost.ForeColor = $Theme.InkSoft
$lblDoneCost.BackColor = $Theme.SuccessSoft
$lblDoneCost.Visible = $false
$lblDoneProgress = New-Object System.Windows.Forms.Label   # wraps (a folder or a message can be long); never cut
$lblDoneProgress.UseMnemonic = $false
$lblDoneProgress.TextAlign = 'MiddleLeft'
$lblDoneProgress.Font = $FontUI
$lblDoneProgress.ForeColor = $Theme.InkSoft
$lblDoneProgress.BackColor = $Theme.SuccessSoft
$lblDoneNameCap = New-Object System.Windows.Forms.Label
$lblDoneNameCap.Text = 'Name:'
$lblDoneFolderCap = New-Object System.Windows.Forms.Label
$lblDoneFolderCap.Text = 'Save To:'
foreach ($cap in @($lblDoneNameCap, $lblDoneFolderCap)) {
    $cap.TextAlign = 'MiddleLeft'; $cap.Font = $FontUISemi; $cap.ForeColor = $Theme.Ink; $cap.BackColor = $Theme.SuccessSoft
}
$txtDoneName = New-AppText -X 0 -Y 0 -W 260
$txtDoneFolder = New-AppText -X 0 -Y 0 -W 300
$txtDoneFolder.ReadOnly = $true
$btnDoneBrowse = New-AppButton -Text 'Change' -X 0 -Y 0 -W 90 -H 28 -Kind 'Subtle'
$lblDoneFiles = New-Object System.Windows.Forms.Label   # wraps between items (Format-DoneFilesText); never cut
$lblDoneFiles.UseMnemonic = $false
$lblDoneFiles.TextAlign = 'MiddleLeft'
$lblDoneFiles.Font = $FontBrandSub
$lblDoneFiles.ForeColor = $Theme.InkSoft
$lblDoneFiles.BackColor = $Theme.SuccessSoft
$btnDoneSave = New-AppButton -Text 'Save Here' -X 0 -Y 0 -W 120 -H 32 -Kind 'Primary'
$btnDoneOpen = New-AppButton -Text 'Open Folder' -X 0 -Y 0 -W 150 -H 32 -Kind 'Subtle'
$btnDoneNew = New-AppButton -Text 'New Recording' -X 0 -Y 0 -W 150 -H 32 -Kind 'Ghost'
$pnlDone.Controls.AddRange(@($lblDoneTitle, $lblDoneCost, $lblDoneProgress, $lblDoneNameCap, $txtDoneName, $lblDoneFolderCap,
                             $txtDoneFolder, $btnDoneBrowse, $lblDoneFiles, $btnDoneSave, $btnDoneOpen, $btnDoneNew))
$script:donePanelOn = $false
$script:feedGrowH = 0   # how much Update-FeedLayout grew the Live canvas so the transcript keeps its minimum under the panel

# The widest title row texts (Ruling 28: the title and the cost are never cut): an hour-long
# meeting's title and a cost of up to $99.99.
function Get-DoneTitleRowWidths {
    $title = [System.Windows.Forms.TextRenderer]::MeasureText(([string][char]0x2713 + ' Recording Finished ' + [char]0xB7 + ' 99:59:59'), $lblDoneTitle.Font).Width
    $cost = [System.Windows.Forms.TextRenderer]::MeasureText('Cloud: ~$99.99 (Estimate)', $lblDoneCost.Font).Width
    return @{ Title = [int]$title + 4; Cost = [int]$cost + 4 }
}

# The narrowest Finished panel whose name and folder row keeps the name field at 200 and the folder
# field at 160 (Update-DoneLayout's row 3), and whose title row holds the widest title and cost;
# Get-LiveMinWidth keeps the Live canvas wide enough.
function Get-DoneMinWidth {
    param([double]$Scale)
    $s = $Scale
    $tr = Get-DoneTitleRowWidths
    $titleRow = [int]([Math]::Round(12 * $s) + $tr.Title + [Math]::Round(8 * $s) + $tr.Cost + [Math]::Round(16 * $s))
    $nameCapW = [System.Windows.Forms.TextRenderer]::MeasureText($lblDoneNameCap.Text, $lblDoneNameCap.Font).Width + [int][Math]::Round(4 * $s)
    $folderCapW = [System.Windows.Forms.TextRenderer]::MeasureText($lblDoneFolderCap.Text, $lblDoneFolderCap.Font).Width + [int][Math]::Round(4 * $s)
    $browseW = [Math]::Max([int][Math]::Round(80 * $s), [System.Windows.Forms.TextRenderer]::MeasureText($btnDoneBrowse.Text, $btnDoneBrowse.Font).Width + [int][Math]::Round(24 * $s))
    $fieldRow = [int]([Math]::Round(12 * $s) + $nameCapW + [Math]::Round(4 * $s) + [Math]::Round(200 * $s) + [Math]::Round(16 * $s) +
                 $folderCapW + [Math]::Round(4 * $s) + [Math]::Round(160 * $s) + [Math]::Round(8 * $s) + $browseW + [Math]::Round(16 * $s))
    return [int][Math]::Max($titleRow, $fieldRow)
}

# Lays out the Finished panel's rows for a panel $Width wide at scale $Scale and returns its height.
# Row 1 title (+ the cost on the right), row 2 progress, row 3 name and folder, row 4 the files,
# row 5 the buttons. 12 px left and 16 px right padding.
function Update-DoneLayout {
    param([int]$Width, [double]$Scale)
    $s = $Scale
    $padL = [int][Math]::Round(12 * $s); $padR = [int][Math]::Round(16 * $s); $gap = [int][Math]::Round(8 * $s)
    $inner = [Math]::Max(1, $Width - $padL - $padR)
    $y = [int][Math]::Round(10 * $s)
    $costW = (Get-DoneTitleRowWidths).Cost
    $titleH = [Math]::Max([int][Math]::Round(24 * $s), $lblDoneTitle.Font.Height + 4)
    $lblDoneTitle.Bounds = [System.Drawing.Rectangle]::new($padL, $y, [Math]::Max(1, $inner - $costW - $gap), $titleH)
    $lblDoneCost.Bounds = [System.Drawing.Rectangle]::new($Width - $padR - $costW, $y, $costW, $titleH)
    $y += $titleH + [int][Math]::Round(2 * $s)
    # The progress line wraps (a folder path or a message can be long) and the panel grows by its lines.
    $lineH = [Math]::Max([Math]::Max([int][Math]::Round(20 * $s), $lblDoneProgress.Font.Height + 4), (Get-WrapTextHeight $lblDoneProgress.Text $lblDoneProgress.Font $inner) + 4)
    $lblDoneProgress.Bounds = [System.Drawing.Rectangle]::new($padL, $y, $inner, $lineH)
    $y += $lineH + $gap
    $rowH = [Math]::Max([Math]::Max([int][Math]::Round(28 * $s), $txtDoneName.Height), $txtDoneFolder.Height)
    $boxY = $y + [int][Math]::Floor(($rowH - $txtDoneName.Height) / 2)
    $x = $padL
    $capW = [System.Windows.Forms.TextRenderer]::MeasureText($lblDoneNameCap.Text, $lblDoneNameCap.Font).Width + [int][Math]::Round(4 * $s)
    $lblDoneNameCap.Bounds = [System.Drawing.Rectangle]::new($x, $y, $capW, $rowH)
    $x += $capW + [int][Math]::Round(4 * $s)
    # The name field is 260 px, narrower (down to 200) when the folder field would get less than 160
    # (Ruling 19 lets the Live canvas shrink to the control bar's ~675 logical px).
    $folderCapW = [System.Windows.Forms.TextRenderer]::MeasureText($lblDoneFolderCap.Text, $lblDoneFolderCap.Font).Width + [int][Math]::Round(4 * $s)
    $browseW = [Math]::Max([int][Math]::Round(80 * $s), [System.Windows.Forms.TextRenderer]::MeasureText($btnDoneBrowse.Text, $btnDoneBrowse.Font).Width + [int][Math]::Round(24 * $s))
    $spare = $Width - $padR - $browseW - $gap - $x - [int][Math]::Round(16 * $s) - $folderCapW - [int][Math]::Round(4 * $s) - [int][Math]::Round(160 * $s)
    $nameW = [int][Math]::Max([Math]::Round(200 * $s), [Math]::Min([Math]::Round(260 * $s), $spare))
    $txtDoneName.Bounds = [System.Drawing.Rectangle]::new($x, $boxY, $nameW, $txtDoneName.Height)
    $x += $nameW + [int][Math]::Round(16 * $s)
    $capW = $folderCapW
    $lblDoneFolderCap.Bounds = [System.Drawing.Rectangle]::new($x, $y, $capW, $rowH)
    $x += $capW + [int][Math]::Round(4 * $s)
    $folderW = [Math]::Max(1, $Width - $padR - $browseW - $gap - $x)
    $txtDoneFolder.Bounds = [System.Drawing.Rectangle]::new($x, $boxY, $folderW, $txtDoneFolder.Height)
    $btnDoneBrowse.Bounds = [System.Drawing.Rectangle]::new($x + $folderW + $gap, $y, $browseW, $rowH)
    $y += $rowH + $gap
    # The file list wraps between items (spec 5.4: nothing cut) and the panel grows by its lines.
    $filesNeed = [System.Windows.Forms.TextRenderer]::MeasureText($lblDoneFiles.Text, $lblDoneFiles.Font,
        [System.Drawing.Size]::new($inner, [int]::MaxValue), [System.Windows.Forms.TextFormatFlags]'WordBreak, TextBoxControl, NoPrefix').Height
    $filesH = [Math]::Max([Math]::Max([int][Math]::Round(20 * $s), $lblDoneFiles.Font.Height + 4), $filesNeed + 4)
    $lblDoneFiles.Bounds = [System.Drawing.Rectangle]::new($padL, $y, $inner, $filesH)
    $y += $filesH + $gap
    $btnH = [int][Math]::Round(32 * $s)
    $x = $padL
    foreach ($b in @($btnDoneSave, $btnDoneOpen, $btnDoneNew)) {
        $tw = [System.Windows.Forms.TextRenderer]::MeasureText($b.Text, $b.Font).Width
        if ($b -eq $btnDoneNew) {   # its text is Hide while a recording runs; the width fits both
            $tw = [Math]::Max([System.Windows.Forms.TextRenderer]::MeasureText('New Recording', $b.Font).Width,
                              [System.Windows.Forms.TextRenderer]::MeasureText('Hide', $b.Font).Width)
        }
        $w = [Math]::Max([int][Math]::Round(120 * $s), $tw + [int][Math]::Round(32 * $s))
        $b.Bounds = [System.Drawing.Rectangle]::new($x, $y, $w, $btnH)
        $x += $w + $gap
    }
    $y += $btnH + [int][Math]::Round(10 * $s)
    return [int]$y
}

# The Finished panel's file list: the items joined by ' . ' (a middle dot), the prefix glued to the
# first item, and the spaces inside an item no-break spaces, so the label wraps only between items.
function Format-DoneFilesText {
    param([string]$Prefix, [string[]]$Items)
    $nb = [string][char]0xA0
    $parts = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt @($Items).Count; $i++) {
        $t = if ($i -eq 0) { $Prefix + $Items[$i] } else { [string]$Items[$i] }
        [void]$parts.Add($t.Replace(' ', $nb))
    }
    return (@($parts) -join (' ' + [char]0xB7 + ' '))
}

# Undoes what Update-FeedLayout did: the transcript's top goes back to its plain place, then the
# card's top goes back under the control bar (bottoms kept, so the anchors never clamp them), then
# the canvas loses the extra height.
function Reset-FeedGrowth {
    if ($null -eq $txtLiveFeed) { return }
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $top = [int][Math]::Round($FeedTopY * $s)
    if ($txtLiveFeed.Top -ne $top) {
        $b = $txtLiveFeed.Bottom
        $txtLiveFeed.Bounds = [System.Drawing.Rectangle]::new($txtLiveFeed.Left, $top, $txtLiveFeed.Width, [Math]::Max(1, $b - $top))
    }
    if ($null -ne $cardFeed -and $null -ne $pnlControl -and $cardFeed.Top -ne $pnlControl.Bottom) {
        $b = $cardFeed.Bottom
        $cardFeed.Bounds = [System.Drawing.Rectangle]::new($cardFeed.Left, $pnlControl.Bottom, $cardFeed.Width, [Math]::Max(1, $b - $pnlControl.Bottom))
    }
    $grow = [int]$script:feedGrowH
    $script:feedGrowH = 0
    if ($grow -gt 0 -and $null -ne $pnlLive) { $pnlLive.Height = [Math]::Max(1, $pnlLive.Height - $grow) }
}

# Places the banner area, the Finished panel and the transcript (called from Update-AppLayout and
# whenever a banner row or the panel shows or hides). In the Live canvas the warning row and the
# note row stack under the control bar and the transcript card moves down by their height; in the
# card the panel stacks above the transcript, which keeps its bottom edge. The transcript keeps at
# least 160 px (120 px under the panel): the Live canvas grows (the anchors move the bottom row
# down) and the viewport scrolls.
# Height of a wrapped label text at $Width px (Ruling 28: the banner rows wrap instead of cutting).
function Get-WrapTextHeight {
    param([string]$Text, [System.Drawing.Font]$Font, [int]$Width)
    if ([string]::IsNullOrEmpty($Text) -or $null -eq $Font) { return 0 }
    $flags = [System.Windows.Forms.TextFormatFlags]'WordBreak, TextBoxControl, NoPrefix'
    return [int][System.Windows.Forms.TextRenderer]::MeasureText($Text, $Font, [System.Drawing.Size]::new([Math]::Max(1, $Width), [int]::MaxValue), $flags).Height
}

# The warning row's height for its text in a label $TextWidth px wide: 40 logical px, or the
# wrapped text with 6 px above and below.
function Get-BannerRowHeight {
    param([int]$TextWidth)
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $need = (Get-WrapTextHeight $lblBanner.Text $lblBanner.Font $TextWidth) + [int][Math]::Round(12 * $s)
    return [int][Math]::Max([Math]::Round(40 * $s), $need)
}

# The note row's height for its text in a row $RowWidth px wide (12 px padding at each side):
# one line, or the wrapped text with 4 px above and below.
function Get-NoteRowHeight {
    param([int]$RowWidth)
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $one = [Math]::Max([int][Math]::Round(32 * $s), $lblToast.Font.Height + [int][Math]::Round(8 * $s))
    $need = (Get-WrapTextHeight $lblToast.Text $lblToast.Font ($RowWidth - [int][Math]::Round(24 * $s))) + [int][Math]::Round(8 * $s)
    return [int][Math]::Max($one, $need)
}

function Update-FeedLayout {
    if ($null -eq $pnlBanner -or $null -eq $txtLiveFeed -or $null -eq $cardFeed -or $null -eq $pnlControl) { return }
    Reset-FeedGrowth
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $stackGap = [int][Math]::Round(8 * $s)
    # The warning row's buttons sit at its right; its text gets the rest and wraps.
    $pad = [int][Math]::Round(8 * $s)
    $bh = [int][Math]::Round(28 * $s)
    $left = [int][Math]::Round(12 * $s)
    $bx = $cardFeed.Width - $pad - $bh - $pad
    $btnW = @{}
    foreach ($b in @($btnBannerAction, $btnBannerAlt)) {
        if (-not $b.Text) { continue }
        $btnW[$b] = [Math]::Max([int][Math]::Round(72 * $s), [System.Windows.Forms.TextRenderer]::MeasureText($b.Text, $b.Font).Width + [int][Math]::Round(24 * $s))
        $bx -= $btnW[$b] + $pad
    }
    $textW = [Math]::Max(1, $bx - $left)
    $bannerH = Get-BannerRowHeight $textW
    $toastH = Get-NoteRowHeight $cardFeed.Width
    $y = $pnlControl.Bottom
    $pnlBanner.Bounds = [System.Drawing.Rectangle]::new($cardFeed.Left, $y, $cardFeed.Width, $bannerH)
    if ($script:feedBannerOn) { $y += $bannerH + $stackGap }
    $lblToast.Bounds = [System.Drawing.Rectangle]::new($cardFeed.Left, $y, $cardFeed.Width, $toastH)
    $lblToast.Padding = [System.Windows.Forms.Padding]::new([int][Math]::Round(12 * $s), 0, [int][Math]::Round(12 * $s), 0)
    if ($script:toastOn) { $y += $toastH + $stackGap }
    $areaH = $y - $pnlControl.Bottom
    $top = [int][Math]::Round($FeedTopY * $s)
    $minH = [int][Math]::Round(160 * $s)
    if ($null -ne $pnlDone -and $script:donePanelOn) {
        $doneH = Update-DoneLayout -Width $txtLiveFeed.Width -Scale $s
        $pnlDone.Bounds = [System.Drawing.Rectangle]::new($txtLiveFeed.Left, $top, $txtLiveFeed.Width, $doneH)
        $top += $doneH + $stackGap
        $minH = [int][Math]::Round(120 * $s)
    }
    # The card loses $areaH at its top and the transcript's bottom follows it up; grow the canvas
    # first (the card and the transcript get taller), so no shrink ever clamps them.
    $need = $areaH + $top + $minH - $txtLiveFeed.Bottom
    if ($need -gt 0 -and $null -ne $pnlLive) {
        $pnlLive.Height += $need
        $script:feedGrowH = $need
    }
    if ($areaH -gt 0) {
        $b = $cardFeed.Bottom
        $cardFeed.Bounds = [System.Drawing.Rectangle]::new($cardFeed.Left, $y, $cardFeed.Width, [Math]::Max(1, $b - $y))
    }
    $bottom = $txtLiveFeed.Bottom   # the anchors moved it with the canvas and the card
    $txtLiveFeed.Bounds = [System.Drawing.Rectangle]::new($txtLiveFeed.Left, $top, $txtLiveFeed.Width, [Math]::Max(1, $bottom - $top))
    Update-ViewportExtent   # a grown Live canvas stays reachable
    $by = [int][Math]::Floor(($bannerH - $bh) / 2)
    $x = $pnlBanner.ClientSize.Width - $pad
    $btnBannerClose.Bounds = [System.Drawing.Rectangle]::new($x - $bh, $by, $bh, $bh)
    $x = $btnBannerClose.Left - $pad
    foreach ($b in @($btnBannerAction, $btnBannerAlt)) {
        $b.Visible = [bool]$b.Text
        if (-not $b.Text) { continue }
        $w = $btnW[$b]
        $b.Bounds = [System.Drawing.Rectangle]::new($x - $w, $by, $w, $bh)
        $x = $b.Left - $pad
    }
    $lblBanner.Bounds = [System.Drawing.Rectangle]::new($left, 0, [Math]::Max(1, $x - $left), $bannerH)
    Update-NewLinesPlace
}

function Set-FeedBanner {
    param([bool]$Visible)
    $script:feedBannerOn = $Visible
    $pnlBanner.Visible = $Visible
    Update-FeedLayout
}

# Shows or hides the Finished panel. Visible reads false while the form is hidden, so the layout
# follows $script:donePanelOn, as the banner follows $script:feedBannerOn.
function Set-DonePanel {
    param([bool]$Visible)
    $script:donePanelOn = $Visible
    $pnlDone.Visible = $Visible
    Update-FeedLayout
}

# --------------------------------------------------------------- action bar --
# Copy for AI and Copy audio (both split buttons, each at least 220 wide), then Snapshot.
$pnlActions = New-Object System.Windows.Forms.Panel
$pnlActions.Location = [System.Drawing.Point]::new(0, $ContentH - $ActH)
$pnlActions.Size = [System.Drawing.Size]::new($CardW, $ActH)
$pnlActions.Anchor = 'Left,Right,Bottom'
$pnlActions.BackColor = $Theme.Page
$pnlLive.Controls.Add($pnlActions)

$copyMin = 5
try { if ($script:Settings['CopyMinutes'] -is [int]) { $copyMin = [int]$script:Settings['CopyMinutes'] } } catch { }
$copyBtnText = if ($copyMin -le 0) { 'Copy for AI (Whole Meeting)' } else { 'Copy for AI ({0} min)' -f $copyMin }
$btnCopyAi = New-AppButton -Text $copyBtnText -X 0 -Y 10 -W 240 -H 46 -Kind 'Primary' -Radius 10
$btnCopyAi.SplitArrow = $true
$pnlActions.Controls.Add($btnCopyAi)

# Spec 5.6 A: a split button. Its face shows the remembered choice ('Copy audio (5 min)'); that
# text comes from Get-CopyAudioButtonText after STATE, so the shell starts with 'Copy audio'.
$btnCopyAudio = New-AppButton -Text 'Copy Audio' -X 248 -Y 10 -W 240 -H 46 -Kind 'Subtle' -Radius 10
$btnCopyAudio.SplitArrow = $true
$pnlActions.Controls.Add($btnCopyAudio)
$mnuCopyAudio = New-CopyAudioMenu
$btnCopyAudio.ContextMenuStrip = $mnuCopyAudio

# Enabled while a live session is recording. The camera is the MDL2 glyph (E722), not an emoji.
$btnSnapshot = New-AppButton -Text 'Snapshot' -X 496 -Y 10 -W 140 -H 46 -Kind 'Subtle' -Radius 10 -Icon ([string][char]0xE722)
$btnSnapshot.Enabled = $false
$pnlActions.Controls.Add($btnSnapshot)

$mnuCopyAi = New-Object System.Windows.Forms.ContextMenuStrip
foreach ($opt in @(@('Whole Meeting', 0), @('Last 5 min', 5), @('Last 15 min', 15))) {
    $mi = New-Object System.Windows.Forms.ToolStripMenuItem($opt[0])
    $mi.Tag = [int]$opt[1]
    [void]$mnuCopyAi.Items.Add($mi)
}
$btnCopyAi.ContextMenuStrip = $mnuCopyAi

# ------------------------------------------------------------- live layout --
# The widest lag pill captions (Get-LagPillText's format): a local lag of up to 999.9 s, and a Cloud
# lag of up to 99.9 s with a running cost of up to $9.99 (spec 5.3; Segoe UI digits share one width).
# Ruling 19: the Cloud caption has no engine word (the pill tooltip names it), so the pill stays narrow.
function Get-LagPillSizingCaptions {
    $dot = ' ' + [char]0xB7 + ' '
    return @(('Live' + $dot + '999.9 s'), ('99.9 s' + $dot + '~$9.99'))
}

# Physical widths of the control bar items at scale $Scale. Text is measured at the real font
# size. Ruling 19: the minimums are the 96 DPI text widths, so the whole bar needs about 660 logical
# px and a 960 px window at 125% holds the Live canvas without a sideways scroll, also with the
# vertical scroll bar the Finished panel brings (Test-Layout projects the real 120 DPI width).
function Get-ControlBarWidths {
    param([double]$Scale)
    $s = $Scale
    $w = @{}
    $rec = 0
    foreach ($t in @('Record', 'Stop', 'Finish')) { $rec = [Math]::Max($rec, (Get-AppButtonContentWidth $btnRecord $t)) }
    $w.Record = [int][Math]::Max([Math]::Round(94 * $s), $rec + [Math]::Round(16 * $s))
    $w.Duration = [int]([System.Windows.Forms.TextRenderer]::MeasureText('00:00:00', $lblDuration.Font).Width + [Math]::Round(2 * $s))
    # Both pills paint their caption with GDI+ from 24 logical px to 4 px before the right end (28 px
    # of chrome); GDI+ can be wider than TextRenderer, so the wider of the two counts, plus 2 px.
    $cap = 0
    foreach ($t in (Get-StatePillCaptions)) {
        $cap = [Math]::Max($cap, [System.Windows.Forms.TextRenderer]::MeasureText($t, $FontLabel).Width)
        $cap = [Math]::Max($cap, [int][Math]::Ceiling((Get-PaintTextWidth $t $FontLabel) * $s))
    }
    $w.Pill = [int][Math]::Max([Math]::Round(99 * $s), $cap + [Math]::Round(30 * $s))
    # The lag pill is sized for its widest caption either engine can show, so it never clips and the
    # bar never shifts when Cloud starts or falls back.
    $lag = 0
    foreach ($t in (Get-LagPillSizingCaptions)) {
        $lag = [Math]::Max($lag, [System.Windows.Forms.TextRenderer]::MeasureText($t, $FontLabel).Width)
        $lag = [Math]::Max($lag, [int][Math]::Ceiling((Get-PaintTextWidth $t $FontLabel) * $s))
    }
    $w.Lag = [int][Math]::Max([Math]::Round(110 * $s), $lag + [Math]::Round(30 * $s))
    $w.SourcesFull = Get-SourceSummaryWidth $false
    $w.SourcesCompact = Get-SourceSummaryWidth $true
    $w.Levels = [int][Math]::Round(28 * $s)
    $lang = 0
    foreach ($t in @(@($cmbLang.Items) + @($script:LangExtraNames.Values))) { $lang = [Math]::Max($lang, [System.Windows.Forms.TextRenderer]::MeasureText([string]$t, $cmbLang.Font).Width) }
    # Ruling 22: a DropDownList draws its text in the item area, the width less the drop button
    # (SM_CXVSCROLL, already at the process DPI) and about 3 px of edge on each side; 1 px spare.
    # Test-Layout measures the real item area (GetComboBoxInfo).
    $w.Lang = [int][Math]::Max([Math]::Round(74 * $s), $lang + [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth + [Math]::Round(7 * $s))
    $w.Icons = Get-CaptureIconsWidth
    $w.GapL = [int][Math]::Round(8 * $s)
    $w.GapS = [int][Math]::Round(5 * $s)
    $w.Pad = [int][Math]::Round(5 * $s)   # the card shadow at the right
    return $w
}

# The narrowest control bar that holds every item (the source summary compact).
function Get-ControlBarMinWidth {
    $w = Get-ControlBarWidths ([Math]::Max(1.0, [double]$script:UiScale))
    return [int]($w.Record + $w.Duration + $w.Pill + $w.Lag + $w.SourcesCompact + $w.Levels + $w.Lang + $w.Icons + (3 * $w.GapL) + (4 * $w.GapS) + $w.Pad)
}

# Left to right: Record, timer, state pill, lag pill; on the right: sources, level dots, quick
# language, capture icons. The source summary drops its words when the full one would not fit.
function Update-ControlBarLayout {
    if ($null -eq $pnlControl) { return }
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $w = Get-ControlBarWidths $s
    $h = $pnlControl.ClientSize.Height
    $rh = [int][Math]::Round(44 * $s)
    $btnRecord.Bounds = [System.Drawing.Rectangle]::new(0, [int][Math]::Floor(($h - $rh) / 2), $w.Record, $rh)
    $x = $btnRecord.Right + $w.GapL
    $dh = [int][Math]::Min($h, [Math]::Max([Math]::Round(36 * $s), $lblDuration.Font.Height + 2))
    $lblDuration.Bounds = [System.Drawing.Rectangle]::new($x, [int][Math]::Floor(($h - $dh) / 2), $w.Duration, $dh)
    $x = $lblDuration.Right + $w.GapL
    $ph = [int][Math]::Round(28 * $s)
    $py = [int][Math]::Floor(($h - $ph) / 2)
    $pillLive.Bounds = [System.Drawing.Rectangle]::new($x, $py, $w.Pill, $ph)
    $pillLag.Bounds = [System.Drawing.Rectangle]::new($pillLive.Right + $w.GapS, $py, $w.Lag, $ph)
    $leftEnd = $pillLag.Right + $w.GapL
    $ih = [int][Math]::Round(24 * $s)
    $iy = [int][Math]::Floor(($h - $ih) / 2)
    $right = $pnlControl.ClientSize.Width - $w.Pad
    $lblCaptureIcons.Bounds = [System.Drawing.Rectangle]::new($right - $w.Icons, $iy, $w.Icons, $ih)
    $right = $lblCaptureIcons.Left - $w.GapS
    $cmbLang.Bounds = [System.Drawing.Rectangle]::new($right - $w.Lang, [int][Math]::Floor(($h - $cmbLang.Height) / 2), $w.Lang, $cmbLang.Height)
    $right = $cmbLang.Left - $w.GapS
    $picLevels.Bounds = [System.Drawing.Rectangle]::new($right - $w.Levels, $iy, $w.Levels, $ih)
    $right = $picLevels.Left - $w.GapS
    $compact = ($right - $w.SourcesFull -lt $leftEnd)
    $sw = if ($compact) { $w.SourcesCompact } else { $w.SourcesFull }
    $lblSources.Compact = $compact
    $lblSources.Bounds = [System.Drawing.Rectangle]::new($right - $sw, $iy, $sw, $ih)
    $lblSources.Invalidate()
}

# Physical widths of the action bar buttons: each split button fits its face and its arrow zone.
function Get-ActionBarWidths {
    param([double]$Scale)
    $s = $Scale
    $zone = [int][Math]::Round(28 * $s)
    $w = @{}
    $w.CopyAi = [int][Math]::Max([Math]::Round(220 * $s), (Get-AppButtonContentWidth $btnCopyAi) + $zone + [Math]::Round(16 * $s))
    # Sized for the longest face, so a quick-menu pick never needs a relayout.
    $face = 0
    foreach ($t in @([string]$btnCopyAudio.Text, 'Copy Audio (Whole Meeting)', 'Copy Audio (30 min)')) { $face = [Math]::Max($face, (Get-AppButtonContentWidth $btnCopyAudio $t)) }
    $w.CopyAudio = [int][Math]::Max([Math]::Round(220 * $s), $face + $zone + [Math]::Round(16 * $s))
    $w.Snapshot = [int][Math]::Max([Math]::Round(130 * $s), (Get-AppButtonContentWidth $btnSnapshot) + [Math]::Round(32 * $s))
    $w.Gap = [int][Math]::Round(8 * $s)
    $w.Pad = [int][Math]::Round(5 * $s)
    return $w
}

function Update-ActionBarLayout {
    if ($null -eq $pnlActions) { return }
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $w = Get-ActionBarWidths $s
    $bh = [int][Math]::Round(46 * $s)
    $by = [int][Math]::Round(10 * $s)
    $btnCopyAi.Bounds = [System.Drawing.Rectangle]::new(0, $by, $w.CopyAi, $bh)
    $btnCopyAudio.Bounds = [System.Drawing.Rectangle]::new($btnCopyAi.Right + $w.Gap, $by, $w.CopyAudio, $bh)
    $btnSnapshot.Bounds = [System.Drawing.Rectangle]::new($btnCopyAudio.Right + $w.Gap, $by, $w.Snapshot, $bh)
}

# The Live canvas is at least 616 x 360 logical, and wide enough for the control bar, the action
# bar and the Finished panel in the transcript card (20 + 25 px around it); the cards keep v1's
# 16 px right gap. Below that the viewport scrolls.
function Get-LiveMinWidth {
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $a = Get-ActionBarWidths $s
    $actions = $a.CopyAi + $a.CopyAudio + $a.Snapshot + (2 * $a.Gap) + $a.Pad
    $done = (Get-DoneMinWidth $s) + [Math]::Round(45 * $s)
    $need = [Math]::Max([Math]::Max((Get-ControlBarMinWidth), $actions), $done) + [Math]::Round(16 * $s)
    return [int][Math]::Max([Math]::Round($LiveMinW * $s), $need)
}

# Places the control bar, the transcript card (filling the rest) and the action bar in the Live
# canvas, then their contents; the transcript gets its plain place (Update-FeedLayout moves it
# under a banner or the Finished panel).
function Update-LiveLayout {
    if ($null -eq $pnlControl -or $null -eq $pnlActions -or $null -eq $cardFeed) { return }
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $cw = [Math]::Max(1, $pnlLive.ClientSize.Width - [int][Math]::Round(16 * $s))
    $ch = $pnlLive.ClientSize.Height
    $ctrl = [int][Math]::Round($CtrlH * $s)
    $act = [int][Math]::Round($ActH * $s)
    $pnlControl.Bounds = [System.Drawing.Rectangle]::new(0, 0, $cw, $ctrl)
    $pnlActions.Bounds = [System.Drawing.Rectangle]::new(0, [Math]::Max($ctrl, $ch - $act), $cw, $act)
    $cardFeed.Bounds = [System.Drawing.Rectangle]::new(0, $ctrl, $cw, [Math]::Max(1, $pnlActions.Top - $ctrl))
    $pad = [int][Math]::Round(20 * $s)
    $inner = [Math]::Max(1, $cardFeed.ClientSize.Width - [int][Math]::Round(45 * $s))
    $lblStreamInfo.Bounds = [System.Drawing.Rectangle]::new($pad, [int][Math]::Round(12 * $s), $inner, [int][Math]::Round(20 * $s))
    $top = [int][Math]::Round($FeedTopY * $s)
    $txtLiveFeed.Bounds = [System.Drawing.Rectangle]::new($pad, $top, $inner, [Math]::Max(1, $cardFeed.ClientSize.Height - $top - $pad))
    Update-ControlBarLayout
    Update-ActionBarLayout
}

# The viewport scrolls over the shown tab's canvas plus the side and lower margins.
function Update-ViewportExtent {
    if ($null -eq $contentViewport -or $null -eq $pnlLive -or $null -eq $pnlFile) { return }
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $margin = [int][Math]::Round($M * $s)
    $body = if ($script:activeTab -eq 'file') { $pnlFile } else { $pnlLive }
    $want = [System.Drawing.Size]::new($body.Width + 2 * $margin, $body.Height + $margin)
    if ($contentViewport.AutoScrollMinSize -ne $want) { $contentViewport.AutoScrollMinSize = $want }
}

# ==============================================================================
#  TAB 2 - FILE TRANSCRIBER
# ==============================================================================
$cardFileSrc = New-Card -X 0 -Y 0 -W $CardW -H 190 -Title 'Source'
$cardFileSrc.Anchor = 'Top,Left,Right'
$pnlFile.Controls.Add($cardFileSrc)

$cardFileSrc.Controls.Add((New-FieldLabel 'Audio or Video File  -  You Can Also Drag a File onto This Window' 20 58))
$txtInput = New-AppText -X 20 -Y 76 -W ($CardW - 195)
$txtInput.Anchor = 'Top,Left,Right'
$cardFileSrc.Controls.Add($txtInput)
$btnInput = New-AppButton -Text 'Browse' -X ($CardW - 165) -Y 75 -W 140 -H 28 -Kind 'Subtle'
$btnInput.Anchor = 'Top,Right'
$cardFileSrc.Controls.Add($btnInput)

$cardFileSrc.Controls.Add((New-FieldLabel 'Destination Folder' 20 118))
$txtOutput = New-AppText -X 20 -Y 136 -W ($CardW - 195)
$txtOutput.Anchor = 'Top,Left,Right'
$cardFileSrc.Controls.Add($txtOutput)
$btnOutput = New-AppButton -Text 'Choose Folder' -X ($CardW - 165) -Y 135 -W 140 -H 28 -Kind 'Subtle'
$btnOutput.Anchor = 'Top,Right'
$cardFileSrc.Controls.Add($btnOutput)

$cardFileAi = New-Card -X 0 -Y 202 -W $CardW -H 170 -Title 'Recognition'
$cardFileAi.Anchor = 'Top,Left,Right'
$pnlFile.Controls.Add($cardFileAi)

$half = [int](($CardW - 57) / 2)
$cardFileAi.Controls.Add((New-FieldLabel 'Model' 20 58))
$cmbModel = New-AppCombo -X 20 -Y 76 -W $half
$cardFileAi.Controls.Add($cmbModel)

$cardFileAi.Controls.Add((New-FieldLabel 'Language' (20 + $half + 12) 58))
$cmbFileLang = New-AppCombo -X (20 + $half + 12) -Y 76 -W $half
[void]$cmbFileLang.Items.AddRange(@('Auto Detect', 'English', 'Filipino / Tagalog', 'Spanish', 'Japanese', 'Chinese', 'Korean'))
$cmbFileLang.SelectedIndex = 0
$cardFileAi.Controls.Add($cmbFileLang)

$cardFileAi.Controls.Add((New-FieldLabel 'Vocabulary - Names, Jargon, Acronyms (Comma Separated)' 20 112))
$txtContext = New-AppText -X 20 -Y 130 -W ($CardW - 45) -Value ([string]$script:Settings.FileVocabulary)
$txtContext.Anchor = 'Top,Left,Right'
$cardFileAi.Controls.Add($txtContext)

$cardFileRun = New-Card -X 0 -Y 384 -W $CardW -H ($ContentH - 384) -Title ''
$cardFileRun.Anchor = 'Top,Left,Right,Bottom'
$pnlFile.Controls.Add($cardFileRun)

$pillFile = New-StatusPill -X 20 -Y 18 -W 180 -H 28
$cardFileRun.Controls.Add($pillFile)

$lblProgress = New-Object System.Windows.Forms.Label
$lblProgress.Location = [System.Drawing.Point]::new($CardW - 305, 22)
$lblProgress.Size = [System.Drawing.Size]::new(280, 20)
$lblProgress.Anchor = 'Top,Right'
$lblProgress.TextAlign = 'MiddleRight'
$lblProgress.Font = $FontUISemi
$lblProgress.ForeColor = $Theme.InkSoft
$lblProgress.BackColor = $Theme.Surface
$cardFileRun.Controls.Add($lblProgress)

$progressBar = New-ProgressBar -X 20 -Y 54 -W ($CardW - 45) -H 8
$progressBar.Anchor = 'Top,Left,Right'
$cardFileRun.Controls.Add($progressBar)

$txtStatus = New-Object System.Windows.Forms.TextBox
$txtStatus.Location = [System.Drawing.Point]::new(20, 76)
$txtStatus.Size = [System.Drawing.Size]::new($CardW - 45, $ContentH - 384 - 154)
$txtStatus.Anchor = 'Top,Left,Right,Bottom'
$txtStatus.Multiline = $true
$txtStatus.ScrollBars = 'Vertical'
$txtStatus.ReadOnly = $true
$txtStatus.BackColor = $Theme.Inset
$txtStatus.ForeColor = $Theme.Ink
$txtStatus.Font = $FontMono
$txtStatus.BorderStyle = 'FixedSingle'
$cardFileRun.Controls.Add($txtStatus)

$btnStart = New-AppButton -Text 'Start Transcription' -X 20 -Y ($ContentH - 384 - 68) -W ($CardW - 195) -H 46 -Kind 'Primary' -Font $FontBtn -Radius 10
$btnStart.Anchor = 'Left,Right,Bottom'
$cardFileRun.Controls.Add($btnStart)

$btnCancel = New-AppButton -Text 'Cancel' -X ($CardW - 165) -Y ($ContentH - 384 - 68) -W 140 -H 46 -Kind 'Ghost' -Font $FontBtn -Radius 10
$btnCancel.Anchor = 'Right,Bottom'
$btnCancel.Enabled = $false
$cardFileRun.Controls.Add($btnCancel)

# ==============================================================================
#  SETTINGS PANEL (spec 5.4)
# ==============================================================================
# A non-modal overlay docked to the right of the content area, under the header and the tab
# strip; no animation. Hidden until $btnSettings (or the banner's 'settings' action) shows it.
# The setup controls keep their v1 names. Update-SettingsLayout places the panel and stacks
# the sections (called from Update-AppLayout); the panel scrolls when they do not fit.
$SettingsPanelW = 440
$SettingsSecW   = 400
$pnlSettings = New-Object System.Windows.Forms.Panel
$pnlSettings.Location = [System.Drawing.Point]::new($FormW - $SettingsPanelW, $TopY)
$pnlSettings.Size = [System.Drawing.Size]::new($SettingsPanelW, $FormH - $TopY)
$pnlSettings.Anchor = 'Top,Right,Bottom'
$pnlSettings.AutoScroll = $true
$pnlSettings.BackColor = $Theme.Surface
$pnlSettings.BorderStyle = 'FixedSingle'
$pnlSettings.Visible = $false
$form.Controls.Add($pnlSettings)
$pnlSettings.BringToFront()
$script:settingsOn = $false
$script:langSyncing = $false   # Sync-LanguageCombos: set while it moves the other combo

$lblSettingsTitle = New-Object System.Windows.Forms.Label
$lblSettingsTitle.Text = 'Settings'
$lblSettingsTitle.Location = [System.Drawing.Point]::new(20, 8)
$lblSettingsTitle.Size = [System.Drawing.Size]::new(200, 32)
$lblSettingsTitle.TextAlign = 'MiddleLeft'
$lblSettingsTitle.Font = $FontBrand
$lblSettingsTitle.ForeColor = $Theme.Ink
$lblSettingsTitle.BackColor = $Theme.Surface
$pnlSettings.Controls.Add($lblSettingsTitle)
$btnSettingsClose = New-AppButton -Text ([string][char]0xD7) -X ($SettingsSecW - 32) -Y 8 -W 32 -H 32 -Kind 'Ghost'
$pnlSettings.Controls.Add($btnSettingsClose)

# Sections stack from y 48 (under the title row); Update-SettingsLayout restacks them at run time.
$script:settingsSecY = 48
function New-SettingsSection {
    param([string]$Title, [int]$H)
    $sec = New-Card -X 8 -Y $script:settingsSecY -W $SettingsSecW -H $H -Title $Title
    $sec.BackColor = $Theme.Surface   # the panel is white: no grey corners around the card
    $pnlSettings.Controls.Add($sec)
    $script:settingsSecY += $H + 12
    return $sec
}

# ------------------------------------------------------------------ Audio --
$secAudio = New-SettingsSection -Title 'Audio' -H 286
$chkSys = New-AppCheck -Text 'Speakers (System Audio)' -X 20 -Y 58 -Checked ([bool]$script:Settings.UseSystem)
$secAudio.Controls.Add($chkSys)
$cmbOutputDev = New-AppCombo -X 20 -Y 84 -W ($SettingsSecW - 143)
$cmbOutputDev.Anchor = 'Top,Left,Right'
Initialize-DeviceCombo $cmbOutputDev $tipControlBar
$secAudio.Controls.Add($cmbOutputDev)
$btnRefreshDev = New-AppButton -Text 'Refresh' -X ($SettingsSecW - 115) -Y 83 -W 90 -H 28 -Kind 'Subtle'
$btnRefreshDev.Anchor = 'Top,Right'
$secAudio.Controls.Add($btnRefreshDev)
$vuSys = New-VuMeter -X 20 -Y 120 -W ($SettingsSecW - 45)
$vuSys.Anchor = 'Top,Left,Right'
$secAudio.Controls.Add($vuSys)
$chkMic = New-AppCheck -Text 'Mic (Your Voice)' -X 20 -Y 160 -Checked ([bool]$script:Settings.UseMic)
$secAudio.Controls.Add($chkMic)
Update-SourceSummary
$cmbInputDev = New-AppCombo -X 20 -Y 186 -W ($SettingsSecW - 45)
$cmbInputDev.Anchor = 'Top,Left,Right'
Initialize-DeviceCombo $cmbInputDev $tipControlBar
$secAudio.Controls.Add($cmbInputDev)
$vuMic = New-VuMeter -X 20 -Y 222 -W ($SettingsSecW - 45)
$vuMic.Anchor = 'Top,Left,Right'
$secAudio.Controls.Add($vuMic)
$lblSrcHint = New-Object System.Windows.Forms.Label
$lblSrcHint.Location = [System.Drawing.Point]::new(20, 254)
$lblSrcHint.Size = [System.Drawing.Size]::new($SettingsSecW - 45, 16)
$lblSrcHint.Anchor = 'Top,Left,Right'
$lblSrcHint.UseMnemonic = $false   # one line; an error too long for it is cut at a word (Set-FitText) with the whole text as tooltip
$lblSrcHint.Font = $FontBrandSub
$lblSrcHint.ForeColor = $Theme.InkMuted
$lblSrcHint.BackColor = $Theme.Surface
$secAudio.Controls.Add($lblSrcHint)

# ------------------------------------------------------------ Live engine --
# Read-only while recording (spec 5.2): Set-EngineSectionLocked. Spec 5.3: Local / Cloud, the
# Soniox key (masked, saved with DPAPI), its test and its removal. The choice starts at Local at
# every start and is never saved; the status text is set after STATE (Update-CloudKeyStatus).
$secEngine = New-SettingsSection -Title 'Live Engine' -H 420
$rdoEngineLocal = New-Object System.Windows.Forms.RadioButton
$rdoEngineLocal.Text = 'Local (Free, on This PC)'
$rdoEngineCloud = New-Object System.Windows.Forms.RadioButton
$rdoEngineCloud.Text = 'Cloud ' + [char]0x2013 + ' Soniox (Paid, Faster)'
$engineRadioY = 56
foreach ($engineRadio in @($rdoEngineLocal, $rdoEngineCloud)) {
    $engineRadio.Location = [System.Drawing.Point]::new(20, $engineRadioY)
    $engineRadio.AutoSize = $true
    $engineRadio.Font = $FontUISemi
    $engineRadio.ForeColor = $Theme.Ink
    $engineRadio.BackColor = $Theme.Surface
    $engineRadio.Cursor = [System.Windows.Forms.Cursors]::Hand
    $secEngine.Controls.Add($engineRadio)
    $engineRadioY += 28
}
$rdoEngineLocal.Checked = $true
$secEngine.Controls.Add((New-FieldLabel 'Soniox API Key' 20 116))
$txtCloudKey = New-AppText -X 20 -Y 138 -W ($SettingsSecW - 133)
Initialize-CloudKeyBox $txtCloudKey
$txtCloudKey.Anchor = 'Top,Left,Right'
$secEngine.Controls.Add($txtCloudKey)
$btnCloudKeyShow = New-AppButton -Text 'Show' -X ($SettingsSecW - 105) -Y 137 -W 80 -H 28 -Kind 'Subtle'
$btnCloudKeyShow.Anchor = 'Top,Right'
$secEngine.Controls.Add($btnCloudKeyShow)
$btnCloudKeyTest = New-AppButton -Text 'Test' -X 20 -Y 176 -W 90 -H 28 -Kind 'Subtle'
$secEngine.Controls.Add($btnCloudKeyTest)
$btnCloudKeyDelete = New-AppButton -Text 'Delete Key' -X 118 -Y 176 -W 120 -H 28 -Kind 'Subtle'
$secEngine.Controls.Add($btnCloudKeyDelete)
# The terms open in the browser (spec 5.3); the app never fetches them.
# Soniox's terms (spec 5.3): the Settings link and the first-enable Cloud notice's link open it.
$script:SonioxTermsUrl = 'https://soniox.com/policies/terms-of-service'
$lnkCloudTerms = New-Object System.Windows.Forms.LinkLabel
$lnkCloudTerms.Text = 'Soniox Terms'
$lnkCloudTerms.AutoSize = $true
$lnkCloudTerms.Location = [System.Drawing.Point]::new(20, 212)
$lnkCloudTerms.Font = $FontUI
$lnkCloudTerms.LinkColor = $Theme.Accent
$lnkCloudTerms.BackColor = $Theme.Surface
$secEngine.Controls.Add($lnkCloudTerms)
$lblCloudKeyStatus = New-Object System.Windows.Forms.Label
$lblCloudKeyStatus.Location = [System.Drawing.Point]::new(20, 234)
$lblCloudKeyStatus.Size = [System.Drawing.Size]::new($SettingsSecW - 45, 34)
$lblCloudKeyStatus.Anchor = 'Top,Left,Right'
$lblCloudKeyStatus.Font = $FontBrandSub
$lblCloudKeyStatus.ForeColor = $Theme.InkMuted
$lblCloudKeyStatus.BackColor = $Theme.Surface
$secEngine.Controls.Add($lblCloudKeyStatus)
$secEngine.Controls.Add((New-FieldLabel 'Realtime Model' 20 274))
$cmbLiveModel = New-AppCombo -X 20 -Y 296 -W ($SettingsSecW - 45)
$cmbLiveModel.Anchor = 'Top,Left,Right'
$secEngine.Controls.Add($cmbLiveModel)
$secEngine.Controls.Add((New-FieldLabel 'Live Threads' 20 332))
# Settings.LiveThreads: 0 = Automatic (item 0), 4-12 = items 1-9 (Set-LiveThreadsSetting).
$cmbLiveThreads = New-AppCombo -X 20 -Y 354 -W 140
[void]$cmbLiveThreads.Items.AddRange(@('Automatic', '4', '5', '6', '7', '8', '9', '10', '11', '12'))
$liveThreadsSaved = 0
try { if ($script:Settings['LiveThreads'] -is [int]) { $liveThreadsSaved = [int]$script:Settings['LiveThreads'] } } catch { }
$cmbLiveThreads.SelectedIndex = if ($liveThreadsSaved -ge 4 -and $liveThreadsSaved -le 12) { $liveThreadsSaved - 3 } else { 0 }
$secEngine.Controls.Add($cmbLiveThreads)
$lblEngineLocked = New-Object System.Windows.Forms.Label
$lblEngineLocked.Text = 'Can Be Changed After Recording'
$lblEngineLocked.Location = [System.Drawing.Point]::new(20, 388)
$lblEngineLocked.Size = [System.Drawing.Size]::new($SettingsSecW - 45, 20)
$lblEngineLocked.Anchor = 'Top,Left,Right'
$lblEngineLocked.TextAlign = 'MiddleLeft'
$lblEngineLocked.Font = $FontUISemi
$lblEngineLocked.ForeColor = C 146 64 14
$lblEngineLocked.BackColor = $Theme.Surface
$lblEngineLocked.Visible = $false
$secEngine.Controls.Add($lblEngineLocked)

# ------------------------------------------------------- Final transcript --
$secFinal = New-SettingsSection -Title 'Final Transcript' -H 122
$secFinal.Controls.Add((New-FieldLabel 'Final Pass Model' 20 58))
$cmbFinalModel = New-AppCombo -X 20 -Y 80 -W ($SettingsSecW - 45)
$cmbFinalModel.Anchor = 'Top,Left,Right'
$secFinal.Controls.Add($cmbFinalModel)

# ------------------------------------------------ Language and vocabulary --
$secLang = New-SettingsSection -Title 'Language and Vocabulary' -H 180
$secLang.Controls.Add((New-FieldLabel 'Default Language' 20 58))
# The v1 eight choices; Sync-LanguageCombos keeps it and the quick selector ($cmbLang) on one code.
$cmbDefaultLang = New-AppCombo -X 20 -Y 80 -W ($SettingsSecW - 45)
$cmbDefaultLang.Anchor = 'Top,Left,Right'
$script:DefaultLangCodes = @('auto', 'taglish', 'tl', 'en', 'es', 'ja', 'zh', 'ko')   # same order as the items
[void]$cmbDefaultLang.Items.AddRange(@('Auto Detect (Lock)', 'Taglish (Tagalog + English)', 'Filipino / Tagalog', 'English', 'Spanish', 'Japanese', 'Chinese', 'Korean'))
$cmbDefaultLang.SelectedIndex = 1
$secLang.Controls.Add($cmbDefaultLang)
$secLang.Controls.Add((New-FieldLabel 'Vocabulary (Comma Separated)' 20 116))
$txtLiveKeywords = New-AppText -X 20 -Y 138 -W ($SettingsSecW - 45) -Value ([string]$script:Settings.Vocabulary)
$txtLiveKeywords.Anchor = 'Top,Left,Right'
$secLang.Controls.Add($txtLiveKeywords)

# ---------------------------------------------------------------- Capture --
# Snapshots and the screen recording (spec 5.8, off by default) share one target.
$secCapture = New-SettingsSection -Title 'Capture' -H 154
$chkSnap = New-AppCheck -Text 'Snapshots' -X 20 -Y 58 -Checked ($script:Settings['UseSnapshots'] -ne $false)
$secCapture.Controls.Add($chkSnap)
$cmbSnapTarget = New-AppCombo -X 20 -Y 84 -W ($SettingsSecW - 45)
$cmbSnapTarget.Anchor = 'Top,Left,Right'
[void]$cmbSnapTarget.Items.Add('Main Monitor')
$cmbSnapTarget.SelectedIndex = 0
$secCapture.Controls.Add($cmbSnapTarget)
$chkScreenRec = New-AppCheck -Text 'Also Record the Screen (.mp4)' -X 20 -Y 120 -Checked ($script:Settings['RecordScreen'] -eq $true)
$secCapture.Controls.Add($chkScreenRec)
# The control bar's capture icons follow these two checkboxes.
$chkSnap.Add_CheckedChanged({ Update-CaptureIcons })
$chkScreenRec.Add_CheckedChanged({ Update-CaptureIcons })
Update-CaptureIcons

# ----------------------------------------------------------------- Saving --
$secSaving = New-SettingsSection -Title 'Saving' -H 122
$secSaving.Controls.Add((New-FieldLabel 'Save Recordings To' 20 58))
$txtLiveDest = New-AppText -X 20 -Y 80 -W ($SettingsSecW - 163) -Value ([string]$script:Settings.SaveFolder)
$txtLiveDest.Anchor = 'Top,Left,Right'
$secSaving.Controls.Add($txtLiveDest)
$btnLiveBrowse = New-AppButton -Text 'Choose Folder' -X ($SettingsSecW - 135) -Y 79 -W 110 -H 28 -Kind 'Subtle'
$btnLiveBrowse.Anchor = 'Top,Right'
$secSaving.Controls.Add($btnLiveBrowse)

# ----------------------------------------------------------------- Models --
$secModels = New-SettingsSection -Title 'Models' -H 134
$btnManageModels = New-AppButton -Text 'Download / Manage Models' -X 20 -Y 58 -W 230 -H 32 -Kind 'Subtle' -Radius 9
$secModels.Controls.Add($btnManageModels)
# models . threads . FFmpeg (filled by Update-DeviceLists and Refresh-InstalledModels)
$lblEngine = New-Object System.Windows.Forms.Label
$lblEngine.Location = [System.Drawing.Point]::new(20, 100)
$lblEngine.Size = [System.Drawing.Size]::new($SettingsSecW - 45, 20)
$lblEngine.Anchor = 'Top,Left,Right'
$lblEngine.TextAlign = 'MiddleLeft'
$lblEngine.Font = $FontBrandSub
$lblEngine.ForeColor = $Theme.InkMuted
$lblEngine.BackColor = $Theme.Surface
$secModels.Controls.Add($lblEngine)

# Places the panel at the right of the content area (under the tab strip), at most 440 wide,
# and stacks the title row and the sections. Room for the vertical scroll bar is always kept,
# so the sections never move when it appears. Keeps the panel's scroll position.
function Update-SettingsLayout {
    if ($null -eq $pnlSettings -or $null -eq $contentViewport) { return }
    $s = [Math]::Max(1.0, [double]$script:UiScale)
    $clientW = $form.ClientSize.Width
    $top = $contentViewport.Top
    $w = [int][Math]::Min([Math]::Round($SettingsPanelW * $s), $clientW)
    $pnlSettings.Bounds = [System.Drawing.Rectangle]::new($clientW - $w, $top, $w, [Math]::Max(1, $form.ClientSize.Height - $top))
    $pad = [int][Math]::Round(8 * $s)
    $border = $pnlSettings.Width - $pnlSettings.ClientSize.Width
    if ($pnlSettings.VerticalScroll.Visible) { $border -= [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth }
    $innerW = [Math]::Max(1, $w - [Math]::Max(0, $border) - [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth - 2 * $pad)
    $off = $pnlSettings.AutoScrollPosition
    $y = $pad
    $bh = [int][Math]::Round(32 * $s)
    $btnSettingsClose.Bounds = [System.Drawing.Rectangle]::new($pad + $innerW - $bh + $off.X, $y + $off.Y, $bh, $bh)
    $titleX = $pad + [int][Math]::Round(12 * $s)
    $lblSettingsTitle.Bounds = [System.Drawing.Rectangle]::new($titleX + $off.X, $y + $off.Y, [Math]::Max(1, $btnSettingsClose.Left - $off.X - $pad - $titleX), $bh)
    $y += $bh + $pad
    foreach ($sec in @($secAudio, $secEngine, $secFinal, $secLang, $secCapture, $secSaving, $secModels)) {
        $sec.Bounds = [System.Drawing.Rectangle]::new($pad + $off.X, $y + $off.Y, $innerW, $sec.Height)
        $y += $sec.Height + [int][Math]::Round(12 * $s)
    }
    $pnlSettings.AutoScrollMinSize = [System.Drawing.Size]::new(0, $y)
    # The realtime list carries long speed labels; let the open list show them whole.
    foreach ($c in @($cmbLiveModel, $cmbFinalModel)) { $c.DropDownWidth = [Math]::Max($c.Width, [int][Math]::Round(460 * $s)) }
}

# Shows the panel; -Section scrolls that section (audio, engine, final, lang, capture, saving,
# models) to the top of the panel.
function Show-SettingsPanel {
    param([string]$Section = '')
    $script:settingsOn = $true
    $pnlSettings.Visible = $true
    $pnlSettings.BringToFront()
    Update-SettingsLayout
    $map = @{ audio = $secAudio; engine = $secEngine; final = $secFinal; lang = $secLang; capture = $secCapture; saving = $secSaving; models = $secModels }
    if ($Section -and $map.ContainsKey($Section)) {
        $s = [Math]::Max(1.0, [double]$script:UiScale)
        $y = $map[$Section].Top - $pnlSettings.AutoScrollPosition.Y - [int][Math]::Round(8 * $s)
        $pnlSettings.PerformLayout()   # the scroll range follows the new layout before the scroll
        $pnlSettings.AutoScrollPosition = [System.Drawing.Point]::new(0, [Math]::Max(0, $y))
    }
}

function Hide-SettingsPanel {
    $script:settingsOn = $false
    $pnlSettings.Visible = $false
}

# One-row header (live v2 5.4): the brand on the left, and $tabStrip, the navy right part, with
# the tabs, the finished-meetings chip, Connect AI agent and Settings. When the buttons need the
# room the title gives way to the logo alone; past that the strip scrolls and the header grows by
# its scroll bar.
function Update-HeaderLayout {
    param([double]$Scale)
    $s = $Scale
    $clientW = $form.ClientSize.Width
    $headHeight = [int][Math]::Round($HeadH * $s)
    $margin = [int][Math]::Round($M * $s)
    $gap = [int][Math]::Round(8 * $s)
    $bh = [int][Math]::Round(34 * $s)
    $by = [int][Math]::Floor(($headHeight - $bh) / 2)
    $tabStrip.AutoScroll = $true
    $tabStrip.AutoScrollPosition = [Drawing.Point]::Empty
    foreach ($b in @($btnTabLive, $btnTabFile, $btnDoneList, $btnConnectAgent, $btnSettings)) { $b.Anchor = 'Top,Left' }
    $btnTabLive.Bounds = [Drawing.Rectangle]::new(0, $by, (Get-AppButtonFitWidth $btnTabLive 120 $s), $bh)
    $btnTabFile.Bounds = [Drawing.Rectangle]::new($btnTabLive.Right + $gap, $by, (Get-AppButtonFitWidth $btnTabFile 128 $s), $bh)
    # The chip sits after the File tab while it shows; sized for a two-digit count so it does not
    # need a relayout as the count grows.
    $chipW = Get-AppButtonFitWidth $btnDoneList 120 $s ($btnDoneList.Text -replace '\d+', '99')
    $btnDoneList.Bounds = [Drawing.Rectangle]::new($btnTabFile.Right + 2 * $gap, $by, $chipW, $bh)
    $btnDoneList.Visible = [bool]$script:doneListOn
    $leftEdge = if ($script:doneListOn) { $btnDoneList.Right } else { $btnTabFile.Right }
    $wAgent = Get-AppButtonFitWidth $btnConnectAgent 150 $s
    $wSettings = Get-AppButtonFitWidth $btnSettings 104 $s
    $need = $leftEdge + 3 * $gap + $wAgent + $gap + $wSettings + $margin
    $title = [Math]::Max([Windows.Forms.TextRenderer]::MeasureText('AI Transcriber Studio', $FontBrand).Width, [Math]::Round(200 * $s))
    $brandFull = [int]([Math]::Round(76 * $s) + $title + [Math]::Round(24 * $s))
    $brandW = if ($brandFull + $need -le $clientW) { $brandFull } else { [int][Math]::Round(76 * $s) }
    $stripW = [Math]::Max(1, $clientW - $brandW)
    $minX = $leftEdge + 3 * $gap + $wAgent + $gap
    $padR = if ($minX + $wSettings + $margin -le $stripW) { $margin } else { $gap }   # a tight strip gives up its right margin before it scrolls
    $settingsX = [int][Math]::Max($minX, $stripW - $padR - $wSettings)
    $btnSettings.Bounds = [Drawing.Rectangle]::new($settingsX, $by, $wSettings, $bh)
    $btnConnectAgent.Bounds = [Drawing.Rectangle]::new($settingsX - $gap - $wAgent, $by, $wAgent, $bh)
    $content = $btnSettings.Right + $padR
    $bar = if ($content -gt $stripW) { [Windows.Forms.SystemInformation]::HorizontalScrollBarHeight } else { 0 }
    $header.Bounds = [Drawing.Rectangle]::new(0, 0, $clientW, $headHeight + $bar)
    $tabStrip.Bounds = [Drawing.Rectangle]::new($brandW, 0, $stripW, $headHeight + $bar)
    $tabStrip.AutoScrollMinSize = [Drawing.Size]::new($content, 0)
    $header.Invalidate()
}

function Update-AppLayout {
    param([Drawing.Rectangle]$WorkingArea = [Windows.Forms.Screen]::FromControl($form).WorkingArea, [switch]$ConstrainWindow)
    if ($script:layoutUpdating -or $form.IsDisposed) { return }
    $script:layoutUpdating = $true
    try {
        $scale = [Math]::Max(1.0, $form.CurrentAutoScaleDimensions.Width / 96.0)
        $script:UiScale = $scale
        if ($ConstrainWindow) {
            $form.MinimumSize = [Drawing.Size]::new([Math]::Min(640,$WorkingArea.Width),[Math]::Min(480,$WorkingArea.Height))
            $w = [Math]::Min($form.Width,$WorkingArea.Width); $h = [Math]::Min($form.Height,$WorkingArea.Height)
            $x = [Math]::Max($WorkingArea.Left,[Math]::Min($form.Left,$WorkingArea.Right-$w))
            $y = [Math]::Max($WorkingArea.Top,[Math]::Min($form.Top,$WorkingArea.Bottom-$h))
            $form.Bounds = [Drawing.Rectangle]::new($x,$y,$w,$h)
        }
        $margin = [int][Math]::Round($M*$scale)
        Update-HeaderLayout -Scale $scale
        $top = $header.Bottom
        $contentViewport.Bounds = [Drawing.Rectangle]::new(0,$top,$form.ClientSize.Width,[Math]::Max(1,$form.ClientSize.Height-$top))
        $scroll = $contentViewport.AutoScrollPosition
        Reset-FeedGrowth   # Update-FeedLayout below grows the canvas again for a showing panel
        # Each tab keeps its own minimum canvas: Live 616 x 360 (or the control bar's width),
        # File v1's 1012 x 858. Below it the viewport scrolls over the shown tab.
        $liveMinW = Get-LiveMinWidth
        $liveMinH = [int][Math]::Round($LiveMinH*$scale)
        $fileMinW = [int][Math]::Round(($FormW-2*$M)*$scale)
        $fileMinH = [int][Math]::Round($FileMinH*$scale)
        for($pass=0;$pass -lt 2;$pass++) {
            $availW = $contentViewport.ClientSize.Width-2*$margin
            $availH = $contentViewport.ClientSize.Height-$margin
            $pnlLive.Bounds=[Drawing.Rectangle]::new($margin+$scroll.X,$scroll.Y,[Math]::Max($liveMinW,$availW),[Math]::Max($liveMinH,$availH))
            $pnlFile.Bounds=[Drawing.Rectangle]::new($margin+$scroll.X,$scroll.Y,[Math]::Max($fileMinW,$availW),[Math]::Max($fileMinH,$availH))
            Update-ViewportExtent
            $contentViewport.PerformLayout()
        }
        $contentViewport.AutoScrollPosition=[Drawing.Point]::new([Math]::Abs($scroll.X),[Math]::Abs($scroll.Y))
        Update-LiveLayout
        Update-FeedLayout
        Update-SettingsLayout
        $form.Invalidate($true)
    } finally { $script:layoutUpdating=$false }
}


# ==============================================================================
#  STATE
# ==============================================================================
$script:liveStart      = [DateTime]::MinValue
$script:masterWav      = ''
$script:chunkWav       = ''
$script:tempDir        = Join-Path ([IO.Path]::GetTempPath()) ('AITranscriber-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($script:tempDir)
$script:ownedTempDir   = $script:tempDir
$script:chunkBusy      = $false
$script:chunkBase      = ''
$script:chunkRunner    = $null
$script:monitorDev     = $null
$script:cancelRequested = $false
$script:fileBusy       = $false
$script:recordingSessionActive = $false
$script:finalizing = $false
$script:childProcs     = New-Object System.Collections.ArrayList
# Final pass jobs (spec 5.7): one per stopped recording, oldest first; $finalPassTimer runs them.
$script:finalJobs         = New-Object System.Collections.ArrayList
$script:finalPassActive   = $false   # a job is not yet done, failed or cancelled
$script:currentJobId      = 0        # the job the feed and the pill follow (the newest Stop)
$script:finalJobSeq       = 0
$script:finalPassHold     = $false   # set while a File tab run (Task 10: a recording) holds launches
$script:finalPassStepping = $false
$script:pulse          = 0.0

# Live engine (resident whisper-server + C# LiveTranscriber). Only the UI thread
# touches these; the C# side publishes its state through locked properties.
$script:liveServer          = $null   # ProcRunner of whisper-server.exe
$script:liveClient          = $null   # WhisperServerClient for the current port
$script:liveGate            = $null   # LiveBackendGate the transcriber talks through
$script:liveTranscriber     = $null
$script:liveStore           = $null
$script:liveEngine          = ''      # 'server', 'cloud', 'fallback' or ''
$script:liveEngineState     = ''      # 'loading', 'ready', 'fallback', 'stopped' or ''
$script:liveSessionDir      = ''
$script:liveServerRestarts  = 0
$script:liveLockedLanguage  = $null
$script:liveLatestSnapshot  = ''
$script:livePendingNotes    = @()     # live-metrics.csv notes made before the transcriber exists
$script:liveResumeSample    = [long]0 # the first sample the local transcriber reads (Cloud -> Local resumes mid-recording)
$script:cloudStreamedSeconds = 0.0    # seconds this recording streamed to Cloud on engines that are gone (cost)
$script:lagWarning         = $null   # AudioEngine.LagWarning for the current recording (spec 5.2)
$script:lagClock            = $null   # Stopwatch the warning is stepped on; $null when not recording
$script:bannerMode          = ''      # '' (hidden), 'lag', 'offer' or 'notice' (a message with no button)
$script:bannerAction        = ''      # lag mode: 'small', 'settings' or ''
$script:snapTargets         = @()     # parallel to $cmbSnapTarget.Items: Kind, Index, Exe, Title, Hwnd, Key, Label
$script:snapSavedKey        = ''      # the user's pick (settings.json SnapshotTarget); a Main monitor fallback never replaces it
$script:snapActive          = $false
$script:snapThumb           = $null
$script:snapLastSave        = [DateTime]::MinValue
$script:snapFails           = 0
$script:snapToastShown      = $false
$script:snapBlackFails      = 0
$script:snapBackoffUntil     = [DateTime]::MinValue
$script:snapJob             = $null   # pending one-frame FFmpeg gfxcapture: Runner, Png, Started, Force, Clipboard
$script:chunkStartSample    = [long]0
$script:LiveVadFile         = 'ggml-silero-v6.2.0.bin'
$script:LiveServerLoadTimeoutMs = 15000
$script:LivePointerPath     = Join-Path $env:LOCALAPPDATA 'AITranscriberStudio\current-session.json'
$script:AppLogPath          = Join-Path $env:LOCALAPPDATA 'AITranscriberStudio\app.log'   # Write-AppLog: failures the owner may need later
$script:LiveThreadsAutoCap  = 9       # whisper-server threads when the LiveThreads setting is auto (0); picked by the Task 5 bench
# Spec 5.3: the engine choice resets to Local at every start and is never saved. Only Set-EngineChoice
# turns it to Cloud. The key lives only in this DPAPI file (CloudKey.KeyStore).
$script:liveEngineChoice = 'local'
$script:CloudKeyPath = Join-Path $env:LOCALAPPDATA 'AITranscriberStudio\cloud-key.bin'
$script:cloudProbe          = $null   # AudioEngine.CloudProbe of the key test in flight; $cloudProbeTimer polls it
$script:engineRadioSyncing  = $false  # Sync-EngineRadios: set while it moves the radios
$script:engineSectionLocked = $false  # Set-EngineSectionLocked: the section is read-only (recording)
# Show-AppPrompt: a harness may preset answers (id -> answer, or an array used in order).
if ($null -eq $script:PromptAnswers) { $script:PromptAnswers = @{} }
$script:PromptLog           = New-Object System.Collections.ArrayList

$script:Threads = 4
try {
    $cores = (Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property NumberOfCores -Sum).Sum
    if ($cores -gt 0) { $script:Threads = [Math]::Max(1, [Math]::Min(12, $cores - 1)) }
    else { $script:Threads = [Math]::Max(1, [int]([Environment]::ProcessorCount / 2)) }
} catch { $script:Threads = [Math]::Max(1, [int]([Environment]::ProcessorCount / 2)) }

# ==============================================================================
#  SMALL HELPERS
# ==============================================================================
function Add-Line {
    param($Box, [string]$Text, $Color = $null)
    if ($null -eq $Box -or $Box.IsDisposed) { return }
    if ($Box -is [System.Windows.Forms.RichTextBox]) {
        # The transcript feed: an info line (map -1). The ongoing line stays last and is drawn again
        # on the next feed tick; the user's selection and view stay where they are.
        $st = Enter-FeedEdit $Box
        try {
            Remove-FeedPartial $Box
            Add-FeedLine $Box @(@{ T = $Text; C = $Color }) -1
            $st.Added++
            $st.Removed += Limit-FeedLength $Box
        } finally { Exit-FeedEdit $Box $st }
        return
    }
    $Box.AppendText($Text + "`r`n")
    if($Box.TextLength -gt 262144){ $Box.Select(0,$Box.TextLength-196608);$Box.SelectedText='' }
    $Box.SelectionStart = $Box.TextLength
    $Box.ScrollToCaret()
}

# ---- Live transcript feed (spec 5.4, 5.1.7, 5.6 C) ----
# $txtLiveFeed holds one paragraph per line, joined by line breaks with none after the last, so
# $script:feedLineMap has exactly one entry per $txtLiveFeed.Lines entry: the LiveLine index, or -1
# for an info line and for the ongoing (partial) line, which is always last.
# Every edit runs between Enter-FeedEdit and Exit-FeedEdit: redraw off, the user's selection (with
# its direction) and scroll position put back, and the view follows the end only when it was at
# the end before.
# Read-only RichTextBoxes ignore SelectedText edits, so removals lift ReadOnly for that instant.
$script:feedPartialStart = -1   # where the ongoing line (with its leading line break) starts, -1 = none
$script:feedLineMap = New-Object 'System.Collections.Generic.List[int]'
$script:feedEditing = $false
# True once the user placed the caret (a click or a key in the feed, Invoke-FeedCaretPick): only
# then does a zero-length selection pick the line under it. Edits and trims move the caret on
# their own; a trim that takes the caret's line clears it, and so does a new feed.
$script:feedCaretPick = $false

# True when the last character is in view (or there is no text).
function Test-FeedAtBottom {
    param($Box)
    $n = $Box.TextLength
    if ($n -le 0) { return $true }
    return ($Box.GetPositionFromCharIndex($n - 1).Y -lt $Box.ClientSize.Height)
}

function Enter-FeedEdit {
    param($Box)
    if ($null -eq $script:feedLineMap) { $script:feedLineMap = New-Object 'System.Collections.Generic.List[int]' }
    if ($Box.TextLength -eq 0) { $script:feedLineMap.Clear(); $script:feedPartialStart = -1; $script:feedCaretPick = $false }   # cleared without Reset-LiveFeed
    $h = $Box.Handle
    $st = @{
        Start = $Box.SelectionStart; Length = $Box.SelectionLength
        # An upward selection (drag or Shift+click above) keeps its direction across the edit.
        StartActive = [bool]($Box.SelectionLength -gt 0 -and [ScreenTools.FeedNative]::SelectionStartActive($h))
        Scroll = [ScreenTools.FeedNative]::GetScrollPos($h)
        Top = $Box.GetCharIndexFromPosition([System.Drawing.Point]::new(0, 0))
        AtBottom = [bool](Test-FeedAtBottom $Box)
        Added = 0; Removed = 0
    }
    $script:feedEditing = $true
    [ScreenTools.FeedNative]::SetRedraw($h, $false)
    return $st
}

# $State.Removed is how many characters a trim took off the top; $State.Added counts new lines.
function Exit-FeedEdit {
    param($Box, $State)
    $h = $Box.Handle
    try {
        $removed = [int]$State.Removed
        if ([int]$State.Start -lt $removed) { $script:feedCaretPick = $false }   # the trim took the picked line
        $start = [int]$State.Start - $removed; $len = [int]$State.Length
        if ($start -lt 0) { $len = [Math]::Max(0, $len + $start); $start = 0 }
        $n = $Box.TextLength
        if ($start -gt $n) { $start = $n }
        if ($start + $len -gt $n) { $len = $n - $start }
        if ($State.StartActive -and $len -gt 0) { [ScreenTools.FeedNative]::SelectRange($h, $start + $len, $start) }
        else { $Box.Select($start, $len) }
        if ($State.AtBottom) { [ScreenTools.FeedNative]::ScrollToBottom($h) }
        else {
            $top = [Math]::Max(0, [int]$State.Top - $removed)
            if ($removed -eq 0) { [ScreenTools.FeedNative]::SetScrollPos($h, $State.Scroll.X, $State.Scroll.Y) }
            if ($Box.GetCharIndexFromPosition([System.Drawing.Point]::new(0, 0)) -ne $top) {
                # A trim moved the text up: scroll by display lines back to the same first character.
                $want = $Box.GetLineFromCharIndex($top)
                [ScreenTools.FeedNative]::ScrollLines($h, $want - [ScreenTools.FeedNative]::FirstVisibleLine($h))
            }
        }
    } finally {
        [ScreenTools.FeedNative]::SetRedraw($h, $true)
        $Box.Invalidate()
        $script:feedEditing = $false
    }
    if ($null -ne $btnNewLines) {
        if ($State.AtBottom) { if ($btnNewLines.Visible) { $btnNewLines.Visible = $false } }
        elseif ([int]$State.Added -gt 0 -and -not $btnNewLines.Visible) {
            Update-NewLinesPlace
            $btnNewLines.Visible = $true
            $btnNewLines.BringToFront()
        }
    }
    if ($null -ne $pnlSelBar -and $pnlSelBar.Visible) { Update-FeedSelection }
}

$script:feedItalicFont = $null; $script:feedItalicBase = $null
function Add-FeedText {
    param($Box, [string]$Text, $Color = $null, [switch]$Italic)
    if (-not $Text) { return }
    $Box.SelectionStart = $Box.TextLength; $Box.SelectionLength = 0
    $Box.SelectionColor = if ($null -ne $Color) { $Color } else { $Box.ForeColor }
    if ($Italic) {
        if ($null -eq $script:feedItalicFont -or -not [object]::ReferenceEquals($script:feedItalicBase, $Box.Font)) {
            $script:feedItalicFont = New-Object System.Drawing.Font($Box.Font, [System.Drawing.FontStyle]::Italic)
            $script:feedItalicBase = $Box.Font
        }
        $Box.SelectionFont = $script:feedItalicFont
    } else { $Box.SelectionFont = $Box.Font }
    $Box.AppendText($Text)
}

# Appends one feed line made of runs (@{ T = text; C = colour; I = italic }) and gives each
# paragraph it makes $Index in the line map. An empty first line makes no paragraph of its own.
function Add-FeedLine {
    param($Box, [object[]]$Runs, [int]$Index = -1)
    $all = ''
    foreach ($r in $Runs) { $all += [string]$r.T }
    $all = $all -replace "`r`n|`r", "`n"
    if ($Box.TextLength -eq 0 -and $all.Length -eq 0) { return }
    if ($Box.TextLength -gt 0) { Add-FeedText $Box "`r`n" }
    foreach ($r in $Runs) { Add-FeedText $Box ([string]$r.T -replace "`r`n|`r|`n", "`r`n") $r.C -Italic:([bool]$r.I) }
    $count = 1 + $all.Length - $all.Replace("`n", '').Length
    for ($k = 0; $k -lt $count; $k++) { $script:feedLineMap.Add($Index) }
}

# Past 262144 characters, whole lines are taken off the top until about 196608 are left, with
# their line map entries. Returns how many characters went.
function Limit-FeedLength {
    param($Box)
    if ($Box.TextLength -le 262144) { return 0 }
    $t = $Box.Text
    $nl = $t.IndexOf("`n", [Math]::Max(0, $t.Length - 196608 - 1))
    if ($nl -lt 0) { return 0 }
    $cut = $nl + 1
    $pre = $t.Substring(0, $cut)
    $lines = $pre.Length - $pre.Replace("`n", '').Length
    $readOnly = $Box.ReadOnly; $Box.ReadOnly = $false
    try { $Box.Select(0, $cut); $Box.SelectedText = '' } finally { $Box.ReadOnly = $readOnly }
    $script:feedLineMap.RemoveRange(0, [Math]::Min($lines, $script:feedLineMap.Count))
    if ($script:feedPartialStart -ge 0) { $script:feedPartialStart = [Math]::Max(0, $script:feedPartialStart - $cut) }
    return $cut
}

# Removes the ongoing line (with the line break before it) and its map entry.
function Remove-FeedPartial {
    param($Box)
    $start = $script:feedPartialStart
    $script:feedPartialStart = -1
    if ($null -eq $Box -or $Box.IsDisposed -or $start -lt 0 -or $start -ge $Box.TextLength) { return }
    $readOnly = $Box.ReadOnly; $Box.ReadOnly = $false
    try { $Box.Select($start, $Box.TextLength - $start); $Box.SelectedText = '' } finally { $Box.ReadOnly = $readOnly }
    if ($null -ne $script:feedLineMap -and $script:feedLineMap.Count -gt 0) { $script:feedLineMap.RemoveAt($script:feedLineMap.Count - 1) }
}

function Get-LangCode($Combo) {
    switch ("$($Combo.SelectedItem)") {
        'Taglish'            { 'taglish' }
        'Tagalog'            { 'tl' }
        'Auto'               { 'auto' }
        'Taglish (Tagalog + English)' { 'taglish' }
        'English'            { 'en' }
        'Filipino / Tagalog' { 'tl' }
        'Spanish'            { 'es' }
        'Japanese'           { 'ja' }
        'Chinese'            { 'zh' }
        'Korean'             { 'ko' }
        default              { 'auto' }
    }
}

function Get-SelectedModel($Combo) {
    if ($null -eq $Combo -or $Combo.SelectedIndex -lt 0) { return $null }
    $catalog = @($script:ModelCatalog)
    $index = $Combo.SelectedIndex
    # The realtime combo lists Small first: its Tag maps combo position -> catalog index.
    if ($Combo.Tag -is [int[]]) {
        if ($index -ge $Combo.Tag.Length) { return $null }
        $index = $Combo.Tag[$index]
    }
    if ($index -ge $catalog.Count) { return $null }
    return $catalog[$index]
}

# English-only models cannot auto-detect; asking them to would degrade output.
# whisper-cli has no Taglish mode: it is Tagalog (tl) there.
function Resolve-Language {
    param($Model, [string]$Requested)
    if ($null -ne $Model -and $Model.IsEnglishOnly) { return 'en' }
    if ($Requested -eq 'taglish') { return 'tl' }
    return $Requested
}

# The language whisper-cli gets for the final pass and the fallback chunks:
# the language the live session locked, else the one selected in the combo.
function Get-FinalPassLanguage {
    param($Model, [string]$Locked, [string]$Selected)
    $requested = if (-not [string]::IsNullOrWhiteSpace($Locked)) { $Locked } else { $Selected }
    return (Resolve-Language -Model $Model -Requested $requested)
}

function Build-WhisperArgs {
    param(
        [string]$ModelPath, [string]$AudioPath, [string]$OutBase, [string]$Lang,
        [string]$Prompt, [int]$Threads, [switch]$Realtime, [switch]$ShowProgress
    )
    $a = New-Object System.Collections.ArrayList
    [void]$a.Add('-m');  [void]$a.Add((ConvertTo-CmdArg $ModelPath))
    [void]$a.Add('-f');  [void]$a.Add((ConvertTo-CmdArg $AudioPath))
    [void]$a.Add('-of'); [void]$a.Add((ConvertTo-CmdArg $OutBase))
    [void]$a.Add('-t');  [void]$a.Add($Threads)
    [void]$a.Add('-l');  [void]$a.Add($Lang)
    if ($Realtime) {
        # Greedy decode keeps up with the 4 s chunk cadence.
        [void]$a.Add('-bo'); [void]$a.Add('1')
        [void]$a.Add('-bs'); [void]$a.Add('1')
        [void]$a.Add('-nt')
        [void]$a.Add('-otxt')
    } else {
        [void]$a.Add('-bo'); [void]$a.Add('5')
        [void]$a.Add('-bs'); [void]$a.Add('5')
        [void]$a.Add('-et'); [void]$a.Add('2.4')
        [void]$a.Add('-lpt'); [void]$a.Add('-1.0')
        # -ojf, not -oj: only the full form emits per-token confidence, which
        # the vocabulary correction and uncertainty marking depend on.
        [void]$a.Add('-ojf')
    }
    if ($ShowProgress) { [void]$a.Add('-pp') }
    if (-not [string]::IsNullOrWhiteSpace($Prompt)) {
        $clean = ($Prompt -replace '[\r\n]+', ' ').Trim()
        if ($clean.Length -gt 800) { $clean = $clean.Substring(0, 800) }
        [void]$a.Add('--prompt'); [void]$a.Add((ConvertTo-CmdArg $clean))
        [void]$a.Add('--carry-initial-prompt')
    }
    return ($a -join ' ')
}

# ==============================================================================
#  LIVE ENGINE (resident whisper-server)
# ==============================================================================
# whisper-server.exe stays loaded for the whole recording and the C#
# LiveTranscriber streams utterances to it on its own thread. PowerShell only
# polls: $liveEngineTimer runs Step-LiveEngine (server state machine) and
# $feedTimer runs Update-LiveFeed. No scriptblock is attached to any event that
# fires off the UI thread, and no tick blocks the UI for more than ~250 ms.

function Get-FreeLoopbackPort {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    try { $listener.Start(); return [int]$listener.LocalEndpoint.Port }
    finally { $listener.Stop() }
}

# Language is per request (LiveOptions.LanguageMode), so the server gets none.
function Get-LiveServerArgs {
    param([string]$ModelPath, [string]$VadPath, [int]$Port, [int]$Threads)
    return ('-m {0} --host 127.0.0.1 --port {1} -t {2} -bs 1 -bo 1 -vm {3} -nlp' -f (ConvertTo-CmdArg $ModelPath), $Port, $Threads, (ConvertTo-CmdArg $VadPath))
}

# whisper-server only opens its listener once the model has loaded. An HTTP probe
# of a closed loopback port costs the full timeout (~220 ms) on Windows, so the
# TCP listener table (~1 ms) gates the /health probe.
function Test-LoopbackListening {
    param([int]$Port)
    try {
        foreach ($ep in [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
            if ($ep.Port -eq $Port) { return $true }
        }
        return $false
    } catch { return $true }
}

function Get-LiveLanguageMode {
    param($Model, [string]$Language)
    if ($null -ne $Model -and $Model.IsEnglishOnly) { return 'en' }
    if ([string]::IsNullOrWhiteSpace($Language)) { return 'auto' }
    return $Language.Trim().ToLowerInvariant()
}

# The label shown before the transcriber reports its own (same wording as LiveTranscriber).
function Get-LiveLanguageLabel {
    param([string]$Mode)
    $names = @{ en = 'English'; tl = 'Filipino'; es = 'Spanish'; ja = 'Japanese'; zh = 'Chinese'; ko = 'Korean' }
    if ($Mode -eq 'auto' -or [string]::IsNullOrEmpty($Mode)) { return 'auto-detecting' }
    if ($Mode -eq 'taglish') { return 'Taglish (tl)' }
    $name = if ($names.ContainsKey($Mode)) { $names[$Mode] } else { $Mode }
    return "$name ($Mode)"
}

# The live language as the stream caption shows it (Ruling 28: Title Case). The store keeps the
# engine's own label ('auto-detecting', 'Taglish (tl) . auto') for status.json, MCP and Copy for AI.
function Get-LanguageCaption {
    param([string]$Label)
    $t = [string]$Label
    if ($t -ceq 'auto-detecting') { return 'Auto-Detecting' }
    if ($t.EndsWith(' auto')) { return $t.Substring(0, $t.Length - 4) + 'Auto' }
    return $t
}

# $cmbLang changed: push it to the live engine (server mode), or to the chunk path (fallback).
function Update-LiveLanguage {
    $mode = Get-LiveLanguageMode -Model $script:liveModel -Language (Get-LangCode $cmbLang)
    $t = $script:liveTranscriber
    if ($null -ne $t) {
        try { $t.SetLanguageMode($mode) } catch { }
        return
    }
    if ($script:liveEngine -eq 'fallback') {
        # The user's choice replaces the language locked before the fallback.
        $script:liveLockedLanguage = $null
    }
    $script:liveLanguageMode = $mode
}

function Get-LiveModelName {
    param($Model)
    if ($null -eq $Model) { return '' }
    return (([string]$Model.File) -replace '^ggml-', '' -replace '\.bin$', '')
}

# Ruling 32 F2: a model as the status lines show it, 'Medium (Multilingual) - 1463 MB' (the combo
# items keep their wider '  -  ').
function Get-ModelStatusText {
    param($Model)
    if ($null -eq $Model) { return '' }
    return (([string]$Model.Display) -replace '\s+-\s+', ' - ')
}

# Live v2 5.1.4: whisper-server threads. A LiveThreads setting of 4-12 is used as
# is (never more than the logical CPUs); anything else is auto.
function Get-LiveServerThreads {
    param([int]$Threads, [int]$Setting)
    if ($Setting -ge 4 -and $Setting -le 12) { return [int][Math]::Min($Setting, [Environment]::ProcessorCount) }
    return [int][Math]::Max(1, [Math]::Min([int]$script:LiveThreadsAutoCap, $Threads))
}

# Live v2 5.1.1: the realtime combo lists multilingual Small first, then the rest
# in catalog order. The result is the combo position -> catalog index map.
function Get-LiveModelOrder {
    param($Catalog)
    $cat = @(); if ($null -ne $Catalog) { $cat = @($Catalog) }
    $order = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt $cat.Count; $i++) { if ($cat[$i].File -eq 'ggml-small.bin') { $order.Add($i) } }
    for ($i = 0; $i -lt $cat.Count; $i++) { if ($cat[$i].File -ne 'ggml-small.bin') { $order.Add($i) } }
    return , [int[]]$order.ToArray()
}

function Get-LiveModelLabel {
    param($Model)
    if ($null -eq $Model) { return '' }
    $text = [string]$Model.Display
    if ($Model.File -eq 'ggml-small.bin') { return $text + ' (Recommended for Live)' }
    if ([int]$Model.Rank -ge 3) { return $text + ' (Slow on PC)' }
    return $text
}

# 'ggml-medium.bin' -> 'Medium', 'ggml-large-v3.bin' -> 'Large-v3' (as Get-ModelCatalog names them).
function Get-ModelPrettyName {
    param($Model)
    if ($null -eq $Model) { return '' }
    $base = ([string]$Model.File) -replace '^ggml-', '' -replace '\.bin$', '' -replace '\.en$', ''
    if (-not $base) { return '' }
    return $base.Substring(0, 1).ToUpper() + $base.Substring(1)
}

# The Small entry to offer instead of a realtime model bigger than Small, or $null.
function Get-SmallSuggestion {
    param($LiveModel, $Catalog, [string]$Answer)
    if ($null -eq $LiveModel -or [int]$LiveModel.Rank -le 2 -or $Answer -ne '') { return $null }
    foreach ($m in @($Catalog)) { if ($m.File -eq 'ggml-small.bin') { return $m } }
    return $null
}

# Asked once, at Record start, when the realtime model is bigger than Small and
# Small is installed. The final model is never touched.
function Invoke-SmallSuggestion {
    $live = Get-SelectedModel $cmbLiveModel
    $small = Get-SmallSuggestion -LiveModel $live -Catalog $script:ModelCatalog -Answer ([string]$script:Settings.SmallPromptAnswer)
    if ($null -eq $small) { return }
    $final = Get-ModelPrettyName (Get-SelectedModel $cmbFinalModel)
    if (-not $final) { $final = Get-ModelPrettyName $live }
    $text = '{0} is slow for live on this PC. Use Small for live? ({1} still makes the final transcript.)' -f (Get-ModelPrettyName $live), $final
    $answer = Show-AppPrompt -Id 'small-suggest' -Text $text -Buttons @('Yes', 'No')
    if ($answer -eq 'Yes') {
        $catalog = @($script:ModelCatalog); $catIndex = -1
        for ($i = 0; $i -lt $catalog.Count; $i++) { if ($catalog[$i].File -eq $small.File) { $catIndex = $i; break } }
        $pos =if ($cmbLiveModel.Tag -is [int[]]) { [Array]::IndexOf($cmbLiveModel.Tag, $catIndex) } else { $catIndex }
        if ($pos -ge 0) { $cmbLiveModel.SelectedIndex = $pos }
        $script:Settings.LiveModel = 'ggml-small.bin'
        $script:Settings.SmallPromptAnswer = 'yes'
        Export-AppSettings
    } elseif ($answer -eq 'No') {
        $script:Settings.SmallPromptAnswer = 'no'
        Export-AppSettings
    }
}

# Every modal the app raises by itself goes through here. A preset answer in
# $script:PromptAnswers (an array is used in order; its last answer repeats)
# answers without showing anything. Returns the clicked button text, or $null
# when the window was closed. -LinkText/-LinkUrl add a link under the text that
# opens the page in the browser and leaves the prompt open and unanswered.
function Show-AppPrompt {
    param([string]$Id, [string]$Text, [string[]]$Buttons, [string]$LinkText = '', [string]$LinkUrl = '')
    if ($null -eq $script:PromptLog) { $script:PromptLog = New-Object System.Collections.ArrayList }
    [void]$script:PromptLog.Add($Id)
    $answers = $script:PromptAnswers
    if ($null -ne $answers -and $answers.ContainsKey($Id)) {
        $preset = $answers[$Id]
        if ($preset -is [array]) {
            if ($preset.Count -eq 0) { return $null }
            if ($preset.Count -gt 1) { $answers[$Id] = @($preset[1..($preset.Count - 1)]) }
            return $preset[0]
        }
        return $preset
    }
    $dlg = New-AppPromptForm -Text $Text -Buttons $Buttons -LinkText $LinkText -LinkUrl $LinkUrl
    try {
        $result = $dlg.ShowDialog($form)
        if ($result -eq [System.Windows.Forms.DialogResult]::OK -and $dlg.Tag -is [string]) { return [string]$dlg.Tag }
        return $null
    } finally { $dlg.Dispose() }
}

# Opens a web page in the default browser. Only a click on a link calls it, never the app by itself.
function Open-AppLink {
    param([string]$Url)
    if ($Url) { Start-Process $Url }
}

# The prompt window, unshown: 520 logical px wide, a wrapping label whose height
# follows the text, the optional link under it, and the buttons in order,
# right-aligned under that.
function New-AppPromptForm {
    param([string]$Text, [string[]]$Buttons, [string]$LinkText = '', [string]$LinkUrl = '')
    $pad = 16; $width = 520; $textWidth = $width - 2 * $pad; $buttonHeight = 30; $gap = 8
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.SuspendLayout()
    $dlg.AutoScaleDimensions = [System.Drawing.SizeF]::new(96, 96)
    $dlg.AutoScaleMode = 'Dpi'
    $dlg.Text = 'AI Transcriber Studio'
    $dlg.FormBorderStyle = 'FixedDialog'; $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterParent'; $dlg.ShowInTaskbar = $false
    if ($FontUI) { $dlg.Font = $FontUI }
    # Text is measured in device pixels; the bounds below are logical (96 dpi)
    # and the form scales them at the real DPI.
    $k = 1.0
    $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
    try { if ($g.DpiY -gt 0) { $k = $g.DpiY / 96.0 } } finally { $g.Dispose() }
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.AutoSize = $false
    $lbl.Text = $Text
    $dlg.Controls.Add($lbl)
    $pref = $lbl.GetPreferredSize([System.Drawing.Size]::new([int][Math]::Floor($textWidth * $k), 0))
    $lblHeight = [int][Math]::Ceiling($pref.Height / $k) + 4
    # PreferredSize wraps at the label width. The height cap is not 0: a 0 height
    # in MaximumSize clamps the label to 0 px when the form scales.
    $lbl.MaximumSize = [System.Drawing.Size]::new($textWidth, 4096)
    $lbl.Bounds = [System.Drawing.Rectangle]::new($pad, $pad, $textWidth, $lblHeight)
    $top = $pad + $lblHeight + $pad
    if ($LinkText -and $LinkUrl) {
        # A link, not a button: it has no DialogResult, so the prompt stays open and unanswered.
        $lnk = New-Object System.Windows.Forms.LinkLabel
        $lnk.AutoSize = $false
        $lnk.UseMnemonic = $false
        $lnk.Text = $LinkText
        $lnk.Tag = $LinkUrl
        $lnk.TabStop = $true
        $dlg.Controls.Add($lnk)
        $linkPref = $lnk.GetPreferredSize([System.Drawing.Size]::Empty)
        $linkW = [Math]::Min($textWidth, [int][Math]::Ceiling($linkPref.Width / $k) + 4)
        $linkH = [int][Math]::Ceiling($linkPref.Height / $k) + 4
        $lnk.Bounds = [System.Drawing.Rectangle]::new($pad, $pad + $lblHeight + $gap, $linkW, $linkH)
        $lnk.Add_LinkClicked({ param($s, $e) try { Open-AppLink ([string]$s.Tag) } catch { } })
        $top = $lnk.Bottom + $pad
    }
    $made = @()
    foreach ($label in @($Buttons)) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $label
        $b.UseVisualStyleBackColor = $true
        $b.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $b.Add_Click({ $this.FindForm().Tag = $this.Text })
        $dlg.Controls.Add($b)
        $textPx = [System.Windows.Forms.TextRenderer]::MeasureText($label, $b.Font).Width
        $b.Width = [Math]::Max(88, [int][Math]::Ceiling($textPx / $k) + 24)
        $made += $b
    }
    $x = $width - $pad
    foreach ($b in $made) { $x -= $b.Width + $gap }
    $x += $gap
    foreach ($b in $made) {
        $b.Bounds = [System.Drawing.Rectangle]::new($x, $top, $b.Width, $buttonHeight)
        $x += $b.Width + $gap
    }
    $dlg.ClientSize = [System.Drawing.Size]::new($width, $top + $buttonHeight + $pad)
    if ($made.Count -gt 0) { $dlg.ActiveControl = $made[0] }
    $dlg.ResumeLayout($false)
    return $dlg
}

# While the model loads with no transcriber yet: all the audio since the point the local engine will
# start from (sample 0, or the Cloud fallback's resume point), never below 0.
function Get-LiveLoadingSeconds {
    $s = ([long][AudioEngine.CoreAudio]::RecordedSamples - [long]$script:liveResumeSample) / 16000.0
    if ($s -gt 0) { return $s }
    return 0.0
}

function Get-LiveDelaySeconds {
    $t = $script:liveTranscriber
    if ($null -ne $t) { try { return [double]$t.DelaySeconds } catch { return 0.0 } }
    if ($script:liveEngine -eq 'server' -and $script:liveEngineState -eq 'loading') { return Get-LiveLoadingSeconds }
    return 0.0
}

# Spec 5.2 lag (not v1 delay): the same three states as Get-LiveDelaySeconds.
function Get-LiveLagSeconds {
    $t = $script:liveTranscriber
    if ($null -ne $t) { try { return [double]$t.LagSeconds } catch { return 0.0 } }
    if ($script:liveEngine -eq 'server' -and $script:liveEngineState -eq 'loading') { return Get-LiveLoadingSeconds }
    return 0.0
}

# Spec 5.2 pill text: 'Live 1.8 s'; Cloud shows '0.9 s', or with a cost '0.9 s ~$0.03' (separated by a
# middle dot). Ruling 19: the Cloud caption has no engine word (Get-LagPillTip and the stream label name it).
function Get-LagPillText {
    param([ValidateSet('local', 'cloud')][string]$Engine, [double]$Lag, [double]$CostUsd)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $dot = ' ' + [char]0xB7 + ' '
    $text = $Lag.ToString('0.0', $inv) + ' s'
    if ($Engine -ne 'cloud') { $text = 'Live' + $dot + $text }
    if ($PSBoundParameters.ContainsKey('CostUsd')) { $text += $dot + '~$' + $CostUsd.ToString('0.00', $inv) }
    return $text
}

# The lag pill's tooltip, which names the engine its caption leaves out.
function Get-LagPillTip {
    param([ValidateSet('local', 'cloud')][string]$Engine)
    if ($Engine -eq 'cloud') { return 'Cloud (Soniox): Transcript Lag and Running Cost Estimate' }
    return 'Live Transcript Lag'
}

function Set-LagPillTip {
    param([string]$Engine)
    if ($null -eq $pillLag -or $null -eq $tipControlBar) { return }
    $tip = Get-LagPillTip $Engine
    if ($tipControlBar.GetToolTip($pillLag) -ne $tip) { $tipControlBar.SetToolTip($pillLag, $tip) }
}

# Spec 5.2 banner text and its fix. Action 'small' offers the switch to Small, 'settings' opens
# Settings (Task 17), '' has no button. While Cloud runs, the realtime model and the Cloud
# suggestion do not apply.
function Get-LagBannerText {
    param([double]$Lag, [int]$ModelRank, [bool]$SmallInstalled, [bool]$CloudKeyPresent,
          [ValidateSet('local', 'cloud')][string]$Engine = 'local')
    $x = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0}', $Lag)
    if ($Engine -eq 'cloud') {
        return @{ Text = "Cloud is falling behind ($x s). The connection to Soniox is slow; the app switches to Local if it drops."; Action = ''; ButtonText = '' }
    }
    $head = "Live is falling behind ($x s). "
    if ($ModelRank -gt 2) {
        $text = $head + 'The model is too heavy for this PC.'
        if ($SmallInstalled) { return @{ Text = $text; Action = 'small'; ButtonText = 'Switch to Small Now' } }
        return @{ Text = $text + ' Download Small in Models after the recording.'; Action = ''; ButtonText = '' }
    }
    if ($CloudKeyPresent) {
        return @{ Text = $head + 'You can use Cloud (paid) for the next recording.'; Action = 'settings'; ButtonText = 'Open Settings' }
    }
    return @{ Text = $head + 'Close other heavy apps, or lower Live Threads.'; Action = ''; ButtonText = '' }
}

function Update-LagPill {
    param([double]$Lag)
    if ($null -eq $pillLag) { return }
    if ($script:liveEngine -eq 'cloud') {
        # Spec 5.3: while Cloud records, the pill (its "Cloud" label) also shows the running cost estimate.
        $streamed = 0.0
        $t = $script:liveTranscriber
        if ($null -ne $t) { try { $streamed = [double]$t.StreamedSeconds } catch { $streamed = 0.0 } }
        $caption = Get-LagPillText -Engine 'cloud' -Lag $Lag -CostUsd (([double]$script:cloudStreamedSeconds + $streamed) * 0.12 / 3600)
    } else {
        $caption = Get-LagPillText -Engine 'local' -Lag $Lag
    }
    $tone = [AudioEngine.LagWarning]::Tone($Lag)
    if ($pillLag.Caption -ne $caption -or $pillLag.Tone -ne $tone) { Set-Pill $pillLag $caption $tone }
    Set-LagPillTip $(if ($script:liveEngine -eq 'cloud') { 'cloud' } else { 'local' })
}

# The banner: mode 'lag' (spec 5.2), 'offer' (a yes/no offer, Task 14) or 'notice' (a message with only x,
# Task 23; a lag 'hide' leaves it up). A button with no text is hidden.
function Show-Banner {
    param([ValidateSet('lag', 'offer', 'notice')][string]$Mode, [string]$Text, [string]$Action = '', [string]$ButtonText = '', [string]$AltText = '')
    $script:bannerMode = $Mode
    $script:bannerAction = $Action
    $lblBanner.Text = $Text
    $btnBannerAction.Text = if ($Mode -eq 'offer' -or $Action) { $ButtonText } else { '' }
    $btnBannerAlt.Text = if ($Mode -eq 'offer') { $AltText } else { '' }
    foreach ($b in @($btnBannerAction, $btnBannerAlt)) { $b.Visible = [bool]$b.Text; $b.Invalidate() }
    Set-FeedBanner $true
}

function Hide-Banner {
    $script:bannerMode = ''
    $script:bannerAction = ''
    Set-FeedBanner $false
}

# x: a lag banner is dismissed (hidden for 5 minutes unless lag gets 15 s worse); an offer just closes.
function Close-Banner {
    param([double]$Lag = (Get-LiveLagSeconds),
          [long]$NowMs = $(if ($null -ne $script:lagClock) { $script:lagClock.ElapsedMilliseconds } else { 0 }))
    if ($script:bannerMode -eq 'lag') {
        if ($null -ne $script:lagWarning) { $script:lagWarning.Dismiss($Lag, $NowMs) }
        Add-LiveMetricNote 'warning dismissed'
    } elseif ($script:bannerMode -eq 'offer') {
        Clear-RecoveryOffers   # not now: offered again at the next start
    }
    Hide-Banner
}

# A live-metrics.csv note. Before the transcriber exists (the first model load) the note waits
# and Set-LiveEngineReady hands it over; on the fallback engine there is no CSV, so it is dropped.
function Add-LiveMetricNote {
    param([string]$Note)
    $t = $script:liveTranscriber
    if ($null -ne $t) { try { $t.NoteMetric($Note) } catch { } }
    elseif ($script:liveEngine -eq 'server') { $script:livePendingNotes = @(@($script:livePendingNotes) + $Note) }
}

# The banner's action button. 'settings' opens Settings at the Live engine section.
# In offer mode it is the startup offer's Yes.
function Invoke-BannerAction {
    if ($script:bannerMode -eq 'offer') { Invoke-RecoveryOfferAnswer -Answer 'yes'; return }
    if ($script:bannerMode -ne 'lag') { return }
    if ($script:bannerAction -eq 'small') {
        $lag = Get-LiveLagSeconds
        if (Switch-LiveModelNow) {
            # The new server first catches up on the backlog; give it the 5 minutes x gives.
            if ($null -ne $script:lagWarning -and $null -ne $script:lagClock) { $script:lagWarning.Dismiss($lag, $script:lagClock.ElapsedMilliseconds) }
            Hide-Banner
        } else {
            # Refused (the engine fell back, or Small is gone): keep the text, drop the dead button.
            Show-Banner -Mode 'lag' -Text $lblBanner.Text
        }
    } elseif ($script:bannerAction -eq 'settings') {
        Show-SettingsPanel -Section 'engine'
    }
}

# One step of the spec 5.2 warning (from Update-LiveFeed, on $script:lagClock). Never overwrites an offer.
function Step-LagWarning {
    param([double]$Lag, [long]$NowMs)
    if ($null -eq $script:lagWarning) { $script:lagWarning = New-Object AudioEngine.LagWarning }
    $r = $script:lagWarning.Update($Lag, $NowMs)
    if (-not $r -or $script:bannerMode -eq 'offer') { return }
    if ($r -eq 'show') {
        $smallInstalled = @(@($script:ModelCatalog) | Where-Object { $null -ne $_ -and $_.File -eq 'ggml-small.bin' }).Count -gt 0
        $rank = if ($null -ne $script:liveModel) { [int]$script:liveModel.Rank } else { 0 }
        $engine = if ($script:liveEngine -eq 'cloud') { 'cloud' } else { 'local' }
        $b = Get-LagBannerText -Lag $Lag -ModelRank $rank -SmallInstalled $smallInstalled -CloudKeyPresent (Get-CloudKeyPresent) -Engine $engine
        Show-Banner -Mode 'lag' -Text $b.Text -Action $b.Action -ButtonText $b.ButtonText
        Add-LiveMetricNote ([string]::Format([Globalization.CultureInfo]::InvariantCulture, 'warning shown; lag {0:0} s', $Lag))
    } elseif ($r -eq 'hide') {
        if ($script:bannerMode -eq 'lag') { Hide-Banner }
        Add-LiveMetricNote 'warning hidden'
    }
}

# Record start: a fresh warning and clock, the lag pill on, and any banner (an offer too) cleared.
function Reset-LagWarning {
    $script:lagWarning = New-Object AudioEngine.LagWarning
    $script:lagClock = [Diagnostics.Stopwatch]::StartNew()
    # An offer never covers a recording (so Step-LagWarning never skips a 'show' for one).
    Clear-RecoveryOffers
    if ($script:bannerMode) { Hide-Banner }
    if ($null -ne $pillLag) {
        Set-Pill $pillLag (Get-LagPillText -Engine 'local' -Lag 0) 'ok'
        Set-LagPillTip 'local'
        $pillLag.Visible = $true
    }
}

# Capture stopped: the lag pill and a lag banner go away.
function Stop-LagWarning {
    $script:lagClock = $null
    if ($script:bannerMode -eq 'lag') { Hide-Banner }
    if ($null -ne $pillLag) { $pillLag.Visible = $false }
}

# Spec 5.3 step 5: written when the drain did not finish before the server was killed.
function Get-LiveEndNote {
    param($Store)
    $when = $Store.Info.StartLocal
    $lines = $Store.Lines()
    if ($lines.Length -gt 0) { $when = $lines[$lines.Length - 1].WallClock }
    return ('The live transcript ends at {0}; the final transcript has everything.' -f $when.ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture))
}

# Spec 5.5: the PowerShell twin of LiveSession.MasterWavPath (src\LiveSession.cs), same rule.
# 1. status.json masterWav, when it is a rooted local .wav (no \\?\, \\.\ or \\ prefix) in the session
#    folder's parent and exists (Save here writes the moved name there);
# 2. else the sibling named from the folder: Recording_<stamp>_live -> Recording_<stamp>.wav,
#    <name> - Live -> <name>.wav, when it exists;
# 3. else $null.
function Get-SessionMasterWav {
    param([string]$SessionDir)
    if ([string]::IsNullOrEmpty($SessionDir)) { return $null }
    try {
        $dir = $SessionDir.TrimEnd('\', '/')
        $name = [IO.Path]::GetFileName($dir)
        $parent = [IO.Path]::GetDirectoryName($dir)
    } catch { return $null }
    if ([string]::IsNullOrEmpty($parent)) { return $null }
    $wav = ''
    try {
        $fs = New-Object IO.FileStream(([IO.Path]::Combine($dir, 'status.json')), [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]'ReadWrite, Delete'))
        try { $text = (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Dispose() }
        $wav = [string](($text | ConvertFrom-Json).masterWav)
    } catch { $wav = '' }
    if ($wav -and $wav.EndsWith('.wav', [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::IsPathRooted($wav) -and
        -not $wav.StartsWith('\\', [StringComparison]::Ordinal) -and -not $wav.StartsWith('//', [StringComparison]::Ordinal)) {
        try {
            $full = [IO.Path]::GetFullPath($wav)
            $wavDir = [IO.Path]::GetDirectoryName($full)
            $parentFull = [IO.Path]::GetFullPath($parent).TrimEnd('\', '/')
            if (-not $full.StartsWith('\\', [StringComparison]::Ordinal) -and $wavDir -and
                [string]::Equals($wavDir.TrimEnd('\', '/'), $parentFull, [StringComparison]::OrdinalIgnoreCase) -and [IO.File]::Exists($full)) { return $full }
        } catch { }
    }
    $base = $null
    if ($name.EndsWith('_live', [StringComparison]::OrdinalIgnoreCase)) { $base = $name.Substring(0, $name.Length - 5) }
    elseif ($name.EndsWith(' - Live', [StringComparison]::OrdinalIgnoreCase)) { $base = $name.Substring(0, $name.Length - 7) }
    if ($null -eq $base) { return $null }
    $derived = [IO.Path]::Combine($parent, $base + '.wav')
    if ([IO.File]::Exists($derived)) { return $derived }
    return $null
}

# Spec 5.5: after a move, the final transcript's "Master audio  : <old wav>" header line names the
# new WAV. Only that line changes: the BOM, the line endings and every other byte stay. Temp file
# in the same folder, then File.Replace. $false when the file or the line is not there.
function Update-TranscriptHeaderPaths {
    param([string]$Path, [string]$OldWav, [string]$NewWav)
    if ([string]::IsNullOrEmpty($Path) -or [string]::IsNullOrEmpty($OldWav) -or [string]::IsNullOrEmpty($NewWav)) { return $false }
    if (-not [IO.File]::Exists($Path)) { return $false }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $skip = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $skip = 3 }
    $enc = New-Object Text.UTF8Encoding($false)
    $text = $enc.GetString($bytes, $skip, $bytes.Length - $skip)
    $re = New-Object Text.RegularExpressions.Regex(('(?m)^' + [regex]::Escape('Master audio  : ' + $OldWav) + '(?=\r?$)'))
    if (-not $re.IsMatch($text)) { return $false }
    $text = $re.Replace($text, ('Master audio  : ' + $NewWav).Replace('$', '$$'), 1)
    $body = $enc.GetBytes($text)
    $out = New-Object byte[] ($skip + $body.Length)
    if ($skip) { [Array]::Copy($bytes, 0, $out, 0, 3) }
    [Array]::Copy($body, 0, $out, $skip, $body.Length)
    $temp = [IO.Path]::Combine([IO.Path]::GetDirectoryName($Path), ('.' + [IO.Path]::GetFileName($Path) + '.' + [guid]::NewGuid().ToString('N') + '.tmp'))
    try {
        [IO.File]::WriteAllBytes($temp, $out)
        [IO.File]::Replace($temp, $Path, [NullString]::Value)   # a plain $null becomes '' and throws
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    return $true
}

# Keeps the tail of the server's console output for diagnostics.
$script:liveServerLog = ''
function Read-LiveServerLog {
    $srv = $script:liveServer
    if ($null -eq $srv) { return }
    try {
        $text = [string]$srv.DrainError() + [string]$srv.DrainOutput()
        if ($text) {
            $log = [string]$script:liveServerLog + $text
            if ($log.Length -gt 4096) { $log = $log.Substring($log.Length - 4096) }
            $script:liveServerLog = $log
        }
    } catch { }
}

function Get-LiveServerLogTail {
    $last = @(([string]$script:liveServerLog -split "`r?`n") | Where-Object { $_.Trim() }) | Select-Object -Last 1
    if ($last) { return ' Last server output: ' + $last.Trim() }
    return ''
}

function Remove-LiveServer {
    $srv = $script:liveServer
    $script:liveServer = $null
    if ($null -eq $srv) { return }
    try { $srv.Kill() } catch { }
    try { $srv.WaitForExit(2000) } catch { }
    try { [void]$script:childProcs.Remove($srv) } catch { }
    try { $srv.Dispose() } catch { }
}

function Start-LiveServerAttempt {
    Remove-LiveServer
    $script:liveServerAttemptsLeft--
    $previous = $script:liveServerPort
    $port = Get-FreeLoopbackPort
    for ($i = 0; $i -lt 5 -and $port -eq $previous; $i++) { $port = Get-FreeLoopbackPort }
    $script:liveServerPort = $port
    $script:liveClient = New-Object AudioEngine.WhisperServerClient(('http://127.0.0.1:' + $port), 30000)
    $script:liveServerClock = [Diagnostics.Stopwatch]::StartNew()
    $script:liveEngineState = 'loading'
    $exe = Join-Path $WhisperDir 'whisper-server.exe'
    $serverArgs = Get-LiveServerArgs -ModelPath $script:liveModel.Path -VadPath (Join-Path $WhisperDir $script:LiveVadFile) `
                                     -Port $port -Threads (Get-LiveServerThreads -Threads $script:Threads -Setting ([int]$script:Settings['LiveThreads']))
    try { $script:liveServer = Start-Child -FilePath $exe -Arguments $serverArgs -Redirect }
    catch { $script:liveServer = $null; $script:liveServerLog = [string]$script:liveServerLog + "`n" + $_.Exception.Message }
}

# Called once the server answers /health. The transcriber is created only once
# per recording (once more after a Cloud fallback); it reads from absolute sample
# $script:liveResumeSample (0, or the first sample Cloud had not made final), so the
# backlog captured while the model loaded is transcribed first. After a restart
# only the endpoint changes.
function Set-LiveEngineReady {
    $script:liveEngineState = 'ready'
    if ($null -eq $script:liveGate) { $script:liveGate = New-Object AudioEngine.LiveBackendGate($script:liveClient) }
    else {
        # Restart: failures against the dead server must not count toward the fallback on the new one.
        if ($null -ne $script:liveTranscriber) { try { $script:liveTranscriber.ResetFailures() } catch { } }
        $script:liveGate.SetInner($script:liveClient)
    }
    if ($null -eq $script:liveTranscriber) {
        $o = New-Object AudioEngine.LiveOptions
        $o.LanguageMode = $script:liveLanguageMode
        $o.Vocabulary = $script:liveVocabulary
        $o.StartLocal = $script:liveStore.Info.StartLocal
        $o.StartSample = [long]$script:liveResumeSample
        $o.MetricsCsvPath = Join-Path $script:liveSessionDir 'live-metrics.csv'
        $audio = New-Object AudioEngine.CoreAudioLiveAudio
        $t = New-Object AudioEngine.LiveTranscriber($audio, $script:liveGate, $script:liveStore, $o)
        $t.Start()
        $script:liveTranscriber = $t
        foreach ($n in @($script:livePendingNotes)) { if ($null -ne $n) { try { $t.NoteMetric([string]$n) } catch { } } }
        $script:livePendingNotes = @()
    }
    if ($null -ne $pillLive -and $pillLive.Caption -eq 'Loading') { Set-Pill $pillLive 'Recording' 'rec' }
}

# Spec 5.10: the per-chunk whisper-cli path in $liveTimer takes over.
function Switch-LiveFallback {
    param([string]$Reason)
    if ($null -ne $liveEngineTimer) { $liveEngineTimer.Stop() }
    $t = $script:liveTranscriber
    $script:liveTranscriber = $null
    if ($null -ne $t) {
        try { $script:liveLockedLanguage = $t.LockedLanguage } catch { }
        # Stop first: once it returns, the transcriber no longer writes to the store,
        # so releasing the gate cannot turn queued utterances into failure lines.
        try { [void]$t.Stop(0) } catch { }
    }
    if ($null -ne $script:liveGate) { $script:liveGate.Close() }
    $script:liveGate = $null
    Remove-LiveServer
    $script:liveClient = $null
    if ($null -ne $t) { try { $t.Dispose() } catch { } }
    $script:liveEngine = 'fallback'
    $script:liveEngineState = 'fallback'
    if ($null -ne $script:liveStore) { try { $script:liveStore.Info.Engine = 'fallback' } catch { } }
    if ($null -ne $lblStreamInfo) { Set-FitText $lblStreamInfo 'Live Engine: Basic (Slower)' $tipControlBar; $lblStreamInfo.ForeColor = $Theme.InkMuted }
    if ($null -ne $pillLive -and $pillLive.Caption -eq 'Loading') { Set-Pill $pillLive 'Recording' 'rec' }
    if ($Reason) { Add-Line $txtLiveFeed ('[Warning] Live Engine: Basic (Slower). ' + $Reason) }
}

# Spec 5.3 connection loss: the Cloud engine has given up (3 failed reconnects, 20 s without a
# connection, or Soniox refused the key or the account). The local whisper-server engine takes over
# for the rest of the recording, from the first sample Cloud had not made final, so no audio is lost
# and none is transcribed twice. If the server cannot start, the usual chain applies (one more
# attempt, then Switch-LiveFallback). The seconds Cloud streamed are kept for the cost estimate.
# The engine choice ($script:liveEngineChoice) is never touched: only this recording changes.
function Switch-CloudToLocal {
    param([string]$Reason)
    $t = $script:liveTranscriber
    $auth = 0
    if ($null -ne $t) {
        $start = [long]0
        try { $start = [long]$t.FirstUnfinalSample } catch { }
        try { $script:cloudStreamedSeconds = [double]$script:cloudStreamedSeconds + [double]$t.StreamedSeconds } catch { }
        try { $auth = [int]$t.AuthErrorCode } catch { }
        $note = 'switched to local'
        if ($Reason) { $note += ': ' + $Reason }
        try { $t.NoteMetric($note) } catch { }
        # Stop commits the finals Cloud already has; after a give-up no socket is open, so it returns at once.
        try { [void]$t.Stop(0) } catch { }
        try { $t.Dispose() } catch { }
        $script:liveResumeSample = [long][Math]::Max([long]0, $start)
    }
    $script:liveTranscriber = $null
    $script:liveGate = $null; $script:liveClient = $null; $script:liveServer = $null
    $script:liveServerRestarts = 0; $script:liveServerAttemptsLeft = 2; $script:liveServerPort = 0; $script:liveServerLog = ''
    $script:livePendingNotes = @()
    $script:liveEngine = 'server'
    $script:liveEngineState = ''
    if ($null -eq $script:liveModel -and $null -ne $cmbLiveModel) { $script:liveModel = Get-SelectedModel $cmbLiveModel }
    if ($null -ne $script:liveStore) {
        try { $script:liveStore.Info.Engine = 'server' } catch { }
        if ($null -ne $script:liveModel) { try { $script:liveStore.Info.Model = Get-LiveModelName $script:liveModel } catch { } }
    }
    $tail = ' This recording now uses Local.'
    $text = switch ($auth) {
        401 { [AudioEngine.CloudTranscriber]::ProbeBadKeyText + $tail }
        402 { [AudioEngine.CloudTranscriber]::ProbeNoBalanceText + $tail }
        default { 'The Cloud connection was lost.' + $tail }
    }
    Show-Banner -Mode 'notice' -Text $text
    Add-Line $txtLiveFeed ('[Warning] ' + $text)
    $exe = Join-Path $WhisperDir 'whisper-server.exe'
    $vad = Join-Path $WhisperDir $script:LiveVadFile
    if ($null -eq $script:liveModel -or -not (Test-Path -LiteralPath $exe) -or -not (Test-Path -LiteralPath $vad)) {
        Switch-LiveFallback 'whisper-server.exe, the VAD model or a realtime model is not installed; repair the app to get the fast engine.'
        return
    }
    Start-LiveServerAttempt
    if ($null -ne $pillLive -and $pillLive.Caption -eq 'Recording') { Set-Pill $pillLive 'Loading' 'busy' }
    if ($null -ne $liveEngineTimer) { $liveEngineTimer.Start() }
}

# Starts the live engine for a recording that has already started capturing.
# Creates the session folder and LiveStore, launches whisper-server and returns
# $true when the server engine is in use (loading or ready), $false for the
# fallback. Start-up keeps running on $liveEngineTimer; capture never waits.
# -Engine cloud (Resolve-RecordEngine said so) streams to Soniox instead and is ready at once;
# $Model stays the local model the Cloud -> Local fallback (Switch-CloudToLocal) loads.
function Start-LiveEngine {
    param($Model, [string]$Language, [string]$Vocabulary, [string]$SessionDir,
          [ValidateSet('local', 'cloud')][string]$Engine = 'local')
    # Every recording starts at sample 0 with no Cloud cost carried over from the last one.
    $script:liveResumeSample = [long]0; $script:cloudStreamedSeconds = 0.0
    $script:liveEngine = ''; $script:liveEngineState = ''
    $script:liveServer = $null; $script:liveClient = $null; $script:liveGate = $null; $script:liveTranscriber = $null
    $script:liveServerRestarts = 0; $script:liveServerAttemptsLeft = 2; $script:liveServerPort = 0; $script:liveServerLog = ''
    $script:liveLockedLanguage = $null; $script:liveLatestSnapshot = ''; $script:livePendingNotes = @()
    $script:liveSessionDir = $SessionDir
    $script:liveModel = $Model
    $script:liveLanguageMode = Get-LiveLanguageMode -Model $Model -Language $Language
    $script:liveVocabulary = (([string]$Vocabulary) -replace '[\r\n]+', ' ').Trim()
    $script:liveStore = $null
    # The key is held only until the cloud engine is built. A key that no longer loads (deleted or
    # damaged since the Record prompt) means this recording runs locally.
    $key = $null
    if ($Engine -eq 'cloud') {
        try { $key = [CloudKey.KeyStore]::Load($script:CloudKeyPath) } catch { $key = $null }
        if ([string]::IsNullOrEmpty($key)) {
            $key = $null; $Engine = 'local'
            Add-Line $txtLiveFeed '[Warning] Cloud: no Soniox key could be loaded; this recording uses the local engine.'
        }
    }
    $cloud = ($Engine -eq 'cloud')
    # Decide the engine before LiveStore writes it into the transcript.md header.
    $exe = Join-Path $WhisperDir 'whisper-server.exe'
    $vad = Join-Path $WhisperDir $script:LiveVadFile
    $serverOk = ($null -ne $Model -and (Test-Path -LiteralPath $exe) -and (Test-Path -LiteralPath $vad))
    try {
        $info = New-Object AudioEngine.LiveSessionInfo
        $startUtc = [AudioEngine.CoreAudio]::RecordingStartUtc
        $info.StartLocal = if ($startUtc.Ticks -gt 0) { $startUtc.ToLocalTime() } else { [DateTime]::Now }
        $info.Model = if ($cloud) { (New-Object AudioEngine.CloudOptions).Model } else { Get-LiveModelName $Model }
        $info.LanguageLabel = Get-LiveLanguageLabel $script:liveLanguageMode
        $info.Engine = if ($cloud) { 'cloud' } elseif ($serverOk) { 'server' } else { 'fallback' }
        $info.MasterWav = [string]$script:masterWav
        $info.FinalTranscript = ''
        $script:liveStore = New-Object AudioEngine.LiveStore($SessionDir, $info, [string]$script:LivePointerPath)
    } catch {
        $script:liveStore = $null
        Add-Line $txtLiveFeed ('[Warning] Live transcript files could not be created in ' + $SessionDir + ': ' + $_.Exception.Message)
    }
    if ($null -eq $script:liveStore) { $key = $null; Switch-LiveFallback ''; return $false }
    if ($cloud) {
        $t = $null
        try {
            $o = New-Object AudioEngine.CloudOptions
            $o.Endpoint = Get-CloudEndpoint
            $o.StartLocal = $script:liveStore.Info.StartLocal
            $o.StartSample = [long]$script:liveResumeSample
            $o.MetricsCsvPath = Join-Path $SessionDir 'live-metrics.csv'
            $audio = New-Object AudioEngine.CoreAudioLiveAudio
            # ::new, not New-Object: module logging (event 4103) would record New-Object's arguments, key included.
            $t = [AudioEngine.CloudTranscriber]::new($audio, $script:liveStore, $o, [string]$key)
            $key = $null
            $t.Start()
        } catch {
            # Only a plain message: an exception text here never reaches the user (it could name the key).
            $key = $null
            if ($null -ne $t) { try { $t.Dispose() } catch { } }
            $script:liveEngine = 'cloud'
            Switch-CloudToLocal 'the cloud engine could not start'
            return ($script:liveEngine -eq 'server')
        }
        $key = $null
        $script:liveTranscriber = $t
        $script:liveEngine = 'cloud'
        $script:liveEngineState = 'ready'
        if ($null -ne $liveEngineTimer) { $liveEngineTimer.Start() }
        return $true
    }
    if (-not $serverOk) {
        Switch-LiveFallback 'whisper-server.exe or the VAD model is not installed; repair the app to get the fast engine.'
        return $false
    }
    $script:liveEngine = 'server'
    Start-LiveServerAttempt
    Step-LiveEngine
    if ($script:liveEngine -ne 'server') { return $false }
    if ($null -ne $liveEngineTimer) { $liveEngineTimer.Start() }
    return $true
}

# One tick of the server state machine (every 250 ms while recording). On Cloud it only
# watches for a give-up, which hands the recording to the local server engine.
function Step-LiveEngine {
    if ($script:liveEngine -eq 'cloud') {
        $t = $script:liveTranscriber
        if ($null -ne $t -and $t.GaveUp) { Switch-CloudToLocal ([string]$t.LastError) }
        return
    }
    if ($script:liveEngine -ne 'server') { return }
    Read-LiveServerLog
    while ($script:liveEngineState -eq 'loading') {
        $srv = $script:liveServer
        if ($null -eq $srv -or $srv.HasExited) {
            if ($script:liveServerAttemptsLeft -gt 0) { Start-LiveServerAttempt; continue }
            Switch-LiveFallback ('whisper-server stopped while loading the model.' + (Get-LiveServerLogTail))
            return
        }
        if ((Test-LoopbackListening -Port $script:liveServerPort) -and $script:liveClient.IsHealthy(200)) {
            Set-LiveEngineReady
            return
        }
        if ($script:liveServerClock.ElapsedMilliseconds -ge $script:LiveServerLoadTimeoutMs) {
            if ($script:liveServerAttemptsLeft -gt 0) { Start-LiveServerAttempt; continue }
            Switch-LiveFallback ('whisper-server did not become ready in time.' + (Get-LiveServerLogTail))
            return
        }
        return
    }
    if ($script:liveEngineState -ne 'ready') { return }
    $srv = $script:liveServer
    if ($null -eq $srv -or $srv.HasExited) {
        if ($script:liveServerRestarts -lt 1) {
            $script:liveServerRestarts++
            # Requests wait at the gate (instead of failing) until the new server is ready.
            if ($null -ne $script:liveGate) { $script:liveGate.SetInner($null) }
            Add-Line $txtLiveFeed ('[Warning] The live engine stopped; restarting it.' + (Get-LiveServerLogTail))
            $script:liveServerAttemptsLeft = 1
            Start-LiveServerAttempt
            if ($null -ne $pillLive -and $pillLive.Caption -eq 'Recording') { Set-Pill $pillLive 'Loading' 'busy' }
            return
        }
        Switch-LiveFallback ('whisper-server stopped twice.' + (Get-LiveServerLogTail))
        return
    }
    $t = $script:liveTranscriber
    if ($null -ne $t -and $t.ConsecutiveFailures -ge 3) {
        Switch-LiveFallback ('The live engine failed 3 times in a row: ' + [string]$t.LastError)
    }
}

# Spec 5.2 "Switch to Small now": a deliberate restart of whisper-server with Small through the
# v1 restart path. It never uses up the one automatic restart ($script:liveServerRestarts). Capture,
# the master WAV, the ring buffer and the transcriber keep running; requests wait at the gate, so an
# utterance in flight on the killed server and the backlog are transcribed by the new one.
# It also acts while a model is still loading (the first load, or the automatic restart): a heavy
# model that loads slowly is the case the banner offers Small for, so the load is replaced by Small.
function Switch-LiveModelNow {
    if ($script:liveEngine -ne 'server' -or ($script:liveEngineState -ne 'ready' -and $script:liveEngineState -ne 'loading')) { return $false }
    $catalog = @($script:ModelCatalog); $catIndex = -1
    for ($i = 0; $i -lt $catalog.Count; $i++) { if ($null -ne $catalog[$i] -and $catalog[$i].File -eq 'ggml-small.bin') { $catIndex = $i; break } }
    if ($catIndex -lt 0) { return $false }
    $small = $catalog[$catIndex]
    if ($null -ne $script:liveModel -and $script:liveModel.File -eq $small.File) { return $false }
    $script:liveModel = $small
    if ($null -ne $script:liveGate) { $script:liveGate.SetInner($null) }
    $script:liveServerAttemptsLeft = 2
    Start-LiveServerAttempt
    if ($null -ne $script:liveStore) { try { $script:liveStore.Info.Model = Get-LiveModelName $small } catch { } }
    Set-Pill $pillLive 'Loading' 'busy'
    if ($null -ne $cmbLiveModel) {
        $pos = if ($cmbLiveModel.Tag -is [int[]]) { [Array]::IndexOf($cmbLiveModel.Tag, $catIndex) } else { $catIndex }
        if ($pos -ge 0 -and $pos -lt $cmbLiveModel.Items.Count) { $cmbLiveModel.SelectedIndex = $pos }
    }
    Add-LiveMetricNote 'switched to small'
    return $true
}

# Runs LiveTranscriber.Stop on a pool thread (a C# delegate, not a scriptblock)
# and pumps the UI meanwhile, so a 10 s drain does not freeze the window.
function Invoke-LiveDrain {
    param($Transcriber, [int]$DrainMs)
    if ($DrainMs -le 0) { return [bool]$Transcriber.Stop(0) }
    $stop = $null
    try { $stop = [System.Delegate]::CreateDelegate([System.Func[int, bool]], $Transcriber, 'Stop') } catch { $stop = $null }
    if ($null -eq $stop) { return [bool]$Transcriber.Stop($DrainMs) }
    $pending = $stop.BeginInvoke($DrainMs, $null, $null)
    $outer = $script:uiBusy
    $script:uiBusy = $true
    try {
        while (-not $pending.IsCompleted) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 35
        }
        return [bool]$stop.EndInvoke($pending)
    } finally { $script:uiBusy = $outer }
}

# Spec 5.3 steps 2-4: commit the open utterance, drain with the still-running
# server for up to DrainMs, then kill the server. Returns $true when the live
# transcript is complete (the fallback path is drained by the Stop handler).
function Stop-LiveEngine {
    param([int]$DrainMs = 10000)
    if ($null -ne $liveEngineTimer) { $liveEngineTimer.Stop() }
    $drained = $true
    $t = $script:liveTranscriber
    if ($null -ne $t) {
        $wait = if ($script:liveEngineState -eq 'ready') { $DrainMs } else { 0 }
        try { $drained = [bool](Invoke-LiveDrain -Transcriber $t -DrainMs $wait) } catch { $drained = $false }
    } elseif ($script:liveEngine -eq 'server') {
        $drained = $false   # stopped before the model finished loading
    }
    # Cloud cost: read after Stop returned (so the drained tail counts) and before Dispose. Seconds an
    # engine streamed before a fallback (Switch-CloudToLocal) are already in the total.
    if ($null -ne $t -and $script:liveEngine -eq 'cloud') {
        try { $script:cloudStreamedSeconds = [double]$script:cloudStreamedSeconds + [double]$t.StreamedSeconds } catch { }
    }
    if ($null -ne $script:liveGate) { $script:liveGate.Close() }
    Remove-LiveServer
    if ($null -ne $t) { try { $t.Dispose() } catch { } }
    $script:liveTranscriber = $null; $script:liveGate = $null; $script:liveClient = $null
    if ($script:liveEngineState) { $script:liveEngineState = 'stopped' }
    return $drained
}

# Fallback engine: whisper-cli chunk results go into the live store like server commits.
function Add-LiveChunkLine {
    param([string]$Text, [string]$Lang)
    $store = $script:liveStore
    if ($null -ne $store -and -not $store.Info.Finished) {
        $l = New-Object AudioEngine.LiveLine
        $l.StartSample = [long]$script:chunkStartSample
        $l.WallClock = $store.Info.StartLocal.AddTicks([long]($l.StartSample * 625))   # 1e7 ticks/s / 16000 samples/s
        $l.Text = $Text
        $l.Lang = if ($Lang -and $Lang -ne 'auto') { $Lang } else { $null }
        $store.Commit($l)
        return
    }
    Add-Line $txtLiveFeed ("[{0}]  {1}" -f (Get-Date -Format 'HH:mm:ss'), $Text)
}

# ---- Copy for AI / Copy audio / toast ---------------------------------------
function Get-CopyRangeLabel {
    param([int]$Minutes)
    if ($Minutes -le 0) { return 'Whole Meeting' }
    return 'Last {0} min' -f $Minutes
}

function Get-CopyButtonText {
    param([int]$Minutes)
    $r = if ($Minutes -le 0) { 'Whole Meeting' } else { '{0} min' -f $Minutes }
    return 'Copy for AI (' + $r + ')'   # the arrow is drawn by the button itself
}

# Spec 5.4: a short note on the banner area's note row for 2.5 s (a new note restarts the time).
# It writes only $lblToast, so it never covers the transcript or wipes the delay warning above it.
function Show-Toast {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text) -or $null -eq $lblToast) { return }
    if ($null -eq $script:toastTimer) {
        $t = New-Object System.Windows.Forms.Timer
        $t.Interval = 2500
        $t.Add_Tick({ Hide-Toast })
        $script:toastTimer = $t
    }
    $lblToast.Text = $Text
    $lblToast.Visible = $true
    if (-not $script:toastOn) {
        $script:toastOn = $true
        Update-FeedLayout
    }
    $script:toastTimer.Stop(); $script:toastTimer.Start()
}

# The note timer's tick: hides only the note row.
function Hide-Toast {
    if ($null -ne $script:toastTimer) { $script:toastTimer.Stop() }
    if ($null -eq $lblToast) { return }
    $lblToast.Visible = $false
    if ($script:toastOn) {
        $script:toastOn = $false
        Update-FeedLayout
    }
}

function Test-ClipboardBusy {
    param($Err)
    $ex = $Err.Exception
    while ($null -ne $ex) {
        if ($ex -is [System.Runtime.InteropServices.ExternalException]) { return $true }
        $ex = $ex.InnerException
    }
    return $false
}

# Puts the live transcript (and the newest snapshot, if any) on the clipboard.
# Returns the status text for the toast; never throws.
function Copy-ForAi {
    param([int]$Minutes = 5, $Now = $null)
    $store = $script:liveStore
    if ($null -eq $store) { return 'No Live Transcript Yet' }
    $bitmap = $null
    try {
        $nowLocal = if ($null -ne $Now) { [DateTime]$Now } else { [DateTime]::Now }
        # After Stop (or once the session is finished) "last N min" is measured from
        # the end of the recording, the same end Copy audio uses, not from the clock.
        if ($null -eq $Now -and ($store.Info.Finished -or -not [AudioEngine.CoreAudio]::IsRecording)) {
            $recorded = [AudioEngine.CoreAudio]::RecordedSamples
            if ($recorded -gt 0) {
                # From the whole-second start that status.json carries, so MCP cuts at the same instant.
                $start = $store.Info.StartLocal
                $nowLocal = $start.AddTicks(-($start.Ticks % [TimeSpan]::TicksPerSecond)).AddTicks([long]($recorded * 625))
            }
        }
        $text = [AudioEngine.LiveFormat]::ForAi($store.Info, $store.Lines(), [string]$store.Partial, $Minutes, $nowLocal)
        $data = New-Object System.Windows.Forms.DataObject
        $data.SetText($text, [System.Windows.Forms.TextDataFormat]::UnicodeText)
        $withImage = $false
        $snap = [string]$script:liveLatestSnapshot
        if ($snap -and [IO.File]::Exists($snap)) {
            try {
                $ms = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($snap))
                try { $tmp = New-Object System.Drawing.Bitmap($ms); try { $bitmap = New-Object System.Drawing.Bitmap($tmp) } finally { $tmp.Dispose() } }
                finally { $ms.Dispose() }
                $data.SetImage($bitmap)
                $withImage = $true
            } catch { $withImage = $false }
        }
        [System.Windows.Forms.Clipboard]::SetDataObject($data, $true, 5, 100)
        $msg = 'Copied: ' + (Get-CopyRangeLabel $Minutes)
        if ($withImage) { $msg += ' + Snapshot' }
        return $msg
    } catch {
        if (Test-ClipboardBusy $_) { return 'Clipboard Busy, Try Again' }
        return 'Could Not Copy: ' + $_.Exception.Message
    } finally { if ($null -ne $bitmap) { $bitmap.Dispose() } }
}

# Spec 5.6: the remembered Copy audio quick choice (0 = whole meeting); anything else reads as 5.
function Get-CopyAudioMinutes {
    $m = $null
    try { $m = $script:Settings['CopyAudioMinutes'] } catch { }
    if ($m -is [int] -and @(0, 1, 5, 10, 30) -contains $m) { return [int]$m }
    return 5
}

# The face text for the remembered choice (spec 5.6 A); set on $btnCopyAudio after STATE and by
# Set-CopyAudioMinutes.
function Get-CopyAudioButtonText {
    param([int]$Minutes)
    if ($Minutes -le 0) { return 'Copy Audio (Whole Meeting)' }
    return 'Copy Audio ({0} min)' -f $Minutes
}

# Spec 5.6 mechanics: writes [From, To) of the current session into its folder on a C# worker
# thread (CoreAudio.BeginWriteRange); $copyAudioTimer then puts the file on the clipboard.
# Names: audio_full_<now>, audio_last<N>min_<now>, and audio_<from>-<to>_<now> for a range or
# selected lines, where from/to are wall clock (StartLocal + sample * 625 ticks).
# Returns a toast text when it cannot start, '' once the job runs.
function Start-CopyAudio {
    param([long]$From, [long]$To, [ValidateSet('full', 'last', 'range', 'lines')][string]$Kind = 'full', [int]$Minutes = 0)
    $dir = [string]$script:liveSessionDir
    if (-not $dir -or -not [IO.Directory]::Exists($dir)) { return 'No Live Recording Yet' }
    $total = [long][AudioEngine.CoreAudio]::RecordedSamples
    if ($total -le 0) { return 'No Audio Yet' }
    if ($null -ne $script:copyAudioJob) { return 'Writing Audio' }   # one clip at a time
    $from = [Math]::Max([long]0, [Math]::Min([long]$From, $total))
    $to = [Math]::Max($from, [Math]::Min([long]$To, $total))
    $stamp = Get-Date -Format 'HHmmss'
    if ($Kind -eq 'full') { $base = 'audio_full_' + $stamp }
    elseif ($Kind -eq 'last') { $base = 'audio_last' + $Minutes + 'min_' + $stamp }
    else {
        $startLocal = if ($null -ne $script:liveStore) { [DateTime]$script:liveStore.Info.StartLocal } else { [AudioEngine.CoreAudio]::RecordingStartUtc.ToLocalTime() }
        $base = 'audio_' + $startLocal.AddTicks($from * 625).ToString('HHmmss') + '-' + $startLocal.AddTicks($to * 625).ToString('HHmmss') + '_' + $stamp
    }
    $job = [AudioEngine.CoreAudio]::BeginWriteRange($from, $to, $dir, $base)
    $script:copyAudioJob = @{ Job = $job; Kind = $Kind; Tries = 0; Message = '' }
    if ($null -ne $copyAudioTimer) { $copyAudioTimer.Start() }
    return ''
}

function Complete-CopyAudio {
    param([string]$Message)
    $st = $script:copyAudioJob
    if ($null -ne $st) { $st.Message = $Message }
    $script:copyAudioLast = $st
    $script:copyAudioJob = $null
    if ($null -ne $copyAudioTimer) { $copyAudioTimer.Stop() }
    Show-Toast $Message
}

# $copyAudioTimer tick (100 ms). While the worker writes a range over 60 s it shows the progress;
# once it is done it puts the file on the clipboard. A busy clipboard is tried on 3 consecutive
# ticks (~300 ms) without blocking the UI; if it stays busy, the clip (our own file) is deleted.
function Step-CopyAudio {
    $st = $script:copyAudioJob
    if ($null -eq $st) { if ($null -ne $copyAudioTimer) { $copyAudioTimer.Stop() }; return }
    $job = $st.Job
    if (-not $job.Done) {
        if ($job.Total -gt 16000 * 60) {
            $pct = [int][Math]::Floor(100.0 * $job.Written / [Math]::Max([long]1, $job.Total))
            Show-Toast ('Writing Audio {0}%' -f $pct)
        }
        return
    }
    if (-not $job.Ok) {
        Write-AppLog ('Copy audio failed: ' + [string]$job.Error)
        Complete-CopyAudio 'Could Not Copy the Audio'
        return
    }
    $st.Tries++
    try {
        $list = New-Object System.Collections.Specialized.StringCollection
        [void]$list.Add($job.Path)
        $data = New-Object System.Windows.Forms.DataObject
        $data.SetFileDropList($list)
        [System.Windows.Forms.Clipboard]::SetDataObject($data, $true, 1, 0)
        Complete-CopyAudio ('Copied Audio (' + [IO.Path]::GetFileName($job.Path) + ')')
    } catch {
        $err = $_
        $busy = Test-ClipboardBusy $err
        if ($busy -and $st.Tries -lt 3) { return }   # try again on the next tick
        try { [IO.File]::Delete($job.Path) } catch { }   # no orphan wav (only our own file)
        if ($busy) { Complete-CopyAudio 'Clipboard Busy, Try Again' }
        else { Complete-CopyAudio ('Could Not Copy the Audio: ' + $err.Exception.Message) }
    }
}

# Copy-LiveAudio -Wait (tests only): pumps the message loop and steps the job every 100 ms, as
# $copyAudioTimer does, until it is finished. Returns the final toast text.
function Wait-CopyAudio {
    if ($null -ne $copyAudioTimer) { $copyAudioTimer.Stop() }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $next = 100
    while ($null -ne $script:copyAudioJob -and $sw.ElapsedMilliseconds -lt 600000) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 10
        if ($sw.ElapsedMilliseconds -ge $next) { Step-CopyAudio; $next = $sw.ElapsedMilliseconds + 100 }
    }
    if ($null -ne $script:copyAudioJob) { if ($null -ne $copyAudioTimer) { $copyAudioTimer.Start() }; return 'Writing Audio' }
    return [string]$script:copyAudioLast.Message
}

# Copies the last N minutes (0 = whole recording) of the current session: while recording, and
# after Stop until the next Record. Returns the toast text when it cannot start, else '' (the
# timer shows the result), or with -Wait the final text.
function Copy-LiveAudio {
    param([int]$Minutes = 0, [switch]$Wait)
    $total = [long][AudioEngine.CoreAudio]::RecordedSamples
    $from = if ($Minutes -le 0) { [long]0 } else { [Math]::Max([long]0, $total - [long]$Minutes * 60 * 16000) }
    $kind = if ($Minutes -le 0) { 'full' } else { 'last' }
    $msg = Start-CopyAudio -From $from -To $total -Kind $kind -Minutes $Minutes
    if ($msg -or -not $Wait) { return $msg }
    return Wait-CopyAudio
}

# Saves the quick choice at once and moves the menu check mark and the button face to it.
# CopyMinutes (Copy for AI) is its own setting and stays as it is.
function Set-CopyAudioMinutes {
    param([int]$Minutes)
    if (@(0, 1, 5, 10, 30) -notcontains $Minutes) { $Minutes = 5 }
    $script:Settings.CopyAudioMinutes = $Minutes
    if ($null -ne $mnuCopyAudio) { foreach ($mi in $mnuCopyAudio.Items) { $mi.Checked = ([int]$mi.Tag -eq $Minutes) } }
    if ($null -ne $btnCopyAudio) { $btnCopyAudio.Text = Get-CopyAudioButtonText $Minutes; $btnCopyAudio.Invalidate() }
    Export-AppSettings
}

# Button main part: copy with the remembered choice.
function Invoke-CopyAudio {
    Show-Toast (Copy-LiveAudio -Minutes (Get-CopyAudioMinutes))
}

# A quick-menu pick is remembered and copies at once, as Copy for AI's menu does.
# -1 is "Choose a Time Range" (spec 5.6 B): the range dialog, which leaves the remembered choice alone.
function Invoke-CopyAudioMenuItem {
    param([int]$Tag)
    if ($Tag -lt 0) { Show-AudioRangeDialog; return }
    Set-CopyAudioMinutes $Tag
    Show-Toast (Copy-LiveAudio -Minutes $Tag)
}

function Initialize-CopyAudioMenu {
    param($Menu)
    $m = Get-CopyAudioMinutes
    foreach ($mi in $Menu.Items) {
        $mi.Checked = ([int]$mi.Tag -eq $m)
        $mi.Add_Click({ param($s, $e) Invoke-CopyAudioMenuItem ([int]$s.Tag) })
    }
}

# ---- Transcript line selection (spec 5.6 C) ----
# The paragraph index of character $At in the feed text (line breaks read as "`n").
function Get-FeedLineAt {
    param([string]$Text, [int]$At)
    if ($At -le 0 -or -not $Text) { return 0 }
    $pre = $Text.Substring(0, [Math]::Min($At, $Text.Length))
    return $pre.Length - $pre.Replace("`n", '').Length
}

# The LiveLine indices the feed selection covers, in order; info lines and the ongoing line are
# skipped. With no selection, the line under the caret, but only when the user placed it (a click
# or a key, $script:feedCaretPick); a caret that edits or a trim moved selects nothing.
function Get-FeedSelectionLines {
    $box = $txtLiveFeed; $map = $script:feedLineMap
    if ($null -eq $box -or $box.IsDisposed -or $null -eq $map -or $map.Count -eq 0) { return [int[]]@() }
    $s = $box.SelectionStart; $n = $box.SelectionLength
    if ($n -le 0 -and -not [bool]$script:feedCaretPick) { return [int[]]@() }
    $t = $box.Text
    $e = if ($n -gt 0) { $s + $n - 1 } else { $s }
    $a = Get-FeedLineAt $t $s; $b = Get-FeedLineAt $t $e
    $out = New-Object 'System.Collections.Generic.List[int]'
    for ($i = $a; $i -le $b -and $i -lt $map.Count; $i++) {
        $v = $map[$i]
        if ($v -ge 0 -and ($out.Count -eq 0 -or $out[$out.Count - 1] -ne $v)) { $out.Add($v) }
    }
    return [int[]]$out.ToArray()
}

function Get-FeedSelectionLabel {
    param([int]$Count)
    if ($Count -eq 1) { return 'Copy Audio of Selection (1 Line)' }
    return 'Copy Audio of Selection ({0} Lines)' -f $Count
}

# The selected lines as '[HH:mm:ss] text', joined with "`n": the Copy for AI line format, no header.
function Get-FeedSelectionText {
    param([int[]]$Indices)
    $lines = $script:liveStore.Lines()
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $parts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($i in $Indices) {
        if ($i -ge 0 -and $i -lt $lines.Length) { $parts.Add('[' + $lines[$i].WallClock.ToString('HH:mm:ss', $inv) + '] ' + [string]$lines[$i].Text) }
    }
    return [string]::Join("`n", $parts.ToArray())
}

# Shows the selection bar next to the selected lines (below them, or above when there is no room),
# or hides it when no LiveLine is selected. Runs on every selection change; never throws.
function Update-FeedSelection {
    if ($script:feedEditing -or $null -eq $pnlSelBar) { return }
    try {
        $sel = @(Get-FeedSelectionLines)
        if ($sel.Count -eq 0 -or $null -eq $script:liveStore) { if ($pnlSelBar.Visible) { $pnlSelBar.Visible = $false }; return }
        $btnSelAudio.Text = Get-FeedSelectionLabel $sel.Count
        $btnSelText.Text = 'Copy Text'
        $s = [Math]::Max(1.0, [double]$script:UiScale)
        $h = [int][Math]::Round(28 * $s)
        $wa = [System.Windows.Forms.TextRenderer]::MeasureText($btnSelAudio.Text, $btnSelAudio.Font).Width + [int][Math]::Round(24 * $s)
        $wt = [System.Windows.Forms.TextRenderer]::MeasureText($btnSelText.Text, $btnSelText.Font).Width + [int][Math]::Round(24 * $s)
        $btnSelAudio.Bounds = [System.Drawing.Rectangle]::new(1, 1, $wa, $h)
        $btnSelText.Bounds = [System.Drawing.Rectangle]::new(2 + $wa, 1, $wt, $h)
        $pnlSelBar.Size = [System.Drawing.Size]::new($wa + $wt + 3, $h + 2)
        $box = $txtLiveFeed
        $start = $box.SelectionStart; $n = $box.SelectionLength
        $end = if ($n -gt 0) { $start + $n - 1 } else { $start }
        $gap = [int][Math]::Round(4 * $s)
        $pe = $box.GetPositionFromCharIndex($end)
        $x = $box.Left + [Math]::Max($gap, [Math]::Min($pe.X, $box.ClientSize.Width - $pnlSelBar.Width - $gap))
        $y = $box.Top + $pe.Y + $box.Font.Height + $gap
        if ($y + $pnlSelBar.Height -gt $box.Bottom - $gap) { $y = $box.Top + $box.GetPositionFromCharIndex($start).Y - $pnlSelBar.Height - $gap }
        $y = [Math]::Max($box.Top + $gap, [Math]::Min($y, $box.Bottom - $pnlSelBar.Height - $gap))
        $pnlSelBar.Location = [System.Drawing.Point]::new($x, $y)
        if (-not $pnlSelBar.Visible) { $pnlSelBar.Visible = $true }
        $pnlSelBar.BringToFront()
    } catch { try { $pnlSelBar.Visible = $false } catch { } }
}

# A click or a key in the transcript (MouseUp/KeyUp): from now on a zero-length selection picks the
# line under the caret, and the bar follows it.
function Invoke-FeedCaretPick {
    $script:feedCaretPick = $true
    Update-FeedSelection
}

# The right-click menu's items follow the selection when it opens.
function Update-FeedMenu {
    $n = 0
    try { if ($null -ne $script:liveStore) { $n = @(Get-FeedSelectionLines).Count } } catch { $n = 0 }
    $mnuFeedAudio.Text = if ($n -gt 0) { Get-FeedSelectionLabel $n } else { 'Copy Audio of Selection' }
    $mnuFeedAudio.Enabled = $n -gt 0
    $mnuFeedText.Text = 'Copy Text'
    $mnuFeedText.Enabled = $n -gt 0
}

# Copy text: the selected lines on the clipboard (same call and busy handling as Copy-ForAi).
# Returns the note text; never throws.
function Copy-SelectedText {
    $sel = @(Get-FeedSelectionLines)
    if ($sel.Count -eq 0 -or $null -eq $script:liveStore) { return 'No Transcript Lines Selected' }
    try {
        $data = New-Object System.Windows.Forms.DataObject
        $data.SetText((Get-FeedSelectionText $sel), [System.Windows.Forms.TextDataFormat]::UnicodeText)
        [System.Windows.Forms.Clipboard]::SetDataObject($data, $true, 5, 100)
        if ($sel.Count -eq 1) { return 'Copied 1 Line' }
        return 'Copied {0} Lines' -f $sel.Count
    } catch {
        if (Test-ClipboardBusy $_) { return 'Clipboard Busy, Try Again' }
        return 'Could Not Copy: ' + $_.Exception.Message
    }
}

function Invoke-FeedCopyText {
    Show-Toast (Copy-SelectedText)
}

# Copy audio of the selection: from the first selected line's start to the last one's end
# (ClipRange.FromLines, the v1 sample mapping), written as an audio_<from>-<to> clip.
function Invoke-FeedCopyAudio {
    $sel = @(Get-FeedSelectionLines)
    $store = $script:liveStore
    if ($sel.Count -eq 0 -or $null -eq $store) { Show-Toast 'No Transcript Lines Selected'; return }
    try {
        $total = [long][AudioEngine.CoreAudio]::RecordedSamples
        $r = [AudioEngine.ClipRange]::FromLines($store.Lines(), [int]$sel[0], [int]$sel[$sel.Count - 1], $total)
        Show-Toast (Start-CopyAudio -Kind lines -From $r[0] -To $r[1])
    } catch { Show-Toast ('Could Not Copy the Audio: ' + $_.Exception.Message) }
}

# "New lines" click: show the end of the transcript and hide the button.
function Invoke-FeedNewLines {
    if ($null -ne $txtLiveFeed -and -not $txtLiveFeed.IsDisposed) { [ScreenTools.FeedNative]::ScrollToBottom($txtLiveFeed.Handle) }
    if ($null -ne $btnNewLines) { $btnNewLines.Visible = $false }
    if ($null -ne $pnlSelBar -and $pnlSelBar.Visible) { Update-FeedSelection }
}

function Set-CopyMinutes {
    param([int]$Minutes)
    $script:Settings.CopyMinutes = $Minutes
    $btnCopyAi.Text = Get-CopyButtonText $Minutes
    $btnCopyAi.Invalidate()
    Export-AppSettings
}

function Invoke-CopyForAi {
    param([int]$Minutes)
    Show-Toast (Copy-ForAi -Minutes $Minutes)
}

# $hotkeyTimer tick. Presses are always taken: during the Stop drain or the final pass
# ($script:uiBusy) they copy at once, as the Copy for AI button does inside the same
# pumps (Copy-ForAi only reads the store), so a press is never held back and replayed
# minutes later over whatever the user copied since.
function Invoke-HotkeyTick {
    if ($null -eq $script:hotkeyWindow) { return }
    if ($script:hotkeyWindow.TakePresses() -gt 0) { Invoke-CopyForAi -Minutes ([int]$script:Settings.CopyMinutes) }
}

# ==============================================================================
#  CONNECT AI AGENT
# ==============================================================================
# Spec 5.9: how to register `AITranscriber.exe --mcp` (MCP server that reads the live
# session and saves requested audio clips into its folder) with Claude Code or Codex.
# $InstallDir is the app's own folder. --scope user registers it for every project;
# the quoted "--" survives the npm claude.ps1 shim, which drops a bare --.
function Get-AgentConnectText {
    param([string]$InstallDir)
    $exe = [IO.Path]::Combine($InstallDir.TrimEnd('\', '/'), 'AITranscriber.exe')
    # TOML literal strings cannot hold an apostrophe; fall back to an escaped basic string.
    $command = if ($exe.Contains("'")) { '"' + $exe.Replace('\', '\\').Replace('"', '\"') + '"' } else { "'" + $exe + "'" }
    [pscustomobject]@{
        Claude = 'claude mcp add --scope user ai-transcriber "--" "' + $exe + '" --mcp'
        Codex  = "[mcp_servers.ai-transcriber]`r`ncommand = $command`r`nargs = [`"--mcp`"]"
    }
}

# Same clipboard call and busy handling as Copy-ForAi. Returns the status text; never throws.
function Copy-AgentConnectText {
    param([string]$Text)
    try {
        $data = New-Object System.Windows.Forms.DataObject
        $data.SetText($Text, [System.Windows.Forms.TextDataFormat]::UnicodeText)
        [System.Windows.Forms.Clipboard]::SetDataObject($data, $true, 5, 100)
        return 'Copied'
    } catch {
        if (Test-ClipboardBusy $_) { return 'Clipboard Busy, Try Again' }
        return 'Could Not Copy: ' + $_.Exception.Message
    }
}

function New-ConnectAgentDialog {
    param([string]$InstallDir)
    $t = Get-AgentConnectText $InstallDir
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.SuspendLayout()
    $dlg.AutoScaleDimensions = [System.Drawing.SizeF]::new(96, 96)
    $dlg.AutoScaleMode = 'Dpi'
    $dlg.Text = 'Connect AI Agent'
    $dlg.FormBorderStyle = 'FixedDialog'; $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterParent'; $dlg.ShowInTaskbar = $false
    if ($FontUI) { $dlg.Font = $FontUI }
    $ui = $dlg.Font
    $mono = if ($FontMono) { $FontMono } else { New-Object System.Drawing.Font('Consolas', 9.5) }
    # Every label gets its font itself: a label that inherits the dialog's font is scaled twice when the
    # dialog scales (at 120 DPI the labels were 1206 px wide in a 1000 px dialog). Text is measured in
    # device pixels; the bounds below are logical (96 dpi) and the dialog scales them once, by $k.
    $k = [double]$dlg.CurrentAutoScaleDimensions.Height / [double]$dlg.AutoScaleDimensions.Height
    if (-not ($k -gt 0)) { $k = 1.0 }
    $pad = 14; $textW = 772; $boxW = 678
    $lineH = [Math]::Max([int]$mono.Height, [System.Windows.Forms.TextRenderer]::MeasureText('X', $mono).Height)
    $newLabel = {
        param([string]$Text, [int]$Top, [int]$MinHeight)
        $l = New-Object System.Windows.Forms.Label
        $l.AutoSize = $false; $l.UseMnemonic = $false
        $l.Font = $ui
        $l.Text = $Text
        $h = $MinHeight
        if ($Text) {
            $pref = $l.GetPreferredSize([System.Drawing.Size]::new([int][Math]::Floor($textW * $k), 0))
            $h = [Math]::Max($MinHeight, [int][Math]::Ceiling($pref.Height / $k) + 4)
        }
        $l.Bounds = [System.Drawing.Rectangle]::new($pad, $Top, $textW, $h)
        return $l
    }
    $intro = & $newLabel 'Let Claude Code or Codex read the live transcript, snapshot and audio of your recording. The agent starts AITranscriber.exe --mcp, which reads the session files on this PC and saves the audio clips the agent asks for in the session folder.' 12 36
    $top = $intro.Bottom + 8
    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Font = $ui; $lblStatus.UseMnemonic = $false
    $lblStatus.Text = ''
    # The Claude Code command is one line that is often wider than its box: it wraps (the wrap is only on
    # screen; the text and Copy keep it one line), up to 4 lines, then it scrolls. The Codex block keeps
    # its own lines and scrolls sideways.
    $claudeW = [int][Math]::Floor($boxW * $k) - 4 - 2 * [Math]::Ceiling($lineH / 2.0)
    $claudeLines = [int][Math]::Ceiling((Get-WrapTextHeight $t.Claude $mono $claudeW) / [double]$lineH)
    $claudeLines = [Math]::Max(1, [Math]::Min(4, $claudeLines))
    $codexLines = @($t.Codex -split "`r`n").Count
    $rows = @(
        @{ Label = 'Claude Code: Run This Once in a Terminal'; Text = $t.Claude; Wrap = $true
           Height = [Math]::Max(26, [int][Math]::Ceiling(($claudeLines * $lineH + 8) / $k)) },
        @{ Label = 'Codex: Add This to %USERPROFILE%\.codex\config.toml'; Text = $t.Codex; Wrap = $false
           Height = [Math]::Max(78, [int][Math]::Ceiling(($codexLines * $lineH + [System.Windows.Forms.SystemInformation]::HorizontalScrollBarHeight + 8) / $k)) }
    )
    $boxes = @()
    foreach ($row in $rows) {
        $lbl = & $newLabel $row.Label $top 20
        $box = New-Object System.Windows.Forms.TextBox
        $box.ReadOnly = $true
        $box.Multiline = $true
        $box.WordWrap = $row.Wrap
        $box.ScrollBars = if ($row.Wrap) { 'None' } else { 'Horizontal' }
        $box.Font = $mono
        $box.Bounds = [System.Drawing.Rectangle]::new($pad, $lbl.Bottom + 2, $boxW, $row.Height)
        $box.Text = $row.Text
        $copy = New-Object System.Windows.Forms.Button
        $copy.Text = 'Copy'
        $copy.Bounds = [System.Drawing.Rectangle]::new(700, $box.Top - 2, 86, 30)
        $copy.Tag = @{ Box = $box; Status = $lblStatus }
        $copy.Add_Click({ $this.Tag.Status.Text = Copy-AgentConnectText $this.Tag.Box.Text })
        $dlg.Controls.AddRange(@($lbl, $box, $copy))
        $boxes += $box
        $top = $box.Bottom + 18
    }
    $note = & $newLabel 'Restart the agent afterwards. Repair, upgrade and uninstall stop a running AI Transcriber MCP server.' ($boxes[-1].Bottom + 10) 22
    $lblStatus.Bounds = [System.Drawing.Rectangle]::new($pad, $note.Bottom + 8, 600, 22)
    $close = New-Object System.Windows.Forms.Button
    $close.Text = 'Close'
    $close.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $close.Bounds = [System.Drawing.Rectangle]::new(700, $lblStatus.Top + 28, 86, 32)
    $dlg.ClientSize = [System.Drawing.Size]::new(800, $close.Bottom + 10)
    $dlg.Controls.AddRange(@($intro, $note, $lblStatus, $close))
    $dlg.AcceptButton = $close; $dlg.CancelButton = $close; $dlg.ActiveControl = $close
    # The Claude Code box's own line count, once it has a handle: if its wrap needs more lines than the
    # box shows (a long install folder, or a wrap that differs from the measure), it gets a scroll bar.
    $dlg.Tag = @{ ClaudeBox = $boxes[0] }
    $dlg.Add_Load({
        $b = $this.Tag.ClaudeBox
        try {
            $lines = $b.GetLineFromCharIndex([Math]::Max(0, $b.TextLength - 1)) + 1
            $h = [Math]::Max([int]$b.Font.Height, [System.Windows.Forms.TextRenderer]::MeasureText('X', $b.Font).Height)
            if ($lines * $h -gt $b.ClientSize.Height) { $b.ScrollBars = 'Vertical' }
        } catch { $b.ScrollBars = 'Vertical' }
    })
    $dlg.ResumeLayout($false)
    return $dlg
}

function Show-ConnectAgentDialog {
    $dlg = New-ConnectAgentDialog $WhisperDir
    try { [void]$dlg.ShowDialog($form) } finally { $dlg.Dispose() }
}

# ==============================================================================
#  COPY AUDIO RANGE DIALOG
# ==============================================================================
# Spec 5.6 B ("Choose a Time Range"): a timeline of the whole recording with two handles, the From and
# To fields (HH:mm:ss wall clock, as the transcript shows it) kept in sync with the handles, the
# duration, a preview of the first and last line inside the range, and [Whole meeting] / [Copy].
# While recording, the end can be "now": the live end at the moment of copying. The dialog's state
# is $rangeBar.Tag (samples of the master; 625 ticks per sample); Copy sets the dialog's Tag to
# @{From; To; Now}. All of it runs on the UI thread.

# HH:mm:ss (or H:mm:ss) on StartLocal's date. A time earlier than the start's own second is the next
# day (a meeting across midnight). $null when the text is not a time.
function ConvertFrom-RangeTime {
    param([string]$Text, [datetime]$StartLocal)
    $t = [datetime]::MinValue
    $formats = [string[]]@('HH:mm:ss', 'H:mm:ss')
    if (-not [datetime]::TryParseExact(([string]$Text).Trim(), $formats, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$t)) { return $null }
    $r = $StartLocal.Date.Add($t.TimeOfDay)
    if ($r -lt $StartLocal.AddSeconds(-1)) { $r = $r.AddDays(1) }
    return $r
}

function Get-RangeTimeText {
    param([datetime]$StartLocal, [long]$Sample)
    return $StartLocal.AddTicks($Sample * 625).ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-RangeDurationText {
    param([long]$Samples)
    $sec = [long][Math]::Floor([Math]::Max([long]0, $Samples) / 16000)
    return ('{0:00}:{1:00}:{2:00}' -f [long][Math]::Floor($sec / 3600), [long][Math]::Floor(($sec % 3600) / 60), ($sec % 60))
}

# The first line index whose StartSample is at or after Sample (lines are in start order).
function Get-RangeLineIndex {
    param([object[]]$Lines, [long]$Sample)
    $lo = 0; $hi = @($Lines).Count
    while ($lo -lt $hi) {
        $mid = [int][Math]::Floor(($lo + $hi) / 2)
        if ([long]$Lines[$mid].StartSample -lt $Sample) { $lo = $mid + 1 } else { $hi = $mid }
    }
    return $lo
}

# The sample a time field names. The fields show whole seconds, so the text of the current value keeps
# that value, and the start's and the end's own seconds are the start and the end.
function Get-RangeTextSample {
    param($State, [string]$Text, [long]$Current)
    $t = ConvertFrom-RangeTime -Text $Text -StartLocal $State.StartLocal
    if ($null -eq $t) { return $null }
    $norm = $t.ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    if ($norm -eq (Get-RangeTimeText -StartLocal $State.StartLocal -Sample $Current)) { return [long]$Current }
    if ($norm -eq (Get-RangeTimeText -StartLocal $State.StartLocal -Sample 0)) { return [long]0 }
    if ($norm -eq (Get-RangeTimeText -StartLocal $State.StartLocal -Sample $State.Total)) { return [long]$State.Total }
    return [long][AudioEngine.ClipRange]::SampleAt($State.StartLocal, $t)
}

function New-AudioRangeDialog {
    param([datetime]$StartLocal, [long]$TotalSamples, [bool]$Recording, [object[]]$Lines)
    if ($null -eq $Lines) { $Lines = @() }
    $total = [Math]::Max([long]0, $TotalSamples)
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.SuspendLayout()
    $dlg.AutoScaleDimensions = [System.Drawing.SizeF]::new(96, 96)
    $dlg.AutoScaleMode = 'Dpi'
    $dlg.Text = 'Choose a Time Range'
    # The line previews are cut at a word to fit (Ruling 28: no ellipsis); this holds the whole line.
    $dlg | Add-Member -NotePropertyName RangeTip -NotePropertyValue (New-Object System.Windows.Forms.ToolTip) -Force
    $dlg.Add_Disposed({ param($s, $e) try { $s.RangeTip.Dispose() } catch { } })
    $dlg.FormBorderStyle = 'Sizable'; $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterParent'; $dlg.ShowInTaskbar = $false
    if ($FontUI) { $dlg.Font = $FontUI }
    $ui = $dlg.Font
    # Every label gets its font itself: a label that inherits the dialog's font is scaled when it is
    # added and again when the dialog scales (at 120 DPI the From label was 78 px wide and covered
    # 14 px of the From field). Text is measured in device pixels; the bounds below are logical
    # (96 dpi) and the dialog scales them once, by $k.
    $k = [double]$dlg.CurrentAutoScaleDimensions.Height / [double]$dlg.AutoScaleDimensions.Height
    if (-not ($k -gt 0)) { $k = 1.0 }
    $big = [System.Drawing.Size]::new([int]::MaxValue, [int]::MaxValue)
    $oneLine = [System.Windows.Forms.TextFormatFlags]'NoPrefix, SingleLine'
    $newLabel = {
        param([string]$Text, [int]$X, [int]$Y, [int]$MinWidth, [int]$MinHeight)
        $l = New-Object System.Windows.Forms.Label
        $l.AutoSize = $false; $l.UseMnemonic = $false
        $l.Font = $ui
        $l.Text = $Text
        $w = $MinWidth; $h = $MinHeight
        if ($Text) {
            $sz = [System.Windows.Forms.TextRenderer]::MeasureText($Text, $ui, $big, $oneLine)
            $w = [Math]::Max($MinWidth, [int][Math]::Ceiling($sz.Width / $k) + 2)
            $h = [Math]::Max($MinHeight, [int][Math]::Ceiling($sz.Height / $k) + 2)
        }
        $l.Bounds = [System.Drawing.Rectangle]::new($X, $Y, $w, $h)
        return $l
    }
    $state = @{
        StartLocal = $StartLocal; Total = $total; Recording = $Recording; Lines = $Lines
        From = [long]0; To = $total; Now = $Recording; Drag = $null; Syncing = $false; TextError = $null
    }

    $rangeBar = New-Object System.Windows.Forms.Panel
    $rangeBar.Name = 'rangeBar'
    $rangeBar.Cursor = [System.Windows.Forms.Cursors]::SizeWE
    $rangeBar.Tag = $state
    try { [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($rangeBar, $true, $null) } catch { }

    # The From / To / Now / Length row: each caption is as wide as its text (at least its 96 dpi width)
    # and the next control starts after it, so nothing overlaps at any DPI.
    $rowY = 86
    $txtRangeFrom = New-Object System.Windows.Forms.TextBox
    $txtRangeFrom.Name = 'txtRangeFrom'
    $txtRangeTo = New-Object System.Windows.Forms.TextBox
    $txtRangeTo.Name = 'txtRangeTo'
    $fieldW = [Math]::Max(90, [int][Math]::Ceiling(([System.Windows.Forms.TextRenderer]::MeasureText('00:00:00', $ui, $big, $oneLine).Width + 12) / $k))
    # A one-line text box is its font's line height and its border tall.
    $lineH = [System.Windows.Forms.TextRenderer]::MeasureText('Xy', $ui, $big, $oneLine).Height
    $rowH = [Math]::Max(24, [int][Math]::Ceiling(($lineH + 8) / $k))
    $capFrom = & $newLabel 'From' 14 $rowY 50 $rowH
    $txtRangeFrom.Bounds = [System.Drawing.Rectangle]::new([Math]::Max(66, $capFrom.Right + 2), $rowY, $fieldW, 24)
    $capTo = & $newLabel 'To' ([Math]::Max(172, $txtRangeFrom.Right + 16)) $rowY 72 $rowH
    $txtRangeTo.Bounds = [System.Drawing.Rectangle]::new([Math]::Max(246, $capTo.Right + 2), $rowY, $fieldW, 24)
    $chkRangeNow = New-Object System.Windows.Forms.CheckBox
    $chkRangeNow.Name = 'chkRangeNow'
    $chkRangeNow.Text = 'Now'
    $chkRangeNow.Font = $ui
    $nowW = [Math]::Max($chkRangeNow.GetPreferredSize($big).Width, [System.Windows.Forms.TextRenderer]::MeasureText('Now', $ui, $big, $oneLine).Width + 24)
    $nowW = [Math]::Max(90, [int][Math]::Ceiling($nowW / $k) + 4)
    $chkRangeNow.Bounds = [System.Drawing.Rectangle]::new([Math]::Max(346, $txtRangeTo.Right + 10), $rowY, $nowW, $rowH)
    $chkRangeNow.Visible = $Recording
    $chkRangeNow.Checked = $Recording
    $txtRangeTo.Enabled = -not $Recording
    $capLength = & $newLabel 'Length' ([Math]::Max(452, $chkRangeNow.Right + 16)) $rowY 44 $rowH
    $lblRangeDur = & $newLabel '000:00:00' ([Math]::Max(498, $capLength.Right + 2)) $rowY 90 $rowH
    $lblRangeDur.Text = ''
    $lblRangeDur.Name = 'lblRangeDur'
    $caps = @($capFrom, $capTo, $capLength)
    foreach ($l in @($caps + $lblRangeDur)) { $l.TextAlign = 'MiddleLeft' }
    $clientW = [Math]::Max(640, $lblRangeDur.Right + 14)
    $innerW = $clientW - 28
    $rangeBar.Bounds = [System.Drawing.Rectangle]::new(14, 12, $innerW, 60)
    $rangeBar.Anchor = 'Top, Left, Right'

    $previews = @()
    $top = $rowY + $rowH + 14
    foreach ($name in @('lblRangeFirst', 'lblRangeLast')) {
        $l = & $newLabel '[00:00:00] Xy' 14 $top 0 22
        $l.Width = $innerW
        $l.Text = ''
        $l.Name = $name
        $l.Anchor = 'Top, Left, Right'
        if ($Theme) { $l.ForeColor = $Theme.InkSoft }
        $previews += $l
        $top = $l.Bottom + 2
    }
    # Two lines of error text (the longest one is a single line at every DPI).
    $lblRangeError = & $newLabel '' 14 ($previews[1].Bottom + 10) $innerW ([Math]::Max(44, [int][Math]::Ceiling(2 * $lineH / $k) + 4))
    $lblRangeError.Name = 'lblRangeError'
    $lblRangeError.Anchor = 'Top, Left, Right'
    if ($Theme) { $lblRangeError.ForeColor = $Theme.Danger }

    $btnY = $lblRangeError.Bottom + 30
    $btnRangeAll = New-Object System.Windows.Forms.Button
    $btnRangeAll.Name = 'btnRangeAll'
    $btnRangeAll.Text = 'Whole Meeting'
    $btnRangeAll.Bounds = [System.Drawing.Rectangle]::new(14, $btnY, 150, 32)
    $btnRangeAll.Anchor = 'Bottom, Left'
    $btnRangeCopy = New-Object System.Windows.Forms.Button
    $btnRangeCopy.Name = 'btnRangeCopy'
    $btnRangeCopy.Text = 'Copy'
    $btnRangeCopy.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $btnRangeCopy.Bounds = [System.Drawing.Rectangle]::new($clientW - 214, $btnY, 96, 32)
    $btnRangeCopy.Anchor = 'Bottom, Right'
    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Name = 'btnRangeCancel'
    $btnCancel.Text = 'Cancel'
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btnCancel.Bounds = [System.Drawing.Rectangle]::new($clientW - 110, $btnY, 96, 32)
    $btnCancel.Anchor = 'Bottom, Right'
    $dlg.ClientSize = [System.Drawing.Size]::new($clientW, $btnY + 46)
    $dlg.MinimumSize = $dlg.Size   # scaled with the dialog: never smaller than its starting layout

    $dlg.Controls.AddRange([System.Windows.Forms.Control[]]@($rangeBar, $caps[0], $txtRangeFrom, $caps[1], $txtRangeTo, $chkRangeNow, $caps[2], $lblRangeDur,
        $previews[0], $previews[1], $lblRangeError, $btnRangeAll, $btnRangeCopy, $btnCancel))
    $dlg.AcceptButton = $btnRangeCopy; $dlg.CancelButton = $btnCancel; $dlg.ActiveControl = $txtRangeFrom
    Sync-RangeFromHandles -Dialog $dlg

    $rangeBar.Add_Paint({ param($s, $e) Invoke-RangeBarPaint -Bar $s -Graphics $e.Graphics })
    $rangeBar.Add_MouseDown({ param($s, $e) Invoke-RangeBarMouse -Bar $s -X $e.X -Kind 'down' })
    $rangeBar.Add_MouseMove({ param($s, $e) Invoke-RangeBarMouse -Bar $s -X $e.X -Kind 'move' })
    $rangeBar.Add_MouseUp({ param($s, $e) Invoke-RangeBarMouse -Bar $s -X $e.X -Kind 'up' })
    $rangeBar.Add_MouseCaptureChanged({ if ($null -ne $this.Tag) { $this.Tag.Drag = $null } })
    $rangeBar.Add_Resize({ $this.Invalidate() })
    $txtRangeFrom.Add_TextChanged({ Sync-RangeFromText -Dialog $this.FindForm() })
    $txtRangeTo.Add_TextChanged({ Sync-RangeFromText -Dialog $this.FindForm() })
    $chkRangeNow.Add_CheckedChanged({ Set-RangeNow -Dialog $this.FindForm() -Now $this.Checked })
    $btnRangeAll.Add_Click({ Invoke-RangeAll -Dialog $this.FindForm() })
    $btnRangeCopy.Add_Click({ Complete-AudioRangeDialog -Dialog $this.FindForm() })
    $dlg.ResumeLayout($false)
    return $dlg
}

# Error text, Copy, duration, line preview and the bar, from the state.
function Update-RangeDialog {
    param($Dialog)
    if ($null -eq $Dialog) { return }
    $c = $Dialog.Controls
    $st = $c['rangeBar'].Tag
    $from = [long]$st.From
    $to = if ($st.Now) { [long]$st.Total } else { [long]$st.To }
    $reason = if ($null -ne $st.TextError) { [string]$st.TextError } else { [AudioEngine.ClipRange]::Check($from, $to, [long]$st.Total) }
    $c['lblRangeError'].Text = [string]$reason
    $c['btnRangeCopy'].Enabled = ($null -eq $reason)
    $c['lblRangeDur'].Text = Get-RangeDurationText ($to - $from)
    $first = ''; $last = ''
    $lines = $st.Lines
    if ($from -lt $to -and @($lines).Count -gt 0) {
        $i = Get-RangeLineIndex -Lines $lines -Sample $from
        $j = (Get-RangeLineIndex -Lines $lines -Sample $to) - 1
        if ($i -le $j) {
            $first = '[' + $lines[$i].WallClock.ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + '] ' + [string]$lines[$i].Text
            if ($j -gt $i) { $last = '[' + $lines[$j].WallClock.ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + '] ' + [string]$lines[$j].Text }
        }
    }
    $tip = if ($null -ne $Dialog.PSObject.Properties['RangeTip']) { $Dialog.RangeTip } else { $null }
    Set-FitText $c['lblRangeFirst'] $first $tip
    Set-FitText $c['lblRangeLast'] $last $tip
    $c['rangeBar'].Invalidate()
}

# Handles -> fields. The fields' TextChanged runs Sync-RangeFromText, which Syncing stops here.
function Sync-RangeFromHandles {
    param($Dialog)
    if ($null -eq $Dialog) { return }
    $c = $Dialog.Controls
    $st = $c['rangeBar'].Tag
    $st.Syncing = $true
    try {
        $st.TextError = $null
        $to = if ($st.Now) { [long]$st.Total } else { [long]$st.To }
        $c['txtRangeFrom'].Text = Get-RangeTimeText -StartLocal $st.StartLocal -Sample $st.From
        $c['txtRangeTo'].Text = Get-RangeTimeText -StartLocal $st.StartLocal -Sample $to
    } finally { $st.Syncing = $false }
    Update-RangeDialog -Dialog $Dialog
}

# Fields -> handles. A field that is not a time keeps its handle and refuses Copy.
function Sync-RangeFromText {
    param($Dialog)
    if ($null -eq $Dialog) { return }
    $c = $Dialog.Controls
    $st = $c['rangeBar'].Tag
    if ($null -eq $st -or $st.Syncing) { return }
    $st.TextError = $null
    $from = Get-RangeTextSample -State $st -Text $c['txtRangeFrom'].Text -Current $st.From
    if ($null -eq $from) { $st.TextError = 'Type the time as HH:mm:ss.' } else { $st.From = [long]$from }
    if (-not $st.Now) {
        $to = Get-RangeTextSample -State $st -Text $c['txtRangeTo'].Text -Current $st.To
        if ($null -eq $to) { $st.TextError = 'Type the time as HH:mm:ss.' } else { $st.To = [long]$to }
    }
    Update-RangeDialog -Dialog $Dialog
}

# Moves one handle; a handle never passes the other one or the ends of the recording.
function Set-RangeHandle {
    param($Dialog, [ValidateSet('From', 'To')][string]$Which, [long]$Sample)
    if ($null -eq $Dialog) { return }
    $st = $Dialog.Controls['rangeBar'].Tag
    $to = if ($st.Now) { [long]$st.Total } else { [long]$st.To }
    if ($Which -eq 'From') { $st.From = [Math]::Max([long]0, [Math]::Min($Sample, $to)) }
    elseif (-not $st.Now) { $st.To = [Math]::Min([long]$st.Total, [Math]::Max($Sample, [long]$st.From)) }
    Sync-RangeFromHandles -Dialog $Dialog
}

# "now" (recording only): the end follows the live end, so its field is locked.
function Set-RangeNow {
    param($Dialog, [bool]$Now)
    if ($null -eq $Dialog) { return }
    $st = $Dialog.Controls['rangeBar'].Tag
    $st.Now = $Now -and [bool]$st.Recording
    $Dialog.Controls['txtRangeTo'].Enabled = -not $st.Now
    if ($st.Now) { $st.To = [long]$st.Total }
    Sync-RangeFromHandles -Dialog $Dialog
}

# Whole meeting: the whole recording, up to "now" while recording.
function Invoke-RangeAll {
    param($Dialog)
    if ($null -eq $Dialog) { return }
    $st = $Dialog.Controls['rangeBar'].Tag
    $st.From = [long]0; $st.To = [long]$st.Total
    if ($st.Recording) { $Dialog.Controls['chkRangeNow'].Checked = $true }
    Set-RangeNow -Dialog $Dialog -Now ([bool]$st.Recording)
}

# Copy: the result, only for a valid range (the button is disabled otherwise).
function Complete-AudioRangeDialog {
    param($Dialog)
    if ($null -eq $Dialog) { return }
    $st = $Dialog.Controls['rangeBar'].Tag
    $to = if ($st.Now) { [long]$st.Total } else { [long]$st.To }
    if ($null -ne $st.TextError -or $null -ne [AudioEngine.ClipRange]::Check([long]$st.From, $to, [long]$st.Total)) {
        $Dialog.DialogResult = [System.Windows.Forms.DialogResult]::None
        return
    }
    $Dialog.Tag = @{ From = [long]$st.From; To = $to; Now = [bool]$st.Now }
}

# Bar geometry: the track runs between two pads of 12 px (scaled), sample 0 to the total.
function Get-RangeBarX {
    param($Bar, [long]$Sample)
    $pad = [int][Math]::Round(12 * [Math]::Max(1.0, [double]$script:UiScale))
    $w = [Math]::Max(1, $Bar.ClientSize.Width - 2 * $pad)
    $total = [Math]::Max([long]1, [long]$Bar.Tag.Total)
    return $pad + [int][Math]::Round($w * ([double]$Sample / $total))
}

function Get-RangeBarSample {
    param($Bar, [int]$X)
    $pad = [int][Math]::Round(12 * [Math]::Max(1.0, [double]$script:UiScale))
    $w = [Math]::Max(1, $Bar.ClientSize.Width - 2 * $pad)
    $f = [Math]::Min(1.0, [Math]::Max(0.0, ($X - $pad) / [double]$w))
    return [long][Math]::Round($f * [long]$Bar.Tag.Total)
}

# Mouse on the bar: a press takes the nearer handle (only From while "now") and moves it there;
# moves drag it until the button goes up.
function Invoke-RangeBarMouse {
    param($Bar, [int]$X, [ValidateSet('down', 'move', 'up')][string]$Kind)
    try {
        $st = $Bar.Tag
        if ($null -eq $st) { return }
        if ($Kind -eq 'up') { $st.Drag = $null; return }
        if ($Kind -eq 'down') {
            $to = if ($st.Now) { [long]$st.Total } else { [long]$st.To }
            $dFrom = [Math]::Abs($X - (Get-RangeBarX $Bar $st.From)); $dTo = [Math]::Abs($X - (Get-RangeBarX $Bar $to))
            $st.Drag = if ($st.Now) { 'From' } elseif ($dTo -lt $dFrom -or ($dTo -eq $dFrom -and $X -gt (Get-RangeBarX $Bar $st.From))) { 'To' } else { 'From' }
        }
        if ($null -eq $st.Drag) { return }
        Set-RangeHandle -Dialog $Bar.FindForm() -Which $st.Drag -Sample (Get-RangeBarSample $Bar $X)
    } catch { }
}

function Invoke-RangeBarPaint {
    param($Bar, $Graphics)
    try {
        $st = $Bar.Tag
        if ($null -eq $st) { return }
        $s = [Math]::Max(1.0, [double]$script:UiScale)
        $g = $Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $w = $Bar.ClientSize.Width
        $hw = [int][Math]::Round(10 * $s); $hh = [int][Math]::Round(24 * $s); $th = [int][Math]::Round(6 * $s)
        $cy = [int][Math]::Round(4 * $s) + [int]($hh / 2)
        $to = if ($st.Now) { [long]$st.Total } else { [long]$st.To }
        $x0 = Get-RangeBarX $Bar 0; $x1 = Get-RangeBarX $Bar $st.Total
        $xf = Get-RangeBarX $Bar $st.From; $xt = Get-RangeBarX $Bar $to
        $brush = New-Object System.Drawing.SolidBrush($Theme.Border)
        try { $g.FillRectangle($brush, $x0, $cy - [int]($th / 2), [Math]::Max(1, $x1 - $x0), $th) } finally { $brush.Dispose() }
        if ($xt -gt $xf) {
            $brush = New-Object System.Drawing.SolidBrush($Theme.Accent)
            try { $g.FillRectangle($brush, $xf, $cy - [int]($th / 2), $xt - $xf, $th) } finally { $brush.Dispose() }
        }
        $pen = New-Object System.Drawing.Pen($Theme.Accent, [single][Math]::Max(1.0, 2 * $s))
        $fill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        try {
            foreach ($x in @($xf, $xt)) {
                $r = [System.Drawing.Rectangle]::new($x - [int]($hw / 2), $cy - [int]($hh / 2), $hw, $hh)
                $g.FillRectangle($fill, $r); $g.DrawRectangle($pen, $r)
            }
        } finally { $pen.Dispose(); $fill.Dispose() }
        $ty = $cy + [int]($hh / 2) + [int][Math]::Round(4 * $s)
        $flags = [System.Windows.Forms.TextFormatFlags]::NoPadding
        $startText = Get-RangeTimeText -StartLocal $st.StartLocal -Sample 0
        $endText = if ($st.Now) { 'Now' } else { Get-RangeTimeText -StartLocal $st.StartLocal -Sample $st.Total }
        [System.Windows.Forms.TextRenderer]::DrawText($g, $startText, $Bar.Font, [System.Drawing.Point]::new(0, $ty), $Theme.InkSoft, $flags)
        $endW = [System.Windows.Forms.TextRenderer]::MeasureText($g, $endText, $Bar.Font, [System.Drawing.Size]::Empty, $flags).Width
        [System.Windows.Forms.TextRenderer]::DrawText($g, $endText, $Bar.Font, [System.Drawing.Point]::new([Math]::Max(0, $w - $endW), $ty), $Theme.InkSoft, $flags)
    } catch { }
}

# "Choose a Time Range" (spec 5.6 B), opened by the owner (so not a Show-AppPrompt): the range of the
# current session, while recording or after Stop until the next Record. "now" copies up to the
# samples recorded at the moment of copying.
function Show-AudioRangeDialog {
    $dir = [string]$script:liveSessionDir
    if (-not $dir -or -not [IO.Directory]::Exists($dir)) { Show-Toast 'No Live Recording Yet'; return }
    $total = [long][AudioEngine.CoreAudio]::RecordedSamples
    if ($total -le 0) { Show-Toast 'No Audio Yet'; return }
    $store = $script:liveStore
    $startLocal = if ($null -ne $store) { [DateTime]$store.Info.StartLocal } else { [AudioEngine.CoreAudio]::RecordingStartUtc.ToLocalTime() }
    $lines = if ($null -ne $store) { [object[]]$store.Lines() } else { [object[]]@() }
    $dlg = New-AudioRangeDialog -StartLocal $startLocal -TotalSamples $total -Recording ([bool][AudioEngine.CoreAudio]::IsRecording) -Lines $lines
    try {
        if ([string]$dlg.ShowDialog($form) -ne 'OK' -or $null -eq $dlg.Tag) { return }
        $r = $dlg.Tag
        $to = if ($r.Now) { [long][AudioEngine.CoreAudio]::RecordedSamples } else { [long]$r.To }
        Show-Toast (Start-CopyAudio -Kind range -From ([long]$r.From) -To $to)
    } finally { $dlg.Dispose() }
}

# ==============================================================================
#  SCREEN RECORDING
# ==============================================================================
# Optional (spec 5.8, off by default). FFmpeg records the snapshot target at
# 5 fps into Recording_<stamp>_screen.mkv (an mkv survives a crash). Nothing
# here waits on the UI thread: the encoder probe runs on a C# thread and every
# ffmpeg is launched and then polled by $screenTimer. At Stop, 'q' goes to
# ffmpeg's stdin (killed after 5 s), in parallel with the live drain. Once the
# final transcript is done the mkv is joined with the master WAV into
# Recording_<stamp>.mp4, and the mkv is deleted only when that worked.
# Low-delay settings (no B-frames, no queue) hand each frame to the muxer at once.
$script:ScreenEncoders = @(
    @{ Name = 'h264_qsv';   Args = '-c:v h264_qsv -preset veryfast -global_quality 30 -async_depth 1 -bf 0' }
    @{ Name = 'h264_nvenc'; Args = '-c:v h264_nvenc -preset p1 -rc vbr -cq 32 -b:v 0 -zerolatency 1 -bf 0 -pix_fmt yuv420p' }
    @{ Name = 'h264_amf';   Args = '-c:v h264_amf -quality speed -rc cqp -qp_i 30 -qp_p 30 -latency 1 -bf 0 -pix_fmt yuv420p' }
    @{ Name = 'h264_mf';    Args = '-c:v h264_mf -b:v 1500k -pix_fmt nv12' }
    @{ Name = 'libx264';    Args = '-c:v libx264 -preset ultrafast -tune zerolatency -crf 30 -pix_fmt yuv420p' }
)
$script:ScreenGop = '-g 50'   # a key frame every 10 s at 5 fps keeps a cut-off mkv seekable
# One cluster per frame, flushed: by default the mkv muxer holds a whole cluster
# in memory, so a crash or a kill lost everything (measured: 0 bytes after 4 s).
# gfxcapture only delivers a frame when the window changes, and ffmpeg honours
# 'q' only after the next frame, so a static window ends in the 5 s kill.
$script:ScreenMkvOptions = '-flush_packets 1 -cluster_size_limit 1 -cluster_time_limit 0'
$script:screenEncoder = $null  # $null = not probed yet; '' = nothing worked (cached for this app run)
$script:screenProbe = $null
$script:screenJobs = New-Object System.Collections.ArrayList
$script:screenRec = $null       # the job of the running recording
$script:screenSlowHintShown = $false
$script:screenArgsNote = ''

# The ffmpeg bundled next to the app wins over one on PATH (as for snapshots).
function Get-ScreenFfmpeg {
    $bundled = Join-Path $WhisperDir 'ffmpeg.exe'
    if ([IO.File]::Exists($bundled)) { return $bundled }
    return $script:FfmpegPath
}

function Get-ScreenNoEncoderText { return ('No Working Video Encoder ' + [char]0x2014 + ' Recording Audio Only') }

# One argument line per encoder, in the Global Constraints order: 0.1 s of black to the null muxer.
function New-ScreenEncoderProbe {
    param([string]$Ffmpeg)
    $lines = [string[]]@($script:ScreenEncoders | ForEach-Object {
        '-hide_banner -nostdin -loglevel error -f lavfi -i color=c=black:s=320x240:d=0.1 ' + $_.Args + ' ' + $script:ScreenGop + ' -f null -'
    })
    return [AudioEngine.EncoderProbe]::new($Ffmpeg, $lines, 15000)
}

function Complete-ScreenEncoderProbe {
    param($Probe)
    $i = [int]$Probe.Result
    $script:screenEncoder = if ($i -ge 0 -and $i -lt $script:ScreenEncoders.Count) { [string]$script:ScreenEncoders[$i].Name } else { '' }
    return $script:screenEncoder
}

# Blocking form (tests, scripts). The UI starts the same probe and polls it instead.
function Get-ScreenEncoder {
    if ($null -ne $script:screenEncoder) { return $script:screenEncoder }
    $ff = Get-ScreenFfmpeg
    if (-not $ff) { return '' }
    $p = $script:screenProbe
    if ($null -eq $p) { $p = New-ScreenEncoderProbe $ff; $p.Start() }
    [void]$p.Wait(120000)
    $script:screenProbe = $null
    return (Complete-ScreenEncoderProbe $p)
}

# ddagrab's output_idx for a Screen.AllScreens index (ruling 21): the DXGI
# output with the same device name on adapter 0, else 0 with a note to log.
function Resolve-DdaOutput {
    param([int]$ScreenIndex)
    $screens = [System.Windows.Forms.Screen]::AllScreens
    if ($ScreenIndex -lt 0 -or $ScreenIndex -ge $screens.Count) {
        return [pscustomobject]@{ Index = 0; Note = ('Screen Recording: monitor {0} not found; using ddagrab output_idx=0.' -f $ScreenIndex) }
    }
    $name = [string]$screens[$ScreenIndex].DeviceName
    $adapter = -1; $idx = -1
    try { $idx = [ScreenTools.DxgiOutputs]::FindOutput($name, [ref]$adapter) } catch { $idx = -1 }
    if ($idx -ge 0 -and $adapter -eq 0) { return [pscustomobject]@{ Index = $idx; Note = '' } }
    $why = if ($idx -lt 0) { 'is not a DXGI output' } else { 'is on graphics adapter {0} (ddagrab uses adapter 0)' -f $adapter }
    return [pscustomobject]@{ Index = 0; Note = ('Screen Recording: {0} {1}; using ddagrab output_idx=0.' -f $name, $why) }
}

function Get-ScreenRecordArgs {
    param($Target, [string]$Encoder, [string]$OutPath)
    $enc = $script:ScreenEncoders | Where-Object { $_.Name -eq $Encoder } | Select-Object -First 1
    if ($null -eq $enc) { throw ('Unknown screen encoder: ' + $Encoder) }
    $script:screenArgsNote = ''
    if ($Target.Kind -eq 'window') {
        # The live window handle wins (titles change in Teams and browsers); the
        # anchored title regex is only the fallback when no live handle is known.
        $h = [IntPtr]::Zero
        if ($null -ne $Target.Hwnd) { $h = [IntPtr]$Target.Hwnd }
        $pick = if ([ScreenTools.ScreenCapture]::IsLiveWindow($h)) { 'hwnd=' + $h.ToInt64() }
                else { 'window_title=' + [ScreenTools.ScreenCapture]::GfxWindowTitleArg([string]$Target.Title) }
        $graph = 'gfxcapture=' + $pick + ':max_framerate=5,hwdownload,format=bgra'
    } else {
        $dda = Resolve-DdaOutput -ScreenIndex ([int]$Target.Index)
        $script:screenArgsNote = [string]$dda.Note
        $graph = 'ddagrab=output_idx=' + $dda.Index + ':framerate=5,hwdownload,format=bgra'
    }
    # Wall-clock packet times make ffmpeg print the first frame's capture time as
    # "start:" (the audio offset). stdin stays open for 'q'. The even crop keeps
    # 4:2:0 encoders working with odd window sizes.
    return ('-hide_banner -nostats -y -use_wallclock_as_timestamps 1 -f lavfi -i "' + $graph + '" -vf "crop=trunc(iw/2)*2:trunc(ih/2)*2" ' +
            $enc.Args + ' ' + $script:ScreenGop + ' -an ' + $script:ScreenMkvOptions + ' "' + $OutPath + '"')
}

# The input's "start:" in seconds since 1970 (wall clock) as a UTC DateTime, else $null.
function Get-ScreenStartUtc {
    param([string]$Text)
    $m = [regex]::Match([string]$Text, 'Duration: [^,\r\n]*, start: (\d+)(?:\.(\d+))?')
    if (-not $m.Success) { return $null }
    $whole = [long]$m.Groups[1].Value
    if ($whole -lt 1000000000) { return $null }   # not a wall-clock time
    $ticks = $whole * 10000000
    if ($m.Groups[2].Success) { $ticks += [long](($m.Groups[2].Value + '0000000').Substring(0, 7)) }
    return (New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)).AddTicks($ticks)
}

# Starts the mux and returns its runner (never waits). OffsetSeconds = screen
# start - audio start: the audio is shifted by its negative, so the sound heard
# at the first video frame plays at t=0 (FFmpeg drops audio before 0; a
# negative offset, screen first, starts the audio later).
function Join-ScreenAndAudio {
    param([string]$Video, [string]$Audio, [double]$OffsetSeconds, [string]$OutPath)
    $ff = Get-ScreenFfmpeg
    if (-not $ff) { throw 'FFmpeg not found' }
    $its = (-$OffsetSeconds).ToString('0.000', [Globalization.CultureInfo]::InvariantCulture)
    $argLine = '-hide_banner -nostdin -nostats -loglevel error -y -protocol_whitelist file,pipe -i "' + $Video + '" ' +
               '-protocol_whitelist file,pipe -itsoffset ' + $its + ' -i "' + $Audio + '" ' +
               '-map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -b:a 64k -movflags +faststart -f mp4 "' + $OutPath + '"'
    $r = New-Object AudioEngine.ProcRunner
    if (-not $r.Start($ff, $argLine, [IO.Path]::GetDirectoryName($OutPath), $true)) { $e = $r.Error; $r.Dispose(); throw ('Could not start ffmpeg: ' + $e) }
    return $r
}

function New-ScreenJob {
    param($Target, [string]$Dest, [string]$Stamp, [string]$Wav, [DateTime]$AudioStartUtc)
    $label = if ($Target.Short) { [string]$Target.Short } else { 'Main Monitor' }
    return @{
        State = 'new'; Target = $Target; Label = $label; Wav = $Wav; AudioStartUtc = $AudioStartUtc
        Mkv = (Join-Path $Dest ('Recording_' + $Stamp + '_screen.mkv'))
        Mp4 = (Join-Path $Dest ('Recording_' + $Stamp + '.mp4'))
        Part = (Join-Path $Dest ('Recording_' + $Stamp + '.mp4.part'))
        Runner = $null; Mux = $null; LaunchUtc = [DateTime]::MinValue; StartUtc = $null
        StopClock = $null; Killed = $false; ExitCode = $null; Log = ''; Offset = 0.0
        Hwnd = [IntPtr]::Zero; PokeClock = $null   # window targets: gfxcapture keepalive
    }
}

# A window target's live handle: its own, else looked up again by exe, then title.
function Resolve-ScreenWindow {
    param($Target)
    $h = [IntPtr]::Zero
    if ($null -ne $Target.Hwnd) { $h = [IntPtr]$Target.Hwnd }
    if ([ScreenTools.ScreenCapture]::IsLiveWindow($h)) { return $h }
    try {
        $w = [ScreenTools.ScreenCapture]::FindWindow([ScreenTools.WindowInfo[]]@([ScreenTools.ScreenCapture]::ListWindows()), [string]$Target.Exe, [string]$Target.Title)
        if ($null -ne $w) { return $w.Handle }
    } catch { }
    return [IntPtr]::Zero
}

# gfxcapture only delivers a frame when the window repaints, and ffmpeg honours
# 'q' only on the next frame. Invalidating the window (every 5 s while
# recording, every 500 ms after 'q') keeps frames coming (ruling 22).
function Step-ScreenKeepalive {
    param($Job, [double]$Seconds)
    if ($Job.Hwnd -eq [IntPtr]::Zero) { return }
    if ($null -ne $Job.PokeClock -and $Job.PokeClock.Elapsed.TotalSeconds -lt $Seconds) { return }
    [void][ScreenTools.ScreenCapture]::PokeWindow($Job.Hwnd)
    $Job.PokeClock = [Diagnostics.Stopwatch]::StartNew()
}

# Empty = missing, 0 bytes, or a Matroska header with no cluster (no frame was
# ever written). Anything else, even a file we cannot read, goes to the mux, and
# a failed mux keeps it (ruling 23).
function Test-ScreenMkvEmpty {
    param([string]$Path)
    try {
        if (-not [IO.File]::Exists($Path)) { return $true }
        $fi = New-Object IO.FileInfo($Path)
        if ($fi.Length -le 0) { return $true }
        $head = New-Object byte[] 4
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
        try { $n = $fs.Read($head, 0, 4) } finally { $fs.Dispose() }
        $isMkv = $n -eq 4 -and $head[0] -eq 0x1A -and $head[1] -eq 0x45 -and $head[2] -eq 0xDF -and $head[3] -eq 0xA3
        return ($isMkv -and -not [ScreenTools.ScreenCapture]::MkvHasFrames($Path))
    } catch { return $false }
}

function Remove-ScreenJob {
    param($Job)
    [void]$script:screenJobs.Remove($Job)
    if ($script:screenRec -eq $Job) { $script:screenRec = $null }
    if ($null -ne $Job.Runner) { try { $Job.Runner.Kill(); $Job.Runner.Dispose() } catch { }; $Job.Runner = $null }
    if ($null -ne $Job.Mux) { try { $Job.Mux.Kill(); $Job.Mux.Dispose() } catch { }; $Job.Mux = $null }
}

function Get-ScreenLogTail {
    param($Job)
    $lines = @(([string]$Job.Log -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 3)
    return ($lines -join ' / ')
}

# Moves ffmpeg's stderr into the job and reads the wall-clock start once.
function Read-ScreenLog {
    param($Job)
    if ($null -eq $Job.Runner) { return }
    $e = $Job.Runner.DrainError()
    if (-not $e) { return }
    $text = [string]$Job.Log + $e
    if ($null -eq $Job.StartUtc) { $t = Get-ScreenStartUtc $text; if ($null -ne $t) { $Job.StartUtc = $t } }
    if ($text.Length -gt 8000) { $text = $text.Substring($text.Length - 8000) }
    $Job.Log = $text
}

# Record start: called after audio capture started. Returns at once; a first
# use starts the encoder probe and the capture follows when it is done.
function Start-ScreenRecording {
    param($Target, [string]$Dest, [string]$Stamp, [string]$Wav, [DateTime]$AudioStartUtc)
    $script:screenRec = $null
    $script:screenSlowHintShown = $false
    if (-not $chkScreenRec.Checked -or $null -eq $Target) { return }
    $ff = Get-ScreenFfmpeg
    if (-not $ff -or ($null -ne $script:screenEncoder -and $script:screenEncoder -eq '')) {
        Show-Toast (Get-ScreenNoEncoderText)
        return
    }
    $job = New-ScreenJob -Target $Target -Dest $Dest -Stamp $Stamp -Wav $Wav -AudioStartUtc $AudioStartUtc
    [void]$script:screenJobs.Add($job)
    $script:screenRec = $job
    if ($null -eq $script:screenEncoder) {
        $job.State = 'probing'
        if ($null -eq $script:screenProbe) { $script:screenProbe = New-ScreenEncoderProbe $ff; $script:screenProbe.Start() }
    } else { Start-ScreenCapture $job }
    if ($script:screenJobs.Count -gt 0 -or $null -ne $script:screenProbe) { $screenTimer.Start() }
}

function Start-ScreenCapture {
    param($Job)
    $r = $null
    try {
        $target = $Job.Target
        if ($target.Kind -eq 'window') {
            $Job.Hwnd = Resolve-ScreenWindow $target
            $target = [pscustomobject]@{ Kind = 'window'; Index = 0; Exe = [string]$target.Exe; Title = [string]$target.Title; Hwnd = $Job.Hwnd; Key = [string]$target.Key; Label = [string]$target.Label; Short = [string]$target.Short }
        }
        $argLine = Get-ScreenRecordArgs -Target $target -Encoder $script:screenEncoder -OutPath $Job.Mkv
        if ($script:screenArgsNote) { Add-Line $txtLiveFeed ('[Warning] ' + $script:screenArgsNote) }
        $r = New-Object AudioEngine.ProcRunner
        if (-not $r.StartWithInput((Get-ScreenFfmpeg), $argLine, [IO.Path]::GetDirectoryName($Job.Mkv))) { throw $r.Error }
    } catch {
        if ($null -ne $r) { $r.Dispose() }
        Remove-ScreenJob $Job
        Show-Toast 'Could Not Record the Screen'
        Add-Line $txtLiveFeed ('[Warning] Screen recording could not start: ' + $_.Exception.Message)
        return
    }
    $Job.Runner = $r
    $Job.LaunchUtc = [DateTime]::UtcNow
    $Job.State = 'recording'
    Add-Line $txtLiveFeed ('Screen Recording: {0}, 5 fps ({1})' -f $Job.Label, $script:screenEncoder)
}

# Stop: send 'q' and return. The 5 s grace, the kill and the mux run on $screenTimer.
function Request-ScreenStop {
    $job = $script:screenRec
    $script:screenRec = $null
    if ($null -eq $job) { return }
    if ($job.State -eq 'probing') { Remove-ScreenJob $job; return }   # the probe still finishes and is cached
    if ($job.State -eq 'recording') {
        [void]$job.Runner.WriteInput('q')
        $job.StopClock = [Diagnostics.Stopwatch]::StartNew()
        $job.State = 'stopping'
        $job.PokeClock = $null
        Step-ScreenKeepalive $job 0.5   # a window must repaint once for 'q' to be seen
    } elseif ($job.State -eq 'exited') { $job.State = 'waitmux' }
    $screenTimer.Start()
}

function Complete-ScreenCapture {
    param($Job)
    Read-ScreenLog $Job
    $Job.ExitCode = $Job.Runner.ExitCode
    try { $Job.Runner.Dispose() } catch { }
    $Job.Runner = $null
}

function Start-ScreenMux {
    param($Job)
    if (Test-ScreenMkvEmpty $Job.Mkv) {
        Remove-Item -LiteralPath $Job.Mkv -Force -ErrorAction SilentlyContinue
        Add-Line $txtLiveFeed '[Warning] The screen recording produced no video.'
        Remove-ScreenJob $Job; return
    }
    if (-not [IO.File]::Exists($Job.Wav)) {
        Add-Line $txtLiveFeed ('[Warning] No master audio to join. The screen recording is kept: ' + $Job.Mkv)
        Remove-ScreenJob $Job; return
    }
    $start = $Job.StartUtc
    if ($null -eq $start) {
        $start = $Job.LaunchUtc
        Add-Line $txtLiveFeed '[Warning] Screen start time not reported by ffmpeg; aligned to the launch time.'
    }
    $Job.Offset = if ($Job.AudioStartUtc.Ticks -gt 0 -and $start.Ticks -gt 0) { ($start - $Job.AudioStartUtc).TotalSeconds } else { 0.0 }
    Remove-Item -LiteralPath $Job.Part -Force -ErrorAction SilentlyContinue
    try {
        $Job.Mux = Join-ScreenAndAudio -Video $Job.Mkv -Audio $Job.Wav -OffsetSeconds $Job.Offset -OutPath $Job.Part
        $Job.State = 'muxing'
    } catch {
        Add-Line $txtLiveFeed ('[Warning] Could not join screen and audio (' + $_.Exception.Message + '). The screen recording is kept: ' + $Job.Mkv)
        Remove-ScreenJob $Job
    }
}

function Complete-ScreenMux {
    param($Job)
    $code = $Job.Mux.ExitCode
    $err = ([string]$Job.Mux.DrainError()).Trim()
    try { $Job.Mux.Dispose() } catch { }
    $Job.Mux = $null
    $ok = $code -eq 0
    if ($ok) {
        try {
            if ((New-Object IO.FileInfo($Job.Part)).Length -le 0) { throw 'empty output' }
            [IO.File]::Move($Job.Part, $Job.Mp4)
        } catch { $ok = $false; if (-not $err) { $err = $_.Exception.Message } }
    }
    if ($ok) {
        Remove-Item -LiteralPath $Job.Mkv -Force -ErrorAction SilentlyContinue
        Add-Line $txtLiveFeed ('Screen Recording Saved: ' + $Job.Mp4)
    } else {
        Remove-Item -LiteralPath $Job.Part -Force -ErrorAction SilentlyContinue
        $tail = (@(($err -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 2) -join ' / ')
        Add-Line $txtLiveFeed ('[Warning] Could not join screen and audio (exit ' + $code + ': ' + $tail + '). The screen recording is kept: ' + $Job.Mkv)
    }
    Remove-ScreenJob $Job
}

# Spec 5.7: live has the CPU to itself and the transcript comes first, so a mux
# waits while a Stop runs, while the next recording runs and while any final pass
# job is unfinished (the save of a meeting already waits for its mux).
function Test-ScreenMuxAllowed {
    return [bool](-not $script:finalizing -and -not $script:recordingSessionActive -and -not $script:finalPassActive)
}

# $screenTimer tick (250 ms): only polls and launches, never waits.
function Step-ScreenJobs {
    $p = $script:screenProbe
    if ($null -ne $p -and $p.IsDone) {
        $script:screenProbe = $null
        $enc = Complete-ScreenEncoderProbe $p
        foreach ($job in @($script:screenJobs | Where-Object { $_.State -eq 'probing' })) {
            if ($enc) { Start-ScreenCapture $job }
            else {
                Remove-ScreenJob $job
                Show-Toast (Get-ScreenNoEncoderText)
                Add-Line $txtLiveFeed '[Warning] No video encoder worked (h264_qsv, h264_nvenc, h264_amf, h264_mf, libx264); recording audio only.'
            }
        }
    }
    foreach ($job in @($script:screenJobs)) {
        if ($job.State -eq 'recording') {
            Read-ScreenLog $job
            if ($job.Runner.HasExited) {
                Complete-ScreenCapture $job
                # Decided by the file alone (ruling 23): Start-ScreenMux falls back to
                # the launch time when ffmpeg never printed its start.
                if (-not (Test-ScreenMkvEmpty $job.Mkv)) {
                    $job.State = 'exited'
                    Add-Line $txtLiveFeed ('[Warning] Screen recording stopped early (ffmpeg exit {0}); what was recorded is kept.' -f $job.ExitCode)
                } else {
                    Remove-Item -LiteralPath $job.Mkv -Force -ErrorAction SilentlyContinue
                    Show-Toast 'Could Not Record the Screen'
                    Add-Line $txtLiveFeed ('[Warning] Screen recording failed: ' + (Get-ScreenLogTail $job))
                    Remove-ScreenJob $job
                }
            } else { Step-ScreenKeepalive $job 5 }
        } elseif ($job.State -eq 'stopping') {
            Read-ScreenLog $job
            if ($job.Runner.HasExited) { Complete-ScreenCapture $job; $job.State = 'waitmux' }
            elseif (-not $job.Killed -and $job.StopClock.Elapsed.TotalSeconds -ge 5) {
                $job.Runner.Kill(); $job.Killed = $true
                if ($job.Target.Kind -eq 'window') {
                    Add-Line $txtLiveFeed ('[Warning] The window did not respond ' + [char]0x2014 + ' the end of the screen recording may be missing.')
                } else { Add-Line $txtLiveFeed '[Warning] Screen recorder did not stop within 5 s; it was ended.' }
            } elseif (-not $job.Killed) { Step-ScreenKeepalive $job 0.5 }
            elseif ($job.Killed -and $job.StopClock.Elapsed.TotalSeconds -ge 8) { Complete-ScreenCapture $job; $job.State = 'waitmux' }
        } elseif ($job.State -eq 'waitmux') {
            # Never compete with a Stop, the next recording or a final pass job.
            if (Test-ScreenMuxAllowed) { Start-ScreenMux $job }
        } elseif ($job.State -eq 'muxing') {
            if ($job.Mux.HasExited) { Complete-ScreenMux $job }
        }
    }
    if ($script:screenJobs.Count -eq 0 -and $null -eq $script:screenProbe) { $screenTimer.Stop() }
}

# App closing: 'q' (a short grace) then kill. The mkv stays, no mux.
function Stop-ScreenRecording {
    param([switch]$Closing)
    $screenTimer.Stop()
    if ($null -ne $script:screenProbe) { try { $script:screenProbe.Cancel() } catch { }; $script:screenProbe = $null }
    $script:screenRec = $null
    $running = New-Object System.Collections.ArrayList
    foreach ($job in @($script:screenJobs)) {
        if ($null -ne $job.Runner -and -not $job.Runner.HasExited) {
            [void]$job.Runner.WriteInput('q'); [void]$running.Add($job)
            if ($job.Hwnd -ne [IntPtr]::Zero) { [void][ScreenTools.ScreenCapture]::PokeWindow($job.Hwnd) }
        }
        if ($null -ne $job.Mux) { try { $job.Mux.Kill() } catch { } }
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    foreach ($job in $running) { $left = 1500 - [int]$clock.ElapsedMilliseconds; if ($left -gt 0) { $job.Runner.WaitForExit($left) } }
    foreach ($job in @($script:screenJobs)) {
        $hadMux = $null -ne $job.Mux
        if ($hadMux) { try { $job.Mux.WaitForExit(1000) } catch { } }
        Remove-ScreenJob $job
        if ($hadMux) { Remove-Item -LiteralPath $job.Part -Force -ErrorAction SilentlyContinue }
    }
    $script:screenJobs.Clear()
}

# Spec 5.8: a slow live engine while the screen is recorded gets one hint per recording.
# Fed the spec 5.2 lag (not v1 delay), so a long healthy sentence never triggers it.
function Update-ScreenSlowHint {
    param([double]$Delay)
    if ($Delay -le 15 -or $script:screenSlowHintShown) { return }
    $job = $script:screenRec
    if ($null -eq $job -or $job.State -ne 'recording') { return }
    $script:screenSlowHintShown = $true
    Show-Toast ('Transcription is falling behind ' + [char]0x2014 + ' try turning off screen recording.')
}

# ==============================================================================
#  SNAPSHOTS
# ==============================================================================
# Every 5 s while recording, the chosen monitor or window is captured on the UI
# thread (about 70 ms at 1080p). A frame is written to <session>\snapshots only
# when it changed (thumb diff > 6) or 120 s have passed. A black window capture
# falls back to a one-frame FFmpeg gfxcapture run that is only ever polled.
function Get-SnapKey($Entry) {
    if ($Entry.Kind -eq 'monitor') { return 'monitor:' + $Entry.Index }
    return 'window:' + $Entry.Exe + '|' + $Entry.Title
}

function Update-SnapTargets {
    param([string]$SelectKey, [switch]$RecordStart)
    $fromCurrent = $false
    if ([string]::IsNullOrEmpty($SelectKey)) {
        # A refresh (DropDown, Record start) retries the saved choice: its window may have opened since.
        if ($script:snapSavedKey) { $SelectKey = [string]$script:snapSavedKey; $fromCurrent = $true }
        elseif ($cmbSnapTarget.SelectedIndex -ge 0 -and $cmbSnapTarget.SelectedIndex -lt $script:snapTargets.Count) {
            $SelectKey = $script:snapTargets[$cmbSnapTarget.SelectedIndex].Key
            $fromCurrent = $true
        }
    }
    $prev = Get-SnapEntry
    $entries = New-Object Collections.ArrayList
    # monitor:<n> is the ordinal in primary-first order (0 = primary screen), not the AllScreens index.
    $screens = @([System.Windows.Forms.Screen]::AllScreens)
    $order = [ScreenTools.ScreenCapture]::PrimaryFirstOrder([bool[]]@($screens | ForEach-Object { [bool]$_.Primary }))
    [void]$entries.Add([pscustomobject]@{ Kind = 'monitor'; Index = [int]$order[0]; Exe = ''; Title = ''; Hwnd = [IntPtr]::Zero; Key = 'monitor:0'; Label = 'Main Monitor'; Short = 'Main Monitor' })
    for ($i = 1; $i -lt $order.Count; $i++) {
        [void]$entries.Add([pscustomobject]@{ Kind = 'monitor'; Index = [int]$order[$i]; Exe = ''; Title = ''; Hwnd = [IntPtr]::Zero; Key = 'monitor:' + $i; Label = ('Monitor {0}' -f ($i + 1)); Short = ('Monitor {0}' -f ($i + 1)) })
    }
    try {
        foreach ($w in [ScreenTools.ScreenCapture]::ListWindows()) {
            $title = [string]$w.Title
            # Ruling 28: a long title is cut at a word with no glyph; the selected one's whole title is the tooltip.
            $shown = Get-WordCut $title 70
            $short = Get-WordCut $title 40
            $e = [pscustomobject]@{ Kind = 'window'; Index = 0; Exe = [string]$w.ExeName; Title = $title; Hwnd = $w.Handle; Key = ''; Label = ($shown + ' ' + [char]0x2014 + ' ' + $w.ExeName); Short = $short }
            $e.Key = Get-SnapKey $e
            [void]$entries.Add($e)
        }
    } catch { }
    $pick = 0
    if ($SelectKey) {
        $hit = -1
        for ($i = 0; $i -lt $entries.Count; $i++) { if ($entries[$i].Key -eq $SelectKey) { $hit = $i; break } }
        if ($hit -lt 0 -and $SelectKey.StartsWith('window:')) {
            # Re-match a saved window by exe, then by title; otherwise the main monitor.
            $rest = $SelectKey.Substring(7); $bar = $rest.IndexOf('|')
            $exe = if ($bar -ge 0) { $rest.Substring(0, $bar) } else { $rest }
            $ttl = if ($bar -ge 0) { $rest.Substring($bar + 1) } else { '' }
            $found = [ScreenTools.ScreenCapture]::FindWindow([ScreenTools.WindowInfo[]]@([ScreenTools.ScreenCapture]::ListWindows()), $exe, $ttl)
            if ($null -ne $found) { for ($i = 0; $i -lt $entries.Count; $i++) { if ($entries[$i].Kind -eq 'window' -and $entries[$i].Hwnd -eq $found.Handle) { $hit = $i; break } } }
        }
        if ($hit -ge 0) { $pick = $hit }
        elseif ($fromCurrent -and $script:recordingSessionActive -and $null -ne $prev -and $prev.Kind -eq 'window' -and
                (-not $RecordStart -or [ScreenTools.ScreenCapture]::IsLiveWindow($prev.Hwnd))) {
            # Mid-recording the chosen window stays selected even if it is no longer listed. At
            # Record start only while it still exists: a window closed before Record falls back.
            [void]$entries.Add($prev); $pick = $entries.Count - 1
        }
    }
    $script:snapTargets = @($entries)
    $script:snapRebuilding = $true
    try {
        $cmbSnapTarget.BeginUpdate()
        $cmbSnapTarget.Items.Clear()
        foreach ($e in $entries) { [void]$cmbSnapTarget.Items.Add($e.Label) }
        $cmbSnapTarget.SelectedIndex = $pick
        $cmbSnapTarget.EndUpdate()
        $cmbSnapTarget.DropDownWidth = [Math]::Max($cmbSnapTarget.Width, 520)
    } finally { $script:snapRebuilding = $false }
    Update-SnapTargetTip
}

# The snapshot target box's tooltip: the selected window's whole title when its entry is cut.
function Update-SnapTargetTip {
    if ($null -eq $tipControlBar -or $null -eq $cmbSnapTarget) { return }
    $e = Get-SnapEntry
    $tip = ''
    if ($null -ne $e -and $e.Kind -eq 'window' -and [string]$e.Short -cne [string]$e.Title) { $tip = [string]$e.Title + ' ' + [char]0x2014 + ' ' + [string]$e.Exe }
    if ($tipControlBar.GetToolTip($cmbSnapTarget) -cne $tip) { $tipControlBar.SetToolTip($cmbSnapTarget, $tip) }
}

# $cmbSnapTarget.SelectedIndexChanged outside a rebuild: the user picked a target.
function Save-SnapPick {
    if ($script:snapRebuilding) { return }
    $e = Get-SnapEntry
    if ($null -eq $e) { return }
    $script:snapSavedKey = [string]$e.Key
    if ($null -ne $script:Settings) { $script:Settings.SnapshotTarget = $script:snapSavedKey }
    Update-SnapTargetTip
}

# Record start: look for the saved window again before snapshots and screen recording
# pick their target. Returns the feed note when it is still missing (not open yet, or
# closed since it was picked), else $null. The saved choice itself is kept.
function Resolve-SnapTargetForRecording {
    try { Update-SnapTargets -RecordStart } catch { }
    $key = [string]$script:snapSavedKey
    if (-not $key.StartsWith('window:')) { return $null }
    $e = Get-SnapEntry
    if ($null -ne $e -and $e.Kind -eq 'window') { return $null }
    $rest = $key.Substring(7); $bar = $rest.IndexOf('|')
    $name = if ($bar -ge 0 -and $bar -lt $rest.Length - 1) { $rest.Substring($bar + 1) } elseif ($bar -ge 0) { $rest.Substring(0, $bar) } else { $rest }
    return 'Cannot find ' + $name + '; capturing the main monitor for now.'
}

function Get-SnapEntry {
    $i = $cmbSnapTarget.SelectedIndex
    if ($i -ge 0 -and $i -lt $script:snapTargets.Count) { return $script:snapTargets[$i] }
    return $null
}

function Get-SnapLabel {
    $e = Get-SnapEntry
    if ($null -eq $e) { return 'Main Monitor' }
    return [string]$e.Short
}

# Captures the selected target. Returns the bitmap, or $null when the window is
# gone or minimized (the caller counts that as a failed tick).
function Get-SnapBitmap {
    $e = Get-SnapEntry
    if ($null -eq $e) { return $null }
    if ($e.Kind -eq 'monitor') { return [ScreenTools.ScreenCapture]::CaptureMonitor([int]$e.Index) }
    $bmp = [ScreenTools.ScreenCapture]::CaptureWindow($e.Hwnd)
    if ($null -eq $bmp) {
        # The handle may be stale (window re-created): look the window up again.
        $w = [ScreenTools.ScreenCapture]::FindWindow([ScreenTools.WindowInfo[]]@([ScreenTools.ScreenCapture]::ListWindows()), $e.Exe, $e.Title)
        if ($null -ne $w) { $e.Hwnd = $w.Handle; $bmp = [ScreenTools.ScreenCapture]::CaptureWindow($w.Handle) }
    }
    return $bmp
}

function Get-SnapPath {
    $dir = Join-Path $script:liveSessionDir 'snapshots'
    $base = 'snap_' + (Get-Date).ToString('HHmmss')
    $path = Join-Path $dir ($base + '.jpg')
    $n = 2
    while ([IO.File]::Exists($path)) { $path = Join-Path $dir ('{0}_{1}.jpg' -f $base, $n); $n++ }
    return $path
}

# Writes the frame when it changed, 120 s have passed, or $Force. Returns the path or ''.
function Save-Snapshot {
    param($Bitmap, [bool]$Force)
    $thumb = [ScreenTools.ScreenCapture]::Thumb($Bitmap)
    $diff = [ScreenTools.ScreenCapture]::ThumbDiff($script:snapThumb, $thumb)
    $age = if ($script:snapLastSave -eq [DateTime]::MinValue) { 1e9 } else { ([DateTime]::Now - $script:snapLastSave).TotalSeconds }
    if (-not $Force -and -not [ScreenTools.ScreenCapture]::ShouldSave($diff, $age)) { return '' }
    $path = Get-SnapPath
    [ScreenTools.ScreenCapture]::SaveJpeg($Bitmap, $path, 1600, 80)
    $script:snapThumb = $thumb
    $script:snapLastSave = [DateTime]::Now
    $script:liveLatestSnapshot = $path
    return $path
}

function Set-SnapshotClipboard([string]$Path) {
    $bitmap = $null
    try {
        $ms = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($Path))
        try { $tmp = New-Object System.Drawing.Bitmap($ms); try { $bitmap = New-Object System.Drawing.Bitmap($tmp) } finally { $tmp.Dispose() } }
        finally { $ms.Dispose() }
        [System.Windows.Forms.Clipboard]::SetImage($bitmap)
        return $true
    } catch { return $false }
    finally { if ($null -ne $bitmap) { $bitmap.Dispose() } }
}

function Register-SnapFailure {
    $script:snapFails++
    if ($script:snapFails -ge 3 -and -not $script:snapToastShown) {
        $script:snapToastShown = $true
        Show-Toast ('Could Not Capture ' + (Get-SnapLabel))
    }
}
function Register-SnapSuccess { $script:snapFails = 0; $script:snapToastShown = $false }

function Start-SnapFallback {
    param($Entry, [bool]$Force, [bool]$Clipboard)
    # The ffmpeg bundled next to the app wins over one on PATH.
    $ffmpeg = Join-Path $WhisperDir 'ffmpeg.exe'
    if (-not [IO.File]::Exists($ffmpeg)) { $ffmpeg = $script:FfmpegPath }
    if (-not $ffmpeg -or $Entry.Kind -ne 'window') { return $false }
    $png = Join-Path $script:tempDir 'snap_gfx.png'
    Remove-Item -LiteralPath $png -Force -ErrorAction SilentlyContinue
    $graph = 'gfxcapture=window_title=' + [ScreenTools.ScreenCapture]::GfxWindowTitleArg([string]$Entry.Title) + ':max_framerate=5,hwdownload,format=bgra'
    $argLine = '-hide_banner -loglevel error -y -f lavfi -i "' + $graph + '" -frames:v 1 "' + $png + '"'
    try { $runner = Start-Child -FilePath $ffmpeg -Arguments $argLine -Redirect } catch { return $false }
    $script:snapJob = @{ Runner = $runner; Png = $png; Started = [DateTime]::Now; Force = $Force; Clipboard = $Clipboard }
    # Polled on its own short timer, so a manual snapshot works with the 5 s timer off.
    $snapJobTimer.Start()
    return $true
}

# Kills and forgets the pending fallback runner and its PNG.
function Clear-SnapJob {
    $job = $script:snapJob
    $script:snapJob = $null
    $snapJobTimer.Stop()
    if ($null -eq $job) { return }
    try { $job.Runner.Kill() } catch { }
    try { [void]$script:childProcs.Remove($job.Runner); $job.Runner.Dispose() } catch { }
    Remove-Item -LiteralPath $job.Png -Force -ErrorAction SilentlyContinue
}

# Polls the FFmpeg fallback. Returns $true while it is still running.
function Receive-SnapFallback {
    $job = $script:snapJob
    if ($null -eq $job) { return $false }
    $runner = $job.Runner
    $timedOut = ([DateTime]::Now - $job.Started).TotalSeconds -gt 15
    # gfxcapture can linger after writing its one frame: a PNG that opens exclusively is complete.
    $ready = $false
    if (-not $runner.HasExited -and [IO.File]::Exists($job.Png)) {
        try { $fs = [IO.File]::Open($job.Png, 'Open', 'Read', 'None'); try { $ready = $fs.Length -gt 0 } finally { $fs.Dispose() } } catch { }
    }
    if (-not $runner.HasExited -and -not $timedOut -and -not $ready) { return $true }
    $script:snapJob = $null
    $snapJobTimer.Stop()
    $wasRunning = -not $runner.HasExited
    if ($wasRunning) { $runner.Kill() }
    $exitOk = $runner.HasExited -and $runner.ExitCode -eq 0
    try { [void]$script:childProcs.Remove($runner); $runner.Dispose() } catch { }
    $ok = $false
    if (($ready -or $exitOk) -and [IO.File]::Exists($job.Png)) {
        $bmp = $null
        try {
            $ms = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($job.Png))
            try { $tmp = New-Object System.Drawing.Bitmap($ms); try { $bmp = New-Object System.Drawing.Bitmap($tmp) } finally { $tmp.Dispose() } }
            finally { $ms.Dispose() }
            if (-not [ScreenTools.ScreenCapture]::IsMostlyBlack($bmp)) {
                $path = Save-Snapshot -Bitmap $bmp -Force $job.Force
                $ok = $true
                if ($job.Clipboard -and $path) { Show-Toast $(if (Set-SnapshotClipboard $path) { 'Snapshot Saved and Copied' } else { 'Clipboard Busy, Try Again' }) }
            }
        } catch { } finally { if ($null -ne $bmp) { $bmp.Dispose() } }
    }
    Remove-Item -LiteralPath $job.Png -Force -ErrorAction SilentlyContinue
    if ($ok) { Register-SnapSuccess; $script:snapBlackFails = 0 }
    else {
        Register-SnapFailure
        $script:snapBlackFails++
        if ($script:snapBlackFails -ge 3) { $script:snapBackoffUntil = [DateTime]::Now.AddSeconds(60) }   # then retry once a minute
    }
    return $false
}

function Invoke-SnapshotTick {
    param([switch]$Manual)
    if (-not $script:recordingSessionActive -or [string]::IsNullOrEmpty($script:liveSessionDir)) { return }
    if ($script:snapJob) {
        if (Receive-SnapFallback) { if ($Manual) { Show-Toast 'One Moment, Still Taking the Snapshot' }; return }
    }
    $e = Get-SnapEntry
    if ($null -eq $e) { return }
    $bmp = Get-SnapBitmap
    try {
        if ($null -eq $bmp) {
            # Gone or minimized: skip quietly; one toast after three misses in a row.
            Register-SnapFailure
            if ($Manual) { Show-Toast ('Could Not Capture ' + (Get-SnapLabel)) }
            return
        }
        if ($e.Kind -eq 'window' -and [ScreenTools.ScreenCapture]::IsMostlyBlack($bmp)) {
            if (-not $Manual -and [DateTime]::Now -lt $script:snapBackoffUntil) { return }   # backing off after repeated black results
            if (-not (Start-SnapFallback -Entry $e -Force ([bool]$Manual) -Clipboard ([bool]$Manual))) {
                Register-SnapFailure
                if ($Manual) { Show-Toast ('Could Not Capture ' + (Get-SnapLabel)) }
            }
            return
        }
        Register-SnapSuccess
        $path = Save-Snapshot -Bitmap $bmp -Force ([bool]$Manual)
        if ($Manual -and $path) { Show-Toast $(if (Set-SnapshotClipboard $path) { 'Snapshot Saved and Copied' } else { 'Snapshot Saved (Clipboard Busy)' }) }
    } finally { if ($null -ne $bmp) { $bmp.Dispose() } }
}

function Start-Snapshots {
    $script:snapThumb = $null; $script:snapLastSave = [DateTime]::MinValue
    $script:snapFails = 0; $script:snapToastShown = $false
    $script:snapBlackFails = 0; $script:snapBackoffUntil = [DateTime]::MinValue
    Clear-SnapJob
    $btnSnapshot.Enabled = $true
    if (-not $chkSnap.Checked) { $script:snapActive = $false; return }
    $script:snapActive = $true
    $snapTimer.Start()
    try { Invoke-SnapshotTick } catch { }
}

function Stop-Snapshots {
    $snapTimer.Stop()
    $script:snapActive = $false
    Clear-SnapJob
    $btnSnapshot.Enabled = $false
}

function Reset-LiveFeed {
    $script:feedPartialStart = -1; $script:feedPartialText = ''; $script:feedPrevPartial = ''; $script:feedPartialPrefix = ''
    $script:feedLineCount = 0; $script:feedVersion = -1; $script:feedStatusClock = $null
    if ($null -ne $txtLiveFeed -and -not $txtLiveFeed.IsDisposed -and $txtLiveFeed.TextLength -gt 0) { $txtLiveFeed.Clear() }
    if ($null -eq $script:feedLineMap) { $script:feedLineMap = New-Object 'System.Collections.Generic.List[int]' } else { $script:feedLineMap.Clear() }
    if ($null -ne $btnNewLines) { $btnNewLines.Visible = $false }
    if ($null -ne $pnlSelBar) { $pnlSelBar.Visible = $false }
    $script:feedCaretPick = $false
}

# $feedTimer tick: renders new committed lines (muted timestamp, ink text) and the ongoing line
# (always last: the stable prefix in soft grey, the rest in light italic, spec 5.1.7), refreshes
# the stream-info label, keeps the store's language label in step with the transcriber, and writes
# status.json at most once per second. The user's selection and scroll position stay put.
function Update-LiveFeed {
    param([switch]$Force)
    $store = $script:liveStore
    if ($null -eq $store) { return }
    $t = $script:liveTranscriber
    if ($null -ne $t) {
        try {
            $label = [string]$t.LanguageLabel
            if ($label -and $label -ne $store.Info.LanguageLabel) { $store.SetLanguageLabel($label) }
        } catch { }
    }
    $delay = Get-LiveDelaySeconds
    $lag = Get-LiveLagSeconds
    Update-ScreenSlowHint $lag
    if ($script:recordingSessionActive) {
        Update-LagPill $lag
        if ($null -ne $script:lagClock) { Step-LagWarning -Lag $lag -NowMs $script:lagClock.ElapsedMilliseconds }
    }
    if ($Force -or $null -eq $script:feedStatusClock -or $script:feedStatusClock.ElapsedMilliseconds -ge 1000) {
        $script:feedStatusClock = [Diagnostics.Stopwatch]::StartNew()
        $recording = [bool]($script:recordingSessionActive -and [AudioEngine.CoreAudio]::IsRecording)
        try { $store.UpdateStatus([Math]::Round($delay, 1), [Math]::Round($lag, 1), [string]$script:liveLatestSnapshot, $recording) } catch { }
    }
    $version = $store.Version
    if (-not $Force -and $version -eq $script:feedVersion) { return }
    $script:feedVersion = $version

    $box = $txtLiveFeed
    if ($null -ne $box -and -not $box.IsDisposed) {
        $lines = $store.Lines()
        if ([int]$script:feedLineCount -gt $lines.Length) { $script:feedLineCount = $lines.Length }
        $partial = [string]$store.Partial
        $newLines = $lines.Length -gt [int]$script:feedLineCount
        if ($newLines -or $partial -ne [string]$script:feedPartialText -or ($partial -and $script:feedPartialStart -lt 0)) {
            $st = Enter-FeedEdit $box
            try {
                Remove-FeedPartial $box
                $inv = [Globalization.CultureInfo]::InvariantCulture
                for ($i = [int]$script:feedLineCount; $i -lt $lines.Length; $i++) {
                    $l = $lines[$i]
                    $script:feedPrevPartial = ''   # a new utterance never shares a stable prefix with the last one
                    Add-FeedLine $box @(@{ T = ('[' + $l.WallClock.ToString('HH:mm:ss', $inv) + '] '); C = $Theme.InkMuted },
                                        @{ T = (' ' + $l.Text); C = $Theme.Ink }) $i
                    $st.Added++
                }
                $script:feedLineCount = $lines.Length
                $script:feedPartialText = $partial
                if ($partial) {
                    # Display only: Copy for AI and MCP read the whole partial from the store.
                    if ($partial -ne [string]$script:feedPrevPartial) {
                        $script:feedPartialPrefix = [AudioEngine.LiveFormat]::StablePrefix([string]$script:feedPrevPartial, $partial)
                        $script:feedPrevPartial = $partial
                    }
                    $prefix = [string]$script:feedPartialPrefix
                    $start = $box.TextLength
                    Add-FeedLine $box @(@{ T = ('[' + (Get-Date -Format 'HH:mm:ss') + '] '); C = $Theme.InkMuted },
                                        @{ T = (' ' + $prefix); C = $Theme.InkSoft },
                                        @{ T = $partial.Substring($prefix.Length); C = $Theme.InkMuted; I = $true }) -1
                    $script:feedPartialStart = $start
                }
                $st.Removed += Limit-FeedLength $box
            } finally { Exit-FeedEdit $box $st }
        }
    }

    if ($null -eq $lblStreamInfo) { return }
    $snapText = if ($script:snapActive) { ' ' + [char]0xB7 + ' Capturing ' + (Get-SnapLabel) } else { '' }
    $langText = Get-LanguageCaption ([string]$store.Info.LanguageLabel)
    # The lag pill and the banner own the delay now (spec 5.2); the label shows engine and language only.
    $color = $Theme.InkMuted
    if ($script:liveEngine -eq 'fallback') { $text = 'Live Engine: Basic (Slower)' + $snapText }
    elseif ($script:liveEngine -eq 'server') {
        $text = '{0} Local {1} Language: {2}' -f [char]0x25CF, [char]0xB7, $langText
        $text += $snapText
    } elseif ($script:liveEngine -eq 'cloud') {
        # Spec 5.3: the paid engine is named on screen for the whole recording, not only in a tooltip.
        $text = '{0} Cloud (Soniox) {1} Language: {2}' -f [char]0x25CF, [char]0xB7, $langText
        $text += $snapText
    } else { return }
    Set-FitText $lblStreamInfo $text $tipControlBar
    if ($lblStreamInfo.ForeColor -ne $color) { $lblStreamInfo.ForeColor = $color }
}

function Stop-Children {
    foreach ($p in @($script:childProcs)) {
        try { if ($null -ne $p) { $p.Kill(); $p.Dispose() } } catch { }
    }
    $script:childProcs.Clear()
}

# Drop finished runners so a long session does not accumulate handles. The snapshot
# job's runner stays: Receive-SnapFallback still reads it after it exits, then disposes it.
function Clear-FinishedChildren {
    $owned = if ($null -ne $script:snapJob) { $script:snapJob.Runner } else { $null }
    $live = New-Object System.Collections.ArrayList
    foreach ($p in @($script:childProcs)) {
        try {
            if ($null -ne $p -and ((-not $p.HasExited) -or [object]::ReferenceEquals($p, $owned))) { [void]$live.Add($p) }
            elseif ($null -ne $p) { $p.Dispose() }
        } catch { }
    }
    $script:childProcs = $live
}

# Pumps the UI while a child process runs so the window never greys out.
#
# DoEvents re-enters the message loop, so anything it dispatches - a timer tick,
# a button click - can call back into this function and start another pump on
# top of this one. Nested far enough that overflows the stack and Windows kills
# the process with no error at all. UiBusy marks a pump as active so handlers
# that would recurse bail out instead.
$script:uiBusy = $false

function Wait-ForProcess {
    param($Runner, [switch]$Cancellable, [scriptblock]$OnOutput, [double]$TimeoutSeconds = 0)
    if ($null -eq $Runner) { throw 'No child process was started.' }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $errorTail = New-Object Text.StringBuilder
    $outer = $script:uiBusy
    $script:uiBusy = $true
    try {
        while ($null -ne $Runner -and -not $Runner.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()
            if ($Cancellable -and $script:cancelRequested) { $Runner.Kill(); $Runner.WaitForExit(2000); return $false }
            if ($TimeoutSeconds -gt 0 -and $watch.Elapsed.TotalSeconds -gt $TimeoutSeconds) { $Runner.Kill(); $Runner.WaitForExit(2000); throw 'The child process timed out and was stopped.' }
            $outText=$Runner.DrainOutput();$errText=$Runner.DrainError()
            [void]$errorTail.Append($errText)
            if($errorTail.Length -gt 32768){[void]$errorTail.Remove(0,$errorTail.Length-32768)}
            if ($OnOutput) { & $OnOutput $outText $errText }
            Start-Sleep -Milliseconds 35
        }
        # one last sweep so trailing output is not lost
        $outText=$Runner.DrainOutput();$errText=$Runner.DrainError();[void]$errorTail.Append($errText)
        if($errorTail.Length -gt 32768){[void]$errorTail.Remove(0,$errorTail.Length-32768)}
        if ($OnOutput) { & $OnOutput $outText $errText }
        [System.Windows.Forms.Application]::DoEvents()
        if ($Cancellable -and $script:cancelRequested) { return $false }
        if ($Runner.ExitCode -ne 0) { throw "Child process failed (exit $($Runner.ExitCode)). $($errorTail.ToString())" }
        return $true
    }
    finally { $script:uiBusy = $outer }
}

# ==============================================================================
#  TRANSCRIPT FORMATTING
# ==============================================================================
function Format-Transcript {
    param([string]$JsonPath, [string[]]$Vocabulary, [string[]]$Header)

    $json = Get-Content -LiteralPath $JsonPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $json -or -not ($json.PSObject.Properties.Name -contains 'transcription') -or $json.transcription -isnot [System.Collections.IList]) { throw 'Whisper JSON has an invalid transcription schema.' }
    $lines = New-Object System.Collections.Generic.List[string]
    $lowConf = 0; $corrected = 0; $totalTokens = 0; [double]$confSum = 0

    if ($null -ne $json.transcription) {
        foreach ($seg in $json.transcription) {
            $from = "$($seg.timestamps.from)"
            if ($from -match '(\d{2}:\d{2}:\d{2})') { $from = $matches[1] }
            $text = ''

            if ($null -ne $seg.tokens) {
                foreach ($tok in $seg.tokens) {
                    $w = [string]$tok.text
                    # Control tokens come in two shapes: [_BEG_] / [_TT_123] and
                    # <|endoftext|> / <|en|>. Neither is speech.
                    if ($w -match '^\s*\[_' -or $w -match '^\s*<\|') { continue }
                    $p = 1.0
                    try { $p = [double]$tok.p } catch { }
                    $totalTokens++; $confSum += $p

                    $trimmed = $w.Trim()
                    if ($p -lt 0.85 -and $p -gt 0.30 -and $Vocabulary.Count -gt 0 -and $trimmed.Length -gt 3) {
                        foreach ($v in $Vocabulary) {
                            if ([string]::IsNullOrWhiteSpace($v)) { continue }
                            if ([AudioEngine.CoreAudio]::Levenshtein($trimmed.ToLower(), $v.ToLower()) -le 2) {
                                $w = $w.Replace($trimmed, $v); $corrected++; break
                            }
                        }
                    }
                    # Only flag whole words. Whisper splits words into sub-word
                    # pieces ("Haw"+"aii"+"an") and assigns low probability to
                    # punctuation, so marking any low-probability token would
                    # both litter the page and cut words in half. A leading
                    # space is what identifies the start of a new word.
                    if ($p -lt 0.30 -and $w -match '^\s' -and $trimmed -match '^[\p{L}]{3,}$') {
                        $text += " [?$trimmed]"; $lowConf++
                    }
                    else { $text += $w }
                }
            } else {
                $text = [string]$seg.text
            }
            $segText = $text.Trim()
            if ($segText.Length -gt 0) { $lines.Add("[$from]  $segText") }
        }
    }
    $avg = if ($totalTokens -gt 0) { [Math]::Round($confSum / $totalTokens, 3) } else { 0 }
    # whisper.cpp reports the language it detected (or was told) in result.language.
    $detected = ''
    if ($json.PSObject.Properties.Name -contains 'result' -and $null -ne $json.result -and $json.result.PSObject.Properties.Name -contains 'language') {
        $detected = ([string]$json.result.language).Trim()
    }
    return [pscustomobject]@{
        Lines = $lines; LowConfidence = $lowConf; Corrected = $corrected
        AvgConfidence = $avg; TokenCount = $totalTokens
        Language = $detected
        Header = $Header
    }
}

function Save-Transcript {
    param($Result, [string]$Path)
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($h in $Result.Header) { $out.Add($h) }
    $out.Add(('Average confidence : {0}   |   Low-confidence tokens : {1}   |   Vocabulary corrections : {2}' -f `
        $Result.AvgConfidence, $Result.LowConfidence, $Result.Corrected))
    $out.Add('=' * 78)
    $out.Add('')
    if ($Result.Lines.Count -eq 0) { $out.Add('(no speech detected)') }
    foreach ($l in $Result.Lines) { $out.Add($l) }
    $out.Add('')
    $out.Add('=' * 78)
    $out.Add('[END OF TRANSCRIPT]')
    $temp = Join-Path ([IO.Path]::GetDirectoryName($Path)) ('.ats-transcript-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllLines($temp, $out.ToArray(), (New-Object Text.UTF8Encoding($true)))
        [IO.File]::Move($temp, $Path)
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function New-OutputJob {
    param([string]$Directory, [string]$BaseName)
    for ($i = 1; $i -lt 10000; $i++) {
        $name = if ($i -eq 1) { $BaseName } else { $BaseName + '_' + $i }
        $base = Join-Path $Directory $name
        if ((Test-Path -LiteralPath ($base + '.json')) -or (Test-Path -LiteralPath ($base + '_Transcript.txt'))) { continue }
        $reservation = $base + '.ats-job.lock'
        try { $stream = [IO.File]::Open($reservation, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None) }
        catch [IO.IOException] { if (Test-Path -LiteralPath $reservation) { continue }; throw }
        return [pscustomobject]@{ OutBase = $base; Path = $reservation; Stream = $stream }
    }
    throw 'Could not reserve a unique output filename.'
}

function Close-OutputJob($Job) {
    if ($null -ne $Job) { $Job.Stream.Dispose(); Remove-Item -LiteralPath $Job.Path -Force -ErrorAction SilentlyContinue }
}

# ==============================================================================
#  AUDIO PREPARATION
# ==============================================================================
# Measured: highpass alone beat both the raw capture and a loudnorm chain.
# loudnorm lifts the noise floor during silence and makes Whisper hallucinate,
# so gain is applied only when the source is genuinely quiet, as a flat boost.
# The argument builders and the gain rule are shared by Convert-ForWhisper (File
# tab, pumped) and the final pass jobs (polled).
function Get-ConvertArgs {
    param([string]$InputPath, [string]$OutputPath)
    return (@(
        '-hide_banner', '-nostdin', '-y', '-protocol_whitelist', 'file,pipe',
        '-i', (ConvertTo-CmdArg $InputPath),
        '-vn', '-af', 'highpass=f=80,volumedetect',
        '-ar', '16000', '-ac', '1', '-c:a', 'pcm_s16le',
        (ConvertTo-CmdArg $OutputPath)
    ) -join ' ')
}

function Get-GainArgs {
    param([string]$InputPath, [string]$OutputPath, [double]$Db)
    return (@(
        '-hide_banner', '-nostdin', '-y', '-protocol_whitelist', 'file,pipe', '-i', (ConvertTo-CmdArg $InputPath),
        '-af', "volume=$($Db)dB", '-ar', '16000', '-ac', '1', '-c:a', 'pcm_s16le',
        (ConvertTo-CmdArg $OutputPath)
    ) -join ' ')
}

# The boost for a quiet source, from the conversion's volumedetect output: a peak
# below -12 dB is lifted to about -3 dB, at most +20 dB. 0 means no boost.
function Get-GainDb {
    param([string]$Stderr)
    if ($Stderr -match 'max_volume:\s*(-?\d+(\.\d+)?)\s*dB') {
        $maxVol = [double]$matches[1]
        if ($maxVol -lt -12.0) { return [Math]::Min(20.0, [Math]::Round(-3.0 - $maxVol, 1)) }
    }
    return 0.0
}

function Convert-ForWhisper {
    param([string]$InputPath, [string]$OutputPath, $StatusBox)
    $result = [pscustomobject]@{ Ok = $false; DurationSeconds = 0; Log = '' }
    $tmp = $OutputPath + '.gain.wav'
    try {
    if($script:cancelRequested){throw 'Cancelled by user.'}
    if (-not $script:FfmpegPath) {
        if ([System.IO.Path]::GetExtension($InputPath) -eq '.wav') {
            Copy-Item -LiteralPath $InputPath -Destination $OutputPath -Force
            $result.Ok = $true
            return $result
        }
        $result.Log = 'FFmpeg not found and the input is not a WAV file.'
        return $result
    }

    $args = Get-ConvertArgs -InputPath $InputPath -OutputPath $OutputPath

    $sb = New-Object System.Text.StringBuilder
    $runner = Start-Child -FilePath $script:FfmpegPath -Arguments $args -Redirect
    $null = Wait-ForProcess -Runner $runner -Cancellable -OnOutput {
        param($o, $e)
        if ($o) { [void]$sb.Append($o) }
        if ($e) { [void]$sb.Append($e) }
        if ($sb.Length -gt 1048576) { [void]$sb.Remove(0, $sb.Length - 1048576) }
    }
    $log = $sb.ToString()
    $result.Log = $log

    if ($log -match 'Duration:\s*(\d{2}):(\d{2}):(\d{2})') {
        $result.DurationSeconds = ([int]$matches[1] * 3600) + ([int]$matches[2] * 60) + [int]$matches[3]
    }
    if (-not (Test-Path -LiteralPath $OutputPath)) { return $result }

    # Flat make-up gain only for quiet sources.
    $gain = Get-GainDb -Stderr $log
    if ($gain -gt 0) {
        $maxVol = if ($log -match 'max_volume:\s*(-?\d+(\.\d+)?)\s*dB') { [double]$matches[1] } else { 0 }
        Add-Line $StatusBox ("   Quiet Source ({0} dB Peak) - Applying +{1} dB" -f $maxVol, $gain)
        $tmp = $OutputPath + '.gain.wav'
        $ga = Get-GainArgs -InputPath $OutputPath -OutputPath $tmp -Db $gain
        $gp = Start-Child -FilePath $script:FfmpegPath -Arguments $ga -Redirect
        $null = Wait-ForProcess -Runner $gp -Cancellable
        if (Test-Path -LiteralPath $tmp) {
            Move-Item -LiteralPath $tmp -Destination $OutputPath -Force
        }
    }
    $result.Ok = $true
    return $result
    } finally { if([IO.File]::Exists($tmp)){[IO.File]::Delete($tmp)} }
}

# ==============================================================================
#  DEVICES
# ==============================================================================
function Update-DeviceLists {
    $prevOut = if ($cmbOutputDev.SelectedItem) { $cmbOutputDev.SelectedItem.Id } else { [string]$script:Settings.OutputDevice }
    $prevIn  = if ($cmbInputDev.SelectedItem)  { $cmbInputDev.SelectedItem.Id }  else { [string]$script:Settings.InputDevice }

    [AudioEngine.CoreAudio]::ClearMeterCache()
    $cmbOutputDev.Items.Clear()
    $cmbInputDev.Items.Clear()

    $outs = @([AudioEngine.CoreAudio]::GetDevices(0))
    foreach ($d in $outs) { [void]$cmbOutputDev.Items.Add($d) }
    $ins = @([AudioEngine.CoreAudio]::GetDevices(1))
    foreach ($d in $ins) { [void]$cmbInputDev.Items.Add($d) }

    function Select-Best($combo, $prevId) {
        if ($combo.Items.Count -eq 0) { return }
        for ($i = 0; $i -lt $combo.Items.Count; $i++) {
            if ($combo.Items[$i].Id -eq $prevId) { $combo.SelectedIndex = $i; return }
        }
        for ($i = 0; $i -lt $combo.Items.Count; $i++) {
            if ($combo.Items[$i].IsDefault) { $combo.SelectedIndex = $i; return }
        }
        $combo.SelectedIndex = 0
    }
    Select-Best $cmbOutputDev $prevOut
    Select-Best $cmbInputDev  $prevIn
    Update-DeviceComboFit $cmbOutputDev
    Update-DeviceComboFit $cmbInputDev

    $err = [AudioEngine.CoreAudio]::LastError
    if ($outs.Count -eq 0 -and $ins.Count -eq 0) {
        $lblSrcHint.ForeColor = $Theme.Danger
        Set-FitText $lblSrcHint $(if ($err) { "No audio devices were found: $err" } else { 'No active audio devices were found. Check the Windows Sound settings.' }) $tipControlBar
    } else {
        $lblSrcHint.ForeColor = $Theme.InkMuted
        Set-FitText $lblSrcHint "$($outs.Count) Playback and $($ins.Count) Recording Device(s) Detected" $tipControlBar
    }
    $lblEngine.Text = "$($script:ModelCatalog.Count) Models  |  $($script:Threads) Threads  |  FFmpeg: " +
                      $(if ($script:FfmpegPath) { 'Ready' } else { 'Not Found' })
}

# The capture endpoint meter reads 0 unless a stream is open on the device, so
# the mic meter needs a live monitor whenever we are not already recording.
function Sync-MicMonitor {
    $recording = [AudioEngine.CoreAudio]::IsRecording
    $want = ($pnlSettings.Visible -or $pnlLive.Visible) -and $chkMic.Checked -and (-not $recording) -and ($null -ne $cmbInputDev.SelectedItem) -and $form.Visible
    if ($want) {
        $id = $cmbInputDev.SelectedItem.Id
        if ((-not [AudioEngine.CoreAudio]::IsMonitoring) -or ($script:monitorDev -ne $id)) {
            $script:monitorDev = $id
            [AudioEngine.CoreAudio]::StartMonitor($id)
        }
    } elseif ([AudioEngine.CoreAudio]::IsMonitoring) {
        [AudioEngine.CoreAudio]::StopMonitor()
        $script:monitorDev = $null
    }
}

function Update-ModelCombos {
    foreach ($c in @($cmbLiveModel, $cmbFinalModel, $cmbModel)) { $c.Items.Clear() }
    foreach ($m in $script:ModelCatalog) {
        [void]$cmbFinalModel.Items.Add($m.Display)
        [void]$cmbModel.Items.Add($m.Display)
    }
    # Live v2 5.1.1: the realtime list puts Small first; Tag maps position -> catalog
    # index. The other two combos keep combo index = catalog index.
    $cmbLiveModel.Tag = [int[]](Get-LiveModelOrder $script:ModelCatalog)
    foreach ($i in $cmbLiveModel.Tag) { [void]$cmbLiveModel.Items.Add((Get-LiveModelLabel $script:ModelCatalog[$i])) }
    if ($script:ModelCatalog.Count -eq 0) { return }

    function Pick($combo, $savedFile, $preferRank) {
        $best = -1
        for ($i = 0; $i -lt $script:ModelCatalog.Count; $i++) {
            if ($script:ModelCatalog[$i].File -eq $savedFile) { $best = $i; break }
        }
        if ($best -lt 0) {
            $best = 0; $bestDelta = 99
            for ($i = 0; $i -lt $script:ModelCatalog.Count; $i++) {
                $d = [Math]::Abs($script:ModelCatalog[$i].Rank - $preferRank)
                if ($d -lt $bestDelta) { $bestDelta = $d; $best = $i }
            }
        }
        if ($combo.Tag -is [int[]]) { $best = [Array]::IndexOf($combo.Tag, $best) }
        $combo.SelectedIndex = $best
    }
    # realtime wants speed (small), the final pass wants accuracy (medium)
    Pick $cmbLiveModel  ([string]$script:Settings.LiveModel)  2
    Pick $cmbFinalModel ([string]$script:Settings.FinalModel) 3
    Pick $cmbModel      ([string]$script:Settings.FileModel)  3
}

# Startup only. Never call this from a refresh: it would undo what the user picked since.
function Restore-LanguageSelection {
    $code = [string]$script:Settings.Language
    $langIndex = [Array]::IndexOf($script:LangCodes, $code)
    if ($langIndex -lt 0 -and $null -ne $script:LangExtraNames -and $script:LangExtraNames.ContainsKey($code)) {
        # A v1 choice (es/ja/zh/ko) is kept as is: append it as an extra item so the bar shows it.
        [void]$cmbLang.Items.Add([string]$script:LangExtraNames[$code])
        $script:LangCodes = @($script:LangCodes) + $code
        $langIndex = $script:LangCodes.Count - 1
    }
    if ($langIndex -lt 0) { $langIndex = [Array]::IndexOf($script:LangCodes, 'auto') }   # unknown values load as auto
    $cmbLang.SelectedIndex = if ($langIndex -ge 0) { $langIndex } else { 0 }
}

# Keeps the quick selector ($cmbLang) and Settings' default language ($cmbDefaultLang) on the
# same code; -From is the combo that changed. An es/ja/zh/ko pick in Settings puts that
# language in the quick selector's single extra (fifth) item, as Restore-LanguageSelection
# does: it is appended the first time and replaced after that. Settings.Language stays
# Get-LangCode $cmbLang at close.
function Sync-LanguageCombos {
    param($From)
    if ($script:langSyncing -or $null -eq $From -or $null -eq $cmbLang -or $null -eq $cmbDefaultLang) { return }
    $script:langSyncing = $true
    try {
        $code = Get-LangCode $From
        if ([object]::ReferenceEquals($From, $cmbDefaultLang)) {
            $i = [Array]::IndexOf(@($script:LangCodes), $code)
            $extraShown = $false
            if ($i -lt 0 -and $null -ne $script:LangExtraNames -and $script:LangExtraNames.ContainsKey($code)) {
                $name = [string]$script:LangExtraNames[$code]
                $codes = @($script:LangCodes)
                if ($codes.Count -gt 4 -and $cmbLang.Items.Count -gt 4) {
                    # The extra item exists: it now names this language (one extra slot, never more).
                    $extraShown = ($cmbLang.SelectedIndex -eq 4)
                    $codes[4] = $code
                    $script:LangCodes = $codes
                    $cmbLang.Items[4] = $name
                    $i = 4
                } else {
                    [void]$cmbLang.Items.Add($name)
                    $script:LangCodes = $codes + $code
                    $i = $script:LangCodes.Count - 1
                }
            }
            if ($i -ge 0 -and $cmbLang.SelectedIndex -ne $i) { $cmbLang.SelectedIndex = $i }
            elseif ($extraShown -and $script:recordingSessionActive) {
                # The shown item was renamed in place, which need not raise SelectedIndexChanged:
                # the live engine still has to hear the new language.
                try { Update-LiveLanguage } catch { }
            }
        } else {
            $i = [Array]::IndexOf(@($script:DefaultLangCodes), $code)
            if ($i -ge 0 -and $cmbDefaultLang.SelectedIndex -ne $i) { $cmbDefaultLang.SelectedIndex = $i }
        }
    } finally { $script:langSyncing = $false }
}

# Settings > Live engine > Live threads: item 0 (Automatic) saves 0, items 1-9 save 4-12.
# Get-LiveServerThreads reads the setting at the next Record.
function Set-LiveThreadsSetting {
    $i = $cmbLiveThreads.SelectedIndex
    $script:Settings['LiveThreads'] = if ($i -gt 0) { $i + 3 } else { 0 }
}

# ---- Cloud engine settings (spec 5.3) ----
# The Soniox endpoint. $script:CloudEndpointOverride is a test hook (a local fake server), honoured
# only when set; otherwise the one copy of the host in CloudOptions.
function Get-CloudEndpoint {
    if ($script:CloudEndpointOverride) { return [string]$script:CloudEndpointOverride }
    return (New-Object AudioEngine.CloudOptions).Endpoint
}

function Get-CloudKeyPresent {
    try { return [bool][CloudKey.KeyStore]::Exists($script:CloudKeyPath) } catch { return $false }
}

function Get-CloudKeyStatusText {
    if (Get-CloudKeyPresent) { return 'Key Saved' }
    return 'No Key'
}

function Update-CloudKeyStatus {
    if ($null -ne $lblCloudKeyStatus) { $lblCloudKeyStatus.Text = Get-CloudKeyStatusText }
}

# Saves a key typed in the field with DPAPI (replacing the saved one) and clears the field. $true
# when a key was saved, $false when the field is empty; throws when the save fails (the field keeps
# the key). Callers: turning Cloud on, a Test that says the key works, and Record with 'Yes, Cloud'.
function Save-TypedCloudKey {
    $typed = if ($null -ne $txtCloudKey) { ([string]$txtCloudKey.Text).Trim() } else { '' }
    if (-not $typed) { return $false }
    try { [CloudKey.KeyStore]::Save($script:CloudKeyPath, $typed) } finally { $typed = $null }
    $txtCloudKey.Text = ''
    return $true
}

# The notice the first Cloud turn-on asks to accept (spec 5.3). It comes with a link to
# $script:SonioxTermsUrl, the page $lnkCloudTerms in Settings opens too.
function Get-CloudNoticeText {
    return (@(
        'The meeting audio is sent to Soniox over the internet.',
        'About $0.12 per hour, billed to your own Soniox account.',
        'Ask the people in the meeting for permission.',
        'Soniox says real-time audio is not stored and not used for training. See their terms.'
    ) -join "`r`n")
}

# Spec 5.3 "asks at every Record while selected": the engine for the recording Record is starting.
# 'local', 'cloud', or $null (do not record). Local never asks. While Cloud is selected every Record
# asks; 'Local instead' records locally and leaves the choice on Cloud. Cloud also needs a key that
# still loads (a key still in the field is saved first); the key itself is not kept here
# (Start-LiveEngine loads it again). When the typed key cannot be saved and the saved key is used,
# a note says so now and $script:recordKeyNote holds it for the new feed (the Record handler).
function Resolve-RecordEngine {
    $script:recordKeyNote = ''
    if ($script:liveEngineChoice -ne 'cloud') { return 'local' }
    $answer = Show-AppPrompt -Id 'cloud-record' -Text 'Use Cloud for this recording? It is paid (about $0.12 per hour) and the meeting audio leaves this PC.' -Buttons @('Yes, Cloud', 'Local Instead', 'Cancel')
    if ($answer -eq 'Local Instead') { return 'local' }
    if ($answer -ne 'Yes, Cloud') { return $null }
    # A key typed while Cloud was already selected (say after a wrong-key fallback) is the one to use.
    $saveFailed = $false
    try { if (Save-TypedCloudKey) { Update-CloudKeyStatus } } catch { $saveFailed = $true; if ($null -ne $lblCloudKeyStatus) { $lblCloudKeyStatus.Text = 'Could not save the key.' } }
    $key = $null
    try { $key = [CloudKey.KeyStore]::Load($script:CloudKeyPath) } catch { $key = $null }
    $ok = -not [string]::IsNullOrEmpty($key)
    $key = $null
    if ($ok) {
        if ($saveFailed) {
            $script:recordKeyNote = 'Could not save the typed Soniox key. This recording uses the saved key.'
            Show-Toast $script:recordKeyNote
        }
        return 'cloud'
    }
    [void](Show-AppPrompt -Id 'cloud-nokey' -Text 'No Soniox key is saved. Enter it in Settings, Live Engine.' -Buttons @('OK'))
    return $null
}

# Spec 5.3 cost display: the streamed seconds x $0.12 / 3600, labelled an estimate.
function Get-CloudCostText {
    param([double]$Seconds)
    return 'Cloud: ~$' + ($Seconds * 0.12 / 3600).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture) + ' (Estimate)'
}

# The radios show $script:liveEngineChoice; their CheckedChanged handlers skip while this runs.
function Sync-EngineRadios {
    $script:engineRadioSyncing = $true
    try {
        $cloud = ($script:liveEngineChoice -eq 'cloud')
        if ($null -ne $rdoEngineCloud) { $rdoEngineCloud.Checked = $cloud }
        if ($null -ne $rdoEngineLocal) { $rdoEngineLocal.Checked = -not $cloud }
    } finally { $script:engineRadioSyncing = $false }
}

# The Local / Cloud choice (never saved; Local at every start). Cloud needs a key (a typed key is
# saved with DPAPI and the field cleared) and, the first time, the accepted notice; it is never
# turned on while a recording runs. Returns the choice in effect.
function Set-EngineChoice {
    param([ValidateSet('local', 'cloud')][string]$Choice)
    if ($Choice -eq 'cloud' -and -not $script:recordingSessionActive) {
        $saved = $true
        try { [void](Save-TypedCloudKey) } catch { $saved = $false }
        Update-CloudKeyStatus
        if (-not $saved) {
            if ($null -ne $lblCloudKeyStatus) { $lblCloudKeyStatus.Text = 'Could not save the key.' }
        } elseif (-not (Get-CloudKeyPresent)) {
            if ($null -ne $lblCloudKeyStatus) { $lblCloudKeyStatus.Text = [AudioEngine.CloudTranscriber]::ProbeNoKeyText }
        } else {
            $accepted = ($script:Settings['CloudNoticeAccepted'] -eq $true)
            if (-not $accepted) {
                $answer = Show-AppPrompt -Id 'cloud-notice' -Text (Get-CloudNoticeText) -Buttons @('Accept', 'Decline') -LinkText 'Soniox Terms of Service' -LinkUrl $script:SonioxTermsUrl
                if ($answer -eq 'Accept') {
                    $script:Settings['CloudNoticeAccepted'] = $true
                    Export-AppSettings
                    $accepted = $true
                }
            }
            if ($accepted) {
                $script:liveEngineChoice = 'cloud'
                Sync-EngineRadios
                return 'cloud'
            }
        }
    }
    if ($Choice -eq 'local' -or $script:liveEngineChoice -ne 'cloud') { $script:liveEngineChoice = 'local' }
    Sync-EngineRadios
    return [string]$script:liveEngineChoice
}

# Test: a short stream with the typed key, or else the saved one (CloudTranscriber.BeginTest);
# $cloudProbeTimer shows the plain answer. The key goes only to BeginTest. A typed key is held
# read-only in the field while it is tested, and saved by Step-CloudKeyTest when it works.
$script:cloudProbeTyped = $false
function Invoke-CloudKeyTest {
    $key = if ($null -ne $txtCloudKey) { ([string]$txtCloudKey.Text).Trim() } else { '' }
    $script:cloudProbeTyped = [bool]$key
    if (-not $key) { $key = [CloudKey.KeyStore]::Load($script:CloudKeyPath) }
    $script:cloudProbe = [AudioEngine.CloudTranscriber]::BeginTest((Get-CloudEndpoint), [string]$key)
    $key = $null
    if ($script:cloudProbeTyped) { $txtCloudKey.ReadOnly = $true }
    if ($null -ne $lblCloudKeyStatus) { $lblCloudKeyStatus.Text = 'Testing the Key' }
    if ($null -ne $btnCloudKeyTest) { $btnCloudKeyTest.Enabled = $false }
    if ($null -ne $cloudProbeTimer) { $cloudProbeTimer.Start() }
}

# Ends a key test: the timer stops, the field is editable again and Test comes back.
function Stop-CloudKeyTest {
    $script:cloudProbe = $null
    $script:cloudProbeTyped = $false
    if ($null -ne $cloudProbeTimer) { $cloudProbeTimer.Stop() }
    if ($null -ne $txtCloudKey) { $txtCloudKey.ReadOnly = $false }
    if ($null -ne $btnCloudKeyTest) { $btnCloudKeyTest.Enabled = -not $script:engineSectionLocked }
}

# $cloudProbeTimer tick (200 ms). A typed key that works is saved (DPAPI) and the field cleared,
# so the next Record uses it even when Cloud was already selected.
function Step-CloudKeyTest {
    $p = $script:cloudProbe
    if ($null -ne $p -and -not $p.Done) { return }
    $typed = $script:cloudProbeTyped
    Stop-CloudKeyTest
    if ($null -eq $p) { return }
    $msg = [string]$p.Message
    if ($p.Ok -and $typed) {
        try { if (Save-TypedCloudKey) { $msg += ' Key saved.' } } catch { $msg += ' Could not save the key.' }
    }
    if ($null -ne $lblCloudKeyStatus) { $lblCloudKeyStatus.Text = $msg }
}

# Delete key: the saved key and a typed one go, a running test is dropped, and the choice goes
# back to Local.
function Remove-CloudKey {
    Stop-CloudKeyTest
    [void][CloudKey.KeyStore]::Delete($script:CloudKeyPath)
    if ($null -ne $txtCloudKey) { $txtCloudKey.Text = '' }
    [void](Set-EngineChoice -Choice 'local')
    Update-CloudKeyStatus
}

# Show / Hide. Shown, the field has an empty context menu (no Copy) and its KeyDown handler
# (Initialize-CloudKeyBox) drops the copy keys; hidden, it is masked again with the normal menu.
function Switch-CloudKeyShown {
    if ($txtCloudKey.UseSystemPasswordChar) {
        $txtCloudKey.ContextMenu = New-Object System.Windows.Forms.ContextMenu
        $txtCloudKey.UseSystemPasswordChar = $false
        $btnCloudKeyShow.Text = 'Hide'
    } else {
        $txtCloudKey.UseSystemPasswordChar = $true
        $txtCloudKey.ContextMenu = $null
        $btnCloudKeyShow.Text = 'Show'
    }
    $btnCloudKeyShow.Invalidate()
}
Update-CloudKeyStatus   # the shell builds the status empty: it needs the functions above

# ==============================================================================
#  TAB SWITCHING
# ==============================================================================
function Show-Tab([string]$Which) {
    $live = ($Which -eq 'live')
    $script:activeTab = if ($live) { 'live' } else { 'file' }
    $pnlLive.Visible = $live
    $pnlFile.Visible = -not $live
    $btnTabLive.Kind = if ($live) { 'Primary' } else { 'Ghost' }
    $btnTabFile.Kind = if ($live) { 'Ghost' } else { 'Primary' }
    $btnTabLive.Invalidate(); $btnTabFile.Invalidate()
    try { Update-ViewportExtent; Update-FeedLayout } catch { }   # the scroll extent follows the shown tab
    Sync-MicMonitor
}
$btnTabLive.Add_Click({ Show-Tab 'live' })
$btnTabFile.Add_Click({ Show-Tab 'file' })

# Settings panel (UI-thread events). The mic monitor follows it: the meters live there.
$btnSettings.Add_Click({ if ($script:settingsOn) { Hide-SettingsPanel } else { Show-SettingsPanel } })
$btnSettingsClose.Add_Click({ Hide-SettingsPanel })
$pnlSettings.Add_VisibleChanged({ try { Sync-MicMonitor } catch { } })

# A separate process handles downloads. Its lifetime is independent of recording.
# Poll on the UI thread; never attach PowerShell delegates to Process.Exited.
$script:modelManagerProcess = $null
$script:modelRefreshPending = $false
function Refresh-InstalledModels {
    foreach ($entry in @(@($cmbLiveModel, 'LiveModel'), @($cmbFinalModel, 'FinalModel'), @($cmbModel, 'FileModel'))) {
        $selected = Get-SelectedModel $entry[0]
        if ($selected) { $script:Settings[$entry[1]] = $selected.File }
    }
    $script:ModelCatalog = @(Get-ModelCatalog)
    Update-ModelCombos
    $lblEngine.Text = "$($script:ModelCatalog.Count) Models  |  $($script:Threads) Threads  |  FFmpeg: " + $(if ($script:FfmpegPath) { 'Ready' } else { 'Not Found' })
}
$modelManagerTimer = New-Object System.Windows.Forms.Timer
$modelManagerTimer.Interval = 500
$modelManagerTimer.Add_Tick({
    if ($null -ne $script:modelManagerProcess -and $script:modelManagerProcess.HasExited) {
        $script:modelManagerProcess.Dispose(); $script:modelManagerProcess = $null
        $btnManageModels.Enabled = $true; $script:modelRefreshPending = $true
    }
    if ($script:modelRefreshPending -and -not $script:fileBusy -and -not $script:uiBusy -and -not $script:recordingSessionActive -and -not $script:finalizing -and -not $script:finalPassActive) {
        Refresh-InstalledModels; $script:modelRefreshPending = $false
        Add-Line $txtStatus 'Model list refreshed. Newly downloaded models are available.'
    }
    if ($null -eq $script:modelManagerProcess -and -not $script:modelRefreshPending) { $modelManagerTimer.Stop() }
})
$btnManageModels.Add_Click({
    if ($null -ne $script:modelManagerProcess -and -not $script:modelManagerProcess.HasExited) { return }
    try {
        $managerExe = Join-Path $WhisperDir 'AITranscriber.exe'
        if (-not (Test-Path -LiteralPath $managerExe)) { throw 'Install or repair using the updated AI-Transcriber-Setup.exe first. The model manager is installed alongside this app.' }
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $managerExe; $psi.Arguments = '--models --install-dir ' + (ConvertTo-CmdArg $WhisperDir)
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $WhisperDir
        $script:modelManagerProcess = [Diagnostics.Process]::Start($psi)
        $btnManageModels.Enabled = $false; $modelManagerTimer.Start()
    } catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Manage Models', 'OK', 'Warning') }
})
$btnConnectAgent.Add_Click({ Show-ConnectAgentDialog })

# ==============================================================================
#  METER TIMER
# ==============================================================================
$vuTimer = New-Object System.Windows.Forms.Timer
$vuTimer.Interval = 50
$vuTimer.Add_Tick({
    try {
        $script:pulse += 0.06
        if ($script:pulse -gt 1.0) { $script:pulse = 0.0 }
        $recording = [AudioEngine.CoreAudio]::IsRecording

        if ($script:recordingSessionActive -and -not $recording -and -not $script:recordErrorShown) {
            $script:recordErrorShown = $true
            Add-Line $txtLiveFeed ('[Warning] Capture stopped. ' + [AudioEngine.CoreAudio]::RecordError)
            $liveTimer.Stop()
            $btnRecord.Text = 'Finish'
            Set-Pill $pillLive 'Stopped' 'error'
        }

        if ($recording -and $pillLive.Tone -eq 'rec') { $pillLive.Pulse = $script:pulse; $pillLive.Invalidate() }
        if ($progressBar.Indeterminate) { $progressBar.Phase = $script:pulse; $progressBar.Invalidate() }

        if (-not ($pnlSettings.Visible -or $pnlLive.Visible)) { return }   # the meters live in Settings

        # The control bar's level dots get the same values as the two meters (a peak is taken once).
        $sysLevel = 0.0; $micLevel = 0.0
        if ($chkSys.Checked -and $null -ne $cmbOutputDev.SelectedItem) {
            $sysLevel = if ($recording) { [double][AudioEngine.CoreAudio]::TakeSysPeak() }
                        else { [double][AudioEngine.CoreAudio]::GetRenderPeak($cmbOutputDev.SelectedItem.Id) }
            Set-VuLevel -Meter $vuSys -Value $sysLevel
        } else { Set-VuLevel -Meter $vuSys -Value 0 -Muted $true }

        if ($chkMic.Checked -and $null -ne $cmbInputDev.SelectedItem) {
            $micLevel = [double][AudioEngine.CoreAudio]::TakeMicPeak()
            Set-VuLevel -Meter $vuMic -Value $micLevel
        } else { Set-VuLevel -Meter $vuMic -Value 0 -Muted $true }
        Update-LevelDots -Sys $sysLevel -Mic $micLevel
    } catch { }
})

# ==============================================================================
#  LIVE CHUNK TRANSCRIPTION
# ==============================================================================
# Ticks fast so a finished chunk is picked up promptly; ChunkIntervalMs governs
# how often a new chunk is actually submitted. Polling on the slow cadence added
# up to four seconds of latency to every line.
$script:ChunkIntervalMs = 4000
$script:lastChunkStart = [DateTime]::MinValue

$liveTimer = New-Object System.Windows.Forms.Timer
$liveTimer.Interval = 500
$liveTimer.Add_Tick({
    if (-not [AudioEngine.CoreAudio]::IsRecording) { return }
    # Never start chunk work from inside someone else's DoEvents pump.
    if ($script:uiBusy) { return }
    try {
        $elapsed = [DateTime]::Now - $script:liveStart
        $lblDuration.Text = '{0:00}:{1:00}:{2:00}' -f [int]$elapsed.TotalHours, $elapsed.Minutes, $elapsed.Seconds
    } catch { }

    # The chunk path below is the fallback engine (spec 5.10); the resident
    # server engine needs none of it.
    if ($script:liveEngine -eq 'server') { return }

    # A chunk already running: poll it instead of starting another. Collecting
    # the result here, on the UI thread, avoids any cross-thread callback.
    if ($script:chunkBusy) {
        try {
            if ($null -ne $script:chunkRunner -and $script:chunkRunner.HasExited) {
                $txt = $script:chunkBase + '.txt'
                if (Test-Path -LiteralPath $txt) {
                    $line = (Get-Content -LiteralPath $txt -Raw -Encoding UTF8).Trim()
                    $line = ($line -replace '\[BLANK_AUDIO\]', '' -replace '\s+', ' ').Trim()
                    if ($line.Length -gt 1) { Add-LiveChunkLine $line $script:chunkLang }
                    Remove-Item -LiteralPath $txt -Force -ErrorAction SilentlyContinue
                }
                $script:chunkRunner.Dispose()
                $script:chunkRunner = $null
                $script:chunkBusy = $false
                Clear-FinishedChildren
            }
        } catch { $script:chunkBusy = $false; $script:chunkRunner = $null }
        return
    }

    if (([DateTime]::Now - $script:lastChunkStart).TotalMilliseconds -lt $script:ChunkIntervalMs) { return }

    try {
        $model = Get-SelectedModel $cmbLiveModel
        if ($null -eq $model) { return }
        $chunk = [AudioEngine.CoreAudio]::ExportRecentChunk($script:chunkWav, 8)
        if (-not $chunk -or -not (Test-Path -LiteralPath $chunk)) { return }

        $script:lastChunkStart = [DateTime]::Now
        # The chunk is the newest audio, so it starts this many samples before the live edge.
        $chunkSamples = [long][Math]::Max(0, ((Get-Item -LiteralPath $chunk).Length - 44) / 2)
        $script:chunkStartSample = [long][Math]::Max(0, [AudioEngine.CoreAudio]::RecordedSamples - $chunkSamples)
        $script:chunkBase = Join-Path $script:tempDir ('ats_live_' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        # Use the language the server engine locked before it fell back, not per-chunk auto.
        $lang = Get-FinalPassLanguage -Model $model -Locked $script:liveLockedLanguage -Selected (Get-LangCode $cmbLang)
        $script:chunkLang = $lang
        $args = Build-WhisperArgs -ModelPath $model.Path -AudioPath $chunk -OutBase $script:chunkBase `
                                  -Lang $lang -Prompt $txtLiveKeywords.Text -Threads $script:Threads -Realtime

        $script:chunkRunner = Start-Child -FilePath $WhisperExe -Arguments $args
        $script:chunkBusy = $true
    } catch {
        $script:chunkBusy = $false
        $script:chunkRunner = $null
    }
})

# Live engine state machine: model loading, readiness, restart, fallback.
$liveEngineTimer = New-Object System.Windows.Forms.Timer
$liveEngineTimer.Interval = 250
$liveEngineTimer.Add_Tick({
    if ($script:uiBusy) { return }
    try { Step-LiveEngine } catch { try { Switch-LiveFallback ('Live engine error: ' + $_.Exception.Message) } catch { } }
})

# Live feed: committed lines, the gray ongoing line, language, the lag pill and the delay warning.
$feedTimer = New-Object System.Windows.Forms.Timer
$feedTimer.Interval = 150
$feedTimer.Add_Tick({ try { Update-LiveFeed } catch { } })

# Spec 5.2 banner buttons (UI-thread Click handlers).
$btnBannerAction.Add_Click({ try { Invoke-BannerAction } catch { } })
$btnBannerAlt.Add_Click({ try { Invoke-RecoveryOfferAnswer -Answer 'no' } catch { } })   # offer mode only
$btnBannerClose.Add_Click({ try { Close-Banner } catch { } })
$snapTimer = New-Object System.Windows.Forms.Timer
$snapTimer.Interval = 5000
$snapTimer.Add_Tick({ try { Invoke-SnapshotTick } catch { } })
$snapJobTimer = New-Object System.Windows.Forms.Timer
$snapJobTimer.Interval = 400
$snapJobTimer.Add_Tick({ try { if (-not (Receive-SnapFallback)) { $snapJobTimer.Stop() } } catch { $snapJobTimer.Stop() } })
# Screen recording jobs: probe, capture, q-and-wait and mux are all polled here.
# Not gated on uiBusy: it only polls and launches, and must keep going while the
# Stop handler pumps the live drain and the final pass.
$screenTimer = New-Object System.Windows.Forms.Timer
$screenTimer.Interval = 250
$screenTimer.Add_Tick({ try { Step-ScreenJobs } catch { } })
# Final pass jobs (spec 5.7). Like $screenTimer it is not gated on uiBusy: a tick
# only polls and launches, and launching already waits while a recording, its
# Stop or a File tab run is under way. Add-FinalPassJob starts it; it stops itself.
$finalPassTimer = New-Object System.Windows.Forms.Timer
$finalPassTimer.Interval = 250
$finalPassTimer.Add_Tick({ try { Step-FinalPassJobs } catch { }; try { Step-DoneSaves } catch { } })

# ==============================================================================
#  COPY FOR AI / COPY AUDIO / CTRL+ALT+C
# ==============================================================================
# Left-click on the main part copies with the last-used range; the arrow part
# and right-click open the range menu. Choosing a range copies immediately.
# The ContextMenuStrip itself opens on right-click. WinForms raises Click either
# before or after MouseUp depending on the control, so the arrow decision is made
# on MouseDown (left button, inside the arrow zone), consumed by Click and also
# dropped on MouseLeave/KeyDown: keyboard activation and PerformClick always copy.
function Show-CopyAiMenu {
    param($Button)
    $Button.ContextMenuStrip.Show($Button, 0, $Button.Height)
}

# -OnClick is the name of the function the main part calls. The arrow state lives on the button
# (MouseDownInArrow), so Copy for AI and Copy audio never share it.
function Initialize-SplitButton {
    param($Button, [string]$OnClick)
    $Button | Add-Member -NotePropertyName MouseDownInArrow -NotePropertyValue $false -Force
    $Button | Add-Member -NotePropertyName SplitOnClick -NotePropertyValue $OnClick -Force
    $Button.Add_MouseDown({
        param($s, $e)
        $zone = Get-SplitArrowZone $s.Width $s.Height
        $s.MouseDownInArrow = ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left -and $zone.Contains($e.X, $e.Y))
    })
    $Button.Add_MouseLeave({ $this.MouseDownInArrow = $false })
    $Button.Add_KeyDown({ $this.MouseDownInArrow = $false })
    $Button.Add_Click({
        param($s, $e)
        $arrow = [bool]$s.MouseDownInArrow
        $s.MouseDownInArrow = $false
        if ($arrow) { Show-CopyAiMenu $s; return }
        & ([string]$s.SplitOnClick)
    })
}

function Invoke-CopyForAiButton {
    Invoke-CopyForAi -Minutes ([int]$script:Settings.CopyMinutes)
}

function Initialize-CopyAiButton {
    param($Button)
    Initialize-SplitButton -Button $Button -OnClick 'Invoke-CopyForAiButton'
}
Initialize-CopyAiButton $btnCopyAi
foreach ($mi in $mnuCopyAi.Items) {
    $mi.Add_Click({
        param($s, $e)
        $m = [int]$s.Tag
        Set-CopyMinutes $m
        Invoke-CopyForAi -Minutes $m
    })
}
Initialize-SplitButton -Button $btnCopyAudio -OnClick 'Invoke-CopyAudio'
Initialize-CopyAudioMenu $mnuCopyAudio
# Spec 5.4 / 5.6 C: the transcript's floats and right-click menu. A right-click outside the
# selection puts the caret on the clicked line first, so the menu copies that line.
$btnNewLines.Add_Click({ Invoke-FeedNewLines })
$btnSelAudio.Add_Click({ Invoke-FeedCopyAudio })
$btnSelText.Add_Click({ Invoke-FeedCopyText })
$mnuFeedAudio.Add_Click({ Invoke-FeedCopyAudio })
$mnuFeedText.Add_Click({ Invoke-FeedCopyText })
$mnuFeed.Add_Opening({ Update-FeedMenu })
$txtLiveFeed.Add_SelectionChanged({ Update-FeedSelection })
$txtLiveFeed.Add_Resize({ Update-FeedSelection })
$txtLiveFeed.Add_VScroll({
    if ($script:feedEditing) { return }
    if ($btnNewLines.Visible -and (Test-FeedAtBottom $txtLiveFeed)) { $btnNewLines.Visible = $false }
    if ($pnlSelBar.Visible) { Update-FeedSelection }
})
$txtLiveFeed.Add_MouseUp({ Invoke-FeedCaretPick })
$txtLiveFeed.Add_KeyUp({ Invoke-FeedCaretPick })
$txtLiveFeed.Add_MouseDown({
    param($s, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }
    $script:feedCaretPick = $true
    $i = $s.GetCharIndexFromPosition($e.Location)
    if ($i -lt $s.SelectionStart -or $i -ge $s.SelectionStart + [Math]::Max(1, $s.SelectionLength)) { $s.Select($i, 0) }
})
$btnCopyAudio.Text = Get-CopyAudioButtonText (Get-CopyAudioMinutes)   # spec 5.6 A: the face shows the remembered choice
# Spec 5.6: the clip is written on a worker thread; this UI timer polls it and sets the clipboard.
$script:copyAudioJob = $null
$copyAudioTimer = New-Object System.Windows.Forms.Timer
$copyAudioTimer.Interval = 100
$copyAudioTimer.Add_Tick({ try { Step-CopyAudio } catch { $script:copyAudioJob = $null; $copyAudioTimer.Stop() } })

# Global hotkey: WM_HOTKEY is counted by a C# message-only window; this UI timer
# polls it, so no script ever runs on the message path. It runs for the whole
# app lifetime (the last session can be copied after Stop).
$script:hotkeyWindow = $null
$hotkeyTimer = New-Object System.Windows.Forms.Timer
$hotkeyTimer.Interval = 150
$hotkeyTimer.Add_Tick({ try { Invoke-HotkeyTick } catch { } })

# ==============================================================================
#  FINAL PASS JOBS
# ==============================================================================
# Spec 5.7: Stop never waits for the final pass. Each stopped recording becomes a
# job that carries its own copy of everything v1 read from globals (master WAV,
# store, model, language, vocabulary, duration, start time, whisper-cli, ffmpeg,
# threads, the formatter). $finalPassTimer runs the queue head one step per tick:
# it polls the child and launches the next step, and never waits. Steps are v1's:
# ffmpeg conversion, a gain pass for a quiet source, whisper-cli, formatting.

# A new job, queued. Reads $WhisperExe and Format-Transcript through the caller's
# scope, so it must be called from the Stop part or the startup offer's Yes (the smoke
# harness overrides both). -Store $null -SessionDir <dir>: a session recovered at startup.
function New-FinalPassJob {
    param($Store, [string]$MasterWav, [string]$SessionDir, $Model, [string]$Language, [string]$LiveLabel,
          [string]$Vocabulary, [string]$Duration, [datetime]$StartLocal, [string]$Note, [double]$CloudSeconds = 0)
    $script:finalJobSeq = [int]$script:finalJobSeq + 1
    $id = [int]$script:finalJobSeq
    $screen = $null
    foreach ($sj in @($script:screenJobs)) { if ($null -ne $sj -and [string]$sj.Wav -eq $MasterWav) { $screen = $sj } }
    return @{
        Id = $id; Store = $Store; MasterWav = $MasterWav; SessionDir = $SessionDir; Model = $Model
        Language = $Language; LiveLabel = $LiveLabel; Vocabulary = $Vocabulary; Duration = $Duration
        StartLocal = $StartLocal; Note = $Note; CloudSeconds = $CloudSeconds
        WhisperExe = $WhisperExe; FfmpegPath = $script:FfmpegPath; Threads = $script:Threads
        Formatter = ${function:Format-Transcript}
        TempWav = Join-Path $script:tempDir ('ats_final_' + $PID + '_' + $id + '.wav')
        ScreenJob = $screen
        State = 'queued'; Paused = $false; Progress = 0; Runner = $null; OutputJob = $null
        FinalTranscript = $null; Error = $null; Cancel = $false
        Audio = $MasterWav; Lang = ''; Log = (New-Object System.Text.StringBuilder)
        ErrTail = (New-Object System.Text.StringBuilder); StoreClosed = $false
    }
}

function Add-FinalPassJob {
    param($Job)
    [void]$script:finalJobs.Add($Job)
    $script:currentJobId = $Job.Id
    $script:finalPassActive = $true
    if ($null -ne $finalPassTimer) { $finalPassTimer.Start() }
}

function Get-ActiveFinalPassJobs {
    foreach ($j in @($script:finalJobs)) {
        if ($null -ne $j -and @('done', 'failed', 'cancelled') -notcontains $j.State) { $j }
    }
}

# The feed and the pill follow only the newest Stop's job, and never while recording.
function Test-FinalPassShown {
    param($Job)
    return [bool]($Job.Id -eq $script:currentJobId -and -not $script:recordingSessionActive)
}

function Start-FinalPassRunner {
    param($Job, [string]$FilePath, [string]$Arguments, [string]$State)
    $Job.Log = New-Object System.Text.StringBuilder
    $Job.ErrTail = New-Object System.Text.StringBuilder
    $Job.Runner = Start-Child -FilePath $FilePath -Arguments $Arguments -Redirect
    $Job.State = $State
}

function Start-FinalPassWhisper {
    param($Job)
    $Job.OutputJob = New-OutputJob -Directory ([IO.Path]::GetDirectoryName($Job.MasterWav)) -BaseName ([IO.Path]::GetFileNameWithoutExtension($Job.MasterWav))
    $requested = if ([string]::IsNullOrWhiteSpace($Job.Language)) { 'auto' } else { $Job.Language }
    $Job.Lang = Resolve-Language -Model $Job.Model -Requested $requested
    $wargs = Build-WhisperArgs -ModelPath $Job.Model.Path -AudioPath $Job.Audio -OutBase $Job.OutputJob.OutBase `
                               -Lang $Job.Lang -Prompt $Job.Vocabulary -Threads $Job.Threads -ShowProgress
    Start-FinalPassRunner $Job $Job.WhisperExe $wargs 'transcribing'
}

# One poll of the job's child, without waiting: drains its output (whisper-cli's
# "progress = N" moves the pill) and returns $true once it has exited. A non-zero
# exit throws with the stderr tail, as Wait-ForProcess did in v1.
function Receive-FinalPassRunner {
    param($Job)
    $runner = $Job.Runner
    $exited = [bool]$runner.HasExited
    $out = [string]$runner.DrainOutput()
    $err = [string]$runner.DrainError()
    if ($out) { [void]$Job.Log.Append($out) }
    if ($err) {
        [void]$Job.Log.Append($err)
        [void]$Job.ErrTail.Append($err)
        if ($Job.ErrTail.Length -gt 32768) { [void]$Job.ErrTail.Remove(0, $Job.ErrTail.Length - 32768) }
        $m = [regex]::Matches($err, 'progress\s*=\s*(\d+)')
        if ($Job.State -eq 'transcribing' -and $m.Count -gt 0) {
            $Job.Progress = [int]$m[$m.Count - 1].Groups[1].Value
            # The pill stays one word (Ruling 19); the progress is in its tooltip and the Finished panel.
            if (Test-FinalPassShown $Job) { Set-Pill $pillLive 'Finalizing' 'busy' -Tip ('Making the Final Transcript ' + $Job.Progress + '%') }
        }
    }
    if ($Job.Log.Length -gt 1048576) { [void]$Job.Log.Remove(0, $Job.Log.Length - 1048576) }
    if (-not $exited) { return $false }
    $code = [int]$runner.ExitCode
    $Job.Runner = $null
    Clear-FinishedChildren
    if ($code -ne 0) { throw ('Child process failed (exit {0}). {1}' -f $code, $Job.ErrTail.ToString()) }
    return $true
}

# Releases what an ended job holds: its child (killed if it still runs; a suspended
# child can be killed), the output reservation and the temp WAVs. The store is
# left to the caller, which finishes it first.
function Close-FinalPassJob {
    param($Job)
    if ($null -ne $Job.Runner) { try { $Job.Runner.Kill(); $Job.Runner.WaitForExit(2000) } catch { } }
    $Job.Paused = $false
    try { Close-OutputJob $Job.OutputJob } catch { }
    $Job.OutputJob = $null
    foreach ($p in @($Job.TempWav, ($Job.TempWav + '.gain.wav'))) {
        try { if ($p -and [IO.File]::Exists($p)) { [IO.File]::Delete($p) } } catch { }
    }
    Clear-FinishedChildren
}

function Close-FinalPassStore {
    param($Job)
    if ($null -eq $Job.Store -or $Job.StoreClosed) { return }
    try { $Job.Store.Dispose() } catch { }
    $Job.StoreClosed = $true
}

# Finishes the job's session: its store, or for a session recovered at startup (no store in
# memory) the files on disk with FinishExisting, once (StoreClosed marks it). A store-less session
# with no status.json (its store never opened) is left alone.
function Complete-FinalPassStore {
    param($Job, [string]$FinalTranscript, [string]$Note)
    if ($null -ne $Job.Store) {
        if (-not $Job.StoreClosed) { try { $Job.Store.Finish($FinalTranscript, $Note) } catch { } }
        return
    }
    $dir = [string]$Job.SessionDir
    if ($Job.StoreClosed -or [string]::IsNullOrEmpty($dir)) { return }
    $Job.StoreClosed = $true
    try {
        if ([IO.File]::Exists([IO.Path]::Combine($dir, 'status.json'))) {
            [AudioEngine.LiveStore]::FinishExisting($dir, $FinalTranscript, $Note, [string]$script:LivePointerPath)
        }
    } catch { }
}

# v1's failure path: the error and the diagnostic log beside the master WAV.
function Set-FinalPassFailed {
    param($Job, [string]$Message)
    $Job.Error = $Message
    $shown = Test-FinalPassShown $Job
    if ($shown) { Add-Line $txtLiveFeed "[Error] $Message" }
    $log = $Job.MasterWav + '.transcription.log'
    try {
        [IO.File]::WriteAllText($log, ((Get-Date -Format s) + "`r`n" + $Message + "`r`nAudio: " + $Job.MasterWav), (New-Object Text.UTF8Encoding($true)))
        if ($shown) { Add-Line $txtLiveFeed "Diagnostic Log: $log" }
    } catch { }
    Close-FinalPassJob $Job
    Complete-FinalPassStore $Job '' $Job.Note
    Close-FinalPassStore $Job
    $Job.State = 'failed'
    if ($shown) {
        Set-Pill $pillLive 'Failed' 'error'
        if ($null -ne $lblStreamInfo) { Set-FitText $lblStreamInfo ('Audio kept. ' + $Message) $tipControlBar }
    }
}

# $finalPassTimer tick. Only the queue head runs, and nothing new starts while a
# recording or its Stop runs, or while launches are held (a recording or a File tab run).
function Step-FinalPassJobs {
    if ($script:finalPassStepping) { return }
    $script:finalPassStepping = $true
    try {
        $active = @(Get-ActiveFinalPassJobs)
        if ($active.Count -eq 0) {
            if ($null -ne $finalPassTimer) { $finalPassTimer.Stop() }
            return
        }
        $job = $active[0]
        $hold = [bool]($script:recordingSessionActive -or $script:finalizing -or $script:finalPassHold)
        try {
            if ($job.Cancel) {
                Close-FinalPassJob $job
                Complete-FinalPassStore $job '' $job.Note
                Close-FinalPassStore $job
                $job.State = 'cancelled'
                if (Test-FinalPassShown $job) { Set-Pill $pillLive 'Cancelled' 'error' }
                return
            }
            if ($null -ne $job.Runner -and -not (Receive-FinalPassRunner $job)) { return }
            if ($hold) { return }
            $shown = Test-FinalPassShown $job
            switch ($job.State) {
                'queued' {
                    # v1's checks and messages (the Recording smoke cases match them).
                    if ([string]::IsNullOrEmpty($job.MasterWav) -or -not [IO.File]::Exists($job.MasterWav)) { throw 'No master audio file was written.' }
                    if ($null -eq $job.Model) { throw 'No model selected for the final pass. Select or install a model.' }
                    if (-not (Test-Path -LiteralPath $job.WhisperExe)) { throw "whisper-cli.exe not found at $($job.WhisperExe). Run setup to repair the app." }
                    if (-not (Test-Path -LiteralPath $job.Model.Path)) { throw "Model is missing: $($job.Model.File)" }
                    if ($shown) {
                        $sizeMb = [Math]::Round((Get-Item -LiteralPath $job.MasterWav).Length / 1MB, 2)
                        Add-Line $txtLiveFeed "Master Audio Saved ($sizeMb MB): $($job.MasterWav)"
                        Add-Line $txtLiveFeed "Running Final Pass with $(Get-ModelStatusText $job.Model)"
                        Set-Pill $pillLive 'Finalizing' 'busy'
                    }
                    if ($job.FfmpegPath) {
                        Start-FinalPassRunner $job $job.FfmpegPath (Get-ConvertArgs -InputPath $job.MasterWav -OutputPath $job.TempWav) 'converting'
                    } else { Start-FinalPassWhisper $job }
                }
                'converting' {
                    # The conversion exited 0. As v1: a missing output falls back to the master.
                    $gain = 0
                    if ([IO.File]::Exists($job.TempWav)) {
                        $job.Audio = $job.TempWav
                        $gain = Get-GainDb -Stderr $job.Log.ToString()
                    }
                    if ($gain -gt 0) {
                        if ($shown) { Add-Line $txtLiveFeed ("   Quiet Source - Applying +{0} dB" -f $gain) }
                        Start-FinalPassRunner $job $job.FfmpegPath (Get-GainArgs -InputPath $job.TempWav -OutputPath ($job.TempWav + '.gain.wav') -Db $gain) 'gain'
                    } else { Start-FinalPassWhisper $job }
                }
                'gain' {
                    $gained = $job.TempWav + '.gain.wav'
                    if ([IO.File]::Exists($gained)) { Move-Item -LiteralPath $gained -Destination $job.TempWav -Force }
                    Start-FinalPassWhisper $job
                }
                'transcribing' {
                    # whisper-cli exited 0; formatting runs on the next tick.
                    $job.State = 'formatting'
                }
                'formatting' {
                    $jsonPath = $job.OutputJob.OutBase + '.json'
                    if (-not (Test-Path -LiteralPath $jsonPath)) { throw 'Whisper did not produce a JSON result.' }
                    $vocab = @()
                    if (-not [string]::IsNullOrWhiteSpace($job.Vocabulary)) {
                        $vocab = @($job.Vocabulary -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                    }
                    # "Recorded" is the session's start, not the time the job ran.
                    $header = @(
                        ('=' * 78), 'LIVE SESSION TRANSCRIPT', ('=' * 78),
                        "Master audio  : $($job.MasterWav)",
                        "Recorded      : $($job.StartLocal.ToString('MMMM d, yyyy  h:mm tt'))",
                        "Duration      : $($job.Duration)",
                        "Model         : $($job.Model.Display)",
                        "Language      : $($job.Lang)"
                    )
                    $res = & $job.Formatter -JsonPath $jsonPath -Vocabulary $vocab -Header $header
                    if ($job.LiveLabel) {
                        $shownLang = if ($res.Language) { $res.Language } else { $job.Lang }
                        $res.Header = @($res.Header | ForEach-Object { if ($_ -like 'Language      :*') { "Language      : $shownLang (live: $($job.LiveLabel))" } else { $_ } })
                    }
                    $txtPath = $job.OutputJob.OutBase + '_Transcript.txt'
                    Save-Transcript -Result $res -Path $txtPath
                    $job.FinalTranscript = $txtPath
                    if ($shown) {
                        Add-Line $txtLiveFeed ''
                        Add-Line $txtLiveFeed "Transcript Saved: $txtPath"
                        Add-Line $txtLiveFeed ("   {0} Segments, Average Confidence {1}" -f $res.Lines.Count, $res.AvgConfidence)
                    }
                    Complete-FinalPassStore $job $job.FinalTranscript $job.Note
                    $job.State = 'done'
                    Close-FinalPassJob $job
                    Close-FinalPassStore $job
                    if ($shown) { Set-Pill $pillLive 'Complete' 'ok' }
                }
            }
        } catch {
            Set-FinalPassFailed $job $_.Exception.Message
        }
    } finally {
        $script:finalPassActive = (@(Get-ActiveFinalPassJobs).Count -gt 0)
        $script:finalPassStepping = $false
    }
}

# Asks before closing over unfinished jobs; stops nothing itself.
function Confirm-CloseWithJobs {
    $n = @(Get-ActiveFinalPassJobs).Count
    if ($n -eq 0) { return $true }
    $text = 'A final transcript is still being made ({0}). Close anyway? The audio and live notes are saved; the final transcript will not finish.' -f $n
    return ((Show-AppPrompt -Id 'close-jobs' -Text $text -Buttons @('Close', 'Keep Open')) -eq 'Close')
}

# Cancels every unfinished job: kills its child, frees its files, and finishes its
# store with its own note (an undrained Stop's) and the close note, so status.json
# and MCP say there is no final transcript.
function Stop-FinalPassJobs {
    param([switch]$Closing)
    $closeNote = if ($Closing) { 'The final transcript did not finish because the app was closed.' } else { $null }
    foreach ($job in @(Get-ActiveFinalPassJobs)) {
        $job.Cancel = $true
        Close-FinalPassJob $job
        $note = (@([string]$job.Note, [string]$closeNote) | Where-Object { $_ }) -join ' '
        Complete-FinalPassStore $job '' $note
        Close-FinalPassStore $job
        $job.State = 'cancelled'
    }
    Clear-FinishedChildren
    $script:finalPassActive = $false
}

# Spec 5.7: a new recording (or a File tab run) gets the CPU to itself. Nothing new
# launches while the hold is set, and the queue head's running child (ffmpeg or
# whisper-cli) is frozen; it stays in the kill-on-close job, so a close still ends it.
function Suspend-FinalPassJobs {
    $script:finalPassHold = $true
    $head = @(Get-ActiveFinalPassJobs) | Select-Object -First 1
    if ($null -eq $head) { return }
    if ($null -ne $head.Runner) { try { [void]$head.Runner.Suspend() } catch { } }
    $head.Paused = $true
}

# Undoes Suspend-FinalPassJobs. Does nothing when nothing is paused.
function Resume-FinalPassJobs {
    $script:finalPassHold = $false
    foreach ($job in @($script:finalJobs)) {
        if ($null -eq $job -or -not $job.Paused) { continue }
        if ($null -ne $job.Runner) { try { [void]$job.Runner.Resume() } catch { } }
        $job.Paused = $false
    }
}

# The stop part's finally (and the start part's error returns): the recording's own
# live drain is over, so the paused final pass goes on and the Live engine section of
# Settings can be changed again. Safe to call more than once. A StopRecording failure
# returns through the same finally with the recording still running: the section then
# stays locked (spec 5.2: read-only while recording) until a later Stop gets through.
function Exit-RecordStop {
    try { Resume-FinalPassJobs } catch { }
    if (-not $script:recordingSessionActive) { try { Set-EngineSectionLocked $false } catch { } }
}

# Spec 5.2: while recording, the Live engine section of Settings is read-only and says
# "Can be changed after recording". Locked at Record start (before StartRecording),
# unlocked by Exit-RecordStop. The Local / Cloud choice and the key controls lock with it (the terms
# link stays: it only opens a web page).
function Set-EngineSectionLocked {
    param([bool]$Locked)
    $script:engineSectionLocked = $Locked
    foreach ($c in @($cmbLiveModel, $cmbLiveThreads, $rdoEngineLocal, $rdoEngineCloud, $txtCloudKey, $btnCloudKeyShow, $btnCloudKeyTest, $btnCloudKeyDelete)) {
        if ($null -ne $c) { $c.Enabled = -not $Locked }
    }
    if ($null -ne $lblEngineLocked) { $lblEngineLocked.Visible = $Locked }
}

# ==============================================================================
#  FINISHED PANEL / SAVE HERE (spec 5.5)
# ==============================================================================
# Every stopped session (a cancelled one too) becomes an entry: its session record, its final
# pass job ($null when there is none), the name and folder typed for it, and its save state
# ('idle', 'waiting', 'moving', 'saved' or 'error'). One panel shows one entry at a time; the
# chip's menu reaches every entry until the app closes. Save here waits for the job and the
# screen mux, then moves the whole set with SessionMove on its own thread; $finalPassTimer polls.
$script:doneEntries  = New-Object System.Collections.ArrayList
$script:doneSeq      = 0
$script:doneShown    = $null    # the entry the panel shows
$script:doneMoving   = $null    # the entry whose SessionMove runs (one at a time)
$script:doneSig      = ''       # what the chip and the panel last showed
$script:doneStepping = $false
$script:doneFieldsLoading = $false   # Show-DoneEntry / Request-DoneSave fill the boxes: TextChanged must not copy them
$script:pendingSaveError  = ''       # the last pending-save.json write failure ('' when the last write worked)
$script:DoneSuffixes = @('.wav', ' - Transcript.txt', '.json', '.wav.transcription.log', ' - Screen.mp4', ' - Screen.mkv', ' - Live')

# One line, with the local time, appended to %LOCALAPPDATA%\AITranscriberStudio\app.log. Kept for
# failures the panel can only summarize (which file, which exception). Never throws; past 1 MB the
# log starts over (the previous one is kept as app.log.old).
function Write-AppLog {
    param([string]$Text)
    $path = [string]$script:AppLogPath
    if (-not $path -or -not $Text) { return }
    try {
        $dir = [IO.Path]::GetDirectoryName($path)
        if ($dir -and -not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
        try {
            $fi = New-Object IO.FileInfo($path)
            if ($fi.Exists -and $fi.Length -gt 1MB) {
                $old = $path + '.old'
                if ([IO.File]::Exists($old)) { [IO.File]::Delete($old) }
                [IO.File]::Move($path, $old)
            }
        } catch { }
        $line = [DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + ' ' + ($Text -replace "[`r`n]+", ' ') + "`r`n"
        [IO.File]::AppendAllText($path, $line, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

# The Stop part's record of a stopped session, read before the job takes its own copies.
function New-DoneSession {
    param([string]$SessionDir, [string]$MasterWav, [datetime]$StartLocal, [string]$Duration, $Store = $null,
          [string]$LatestSnapshot = '', [double]$CloudSeconds = 0)
    $screen = $null
    foreach ($sj in @($script:screenJobs)) { if ($null -ne $sj -and $MasterWav -and [string]$sj.Wav -eq $MasterWav) { $screen = $sj } }
    return @{
        SessionDir = $SessionDir; MasterWav = $MasterWav; StartLocal = $StartLocal; Duration = $Duration
        ScreenJob = $screen; Store = $Store; LatestSnapshot = $LatestSnapshot; CloudSeconds = $CloudSeconds; FinalTranscript = $null
    }
}

function Get-DoneDefaultName {
    param([datetime]$Start)
    if ($Start -eq [datetime]::MinValue) { $Start = [datetime]::Now }
    return ('Meeting ' + $Start.ToString('yyyy-MM-dd HH-mm', [Globalization.CultureInfo]::InvariantCulture))
}

# The last folder Save here used, while it exists. Else (spec 5.5, the first time) the recording
# folder from Settings: the folder this meeting was recorded into while it exists, else what the
# "Save recordings to" box shows now (Settings.SaveFolder is only updated from it at close).
function Get-DoneDefaultFolder {
    param([hashtable]$Session = $null)
    $last = [string]$script:Settings['LastSaveFolder']
    if ($last) { try { if ([IO.Directory]::Exists($last)) { return $last } } catch { } }
    if ($null -ne $Session -and $Session.MasterWav) {
        try {
            $rec = [IO.Path]::GetDirectoryName([string]$Session.MasterWav)
            if ($rec -and [IO.Directory]::Exists($rec)) { return $rec }
        } catch { }
    }
    $box = ''
    try { if ($null -ne $txtLiveDest) { $box = ([string]$txtLiveDest.Text).Trim() } } catch { }
    if ($box) { return $box }
    return [string]$script:Settings['SaveFolder']
}

# A new entry, added to the list. -Job $null: a session cancelled during Stop, or a restored
# pending save; either counts as "final pass over".
function New-DoneEntry {
    param([hashtable]$Session, $Job = $null)
    $script:doneSeq = [int]$script:doneSeq + 1
    $entry = @{
        Id = [int]$script:doneSeq; Session = $Session; Job = $Job
        Name = (Get-DoneDefaultName $Session.StartLocal); Folder = (Get-DoneDefaultFolder -Session $Session)
        State = 'idle'; Message = ''; Warning = ''; Mover = $null; Journal = ''; Map = $null
    }
    if ($null -eq $script:doneEntries) { $script:doneEntries = New-Object System.Collections.ArrayList }
    [void]$script:doneEntries.Add($entry)
    return $entry
}

# The final transcript: the job's, else the session's; -Derive falls back to v1's name beside the WAV.
function Get-DoneTranscriptPath {
    param($Entry, [switch]$Derive)
    if ($null -ne $Entry.Job -and $Entry.Job.FinalTranscript) { return [string]$Entry.Job.FinalTranscript }
    if ($Entry.Session.FinalTranscript) { return [string]$Entry.Session.FinalTranscript }
    if (-not $Derive) { return '' }
    $wav = [string]$Entry.Session.MasterWav
    if (-not $wav) { return '' }
    return [IO.Path]::Combine([IO.Path]::GetDirectoryName($wav), [IO.Path]::GetFileNameWithoutExtension($wav) + '_Transcript.txt')
}

function Get-DoneScreenJob {
    param($Entry)
    if ($null -ne $Entry.Session.ScreenJob) { return $Entry.Session.ScreenJob }
    if ($null -ne $Entry.Job) { return $Entry.Job.ScreenJob }
    return $null
}

function Get-DoneTitleText {
    param($Entry)
    $d = [string]$Entry.Session.Duration
    $ts = [TimeSpan]::Zero
    if ([TimeSpan]::TryParse($d, [Globalization.CultureInfo]::InvariantCulture, [ref]$ts)) {
        $h = [int][Math]::Floor($ts.TotalHours)
        $d = if ($h -gt 0) { '{0}:{1:00}:{2:00}' -f $h, $ts.Minutes, $ts.Seconds } else { '{0:00}:{1:00}' -f $ts.Minutes, $ts.Seconds }
    }
    return ([string][char]0x2713 + ' Recording Finished ' + [char]0xB7 + ' ' + $d)
}

# The panel's "what moves" lines.
function Get-DoneFileList {
    param($Entry)
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('Audio (.wav)')
    [void]$lines.Add('Final Transcript (.txt)')
    [void]$lines.Add('Live Notes (transcript.md + Status + Metrics)')
    $dir = [string]$Entry.Session.SessionDir
    try {
        $snaps = [IO.Path]::Combine($dir, 'snapshots')
        if ($dir -and [IO.Directory]::Exists($snaps) -and @([IO.Directory]::GetFiles($snaps, '*.jpg')).Count -gt 0) { [void]$lines.Add('Snapshots') }
    } catch { }
    $sj = Get-DoneScreenJob $Entry
    $mp4 = $false
    if ($null -ne $sj) {
        $mp4 = ($sj.Mp4 -and [IO.File]::Exists([string]$sj.Mp4)) -or ($null -ne $script:screenJobs -and $script:screenJobs.Contains($sj))
    } elseif ($Entry.Session.MasterWav) {
        try { $mp4 = [IO.File]::Exists([IO.Path]::ChangeExtension([string]$Entry.Session.MasterWav, '.mp4')) } catch { }
    }
    if ($mp4) { [void]$lines.Add('Screen Recording (.mp4)') }
    return ,$lines.ToArray()
}

# The set's members that exist now, each with its target <folder>\<Resolved><suffix>.
function Get-DoneMoveItems {
    param($Entry, [string]$Resolved)
    $s = $Entry.Session
    $folder = [string]$Entry.Folder
    $wav = [string]$s.MasterWav
    if (-not $wav -or -not $folder) { return }
    $dir = [IO.Path]::GetDirectoryName($wav)
    $base = [IO.Path]::GetFileNameWithoutExtension($wav)
    $txt = Get-DoneTranscriptPath $Entry -Derive
    $outBase = if ($txt.EndsWith('_Transcript.txt', [StringComparison]::OrdinalIgnoreCase)) { $txt.Substring(0, $txt.Length - 15) } else { [IO.Path]::Combine($dir, $base) }
    $sj = Get-DoneScreenJob $Entry
    $mp4 = if ($null -ne $sj -and $sj.Mp4) { [string]$sj.Mp4 } else { [IO.Path]::Combine($dir, $base + '.mp4') }
    $mkv = if ($null -ne $sj -and $sj.Mkv) { [string]$sj.Mkv } else { [IO.Path]::Combine($dir, $base + '_screen.mkv') }
    $live = if ($s.SessionDir) { ([string]$s.SessionDir).TrimEnd('\', '/') } else { [IO.Path]::Combine($dir, $base + '_live') }
    $set = @(
        @($wav, '.wav', $false), @($txt, ' - Transcript.txt', $false), @(($outBase + '.json'), '.json', $false),
        @(($wav + '.transcription.log'), '.wav.transcription.log', $false), @($mp4, ' - Screen.mp4', $false),
        @($mkv, ' - Screen.mkv', $false), @($live, ' - Live', $true)
    )
    $seen = @{}
    foreach ($m in $set) {
        $src = [string]$m[0]
        if (-not $src -or $seen.ContainsKey($src)) { continue }
        $exists = if ($m[2]) { [IO.Directory]::Exists($src) } else { [IO.File]::Exists($src) }
        if (-not $exists) { continue }
        $seen[$src] = $true
        $item = New-Object AudioEngine.MoveItem
        $item.Source = $src
        $item.Target = [IO.Path]::Combine($folder, $Resolved + [string]$m[1])
        $item.IsDirectory = [bool]$m[2]
        $item
    }
}

# Chip item text (spec table, first match wins).
function Get-DoneStateText {
    param($Entry)
    switch ([string]$Entry.State) {
        'saved'  {
            if ($Entry.Warning) { return 'Saved with a Warning' }   # moved, but the app could not follow it everywhere
            return ([string][char]0x2713 + ' Saved')
        }
        'moving' { return 'Moving' }
        'error'  { return 'Not Saved' }
    }
    $job = $Entry.Job
    if ($null -ne $job) {
        if ($job.Paused) { return 'Paused While Recording' }
        $st = [string]$job.State
        if ($st -eq 'queued') { return 'Waiting' }
        if (@('converting', 'gain', 'transcribing', 'formatting') -contains $st) { return ('Working ' + [int]$job.Progress + '%') }
        if (@('failed', 'cancelled') -contains $st) { return 'No Final Transcript' }
    } elseif (-not (Test-DoneTranscriptExists $Entry)) { return 'No Final Transcript' }
    return ([string][char]0x2713 + ' Ready')
}

# A job-less entry (a restored pending save, or a Stop whose job could not start) is ready
# only when its final transcript is on disk.
function Test-DoneTranscriptExists {
    param($Entry)
    try {
        $t = Get-DoneTranscriptPath $Entry -Derive
        return ([bool]$t -and [IO.File]::Exists($t))
    } catch { return $false }
}

# The panel's progress line (same table). A save still pending says so when pending-save.json
# could not be written (a close now would lose it).
function Get-DoneProgressText {
    param($Entry)
    $t = Get-DoneProgressCore $Entry
    if ($script:pendingSaveError -and @('waiting', 'moving') -contains [string]$Entry.State) {
        $t += ' Warning: could not write pending-save.json (' + [string]$script:pendingSaveError + '); if the app closes before the save finishes, the save cannot resume.'
    }
    return $t
}

function Get-DoneProgressCore {
    param($Entry)
    switch ([string]$Entry.State) {
        'saved'  {
            if ($Entry.Warning) {
                $t = 'Saved to ' + [string]$Entry.Folder + '.'
                if ($Entry.Message) { $t += ' ' + [string]$Entry.Message }
                return ($t + ' ' + [string]$Entry.Warning)
            }
            $t = [string][char]0x2713 + ' Saved to ' + [string]$Entry.Folder
            if ($Entry.Message) { $t += ' ' + [string]$Entry.Message }   # a leftover old copy
            return $t
        }
        'moving' { return 'Moving the Files' }
        'error'  { return [string]$Entry.Message }
    }
    $job = $Entry.Job
    if ($null -ne $job) {
        if ($job.Paused) { return 'Paused While Recording' }
        $st = [string]$job.State
        if ($st -eq 'queued') { return 'Waiting for the Final Transcript' }
        if (@('converting', 'gain', 'transcribing', 'formatting') -contains $st) {
            if ($Entry.State -eq 'waiting') { return 'Will Save After the Final Transcript' }
            return ('Making the Final Transcript ' + [int]$job.Progress + '%')
        }
        if (@('failed', 'cancelled') -contains $st) { return 'The final transcript did not finish.' }
    } elseif (-not (Test-DoneTranscriptExists $Entry)) { return 'The final transcript did not finish.' }
    return ([string][char]0x2713 + ' Final Transcript Ready')
}

# A failed move whose journal is still on disk: the set may be split between the folders, and
# only the next start (Task 14 recovery) may finish or roll it back. Until then the entry keeps
# its journal, name and folder, and cannot be saved again (a retry would orphan the journal).
function Test-DoneJournalKept {
    param($Entry)
    if ($null -eq $Entry -or [string]$Entry.State -ne 'error' -or -not $Entry.Journal) { return $false }
    try { return [IO.File]::Exists([string]$Entry.Journal) } catch { return $true }
}

# Copies the typed name and folder into the entry the panel shows, while they are still editable:
# idle, error, and waiting (spec 5.5: the owner may type the name and choose the folder while the
# final pass runs; Start-DoneMove resolves the names only when the move begins).
function Save-DoneEntryFields {
    $e = $script:doneShown
    if ($null -eq $e -or @('idle', 'error', 'waiting') -notcontains [string]$e.State) { return }
    if (Test-DoneJournalKept $e) { return }
    $e.Name = [string]$txtDoneName.Text
    $e.Folder = [string]$txtDoneFolder.Text
}

# $txtDoneName TextChanged and Change: the typed fields go into the shown entry; a save that
# waits is re-targeted, pending-save.json included.
function Sync-DoneEntryFields {
    if ($script:doneFieldsLoading) { return }
    $e = $script:doneShown
    if ($null -eq $e) { return }
    $name = [string]$e.Name
    $folder = [string]$e.Folder
    Save-DoneEntryFields
    if ([string]$e.State -eq 'waiting' -and ($name -cne [string]$e.Name -or $folder -cne [string]$e.Folder)) {
        Write-PendingSaves
        $script:doneSig = ''
    }
}

# Fills the boxes from an entry without TextChanged copying them back (into whichever entry).
function Set-DoneFieldsText {
    param([string]$Name, [string]$Folder)
    $was = [bool]$script:doneFieldsLoading
    $script:doneFieldsLoading = $true
    try {
        $txtDoneName.Text = $Name
        $txtDoneFolder.Text = $Folder
    } finally { $script:doneFieldsLoading = $was }
}

# Refreshes the panel from the entry it shows (never touches the typed fields).
function Update-DonePanel {
    $e = $script:doneShown
    if ($null -eq $e) { return }
    $lblDoneTitle.Text = Get-DoneTitleText $e
    # The progress line wraps (Ruling 28); a text that needs another number of lines lays the panel out again.
    $progText = Get-DoneProgressText $e
    $progRelayout = $false
    if ($lblDoneProgress.Text -cne $progText) {
        $lblDoneProgress.Text = $progText
        if ($lblDoneProgress.Width -gt 1) {
            $ps = [Math]::Max(1.0, [double]$script:UiScale)
            $needH = [Math]::Max([Math]::Max([int][Math]::Round(20 * $ps), $lblDoneProgress.Font.Height + 4), (Get-WrapTextHeight $progText $lblDoneProgress.Font $lblDoneProgress.Width) + 4)
            $progRelayout = ($needH -ne $lblDoneProgress.Height)
        }
    }
    $cloudSeconds = [double]$e.Session.CloudSeconds
    $lblDoneCost.Text = if ($cloudSeconds -gt 0) { Get-CloudCostText $cloudSeconds } else { '' }
    $lblDoneCost.Visible = ($cloudSeconds -gt 0)
    $prefix = if ($e.State -eq 'saved') { 'Moved: ' } else { 'Will Move: ' }
    [string[]]$files = Get-DoneFileList $e   # one array (it returns ,array): @() would nest it
    $filesText = Format-DoneFilesText $prefix $files
    $filesChanged = ($lblDoneFiles.Text -cne $filesText)
    $lblDoneFiles.Text = $filesText
    # The full list, one item a line (the label wraps it; this reads it without the panel).
    if ($null -ne $tipControlBar) {
        $tip = $prefix.Trim() + "`r`n" + ($files -join "`r`n")
        if ($tipControlBar.GetToolTip($lblDoneFiles) -cne $tip) { $tipControlBar.SetToolTip($lblDoneFiles, $tip) }
    }
    # A list with more or fewer items can take another line: the panel and the transcript follow.
    if (($filesChanged -or $progRelayout) -and $script:donePanelOn) { Update-FeedLayout }
    $locked = (@('moving', 'saved') -contains [string]$e.State) -or (Test-DoneJournalKept $e)
    $txtDoneName.ReadOnly = $locked
    $btnDoneBrowse.Enabled = -not $locked
    $btnDoneSave.Enabled = -not $locked -and [string]$e.State -ne 'waiting'   # already asked; edits re-target it
    $btnDoneNew.Text = if ($script:recordingSessionActive) { 'Hide' } else { 'New Recording' }
}

function Show-DoneEntry {
    param($Entry)
    if ($null -eq $Entry) { return }
    Sync-DoneEntryFields
    $script:doneShown = $Entry
    Set-DoneFieldsText ([string]$Entry.Name) ([string]$Entry.Folder)
    Update-DonePanel
    Set-DonePanel $true
}

function Hide-DonePanel {
    Sync-DoneEntryFields
    $script:doneShown = $null
    Set-DonePanel $false
}

# $mnuDoneList item Click. Works while a recording runs: the panel then sits above the live feed.
function Invoke-DoneListPick {
    param([int]$Id)
    foreach ($e in @($script:doneEntries)) {
        if ($null -ne $e -and [int]$e.Id -eq $Id) { Show-DoneEntry -Entry $e; return }
    }
}

# $btnDoneNew Click ("New recording", "Hide" while recording). Spec 5.3: Record is the only
# start path, so this only hides the panel, and clears the feed when no recording runs.
function Invoke-DoneNew {
    $busy = [bool]($script:recordingSessionActive -or $script:finalizing)
    Hide-DonePanel
    if ($busy) { return }
    $txtLiveFeed.Clear()
    Reset-LiveFeed
    Set-Pill $pillLive 'Idle' 'idle'
}

# $btnDoneOpen Click: the saved folder, else the folder the WAV is in now.
function Invoke-DoneOpen {
    $e = $script:doneShown
    if ($null -eq $e) { return }
    $dir = if ($e.State -eq 'saved') { [string]$e.Folder } else { [IO.Path]::GetDirectoryName([string]$e.Session.MasterWav) }
    if (-not $dir -or -not [IO.Directory]::Exists($dir)) { Show-Toast 'The folder no longer exists.'; return }
    [void][Diagnostics.Process]::Start((Join-Path $env:WINDIR 'explorer.exe'), ('"' + $dir + '"'))
}

# The chip: text, visibility, and its menu rebuilt (oldest first; each item's Tag is the entry Id).
function Update-DoneList {
    $n = @($script:doneEntries).Count
    $btnDoneList.Text = 'Finished Meetings (' + $n + ')'
    $on = $n -gt 0
    $btnDoneList.Visible = $on
    $mnuDoneList.Items.Clear()
    foreach ($e in @($script:doneEntries)) {
        if ($null -eq $e) { continue }
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem(([string]$e.Name + ' ' + [char]0x2014 + ' ' + (Get-DoneStateText $e)))
        $mi.Tag = [int]$e.Id
        $mi.Add_Click({ param($s, $a) try { Invoke-DoneListPick -Id ([int]$s.Tag) } catch { } })
        [void]$mnuDoneList.Items.Add($mi)
    }
    if ($on -ne [bool]$script:doneListOn) {
        $script:doneListOn = $on
        Update-AppLayout
    }
}

# Exact copy for a failed move. 'other' (and the mover's 'crash') carry the mover's message.
function Get-DoneErrorText {
    param([string]$Kind, [string]$Path, [string]$Folder, [string]$Message = '')
    $tail = ' Nothing was moved; all files are still in the old place.'
    $file = [string]$Path
    try { if ($Path) { $file = [IO.Path]::GetFileName($Path.TrimEnd('\', '/')) } } catch { }
    switch ($Kind) {
        'missing'  { return ('This folder no longer exists: ' + $Folder + $tail) }
        'denied'   { return ('No permission to write to the folder: ' + $Folder + $tail) }
        'full'     { return ('The disk is full at ' + $Folder + '.' + $tail) }
        'inuse'    { return ($file + ' is in use by another app. Close it and try again.' + $tail) }
        'toolong'  { return ('The name or folder path is too long.' + $tail) }
        'leftover' { return ('Moved, but an old copy of ' + $file + ' was left behind.') }
        'kept'     { return ('The move did not finish: ' + $Message + ' It will be finished or undone the next time the app opens; do not touch the files in ' + $Folder + ' until then.') }
        'unfinished' {
            $why = if ($Message) { ': ' + $Message.TrimEnd('.') + '.' } else { '.' }
            return ('The save did not finish' + $why + ' Check the files in ' + $Folder + ' and in the old folder before trying again.')
        }
    }
    return ('Could not move: ' + $Message + $tail)
}

# pending-save.json next to settings.json: every save asked for and not done, and an error whose
# move journal is still there (the next start finishes it). Written atomically.
function Write-PendingSaves {
    $list = New-Object System.Collections.ArrayList
    foreach ($e in @($script:doneEntries)) {
        if ($null -eq $e) { continue }
        $pending = (@('waiting', 'moving') -contains [string]$e.State) -or ($e.State -eq 'error' -and $e.Journal)
        if (-not $pending) { continue }
        [void]$list.Add([ordered]@{
            sessionDir = [string]$e.Session.SessionDir; masterWav = [string]$e.Session.MasterWav
            finalTranscript = [string](Get-DoneTranscriptPath $e); name = [string]$e.Name; folder = [string]$e.Folder; journal = [string]$e.Journal
        })
    }
    $path = [IO.Path]::Combine($AppDataDir, 'pending-save.json')
    $temp = $path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    $failure = ''
    try {
        $json = ConvertTo-Json -InputObject ([ordered]@{ version = 1; entries = @($list.ToArray()) }) -Depth 4
        [IO.File]::WriteAllText($temp, $json, (New-Object Text.UTF8Encoding($false)))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp, $path, [NullString]::Value) }   # a plain $null becomes '' and throws
        else { [IO.File]::Move($temp, $path) }
    } catch { $failure = [string]$_.Exception.Message; if (-not $failure) { $failure = 'unknown error' } }
    finally { try { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } } catch { } }
    Set-PendingSaveError $failure $path
}

# A failed pending-save.json write is logged (once per distinct failure) and shown: a toast when
# writes start failing, and the panel line of every save still pending (Get-DoneProgressText).
function Set-PendingSaveError {
    param([string]$Message, [string]$Path)
    $was = [string]$script:pendingSaveError
    $script:pendingSaveError = [string]$Message
    if ($Message -and $Message -cne $was) {
        Write-AppLog ('Could not write ' + $Path + ' (pending saves are lost if the app closes now): ' + $Message)
        if (-not $was) { try { Show-Toast 'Could Not Write pending-save.json (Details in app.log)' } catch { } }
    } elseif (-not $Message -and $was) {
        Write-AppLog ('Wrote ' + $Path + ' again.')
    }
    if ($Message -cne $was) { $script:doneSig = '' }
}

# The saved list, or nothing when the file is missing or unreadable. Each item has sessionDir,
# masterWav, finalTranscript, name, folder and journal (Task 14 completes them at start).
function Read-PendingSaves {
    $path = [IO.Path]::Combine($AppDataDir, 'pending-save.json')
    if (-not [IO.File]::Exists($path)) { return }
    try { $o = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { return }
    if ($null -eq $o -or [int]$o.version -ne 1) { return }
    foreach ($x in @($o.entries)) {
        if ($null -eq $x) { continue }
        [pscustomobject]@{
            sessionDir = [string]$x.sessionDir; masterWav = [string]$x.masterWav; finalTranscript = [string]$x.finalTranscript
            name = [string]$x.name; folder = [string]$x.folder; journal = [string]$x.journal
        }
    }
}

# Save here: the typed fields, a sanitized name, then the entry waits (Step-DoneSaves moves it).
function Request-DoneSave {
    param($Entry)
    if ($null -eq $Entry) { return }
    Save-DoneEntryFields
    if (@('idle', 'error') -notcontains [string]$Entry.State) { return }
    if (Test-DoneJournalKept $Entry) { return }   # the next start finishes that move first
    $Entry.Name = [AudioEngine.SessionNames]::Sanitize([string]$Entry.Name)
    if (-not $Entry.Folder) { $Entry.Folder = Get-DoneDefaultFolder -Session $Entry.Session }
    if ($script:doneShown -eq $Entry) { Set-DoneFieldsText ([string]$Entry.Name) ([string]$Entry.Folder) }
    $Entry.State = 'waiting'
    $Entry.Message = ''
    $Entry.Warning = ''
    $Entry.Journal = ''
    Write-PendingSaves
    if ($script:doneShown -eq $Entry) { Update-DonePanel }
    $script:doneSig = ''
    if ($null -ne $finalPassTimer) { $finalPassTimer.Start() }
}

# The move may begin: the final pass is over, the store is finished and disposed (ruling 4: the
# job disposes it on every ending; the cancel-at-Stop branch does too), and the mux is done.
function Test-DoneReady {
    param($Entry)
    $job = $Entry.Job
    if ($null -ne $job -and @('done', 'failed', 'cancelled') -notcontains [string]$job.State) { return $false }
    $stores = @($Entry.Session.Store)
    if ($null -ne $job) { $stores += $job.Store }
    foreach ($st in $stores) {
        if ($null -eq $st) { continue }
        try { if (-not [bool]$st.IsDisposed) { return $false } } catch { return $false }
    }
    $sj = Get-DoneScreenJob $Entry
    if ($null -ne $sj -and $null -ne $script:screenJobs -and $script:screenJobs.Contains($sj)) { return $false }
    return $true
}

function Set-DoneError {
    param($Entry, [string]$Kind, [string]$Path, [string]$Message)
    if (-not $Kind -or $Kind -eq 'crash') { $Kind = 'other' }
    $Entry.Message = Get-DoneErrorText $Kind $Path ([string]$Entry.Folder) $Message
    $Entry.State = 'error'
    Write-AppLog ('Save "' + [string]$Entry.Name + '" to ' + [string]$Entry.Folder + ' failed (' + $Kind + '): ' + [string]$Path + ' ' + [string]$Message)
}

# Completing a finished move threw (or left the entry 'moving'): the entry becomes an error that
# says the save did not finish, the cause goes to the app log, and pending-save.json keeps the
# entry only while its move journal is still on disk (the next start finishes that move).
function Set-DoneFinishFailed {
    param($Entry, [string]$Message)
    $Entry.Mover = $null
    $Entry.State = 'error'
    $Entry.Message = Get-DoneErrorText 'unfinished' '' ([string]$Entry.Folder) $Message
    Write-AppLog ('Save "' + [string]$Entry.Name + '" to ' + [string]$Entry.Folder + ' did not finish: ' + $Message)
    try { if (-not ($Entry.Journal -and [IO.File]::Exists([string]$Entry.Journal))) { $Entry.Journal = '' } } catch { }
    try { Write-PendingSaves } catch { }
    $script:doneSig = ''
}

# The saved entry's warning: the parts of the app that still name the old place.
function Get-DoneWarningText {
    param([string[]]$Parts)
    return ('Warning: could not update ' + ($Parts -join ', ') + '; the AI agent may see the old location. Details in app.log.')
}

# Resolves the names, records the journal in pending-save.json, then starts the mover thread. The
# name and folder are the ones typed last (they stay editable while the save waits).
function Start-DoneMove {
    param($Entry)
    if ($script:doneShown -eq $Entry) { Save-DoneEntryFields }
    $Entry.Name = [AudioEngine.SessionNames]::Sanitize([string]$Entry.Name)
    if (-not $Entry.Folder) { $Entry.Folder = Get-DoneDefaultFolder -Session $Entry.Session }
    if ($script:doneShown -eq $Entry) { Set-DoneFieldsText ([string]$Entry.Name) ([string]$Entry.Folder) }
    $folder = [string]$Entry.Folder
    $err = $null
    $resolved = $null
    try { $resolved = [AudioEngine.SessionNames]::Resolve($folder, [string]$Entry.Name, [string[]]$script:DoneSuffixes, [ref]$err) }
    catch { Set-DoneError $Entry 'other' $folder $_.Exception.Message; Write-PendingSaves; return }
    if ($err -or -not $resolved) { Set-DoneError $Entry $(if ($err) { [string]$err } else { 'other' }) $folder 'no free file name'; Write-PendingSaves; return }
    $items = @(Get-DoneMoveItems $Entry $resolved)
    if ($items.Count -eq 0) { Set-DoneError $Entry 'other' $folder 'no files left to move'; Write-PendingSaves; return }
    $Entry.Map = @{}
    foreach ($it in $items) { $Entry.Map[$it.Source] = $it.Target }
    $Entry.Journal = [IO.Path]::Combine($folder, $resolved + '.move.json')
    $Entry.State = 'moving'
    Write-PendingSaves
    $script:doneMoving = $Entry
    try { $Entry.Mover = [AudioEngine.SessionMove]::Begin($folder, $Entry.Journal, [AudioEngine.MoveItem[]]$items) }
    catch {
        $script:doneMoving = $null
        $Entry.Journal = ''
        Set-DoneError $Entry 'other' $folder $_.Exception.Message
        Write-PendingSaves
    }
}

# The mover is done: the app follows the new paths, or the entry shows the plain error.
function Complete-DoneMove {
    param($Entry)
    $m = $Entry.Mover
    $Entry.Mover = $null
    if ($m.Ok -or $m.ErrorKind -eq 'leftover') {
        # Complete-SessionMove logs each step it could not do and sets $Entry.Warning, so the
        # entry never reads a plain "Saved" while status.json or the pointer name the old place.
        $Entry.Warning = ''
        try { Complete-SessionMove -Entry $Entry -Map $Entry.Map }
        catch {
            $why = [string]$_.Exception.Message
            Write-AppLog ('Save "' + [string]$Entry.Name + '" moved to ' + [string]$Entry.Folder + ', but the app could not follow it: ' + $why)
            $Entry.Warning = Get-DoneWarningText @('status.json', 'MCP pointer')
        }
        if ($m.ErrorKind -eq 'leftover') { Write-AppLog ('Save "' + [string]$Entry.Name + '" left an old copy behind: ' + [string]$m.ErrorPath) }
        $Entry.State = 'saved'
        $Entry.Message = if ($m.Ok) { '' } else { Get-DoneErrorText 'leftover' ([string]$m.ErrorPath) ([string]$Entry.Folder) }
        $Entry.Journal = ''
        $script:Settings.LastSaveFolder = [string]$Entry.Folder
        Export-AppSettings
    } else {
        Set-DoneError $Entry ([string]$m.ErrorKind) ([string]$m.ErrorPath) ([string]$m.ErrorMessage)
        # Nothing moved unless the mover kept its journal for the next start. A kept journal
        # means the set may be split: say so (not "Nothing was moved"), keep the journal in
        # pending-save.json, and keep Save here off (Test-DoneJournalKept).
        if ($Entry.Journal -and [IO.File]::Exists($Entry.Journal)) {
            $Entry.Message = Get-DoneErrorText 'kept' ([string]$m.ErrorPath) ([string]$Entry.Folder) ([string]$m.ErrorMessage)
        } else { $Entry.Journal = '' }
    }
    Write-PendingSaves
}

# $finalPassTimer tick: polls the running move, begins the next ready one, refreshes the chip and
# the panel when anything changed, and keeps the timer on while a save waits or the shown job runs.
function Step-DoneSaves {
    if ($script:doneStepping) { return }
    $script:doneStepping = $true
    try {
        $m = $script:doneMoving
        if ($null -ne $m -and ($null -eq $m.Mover -or $m.Mover.Done)) {
            $script:doneMoving = $null
            # Off doneMoving now: whatever Complete-DoneMove does, the entry must not stay 'moving'.
            try {
                if ($null -ne $m.Mover) { Complete-DoneMove $m }
            } catch {
                Set-DoneFinishFailed $m ([string]$_.Exception.Message)
            } finally {
                if ([string]$m.State -eq 'moving') { Set-DoneFinishFailed $m 'the move stopped responding' }
            }
        }
        if ($null -eq $script:doneMoving) {
            foreach ($e in @($script:doneEntries)) {
                if ($null -ne $e -and $e.State -eq 'waiting' -and (Test-DoneReady $e)) { Start-DoneMove $e; break }
            }
        }
        $sig = (@($script:doneEntries) | ForEach-Object { if ($null -ne $_) { [string]$_.Id + '|' + $_.Name + '|' + (Get-DoneStateText $_) + '|' + (Get-DoneProgressText $_) } }) -join "`n"
        $sig += "`n" + [string]$script:recordingSessionActive
        if ($sig -ne $script:doneSig) {
            $script:doneSig = $sig
            Update-DoneList
            if ($null -ne $script:doneShown) { Update-DonePanel }
        }
        $need = $null -ne $script:doneMoving
        foreach ($e in @($script:doneEntries)) {
            if ($null -eq $e) { continue }
            if ($e.State -eq 'waiting') { $need = $true }
            if ($e -eq $script:doneShown -and $null -ne $e.Job -and @('done', 'failed', 'cancelled') -notcontains [string]$e.Job.State) { $need = $true }
        }
        if ($need -and $null -ne $finalPassTimer -and -not $finalPassTimer.Enabled) { $finalPassTimer.Start() }
    } finally { $script:doneStepping = $false }
}

# After a move: status.json, the MCP pointer, transcript.md's "Final transcript:" line, the final
# transcript's header, the app's own state (only for the session it still holds, between
# recordings) and the entry and its job follow the new paths. Each step is best effort.
function Complete-SessionMove {
    param($Entry, [hashtable]$Map)
    $s = $Entry.Session
    $job = $Entry.Job
    $oldDir = ([string]$s.SessionDir).TrimEnd('\', '/')
    $oldWav = [string]$s.MasterWav
    $oldTxt = Get-DoneTranscriptPath $Entry -Derive
    $newDir = if ($oldDir -and $Map.ContainsKey($oldDir)) { [string]$Map[$oldDir] } else { $oldDir }
    $newWav = if ($oldWav -and $Map.ContainsKey($oldWav)) { [string]$Map[$oldWav] } else { $oldWav }
    $newTxt = if ($oldTxt -and $Map.ContainsKey($oldTxt)) { [string]$Map[$oldTxt] } else { '' }
    if (-not $newTxt) { $oldTxt = '' }
    $oldSnap = [string]$s.LatestSnapshot
    if (-not $oldSnap -and $newDir) {
        try { $oldSnap = [string](([IO.File]::ReadAllText([IO.Path]::Combine($newDir, 'status.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).latestSnapshot) } catch { $oldSnap = '' }
    }
    $newSnap = ''
    if ($oldSnap -and $oldDir -and $oldSnap.StartsWith($oldDir + '\', [StringComparison]::OrdinalIgnoreCase)) { $newSnap = $newDir + $oldSnap.Substring($oldDir.Length) }
    # Each step that fails (not one with nothing to do) is logged, and the entry's Warning names it.
    $failed = New-Object System.Collections.ArrayList
    $why = @{}
    if ($newDir) {
        $ok = $false
        try { $ok = [bool][AudioEngine.LiveStore]::RewriteStatusPaths($newDir, $newWav, $newTxt, $newSnap) } catch { $why['status.json'] = $_.Exception.Message }
        if (-not $ok -and ($why.ContainsKey('status.json') -or [IO.File]::Exists([IO.Path]::Combine($newDir, 'status.json')))) { [void]$failed.Add('status.json') }
    }
    if ($oldDir -and $newDir -ne $oldDir) {
        $ptr = [string]$script:LivePointerPath
        $ok = $false
        try { $ok = [bool][AudioEngine.LiveStore]::MovePointer($ptr, $oldDir, $newDir) } catch { $why['MCP pointer'] = $_.Exception.Message }
        if (-not $ok -and $ptr -and [IO.File]::Exists($ptr)) {
            # False is normal when the pointer names another session; stale only if it still names this one.
            $stale = $true
            $text = Read-SharedText $ptr
            if ($text) { try { $stale = [string]::Equals(([string]($text | ConvertFrom-Json).sessionDir).TrimEnd('\', '/'), $oldDir, [StringComparison]::OrdinalIgnoreCase) } catch { $stale = $true } }
            if ($stale) { [void]$failed.Add('MCP pointer') }
        }
    }
    if ($newTxt -and $newDir) {
        $md = [IO.Path]::Combine($newDir, 'transcript.md')
        $ok = $false
        try { $ok = [bool][AudioEngine.LiveStore]::RewriteFinalTranscriptLine($md, $oldTxt, $newTxt) } catch { $why['transcript.md'] = $_.Exception.Message }
        if (-not $ok -and [IO.File]::Exists($md)) {
            $text = Read-SharedText $md
            if ($null -eq $text -or $text.Contains('Final transcript: ' + $oldTxt)) { [void]$failed.Add('transcript.md') }
        }
    }
    if ($newTxt) { try { [void](Update-TranscriptHeaderPaths -Path $newTxt -OldWav $oldWav -NewWav $newWav) } catch { $why['final transcript header'] = $_.Exception.Message; [void]$failed.Add('final transcript header') } }
    $current = ($oldDir -and [string]::Equals(([string]$script:liveSessionDir).TrimEnd('\', '/'), $oldDir, [StringComparison]::OrdinalIgnoreCase)) -or
               ($oldWav -and [string]::Equals([string]$script:masterWav, $oldWav, [StringComparison]::OrdinalIgnoreCase))
    $recording = [bool]$script:recordingSessionActive
    try { if ([AudioEngine.CoreAudio]::IsRecording) { $recording = $true } } catch { }
    if ($current -and -not $recording) {
        try { [AudioEngine.CoreAudio]::SetFinishedWavPath($newWav) } catch { $why['copy audio'] = $_.Exception.Message; [void]$failed.Add('copy audio') }
        $script:masterWav = $newWav
        if ($oldDir) { $script:liveSessionDir = $newDir }
        $snapNow = [string]$script:liveLatestSnapshot
        if ($snapNow -and $oldDir -and $snapNow.StartsWith($oldDir + '\', [StringComparison]::OrdinalIgnoreCase)) { $script:liveLatestSnapshot = $newDir + $snapNow.Substring($oldDir.Length) }
        elseif ($newSnap) { $script:liveLatestSnapshot = $newSnap }
    }
    if ($oldDir) { $s.SessionDir = $newDir }
    $s.MasterWav = $newWav
    if ($newTxt) { $s.FinalTranscript = $newTxt }
    $s.LatestSnapshot = $newSnap
    if ($null -ne $s.Store) { try { $s.Store.Info.MasterWav = $newWav; if ($newTxt) { $s.Store.Info.FinalTranscript = $newTxt } } catch { } }
    if ($null -ne $job) {
        if ($oldDir) { $job.SessionDir = $newDir }
        $job.MasterWav = $newWav
        if ($newTxt) { $job.FinalTranscript = $newTxt }
    }
    if ($oldDir -and $newDir -ne $oldDir) { try { Move-RecoverySessionDir -Entry $Entry -OldDir $oldDir -NewDir $newDir } catch { $why['recovery list'] = $_.Exception.Message; [void]$failed.Add('recovery list') } }
    foreach ($part in $failed) {
        $detail = if ($why.ContainsKey($part)) { ': ' + [string]$why[$part] } else { '' }
        Write-AppLog ('Save "' + [string]$Entry.Name + '" moved to ' + $newDir + ', but ' + $part + ' was not updated' + $detail)
    }
    $Entry.Warning = if ($failed.Count -gt 0) { Get-DoneWarningText @($failed.ToArray()) } else { '' }
}

# The Stop part when its final pass job could not be made or queued: no final pass, so the store
# is finished with the undrained note and disposed here, and the feed, the pill, the diagnostic
# log beside the WAV and the stream line say why. (A close during the drain is not a reason: the
# Stop then queues the job as usual and the close that follows asks first, spec 5.7.)
function Complete-JoblessStop {
    param([string]$note, [string]$Message)
    $failureMessage = if ($Message) { $Message } else { 'The final transcript could not be started.' }
    $diagnosticLog = $script:masterWav + '.transcription.log'
    Add-Line $txtLiveFeed "[Error] $failureMessage"
    try { [IO.File]::WriteAllText($diagnosticLog, ((Get-Date -Format s)+"`r`n"+$failureMessage+"`r`nAudio: "+$script:masterWav), (New-Object Text.UTF8Encoding($true))); Add-Line $txtLiveFeed "Diagnostic Log: $diagnosticLog" } catch { }
    $feedTimer.Stop()
    if ($null -ne $script:liveStore) {
        try { Update-LiveFeed -Force } catch { }
        try { $script:liveStore.Finish($null, $(if ($note) { $note } else { Get-LiveEndNote $script:liveStore })) } catch { }
        try { Update-LiveFeed -Force } catch { }
        try { $script:liveStore.Dispose() } catch { }
    }
    Set-Pill $pillLive 'Failed' 'error'
    Set-FitText $lblStreamInfo ('Audio kept. ' + $failureMessage) $tipControlBar
}

# The Stop part's finally: Record and the device controls are usable again, whatever happened
# above. Not while a failed StopRecording left the recording running (Record then stays Stop).
function Restore-RecordControls {
    if ($script:recordingSessionActive) { return }
    try { $btnRecord.Enabled = $true; $btnRecord.Text = 'Record'; $btnRecord.Kind = 'Danger'; $btnRecord.Invalidate() } catch { }
    foreach ($c in @($chkSys, $chkMic, $cmbOutputDev, $cmbInputDev, $btnRefreshDev, $btnTabFile, $chkScreenRec)) {
        if ($null -ne $c) { try { $c.Enabled = $true } catch { } }
    }
    try { Sync-MicMonitor } catch { }
}

# ==============================================================================
#  STARTUP RECOVERY (spec 5.5 interruption, 5.7 crash recovery)
# ==============================================================================
# At Shown, first: a move a crash interrupted is finished or rolled back, the other pending saves
# are queued again, and sessions left without a final transcript are offered on the banner, one
# at a time. Never a modal (the smoke harnesses start on Application.Idle, after Shown), and the
# scan never opens a cloud placeholder (that would download it).
$script:recoveryOffer  = $null   # the session the banner offers now
$script:recoveryOffers = @()     # the sessions still to offer in this run

function Clear-RecoveryOffers {
    $script:recoveryOffer = $null
    $script:recoveryOffers = @()
}

# A cloud placeholder (OneDrive): Offline (0x1000) or RecallOnDataAccess (0x400000).
function Test-PlaceholderDir {
    param($Item)
    if ($null -eq $Item) { return $false }
    try { $a = [long]$Item.Attributes } catch { return $false }
    return [bool]((($a -band 0x1000) -ne 0) -or (($a -band 0x400000) -ne 0))
}

# A small file read shared (a store or another window may be writing it), or $null.
function Read-SharedText {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $null }
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]'ReadWrite, Delete'))
        try { return (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return $null }
}

function Read-SessionStatus {
    param([string]$Dir)
    if ([string]::IsNullOrEmpty($Dir)) { return $null }
    $text = Read-SharedText ([IO.Path]::Combine($Dir, 'status.json'))
    if (-not $text) { return $null }
    try { return ($text | ConvertFrom-Json) } catch { return $null }
}

# The meeting's name from its live folder: Recording_<stamp>_live -> Recording_<stamp>, <name> - Live -> <name>.
function Get-SessionDisplayName {
    param([string]$Dir)
    $n = [IO.Path]::GetFileName(([string]$Dir).TrimEnd('\', '/'))
    if ($n.EndsWith(' - Live', [StringComparison]::OrdinalIgnoreCase)) { return $n.Substring(0, $n.Length - 7) }
    if ($n.EndsWith('_live', [StringComparison]::OrdinalIgnoreCase)) { return $n.Substring(0, $n.Length - 5) }
    return $n
}

# A master WAV's length as $lblDuration shows it: the data bytes after the 44-byte header / 32000
# (16 kHz mono 16-bit), whole seconds.
function Get-SessionWavDuration {
    param([string]$Wav)
    $len = [long]0
    try { if ($Wav) { $len = (New-Object IO.FileInfo($Wav)).Length } } catch { $len = 0 }
    $ts = [TimeSpan]::FromSeconds([Math]::Floor([Math]::Max(0, $len - 44) / 32000.0))
    return ('{0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
}

function Get-DeclinedFinals {
    return @(([string]$script:Settings['DeclinedFinals']) -split '\|' | Where-Object { $_ })
}

# No: that session is not offered again (the last 50 are kept).
function Add-DeclinedFinal {
    param([string]$Dir)
    $d = ([string]$Dir).TrimEnd('\', '/')
    if (-not $d) { return }
    $list = @(@(Get-DeclinedFinals | Where-Object { -not [string]::Equals($_.TrimEnd('\', '/'), $d, [StringComparison]::OrdinalIgnoreCase) }) + $d)
    if ($list.Count -gt 50) { $list = @($list | Select-Object -Last 50) }
    $script:Settings.DeclinedFinals = $list -join '|'
    Export-AppSettings
}

function Get-RecoveryOfferText {
    param($Offer)
    return ('Make the final transcript for ' + [string]$Offer.Name + '?')
}

# A session a save moved (Complete-SessionMove) keeps its answer: a No given under the old dir
# follows it to the new one, and its offer (shown or queued) names the new folder, so No and Yes
# act on where the files are now.
function Move-RecoverySessionDir {
    param($Entry, [string]$OldDir, [string]$NewDir)
    $old = ([string]$OldDir).TrimEnd('\', '/')
    $new = ([string]$NewDir).TrimEnd('\', '/')
    if (-not $old -or -not $new -or [string]::Equals($old, $new, [StringComparison]::OrdinalIgnoreCase)) { return }
    $hit = $false
    $out = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($d in @(Get-DeclinedFinals)) {
        $t = $d.TrimEnd('\', '/')
        if ([string]::Equals($t, $old, [StringComparison]::OrdinalIgnoreCase)) { $hit = $true; $t = $new }
        if ($seen.ContainsKey($t.ToLowerInvariant())) { continue }
        $seen[$t.ToLowerInvariant()] = $true
        [void]$out.Add($t)
    }
    if ($hit) {
        $script:Settings.DeclinedFinals = @($out.ToArray()) -join '|'
        Export-AppSettings
    }
    $name = Get-SessionDisplayName $new
    $shownMoved = $false
    foreach ($o in @(@($script:recoveryOffer) + @($script:recoveryOffers))) {
        if ($null -eq $o) { continue }
        $mine = ($null -ne $Entry -and $null -ne $o.Entry -and [object]::ReferenceEquals($o.Entry, $Entry)) -or
                [string]::Equals(([string]$o.Dir).TrimEnd('\', '/'), $old, [StringComparison]::OrdinalIgnoreCase)
        if (-not $mine) { continue }
        $o.Dir = $new
        $o.Name = $name
        if ($null -ne $Entry -and $null -ne $Entry.Session -and $Entry.Session.MasterWav) { $o.MasterWav = [string]$Entry.Session.MasterWav }
        if ([object]::ReferenceEquals($o, $script:recoveryOffer)) { $shownMoved = $true }
    }
    if ($shownMoved -and $script:bannerMode -eq 'offer') { $lblBanner.Text = Get-RecoveryOfferText $script:recoveryOffer }
}

# Sessions left without a final transcript that still have their audio: status.json says
# finished=false or has no finalTranscript, the master WAV exists (Get-SessionMasterWav), and the
# owner has not said No. Candidates: -SessionDirs (pending saves, the pointer), then the top
# level of each folder (named *_live or * - Live, the newest 50). Placeholders are skipped, and the
# scan stops at BudgetMs. An unfinished session written less than 30 s ago (MCP's stale rule) is
# another window's live session, not a crash.
function Find-UnfinishedSessions {
    param([string[]]$Folders = @(), [string[]]$SessionDirs = @(), [int]$BudgetMs = 2000)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $declined = @{}
    foreach ($d in (Get-DeclinedFinals)) { $declined[$d.TrimEnd('\', '/').ToLowerInvariant()] = $true }
    $cands = New-Object System.Collections.ArrayList
    foreach ($d in @($SessionDirs)) {
        if ([string]::IsNullOrEmpty($d)) { continue }
        try { [void]$cands.Add((New-Object IO.DirectoryInfo(([string]$d).TrimEnd('\', '/')))) } catch { }
    }
    foreach ($f in @($Folders)) {
        if ($clock.ElapsedMilliseconds -ge $BudgetMs) { break }
        if ([string]::IsNullOrEmpty($f)) { continue }
        try {
            $root = New-Object IO.DirectoryInfo($f)
            if (-not $root.Exists -or (Test-PlaceholderDir $root)) { continue }
            $found = New-Object System.Collections.ArrayList
            foreach ($di in $root.EnumerateDirectories()) {
                if ($clock.ElapsedMilliseconds -ge $BudgetMs) { break }
                if ($di.Name -like '*_live' -or $di.Name -like '* - Live') { [void]$found.Add($di) }
            }
            foreach ($di in @($found | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 50)) { [void]$cands.Add($di) }
        } catch { }
    }
    $seen = @{}
    foreach ($di in $cands) {
        if ($clock.ElapsedMilliseconds -ge $BudgetMs) { break }
        try {
            $dir = $di.FullName.TrimEnd('\', '/')
            $key = $dir.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            if (-not ($di.Name -like '*_live' -or $di.Name -like '* - Live')) { continue }
            if (-not $di.Exists -or (Test-PlaceholderDir $di) -or $declined.ContainsKey($key)) { continue }
            $statusFile = New-Object IO.FileInfo([IO.Path]::Combine($dir, 'status.json'))
            if (-not $statusFile.Exists -or (Test-PlaceholderDir $statusFile)) { continue }
            $st = Read-SessionStatus $dir
            if ($null -eq $st) { continue }
            $finished = ($st.finished -eq $true)
            if ($finished -and -not [string]::IsNullOrEmpty([string]$st.finalTranscript)) { continue }
            if (-not $finished) {
                $upd = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParse([string]$st.updated, $inv, [Globalization.DateTimeStyles]::None, [ref]$upd) -and
                    [Math]::Abs(([DateTimeOffset]::Now - $upd).TotalSeconds) -lt 30) { continue }
            }
            $wav = Get-SessionMasterWav $dir
            if (-not $wav) { continue }
            [pscustomobject]@{ Dir = $dir; Name = (Get-SessionDisplayName $dir); MasterWav = [string]$wav }
        } catch { }
    }
}

# The New-FinalPassJob arguments (splatted, ruling 6) for a session that is not in memory, read
# from its files. The model, the selected language and the vocabulary are the ones set now.
function Get-RecoveredJobArgs {
    param([string]$Dir)
    $d = ([string]$Dir).TrimEnd('\', '/')
    $st = Read-SessionStatus $d
    $wav = Get-SessionMasterWav $d
    $start = [datetime]::MinValue
    try { $start = [DateTimeOffset]::Parse([string]$st.sessionStart, [Globalization.CultureInfo]::InvariantCulture).LocalDateTime }
    catch { try { if ($wav) { $start = [IO.File]::GetCreationTime($wav) } } catch { } }
    $label = if ($null -ne $st) { [string]$st.language } else { '' }
    $locked = ''
    if ($null -ne $st -and $st.languageLocked -eq $true) {
        $m = [regex]::Match($label, '\(([^()]*)\)[^()]*$')
        if ($m.Success) { $locked = $m.Groups[1].Value.Trim() }
    }
    $model = Get-SelectedModel $cmbFinalModel
    return @{
        Store = $null; SessionDir = $d; MasterWav = [string]$wav; Model = $model
        Language = (Get-FinalPassLanguage -Model $model -Locked $locked -Selected (Get-LangCode $cmbLang))
        LiveLabel = $label; Vocabulary = [string]$txtLiveKeywords.Text; Duration = (Get-SessionWavDuration $wav)
        StartLocal = $start; Note = ''; CloudSeconds = 0
    }
}

# Old path -> new path for a pending save's set: the journal's items while it exists (read before
# Recover deletes it), else the Save here names (<folder>\<name>.wav, ' - Transcript.txt',
# ' - Live') from the journal's file name: the move ended but pending-save.json was not rewritten.
function Get-RecoveryMap {
    param($Pending)
    $map = @{}
    $journal = [string]$Pending.journal
    if (-not $journal) { return $map }
    try {
        if ([IO.File]::Exists($journal)) {
            $j = [IO.File]::ReadAllText($journal, [Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($it in @($j.items)) { if ($null -ne $it -and $it.src) { $map[[string]$it.src] = [string]$it.dst } }
            if ($map.Count -gt 0) { return $map }
        }
    } catch { }
    $name = [IO.Path]::GetFileName($journal)
    if (-not $name.EndsWith('.move.json', [StringComparison]::OrdinalIgnoreCase)) { return $map }
    $base = [IO.Path]::Combine([IO.Path]::GetDirectoryName($journal), $name.Substring(0, $name.Length - 10))
    $wav = [string]$Pending.masterWav
    $txt = [string]$Pending.finalTranscript
    if ($wav) {
        $map[$wav] = $base + '.wav'
        if (-not $txt) { $txt = [IO.Path]::Combine([IO.Path]::GetDirectoryName($wav), [IO.Path]::GetFileNameWithoutExtension($wav) + '_Transcript.txt') }
    }
    if ($txt) { $map[$txt] = $base + ' - Transcript.txt' }
    if ($Pending.sessionDir) { $map[([string]$Pending.sessionDir).TrimEnd('\', '/')] = $base + ' - Live' }
    return $map
}

# Startup, in order: 1. each pending save with a move journal is recovered (SessionMove.Recover);
# when its files now sit in the target, the app follows them (Complete-SessionMove). 2. Every other
# pending save waits again, with no job (its final pass is over). 3. Unfinished sessions are
# offered on the banner. Returns notes for the feed.
function Invoke-StartupRecovery {
    $notes = New-Object System.Collections.ArrayList
    $dirs = New-Object System.Collections.ArrayList
    $kept = @{}
    $pending = @(Read-PendingSaves)
    $exportSettings = $false
    foreach ($p in $pending) {
        if ($null -eq $p) { continue }
        try {
            $wav = [string]$p.masterWav
            $dir = ([string]$p.sessionDir).TrimEnd('\', '/')
            $start = [datetime]::MinValue
            try { $start = [DateTimeOffset]::Parse([string](Read-SessionStatus $dir).sessionStart, [Globalization.CultureInfo]::InvariantCulture).LocalDateTime } catch { }
            $session = New-DoneSession -SessionDir $dir -MasterWav $wav -StartLocal $start -Duration (Get-SessionWavDuration $wav)
            if ($p.finalTranscript) { $session.FinalTranscript = [string]$p.finalTranscript }
            $entry = New-DoneEntry -Session $session
            if ($p.name) { $entry.Name = [string]$p.name }
            if ($p.folder) { $entry.Folder = [string]$p.folder }
            if ($p.journal) {
                $map = Get-RecoveryMap $p
                $err = $null
                $ok = $false
                try { $ok = [AudioEngine.SessionMove]::Recover([string]$p.journal, [ref]$err) } catch { $ok = $false; $err = $_.Exception.Message }
                if (-not $ok) {
                    # Neither finished nor rolled back: the journal stays, the next start tries again.
                    $entry.Journal = [string]$p.journal
                    $entry.State = 'error'
                    $entry.Message = Get-DoneErrorText 'kept' '' ([string]$entry.Folder) ([string]$err)
                    if ($dir) { $kept[$dir.ToLowerInvariant()] = $true }
                    [void]$notes.Add([string]$entry.Message)
                    continue
                }
                $key = if ($wav -and $map.ContainsKey($wav)) { $wav } else { $dir }
                $moved = $false
                if ($key -and $map.ContainsKey($key)) {
                    $dst = [string]$map[$key]
                    $there = [IO.File]::Exists($dst) -or [IO.Directory]::Exists($dst)
                    $gone = -not ([IO.File]::Exists($key) -or [IO.Directory]::Exists($key))
                    $moved = $there -and ($gone -or $err -eq 'leftover')
                }
                if ($moved) {
                    try { Complete-SessionMove -Entry $entry -Map $map } catch { }
                    $entry.State = 'saved'
                    $entry.Message = if ($err -eq 'leftover') { Get-DoneErrorText 'leftover' $key ([string]$entry.Folder) } else { '' }
                    $script:Settings.LastSaveFolder = [string]$entry.Folder
                    $exportSettings = $true
                    [void]$notes.Add('Finished the interrupted save of ' + $entry.Name + ' to ' + $entry.Folder + '.')
                    [void]$dirs.Add([string]$entry.Session.SessionDir)
                    continue
                }
            }
            $entry.State = 'waiting'
            [void]$notes.Add('Will resume saving ' + $entry.Name + ' to ' + $entry.Folder + '.')
            [void]$dirs.Add($dir)
        } catch { }
    }
    if ($pending.Count -gt 0) { Write-PendingSaves }
    if ($exportSettings) { Export-AppSettings }
    if (@($script:doneEntries).Count -gt 0) {
        $script:doneSig = ''
        try { Update-DoneList } catch { }
        if ($null -ne $finalPassTimer) { $finalPassTimer.Start() }
    }
    # 3. The offer. The pointer's session is a candidate wherever it is.
    try {
        $ptr = Read-SharedText ([string]$script:LivePointerPath)
        if ($ptr) { $pd = [string](($ptr | ConvertFrom-Json).sessionDir); if ($pd) { [void]$dirs.Add($pd) } }
    } catch { }
    $folders = @(@([string]$script:Settings['SaveFolder'], [string]$script:Settings['LastSaveFolder']) | Where-Object { $_ } | Select-Object -Unique)
    $offers = New-Object System.Collections.ArrayList
    foreach ($o in @(Find-UnfinishedSessions -Folders $folders -SessionDirs @($dirs.ToArray()) -BudgetMs 2000)) {
        if ($null -eq $o -or $kept.ContainsKey(([string]$o.Dir).ToLowerInvariant())) { continue }
        $match = $null
        foreach ($e in @($script:doneEntries)) {
            if ($null -ne $e -and [string]::Equals(([string]$e.Session.SessionDir).TrimEnd('\', '/'), [string]$o.Dir, [StringComparison]::OrdinalIgnoreCase)) { $match = $e }
        }
        $o | Add-Member -NotePropertyName Entry -NotePropertyValue $match -Force
        [void]$offers.Add($o)
    }
    $script:recoveryOffers = @($offers.ToArray())
    Show-NextRecoveryOffer
    return [string[]]$notes.ToArray()
}

# The banner shows the next queued offer, or an offer is hidden when none is left. Never while a
# recording runs (Record start clears the queue), so an offer never covers a lag banner.
function Show-NextRecoveryOffer {
    $script:recoveryOffer = $null
    if ($script:recordingSessionActive -or $script:bannerMode -eq 'lag') { Clear-RecoveryOffers; return }
    $queue = @($script:recoveryOffers)
    if ($queue.Count -eq 0) {
        if ($script:bannerMode -eq 'offer') { Hide-Banner }
        return
    }
    $o = $queue[0]
    $script:recoveryOffers = @($queue | Select-Object -Skip 1)
    $script:recoveryOffer = $o
    Show-Banner -Mode 'offer' -Text (Get-RecoveryOfferText $o) -ButtonText 'Yes' -AltText 'No'
}

# The offer's buttons. No: that session is never offered again. Yes: its final pass is queued as a
# job on the session's files (no store in memory; FinishExisting ends it) with its own Finished
# entry, or on the entry its pending save already has, so that save waits for the job.
function Invoke-RecoveryOfferAnswer {
    param([ValidateSet('yes', 'no')][string]$Answer)
    $o = $script:recoveryOffer
    if ($script:bannerMode -ne 'offer' -or $null -eq $o) { return }
    if ($Answer -eq 'no') {
        # Where the files are now: a save that moves them later carries this (Move-RecoverySessionDir).
        $d = [string]$o.Dir
        if ($null -ne $o.Entry -and $o.Entry.Session.SessionDir) { $d = [string]$o.Entry.Session.SessionDir }
        Add-DeclinedFinal $d
        Show-NextRecoveryOffer
        return
    }
    $entry = $o.Entry
    $dir = [string]$o.Dir
    if ($null -ne $entry) {
        if ($entry.State -eq 'moving') { Show-Toast 'Still moving the files; try again later.'; return }
        $dir = [string]$entry.Session.SessionDir
    }
    $a = Get-RecoveredJobArgs -Dir $dir
    $job = New-FinalPassJob @a
    Add-FinalPassJob $job
    if ($null -ne $entry -and $null -eq $entry.Job) { $entry.Job = $job }
    else {
        $session = New-DoneSession -SessionDir $dir -MasterWav ([string]$a.MasterWav) -StartLocal $a.StartLocal -Duration ([string]$a.Duration)
        $entry = New-DoneEntry -Session $session -Job $job
    }
    $script:doneSig = ''
    Update-DoneList
    Show-DoneEntry -Entry $entry
    Show-NextRecoveryOffer
}

# Panel and chip handlers (UI-thread Click events).
$btnDoneList.Add_Click({ try { $mnuDoneList.Show($btnDoneList, 0, $btnDoneList.Height) } catch { } })
$btnDoneSave.Add_Click({ try { if ($null -ne $script:doneShown) { Request-DoneSave $script:doneShown; Step-DoneSaves } } catch { } })
$btnDoneOpen.Add_Click({ try { Invoke-DoneOpen } catch { } })
$btnDoneNew.Add_Click({ try { Invoke-DoneNew } catch { } })
# Typing a name re-targets a save that waits for its final pass (pending-save.json included).
$txtDoneName.Add_TextChanged({ try { Sync-DoneEntryFields } catch { } })
$btnDoneBrowse.Add_Click({
    try {
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        try {
            $dlg.Description = 'Where should the meeting be saved?'
            if ($txtDoneFolder.Text -and [IO.Directory]::Exists($txtDoneFolder.Text)) { $dlg.SelectedPath = $txtDoneFolder.Text }
            if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { $txtDoneFolder.Text = $dlg.SelectedPath; Sync-DoneEntryFields }
        } finally { $dlg.Dispose() }
    } catch { }
})

# ==============================================================================
#  RECORD BUTTON
# ==============================================================================
$btnRecord.Add_Click({
    # A pump elsewhere can dispatch this click again while the stop sequence is
    # still running; re-entering it would start a second final pass.
    if ($script:uiBusy) { return }
    if (-not $script:recordingSessionActive) {
        # ---------------- start ----------------
        if (-not $chkSys.Checked -and -not $chkMic.Checked) {
            [void][System.Windows.Forms.MessageBox]::Show('Select at least one audio source.', 'Nothing to Record',
                'OK', 'Warning'); return
        }
        $dest = $txtLiveDest.Text.Trim()
        if (-not (Test-Path -LiteralPath $dest)) {
            [void][System.Windows.Forms.MessageBox]::Show("The destination folder was not found:`n$dest", 'Folder Missing',
                'OK', 'Error'); return
        }
        if ($script:ModelCatalog.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show("No Whisper models (ggml-*.bin) were found in:`n$WhisperDir",
                'No Models', 'OK', 'Error'); return
        }
        # Spec 5.3: while Cloud is selected, every Record asks first (Cancel or a missing key: no recording).
        $engine = Resolve-RecordEngine
        if ($null -eq $engine) { return }
        # Live v2 5.1.1: asked once when the realtime model is bigger than Small; local engine only.
        if ($engine -eq 'local') { Invoke-SmallSuggestion }

        [AudioEngine.CoreAudio]::StopMonitor()
        $script:monitorDev = $null

        $stamp = (Get-Date).ToString('yyyyMMdd_HHmmss_fff') + '_' + [Guid]::NewGuid().ToString('N').Substring(0,8)
        $script:masterWav = Join-Path $dest "Recording_$stamp.wav"
        $script:chunkWav  = Join-Path $script:tempDir ('ats_chunk_' + $PID + '.wav')

        $sysId = if ($chkSys.Checked -and $cmbOutputDev.SelectedItem) { $cmbOutputDev.SelectedItem.Id } else { '' }
        $micId = if ($chkMic.Checked -and $cmbInputDev.SelectedItem)  { $cmbInputDev.SelectedItem.Id }  else { '' }

        # Spec 5.7: an earlier meeting's final pass is frozen until this recording's
        # Stop has drained; every error return below lets it go on again.
        Suspend-FinalPassJobs
        # Spec 5.2: the Live engine section is read-only from here; every error return below
        # goes through Exit-RecordStop, which unlocks it again.
        Set-EngineSectionLocked $true
        try {
            [AudioEngine.CoreAudio]::StartRecording($sysId, $micId, [bool]$chkSys.Checked, [bool]$chkMic.Checked,
                                                    1.0, 1.0, $script:masterWav)
        } catch {
            Exit-RecordStop
            [void][System.Windows.Forms.MessageBox]::Show("The recording could not start:`n$($_.Exception.Message)",
                'Recording Failed', 'OK', 'Error'); return
        }

        Start-Sleep -Milliseconds 350   # let the engine report device errors
        $err = [AudioEngine.CoreAudio]::RecordError
        if ($err) {
            Add-Line $txtLiveFeed "[Warning] $err"
            if (-not [AudioEngine.CoreAudio]::IsRecording -or -not [AudioEngine.CoreAudio]::StreamInfo) {
                Exit-RecordStop
                [AudioEngine.CoreAudio]::StopRecording()
                [void][System.Windows.Forms.MessageBox]::Show("Could not open any audio device.`n`n$err",
                    'Recording Failed', 'OK', 'Error')
                Sync-MicMonitor
                return
            }
        }
        Set-FitText $lblStreamInfo ([string][AudioEngine.CoreAudio]::StreamInfo) $tipControlBar
        $script:recordingSessionActive = $true
        $script:recordErrorShown = $false
        $script:cancelRequested = $false

        $script:liveStart = [DateTime]::Now
        $script:chunkBusy = $false
        $script:chunkRunner = $null
        $script:lastChunkStart = [DateTime]::MinValue
        $liveTimer.Start()

        $btnRecord.Text = 'Stop'
        $btnRecord.Kind = 'Success'
        $btnRecord.Invalidate()
        $chkSys.Enabled = $false; $chkMic.Enabled = $false
        $cmbOutputDev.Enabled = $false; $cmbInputDev.Enabled = $false; $btnRefreshDev.Enabled = $false
        $btnTabFile.Enabled = $false
        try { Hide-DonePanel } catch { }   # the chip still reaches every finished meeting
        $txtLiveFeed.Clear()
        Reset-LiveFeed
        Reset-LagWarning
        Add-Line $txtLiveFeed ('Session Started {0}' -f (Get-Date -Format 'dddd, MMMM d yyyy  h:mm tt'))
        if ($script:recordKeyNote) { Add-Line $txtLiveFeed ('[Warning] ' + $script:recordKeyNote) }
        $script:recordKeyNote = ''
        Add-Line $txtLiveFeed ('Audio: ' + [AudioEngine.CoreAudio]::StreamInfo)
        Add-Line $txtLiveFeed ('-' * 70)

        # Capture is running; the session folder, live store and whisper-server
        # start now. Capture never waits for the model: the backlog is
        # transcribed once the server is ready.
        $serverEngine = $false
        try {
            $serverEngine = Start-LiveEngine -Engine $engine -Model (Get-SelectedModel $cmbLiveModel) -Language (Get-LangCode $cmbLang) `
                                             -Vocabulary $txtLiveKeywords.Text -SessionDir (Join-Path $dest "Recording_${stamp}_live")
        } catch {
            try { Switch-LiveFallback ('Live engine error: ' + $_.Exception.Message) } catch { }
        }
        $feedTimer.Start()
        $snapNote = Resolve-SnapTargetForRecording
        if ($snapNote -and ($chkSnap.Checked -or $chkScreenRec.Checked)) { Add-Line $txtLiveFeed $snapNote }
        Start-Snapshots
        try {
            Start-ScreenRecording -Target (Get-SnapEntry) -Dest $dest -Stamp $stamp -Wav $script:masterWav -AudioStartUtc ([AudioEngine.CoreAudio]::RecordingStartUtc)
        } catch { Add-Line $txtLiveFeed ('[Warning] Screen Recording: ' + $_.Exception.Message) }
        $chkScreenRec.Enabled = $false
        Update-LiveFeed -Force
        if ($serverEngine -and $script:liveEngineState -eq 'loading') { Set-Pill $pillLive 'Loading' 'busy' }
        else { Set-Pill $pillLive 'Recording' 'rec' }
        return
    }

    # ---------------- stop ----------------
    $script:finalizing = $true
    $script:cancelRequested = $false
    try {
    $btnRecord.Enabled = $false
    $liveTimer.Stop(); $liveEngineTimer.Stop(); Stop-Snapshots
    # 'q' to the screen recorder now; its 5 s grace and the mux run on $screenTimer
    # while the live drain and the final pass pump the UI.
    try { Request-ScreenStop } catch { }
    Set-Pill $pillLive 'Finalizing' 'busy'
    Add-Line $txtLiveFeed ('-' * 70)
    Add-Line $txtLiveFeed 'Stopping Capture and Writing Master Audio'
    try { [AudioEngine.CoreAudio]::StopRecording(); $script:recordingSessionActive = $false }
    catch { Add-Line $txtLiveFeed "[Error] $($_.Exception.Message)"; $btnRecord.Enabled = $true; return }
    try { Stop-LagWarning } catch { }
    try { Update-LiveFeed -Force } catch { }   # status.json: recording false (MCP and Copy for AI say so)
    [System.Windows.Forms.Application]::DoEvents()

    # Spec 5.3: capture is stopped, so the master WAV is complete. The live
    # engine commits the open utterance, drains its queue with the still-running
    # server for up to 10 s, and then the server is killed.
    $liveDrained = $true
    # Keep the transcriber: Stop-LiveEngine clears $script:liveTranscriber, and commits
    # drained at Stop can still lock the language, so it is read after the drain.
    $finalLocked = $script:liveLockedLanguage
    $liveT = $script:liveTranscriber
    try { $liveDrained = [bool](Stop-LiveEngine -DrainMs 10000) }
    catch { $liveDrained = $false; Add-Line $txtLiveFeed "[Warning] Live Engine: $($_.Exception.Message)" }
    if ($null -ne $liveT) { try { $l = $liveT.LockedLanguage; if ($l) { $finalLocked = [string]$l } } catch { } }
    $liveLabel = ''
    if ($null -ne $script:liveStore) { try { $liveLabel = [string]$script:liveStore.Info.LanguageLabel } catch { } }
    if ($null -ne $liveT) { try { $liveLabel = [string]$liveT.LanguageLabel } catch { } }
    try { Update-LiveFeed -Force } catch { }

    # Retire any in-flight realtime chunk (fallback engine). The live timer is
    # already stopped, so nothing else will collect it; give it a moment, then
    # take the result or kill it so it cannot compete with the final pass for CPU.
    if ($script:chunkBusy -and $null -ne $script:chunkRunner) {
        try { $null = Wait-ForProcess -Runner $script:chunkRunner -TimeoutSeconds 3 } catch { Add-Line $txtLiveFeed "[Warning] $($_.Exception.Message)" }
        try {
            $txt = $script:chunkBase + '.txt'
            if (Test-Path -LiteralPath $txt) {
                $line = (Get-Content -LiteralPath $txt -Raw -Encoding UTF8).Trim()
                $line = ($line -replace '\[BLANK_AUDIO\]', '' -replace '\s+', ' ').Trim()
                if ($line.Length -gt 1) { Add-LiveChunkLine $line $script:chunkLang }
                Remove-Item -LiteralPath $txt -Force -ErrorAction SilentlyContinue
            }
        } catch { }
        try { $script:chunkRunner.Dispose() } catch { }
    }
    $script:chunkRunner = $null
    $script:chunkBusy = $false
    Clear-FinishedChildren

    # Whatever the drain did not reach is covered by the final pass. The note is only
    # shown here: the store stays unfinished (status.json finished=false, heartbeat on)
    # until the job ends, and the job writes the note into transcript.md then.
    $note = ''
    if ($null -ne $script:liveStore -and -not $liveDrained) {
        try {
            $note = Get-LiveEndNote $script:liveStore
            Add-Line $txtLiveFeed $note
        } catch { }
    }

    try { [AudioEngine.CoreAudio]::StopRecording() } catch { }

    # Spec 5.5: the session record for the Finished entry, read before the job takes its copies.
    $startLocal = $script:liveStart
    if ($null -ne $script:liveStore) { try { $startLocal = $script:liveStore.Info.StartLocal } catch { } }
    $doneSession = $null
    try {
        $doneSession = New-DoneSession -SessionDir $script:liveSessionDir -MasterWav $script:masterWav -StartLocal $startLocal `
                                       -Duration $lblDuration.Text -Store $script:liveStore -LatestSnapshot $script:liveLatestSnapshot `
                                       -CloudSeconds $script:cloudStreamedSeconds
    } catch { }
    $doneJob = $null

    # Spec 5.7: the final pass is a background job with its own copy of what it needs, read
    # now; $finalPassTimer runs it, so Record is usable once this returns. A close asked for
    # during the drain (FormClosing deferred it) does not cancel this meeting: the job is
    # queued as usual, and the close in the finally below asks before ending it.
    $job = $null
    try {
        $finalModel = Get-SelectedModel $cmbFinalModel
        $job = New-FinalPassJob -Store $script:liveStore -MasterWav $script:masterWav -SessionDir $script:liveSessionDir -Model $finalModel `
                                -Language (Get-FinalPassLanguage -Model $finalModel -Locked $finalLocked -Selected (Get-LangCode $cmbLang)) `
                                -LiveLabel $liveLabel -Vocabulary $txtLiveKeywords.Text -Duration $lblDuration.Text -StartLocal $startLocal -Note $note `
                                -CloudSeconds $script:cloudStreamedSeconds
        Add-FinalPassJob $job
        $doneJob = $job
        try { Update-LiveFeed -Force } catch { }
        $feedTimer.Stop()
    } catch {
        $jobError = $_.Exception.Message
        Write-AppLog ('Stop: the final pass could not be queued for ' + [string]$script:masterWav + ': ' + $jobError)
        if ($null -ne $job -and $null -ne $script:finalJobs -and $script:finalJobs.Contains($job)) {
            # Queued before the failure: it runs; only say what went wrong.
            $doneJob = $job
            try { $feedTimer.Stop() } catch { }
            try { Add-Line $txtLiveFeed ('[Warning] ' + $jobError) } catch { }
        } else {
            Complete-JoblessStop -Note $note -Message ('The final transcript could not be started: ' + $jobError)
        }
    }

    # Every stopped session gets an entry, a cancelled one included; the panel shows it.
    if ($null -ne $doneSession) {
        try {
            $doneEntry = New-DoneEntry -Session $doneSession -Job $doneJob
            Update-DoneList
            Show-DoneEntry -Entry $doneEntry
            if ($null -ne $finalPassTimer) { $finalPassTimer.Start() }
        } catch { }
    }

    Remove-Item -LiteralPath $script:chunkWav -Force -ErrorAction SilentlyContinue
    } catch {
        # Anything else that threw: the finally still gives Record back; the owner and app.log hear why.
        $stopError = $_.Exception.Message
        Write-AppLog ('Stop failed: ' + $stopError)
        Add-Line $txtLiveFeed ('[Error] Stop: ' + $stopError)
        try { Show-Toast 'Stop did not finish cleanly; see the transcript area.' } catch { }
    } finally {
        Restore-RecordControls   # Record, the devices and the File tab, on every path (not while still recording)
        Exit-RecordStop   # after the drain and the queued job; also when anything above threw
        $script:finalizing=$false
        # A close asked for during this Stop runs now, as a normal close: it asks before ending
        # the final passes (this meeting's included) and leaves no cancel behind on Keep open.
        if ($script:closeAfterCancel) { $script:closeAfterCancel = $false; $script:cancelRequested = $false; $form.Close() }
    }
})

# ==============================================================================
#  FILE TRANSCRIPTION
# ==============================================================================
$btnStart.Add_Click({
    if ($script:fileBusy -or $script:uiBusy) { return }
    $inputFile = $txtInput.Text.Trim()
    $outDir    = $txtOutput.Text.Trim()
    $model     = Get-SelectedModel $cmbModel

    if (-not (Test-Path -LiteralPath $inputFile)) { Add-Line $txtStatus '[Error] Input file not found.'; return }
    if (-not (Test-Path -LiteralPath $outDir))    { Add-Line $txtStatus '[Error] Destination folder not found.'; return }
    if ($null -eq $model)                          { Add-Line $txtStatus '[Error] No model selected.'; return }
    if (-not (Test-Path -LiteralPath $WhisperExe)) { Add-Line $txtStatus "[Error] whisper-cli.exe was not found: $WhisperExe"; return }

    $script:fileBusy = $true
    $script:cancelRequested = $false
    # A queued final pass waits for this run (Task 10 also suspends one that is running).
    Suspend-FinalPassJobs
    $btnStart.Enabled = $false; $btnCancel.Enabled = $true; $btnTabLive.Enabled = $false
    $txtStatus.Clear()
    Set-Pill $pillFile 'Preparing' 'busy'
    $progressBar.Indeterminate = $true
    $lblProgress.Text = 'Extracting Audio, Please Wait!'

    $info = Get-Item -LiteralPath $inputFile
    $tempWav = Join-Path $script:tempDir ('ats_file_' + $PID + '.wav')
    $outputJob = $null
    $done = $false

    try {
        $outputJob = New-OutputJob -Directory $outDir -BaseName $info.BaseName
        $outBase = $outputJob.OutBase
        Add-Line $txtStatus "Source: $($info.Name) ($([Math]::Round($info.Length/1MB,1)) MB)"
        Add-Line $txtStatus "Model: $(Get-ModelStatusText $model)"
        Add-Line $txtStatus ''
        Add-Line $txtStatus '1. Extracting and Conditioning Audio, Please Wait!'
        [System.Windows.Forms.Application]::DoEvents()

        $conv = Convert-ForWhisper -InputPath $inputFile -OutputPath $tempWav -StatusBox $txtStatus
        if ($script:cancelRequested) { throw 'Cancelled by user.' }
        if (-not $conv.Ok -or -not (Test-Path -LiteralPath $tempWav)) {
            Add-Line $txtStatus '[Error] Could not extract audio.'
            if (-not $script:FfmpegPath) {
                Add-Line $txtStatus '   FFmpeg was not found. Install it with:  winget install Gyan.FFmpeg'
            } elseif ($conv.Log) {
                $tail = ($conv.Log -split "`n" | Select-Object -Last 6) -join "`r`n"
                Add-Line $txtStatus "   FFmpeg Said:`r`n$tail"
            }
            throw 'audio extraction failed'
        }
        $total = [Math]::Max(1, $conv.DurationSeconds)
        Add-Line $txtStatus "   Duration $([TimeSpan]::FromSeconds($total).ToString('hh\:mm\:ss'))"
        Add-Line $txtStatus ''
        Add-Line $txtStatus '2. Transcribing, Please Wait!'

        $progressBar.Indeterminate = $false
        $progressBar.Value = 0; $progressBar.Invalidate()
        Set-Pill $pillFile 'Transcribing' 'busy'

        $lang = Resolve-Language -Model $model -Requested (Get-LangCode $cmbFileLang)
        $args = Build-WhisperArgs -ModelPath $model.Path -AudioPath $tempWav -OutBase $outBase `
                                  -Lang $lang -Prompt $txtContext.Text -Threads $script:Threads -ShowProgress

        $runner = Start-Child -FilePath $WhisperExe -Arguments $args -Redirect
        $completed = Wait-ForProcess -Runner $runner -Cancellable -OnOutput {
            param($o, $e)
            # -pp writes "progress = NN%" to stderr; segment lines go to stdout.
            if ($e) {
                $m = [regex]::Matches($e, 'progress\s*=\s*(\d+)')
                if ($m.Count -gt 0) {
                    $pct = [int]$m[$m.Count - 1].Groups[1].Value
                    $progressBar.Value = $pct / 100.0
                    $progressBar.Invalidate()
                    $lblProgress.Text = "$pct%"
                }
            }
            if ($o) {
                $m = [regex]::Matches($o, '\[(\d{2}):(\d{2}):(\d{2})\.\d{3}\s+--')
                if ($m.Count -gt 0) {
                    $g = $m[$m.Count - 1].Groups
                    $secs = ([int]$g[1].Value * 3600) + ([int]$g[2].Value * 60) + [int]$g[3].Value
                    if ($progressBar.Value -lt 0.01) {
                        $lblProgress.Text = "$([TimeSpan]::FromSeconds($secs).ToString('hh\:mm\:ss')) Processed"
                    }
                }
            }
        }
        if (-not $completed) { throw 'Cancelled by user.' }

        $progressBar.Value = 1.0; $progressBar.Invalidate()
        $lblProgress.Text = '100%'
        Add-Line $txtStatus ''
        Add-Line $txtStatus '3. Formatting Transcript, Please Wait!'

        $jsonPath = $outBase + '.json'
        if (-not (Test-Path -LiteralPath $jsonPath)) { Add-Line $txtStatus '[Error] Whisper produced no JSON output.'; throw 'no json' }

        $vocab = @()
        if (-not [string]::IsNullOrWhiteSpace($txtContext.Text)) {
            $vocab = @($txtContext.Text -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        $header = @(
            ('=' * 78), 'TRANSCRIPT', ('=' * 78),
            "Source     : $($info.Name)",
            "Transcribed: $(Get-Date -Format 'MMMM d, yyyy  h:mm tt')",
            "Duration   : $([TimeSpan]::FromSeconds($total).ToString('hh\:mm\:ss'))",
            "Model      : $($model.Display)",
            "Language   : $lang"
        )
        $res = Format-Transcript -JsonPath $jsonPath -Vocabulary $vocab -Header $header
        $txtPath = $outBase + '_Transcript.txt'
        Save-Transcript -Result $res -Path $txtPath

        Add-Line $txtStatus ''
        Add-Line $txtStatus "Done: $($res.Lines.Count) Segments, Average Confidence $($res.AvgConfidence)"
        if ($res.Corrected -gt 0)  { Add-Line $txtStatus "   $($res.Corrected) Vocabulary Correction(s) Applied" }
        if ($res.LowConfidence -gt 0) { Add-Line $txtStatus "   $($res.LowConfidence) Uncertain Token(s) Marked [?]" }
        Add-Line $txtStatus ''
        Add-Line $txtStatus "Transcript Saved: $txtPath"
        $done = $true
    } catch {
        if ($script:cancelRequested) { Add-Line $txtStatus 'Cancelled' }
        elseif ("$($_.Exception.Message)" -notin @('audio extraction failed', 'no json')) {
            Add-Line $txtStatus "[Error] $($_.Exception.Message)"
        }
    } finally {
        try { Resume-FinalPassJobs } catch { }
        Close-OutputJob $outputJob
        Clear-FinishedChildren
        Remove-Item -LiteralPath $tempWav -Force -ErrorAction SilentlyContinue
        $progressBar.Indeterminate = $false
        if (-not $done) { $progressBar.Value = 0; $progressBar.Invalidate(); $lblProgress.Text = '' }
        Set-Pill $pillFile $(if ($done) { 'Complete' } elseif ($script:cancelRequested) { 'Cancelled' } else { 'Failed' }) `
                 $(if ($done) { 'ok' } else { 'idle' })
        $btnStart.Enabled = $true; $btnCancel.Enabled = $false; $btnTabLive.Enabled = $true
        $script:fileBusy = $false
        $script:cancelRequested = $false
        if ($script:closeAfterCancel) { $script:closeAfterCancel = $false; $form.Close() }
    }
})

$btnCancel.Add_Click({
    if ($script:fileBusy) { $script:cancelRequested = $true; Set-Pill $pillFile 'Cancelling' 'busy' }
})

# ==============================================================================
#  BROWSE / DRAG AND DROP
# ==============================================================================
$btnLiveBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Where should recordings and transcripts be saved?'
    if (Test-Path -LiteralPath $txtLiveDest.Text) { $dlg.SelectedPath = $txtLiveDest.Text }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtLiveDest.Text = $dlg.SelectedPath }
    $dlg.Dispose()
})

$btnInput.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Media Files|*.mp4;*.mkv;*.avi;*.mov;*.webm;*.mp3;*.wav;*.m4a;*.flac;*.ogg;*.aac;*.wma|All Files|*.*'
    $dlg.Title = 'Select an Audio or Video File'
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtInput.Text = $dlg.FileName
        if ([string]::IsNullOrWhiteSpace($txtOutput.Text)) {
            $txtOutput.Text = [System.IO.Path]::GetDirectoryName($dlg.FileName)
        }
    }
    $dlg.Dispose()
})

$btnOutput.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Select Destination Folder'
    if (Test-Path -LiteralPath $txtOutput.Text) { $dlg.SelectedPath = $txtOutput.Text }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtOutput.Text = $dlg.SelectedPath }
    $dlg.Dispose()
})

$form.AllowDrop = $true
$form.Add_DragEnter({
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = 'Copy' }
})
$form.Add_DragDrop({
    param($s, $e)
    try {
        $files = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
        if ($files -and $files.Count -gt 0) {
            Show-Tab 'file'
            $txtInput.Text = $files[0]
            if ([string]::IsNullOrWhiteSpace($txtOutput.Text)) {
                $txtOutput.Text = [System.IO.Path]::GetDirectoryName($files[0])
            }
        }
    } catch { }
})

$btnRefreshDev.Add_Click({ Update-DeviceLists; Sync-MicMonitor })
$chkMic.Add_CheckedChanged({ Sync-MicMonitor; Update-SourceSummary })
$chkSys.Add_CheckedChanged({ Update-SourceSummary })
$cmbInputDev.Add_SelectedIndexChanged({ Sync-MicMonitor })
$cmbLang.Add_SelectedIndexChanged({ Sync-LanguageCombos -From $cmbLang; if ($script:recordingSessionActive) { Update-LiveLanguage } })
$cmbDefaultLang.Add_SelectedIndexChanged({ Sync-LanguageCombos -From $cmbDefaultLang })
$cmbLiveThreads.Add_SelectedIndexChanged({ Set-LiveThreadsSetting })
$rdoEngineLocal.Add_CheckedChanged({ if ($rdoEngineLocal.Checked -and -not $script:engineRadioSyncing) { try { [void](Set-EngineChoice -Choice 'local') } catch { Sync-EngineRadios } } })
$rdoEngineCloud.Add_CheckedChanged({ if ($rdoEngineCloud.Checked -and -not $script:engineRadioSyncing) { try { [void](Set-EngineChoice -Choice 'cloud') } catch { Sync-EngineRadios } } })
$btnCloudKeyShow.Add_Click({ Switch-CloudKeyShown })
$btnCloudKeyTest.Add_Click({ try { Invoke-CloudKeyTest } catch { Stop-CloudKeyTest; $lblCloudKeyStatus.Text = 'The key test could not start.' } })
$btnCloudKeyDelete.Add_Click({ Remove-CloudKey })
$lnkCloudTerms.Add_LinkClicked({ try { Open-AppLink $script:SonioxTermsUrl } catch { } })
$cloudProbeTimer = New-Object System.Windows.Forms.Timer
$cloudProbeTimer.Interval = 200
$cloudProbeTimer.Add_Tick({ try { Step-CloudKeyTest } catch { $script:cloudProbe = $null; $cloudProbeTimer.Stop() } })
$btnSnapshot.Add_Click({ try { Invoke-SnapshotTick -Manual } catch { Show-Toast 'Could Not Capture the Snapshot' } })
$chkSnap.Add_CheckedChanged({
    if (-not $script:recordingSessionActive) { return }
    if ($chkSnap.Checked) { Start-Snapshots } else { $snapTimer.Stop(); $script:snapActive = $false; Clear-SnapJob }
})
$cmbSnapTarget.Add_DropDown({ try { Update-SnapTargets } catch { } })
$cmbSnapTarget.Add_SelectedIndexChanged({
    if ($script:snapRebuilding) { return }
    Save-SnapPick
    # A new target is saved at once, whatever the old thumb said.
    $script:snapThumb = $null; $script:snapFails = 0; $script:snapToastShown = $false
    if ($script:snapActive -and $script:recordingSessionActive) { try { Invoke-SnapshotTick } catch { } }
})

# ==============================================================================
#  ERROR HANDLING
# ==============================================================================
# A dialog raised from inside the exception handler can itself fault while it
# pumps messages, re-entering this handler. Without the latch that recursion
# runs until the stack overflows and the process dies with no diagnostics.
$script:inErrorDialog = $false
# The box's text: a long error is cut at a word (Ruling 28: no ellipsis) and points to app.log,
# where Show-AppError writes the whole error.
function Get-AppErrorText {
    param([string]$Message)
    $msg = if ($Message) { $Message } else { 'Unknown error' }
    $head = "Something went wrong, but the app is still running.`n`n"
    if ($msg.Length -le 900) { return $head + $msg }
    return $head + (Get-WordCut $msg 900) + "`n`nThe full error is in app.log."
}
function Show-AppError($ex) {
    if ($script:inErrorDialog) { return }
    $script:inErrorDialog = $true
    try {
        $msg = if ($ex) { "$ex" } else { '' }
        if ($msg.Length -gt 900) { try { Write-AppLog ('Unhandled error: ' + $msg) } catch { } }
        [void][System.Windows.Forms.MessageBox]::Show((Get-AppErrorText $msg), 'AI Transcriber Studio', 'OK', 'Warning')
    } catch { }
    finally { $script:inErrorDialog = $false }
}
[System.Windows.Forms.Application]::add_ThreadException({ param($s, $e) Show-AppError $e.Exception })

# ==============================================================================
#  LIFECYCLE
# ==============================================================================
$form.Add_Shown({
    try { [ScreenTools.ScreenCapture]::OwnHandle = $form.Handle } catch { }
    $script:snapSavedKey = [string]$script:Settings['SnapshotTarget']
    try { Update-SnapTargets $script:snapSavedKey } catch { }
    Update-ModelCombos
    Restore-LanguageSelection
    Update-DeviceLists
    Show-Tab 'live'
    $vuTimer.Start()
    Sync-MicMonitor
    Set-Pill $pillLive 'Idle' 'idle'
    Set-Pill $pillFile 'Ready' 'idle'
    Add-Line $txtLiveFeed 'Ready. Choose your sources and press Record.'
    Add-Line $txtStatus 'Ready. Select a media file, or drag one onto this window.'
    if ($script:ModelCatalog.Count -eq 0) {
        Add-Line $txtLiveFeed "[Warning] No ggml-*.bin models were found in this folder: $WhisperDir"
    }
    if (-not $script:FfmpegPath) {
        Add-Line $txtStatus '[Warning] FFmpeg was not found, so only WAV input will work. Install it with: winget install Gyan.FFmpeg'
    }
    # Spec 5.5/5.7: finish interrupted saves, re-queue pending ones, offer missing final transcripts
    # (on the banner; never a modal).
    try { foreach ($n in @(Invoke-StartupRecovery)) { if ($n) { Add-Line $txtLiveFeed $n } } } catch { }
})

$form.Add_FormClosing({
    param($s, $e)
    if ($script:fileBusy -or $script:uiBusy -or $script:finalizing) { $script:cancelRequested = $true; $script:closeAfterCancel = $true; $e.Cancel = $true; return }
    # Spec 5.7: unfinished final passes are asked about first; nothing stops until every prompt said yes.
    if (-not (Confirm-CloseWithJobs)) { $e.Cancel = $true; return }
    if ($script:recordingSessionActive -or [AudioEngine.CoreAudio]::IsRecording) {
        $r = [System.Windows.Forms.MessageBox]::Show(
            'A recording is still running. Stop it and close?', 'Recording in Progress', 'YesNo', 'Warning')
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { $e.Cancel = $true; return }
        try { [AudioEngine.CoreAudio]::StopRecording(); $script:recordingSessionActive = $false }
        catch { $e.Cancel = $true; Add-Line $txtLiveFeed ('[Warning] ' + $_.Exception.Message); return }
    }
    if ($script:fileBusy) { $script:cancelRequested = $true }
    try { $vuTimer.Stop(); $liveTimer.Stop(); $modelManagerTimer.Stop(); $liveEngineTimer.Stop(); $feedTimer.Stop(); $hotkeyTimer.Stop(); $finalPassTimer.Stop(); Stop-Snapshots; $snapJobTimer.Stop() } catch { }
    try { if ($null -ne $script:hotkeyWindow) { $script:hotkeyWindow.Dispose(); $script:hotkeyWindow = $null } } catch { }
    if ($null -ne $script:modelManagerProcess) { $script:modelManagerProcess.Dispose() }
    try { [AudioEngine.CoreAudio]::StopMonitor() } catch { }
    try { if ([AudioEngine.CoreAudio]::IsRecording) { [AudioEngine.CoreAudio]::StopRecording() } } catch { }
    try { [AudioEngine.CoreAudio]::ClearMeterCache() } catch { }

    # Never leave whisper-server.exe running after the app closes. No drain: the
    # user chose to close, and the master WAV already holds the whole recording.
    try { $null = Stop-LiveEngine -DrainMs 0 } catch { }
    # Unfinished final passes end here: child killed (also a suspended one), store
    # finished with the close note. A job's store can be $script:liveStore, so this
    # runs first and the block below then finds it finished.
    try { Stop-FinalPassJobs -Closing } catch { }
    try {
        if ($null -ne $script:liveStore) {
            if (-not $script:liveStore.Info.Finished) { $script:liveStore.Finish($null, $null) }
            $script:liveStore.Dispose()
        }
    } catch { }

    # Screen recorder: 'q' and a short grace, then kill; the mkv stays (no mux at close).
    try { Stop-ScreenRecording -Closing } catch { }

    # Only this session's children. The old build killed every whisper-cli and
    # ffmpeg process on the machine, including other people's work.
    Stop-Children
    try { Get-ChildItem -LiteralPath $script:ownedTempDir -File -ErrorAction Stop | Remove-Item -Force -ErrorAction Stop; [IO.Directory]::Delete($script:ownedTempDir) } catch { }

    try {
        $script:Settings.OutputDevice = if ($cmbOutputDev.SelectedItem) { $cmbOutputDev.SelectedItem.Id } else { '' }
        $script:Settings.InputDevice  = if ($cmbInputDev.SelectedItem)  { $cmbInputDev.SelectedItem.Id }  else { '' }
        $script:Settings.UseSystem    = [bool]$chkSys.Checked
        $script:Settings.UseMic       = [bool]$chkMic.Checked
        $script:Settings.UseSnapshots = [bool]$chkSnap.Checked
        $script:Settings.RecordScreen = [bool]$chkScreenRec.Checked
        # The user's pick, not the current entry: a Main monitor fallback (window closed) must not replace it.
        if ($script:snapSavedKey) { $script:Settings.SnapshotTarget = [string]$script:snapSavedKey }
        else { $se = Get-SnapEntry; if ($null -ne $se) { $script:Settings.SnapshotTarget = [string]$se.Key } }
        $m = Get-SelectedModel $cmbLiveModel;  if ($m) { $script:Settings.LiveModel = $m.File }
        $m = Get-SelectedModel $cmbFinalModel; if ($m) { $script:Settings.FinalModel = $m.File }
        $m = Get-SelectedModel $cmbModel;      if ($m) { $script:Settings.FileModel = $m.File }
        $script:Settings.Language       = Get-LangCode $cmbLang
        $script:Settings.SaveFolder     = $txtLiveDest.Text
        $script:Settings.Vocabulary     = $txtLiveKeywords.Text
        $script:Settings.FileVocabulary = $txtContext.Text
        Export-AppSettings
    } catch { }
    Remove-Item -LiteralPath (Join-Path $script:tempDir ('ats_chunk_' + $PID + '.wav')) -Force -ErrorAction SilentlyContinue
})

$form.Add_Shown({ Update-AppLayout -ConstrainWindow })
$form.Add_Shown({
    try {
        $script:hotkeyWindow = New-Object ScreenTools.HotkeyWindow
        # MOD_ALT 1 | MOD_CONTROL 2, virtual key 'C'
        if (-not $script:hotkeyWindow.Register(1, 3, 0x43)) { Show-Toast 'Ctrl+Alt+C is already used by another app.' }
    } catch { }
    $hotkeyTimer.Start()
})
$form.ResumeLayout($true)
Update-AppLayout -ConstrainWindow
$form.Add_Resize({ Update-AppLayout })
[void]$form.ShowDialog()
$form.Dispose()
# The window is closed (settings and pending saves written): a new launch may open now.
Exit-SingleInstance $script:singleInstanceHeld
$script:singleInstanceHeld = $null
foreach ($paintFont in $script:PaintFontCache.Values) { $paintFont.Dispose() }
$script:PaintFontCache.Clear()
if ($null -ne $script:measureGraphics) { $script:measureGraphics.Dispose(); $script:measureBitmap.Dispose() }
