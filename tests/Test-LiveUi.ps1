$ErrorActionPreference='Continue'
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Run with powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File tests\Test-LiveUi.ps1' }
$root=Split-Path -Parent $PSScriptRoot
$path=Join-Path $root 'resources\Transcriber-UI.ps1'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$fixture=Join-Path $root ('test-results\live-ui-'+[guid]::NewGuid().ToString('N'));[void][IO.Directory]::CreateDirectory($fixture)

# The AudioEngine block (ProcRunner, WhisperServerClient, LiveStore, LiveTranscriber), compiled the way Test-LiveEngine.ps1 does.
$source=[IO.File]::ReadAllText($path)
$match=[regex]::Match($source,"Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
$engineDll=Join-Path $fixture 'AudioEngine.LiveUiTest.dll'
Add-Type -TypeDefinition $match.Groups[1].Value -OutputAssembly $engineDll
Add-Type -Path $engineDll

# Test-only fake whisper-server (same as tests\Test-LiveEngine.ps1).
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
public sealed class FakeWhisperServer : IDisposable
{
    TcpListener _l; Thread _t; volatile bool _stop;
    public int Port; public int HealthStatus = 200; public int InferenceStatus = 200; public string InferenceBody = "{}"; public int DelayMs = 0;
    public string LastPath; public string LastBody = ""; public string LastHeaders = "";
    public FakeWhisperServer() { _l = new TcpListener(IPAddress.Loopback, 0); _l.Start(); Port = ((IPEndPoint)_l.LocalEndpoint).Port; _t = new Thread(Loop); _t.IsBackground = true; _t.Start(); }
    public string Url { get { return "http://127.0.0.1:" + Port; } }
    void Loop()
    {
        while (!_stop)
        {
            TcpClient c;
            try { c = _l.AcceptTcpClient(); } catch (Exception) { return; }
            TcpClient cc = c;
            Thread h = new Thread(delegate() { try { Handle(cc); } catch (Exception) { } finally { try { cc.Close(); } catch (Exception) { } } });
            h.IsBackground = true; h.Start();
        }
    }
    void Handle(TcpClient c)
    {
        Stream s = c.GetStream();
        MemoryStream head = new MemoryStream(); int state = 0;
        while (state < 4)
        {
            int b = s.ReadByte(); if (b < 0) return; head.WriteByte((byte)b);
            if ((state % 2 == 0 && b == 13) || (state % 2 == 1 && b == 10)) state++; else state = (b == 13) ? 1 : 0;
        }
        string hs = Encoding.ASCII.GetString(head.ToArray());
        string[] lines = hs.Split(new string[] { "\r\n" }, StringSplitOptions.None);
        string[] rl = lines[0].Split(' ');
        string path = rl[1]; int len = 0;
        foreach (string ln in lines) if (ln.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase)) len = int.Parse(ln.Substring(15).Trim());
        byte[] body = new byte[len]; int got = 0;
        while (got < len) { int r = s.Read(body, got, len - got); if (r <= 0) break; got += r; }
        int status = 200; string json = "{}";
        if (path.StartsWith("/health")) { status = HealthStatus; json = "{\"status\":\"ok\"}"; }
        else if (path.StartsWith("/inference")) { LastPath = path; LastHeaders = hs; LastBody = Encoding.GetEncoding(28591).GetString(body, 0, got); json = InferenceBody; status = InferenceStatus; if (DelayMs > 0) Thread.Sleep(DelayMs); }
        else status = 404;
        byte[] jb = Encoding.UTF8.GetBytes(json);
        string resp = "HTTP/1.1 " + status + " X\r\nContent-Type: application/json\r\nContent-Length: " + jb.Length + "\r\nConnection: close\r\n\r\n";
        byte[] rb = Encoding.ASCII.GetBytes(resp);
        s.Write(rb, 0, rb.Length); s.Write(jb, 0, jb.Length); s.Flush();
    }
    public void Dispose() { _stop = true; try { _l.Stop(); } catch (Exception) { } }
}
'@

# Top-level functions under test, extracted the way Test-AppCore.ps1 does.
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'App parse errors'}
$names=@('ConvertTo-CmdArg','Resolve-Language','Add-Line','Remove-FeedPartial','Reset-LiveFeed','Update-LiveFeed','Get-LiveDelayColor','Get-LiveDelaySeconds','Get-LiveEndNote',
 'Get-FreeLoopbackPort','Get-LiveServerArgs','Test-LoopbackListening','Get-LiveLanguageMode','Start-LiveEngine','Start-LiveServerAttempt','Step-LiveEngine',
 'Set-LiveEngineReady','Switch-LiveFallback','Remove-LiveServer','Invoke-LiveDrain','Stop-LiveEngine',
 'Get-LiveLanguageLabel','Get-LiveModelName','Update-LiveLanguage','Restore-LanguageSelection','Update-ModelCombos','Get-LangCode','Get-FinalPassLanguage','Read-LiveServerLog','Get-LiveServerLogTail','Add-LiveChunkLine')
$functions=$ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$true)
foreach($name in $names){
 $node=$functions|Where-Object Name -eq $name|Select-Object -First 1
 if($node){. ([scriptblock]::Create($node.Extent.Text))}
}
$script:realFreePort=${function:Get-FreeLoopbackPort}

$script:pass=0;$script:fail=0
function Check($name,[scriptblock]$test){try{&$test;$script:pass++;Write-Output "PASS $name"}catch{$script:fail++;Write-Output "FAIL $name : $($_.Exception.Message)"}finally{Reset-Engine}}
function Require($value,$message){if(-not $value){throw $message}}

# UI stand-ins the functions read through dynamic scope.
$Theme=@{Ink=[Drawing.Color]::FromArgb(15,23,42);InkMuted=[Drawing.Color]::FromArgb(130,143,163);Amber=[Drawing.Color]::FromArgb(217,119,6);Danger=[Drawing.Color]::FromArgb(220,38,38)}
$form=New-Object Windows.Forms.Form
$txtLiveFeed=New-Object Windows.Forms.RichTextBox;$txtLiveFeed.ReadOnly=$true;$txtLiveFeed.ForeColor=$Theme.Ink;$txtLiveFeed.DetectUrls=$false
$form.Controls.Add($txtLiveFeed);$null=$txtLiveFeed.Handle
$lblStreamInfo=New-Object Windows.Forms.Label
$pillLive=[pscustomobject]@{Caption='';Tone='idle'}
function Set-Pill($Pill,[string]$Caption,[string]$Tone='idle'){if($Pill){$Pill.Caption=$Caption;$Pill.Tone=$Tone}}
$liveEngineTimer=$null
$WhisperDir=Join-Path $fixture 'app';[void][IO.Directory]::CreateDirectory($WhisperDir)
foreach($f in @('whisper-server.exe','ggml-silero-v6.2.0.bin','ggml-small.bin')){[IO.File]::WriteAllText((Join-Path $WhisperDir $f),'stub')}
$model=[pscustomobject]@{File='ggml-small.bin';Path=(Join-Path $WhisperDir 'ggml-small.bin');IsEnglishOnly=$false;Rank=2;Display='Small (Multilingual)'}
$script:childProcs=New-Object Collections.ArrayList
$script:Threads=4
$script:uiBusy=$false;$script:cancelRequested=$false
$script:LivePointerPath=Join-Path $fixture 'current-session.json'
$script:LiveVadFile='ggml-silero-v6.2.0.bin'
$script:masterWav=Join-Path $fixture 'Recording_test.wav'

# Start-Child stand-in: records each start and hands out the runner the test chose.
$script:startCalls=New-Object Collections.ArrayList
$script:runners=New-Object Collections.ArrayList
$script:runnerAlive=$true
function New-StubRunner([bool]$Exited){
 $r=[pscustomobject]@{HasExited=$Exited;ExitCode=$(if($Exited){1}else{-1});Killed=$false;Disposed=$false}
 $r|Add-Member ScriptMethod Kill {$this.Killed=$true;$this.HasExited=$true}
 $r|Add-Member ScriptMethod WaitForExit {param($ms)}
 $r|Add-Member ScriptMethod Dispose {$this.Disposed=$true}
 $r|Add-Member ScriptMethod DrainError {return ''}
 $r|Add-Member ScriptMethod DrainOutput {return ''}
 return $r
}
function Start-Child {
 param([string]$FilePath,[string]$Arguments,[switch]$Redirect)
 [void]$script:startCalls.Add($Arguments)
 $r=New-StubRunner (-not $script:runnerAlive)
 [void]$script:runners.Add($r);[void]$script:childProcs.Add($r)
 return $r
}
function Use-FakePort($port){$script:fakePort=$port;Set-Item function:Get-FreeLoopbackPort {return [int]$script:fakePort}}
function Reset-Engine{
 try{if(Get-Command Stop-LiveEngine -ErrorAction SilentlyContinue){$null=Stop-LiveEngine -DrainMs 0}}catch{}
 try{if($script:liveStore){$script:liveStore.Dispose()}}catch{}
 $script:liveStore=$null;$script:liveEngine='';$script:liveEngineState='';$script:liveTranscriber=$null;$script:liveServer=$null
 $script:startCalls.Clear();$script:runners.Clear();$script:childProcs.Clear();$script:runnerAlive=$true
 $script:LiveServerLoadTimeoutMs=15000
 Set-Item function:Get-FreeLoopbackPort $script:realFreePort
 $pillLive.Caption='';$lblStreamInfo.Text=''
}
function Get-Port([string]$serverArgs){if($serverArgs -match '--port (\d+)'){[int]$matches[1]}else{-1}}
function New-SessionDir{$d=Join-Path $fixture ('Recording_'+[guid]::NewGuid().ToString('N').Substring(0,8)+'_live');$d}
$jp=[string][char]0x65e5+[char]0x672c+[char]0x8a9e
$dot=[char]0xB7;$bullet=[char]0x25CF

Check 'server args are exact and quoted' {
 $m="C:\Program Files\AI $jp\ggml-small.bin";$v="C:\Program Files\AI $jp\ggml-silero-v6.2.0.bin"
 $want="-m `"C:\Program Files\AI $jp\ggml-small.bin`" --host 127.0.0.1 --port 18080 -t 6 -bs 1 -bo 1 -vm `"C:\Program Files\AI $jp\ggml-silero-v6.2.0.bin`" -nlp"
 $got=Get-LiveServerArgs -ModelPath $m -VadPath $v -Port 18080 -Threads 6
 Require ($got -is [string]) 'not a string'
 Require ($got -ceq $want) "got [$got]"
 $plain=Get-LiveServerArgs -ModelPath 'C:\m\ggml-small.bin' -VadPath 'C:\m\vad.bin' -Port 5 -Threads 1
 Require ($plain -ceq '-m C:\m\ggml-small.bin --host 127.0.0.1 --port 5 -t 1 -bs 1 -bo 1 -vm C:\m\vad.bin -nlp') "plain [$plain]"
}

Check 'free port is bindable' {
 $p=Get-FreeLoopbackPort
 Require ($p -is [int]) ('type '+$p.GetType().FullName)
 Require ($p -gt 0 -and $p -lt 65536) "port $p"
 $l=New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback,$p);try{$l.Start()}finally{$l.Stop()}
}

Check 'closed-port probe stays within the UI budget' {
 $p=Get-FreeLoopbackPort;$null=Test-LoopbackListening -Port $p
 $sw=[Diagnostics.Stopwatch]::StartNew();$open=Test-LoopbackListening -Port $p;$ms=$sw.ElapsedMilliseconds
 Require (-not $open) 'free port reported as listening'
 Require ($ms -lt 150) "probe took $ms ms"
 $srv=New-Object FakeWhisperServer;try{Require (Test-LoopbackListening -Port $srv.Port) 'listening port not seen'}finally{$srv.Dispose()}
}

Check 'server start retries once then falls back' {
 $script:runnerAlive=$false
 $r=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
 Require ($r -is [bool] -and $r -eq $false) "returned [$r]"
 Require ($script:startCalls.Count -eq 2) "start attempts: $($script:startCalls.Count)"
 Require ($script:liveEngine -eq 'fallback') "engine [$($script:liveEngine)]"
 Require ((Get-Port $script:startCalls[0]) -ne (Get-Port $script:startCalls[1])) 'retry reused the same port'
 Require ($lblStreamInfo.Text -eq 'Live engine: basic (mas mabagal)') "label [$($lblStreamInfo.Text)]"
 Require ($script:childProcs.Count -eq 0) 'dead runners left in childProcs'
 Require ($null -ne $script:liveStore) 'fallback lost the live store'
 Require ($script:liveStore.Info.Engine -eq 'fallback') "store engine [$($script:liveStore.Info.Engine)]"
}

Check 'missing whisper-server falls back without starting anything' {
 $saved=$WhisperDir;$WhisperDir=Join-Path $fixture 'old-install';[void][IO.Directory]::CreateDirectory($WhisperDir)
 try{
  $r=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($r -eq $false) "returned [$r]";Require ($script:startCalls.Count -eq 0) 'started a process';Require ($script:liveEngine -eq 'fallback') 'not fallback'
 }finally{$WhisperDir=$saved}
}

Check 'healthy fake server selects server engine' {
 $srv=New-Object FakeWhisperServer
 try{
  Use-FakePort $srv.Port
  $dir=New-SessionDir
  $r=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary 'Acme, Juan' -SessionDir $dir
  Require ($r -is [bool] -and $r -eq $true) "returned [$r]"
  Require ($script:liveEngine -eq 'server') "engine [$($script:liveEngine)]"
  Require ($script:liveEngineState -eq 'ready') "state [$($script:liveEngineState)]"
  Require ($script:startCalls.Count -eq 1) "start attempts: $($script:startCalls.Count)"
  Require ($script:startCalls[0] -match ('--port '+$srv.Port+' ')) "args [$($script:startCalls[0])]"
  Require ($script:startCalls[0] -match ' -t \d+ ' -and $script:startCalls[0] -notmatch ' -l ') 'threads missing or a language was passed to the server'
  Require ($null -ne $script:liveTranscriber) 'no transcriber'
  Require ($script:liveStore.Info.Engine -eq 'server') 'store engine'
  Require (Test-Path -LiteralPath (Join-Path $dir 'transcript.md')) 'no transcript.md in the session folder'
  Require (Test-Path -LiteralPath $script:LivePointerPath) 'no pointer file'
  $runner=$script:runners[0]
  $drained=Stop-LiveEngine -DrainMs 2000
  Require ($drained -eq $true) "drained [$drained]"
  Require ($runner.Killed -and $runner.Disposed) 'server not killed and disposed on stop'
  Require ($script:childProcs.Count -eq 0) 'server left in childProcs'
  Require ($null -eq $script:liveTranscriber -and $null -eq $script:liveServer) 'engine state not cleared'
 }finally{$srv.Dispose()}
}

Check 'backlog recorded while the model loads is transcribed once ready' {
 $flags=[Reflection.BindingFlags]'Static,NonPublic';$ca=[AudioEngine.CoreAudio]
 $tail=$ca.GetField('_tail',$flags).GetValue($null)
 for($i=8000;$i -lt 40000;$i++){$tail[$i]=[int16](9830*[Math]::Sin(2*[Math]::PI*440*$i/16000.0))}
 $ca.GetField('_totalSamples',$flags).SetValue($null,[long]56000)
 $srv=New-Object FakeWhisperServer
 try{
  $srv.HealthStatus=503;$srv.InferenceBody='{"text":" kumusta po","language":"tagalog"}'
  Use-FakePort $srv.Port
  $dir=New-SessionDir
  $r=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir $dir
  Require ($r -eq $true -and $script:liveEngineState -eq 'loading') "start [$r] state [$($script:liveEngineState)]"
  Require ($null -eq $script:liveTranscriber) 'transcriber started before the server was ready'
  Step-LiveEngine;Require ($script:liveEngineState -eq 'loading') 'unhealthy server treated as ready'
  $srv.HealthStatus=200;Step-LiveEngine
  Require ($script:liveEngineState -eq 'ready') "state [$($script:liveEngineState)]"
  $sw=[Diagnostics.Stopwatch]::StartNew();while($script:liveStore.Lines().Length -lt 1 -and $sw.ElapsedMilliseconds -lt 8000){Start-Sleep -Milliseconds 50}
  $lines=$script:liveStore.Lines()
  Require ($lines.Length -ge 1 -and $lines[0].Text -eq 'kumusta po') ("lines: "+(($lines|ForEach-Object{$_.Text}) -join '|'))
  Require ($lines[0].StartSample -lt 16000) "backlog line starts at sample $($lines[0].StartSample)"
  $null=[Delegate]::CreateDelegate([Func[int,bool]],$script:liveTranscriber,'Stop')
  $drained=Stop-LiveEngine -DrainMs 3000
  Require ($drained -eq $true) "drained [$drained]"
  $fs=New-Object IO.FileStream((Join-Path $dir 'transcript.md'),[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]'ReadWrite,Delete')
  try{$md=(New-Object IO.StreamReader($fs)).ReadToEnd()}finally{$fs.Dispose()}
  Require ($md -match '\] kumusta po') 'line not in transcript.md'
 }finally{$srv.Dispose();$ca.GetField('_totalSamples',$flags).SetValue($null,[long]0);[Array]::Clear($tail,0,$tail.Length)}
}

Check 'loading server that never answers retries then falls back' {
 $script:LiveServerLoadTimeoutMs=300
 $r=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
 Require ($r -eq $true -and $script:liveEngineState -eq 'loading') "start [$r] state [$($script:liveEngineState)]"
 $sw=[Diagnostics.Stopwatch]::StartNew();Step-LiveEngine;$ms=$sw.ElapsedMilliseconds
 Require ($ms -lt 300) "a loading tick blocked the UI for $ms ms"
 Start-Sleep -Milliseconds 350;Step-LiveEngine
 Require ($script:startCalls.Count -eq 2 -and $script:liveEngineState -eq 'loading') "after first timeout: calls $($script:startCalls.Count) state $($script:liveEngineState)"
 Require ($script:runners[0].Killed) 'timed-out server not killed'
 Start-Sleep -Milliseconds 350;Step-LiveEngine
 Require ($script:liveEngine -eq 'fallback') "engine [$($script:liveEngine)]"
 Require ($script:startCalls.Count -eq 2) 'more than one retry'
}

Check 'server death restarts once, second death falls back' {
 $srv=New-Object FakeWhisperServer
 try{
  Use-FakePort $srv.Port
  $null=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($script:liveEngineState -eq 'ready') 'not ready'
  $t=$script:liveTranscriber
  $script:runners[0].HasExited=$true
  Step-LiveEngine
  Require ($script:liveServerRestarts -eq 1 -and $script:startCalls.Count -eq 2) "restarts $($script:liveServerRestarts) calls $($script:startCalls.Count)"
  Require ($script:liveEngine -eq 'server') 'gave up after the first death'
  Step-LiveEngine
  Require ($script:liveEngineState -eq 'ready') "state after restart [$($script:liveEngineState)]"
  Require ([object]::ReferenceEquals($t,$script:liveTranscriber)) 'restart replaced the transcriber (would re-transcribe from the start)'
  $script:runners[1].HasExited=$true
  Step-LiveEngine
  Require ($script:liveEngine -eq 'fallback') "engine [$($script:liveEngine)]"
  Require ($null -eq $script:liveTranscriber) 'transcriber kept running in fallback'
  Require ($lblStreamInfo.Text -eq 'Live engine: basic (mas mabagal)') "label [$($lblStreamInfo.Text)]"
 }finally{$srv.Dispose()}
}

Check 'three consecutive failures switch to fallback with the locked language' {
 $srv=New-Object FakeWhisperServer
 try{
  Use-FakePort $srv.Port
  $null=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  $real=$script:liveTranscriber;[void]$real.Stop(0);$real.Dispose()
  $mock=[pscustomobject]@{ConsecutiveFailures=2;LockedLanguage='tl';LanguageLabel='Taglish (tl) auto';LastError='HTTP 500';DelaySeconds=0.0;Stopped=$false}
  $mock|Add-Member ScriptMethod Stop {param($ms)$this.Stopped=$true;return $false};$mock|Add-Member ScriptMethod Dispose {}
  $script:liveTranscriber=$mock
  Step-LiveEngine
  Require ($script:liveEngine -eq 'server') 'two failures already fell back'
  $mock.ConsecutiveFailures=3
  Step-LiveEngine
  Require ($script:liveEngine -eq 'fallback') "engine [$($script:liveEngine)]"
  Require ($mock.Stopped) 'transcriber not stopped'
  Require ($script:liveLockedLanguage -eq 'tl') "locked [$($script:liveLockedLanguage)]"
  Require ($script:runners[0].Killed) 'server not killed on fallback'
 }finally{$srv.Dispose()}
}

Check 'backend gate holds requests until an endpoint is set' {
 $srv=New-Object FakeWhisperServer
 try{
  $srv.InferenceBody='{"text":" kumusta","language":"tagalog"}'
  $gate=[AudioEngine.LiveBackendGate]::new($null)
  $gate.WaitMs=100
  $o=New-Object AudioEngine.InferenceOptions;$pcm=New-Object 'int16[]' 1600
  $r=$gate.Transcribe($pcm,1600,$o);Require (-not $r.Ok) 'no endpoint but Ok'
  $gate.WaitMs=5000
  $ft=[Type]::GetType('System.Func`4').MakeGenericType([int16[]],[int],[AudioEngine.InferenceOptions],[AudioEngine.InferenceResult])
  $call=[Delegate]::CreateDelegate($ft,$gate,'Transcribe')
  $sw=[Diagnostics.Stopwatch]::StartNew();$ar=$call.BeginInvoke($pcm,1600,$o,$null,$null)
  Start-Sleep -Milliseconds 200;Require (-not $ar.IsCompleted) 'did not wait for an endpoint'
  $gate.SetInner((New-Object AudioEngine.WhisperServerClient($srv.Url,5000)))
  $r=$call.EndInvoke($ar)
  Require ($r.Ok -and $r.Text.Trim() -eq 'kumusta') "after SetInner: ok=$($r.Ok) err=$($r.Error)"
  Require ($sw.ElapsedMilliseconds -lt 3000) 'waited too long'
  $gate.Close();$sw.Restart();$r=$gate.Transcribe($pcm,1600,$o)
  Require (-not $r.Ok -and $sw.ElapsedMilliseconds -lt 500) 'closed gate still waits or succeeds'
 }finally{$srv.Dispose()}
}

Check 'feed shows committed lines in ink and the partial in muted gray' {
 $info=New-Object AudioEngine.LiveSessionInfo;$info.StartLocal=[datetime]'2026-12-11 14:21:00';$info.Model='small';$info.LanguageLabel='auto-detecting';$info.Engine='server';$info.MasterWav='';$info.FinalTranscript=''
 $script:liveStore=New-Object AudioEngine.LiveStore((New-SessionDir),$info,'')
 $script:liveEngine='server';$script:liveEngineState='ready'
 $txtLiveFeed.Clear();Reset-LiveFeed
 Add-Line $txtLiveFeed 'Session started'
 foreach($i in 1..2){$l=New-Object AudioEngine.LiveLine;$l.StartSample=$i*16000;$l.WallClock=$info.StartLocal.AddSeconds($i);$l.Text="line $i";$script:liveStore.Commit($l)}
 $script:liveStore.SetPartial('ongoing words')
 Update-LiveFeed
 $lines=$txtLiveFeed.Text -split "`n"
 Require ($lines[1] -eq '[14:21:01]  line 1' -and $lines[2] -eq '[14:21:02]  line 2') ("committed lines: "+($lines -join '|'))
 Require ($lines[-1] -match 'ongoing words$') ("partial not last: "+($lines -join '|'))
 $at=$txtLiveFeed.Text.LastIndexOf('ongoing');$txtLiveFeed.Select($at,1)
 Require ($txtLiveFeed.SelectionColor.ToArgb() -eq $Theme.InkMuted.ToArgb()) "partial colour $($txtLiveFeed.SelectionColor)"
 $at=$txtLiveFeed.Text.IndexOf('line 2');$txtLiveFeed.Select($at,1)
 Require ($txtLiveFeed.SelectionColor.ToArgb() -eq $Theme.Ink.ToArgb()) "committed colour $($txtLiveFeed.SelectionColor)"
 $l=New-Object AudioEngine.LiveLine;$l.StartSample=48000;$l.WallClock=$info.StartLocal.AddSeconds(3);$l.Text='line 3';$script:liveStore.Commit($l)
 $script:liveStore.SetPartial('next words')
 Update-LiveFeed
 $text=$txtLiveFeed.Text
 Require ($text -notmatch 'ongoing words') 'old partial left behind'
 Require (([regex]::Matches($text,'line 3')).Count -eq 1) 'line 3 not rendered exactly once'
 Require ($text.TrimEnd() -match 'next words$') 'new partial not last'
 Add-Line $txtLiveFeed '[warning] status'
 $text=$txtLiveFeed.Text
 Require ($text -notmatch 'next words') 'partial not cleared before a status line'
 Require ($text.TrimEnd() -match '\[warning\] status$') 'status line not last'
 $script:liveStore.SetPartial('again');Update-LiveFeed
 Require ($txtLiveFeed.Text.TrimEnd() -match 'again$') 'partial not redrawn after a status line'
 Require ($lblStreamInfo.Text -match ('^'+$bullet+' server '+$dot+' lang: auto-detecting '+$dot+' delay ~\d+ s$')) "label [$($lblStreamInfo.Text)]"
}

Check 'delay colours follow the thresholds' {
 Require ((Get-LiveDelayColor 5).ToArgb() -eq $Theme.InkMuted.ToArgb()) '5 s'
 Require ((Get-LiveDelayColor 5.5).ToArgb() -eq $Theme.Amber.ToArgb()) '5.5 s'
 Require ((Get-LiveDelayColor 15).ToArgb() -eq $Theme.Amber.ToArgb()) '15 s'
 Require ((Get-LiveDelayColor 15.5).ToArgb() -eq $Theme.Danger.ToArgb()) '15.5 s'
}

Check 'undrained note names the last live line' {
 $info=New-Object AudioEngine.LiveSessionInfo;$info.StartLocal=[datetime]'2026-12-11 14:21:00';$info.Model='small';$info.LanguageLabel='x';$info.Engine='server';$info.MasterWav='';$info.FinalTranscript=''
 $store=New-Object AudioEngine.LiveStore((New-SessionDir),$info,'')
 try{
  Require ((Get-LiveEndNote $store) -ceq 'Natapos ang live transcript sa 14:21:00; nasa final transcript ang kabuuan.') "empty [$(Get-LiveEndNote $store)]"
  $l=New-Object AudioEngine.LiveLine;$l.StartSample=16000*75;$l.WallClock=$info.StartLocal.AddSeconds(75);$l.Text='x';$store.Commit($l)
  Require ((Get-LiveEndNote $store) -ceq 'Natapos ang live transcript sa 14:22:15; nasa final transcript ang kabuuan.') "with line [$(Get-LiveEndNote $store)]"
 }finally{$store.Dispose()}
}

Check 'record handler wires the engine in spec 5.3 order' {
 $src=$source
 Require ($src.Contains('$txtLiveFeed = New-Object System.Windows.Forms.RichTextBox')) 'feed is not a RichTextBox'
 $start=$src.IndexOf('$btnRecord.Add_Click(');Require ($start -gt 0) 'record handler not found'
 $stop=$src.IndexOf('# ---------------- stop ----------------',$start);Require ($stop -gt $start) 'stop marker not found'
 $startPart=$src.Substring($start,$stop-$start)
 Require ($startPart.IndexOf('StartRecording(') -lt $startPart.IndexOf('Start-LiveEngine ')) 'engine not started after capture'
 Require ($startPart.Contains('_live')) 'session folder name missing'
 $order=@('[AudioEngine.CoreAudio]::StopRecording()','Stop-LiveEngine -DrainMs 10000','Get-LiveEndNote','Running final pass','.Finish($finalTranscriptPath')
 $last=$stop
 foreach($o in $order){$i=$src.IndexOf($o,$last);Require ($i -gt $last) "out of order or missing: $o";$last=$i}
 $closing=$src.Substring($src.IndexOf('$form.Add_FormClosing('))
 Require ($closing.IndexOf('Stop-LiveEngine') -gt 0 -and $closing.IndexOf('Stop-LiveEngine') -lt $closing.IndexOf('Stop-Children')) 'FormClosing does not stop the live engine before Stop-Children'
}

$form.Dispose()
Check 'language combo offers the eight modes and file combo is unchanged' {
 $src=$source
 Require ($src.Contains("@('Auto detect (lock)', 'Taglish (Tagalog + English)', 'Filipino / Tagalog', 'English', 'Spanish', 'Japanese', 'Chinese', 'Korean')")) 'live language items wrong'
 Require ($src.Contains("$cmbLang.Add_SelectedIndexChanged(")) 'combo change not wired'
 Require ($src.Contains("$script:LangCodes = @('auto', 'taglish', 'tl', 'en', 'es', 'ja', 'zh', 'ko')")) 'LangCodes not defined in item order'
 Require ($src.Contains('$script:Settings.Language       = Get-LangCode $cmbLang')) 'language not saved on close'
}
Check 'changing the language combo drives the live transcriber, else the fallback path' {
 $cmbLang=New-Object Windows.Forms.ComboBox;[void]$cmbLang.Items.AddRange(@('Auto detect (lock)','Taglish (Tagalog + English)','Filipino / Tagalog','English'))
 $script:modeCalls=New-Object Collections.ArrayList
 $fake=New-Object psobject;$fake|Add-Member ScriptMethod SetLanguageMode {param($m)[void]$script:modeCalls.Add($m)}
 $script:liveModel=$model;$script:liveTranscriber=$fake;$script:liveEngine='server'
 $cmbLang.SelectedIndex=1;Update-LiveLanguage
 $cmbLang.SelectedIndex=3;Update-LiveLanguage
 Require (($script:modeCalls -join ',') -eq 'taglish,en') "calls: $($script:modeCalls -join ',')"
 $script:modeCalls.Clear();$script:liveTranscriber=$null;$script:liveEngine='fallback';$script:liveLockedLanguage='tl'
 $cmbLang.SelectedIndex=3;Update-LiveLanguage
 Require ($script:modeCalls.Count -eq 0) 'SetLanguageMode called without a transcriber'
 Require ($null -eq $script:liveLockedLanguage) 'fallback kept the old lock'
 Require ((Get-FinalPassLanguage -Model $model -Locked $script:liveLockedLanguage -Selected (Get-LangCode $cmbLang)) -eq 'en') 'chunk path language not updated'
 $script:liveLockedLanguage=$null
}

Check 'language survives a model refresh and is restored once at startup' {
 $cmbLang=New-Object Windows.Forms.ComboBox;[void]$cmbLang.Items.AddRange(@('Auto detect (lock)','Taglish (Tagalog + English)','Filipino / Tagalog','English'))
 $script:LangCodes=@('auto','taglish','tl','en')
 $cmbLiveModel=New-Object Windows.Forms.ComboBox;$cmbFinalModel=New-Object Windows.Forms.ComboBox;$cmbModel=New-Object Windows.Forms.ComboBox
 $script:Settings=@{Language='taglish';LiveModel='';FinalModel='';FileModel=''}
 $script:ModelCatalog=@()   # empty catalog: Update-ModelCombos returns early
 Restore-LanguageSelection
 Require ((Get-LangCode $cmbLang) -eq 'taglish') 'saved taglish not restored at startup'
 $script:modeCalls=New-Object Collections.ArrayList
 $fake=New-Object psobject;$fake|Add-Member ScriptMethod SetLanguageMode {param($m)[void]$script:modeCalls.Add($m)}
 $script:liveTranscriber=$fake;$script:liveModel=$model;$script:recordingSessionActive=$true
 $cmbLang.Add_SelectedIndexChanged({ if ($script:recordingSessionActive) { Update-LiveLanguage } })
 $cmbLang.SelectedIndex=3
 Require (($script:modeCalls -join ',') -eq 'en') "user change not applied: $($script:modeCalls -join ',')"
 $script:modeCalls.Clear()
 foreach($cat in @(@(),@($model))){ $script:ModelCatalog=$cat; Update-ModelCombos }
 Require ((Get-LangCode $cmbLang) -eq 'en') 'refresh reverted the language selection'
 Require ($script:modeCalls.Count -eq 0) 'refresh changed the live language'
 $script:recordingSessionActive=$false;$script:liveTranscriber=$null
}

Write-Output "LIVE UI RESULT $script:pass passed, $script:fail failed"
if($script:fail){exit 1}
