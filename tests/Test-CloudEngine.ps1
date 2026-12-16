$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$source=[IO.File]::ReadAllText((Join-Path $root 'resources\Transcriber-UI.ps1'))
$match=[regex]::Match($source,"Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
$fixture=Join-Path $root ('test-results\cloud-engine-'+[guid]::NewGuid().ToString('N'));[void][IO.Directory]::CreateDirectory($fixture)
# Each run deletes its folder at the end; only the loaded test DLL survives. Sweep those leftovers.
foreach($old in @(Get-ChildItem -LiteralPath (Join-Path $root 'test-results') -Directory -Filter 'cloud-engine-*' -ErrorAction SilentlyContinue)){
 if($old.FullName -ne $fixture -and @(Get-ChildItem -LiteralPath $old.FullName -Recurse -File -ErrorAction SilentlyContinue|Where-Object Extension -ne '.dll').Count -eq 0){Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue}
}
$pass=0;$fail=0
try{
# Compiled to a file (not in memory) so the test fakes below can reference it, like Test-LiveEngine.
$engineDll=Join-Path $fixture 'AudioEngine.CloudTest.dll'
Add-Type -TypeDefinition $match.Groups[1].Value -OutputAssembly $engineDll
Add-Type -Path $engineDll
function Check($name,[scriptblock]$body){try{&$body;$script:pass++;"PASS $name"}catch{$script:fail++;"FAIL $name : $($_.Exception.Message)"}}

# ---- fakes: audio source and an in-process Soniox stand-in (HttpListener + AcceptWebSocketAsync on 127.0.0.1) ----
# Every behaviour is a plain field set before Start; the fake runs on its own threads and never calls PowerShell.
$cloudFakes=@'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
namespace CloudFakes
{
    // A copy of LiveFakes.FakeAudio: serves a PCM array as if it were being recorded, at `speed` x realtime.
    public sealed class FakeAudio : AudioEngine.ILiveAudio
    {
        readonly short[] _pcm; readonly double _speed; readonly long _limit; readonly Stopwatch _sw = Stopwatch.StartNew();
        public FakeAudio(short[] pcm, double speed, long endAt) { _pcm = pcm; _speed = speed; _limit = (endAt < 0 || endAt > pcm.Length) ? pcm.Length : endAt; }
        public long Available { get { long a = (long)(_sw.Elapsed.TotalSeconds * 16000.0 * _speed); return a > _limit ? _limit : a; } }
        public bool Ended { get { return Available >= _limit; } }
        public int Read(long from, short[] dst, int count)
        {
            long av = Available;
            if (from < 0 || count <= 0 || from >= av) return 0;
            int n = (int)Math.Min(Math.Min((long)count, av - from), (long)dst.Length);
            Array.Copy(_pcm, from, dst, 0, n);
            return n;
        }
    }

    public static class Pcm
    {
        public static short[] Tone(double sec, double amp) { int n = (int)(sec * 16000); short[] b = new short[n]; for (int i = 0; i < n; i++) b[i] = (short)(amp * 32767 * Math.Sin(2 * Math.PI * 440 * i / 16000.0)); return b; }
        public static short[] Ramp(double sec, int mod) { int n = (int)(sec * 16000); short[] b = new short[n]; for (int i = 0; i < n; i++) b[i] = (short)(i % mod); return b; }
    }

    public sealed class FakeStep { public int Conn; public long AfterBytes; public string Json; public bool Sent; }

    public sealed class FakeSoniox : IDisposable
    {
        // ---- behaviour (set before Start) ----
        public long DropAfterBytes = -1;   // the first connection is aborted once it has received this many audio bytes (after its queued replies went out)
        public int RejectCode;             // > 0: every upgrade request is answered with this HTTP status instead of a WebSocket
        public int DelayMs;                // sleep before every message the fake sends
        public bool NeverFinish;           // the empty text frame never gets {"finished":true}
        public bool EchoAuthInError;       // each connection gets an error message quoting its Authorization header, then a close
        public bool RefuseAfterFirst;      // once the first connection ends, the listener closes (later connects fail)
        public readonly List<FakeStep> Script = new List<FakeStep>();

        // ---- observations ----
        public volatile string AuthHeader, StartJson, Path, Error;
        public volatile bool GotEmptyText, ClientClosed, Closed, ClosedAfterEmptyText;
        readonly object _lock = new object();
        readonly List<int> _frames = new List<int>();
        readonly List<int> _firstSamples = new List<int>();
        long _bytes;
        int _connections;
        public int ConnectionCount { get { return Interlocked.CompareExchange(ref _connections, 0, 0); } }
        public long BytesReceived { get { return Interlocked.Read(ref _bytes); } }
        public int[] FrameSizes() { lock (_lock) return _frames.ToArray(); }
        public int[] FirstSamples() { lock (_lock) return _firstSamples.ToArray(); }

        readonly HttpListener _l = new HttpListener();
        public readonly int Port;
        volatile bool _stop;

        public FakeSoniox()
        {
            TcpListener t = new TcpListener(IPAddress.Loopback, 0);
            t.Start(); Port = ((IPEndPoint)t.LocalEndpoint).Port; t.Stop();
            _l.Prefixes.Add("http://127.0.0.1:" + Port.ToString(CultureInfo.InvariantCulture) + "/");
        }

        public string Url { get { return "ws://127.0.0.1:" + Port.ToString(CultureInfo.InvariantCulture) + "/transcribe-websocket"; } }

        // afterBytes >= 0: sent once the connection has received that many audio bytes; -1: sent when the empty text frame arrives.
        public void Add(int conn, long afterBytes, string json) { FakeStep s = new FakeStep(); s.Conn = conn; s.AfterBytes = afterBytes; s.Json = json; lock (_lock) Script.Add(s); }

        public static string Token(string text, int startMs, int endMs, bool isFinal, string lang)
        {
            StringBuilder sb = new StringBuilder("{\"text\":");
            sb.Append(AudioEngine.JsonLite.Quote(text ?? ""));
            sb.Append(",\"start_ms\":").Append(startMs.ToString(CultureInfo.InvariantCulture));
            sb.Append(",\"end_ms\":").Append(endMs.ToString(CultureInfo.InvariantCulture));
            sb.Append(",\"confidence\":0.9,\"is_final\":").Append(isFinal ? "true" : "false");
            if (!string.IsNullOrEmpty(lang)) sb.Append(",\"language\":").Append(AudioEngine.JsonLite.Quote(lang));
            return sb.Append('}').ToString();
        }

        public static string Message(string[] tokens)
        {
            return "{\"tokens\":[" + string.Join(",", tokens ?? new string[0]) + "],\"final_audio_proc_ms\":0,\"total_audio_proc_ms\":0}";
        }

        public void Start()
        {
            _l.Start();
            Thread t = new Thread(AcceptLoop); t.IsBackground = true; t.Name = "FakeSoniox"; t.Start();
        }

        void AcceptLoop()
        {
            while (!_stop)
            {
                HttpListenerContext ctx;
                try { ctx = _l.GetContext(); } catch (Exception) { return; }
                try
                {
                    Interlocked.Increment(ref _connections);
                    Path = ctx.Request.Url.AbsolutePath;
                    AuthHeader = ctx.Request.Headers["Authorization"];
                    if (RejectCode > 0) { ctx.Response.StatusCode = RejectCode; ctx.Response.Close(); continue; }
                    if (!ctx.Request.IsWebSocketRequest) { ctx.Response.StatusCode = 400; ctx.Response.Close(); continue; }
                    HttpListenerWebSocketContext wsc = ctx.AcceptWebSocketAsync(null).Result;
                    int conn = ConnectionCount - 1;
                    WebSocket ws = wsc.WebSocket;
                    Thread h = new Thread(delegate() { Serve(conn, ws); });
                    h.IsBackground = true; h.Start();
                }
                catch (Exception ex) { Error = ex.ToString(); }
            }
        }

        sealed class Outbox
        {
            public readonly Queue<string> Q = new Queue<string>();
            public bool Done; public int Busy;
        }

        void Serve(int conn, WebSocket ws)
        {
            Outbox box = new Outbox();
            Thread sender = new Thread(delegate() { SendLoop(ws, box); });
            sender.IsBackground = true; sender.Start();
            long bytes = 0; bool first = true, gotStart = false;
            byte[] buf = new byte[1 << 16];
            try
            {
                if (EchoAuthInError)
                {
                    Enqueue(box, "{\"error_code\":400,\"error_type\":\"bad_request\",\"error_message\":\"Bad header: " + (AuthHeader ?? "").Replace("\"", "'") + "\"}");
                    WaitDrained(box, 5000);
                    try { ws.CloseOutputAsync(WebSocketCloseStatus.PolicyViolation, "error", CancellationToken.None).Wait(2000); } catch (Exception) { }
                }
                while (true)
                {
                    MemoryStream ms = new MemoryStream();
                    WebSocketReceiveResult r;
                    do
                    {
                        r = ws.ReceiveAsync(new ArraySegment<byte>(buf), CancellationToken.None).Result;
                        if (r.MessageType == WebSocketMessageType.Close) break;
                        ms.Write(buf, 0, r.Count);
                    } while (!r.EndOfMessage);
                    if (r.MessageType == WebSocketMessageType.Close)
                    {
                        ClientClosed = true;
                        if (GotEmptyText) ClosedAfterEmptyText = true;
                        try { if (ws.State == WebSocketState.CloseReceived) ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "", CancellationToken.None).Wait(2000); } catch (Exception) { }
                        break;
                    }
                    byte[] data = ms.ToArray();
                    if (r.MessageType == WebSocketMessageType.Text)
                    {
                        if (!gotStart) { gotStart = true; StartJson = Encoding.UTF8.GetString(data); QueueDue(conn, bytes, box); continue; }
                        if (data.Length == 0)
                        {
                            GotEmptyText = true;
                            lock (_lock) foreach (FakeStep s in Script) if (s.Conn == conn && !s.Sent && s.AfterBytes < 0) { s.Sent = true; Enqueue(box, s.Json); }
                            if (!NeverFinish) Enqueue(box, "{\"tokens\":[],\"final_audio_proc_ms\":0,\"total_audio_proc_ms\":0,\"finished\":true}");
                        }
                        continue;
                    }
                    lock (_lock)
                    {
                        _frames.Add(data.Length);
                        if (first && data.Length >= 2) { first = false; _firstSamples.Add(BitConverter.ToInt16(data, 0)); }
                    }
                    bytes += data.Length; Interlocked.Add(ref _bytes, data.Length);
                    QueueDue(conn, bytes, box);
                    if (conn == 0 && DropAfterBytes >= 0 && bytes >= DropAfterBytes)
                    {
                        WaitDrained(box, 10000);
                        ws.Abort();
                        break;
                    }
                }
            }
            catch (Exception) { }
            finally
            {
                lock (box) { box.Done = true; Monitor.PulseAll(box); }
                Closed = true;
                if (RefuseAfterFirst && conn == 0) { _stop = true; try { _l.Close(); } catch (Exception) { } }
            }
        }

        void QueueDue(int conn, long bytes, Outbox box)
        {
            lock (_lock) foreach (FakeStep s in Script) if (s.Conn == conn && !s.Sent && s.AfterBytes >= 0 && s.AfterBytes <= bytes) { s.Sent = true; Enqueue(box, s.Json); }
        }

        static void Enqueue(Outbox box, string json) { lock (box) { box.Q.Enqueue(json); Monitor.PulseAll(box); } }

        static void WaitDrained(Outbox box, int ms)
        {
            Stopwatch sw = Stopwatch.StartNew();
            lock (box) while ((box.Q.Count > 0 || box.Busy > 0) && sw.ElapsedMilliseconds < ms) Monitor.Wait(box, 20);
        }

        void SendLoop(WebSocket ws, Outbox box)
        {
            try
            {
                while (true)
                {
                    string json;
                    lock (box)
                    {
                        while (box.Q.Count == 0 && !box.Done) Monitor.Wait(box, 50);
                        if (box.Q.Count == 0) return;
                        json = box.Q.Dequeue(); box.Busy++;
                    }
                    try
                    {
                        if (DelayMs > 0) Thread.Sleep(DelayMs);
                        byte[] b = Encoding.UTF8.GetBytes(json);
                        ws.SendAsync(new ArraySegment<byte>(b), WebSocketMessageType.Text, true, CancellationToken.None).Wait(5000);
                    }
                    finally { lock (box) { box.Busy--; Monitor.PulseAll(box); } }
                }
            }
            catch (Exception) { }
        }

        public void Dispose() { _stop = true; try { _l.Close(); } catch (Exception) { } }
    }
}
'@
$fakesError=$null
try{Add-Type -TypeDefinition $cloudFakes -ReferencedAssemblies $engineDll}catch{$fakesError=$_.Exception.Message}
function Assert-Fakes{if($fakesError){throw "cloud fakes do not compile: $fakesError"}}

$enc=New-Object Text.UTF8Encoding($false)
$liveStart=[datetime]'2026-12-11 14:21:00'
$testKey='test-key-123'
$metricsHeader='utteranceEndSample,commitDelayMs,firstTextDelayMs,engine,audioSec,serverMs,queueWaitMs,partialsSkipped,pauseToCommitMs,forced,note'
function New-LiveInfo{$i=New-Object AudioEngine.LiveSessionInfo;$i.StartLocal=$liveStart;$i.Model='stt-rt-v6';$i.LanguageLabel='';$i.Engine='cloud';$i.MasterWav='C:\rec\master.wav';$i.FinalTranscript='';$i}
function New-Store($name){
 $d=Join-Path $fixture $name;$ptr=Join-Path $fixture "$name-pointer\current-session.json"
 $s=New-Object AudioEngine.LiveStore($d,(New-LiveInfo),$ptr);,@($s,$d,$ptr)
}
function Wait-For([scriptblock]$cond,$ms,$what){$sw=[Diagnostics.Stopwatch]::StartNew();while(-not (& $cond)){if($sw.ElapsedMilliseconds -gt $ms){throw "timeout waiting for $what"};Start-Sleep -Milliseconds 10}}
function Tok($text,$s,$e,$final=$true,$lang='tl'){[CloudFakes.FakeSoniox]::Token($text,[int]$s,[int]$e,[bool]$final,$lang)}
function Msg([string[]]$tokens){[CloudFakes.FakeSoniox]::Message($tokens)}
function EndTok{Tok '<end>' 0 0 $true ''}
function New-Fake{Assert-Fakes;New-Object CloudFakes.FakeSoniox}
# Starts the fake, then builds a CloudTranscriber against it (not started).
function New-Cloud($name,$fake,[int16[]]$pcm,$speed=1.0,$metrics=$null){
 $fake.Start()
 $r=New-Store $name
 $o=New-Object AudioEngine.CloudOptions;$o.Endpoint=$fake.Url;$o.StartLocal=$liveStart;$o.MetricsCsvPath=$metrics
 $audio=New-Object CloudFakes.FakeAudio($pcm,[double]$speed,[long]-1)
 $c=New-Object AudioEngine.CloudTranscriber($audio,$r[0],$o,$testKey)
 @{Store=$r[0];Dir=$r[1];Audio=$audio;Cloud=$c;Fake=$fake;Options=$o}
}
function Close-Cloud($x){if($x){try{if($x.Cloud){[void]$x.Cloud.Stop(0)}}catch{};try{$x.Store.Dispose()}catch{};try{$x.Fake.Dispose()}catch{}}}
function Texts($x){@($x.Store.Lines()|%{$_.Text})}

Check 'start message and auth header' {
 $f=New-Fake;$x=$null
 try{
  $x=New-Cloud 'start' $f ([CloudFakes.Pcm]::Tone(0.5,0.2)) 4.0
  $x.Cloud.Start()
  Wait-For {$f.StartJson} 5000 'the start message'
  if($f.AuthHeader -ne "Bearer $testKey"){throw "auth header [$($f.AuthHeader)]"}
  $j=$f.StartJson
  foreach($want in @('"model":"stt-rt-v6"','"audio_format":"pcm_s16le"','"language_hints":["tl","en"]','"max_endpoint_delay_ms":500','"sample_rate":16000','"num_channels":1','"enable_language_identification":true','"enable_endpoint_detection":true')){
   if(-not $j.Contains($want)){throw "start message lacks $want : $j"}
  }
  if($j.Contains($testKey)){throw 'the key is in the start message'}
  if($f.Path -ne '/transcribe-websocket'){throw "path $($f.Path)"}
  if($x.Cloud.EngineName -ne 'cloud'){throw "engine $($x.Cloud.EngineName)"}
 }finally{Close-Cloud $x}
}

Check 'audio goes in 100 ms binary frames' {
 $f=New-Fake;$x=$null
 try{
  $x=New-Cloud 'frames' $f ([CloudFakes.Pcm]::Ramp(1.05,30000)) 4.0
  $x.Cloud.Start()
  Wait-For {$x.Audio.Ended -and $f.BytesReceived -ge 32000} 5000 'the audio'
  if(-not $x.Cloud.Stop(10000)){throw "Stop returned false: $($x.Cloud.LastError)"}
  $sizes=$f.FrameSizes()
  if($sizes.Count -lt 2){throw "frames $($sizes -join ',')"}
  for($i=0;$i -lt $sizes.Count-1;$i++){if($sizes[$i] -ne 3200){throw "frame $i is $($sizes[$i]) bytes"}}
  if($sizes[-1] -gt 3200 -or $sizes[-1] -le 0){throw "last frame $($sizes[-1])"}
  $total=($sizes|Measure-Object -Sum).Sum
  if($total -ne $f.BytesReceived -or $total -ne 2*16800){throw "bytes $total / $($f.BytesReceived)"}
  if([Math]::Abs($x.Cloud.StreamedSeconds-$total/32000.0) -gt 1e-9){throw "streamed $($x.Cloud.StreamedSeconds) vs $($total/32000.0)"}
  if($f.FirstSamples()[0] -ne 0){throw "first sample $($f.FirstSamples()[0])"}
 }finally{Close-Cloud $x}
}

Check 'partials and endpoint commits with the correct wall clock' {
 $f=New-Fake;$x=$null
 try{
  $f.Add(0,32000,(Msg @((Tok 'Kumusta' 1000 1300 $false))))
  $f.Add(0,48000,(Msg @((Tok 'Kumusta' 1000 1300),(Tok ' po' 1300 1600),(EndTok))))
  $x=New-Cloud 'commit' $f ([CloudFakes.Pcm]::Tone(2.0,0.2)) 1.0
  $x.Cloud.Start()
  $seenPartials=New-Object System.Collections.Generic.List[string]
  Wait-For {$p=$x.Store.Partial;if($p -and -not $seenPartials.Contains($p)){$seenPartials.Add($p)};$x.Store.Lines().Count -ge 1} 8000 'the committed line'
  if(-not ($seenPartials -contains 'Kumusta')){throw "partials seen: $($seenPartials -join '|')"}
  $l=$x.Store.Lines()[0]
  if($l.Text -ne 'Kumusta po'){throw "text [$($l.Text)]"}
  if($l.StartSample -ne 16000 -or $l.EndSample -ne 25600){throw "samples $($l.StartSample)-$($l.EndSample)"}
  if($l.WallClock -ne $liveStart.AddSeconds(1)){throw "wall clock $($l.WallClock)"}
  if($x.Store.Partial -ne ''){throw "partial left [$($x.Store.Partial)]"}
  if($x.Cloud.FirstUnfinalSample -ne 25600){throw "first unfinal $($x.Cloud.FirstUnfinalSample)"}
  if(-not $x.Cloud.Stop(10000)){throw "Stop returned false: $($x.Cloud.LastError)"}
  if($x.Store.Lines().Count -ne 1){throw "lines $((Texts $x) -join '|')"}
 }finally{Close-Cloud $x}
}

Check 'language label' {
 $f=New-Fake;$x=$null
 try{
  $f.Add(0,32000,(Msg @((Tok 'Kumusta' 100 400 $true 'tl'),(Tok ' everyone' 400 800 $true 'en'),(EndTok))))
  $x=New-Cloud 'lang' $f ([CloudFakes.Pcm]::Tone(1.5,0.2)) 2.0
  $x.Cloud.Start()
  Wait-For {$x.Store.Lines().Count -ge 1} 8000 'the line'
  if($x.Cloud.LanguageLabel -ne 'Taglish (tl)'){throw "label [$($x.Cloud.LanguageLabel)]"}
  if($x.Cloud.LockedLanguage -ne 'tl'){throw "locked [$($x.Cloud.LockedLanguage)]"}
  if($x.Store.Info.LanguageLabel -ne 'Taglish (tl)'){throw "store label [$($x.Store.Info.LanguageLabel)]"}
 }finally{Close-Cloud $x}
 $f=New-Fake;$x=$null
 try{
  $f.Add(0,32000,(Msg @((Tok 'Hello' 100 400 $true 'en'),(Tok ' there' 400 800 $true 'en'),(EndTok))))
  $x=New-Cloud 'lang-en' $f ([CloudFakes.Pcm]::Tone(1.5,0.2)) 2.0
  $x.Cloud.Start()
  Wait-For {$x.Store.Lines().Count -ge 1} 8000 'the line'
  if($x.Cloud.LanguageLabel -ne 'English (en)' -or $x.Cloud.LockedLanguage -ne 'en'){throw "one language: [$($x.Cloud.LanguageLabel)] [$($x.Cloud.LockedLanguage)]"}
 }finally{Close-Cloud $x}
}

Check 'slow server keeps order' {
 $f=New-Fake;$x=$null
 try{
  $f.DelayMs=800
  $f.Add(0,16000,(Msg @((Tok 'one' 100 400),(EndTok))))
  $f.Add(0,32000,(Msg @((Tok 'two' 600 900),(EndTok))))
  $f.Add(0,48000,(Msg @((Tok 'three' 1100 1400),(EndTok))))
  $x=New-Cloud 'slow' $f ([CloudFakes.Pcm]::Tone(3.0,0.2)) 1.0
  $x.Cloud.Start()
  $script:maxLag=0.0
  Wait-For {$lag=$x.Cloud.LagSeconds;if($lag -gt $script:maxLag){$script:maxLag=$lag};$x.Store.Lines().Count -ge 3} 10000 'three lines'
  if(((Texts $x) -join ',') -ne 'one,two,three'){throw "order $((Texts $x) -join ',')"}
  if($script:maxLag -le 0.5){throw "max lag $($script:maxLag)"}
  $ls=$x.Store.Lines();for($i=1;$i -lt 3;$i++){if($ls[$i].StartSample -le $ls[$i-1].StartSample){throw "start samples out of order at $i"}}
  if(-not $x.Cloud.Stop(10000)){throw "Stop returned false: $($x.Cloud.LastError)"}
  if($x.Cloud.LagSeconds -ne 0 -or $x.Cloud.DelaySeconds -ne 0){throw "lag $($x.Cloud.LagSeconds) delay $($x.Cloud.DelaySeconds) after Stop"}
 }finally{Close-Cloud $x}
}

Check 'Stop drains finals and closes the socket' {
 $f=New-Fake;$x=$null
 try{
  $f.Add(0,-1,(Msg @((Tok 'huli' 200 500),(EndTok))))
  $x=New-Cloud 'drain' $f ([CloudFakes.Pcm]::Tone(1.0,0.2)) 4.0
  $x.Cloud.Start()
  Wait-For {$f.BytesReceived -ge 6400} 5000 'audio'
  if(-not $x.Cloud.Stop(10000)){throw "Stop returned false: $($x.Cloud.LastError)"}
  if(-not $f.GotEmptyText){throw 'no empty text frame'}
  Wait-For {$f.Closed} 1000 'the fake to see the socket end'
  if(-not $f.ClientClosed -or -not $f.ClosedAfterEmptyText){throw "client close $($f.ClientClosed) after empty text $($f.ClosedAfterEmptyText)"}
  if(((Texts $x) -join ',') -ne 'huli'){throw "lines $((Texts $x) -join ',')"}
  if($x.Cloud.State -ne 'stopped'){throw "state $($x.Cloud.State)"}
  if(-not $x.Cloud.Stop(10000)){throw 'second Stop returned false'}
 }finally{Close-Cloud $x}
 $f=New-Fake;$x=$null
 try{
  $f.NeverFinish=$true
  $x=New-Cloud 'drain-never' $f ([CloudFakes.Pcm]::Tone(1.0,0.2)) 4.0
  $x.Cloud.Start()
  Wait-For {$f.BytesReceived -ge 6400} 5000 'audio'
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $ok=$x.Cloud.Stop(1000);$ms=$sw.ElapsedMilliseconds
  if($ok){throw 'Stop returned true without finished'}
  if($ms -gt 1500){throw "Stop took $ms ms"}
  if(-not $f.GotEmptyText){throw 'no empty text frame'}
  Wait-For {$f.Closed} 1000 'the fake to see the socket closed'
 }finally{Close-Cloud $x}
}

Check 'finals without an end marker are committed at Stop' {
 $f=New-Fake;$x=$null
 try{
  $f.Add(0,32000,(Msg @((Tok 'unang linya' 100 600),(EndTok))))
  $f.Add(0,-1,(Msg @((Tok 'huling' 700 1000),(Tok ' linya' 1000 1300))))
  $x=New-Cloud 'noend' $f ([CloudFakes.Pcm]::Tone(1.5,0.2)) 4.0
  $x.Cloud.Start()
  Wait-For {$x.Store.Lines().Count -ge 1 -and $x.Audio.Ended} 5000 'the first line'
  if(-not $x.Cloud.Stop(10000)){throw "Stop returned false: $($x.Cloud.LastError)"}
  $t=Texts $x
  if($t.Count -ne 2 -or $t[-1] -ne 'huling linya'){throw "lines $($t -join '|')"}
  $l=$x.Store.Lines()[-1]
  if($l.StartSample -ne 700*16 -or $l.EndSample -ne 1300*16){throw "samples $($l.StartSample)-$($l.EndSample)"}
 }finally{Close-Cloud $x}
}

Check 'metrics rows for cloud' {
 $f=New-Fake;$x=$null
 $metrics=Join-Path $fixture 'cloud-metrics.csv'
 try{
  $f.Add(0,32000,(Msg @((Tok 'isang linya' 100 600),(EndTok))))
  $x=New-Cloud 'metrics' $f ([CloudFakes.Pcm]::Tone(1.5,0.2)) 2.0 $metrics
  $x.Cloud.Start()
  Wait-For {$x.Store.Lines().Count -ge 1} 8000 'the line'
  if(-not $x.Cloud.Stop(10000)){throw "Stop returned false: $($x.Cloud.LastError)"}
  $csv=[IO.File]::ReadAllLines($metrics)
  if($csv.Count -ne 2 -or $csv[0] -ne $metricsHeader){throw "csv $($csv -join ' / ')"}
  $fl=$csv[1].Split(',')
  if($fl.Count -ne 11){throw "fields $($fl.Count): $($csv[1])"}
  if($fl[3] -ne 'cloud' -or $fl[9] -ne '0'){throw "engine/forced: $($csv[1])"}
  if($fl[0] -ne '9600' -or $fl[4] -ne '0.50' -or $fl[5] -ne '' -or $fl[6] -ne '' -or $fl[7] -ne '0' -or $fl[1] -ne $fl[8] -or [int]$fl[1] -lt 0 -or [int]$fl[2] -lt 0){throw "row $($csv[1])"}
 }finally{Close-Cloud $x}
}

Check 'both engines satisfy one interface' {
 if(-not [AudioEngine.ILiveEngine].IsAssignableFrom([AudioEngine.LiveTranscriber])){throw 'LiveTranscriber is not an ILiveEngine'}
 if(-not [AudioEngine.ILiveEngine].IsAssignableFrom([AudioEngine.CloudTranscriber])){throw 'CloudTranscriber is not an ILiveEngine'}
 $f=New-Fake;$x=$null
 try{
  $x=New-Cloud 'iface' $f ([CloudFakes.Pcm]::Tone(0.2,0.2)) 1.0
  $d=[Delegate]::CreateDelegate([Func[int,bool]],$x.Cloud,'Stop')
  if(-not $d){throw 'no Stop delegate'}
  [void]$d.Invoke(0)
  if($x.Cloud.State -ne 'stopped'){throw "state $($x.Cloud.State)"}
 }finally{Close-Cloud $x}
}
}finally{
 Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}
"CLOUD ENGINE RESULT $pass passed, $fail failed"
if($fail){exit 1}
