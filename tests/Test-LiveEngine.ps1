$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$source=[IO.File]::ReadAllText((Join-Path $root 'resources\Transcriber-UI.ps1'))
$match=[regex]::Match($source,"Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
Add-Type -TypeDefinition $match.Groups[1].Value
$type=[AudioEngine.CoreAudio];$flags=[Reflection.BindingFlags]'Static,NonPublic'
function Set-Field($name,$value){$type.GetField($name,$flags).SetValue($null,$value)}
function Get-Field($name){$type.GetField($name,$flags).GetValue($null)}
$pass=0;$fail=0
function Check($name,[scriptblock]$body){try{Reset-Audio;&$body;$script:pass++;"PASS $name"}catch{$script:fail++;"FAIL $name : $($_.Exception.Message)"}finally{Close-Wav}}
$fixture=Join-Path $root ('test-results\live-engine-'+[guid]::NewGuid().ToString('N'));[void][IO.Directory]::CreateDirectory($fixture)
function Close-Wav{$w=Get-Field '_wav';if($w){try{$w.Dispose()}catch{}};Set-Field '_wav' $null;Set-Field '_wavPath' ''}
function Reset-Audio{
 Close-Wav
 Set-Field '_totalSamples' ([long]0);Set-Field '_lastExportEnd' ([long]0);Set-Field '_dataBytes' ([long]0)
 [Array]::Clear((Get-Field '_tail'),0,(Get-Field '_tail').Length)
}
function Open-Wav($name){
 $path=Join-Path $fixture $name
 $wav=New-Object IO.FileStream($path,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::Read,65536)
 $wav.Write((New-Object byte[] 44),0,44)
 Set-Field '_wav' $wav;Set-Field '_wavPath' $path;Set-Field '_dataBytes' ([long]0)
 $path
}
function Write-Ramp($seconds,$mod=30000){
 $write=$type.GetMethod('WriteSamples',$flags);$n=16000*$seconds;$done=0
 while($done -lt $n){$c=[Math]::Min(16000,$n-$done);$b=New-Object 'int16[]' $c;for($i=0;$i -lt $c;$i++){$b[$i]=[int16](($done+$i)%$mod)};[void]$write.Invoke($null,[object[]]@(,[int16[]]$b)+@([int]$c));$done+=$c}
}
Check 'ring read returns exact samples without consuming' {
 [void](Open-Wav 'ring.wav');Write-Ramp 3
 $buf=New-Object 'int16[]' 8000
 if([AudioEngine.CoreAudio]::ReadSamples(16000,$buf,8000) -ne 8000){throw 'count'}
 if($buf[0] -ne 16000 -or $buf[7999] -ne 23999){throw 'data'}
 $buf2=New-Object 'int16[]' 8000
 if([AudioEngine.CoreAudio]::ReadSamples(16000,$buf2,8000) -ne 8000 -or $buf2[0] -ne 16000){throw 'second read differs'}
 if(-not [AudioEngine.CoreAudio]::ExportRecentChunk((Join-Path $fixture 'chunk.wav'),8)){throw 'ExportRecentChunk consumed'}
}
Check 'read beyond ring falls back to master WAV' {
 [void](Open-Wav 'long.wav');Write-Ramp 130 30011
 $buf=New-Object 'int16[]' 100
 if([AudioEngine.CoreAudio]::ReadSamples(0,$buf,100) -ne 100){throw 'count'}
 if($buf[5] -ne 5 -or $buf[99] -ne 99){throw 'data'}
 if([AudioEngine.CoreAudio]::ReadSamples(40000,$buf,100) -ne 100 -or $buf[0] -ne (40000%30011)){throw 'data at 40000 (ring would give a different value)'}
}
Check 'read straddling the ring edge while live' {
 [void](Open-Wav 'edge.wav');Write-Ramp 130 30011
 $edge=[AudioEngine.CoreAudio]::RecordedSamples-(Get-Field '_tail').Length
 $buf=New-Object 'int16[]' 200
 if([AudioEngine.CoreAudio]::ReadSamples($edge-100,$buf,200) -ne 200){throw 'count'}
 for($i=0;$i -lt 200;$i++){if($buf[$i] -ne (($edge-100+$i)%30011)){throw "sample $i"}}
}
Check 'read after WAV finalization still works' {
 $path=Open-Wav 'final.wav';Write-Ramp 130 30011
 $w=Get-Field '_wav';$w.Flush();$w.Dispose();Set-Field '_wav' $null
 $buf=New-Object 'int16[]' 100
 if([AudioEngine.CoreAudio]::ReadSamples(40000,$buf,100) -ne 100 -or $buf[0] -ne (40000%30011) -or $buf[99] -ne (40099%30011)){throw 'data'}
}
Check 'read at end returns zero' {
 [void](Open-Wav 'end.wav');Write-Ramp 1
 $buf=New-Object 'int16[]' 10
 if([AudioEngine.CoreAudio]::ReadSamples([AudioEngine.CoreAudio]::RecordedSamples,$buf,10) -ne 0){throw 'not zero'}
}
Check 'read with no recording returns -1' {
 $buf=New-Object 'int16[]' 10
 if([AudioEngine.CoreAudio]::ReadSamples(0,$buf,10) -ne -1){throw 'not -1'}
}
Check 'snapshot range is a valid WAV while recording' {
 [void](Open-Wav 'snap.wav');Write-Ramp 3
 $p=Join-Path $fixture 'range.wav'
 if(-not [AudioEngine.CoreAudio]::SnapshotRange(16000,48000,$p)){throw 'returned false'}
 $b=[IO.File]::ReadAllBytes($p)
 if($b.Length -ne 44+64000){throw "length $($b.Length)"}
 if([Text.Encoding]::ASCII.GetString($b,0,4) -ne 'RIFF'){throw 'no RIFF'}
 if([BitConverter]::ToInt32($b,40) -ne 64000){throw 'data size'}
 if([BitConverter]::ToInt16($b,44) -ne 16000){throw 'first sample'}
 $w=Get-Field '_wav';if(-not $w -or -not $w.CanWrite){throw 'wav not writable'}
 Write-Ramp 1
}
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
public static class SegAudio
{
    public static short[] Tone(double sec, double amp) { int n = (int)(sec * 16000); short[] b = new short[n]; for (int i = 0; i < n; i++) b[i] = (short)(amp * 32767 * Math.Sin(2 * Math.PI * 440 * i / 16000.0)); return b; }
    public static short[] Silence(double sec) { return new short[(int)(sec * 16000)]; }
    public static short[] Noise(double sec, double rms, int seed) { Random r = new Random(seed); int n = (int)(sec * 16000); short[] b = new short[n]; double a = rms * Math.Sqrt(3.0) * 32768; for (int i = 0; i < n; i++) b[i] = (short)((r.NextDouble() * 2 - 1) * a); return b; }
    public static short[] Concat(params short[][] parts) { int n = 0; foreach (short[] p in parts) n += p.Length; short[] o = new short[n]; int k = 0; foreach (short[] p in parts) { Array.Copy(p, 0, o, k, p.Length); k += p.Length; } return o; }
    public static void Dip(short[] b, double fromSec, double toSec, double amp) { for (int i = (int)(fromSec * 16000); i < (int)(toSec * 16000); i++) b[i] = (short)(amp * 32767 * Math.Sin(2 * Math.PI * 440 * i / 16000.0)); }
}
'@
function New-Seg{New-Object AudioEngine.UtteranceSegmenter(600,15000)}
function Feed-All($s,[int16[]]$a,$chunkMax,$seed){
 $ev=New-Object System.Collections.Generic.List[object];$r=New-Object Random($seed);$pos=0
 while($pos -lt $a.Length){$c=if($chunkMax -le 0){$a.Length-$pos}else{[Math]::Min($a.Length-$pos,$r.Next(1,$chunkMax+1))}
  $t=New-Object 'int16[]' $c;[Array]::Copy($a,$pos,$t,0,$c);foreach($e in $s.Feed($t,$c)){$ev.Add($e)};$pos+=$c}
 ,$ev.ToArray()
}
Check 'segmenter: tone then pause commits once' {
 $s=New-Seg;$ev=Feed-All $s ([SegAudio]::Concat([SegAudio]::Tone(2,0.3),[SegAudio]::Silence(1))) 0 1
 if($ev.Count -ne 2 -or $ev[0].Kind -ne 'Start' -or $ev[1].Kind -ne 'Commit'){throw "events $($ev.Count)"}
 if($ev[1].FromSample -ne 0){throw "from $($ev[1].FromSample)"}
 if($ev[1].ToSample -lt 32000 -or $ev[1].ToSample -gt 36800){throw "to $($ev[1].ToSample)"}
 if($ev[1].Forced){throw 'forced'}
 if($s.OpenFrom -ne -1){throw 'still open'}
}
Check 'segmenter: silence only yields nothing' {
 $ev=Feed-All (New-Seg) ([SegAudio]::Silence(10)) 0 1
 if($ev.Count -ne 0){throw "events $($ev.Count)"}
}
Check 'segmenter: speech over steady noise is detected' {
 $a=[SegAudio]::Concat([SegAudio]::Noise(3,0.003,7),[SegAudio]::Tone(2,0.3),[SegAudio]::Noise(1,0.003,8))
 $ev=Feed-All (New-Seg) $a 0 1;$c=@($ev|?{$_.Kind -eq 'Commit'})
 if($c.Count -ne 1){throw "commits $($c.Count)"}
 if($c[0].FromSample -lt 2.7*16000 -or $c[0].FromSample -gt 3.0*16000){throw "from $($c[0].FromSample)"}
}
Check 'segmenter: long speech is force-cut at the quietest frame' {
 $a=[SegAudio]::Tone(20,0.3);[SegAudio]::Dip($a,13.97,14.03,0.02)
 $ev=Feed-All (New-Seg) $a 0 1;$c=@($ev|?{$_.Kind -eq 'Commit'})
 if(-not $c[0].Forced){throw 'not forced'}
 if([Math]::Abs($c[0].ToSample-224000) -gt 480){throw "to $($c[0].ToSample)"}
 $st=@($ev|?{$_.Kind -eq 'Start'});if($st.Count -lt 2 -or $st[1].FromSample -ne $c[0].ToSample){throw 'next start mismatch'}
}
Check 'segmenter: commits never overlap and cover all speech' {
 $parts=@();for($i=0;$i -lt 10;$i++){$parts+=,[SegAudio]::Tone(1.5,0.3);$parts+=,[SegAudio]::Silence(0.8)}
 $a=[SegAudio]::Concat([int16[][]]$parts);$s=New-Seg
 $ev=Feed-All $s $a 2000 42;$c=@($ev|?{$_.Kind -eq 'Commit'})
 if($c.Count -ne 10){throw "commits $($c.Count)"}
 for($i=1;$i -lt $c.Count;$i++){if($c[$i].FromSample -lt $c[$i-1].ToSample){throw "overlap at $i"}}
 for($i=0;$i -lt 10;$i++){$f=[long]($i*2.3*16000);$t=[long]($f+1.5*16000)
  $ok=@($c|?{$_.FromSample -le $f -and $_.ToSample -ge $t}).Count;if($ok -ne 1){throw "tone $i not covered"}}
}
Check 'segmenter: flush commits open utterance' {
 $s=New-Seg;$ev=Feed-All $s ([SegAudio]::Tone(3,0.3)) 0 1
 $e=$s.Flush();if(-not $e -or $e.Kind -ne 'Commit' -or $e.ToSample -ne $s.Position -or $s.Position -ne 48000){throw 'flush'}
 if($s.Flush()){throw 'second flush not null'}
}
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
Check 'parses real server response' {
 $json=[IO.File]::ReadAllText((Join-Path $root 'tests\fixtures\whisper-server\verbose-tl.json'))
 $t=[AudioEngine.MiniJson]::ReadTopLevelString($json,'text');if([string]::IsNullOrWhiteSpace($t)){throw 'no text'}
 $l=[AudioEngine.MiniJson]::ReadTopLevelString($json,'language')
 if([AudioEngine.LangCodes]::FromWhisperName($l) -ne 'tl'){throw "lang $l"}
 if([AudioEngine.MiniJson]::ReadTopLevelString($json,'nope') -ne $null){throw 'absent not null'}
}
Check 'json unicode escapes' {
 $json='{"segments":[{"text":"x"}],"text":"ma\u00f1ana \"q\"","language":"spanish"}'
 $t=[AudioEngine.MiniJson]::ReadTopLevelString($json,'text')
 if($t -ne ('ma'+[char]0xF1+'ana "q"')){throw "text [$t]"}
 if([AudioEngine.LangCodes]::FromWhisperName('spanish') -ne 'es'){throw 'es'}
 foreach($p in @(@('english','en'),@('filipino','tl'),@('japanese','ja'),@('chinese','zh'),@('korean','ko'),@('TL','tl'),@('klingon','klingon'))){if([AudioEngine.LangCodes]::FromWhisperName($p[0]) -ne $p[1]){throw "map $($p[0])"}}
 if([AudioEngine.LangCodes]::FromWhisperName('') -ne $null -or [AudioEngine.LangCodes]::FromWhisperName($null) -ne $null){throw 'null'}
}
Check 'client posts expected fields' {
 $srv=New-Object FakeWhisperServer;try{
  $srv.InferenceBody='{"text":" hola","language":"spanish"}'
  $c=New-Object AudioEngine.WhisperServerClient($srv.Url,5000)
  $o=New-Object AudioEngine.InferenceOptions;$o.Language='tl';$o.AudioCtx=564;$o.Prompt='Kumusta ang ma'+[char]0xF1+'ana'
  $pcm=New-Object 'int16[]' 1600
  $r=$c.Transcribe($pcm,1600,$o)
  if(-not $r.Ok){throw "not ok: $($r.Error)"}
  if($r.Text.Trim() -ne 'hola' -or $r.LanguageCode -ne 'es'){throw "result [$($r.Text)] [$($r.LanguageCode)]"}
  $b=$srv.LastBody
  foreach($pat in 'name="language"\r\n\r\ntl\r\n','name="audio_ctx"\r\n\r\n564\r\n','name="vad"\r\n\r\ntrue\r\n','name="response_format"\r\n\r\nverbose_json','name="suppress_nst"\r\n\r\ntrue','name="prompt"'){if($b -notmatch $pat){throw "missing $pat"}}
  if($b -notmatch 'name="file"; filename="[^"]*"\r\n[^\r]*\r\n\r\nRIFF'){throw 'file part not RIFF'}
  $u=[Text.Encoding]::UTF8.GetString([Text.Encoding]::GetEncoding(28591).GetBytes($b));if(-not $u.Contains('ma'+[char]0xF1+'ana')){throw 'prompt not utf8'}
  $o.Prompt='';$o.Vad=$false;[void]$c.Transcribe($pcm,1600,$o)
  if($srv.LastBody -match 'name="prompt"'){throw 'empty prompt sent'}
  if($srv.LastBody -notmatch 'name="vad"\r\n\r\nfalse'){throw 'vad false'}
 }finally{$srv.Dispose()}
}
Check 'client reports timeout' {
 $srv=New-Object FakeWhisperServer;try{
  $srv.DelayMs=3000;$srv.InferenceBody='{"text":"x","language":"english"}'
  $c=New-Object AudioEngine.WhisperServerClient($srv.Url,1000)
  $o=New-Object AudioEngine.InferenceOptions;$o.Language='auto'
  $r=$c.Transcribe((New-Object 'int16[]' 1600),1600,$o)
  if($r.Ok){throw 'should fail'};if([string]::IsNullOrEmpty($r.Error)){throw 'no error'}
  $dead=New-Object AudioEngine.WhisperServerClient('http://127.0.0.1:1',1000)
  $r2=$dead.Transcribe((New-Object 'int16[]' 1600),1600,$o);if($r2.Ok -or -not $r2.Error){throw 'refused'}
 }finally{$srv.Dispose()}
}
Check 'health check' {
 $srv=New-Object FakeWhisperServer;try{
  $c=New-Object AudioEngine.WhisperServerClient($srv.Url,1000)
  if(-not $c.IsHealthy(500)){throw 'expected healthy'}
  $srv.HealthStatus=503;if($c.IsHealthy(500)){throw 'expected unhealthy'}
 }finally{$srv.Dispose()}
}
Check 'non-200 replies do not leak connections' {
 $srv=New-Object FakeWhisperServer;try{
  $srv.InferenceStatus=500;$srv.HealthStatus=503
  $c=New-Object AudioEngine.WhisperServerClient($srv.Url,2000)
  $o=New-Object AudioEngine.InferenceOptions;$o.Language='auto'
  for($i=0;$i -lt 6;$i++){
   $r=$c.Transcribe((New-Object 'int16[]' 1600),1600,$o)
   if($r.Ok -or $r.Error -ne 'HTTP 500'){throw "call $i : ok=$($r.Ok) err=$($r.Error)"}
   if($r.ElapsedMs -gt 1000){throw "call $i slow $($r.ElapsedMs)"}
  }
  $sw=[Diagnostics.Stopwatch]::StartNew()
  for($i=0;$i -lt 6;$i++){if($c.IsHealthy(2000)){throw 'healthy on 503'}}
  if($sw.ElapsedMilliseconds -gt 1500){throw "health slow $($sw.ElapsedMilliseconds)"}
 }finally{$srv.Dispose()}
}
Check 'post does not wait for 100-continue' {
 $srv=New-Object FakeWhisperServer;try{
  $srv.InferenceBody='{"text":"x","language":"english"}'
  $c=New-Object AudioEngine.WhisperServerClient($srv.Url,5000)
  $o=New-Object AudioEngine.InferenceOptions;$o.Language='auto'
  [void]$c.Transcribe((New-Object 'int16[]' 1600),1600,$o)
  $r=$c.Transcribe((New-Object 'int16[]' 1600),1600,$o)
  if(-not $r.Ok -or $r.ElapsedMs -ge 300){throw "ok=$($r.Ok) ms=$($r.ElapsedMs)"}
 }finally{$srv.Dispose()}
}

Add-Type -TypeDefinition 'namespace AudioEngine { public class LiveStatusProbe { public volatile bool Value; } }'

$liveFx=Join-Path $root 'tests\fixtures\live-session'
$enc=New-Object Text.UTF8Encoding($false)
$dash=[string][char]0x2014
function New-LiveInfo{$i=New-Object AudioEngine.LiveSessionInfo;$i.StartLocal=[datetime]'2026-12-11 14:21:00';$i.Model='small';$i.LanguageLabel='Taglish (tl)';$i.Engine='whisper-server';$i.MasterWav='C:\rec\master.wav';$i.FinalTranscript='';$i}
function Read-FixtureLines{
 $out=New-Object 'System.Collections.Generic.List[AudioEngine.LiveLine]'
 foreach($l in [IO.File]::ReadAllText((Join-Path $liveFx 'transcript.md'),$enc).Split("`n")){
  $m=[regex]::Match($l,'^\[(\d\d:\d\d:\d\d)\] (.*)$');if(-not $m.Success){continue}
  $x=New-Object AudioEngine.LiveLine;$x.WallClock=[datetime]::ParseExact('2026-12-11 '+$m.Groups[1].Value,'yyyy-MM-dd HH:mm:ss',[Globalization.CultureInfo]::InvariantCulture);$x.Text=$m.Groups[2].Value;$x.Lang='tl';$out.Add($x)
 }
 ,$out.ToArray()
}
$liveNow=[datetime]'2026-12-11 14:41:05';$livePartial='so ang tanong ko lang is kung'
function Test-Golden($minutes,$file){
 $lines=Read-FixtureLines
 $got=[AudioEngine.LiveFormat]::ForAi((New-LiveInfo),$lines,$livePartial,$minutes,$liveNow)
 $want=[IO.File]::ReadAllText((Join-Path $liveFx $file),$enc)
 if($got -ne $want){throw "mismatch vs $file`n--- got`n$got`n--- want`n$want"}
 $gb=$enc.GetBytes($got);$wb=[IO.File]::ReadAllBytes((Join-Path $liveFx $file))
 if($gb.Length -ne $wb.Length){throw 'byte length'}
 if($got.Contains("`r")){throw 'CR in output'};if(-not $got.EndsWith("`n") -or $got.EndsWith("`n`n")){throw 'trailing newline'}
}
Check 'format last 5 minutes matches golden' { if((Read-FixtureLines).Count -lt 30){throw 'fixture too small'};Test-Golden 5 'expected-last5.md' }
Check 'format whole meeting matches golden' { Test-Golden 0 'expected-all.md' }
Check 'empty session says wala pang nasasabi' {
 $got=[AudioEngine.LiveFormat]::ForAi((New-LiveInfo),(New-Object 'AudioEngine.LiveLine[]' 0),'',0,$liveNow)
 if(-not $got.Contains("(wala pang nasasabi)`n")){throw $got}
 $i=New-LiveInfo;$i.Finished=$true;$i.FinalTranscript='C:\x\final.txt'
 $g2=[AudioEngine.LiveFormat]::ForAi($i,(New-Object 'AudioEngine.LiveLine[]' 0),'',15,$liveNow)
 if(-not $g2.Contains('huling 15 min') -or -not $g2.EndsWith("Status: tapos na ang recording $dash final transcript: C:\x\final.txt`n")){throw $g2}
}
Check 'json escaping' {
 $j=[AudioEngine.LiveFormat]::Json("a`"b\c`n`r`t"+[char]1+[char]0x00f1)
 if($j -ne ('"a\"b\\c\n\r\t\u0001'+[char]0x00f1+'"')){throw $j}
}
function New-Store($name){
 $d=Join-Path $fixture $name;$ptr=Join-Path $fixture "$name-pointer\current-session.json"
 $s=New-Object AudioEngine.LiveStore($d,(New-LiveInfo),$ptr);,@($s,$d,$ptr)
}
Check 'commit appends and survives reopen' {
 $r=New-Store 'commit';$s=$r[0];$d=$r[1]
 try{
  foreach($n in 1..3){$l=New-Object AudioEngine.LiveLine;$l.WallClock=[datetime]"2026-12-11 14:2$n`:00";$l.Text="line $n";$s.Commit($l)}
  $fs=New-Object IO.FileStream((Join-Path $d 'transcript.md'),'Open','Read','ReadWrite')
  $txt=(New-Object IO.StreamReader($fs,$enc)).ReadToEnd();$fs.Dispose()
  $want="# Live transcript $dash 2026-12-11 14:21`nModel: small $([char]0xB7) Engine: whisper-server`n`n[14:21:00] line 1`n[14:22:00] line 2`n[14:23:00] line 3`n"
  if($txt -ne $want){throw $txt}
  if($txt[0] -eq [char]0xFEFF){throw 'BOM'}
  if($s.Lines().Count -ne 3 -or $s.Version -lt 3){throw 'state'}
 }finally{$s.Dispose()}
}
Check 'status json is atomic and parseable' {
 [AudioEngine.LiveStore]::MinStatusIntervalMs=0
 $r=New-Store 'status';$s=$r[0];$d=$r[1];$sp=Join-Path $d 'status.json'
 try{
  $weird="q`"uo\te`nnew ni$([char]0xF1)a"
  $s.SetPartial($weird)
  $st=New-Object AudioEngine.LiveStatusProbe
  $reader=[powershell]::Create();[void]$reader.AddScript({param($p,$stop)
   $ok=0;$bad=0
   while(-not $stop.Value){
    try{$fs=New-Object IO.FileStream($p,'Open','Read',[IO.FileShare]'ReadWrite,Delete');$t=(New-Object IO.StreamReader($fs,[Text.Encoding]::UTF8)).ReadToEnd();$fs.Dispose();[void]($t|ConvertFrom-Json -ErrorAction Stop);$ok++}
    catch [System.IO.IOException]{}catch{$bad++}
   }
   "$ok,$bad"
  }).AddArgument($sp).AddArgument($st)
  $h=$reader.BeginInvoke()
  foreach($i in 1..200){$s.UpdateStatus($i/10.0,'',$true)}
  $st.Value=$true;$res=$reader.EndInvoke($h);$reader.Dispose()
  $ok,$bad=($res[0] -split ',')
  if([int]$bad -ne 0 -or [int]$ok -lt 1){throw "parse failures bad=$bad ok=$ok"}
  $j=[IO.File]::ReadAllText($sp,$enc)|ConvertFrom-Json
  if($j.partial -ne $weird.Replace("`n",' ')){throw "partial $($j.partial)"}
  if([double]$j.delaySeconds -ne 20.0 -or $j.recording -ne $true -or $j.finished -ne $false){throw 'fields'}
  $keys=([IO.File]::ReadAllText($sp,$enc)|ConvertFrom-Json).PSObject.Properties.Name -join ','
  if($keys -ne 'sessionStart,recording,finished,language,languageLocked,model,engine,delaySeconds,partial,latestSnapshot,masterWav,finalTranscript,transcriptPath,updated'){throw $keys}
 }finally{$s.Dispose();[AudioEngine.LiveStore]::MinStatusIntervalMs=1000}
}
Check 'pointer file tracks session' {
 $r=New-Store 'ptr';$s=$r[0];$ptr=$r[2]
 try{
  $p=[IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json
  if($p.status -ne 'recording' -or $p.sessionDir -ne $r[1]){throw 'recording'}
  $s.Finish('C:\x\final.txt','done')
  $p=[IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json
  if($p.status -ne 'finished'){throw 'finished'}
  $fs=New-Object IO.FileStream((Join-Path $r[1] 'transcript.md'),'Open','Read','ReadWrite');$txt=(New-Object IO.StreamReader($fs,$enc)).ReadToEnd();$fs.Dispose()
  if(-not $txt.Contains('C:\x\final.txt')){throw 'closing line'}
  $j=[IO.File]::ReadAllText((Join-Path $r[1] 'status.json'),$enc)|ConvertFrom-Json
  if($j.finished -ne $true -or $j.recording -ne $false){throw 'status'}
 }finally{$s.Dispose()}
}
Check 'fixture status.json matches store schema' {
 $j=[IO.File]::ReadAllText((Join-Path $liveFx 'status.json'),$enc)|ConvertFrom-Json
 $keys=$j.PSObject.Properties.Name -join ','
 if($keys -ne 'sessionStart,recording,finished,language,languageLocked,model,engine,delaySeconds,partial,latestSnapshot,masterWav,finalTranscript,transcriptPath,updated'){throw $keys}
 foreach($f in 'transcript.md','status.json','expected-last5.md','expected-all.md'){$b=[IO.File]::ReadAllBytes((Join-Path $liveFx $f));if($b[0] -eq 0xEF){throw "BOM in $f"};if($b -contains 13){throw "CR in $f"}}
}
Check 'window with lines but none inside says walang bagong nasabi' {
 $l=New-Object AudioEngine.LiveLine;$l.WallClock=[datetime]'2026-12-11 14:21:12';$l.Text='x'
 $got=[AudioEngine.LiveFormat]::ForAi((New-LiveInfo),[AudioEngine.LiveLine[]]@($l),'',5,$liveNow)
 if(-not $got.EndsWith("(walang bagong nasabi sa huling 5 min)`n")){throw $got}
}
Check 'line exactly at the cutoff is included' {
 $got=[AudioEngine.LiveFormat]::ForAi((New-LiveInfo),(Read-FixtureLines),'',5,$liveNow)
 if(-not $got.Contains('[14:36:05] Eksaktong') -or $got.Contains('[14:36:02]')){throw 'cutoff'}
}
Check 'finish is repeatable and freezes the store' {
 $r=New-Store 'fin';$s=$r[0];$d=$r[1]
 try{
  $l=New-Object AudioEngine.LiveLine;$l.WallClock=[datetime]'2026-12-11 14:22:00.750';$l.Text='one';$s.Commit($l)
  if($s.Lines()[0].WallClock.Millisecond -ne 0){throw 'not truncated'}
  $s.SetPartial("  par`r`ntial ");if($s.Partial -ne 'par  tial'){throw "partial '$($s.Partial)'"}
  $s.Finish($null,'drain incomplete');$s.Finish('C:\x\final.txt',$null)
  $v=$s.Version;$tp=Join-Path $d 'transcript.md'
  $before=(New-Object IO.StreamReader((New-Object IO.FileStream($tp,'Open','Read','ReadWrite')),$enc)).ReadToEnd()
  $l2=New-Object AudioEngine.LiveLine;$l2.WallClock=[datetime]'2026-12-11 14:23:00';$l2.Text='late';$s.Commit($l2);$s.SetPartial('late partial')
  $fs=New-Object IO.FileStream($tp,'Open','Read','ReadWrite');$after=(New-Object IO.StreamReader($fs,$enc)).ReadToEnd();$fs.Dispose()
  if($after -ne $before){throw 'file changed after finish'}
  if($s.Lines().Count -ne 1 -or $s.Partial -ne '' -or $s.Version -ne $v){throw 'state changed after finish'}
  if(([regex]::Matches($after,'--- tapos na ang recording ---')).Count -ne 1){throw 'marker count'}
  if(-not $after.Contains("drain incomplete`nFinal transcript: C:\x\final.txt`n")){throw $after}
  $j=[IO.File]::ReadAllText((Join-Path $d 'status.json'),$enc)|ConvertFrom-Json
  if($j.finalTranscript -ne 'C:\x\final.txt'){throw 'status final'}
 }finally{$s.Dispose()}
}
Check 'store keeps 25000 lines and formats whole meeting under 500 ms' {
 $r=New-Store 'big';$s=$r[0]
 try{
  $t0=[datetime]'2026-12-11 14:21:00'
  foreach($n in 1..25000){$l=New-Object AudioEngine.LiveLine;$l.WallClock=$t0.AddSeconds($n % 3000);$l.Text="line number $n sabi ni Marco";$s.Commit($l)}
  if($s.Lines().Count -ne 25000){throw 'count'}
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $o=[AudioEngine.LiveFormat]::ForAi($s.Info,$s.Lines(),'x',0,$liveNow)
  $sw.Stop()
  if($sw.ElapsedMilliseconds -gt 500){throw "format took $($sw.ElapsedMilliseconds) ms"}
  if(-not $o.Contains('line number 25000')){throw 'content'}
 }finally{$s.Dispose()}
}
"LIVE ENGINE RESULT $pass passed, $fail failed"
if($fail){exit 1}
