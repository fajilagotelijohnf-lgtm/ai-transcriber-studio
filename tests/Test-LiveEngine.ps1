$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$source=[IO.File]::ReadAllText((Join-Path $root 'resources\Transcriber-UI.ps1'))
$match=[regex]::Match($source,"Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
$fixture=Join-Path $root ('test-results\live-engine-'+[guid]::NewGuid().ToString('N'));[void][IO.Directory]::CreateDirectory($fixture)
# Each run deletes its folder at the end; only the loaded test DLL survives. Sweep those leftovers.
foreach($old in @(Get-ChildItem -LiteralPath (Join-Path $root 'test-results') -Directory -Filter 'live-engine-*' -ErrorAction SilentlyContinue)){
 if($old.FullName -ne $fixture -and @(Get-ChildItem -LiteralPath $old.FullName -Recurse -File -ErrorAction SilentlyContinue|Where-Object Extension -ne '.dll').Count -eq 0){Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue}
}
try{
# Compiled to a file (not in memory) so the test fakes below can reference it.
$engineDll=Join-Path $fixture 'AudioEngine.LiveTest.dll'
Add-Type -TypeDefinition $match.Groups[1].Value -OutputAssembly $engineDll
Add-Type -Path $engineDll
$type=[AudioEngine.CoreAudio];$flags=[Reflection.BindingFlags]'Static,NonPublic'
function Set-Field($name,$value){$type.GetField($name,$flags).SetValue($null,$value)}
function Get-Field($name){$type.GetField($name,$flags).GetValue($null)}
$pass=0;$fail=0
function Check($name,[scriptblock]$body){try{Reset-Audio;&$body;$script:pass++;"PASS $name"}catch{$script:fail++;"FAIL $name : $($_.Exception.Message)"}finally{Close-Wav}}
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
function Wait-Clip($job){
 $w=[Diagnostics.Stopwatch]::StartNew()
 while(-not $job.Done -and $w.ElapsedMilliseconds -lt 30000){Start-Sleep -Milliseconds 10}
 if(-not $job.Done){throw 'the clip job never finished'}
}
Check 'range writer streams on a worker and names collide safely' {
 [void](Open-Wav 'rw.wav');Write-Ramp 130
 $dir=Join-Path $fixture 'rw-clips';[void][IO.Directory]::CreateDirectory($dir)
 $j=[AudioEngine.CoreAudio]::BeginWriteRange(16000,16000*130,$dir,'audio_t');Wait-Clip $j
 if(-not $j.Ok){throw "not ok: $($j.Error)"}
 if($j.Path -ne (Join-Path $dir 'audio_t.wav')){throw "path $($j.Path)"}
 if($j.Total -ne 16000*129 -or $j.Written -ne 16000*129){throw "written $($j.Written) of $($j.Total)"}
 $b=[IO.File]::ReadAllBytes($j.Path)
 if($b.Length -ne 44+2*(16000*129)){throw "length $($b.Length)"}
 if([Text.Encoding]::ASCII.GetString($b,0,4) -ne 'RIFF' -or [BitConverter]::ToInt32($b,40) -ne 2*16000*129){throw 'header'}
 if([BitConverter]::ToInt16($b,44) -ne 16000){throw 'first sample'}
 # Byte-identical to SnapshotRange over the same range (the streaming check the worker replaces).
 $p=Join-Path $fixture 'rw-snapshot.wav'
 if(-not [AudioEngine.CoreAudio]::SnapshotRange(16000,16000*130,$p)){throw 'SnapshotRange failed'}
 if([Convert]::ToBase64String([IO.File]::ReadAllBytes($p)) -cne [Convert]::ToBase64String($b)){throw 'bytes differ from SnapshotRange'}
 $j2=[AudioEngine.CoreAudio]::BeginWriteRange(16000,16000*130,$dir,'audio_t');Wait-Clip $j2
 if(-not $j2.Ok -or $j2.Path -ne (Join-Path $dir 'audio_t_2.wav')){throw "second clip: [$($j2.Path)] $($j2.Error)"}
 if([IO.File]::ReadAllBytes($j.Path).Length -ne $b.Length){throw 'the first clip changed'}
}
Check 'range writer deletes only its own file on failure' {
 [void](Open-Wav 'rw-fail.wav');Write-Ramp 130
 Close-Wav;Set-Field '_wavPath' (Join-Path $fixture 'no-such-master.wav')   # sample 0 is older than the ring and the WAV is gone
 $dir=Join-Path $fixture 'rw-fail';[void][IO.Directory]::CreateDirectory($dir)
 $other=Join-Path $dir 'audio_u.wav';[IO.File]::WriteAllBytes($other,[byte[]](1,2,3))
 $j=[AudioEngine.CoreAudio]::BeginWriteRange(0,16000*130,$dir,'audio_u');Wait-Clip $j
 if($j.Ok){throw 'Ok without the audio'}
 if(-not $j.Error){throw 'no error text'}
 if($j.Path -ne (Join-Path $dir 'audio_u_2.wav')){throw "own path [$($j.Path)]"}
 if([IO.File]::Exists($j.Path)){throw 'its own file was left behind'}
 if((([IO.File]::ReadAllBytes($other)) -join ',') -ne '1,2,3'){throw 'the existing audio_u.wav was touched'}
 if(@(Get-ChildItem -LiteralPath $dir).Count -ne 1){throw 'extra files in the folder'}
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
Check 'segmenter force-cuts at 8 s' {
 $a=[SegAudio]::Tone(12,0.3);[SegAudio]::Dip($a,6.97,7.03,0.02)
 $ev=Feed-All (New-Object AudioEngine.UtteranceSegmenter(600,8000)) $a 0 1;$c=@($ev|?{$_.Kind -eq 'Commit'})
 if($c.Count -lt 1){throw 'no commit'}
 if(-not $c[0].Forced){throw 'not forced'}
 if([Math]::Abs($c[0].ToSample-112000) -gt 480){throw "to $($c[0].ToSample)"}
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
Check 'segmenter started mid-stream emits absolute samples' {
 $s=New-Object AudioEngine.UtteranceSegmenter(600,8000,160000)
 if($s.Position -ne 160000){throw "position $($s.Position)"}
 $a=[SegAudio]::Concat([SegAudio]::Silence(1),[SegAudio]::Tone(2,0.3),[SegAudio]::Silence(1))
 $ev=Feed-All $s $a 0 1
 $c=@($ev|?{$_.Kind -eq 'Commit'})
 if($c.Count -ne 1){throw "commits $($c.Count)"}
 # 172800 = tone start - pre-roll; one 480-sample frame lower, because the frame grid starts at 160000 and
 # the frame that holds the tone onset (175840) already counts as speech.
 if($c[0].FromSample -lt 172320 -or $c[0].FromSample -gt 176000){throw "from $($c[0].FromSample)"}
 if($c[0].ToSample -lt 208000 -or $c[0].ToSample -gt 212800){throw "to $($c[0].ToSample)"}
 if($s.Position -ne 224000){throw "end position $($s.Position)"}
 # Exactly the events a segmenter started at 0 gives for the same audio, shifted by the start sample.
 $z=Feed-All (New-Object AudioEngine.UtteranceSegmenter(600,8000)) $a 0 1
 if($z.Count -ne $ev.Count){throw "event count $($ev.Count) vs $($z.Count)"}
 for($i=0;$i -lt $z.Count;$i++){
  if($ev[$i].Kind -ne $z[$i].Kind -or $ev[$i].FromSample -ne $z[$i].FromSample+160000 -or $ev[$i].ToSample -ne $z[$i].ToSample+160000){throw "event $i $($ev[$i].Kind) $($ev[$i].FromSample)-$($ev[$i].ToSample) vs $($z[$i].FromSample)-$($z[$i].ToSample)"}
 }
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
  # default (commit) options: verbose_json, temperature_inc 0 after suppress_nst, no no_timestamps field
  if($b -notmatch 'name="response_format"\r\n\r\nverbose_json\r\n' -or $b -notmatch 'name="temperature_inc"\r\n\r\n0\r\n'){throw 'commit body lacks verbose_json or temperature_inc 0'}
  if($b -match 'name="no_timestamps"'){throw 'commit body sends no_timestamps'}
  $order=@([regex]::Matches($b,'Content-Disposition: form-data; name="([^"]+)"')|%{$_.Groups[1].Value}) -join ','
  if($order -ne 'file,response_format,language,audio_ctx,vad,prompt,suppress_nst,temperature_inc'){throw "commit field order $order"}
  if($b -notmatch 'name="file"; filename="[^"]*"\r\n[^\r]*\r\n\r\nRIFF'){throw 'file part not RIFF'}
  $u=[Text.Encoding]::UTF8.GetString([Text.Encoding]::GetEncoding(28591).GetBytes($b));if(-not $u.Contains('ma'+[char]0xF1+'ana')){throw 'prompt not utf8'}
  $o.Prompt='';$o.Vad=$false;[void]$c.Transcribe($pcm,1600,$o)
  if($srv.LastBody -match 'name="prompt"'){throw 'empty prompt sent'}
  if($srv.LastBody -notmatch 'name="vad"\r\n\r\nfalse'){throw 'vad false'}
  $o=New-Object AudioEngine.InferenceOptions; $o.Language='tl'; $o.AudioCtx=200; $o.Vad=$false; $o.Partial=$true; $o.ResponseFormat='json'; $o.NoTimestamps=$true
  [void]$c.Transcribe($pcm,$pcm.Length,$o); $b=$srv.LastBody
  foreach($re in @('name="response_format"\r\n\r\njson\r\n','name="vad"\r\n\r\nfalse\r\n','name="temperature_inc"\r\n\r\n0\r\n','name="no_timestamps"\r\n\r\ntrue\r\n')){ if($b -notmatch $re){throw "partial body lacks $re"} }
  $order=@([regex]::Matches($b,'Content-Disposition: form-data; name="([^"]+)"')|%{$_.Groups[1].Value}) -join ','
  if($order -ne 'file,response_format,language,audio_ctx,vad,suppress_nst,temperature_inc,no_timestamps'){throw "partial field order $order"}
  $o.ResponseFormat='';$o.NoTimestamps=$false;[void]$c.Transcribe($pcm,$pcm.Length,$o)
  if($srv.LastBody -notmatch 'name="response_format"\r\n\r\nverbose_json\r\n'){throw 'empty ResponseFormat is not verbose_json'}
  if($srv.LastBody -match 'name="no_timestamps"'){throw 'no_timestamps sent when NoTimestamps is false'}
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
Check 'empty session says nothing said yet' {
 $got=[AudioEngine.LiveFormat]::ForAi((New-LiveInfo),(New-Object 'AudioEngine.LiveLine[]' 0),'',0,$liveNow)
 if(-not $got.Contains("(nothing said yet)`n")){throw $got}
 $i=New-LiveInfo;$i.Finished=$true;$i.FinalTranscript='C:\x\final.txt'
 $g2=[AudioEngine.LiveFormat]::ForAi($i,(New-Object 'AudioEngine.LiveLine[]' 0),'',15,$liveNow)
 if(-not $g2.Contains('last 15 min') -or -not $g2.EndsWith("Status: recording finished $dash final transcript: C:\x\final.txt`n")){throw $g2}
}
Check 'status lines: stopped matches golden, finished with and without a final transcript' {
 $lines=Read-FixtureLines
 $i=New-LiveInfo;$i.Stopped=$true
 $got=[AudioEngine.LiveFormat]::ForAi($i,$lines,'',5,$liveNow)
 $want=[IO.File]::ReadAllText((Join-Path $liveFx 'expected-stopped-last5.md'),$enc)
 if($got -cne $want){throw "stopped differs from expected-stopped-last5.md`n$got"}
 $last="[14:40:41] Sige, so recap natin: Jun ang bahala sa Android bug, Carla sa breakdown.`n"
 $i.Finished=$true
 $g=[AudioEngine.LiveFormat]::ForAi($i,$lines,'',5,$liveNow)
 if(-not $g.EndsWith($last+"Status: recording finished`n")){throw "finished without a path`n$g"}
 $i.FinalTranscript='C:\x\final.txt'
 $g=[AudioEngine.LiveFormat]::ForAi($i,$lines,'',5,$liveNow)
 if(-not $g.EndsWith($last+"Status: recording finished $dash final transcript: C:\x\final.txt`n")){throw "finished with a path`n$g"}
 if(([AudioEngine.LiveFormat]::ForAi((New-LiveInfo),$lines,'',5,$liveNow)).Contains('Status:')){throw 'recording session has a status line'}
}
Check 'json escaping' {
 $j=[AudioEngine.LiveFormat]::Json("a`"b\c`n`r`t"+[char]1+[char]0x00f1)
 if($j -ne ('"a\"b\\c\n\r\t\u0001'+[char]0x00f1+'"')){throw $j}
}
Check 'stable prefix is word aligned' {
 $cases=@(@('','hello',''),@($null,'x',''),@('a b c','a b c','a b c'),@('ang bud','ang budget','ang '),
  @('ang budget natin','ang budget natin ay','ang budget natin'),@('ang budget natin ay','ang budget natin','ang budget natin'))
 foreach($k in $cases){$got=[AudioEngine.LiveFormat]::StablePrefix($k[0],$k[1]);if($got -cne $k[2]){throw "StablePrefix('$($k[0])','$($k[1])') = '$got', want '$($k[2])'"}}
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
  if($keys -ne 'sessionStart,recording,finished,language,languageLocked,model,engine,delaySeconds,lagSeconds,partial,latestSnapshot,masterWav,finalTranscript,transcriptPath,updated'){throw $keys}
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
Check 'store marks the session stopped once status says not recording' {
 $r=New-Store 'stopped';$s=$r[0]
 try{
  if($s.Info.Stopped){throw 'a new store is stopped'}
  $s.UpdateStatus(0,'',$false);if(-not $s.Info.Stopped){throw 'not stopped after recording=false'}
  $s.UpdateStatus(0,'',$true);if($s.Info.Stopped){throw 'still stopped after recording=true'}
 }finally{$s.Dispose()}
}
Check 'status lagSeconds follows UpdateStatus' {
 $r=New-Store 'lagstatus';$s=$r[0];$sp=Join-Path $r[1] 'status.json'
 [AudioEngine.LiveStore]::MinStatusIntervalMs=0
 try{
  $s.UpdateStatus(3.0,1.84,'',$true)
  $t=[IO.File]::ReadAllText($sp,$enc)
  if(-not $t.Contains('"lagSeconds": 1.8') -or -not $t.Contains('"delaySeconds": 3.0')){throw $t}
  $s.UpdateStatus(2.0,'',$true)
  $t=[IO.File]::ReadAllText($sp,$enc)
  if(-not $t.Contains('"lagSeconds": 0.0') -or -not $t.Contains('"delaySeconds": 2.0')){throw "3-argument overload: $t"}
 }finally{$s.Dispose();[AudioEngine.LiveStore]::MinStatusIntervalMs=1000}
}
Check 'status json updated keeps advancing during the final pass (heartbeat, no UI calls)' {
 # Ruling 32: after Stop the UI thread can be busy for a long time (final pass, transcript
 # formatting), so the store itself refreshes status.json until Finish; MCP calls an
 # unfinished session whose status.json is older than 30 s crashed.
 if([AudioEngine.LiveStore]::HeartbeatMs -le 0 -or [AudioEngine.LiveStore]::HeartbeatMs -gt 5000){throw "heartbeat $([AudioEngine.LiveStore]::HeartbeatMs) ms"}
 $r=New-Store 'heartbeat';$s=$r[0];$sp=Join-Path $r[1] 'status.json'
 $read={for($i=0;;$i++){try{return [IO.File]::ReadAllText($sp,$enc)|ConvertFrom-Json}catch{if($i -ge 20){throw};Start-Sleep -Milliseconds 25}}}
 try{
  $s.UpdateStatus(0,'',$false)
  $j1=&$read
  if($j1.recording -ne $false -or $j1.finished -ne $false){throw 'stopped status'}
  $deadline=[DateTime]::UtcNow.AddSeconds(8);$j2=$j1
  while([DateTime]::UtcNow -lt $deadline -and $j2.updated -eq $j1.updated){Start-Sleep -Milliseconds 250;$j2=&$read}
  if($j2.updated -eq $j1.updated){throw "updated stayed $($j1.updated)"}
  if($j2.recording -ne $false -or $j2.finished -ne $false){throw 'heartbeat changed the state'}
  $s.Finish($null,$null)
  $t=(Get-Item -LiteralPath $sp).LastWriteTimeUtc
  Start-Sleep -Milliseconds ([AudioEngine.LiveStore]::HeartbeatMs+1500)
  if((Get-Item -LiteralPath $sp).LastWriteTimeUtc -ne $t){throw 'status.json still rewritten after Finish'}
  if((&$read).finished -ne $true){throw 'finished'}
 }finally{$s.Dispose()}
}
Check 'fixture status.json matches store schema' {
 $j=[IO.File]::ReadAllText((Join-Path $liveFx 'status.json'),$enc)|ConvertFrom-Json
 $keys=$j.PSObject.Properties.Name -join ','
 if($keys -ne 'sessionStart,recording,finished,language,languageLocked,model,engine,delaySeconds,lagSeconds,partial,latestSnapshot,masterWav,finalTranscript,transcriptPath,updated'){throw $keys}
 foreach($f in 'transcript.md','status.json','expected-last5.md','expected-all.md','expected-stopped-last5.md'){$b=[IO.File]::ReadAllBytes((Join-Path $liveFx $f));if($b[0] -eq 0xEF){throw "BOM in $f"};if($b -contains 13){throw "CR in $f"}}
}
Check 'window with lines but none inside says nothing new said' {
 $l=New-Object AudioEngine.LiveLine;$l.WallClock=[datetime]'2026-12-11 14:21:12';$l.Text='x'
 $got=[AudioEngine.LiveFormat]::ForAi((New-LiveInfo),[AudioEngine.LiveLine[]]@($l),'',5,$liveNow)
 if(-not $got.EndsWith("(nothing new said in the last 5 min)`n")){throw $got}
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
  if(([regex]::Matches($after,'--- recording finished ---')).Count -ne 1){throw 'marker count'}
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

# ---- LiveTranscriber (fake audio source + fake backend; no HTTP) ----
$liveFakes=@'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;
namespace LiveFakes
{
    // Wraps TestFakes.FakeAudio (tests\fakes\FakeAudio.cs). FailRereads: that many reads behind the live edge (commit clips) return -1.
    // FailEdge: reads at the live edge (the segmenter feed) return -1.
    public sealed class FlakyAudio : AudioEngine.ILiveAudio
    {
        readonly TestFakes.FakeAudio _a; readonly object _lock = new object(); long _edge;
        public int FailRereads; public int RereadFailures; public volatile bool FailEdge;
        public FlakyAudio(TestFakes.FakeAudio a) { _a = a; }
        public long Available { get { return _a.Available; } }
        public bool Ended { get { return _a.Ended; } }
        public int Read(long from, short[] dst, int count)
        {
            lock (_lock)
            {
                if (from < _edge) { if (FailRereads > 0) { FailRereads--; RereadFailures++; return -1; } }
                else if (FailEdge) return -1;
            }
            int n = _a.Read(from, dst, count);
            lock (_lock) { if (n > 0 && from + n > _edge) _edge = from + n; }
            return n;
        }
    }
    public sealed class FakeReply { public string Text; public string Lang; public int DelayMs = -1; public bool Fail; }
    public sealed class FakeCall { public string Language; public string Prompt; public int AudioCtx; public bool Vad; public int Count; public double Rms; public double Peak;
        public bool Partial; public string ResponseFormat; public float TemperatureInc; public bool NoTimestamps; public int QueuedAtCall; }
    // Replies are scripted per call index; past the script it answers Prefix + block number, where the
    // block number is encoded in the clip's tone amplitude (0.1 + 0.05 * N).
    public sealed class FakeBackend : AudioEngine.IWhisperBackend
    {
        readonly object _lock = new object();
        readonly List<FakeCall> _calls = new List<FakeCall>();
        public readonly List<FakeReply> Script = new List<FakeReply>();
        public int DelayMs; public string Lang = "english"; public string Prefix = "line ";
        public AudioEngine.LiveTranscriber SwitchTarget; public int SwitchAtCall = -1; public string SwitchTo;
        // ProbeTarget: each call records how many commits were waiting. CommitDelayMs >= 0 replaces DelayMs for commit calls.
        public AudioEngine.LiveTranscriber ProbeTarget; public int CommitDelayMs = -1;
        public int CallCount { get { lock (_lock) return _calls.Count; } }
        public FakeCall Call(int i) { lock (_lock) return _calls[i]; }
        public void Reply(string text) { FakeReply r = new FakeReply(); r.Text = text; Script.Add(r); }
        public void Default() { Script.Add(new FakeReply()); }
        public void Fail() { FakeReply r = new FakeReply(); r.Fail = true; Script.Add(r); }
        public static int Block(double peak) { return (int)Math.Round((peak - 0.1) / 0.05); }
        public AudioEngine.InferenceResult Transcribe(short[] pcm, int count, AudioEngine.InferenceOptions o)
        {
            FakeCall c = new FakeCall();
            c.Language = o.Language; c.Prompt = o.Prompt; c.AudioCtx = o.AudioCtx; c.Vad = o.Vad; c.Count = count;
            c.Partial = o.Partial; c.ResponseFormat = o.ResponseFormat; c.TemperatureInc = o.TemperatureInc; c.NoTimestamps = o.NoTimestamps;
            c.QueuedAtCall = ProbeTarget != null ? ProbeTarget.QueuedCommits : -1;
            double sum = 0, peak = 0;
            for (int i = 0; i < count; i++) { double v = pcm[i] / 32768.0; sum += v * v; if (Math.Abs(v) > peak) peak = Math.Abs(v); }
            c.Rms = count > 0 ? Math.Sqrt(sum / count) : 0; c.Peak = peak;
            int idx; FakeReply r = null;
            lock (_lock) { idx = _calls.Count; _calls.Add(c); if (idx < Script.Count) r = Script[idx]; }
            if (idx == SwitchAtCall && SwitchTarget != null) SwitchTarget.SetLanguageMode(SwitchTo);
            int delay = (r != null && r.DelayMs >= 0) ? r.DelayMs : ((!o.Partial && CommitDelayMs >= 0) ? CommitDelayMs : DelayMs);
            if (delay > 0) Thread.Sleep(delay);
            AudioEngine.InferenceResult res = new AudioEngine.InferenceResult();
            res.ElapsedMs = delay;
            if (r != null && r.Fail) { res.Ok = false; res.Error = "fake failure " + idx; return res; }
            res.Ok = true;
            res.Text = (r != null && r.Text != null) ? r.Text : " " + Prefix + Block(peak);
            res.LanguageCode = AudioEngine.LangCodes.FromWhisperName((r != null && r.Lang != null) ? r.Lang : Lang);
            return res;
        }
    }
}
'@
$fakesError=$null
# FakeAudio lives in tests\fakes\FakeAudio.cs, shared with Test-CloudEngine; it compiles with these fakes as one unit.
try{Add-Type -TypeDefinition ($liveFakes+"`n"+[IO.File]::ReadAllText((Join-Path $root 'tests\fakes\FakeAudio.cs'))) -ReferencedAssemblies $engineDll}catch{$fakesError=$_.Exception.Message}
function Assert-Fakes{if($fakesError){throw "LiveTranscriber fakes do not compile: $fakesError"}}
$taglishSentence='Okay, so yung meeting natin today is about the budget, tapos i-review natin yung timeline.'
$liveStart=[datetime]'2026-12-11 14:21:00'
function Tone-Block($n,$sec){[SegAudio]::Tone($sec,0.1+0.05*$n)}
# lead silence, then N blocks of tone (amplitude-coded) each followed by a gap
function New-Speech($count,$speechSec,$gapSec,$leadSec=0.5){
 $parts=@(,[SegAudio]::Silence($leadSec));for($i=1;$i -le $count;$i++){$parts+=,(Tone-Block $i $speechSec);$parts+=,[SegAudio]::Silence($gapSec)}
 [SegAudio]::Concat([int16[][]]$parts)
}
$metricsHeader='utteranceEndSample,commitDelayMs,firstTextDelayMs,engine,audioSec,serverMs,queueWaitMs,partialsSkipped,pauseToCommitMs,forced,note'
function Wait-For([scriptblock]$cond,$ms,$what){$sw=[Diagnostics.Stopwatch]::StartNew();while(-not (& $cond)){if($sw.ElapsedMilliseconds -gt $ms){throw "timeout waiting for $what"};Start-Sleep -Milliseconds 20}}
function New-Live($name,[int16[]]$pcm,$speed,$endAt=-1,$mode='auto',$partialMs=1000,$metrics=$null,[switch]$flaky,$maxUttMs=0,$engine=$null){
 Assert-Fakes
 $r=New-Store $name;$store=$r[0]
 $o=New-Object AudioEngine.LiveOptions;$o.LanguageMode=$mode;$o.Vocabulary='Marco, budget';$o.PartialIntervalMs=$partialMs;$o.MetricsCsvPath=$metrics;$o.StartLocal=$liveStart
 if($maxUttMs -gt 0){$o.MaxUtteranceMs=$maxUttMs};if($engine){$o.EngineName=$engine}
 $be=New-Object LiveFakes.FakeBackend
 $audio=New-Object TestFakes.FakeAudio($pcm,[double]$speed,[long]$endAt)
 if($flaky){$audio=New-Object LiveFakes.FlakyAudio($audio)}
 $lt=New-Object AudioEngine.LiveTranscriber($audio,$be,$store,$o)
 @{Store=$store;Backend=$be;Audio=$audio;Live=$lt;Dir=$r[1]}
}
function Close-Live($x){if($x){try{[void]$x.Live.Stop(0)}catch{};try{$x.Store.Dispose()}catch{}}}
function Texts($x){@($x.Store.Lines()|%{$_.Text})}
function Thread-Of($x){$x.Live.GetType().GetField('_thread',[Reflection.BindingFlags]'Instance,NonPublic').GetValue($x.Live)}

Check 'committed lines in order with no lost speech' {
 $metrics=Join-Path $fixture 'metrics.csv'
 $x=New-Live 'lt-order' (New-Speech 5 1.5 1.0) 10 -metrics $metrics
 try{
  $x.Backend.DelayMs=50;$x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 5 -and $x.Audio.Ended} 20000 '5 lines'
  Start-Sleep -Milliseconds 200
  if(-not $x.Live.Stop(10000)){throw 'Stop returned false'}
  if(-not $x.Live.Stop(10000)){throw 'second Stop returned false'}
  $t=(Texts $x) -join '|';if($t -ne 'line 1|line 2|line 3|line 4|line 5'){throw "lines $t"}
  $ls=$x.Store.Lines()
  for($i=0;$i -lt 5;$i++){
   $blockStart=[long]((0.5+$i*2.5)*16000)
   if($ls[$i].StartSample -gt $blockStart -or ($i -gt 0 -and $ls[$i].StartSample -lt $ls[$i-1].StartSample)){throw "start sample $i = $($ls[$i].StartSample)"}
   $wc=$liveStart.AddSeconds([Math]::Floor($ls[$i].StartSample/16000.0));if($ls[$i].WallClock -ne $wc){throw "wallclock $i $($ls[$i].WallClock)"}
   if($ls[$i].Lang -ne 'en'){throw "lang $i $($ls[$i].Lang)"}
  }
  if($x.Store.Partial -ne ''){throw "partial left '$($x.Store.Partial)'"}
  if($x.Live.DelaySeconds -ne 0){throw "delay $($x.Live.DelaySeconds)"}
  if((Thread-Of $x).IsAlive){throw 'thread alive after Stop'}
  $c0=@(0..($x.Backend.CallCount-1)|%{$x.Backend.Call($_)}|?{-not $_.Partial})[0];if(-not $c0.Prompt.StartsWith('Marco, budget') -or -not $c0.Vad -or $c0.Language -ne 'auto'){throw "first call options [$($c0.Prompt)] $($c0.Language)"}
  $last=$x.Backend.Call($x.Backend.CallCount-1);if(-not $last.Prompt.Contains('line 4')){throw "prompt lacks committed text [$($last.Prompt)]"}
  $sec=$last.Count/16000.0;if($last.AudioCtx -ne [Math]::Min(1500,[Math]::Ceiling($sec*50)+64)){throw "audio_ctx $($last.AudioCtx) for $sec s"}
  $csv=[IO.File]::ReadAllLines($metrics)
  if($csv[0] -ne $metricsHeader -or $csv.Count -ne 6){throw "metrics $($csv -join ';')"}
  foreach($row in $csv[1..5]){$f=$row.Split(',');if($f.Count -ne 11 -or [long]$f[0] -le 0 -or [int]$f[1] -lt 0 -or [int]$f[2] -lt 0){throw "row $row"}}
 }finally{Close-Live $x}
}
Check 'transcriber resumes at StartSample' {
 Assert-Fakes
 # 20 s: tone block 1 at 5 s, tone block 2 at 12 s; the engine starts at 10 s, so only block 2 is its to transcribe.
 $pcm=[SegAudio]::Concat([SegAudio]::Silence(5),(Tone-Block 1 1.5),[SegAudio]::Silence(5.5),(Tone-Block 2 1.5),[SegAudio]::Silence(6.5))
 if($pcm.Length -ne 320000){throw "fixture length $($pcm.Length)"}
 $o=New-Object AudioEngine.LiveOptions
 if($o.StartSample -ne 0){throw "default StartSample $($o.StartSample)"}
 $r=New-Store 'lt-resume';$store=$r[0]
 $o.LanguageMode='auto';$o.PartialIntervalMs=0;$o.StartLocal=$liveStart;$o.StartSample=10*16000
 $be=New-Object LiveFakes.FakeBackend
 $audio=New-Object TestFakes.FakeAudio($pcm,[double]10,[long]-1)
 $lt=New-Object AudioEngine.LiveTranscriber($audio,$be,$store,$o)
 $x=@{Store=$store;Backend=$be;Audio=$audio;Live=$lt;Dir=$r[1]}
 try{
  if($lt.StartSample -ne 160000){throw "transcriber StartSample $($lt.StartSample)"}
  $lt.Start()
  Wait-For {$audio.Ended} 20000 'audio end'
  Start-Sleep -Milliseconds 300
  if(-not $lt.Stop(10000)){throw 'Stop returned false'}
  $t=(Texts $x) -join '|';if($t -ne 'line 2'){throw "lines [$t]"}
  $l=$store.Lines()[0]
  if($l.StartSample -lt 160000){throw "start sample $($l.StartSample)"}
  for($i=0;$i -lt $be.CallCount;$i++){if($be.Call($i).Peak -lt 0.1){throw "call $i sent no tone (peak $($be.Call($i).Peak))"}}
 }finally{Close-Live $x}
}
Check 'clip range vectors' {
 $cr=[AudioEngine.ClipRange]
 foreach($v in @(@(9600000,5,'4800000,9600000'),@(100000,5,'0,100000'),@(100000,0,'0,100000'),@(100000,-1,'0,100000'))){
  $got=($cr::Last([long]$v[0],[int]$v[1]) -join ',');if($got -ne $v[2]){throw "Last($($v[0]),$($v[1])) = $got"}
 }
 $s=$cr::SampleAt([datetime]'2026-12-11 14:21:00',[datetime]'2026-12-11 14:21:01.5');if($s -ne 24000){throw "SampleAt $s"}
 $s=$cr::SampleAt([datetime]'2026-12-11 14:21:00',[datetime]'2026-12-11 14:20:59.9999999');if($s -ne -1){throw "SampleAt before start floors to $s"}
 $order='From must be earlier than To.';$outside='The chosen time is outside the recording.'
 foreach($v in @(@(10,10,100,$order),@(-1,5,100,$outside),@(5,101,100,$outside),@(20,10,100,$order))){
  $got=$cr::Check([long]$v[0],[long]$v[1],[long]$v[2]);if($got -cne $v[3]){throw "Check($($v[0]),$($v[1]),$($v[2])) = [$got]"}
 }
 if($null -ne $cr::Check(5,10,100)){throw 'Check(5,10,100) is not null'}
 if($null -ne $cr::Check(0,100,100)){throw 'Check(0,100,100) is not null'}
}
Check 'line ranges use start and end samples, not wall clocks' {
 $mk={param($start,$end,$wc)$l=New-Object AudioEngine.LiveLine;$l.StartSample=$start;$l.EndSample=$end;$l.WallClock=[datetime]$wc;$l.Text='x';$l}
 # Wall clocks deliberately disagree with the samples: only the samples may count.
 $ls=[AudioEngine.LiveLine[]]@((& $mk 16000 40000 '2026-12-11 09:00:00'),(& $mk 48000 0 '2026-12-11 08:00:00'),(& $mk 80000 0 '2026-12-11 23:00:00'))
 foreach($v in @(@(0,0,'16000,40000'),@(1,1,'48000,80000'),@(1,2,'48000,120000'),@(0,2,'16000,120000'),@(0,1,'16000,80000'))){
  $got=([AudioEngine.ClipRange]::FromLines($ls,$v[0],$v[1],120000) -join ',');if($got -ne $v[2]){throw "FromLines($($v[0]),$($v[1])) = $got"}
 }
 $ls[0].EndSample=16000   # an end that is not after the start is unknown: the next line's start wins
 $got=([AudioEngine.ClipRange]::FromLines($ls,0,0,120000) -join ',');if($got -ne '16000,48000'){throw "end not after start: $got"}
 $x=New-Live 'lt-ends' (New-Speech 3 1.5 1.0) 10
 try{
  $x.Backend.DelayMs=20;$x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 3 -and $x.Audio.Ended} 20000 '3 lines'
  if(-not $x.Live.Stop(10000)){throw 'Stop returned false'}
  $c=$x.Store.Lines();if($c.Count -ne 3){throw "lines $($c.Count)"}
  for($i=0;$i -lt 3;$i++){
   if($c[$i].EndSample -le $c[$i].StartSample){throw "line $i end $($c[$i].EndSample) <= start $($c[$i].StartSample)"}
   if($i -lt 2 -and $c[$i].EndSample -gt $c[$i+1].StartSample){throw "line $i ends after the next line starts"}
   $blockEnd=[long]((0.5+$i*2.5+1.5)*16000);if($c[$i].EndSample -lt $blockEnd-1600){throw "line $i ends at $($c[$i].EndSample), before its speech ends at $blockEnd"}
  }
 }finally{Close-Live $x}
}
Check 'metrics rows carry the v2 columns' {
 $metrics=Join-Path $fixture 'metrics-v2.csv'
 $x=New-Live 'lt-metrics' (New-Speech 3 1.5 1.0) 10 -metrics $metrics
 try{
  $x.Backend.DelayMs=50;$x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 3 -and $x.Audio.Ended} 20000 '3 lines'
  if(-not $x.Live.Stop(10000)){throw 'Stop returned false'}
  $csv=[IO.File]::ReadAllLines($metrics)
  if($csv[0] -cne $metricsHeader){throw "header $($csv[0])"}
  if($csv.Count -ne 4){throw "rows $($csv -join ';')"}
  foreach($row in $csv[1..3]){
   $f=$row.Split(',');if($f.Count -ne 11){throw "fields $($f.Count) in $row"}
   if($f[3] -cne 'local'){throw "engine in $row"}
   if([double]::Parse($f[4],[Globalization.CultureInfo]::InvariantCulture) -le 0 -or $f[4] -notmatch '^\d+\.\d\d$'){throw "audioSec in $row"}
   if([int]$f[5] -lt 50){throw "serverMs in $row"}
   if([int]$f[6] -lt 0){throw "queueWaitMs in $row"}
   if([int]$f[7] -lt 0){throw "partialsSkipped in $row"}
   if([int]$f[8] -lt 0){throw "pauseToCommitMs in $row"}
   if($f[9] -ne '0'){throw "forced in $row"}
   if($f[10] -ne ''){throw "note in $row"}
  }
 }finally{Close-Live $x}
}
Check 'live options default to 8 s and 600 ms' {
 $o=New-Object AudioEngine.LiveOptions
 if(-not ($o.MaxUtteranceMs -eq 8000 -and $o.PauseMs -eq 600)){throw "defaults $($o.MaxUtteranceMs) $($o.PauseMs)"}
 $x=New-Live 'lt-8s' ([SegAudio]::Tone(12,0.3)) 4 -partialMs 0
 try{
  $x.Live.Start()
  Wait-For {$x.Backend.CallCount -ge 1} 20000 'first commit call'
  $n=$x.Backend.Call(0).Count;if($n -gt 128480){throw "first commit has $n samples"}
 }finally{Close-Live $x}
}
Check 'forced cuts are marked in the metrics' {
 $metrics=Join-Path $fixture 'metrics-forced.csv'
 $x=New-Live 'lt-forced' ([SegAudio]::Tone(12,0.3)) 4 -partialMs 0 -metrics $metrics
 try{
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 1} 20000 'first line'
  if(-not $x.Live.Stop(10000)){throw 'Stop returned false'}
  $csv=[IO.File]::ReadAllLines($metrics)
  $f=$csv[1].Split(',');if($f.Count -ne 11){throw "row $($csv[1])"}
  if($f[9] -ne '1'){throw "forced not marked in $($csv[1])"}
  if([int]$f[8] -lt 0){throw "pauseToCommitMs in $($csv[1])"}
 }finally{Close-Live $x}
}
Check 'commits go before partials and due partials are counted as skipped' {
 $x=New-Live 'lt-skip' (New-Speech 4 1.5 0.8) 1 -partialMs 500
 try{
  $x.Backend.ProbeTarget=$x.Live;$x.Backend.CommitDelayMs=1500
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 4} 30000 '4 lines'
  $calls=@(0..($x.Backend.CallCount-1)|%{$x.Backend.Call($_)});$p=@($calls|?{$_.Partial})
  if($p.Count -lt 1){throw 'no partial'}
  foreach($k in $p){if($k.QueuedAtCall -ne 0){throw "partial sent with $($k.QueuedAtCall) commits waiting"}}
  if($x.Live.PartialsSkippedTotal -le 0){throw "skipped $($x.Live.PartialsSkippedTotal)"}
 }finally{Close-Live $x}
}
Check 'metric notes go through the worker as their own rows' {
 $metrics=Join-Path $fixture 'metrics-notes.csv'
 $x=New-Live 'lt-notes' (New-Speech 2 1.0 1.0) 10 -metrics $metrics
 try{
  $x.Live.Start()
  $x.Live.NoteMetric('warning shown, lag 16.2')
  Wait-For {$x.Store.Lines().Count -ge 2 -and $x.Audio.Ended} 20000 '2 lines'
  if(-not $x.Live.Stop(10000)){throw 'Stop returned false'}
  $csv=[IO.File]::ReadAllLines($metrics)
  if($csv[0] -cne $metricsHeader){throw "header $($csv[0])"}
  $notes=@($csv|?{$_.EndsWith(',warning shown; lag 16.2')});if($notes.Count -ne 1){throw "note rows $($notes.Count): $($csv -join ' | ')"}
  if($notes[0] -cne ',,,local,,,,,,,warning shown; lag 16.2'){throw "note row $($notes[0])"}
  foreach($row in $csv){if($row.Split(',').Count -ne 11){throw "fields in $row"}}
 }finally{Close-Live $x}
 # never started: Stop is the only writer
 $metrics=Join-Path $fixture 'metrics-notes-stop.csv'
 $x=New-Live 'lt-notes-stop' (New-Speech 1 1.0 1.0) 10 -metrics $metrics
 try{
  $x.Live.NoteMetric("line`r`nbreak, here")
  [void]$x.Live.Stop(1000)
  $csv=[IO.File]::ReadAllLines($metrics)
  if($csv.Count -ne 2 -or $csv[0] -cne $metricsHeader -or $csv[1] -cne ',,,local,,,,,,,line  break; here'){throw "rows $($csv -join ' | ')"}
 }finally{Close-Live $x}
}
Check 'engine name comes from the options' {
 $x=New-Live 'lt-engine' (New-Speech 1 1.0 1.0) 10
 try{if($x.Live.EngineName -ne 'local'){throw "engine $($x.Live.EngineName)"}}finally{Close-Live $x}
 $x=New-Live 'lt-engine2' (New-Speech 1 1.0 1.0) 10 -engine 'cloud'
 try{if($x.Live.EngineName -ne 'cloud'){throw "engine $($x.Live.EngineName)"}}finally{Close-Live $x}
}
Check 'partials shown while speaking then replaced' {
 $pcm=[SegAudio]::Concat([SegAudio]::Silence(0.5),(Tone-Block 1 6),[SegAudio]::Silence(1.5))
 $x=New-Live 'lt-partial' $pcm 1
 try{
  $x.Backend.DelayMs=200;$x.Live.Start()
  $saw=$false;$maxDelay=0.0;$sw=[Diagnostics.Stopwatch]::StartNew()
  while($x.Store.Lines().Count -lt 1){
   if($sw.ElapsedMilliseconds -gt 15000){throw 'no commit'}
   $p=$x.Store.Partial;if($p -ne '' -and $x.Store.Lines().Count -eq 0){$saw=$true;if($p -ne 'line 1'){throw "partial '$p'"}}
   $d=$x.Live.DelaySeconds;if($d -gt $maxDelay){$maxDelay=$d}
   Start-Sleep -Milliseconds 30
  }
  $partials=$x.Backend.CallCount-1
  if(-not $saw){throw 'partial never shown'}
  if($partials -lt 3){throw "only $partials partial calls"}
  if($x.Store.Partial -ne ''){throw "partial not cleared '$($x.Store.Partial)'"}
  if((Texts $x) -join '|' -ne 'line 1'){throw 'line'}
  if($maxDelay -le 0 -or $maxDelay -gt 3){throw "delay while speaking $maxDelay"}
  if(-not $x.Live.Stop(10000)){throw 'Stop false'}
 }finally{Close-Live $x}
}
Check 'slow backend never drops commits' {
 $x=New-Live 'lt-slow' (New-Speech 8 0.6 0.9) 10
 try{
  $x.Backend.DelayMs=4000;$x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 8} 60000 '8 lines'
  $t=(Texts $x) -join '|';if($t -ne ((1..8|%{"line $_"}) -join '|')){throw "lines $t"}
  $partials=$x.Backend.CallCount-8;if($partials -ge 2){throw "$partials partial calls"}
  if(-not $x.Live.Stop(10000)){throw 'Stop false'}
 }finally{Close-Live $x}
}
Check 'lag rule vectors' {
 $v=[AudioEngine.LiveLag]::Seconds(160000,0,-1);if($v -ne 0){throw "nothing pending: $v"}
 $v=[AudioEngine.LiveLag]::Seconds(160000,0,144000);if($v -ne 1.0){throw "pending from 144000: $v"}
 $v=[AudioEngine.LiveLag]::Seconds(160000,152000,144000);if($v -ne 0.5){throw "text to 152000: $v"}
 $v=[AudioEngine.LiveLag]::Seconds(100,500,0);if($v -ne 0){throw "text past now: $v"}
}
Check 'lag warning state machine' {
 # Feeds one lag value every 100 ms from $from to $to (inclusive) and returns the non-empty results as "ms:result,...".
 function Step-Lag($w,[double]$lag,[long]$from,[long]$to){$out=@();for($t=$from;$t -le $to;$t+=100){$r=$w.Update($lag,$t);if($r){$out+=("{0}:{1}" -f $t,$r)}};$out -join ','}
 # 16 s of lag for 19900 ms: no show; the step at 20000 shows.
 $w=New-Object AudioEngine.LagWarning
 $r=Step-Lag $w 16 0 19900;if($r){throw "shown early: $r"}
 if($w.Visible){throw 'visible before 20 s'}
 $r=$w.Update(16,20000);if($r -ne 'show'){throw "at 20000 [$r]"}
 if(-not $w.Visible){throw 'not visible after show'}
 # A 1 s dip below 15 breaks the run: 10 s at 16, 1 s at 4, 19 s at 16 gives no show.
 $w=New-Object AudioEngine.LagWarning
 $r=(Step-Lag $w 16 0 9900)+(Step-Lag $w 4 10000 10900)+(Step-Lag $w 16 11000 29900)
 if($r){throw "broken run still showed: $r"}
 # Shown, then lag 4.9 for 9900 ms: still visible; at 10000 ms it hides.
 $w=New-Object AudioEngine.LagWarning
 $r=Step-Lag $w 16 0 20000;if($r -ne '20000:show'){throw "setup [$r]"}
 $r=Step-Lag $w 4.9 20100 30000;if($r){throw "hid early: $r"}
 if(-not $w.Visible){throw 'hidden before 10 s below 5'}
 $r=$w.Update(4.9,30100);if($r -ne 'hide'){throw "at +10000 [$r]"}
 if($w.Visible){throw 'visible after hide'}
 # Dismiss(20,t), then lag 30 for 240 s: still hidden; then lag 35 (20+15) shows at once.
 $w=New-Object AudioEngine.LagWarning
 $null=Step-Lag $w 20 0 20000;$t=[long]20000
 $w.Dismiss(20,$t);if($w.Visible){throw 'visible after Dismiss'}
 $r=Step-Lag $w 30 ($t+100) ($t+240000);if($r -or $w.Visible){throw "shown while suppressed: $r"}
 $r=$w.Update(35,$t+240100);if($r -ne 'show'){throw "worse by 15 [$r]"}
 # Dismiss(20,t), then lag 20 sustained: shows at t+300000 (the run started before the dismiss), not before.
 $w=New-Object AudioEngine.LagWarning
 $null=Step-Lag $w 20 0 20000;$t=[long]20000
 $w.Dismiss(20,$t)
 $r=Step-Lag $w 20 ($t+100) ($t+299900);if($r -or $w.Visible){throw "shown during suppression: $r"}
 $r=$w.Update(20,$t+300000);if($r -ne 'show'){throw "at t+300000 [$r]"}
 # Tone thresholds.
 foreach($v in @(@(0,'ok'),@(4.99,'ok'),@(5,'busy'),@(15,'busy'),@(15.01,'error'),@(40,'error'))){
  $got=[AudioEngine.LagWarning]::Tone($v[0]);if($got -ne $v[1]){throw "Tone($($v[0])) [$got], want $($v[1])"}
 }
}
Check 'lag is zero in silence after speech' {
 $x=New-Live 'lt-lag-silence' (New-Speech 1 2.0 20.0) 4
 try{
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 1} 20000 'the commit'
  Wait-For {$x.Audio.Available -gt 12*16000} 20000 '12 s of audio'
  $lag=$x.Live.LagSeconds;if($lag -ne 0){throw "lag $lag in silence (delay $($x.Live.DelaySeconds))"}
 }finally{Close-Live $x}
}
Check 'lag stays under 5 s through 30 s of continuous speech with a healthy backend' {
 $x=New-Live 'lt-lag-long' ([SegAudio]::Tone(30,0.3)) 2 -partialMs 1000
 try{
  $x.Backend.DelayMs=200;$x.Live.Start()
  $max=0.0;$n=0;$sw=[Diagnostics.Stopwatch]::StartNew()
  while(-not $x.Audio.Ended){
   if($sw.ElapsedMilliseconds -gt 30000){throw 'audio never ended'}
   $l=$x.Live.LagSeconds;if($l -gt $max){$max=$l};$n++
   Start-Sleep -Milliseconds 100
  }
  if($max -ge 5.0){throw "max lag $max s over $n samples"}
  if($max -le 0){throw "lag never above 0 over $n samples"}
 }finally{Close-Live $x}
}
Check 'auto locks after three agreeing commits' {
 $x=New-Live 'lt-lock' (New-Speech 5 0.8 1.0) 10 -partialMs 0
 try{
  $x.Backend.Lang='tagalog'
  if($x.Live.LockedLanguage -ne $null -or $x.Live.LanguageLabel -ne 'auto-detecting'){throw "before: $($x.Live.LockedLanguage) $($x.Live.LanguageLabel)"}
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 5} 20000 '5 lines'
  if($x.Live.LockedLanguage -ne 'tl'){throw "locked $($x.Live.LockedLanguage)"}
  if(-not $x.Live.LanguageLabel.StartsWith('Taglish')){throw "label $($x.Live.LanguageLabel)"}
  if(-not $x.Store.Info.LanguageLabel.StartsWith('Taglish')){throw "store label $($x.Store.Info.LanguageLabel)"}
  $langs=@(0..4|%{$x.Backend.Call($_).Language}) -join ','
  if($langs -ne 'auto,auto,auto,tl,tl'){throw "languages $langs"}
  if(-not $x.Backend.Call(3).Prompt.EndsWith($taglishSentence)){throw "taglish prompt [$($x.Backend.Call(3).Prompt)]"}
  if($x.Backend.Call(1).Prompt.Contains($taglishSentence)){throw 'taglish prompt before lock'}
 }finally{Close-Live $x}
}
Check 'language switch applies to next request' {
 $x=New-Live 'lt-switch' (New-Speech 5 0.8 1.0) 10 -mode 'taglish' -partialMs 0
 try{
  $x.Backend.DelayMs=100;$x.Backend.SwitchTarget=$x.Live;$x.Backend.SwitchAtCall=2;$x.Backend.SwitchTo='en'
  if($x.Live.LanguageLabel -ne 'Taglish (tl)' -or $x.Live.LockedLanguage -ne 'tl'){throw "taglish label $($x.Live.LanguageLabel)"}
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 5} 20000 '5 lines'
  $langs=@(0..4|%{$x.Backend.Call($_).Language}) -join ','
  if($langs -ne 'tl,tl,tl,en,en'){throw "languages $langs"}
  if(-not $x.Backend.Call(0).Prompt.EndsWith($taglishSentence)){throw 'taglish prompt'}
  if($x.Backend.Call(3).Prompt.Contains($taglishSentence)){throw 'taglish sentence after switch to en'}
  if($x.Live.LanguageLabel -ne 'English (en)' -or $x.Live.LockedLanguage -ne 'en'){throw "label $($x.Live.LanguageLabel)"}
 }finally{Close-Live $x}
}
Check 'partials and commits carry their own request knobs' {
 $x=New-Live 'knobs' (New-Speech 2 3.0 1.0) 1 -1 'auto' 700
 try{
  $x.Live.Start();Wait-For {(Texts $x).Count -ge 2} 20000 'two commits'
  $calls=@(0..($x.Backend.CallCount-1)|%{$x.Backend.Call($_)});$p=@($calls|?{$_.Partial});$c=@($calls|?{-not $_.Partial})
  if($p.Count -lt 1){throw 'no partial'}
  if($c.Count -lt 2){throw "only $($c.Count) commit calls"}
  foreach($k in $p){if($k.ResponseFormat -ne 'json' -or $k.Vad -or -not $k.NoTimestamps -or $k.Language -ne 'tl' -or $k.TemperatureInc -ne 0){throw "bad partial $($k.Language) $($k.ResponseFormat) vad=$($k.Vad) nts=$($k.NoTimestamps) ti=$($k.TemperatureInc)"}}
  foreach($k in $c){if($k.ResponseFormat -ne 'verbose_json' -or -not $k.Vad -or $k.NoTimestamps -or $k.Language -ne 'auto' -or $k.TemperatureInc -ne 0){throw "bad commit $($k.Language) $($k.ResponseFormat) vad=$($k.Vad) nts=$($k.NoTimestamps) ti=$($k.TemperatureInc)"}}
  if($x.Live.LockedLanguage -ne $null){throw "locked early to $($x.Live.LockedLanguage)"}
 }finally{Close-Live $x}
}
Check 'taglish and fixed modes send one language on both kinds' {
 foreach($m in @(@('taglish','tl'),@('en','en'))){
  $x=New-Live ('one-'+$m[0]) (New-Speech 1 3.0 1.0) 1 -1 $m[0] 700
  try{
   $x.Live.Start();Wait-For {(Texts $x).Count -ge 1} 20000 "one commit ($($m[0]))"
   $calls=@(0..($x.Backend.CallCount-1)|%{$x.Backend.Call($_)})
   if(@($calls|?{$_.Partial}).Count -lt 1 -or @($calls|?{-not $_.Partial}).Count -lt 1){throw "$($m[0]): want both kinds, got $($calls.Count) calls"}
   foreach($k in $calls){
    if($k.Language -ne $m[1]){throw "$($m[0]): partial=$($k.Partial) sent $($k.Language)"}
    if($m[0] -eq 'taglish' -and -not $k.Prompt.EndsWith([AudioEngine.LiveTranscriber]::TaglishPrompt)){throw "taglish prompt missing (partial=$($k.Partial)) [$($k.Prompt)]"}
    if($m[0] -eq 'en' -and $k.Prompt.Contains([AudioEngine.LiveTranscriber]::TaglishPrompt)){throw 'taglish prompt in en mode'}
   }
  }finally{Close-Live $x}
 }
}
Check 'hallucinations and repetition loops are not committed' {
 # 17 frames of silence, then a 4-frame quiet tone: detected as speech, but the committed clip's RMS is ~0.003
 $pcm=[SegAudio]::Concat([SegAudio]::Silence(0.51),[SegAudio]::Tone(0.12,0.01),[SegAudio]::Silence(1.5),(Tone-Block 1 0.8),[SegAudio]::Silence(1.0),(Tone-Block 2 0.8),[SegAudio]::Silence(1.0),(Tone-Block 3 0.8),[SegAudio]::Silence(1.0),(Tone-Block 4 0.8),[SegAudio]::Silence(1.0))
 $x=New-Live 'lt-halluc' $pcm 10 -partialMs 0
 try{
  $x.Backend.Reply('Thank you for watching.')
  $x.Backend.Reply(' ang ang ang ang ang ang ang ang ito')
  $x.Backend.Reply(' Thank you for watching.')
  $x.Backend.Reply(' [BLANK_AUDIO] ')
  $x.Backend.Reply('   ')
  $x.Live.Start()
  Wait-For {$x.Backend.CallCount -ge 5 -and $x.Audio.Ended} 20000 '5 calls'
  if(-not $x.Live.Stop(10000)){throw 'Stop false'}
  $rms=$x.Backend.Call(0).Rms;if($rms -lt 0.002 -or $rms -gt 0.005){throw "quiet clip rms $rms"}
  if($x.Backend.Call(2).Rms -lt 0.01){throw 'loud clip not loud'}
  $t=(Texts $x) -join '|';if($t -ne 'ang ang ang ito|Thank you for watching.'){throw "lines $t"}
  if($x.Store.Partial -ne ''){throw 'partial'}
 }finally{Close-Live $x}
}
Check 'live transcriber stops cleanly when audio source ends early' {
 $pcm=New-Speech 3 1.5 1.0
 $endAt=[long]((0.5+2*2.5+0.75)*16000)
 $x=New-Live 'lt-ended' $pcm 10 -endAt $endAt
 try{
  $x.Backend.DelayMs=50;$x.Live.Start()
  Wait-For {$x.Audio.Ended} 10000 'audio end'
  Wait-For {$x.Store.Lines().Count -ge 3} 10000 'open utterance flushed at end of audio'
  if(-not (Thread-Of $x).IsAlive){throw 'thread exited before Stop'}
  $sw=[Diagnostics.Stopwatch]::StartNew();$ok=$x.Live.Stop(10000);$sw.Stop()
  if(-not $ok){throw 'Stop false'}
  if($sw.ElapsedMilliseconds -gt 11000){throw "Stop took $($sw.ElapsedMilliseconds) ms"}
  if((Thread-Of $x).IsAlive){throw 'thread still alive'}
  $t=(Texts $x) -join '|';if($t -ne 'line 1|line 2|line 3'){throw "lines $t"}
 }finally{Close-Live $x}
}
Check 'stop flushes the open utterance' {
 $pcm=[SegAudio]::Concat([SegAudio]::Silence(0.5),(Tone-Block 1 1.5),[SegAudio]::Silence(1.0),(Tone-Block 2 8))
 $x=New-Live 'lt-stopflush' $pcm 1 -partialMs 0
 try{
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 1} 10000 'first line'
  Start-Sleep -Milliseconds 800
  $sw=[Diagnostics.Stopwatch]::StartNew();$ok=$x.Live.Stop(10000);$sw.Stop()
  if(-not $ok){throw 'Stop false'};if($sw.ElapsedMilliseconds -gt 3000){throw "Stop took $($sw.ElapsedMilliseconds)"}
  $t=(Texts $x) -join '|';if($t -ne 'line 1|line 2'){throw "lines $t"}
  if((Thread-Of $x).IsAlive){throw 'thread alive'}
  $x.Live.Dispose()
 }finally{Close-Live $x}
}
Check 'failed commit is marked not skipped' {
 $x=New-Live 'lt-fail' (New-Speech 3 0.8 1.0) 10 -partialMs 0
 try{
  $x.Backend.Default();$x.Backend.Fail();$x.Backend.Fail()
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 3} 20000 '3 lines'
  $t=(Texts $x) -join '|';if($t -ne 'line 1|[could not transcribe this part]|line 3'){throw "lines $t"}
  if($x.Backend.CallCount -ne 4){throw "calls $($x.Backend.CallCount)"}
  if($x.Live.ConsecutiveFailures -ne 0){throw "failures $($x.Live.ConsecutiveFailures)"}
  if(-not ([string]$x.Live.LastError).Contains('fake failure')){throw "last error [$($x.Live.LastError)]"}
  $tp=Join-Path $x.Dir 'transcript.md';$fs=New-Object IO.FileStream($tp,'Open','Read','ReadWrite');$txt=(New-Object IO.StreamReader($fs,$enc)).ReadToEnd();$fs.Dispose()
  if($txt -notmatch "\n\[14:21:0\d\] \[could not transcribe this part\]\n"){throw $txt}
 }finally{Close-Live $x}
}
Check 'drain timeout reports incomplete' {
 $x=New-Live 'lt-drain' (New-Speech 4 0.6 0.9) 10 -partialMs 0
 try{
  $x.Backend.DelayMs=5000;$x.Live.Start()
  Wait-For {$x.Audio.Ended -and $x.Backend.CallCount -ge 1} 10000 'first call'
  if($x.Live.DelaySeconds -lt 1){throw "delay while blocked $($x.Live.DelaySeconds)"}
  $sw=[Diagnostics.Stopwatch]::StartNew();$ok=$x.Live.Stop(2000);$sw.Stop()
  if($ok){throw 'Stop returned true'}
  if($sw.ElapsedMilliseconds -gt 3000){throw "Stop took $($sw.ElapsedMilliseconds) ms"}
  if($x.Live.Stop(2000)){throw 'second Stop true'}
  Wait-For {-not (Thread-Of $x).IsAlive} 8000 'thread exit after in-flight call'
  if($x.Store.Lines().Count -ne 0){throw 'late result committed after Stop returned'}
 }finally{Close-Live $x}
}
Check 'commit audio that is briefly unreadable is retried, not marked failed' {
 $x=New-Live 'lt-reread' (New-Speech 2 0.8 1.0) 10 -partialMs 0 -flaky
 try{
  $x.Audio.FailRereads=2
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 2} 15000 '2 lines'
  $t=(Texts $x) -join '|';if($t -ne 'line 1|line 2'){throw "lines $t"}
  if($x.Audio.RereadFailures -ne 2){throw "reread failures $($x.Audio.RereadFailures)"}
 }finally{Close-Live $x}
}
Check 'stop reports not drained when audio at the live edge cannot be read' {
 $pcm=[SegAudio]::Concat([SegAudio]::Silence(0.5),(Tone-Block 1 1.5),[SegAudio]::Silence(1.0),(Tone-Block 2 8))
 $x=New-Live 'lt-short' $pcm 1 -partialMs 0 -flaky
 try{
  $x.Live.Start()
  Wait-For {$x.Store.Lines().Count -ge 1} 10000 'first line'
  Start-Sleep -Milliseconds 300
  $x.Audio.FailEdge=$true
  Start-Sleep -Milliseconds 400   # recording goes on, but the newest audio cannot be read
  $ok=$x.Live.Stop(3000)
  if($ok){throw 'Stop reported a complete live transcript although audio was left unread'}
 }finally{Close-Live $x}
}

# ---- kill-on-close job object: children die with the app's PowerShell host ----
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class JobProbe
{
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
}
'@
$ping=Join-Path $env:SystemRoot 'System32\PING.EXE'
Check 'children started by ProcRunner are in the kill-on-close job' {
 $r=New-Object AudioEngine.ProcRunner
 try{
  if(-not $r.Start($ping,'-n 30 127.0.0.1',$fixture,$true)){throw $r.Error}
  $p=[Diagnostics.Process]::GetProcessById($r.Id)
  $in=$false
  if(-not [JobProbe]::IsProcessInJob($p.Handle,[AudioEngine.ChildJob]::Handle,[ref]$in)){throw 'IsProcessInJob failed'}
  if(-not $in){throw 'child is not in the job'}
  $r2=New-Object AudioEngine.ProcRunner
  try{
   if(-not $r2.StartWithInput($ping,'-n 30 127.0.0.1',$fixture)){throw $r2.Error}
   $in=$false;[void][JobProbe]::IsProcessInJob(([Diagnostics.Process]::GetProcessById($r2.Id)).Handle,[AudioEngine.ChildJob]::Handle,[ref]$in)
   if(-not $in){throw 'child with stdin is not in the job'}
  }finally{$r2.Kill();$r2.Dispose()}
 }finally{$r.Kill();$r.Dispose()}
}
Check 'a child dies when its host process is killed' {
 $pidFile=Join-Path $fixture 'job-child.pid';$hostScript=Join-Path $fixture 'job-host.ps1'
 [IO.File]::WriteAllText($hostScript,("Add-Type -Path '{0}'`n`$r=New-Object AudioEngine.ProcRunner`nif(`$r.Start('{1}','-n 120 127.0.0.1','{2}',`$true)){{[IO.File]::WriteAllText('{3}',[string]`$r.Id)}}`nStart-Sleep -Seconds 120`n" -f $engineDll,$ping,$fixture,$pidFile))
 $h=Start-Process powershell.exe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$hostScript`"") -WindowStyle Hidden -PassThru
 $child=$null
 try{
  Wait-For {[IO.File]::Exists($pidFile) -and (Get-Item -LiteralPath $pidFile).Length -gt 0} 30000 'host started its child'
  $child=Get-Process -Id ([int][IO.File]::ReadAllText($pidFile))
  Stop-Process -Id $h.Id -Force
  if(-not $child.WaitForExit(5000)){throw 'child outlived its killed host'}
 }finally{
  if(-not $h.HasExited){Stop-Process -Id $h.Id -Force -ErrorAction SilentlyContinue}
  if($null -ne $child -and -not $child.HasExited){try{$child.Kill()}catch{}}
 }
}

# ---- suspend/resume of a child (the final pass while a new recording runs) ----
$ticker=Join-Path $fixture 'ticker.exe'
Add-Type -OutputType ConsoleApplication -OutputAssembly $ticker -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Threading;
public static class TickerMain
{
    public static void Main(string[] args)
    {
        long n = 0;
        while (true)
        {
            n++;
            byte[] b = Encoding.ASCII.GetBytes(n.ToString());
            try
            {
                using (FileStream fs = new FileStream(args[0], FileMode.Create, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete))
                    fs.Write(b, 0, b.Length);
            }
            catch (IOException) { }
            Thread.Sleep(50);
        }
    }
}
'@
function Read-Ticks($path){
 for($i=0;$i -lt 20;$i++){
  try{$fs=New-Object IO.FileStream($path,'Open','Read',[IO.FileShare]'ReadWrite,Delete');try{$t=(New-Object IO.StreamReader($fs)).ReadToEnd()}finally{$fs.Dispose()}
   $v=0L;if([long]::TryParse($t.Trim(),[ref]$v)){return $v}}catch [System.IO.IOException]{}
  Start-Sleep -Milliseconds 5
 }
 throw "counter file unreadable: $path"
}
Check 'suspended child stops ticking and resumes' {
 $cf=Join-Path $fixture 'ticks-a.txt'
 $r=New-Object AudioEngine.ProcRunner
 try{
  if(-not $r.Start($ticker,"`"$cf`"",$fixture,$true)){throw $r.Error}
  Start-Sleep -Milliseconds 300
  if($r.IsSuspended){throw 'suspended before Suspend'}
  if(-not $r.Suspend()){throw 'Suspend returned false'}
  if(-not $r.IsSuspended){throw 'IsSuspended false after Suspend'}
  if(-not $r.Suspend()){throw 'second Suspend returned false'}
  $c1=Read-Ticks $cf;Start-Sleep -Milliseconds 500;$c2=Read-Ticks $cf
  if($c2 -gt $c1+1){throw "still ticking while suspended: $c1 -> $c2"}
  if(-not $r.Resume()){throw 'Resume returned false'}
  if($r.IsSuspended){throw 'IsSuspended true after Resume'}
  Start-Sleep -Milliseconds 400;$c3=Read-Ticks $cf
  if($c3 -lt $c2+4){throw "not ticking after Resume: $c2 -> $c3"}
  if($r.Resume()){throw 'Resume of a running child returned true'}
 }finally{$r.Kill();$r.WaitForExit(2000);$r.Dispose()}
}
Check 'a suspended child can still be killed and stays in the kill-on-close job' {
 $cf=Join-Path $fixture 'ticks-b.txt'
 $r=New-Object AudioEngine.ProcRunner
 try{
  if(-not $r.Start($ticker,"`"$cf`"",$fixture,$true)){throw $r.Error}
  Start-Sleep -Milliseconds 200
  if(-not $r.Suspend()){throw 'Suspend returned false'}
  $in=$false
  if(-not [JobProbe]::IsProcessInJob(([Diagnostics.Process]::GetProcessById($r.Id)).Handle,[AudioEngine.ChildJob]::Handle,[ref]$in)){throw 'IsProcessInJob failed'}
  if(-not $in){throw 'suspended child is not in the job'}
  $sw=[Diagnostics.Stopwatch]::StartNew()
  $r.Kill();$r.WaitForExit(2000)
  while(-not $r.HasExited -and $sw.ElapsedMilliseconds -lt 2000){Start-Sleep -Milliseconds 20}
  if(-not $r.HasExited){throw 'suspended child did not exit within 2 s of Kill'}
  if($r.IsSuspended){throw 'IsSuspended true after the child exited'}
  if($r.Suspend()){throw 'Suspend of an exited child returned true'}
 }finally{$r.Kill();$r.Dispose()}
}
Check 'older store finishing never moves the pointer back' {
 $ptr=Join-Path $fixture 'shared-pointer\current-session.json'
 $da=Join-Path $fixture 'older-a';$db=Join-Path $fixture 'newer-b'
 $a=New-Object AudioEngine.LiveStore($da,(New-LiveInfo),$ptr)
 $b=New-Object AudioEngine.LiveStore($db,(New-LiveInfo),$ptr)
 try{
  if(-not [AudioEngine.LiveStore]::PointerNames($ptr,$db)){throw 'PointerNames false for the newest store'}
  if(-not [AudioEngine.LiveStore]::PointerNames($ptr,($db.ToUpperInvariant()+'\'))){throw 'PointerNames is case- or slash-sensitive'}
  if([AudioEngine.LiveStore]::PointerNames($ptr,$da)){throw 'PointerNames true for the older store'}
  $a.Finish($null,'x')
  $p=[IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json
  if($p.sessionDir -ne $db -or $p.status -ne 'recording'){throw "older Finish moved the pointer: $($p.sessionDir) $($p.status)"}
  $b.Finish($null,$null)
  $p=[IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json
  if($p.sessionDir -ne $db -or $p.status -ne 'finished'){throw "newest Finish: $($p.sessionDir) $($p.status)"}
 }finally{$a.Dispose();$b.Dispose()}
}
Check 'finish writes the pointer when it is missing' {
 $ptr=Join-Path $fixture 'missing-pointer\current-session.json'
 $da=Join-Path $fixture 'missing-a';$db=Join-Path $fixture 'missing-b'
 $a=New-Object AudioEngine.LiveStore($da,(New-LiveInfo),$ptr)
 $b=New-Object AudioEngine.LiveStore($db,(New-LiveInfo),$ptr)
 try{
  [IO.File]::Delete($ptr)
  if([AudioEngine.LiveStore]::PointerNames($ptr,$da)){throw 'PointerNames true for a missing pointer'}
  $a.Finish($null,'x')
  $p=[IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json
  if($p.sessionDir -ne $da -or $p.status -ne 'finished'){throw "pointer after Finish: $($p.sessionDir) $($p.status)"}
 }finally{$a.Dispose();$b.Dispose()}
}
Check 'finish writes the pointer when it is unreadable' {
 $ptr=Join-Path $fixture 'garbled-pointer\current-session.json'
 $da=Join-Path $fixture 'garbled-a'
 $a=New-Object AudioEngine.LiveStore($da,(New-LiveInfo),$ptr)
 try{
  [IO.File]::WriteAllText($ptr,'{"sessionDir":',$enc)
  if([AudioEngine.LiveStore]::PointerNames($ptr,$da)){throw 'PointerNames true for a garbled pointer'}
  $a.Finish($null,'x')
  $p=[IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json
  if($p.sessionDir -ne $da -or $p.status -ne 'finished'){throw "pointer after Finish: $($p.sessionDir) $($p.status)"}
 }finally{$a.Dispose()}
}

# ---- Task 12: after Save here moved a finished, disposed session ----
function Get-StatusKeys($dir){([IO.File]::ReadAllText((Join-Path $dir 'status.json'),$enc)|ConvertFrom-Json).PSObject.Properties.Name -join ','}
Check 'status and pointer follow a moved session, and only when the pointer named it' {
 $r=New-Store 'movea';$s=$r[0];$old=$r[1];$ptr=$r[2]
 $s.Finish('C:\x\a_Transcript.txt','done');$s.Dispose()
 if(-not $s.IsDisposed){throw 'IsDisposed false after Dispose'}
 $keys=Get-StatusKeys $old
 $new=Join-Path $fixture 'Meeting A - Live';[IO.Directory]::Move($old,$new)
 $wav=Join-Path $fixture 'Meeting A.wav';$txt=Join-Path $fixture 'Meeting A - Transcript.txt';$snap=Join-Path $new 'snapshots\snap_142200.jpg'
 if(-not [AudioEngine.LiveStore]::RewriteStatusPaths($new,$wav,$txt,$snap)){throw 'RewriteStatusPaths returned false'}
 $j=[IO.File]::ReadAllText((Join-Path $new 'status.json'),$enc)|ConvertFrom-Json
 if($j.masterWav -ne $wav -or $j.finalTranscript -ne $txt -or $j.latestSnapshot -ne $snap -or $j.transcriptPath -ne (Join-Path $new 'transcript.md')){throw "paths: $($j.masterWav) | $($j.finalTranscript) | $($j.latestSnapshot) | $($j.transcriptPath)"}
 if((Get-StatusKeys $new) -ne $keys){throw "keys changed: $(Get-StatusKeys $new)"}
 if(-not [AudioEngine.LiveStore]::MovePointer($ptr,$old,$new)){throw 'MovePointer returned false'}
 $p=[IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json
 if($p.sessionDir -ne $new -or $p.status -ne 'finished'){throw "pointer: $($p.sessionDir) $($p.status)"}
 # The pointer names another (newer) session: it is left alone, byte for byte.
 $other=Join-Path $fixture 'newer-session'
 [IO.File]::WriteAllText($ptr,('{"sessionDir":'+[AudioEngine.LiveFormat]::Json($other)+',"status":"recording","updated":"2026-12-11T15:00:00+08:00"}'+"`n"),$enc)
 $before=[IO.File]::ReadAllBytes($ptr)
 $new2=Join-Path $fixture 'Meeting A (2) - Live';[IO.Directory]::Move($new,$new2)
 if([AudioEngine.LiveStore]::MovePointer($ptr,$new,$new2)){throw 'MovePointer returned true for a pointer naming another session'}
 if([Convert]::ToBase64String([IO.File]::ReadAllBytes($ptr)) -ne [Convert]::ToBase64String($before)){throw 'pointer bytes changed'}
}
Check 'a disposed store never writes again' {
 $r=New-Store 'disposeda';$s=$r[0];$old=$r[1];$ptr=$r[2]
 $s.Finish($null,'done');$s.Dispose()
 $moved=Join-Path $fixture 'disposeda-moved';[IO.Directory]::Move($old,$moved)
 $before=[IO.File]::ReadAllBytes($ptr)
 $s.UpdateStatus(1.0,'',$false)
 if([IO.Directory]::Exists($old)){throw 'the old folder exists again'}
 if([Convert]::ToBase64String([IO.File]::ReadAllBytes($ptr)) -ne [Convert]::ToBase64String($before)){throw 'pointer changed after UpdateStatus'}
 # A late Finish (a pointer that is missing would otherwise be written) never points back at the old folder.
 [IO.File]::Delete($ptr)
 $s.Finish('C:\x\late.txt','late')
 if([IO.File]::Exists($ptr)){throw "a late Finish wrote the pointer: $([IO.File]::ReadAllText($ptr))"}
 if([IO.Directory]::Exists($old)){throw 'the old folder exists again after a late Finish'}
 $j=[IO.File]::ReadAllText((Join-Path $moved 'status.json'),$enc)|ConvertFrom-Json
 if($j.finalTranscript -ne ''){throw 'a late Finish changed the moved status.json'}
}
Check 'the Final transcript line follows the move' {
 $r=New-Store 'finline';$s=$r[0];$d=$r[1]
 $l=New-Object AudioEngine.LiveLine;$l.WallClock=[datetime]'2026-12-11 14:22:00';$l.Text='Final transcript: C:\x\a_Transcript.txt is spoken here';$s.Commit($l)
 $s.Finish('C:\x\a_Transcript.txt','done');$s.Dispose()
 $md=Join-Path $d 'transcript.md';$orig=[IO.File]::ReadAllText($md,$enc)
 if(-not [AudioEngine.LiveStore]::RewriteFinalTranscriptLine($md,'C:\x\a_Transcript.txt','D:\y\M - Transcript.txt')){throw 'returned false'}
 $after=[IO.File]::ReadAllText($md,$enc)
 if(([regex]::Matches($after,'(?m)^Final transcript: D:\\y\\M - Transcript\.txt$')).Count -ne 1){throw $after}
 if($after.Contains("`nFinal transcript: C:\x\a_Transcript.txt`n")){throw 'old line still there'}
 $strip={param($t,$line)$t.Replace("`n$line`n","`n")}
 if((&$strip $after 'Final transcript: D:\y\M - Transcript.txt') -cne (&$strip $orig 'Final transcript: C:\x\a_Transcript.txt')){throw 'other bytes changed'}
 if(-not $after.Contains('] Final transcript: C:\x\a_Transcript.txt is spoken here')){throw 'a transcript line was rewritten'}
 if([AudioEngine.LiveStore]::RewriteFinalTranscriptLine($md,'C:\x\a_Transcript.txt','D:\y\M - Transcript.txt')){throw 'second call returned true'}
}
Check 'RewriteStatusPaths keeps key order and other values' {
 $r=New-Store 'keeporder';$s=$r[0];$d=$r[1]
 $s.SetPartial('may "quote" at \backslash');$s.UpdateStatus(2.5,1.25,'C:\old\snap.jpg',$false);$s.Finish('C:\old\a_Transcript.txt','done');$s.Dispose()
 $sp=Join-Path $d 'status.json';$b=[IO.File]::ReadAllText($sp,$enc)|ConvertFrom-Json
 if(-not [AudioEngine.LiveStore]::RewriteStatusPaths($d,'D:\new\M.wav','D:\new\M - Transcript.txt','')){throw 'returned false'}
 $a=[IO.File]::ReadAllText($sp,$enc)|ConvertFrom-Json
 $kb=$b.PSObject.Properties.Name;$ka=$a.PSObject.Properties.Name
 if(($kb -join ',') -ne ($ka -join ',')){throw "keys $($ka -join ',')"}
 foreach($k in $kb){if(@('masterWav','finalTranscript','transcriptPath','latestSnapshot') -notcontains $k -and [string]$a.$k -cne [string]$b.$k){throw "value of $k changed: '$($b.$k)' -> '$($a.$k)'"}}
 if($a.masterWav -ne 'D:\new\M.wav' -or $a.finalTranscript -ne 'D:\new\M - Transcript.txt' -or $a.latestSnapshot -ne '' -or $a.transcriptPath -ne (Join-Path $d 'transcript.md')){throw 'paths'}
 if([AudioEngine.LiveStore]::RewriteStatusPaths((Join-Path $fixture 'no-such-session'),'a.wav','','')){throw 'true for a folder without status.json'}
}
Check 'SetFinishedWavPath refuses while recording and lets ReadSamples read the moved file' {
 Set-Field '_recRunning' $true
 try{$threw=$false;try{[AudioEngine.CoreAudio]::SetFinishedWavPath((Join-Path $fixture 'x.wav'))}catch{$threw=$_.Exception.InnerException -is [InvalidOperationException]};if(-not $threw){throw 'no InvalidOperationException while recording'}}
 finally{Set-Field '_recRunning' $false}
 $path=Open-Wav 'tomove.wav';Write-Ramp 130 30011
 $type.GetMethod('FinalizeRecordingFile',$flags).Invoke($null,@())
 Close-Wav
 if((Get-Field '_wavPath') -ne ''){throw '_wavPath not empty after close'}
 $buf=New-Object 'int16[]' 100
 if([AudioEngine.CoreAudio]::ReadSamples(0,$buf,100) -ne -1){throw 'read before SetFinishedWavPath'}
 $moved=Join-Path $fixture 'Meeting W.wav';[IO.File]::Move($path,$moved)
 [AudioEngine.CoreAudio]::SetFinishedWavPath($moved)
 if([AudioEngine.CoreAudio]::ReadSamples(0,$buf,100) -ne 100 -or $buf[5] -ne 5){throw "read from the moved file: $($buf[5])"}
}
Check 'FinishExisting appends the end marker once and rewrites status' {
 $r=New-Store 'finexist';$s=$r[0];$d=$r[1];$ptr=$r[2]
 $l=New-Object AudioEngine.LiveLine;$l.WallClock=[datetime]'2026-12-11 14:22:00';$l.Text='isa';$s.Commit($l)
 $s.UpdateStatus(0,'',$false);$s.Dispose()   # the app ended before the final pass finished
 $keys=Get-StatusKeys $d
 [AudioEngine.LiveStore]::FinishExisting($d,'C:\x\rec_Transcript.txt','finished in recovery',$ptr)
 [AudioEngine.LiveStore]::FinishExisting($d,$null,$null,$ptr)
 $md=[IO.File]::ReadAllText((Join-Path $d 'transcript.md'),$enc)
 if(([regex]::Matches($md,'--- recording finished ---')).Count -ne 1){throw "marker count: $md"}
 if(-not $md.EndsWith("[14:22:00] isa`n`n--- recording finished ---`nfinished in recovery`nFinal transcript: C:\x\rec_Transcript.txt`n")){throw $md}
 $j=[IO.File]::ReadAllText((Join-Path $d 'status.json'),$enc)|ConvertFrom-Json
 if($j.finished -ne $true -or $j.recording -ne $false -or $j.finalTranscript -ne 'C:\x\rec_Transcript.txt'){throw "status finished=$($j.finished) recording=$($j.recording) final=$($j.finalTranscript)"}
 if((Get-StatusKeys $d) -ne $keys){throw 'keys changed'}
 $p=[IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json
 if($p.sessionDir -ne $d -or $p.status -ne 'finished'){throw "pointer: $($p.sessionDir) $($p.status)"}
 # The Task 8 guard: a pointer naming another session is never moved back.
 $other=Join-Path $fixture 'newer-session-b'
 [IO.File]::WriteAllText($ptr,('{"sessionDir":'+[AudioEngine.LiveFormat]::Json($other)+',"status":"recording","updated":"2026-12-11T15:00:00+08:00"}'+"`n"),$enc)
 [AudioEngine.LiveStore]::FinishExisting($d,$null,$null,$ptr)
 if(([IO.File]::ReadAllText($ptr,$enc)|ConvertFrom-Json).sessionDir -ne $other){throw 'FinishExisting moved the pointer back'}
}
Check 'FinishExisting accepts the end marker written before the English sweep' {
 $r=New-Store 'finlegacy';$s=$r[0];$d=$r[1];$ptr=$r[2]
 $l=New-Object AudioEngine.LiveLine;$l.WallClock=[datetime]'2026-12-11 14:22:00';$l.Text='isa';$s.Commit($l)
 $s.UpdateStatus(0,'',$false);$s.Dispose()
 $legacy='--- tapos na ang recording ---'   # the end marker of sessions recorded before Task 25b
 $md=Join-Path $d 'transcript.md'
 [IO.File]::AppendAllText($md,"`n$legacy`n",$enc)
 [AudioEngine.LiveStore]::FinishExisting($d,'C:\x\rec_Transcript.txt',$null,$ptr)
 $t=[IO.File]::ReadAllText($md,$enc)
 if(([regex]::Matches($t,'--- recording finished ---')).Count -ne 0){throw "a second (new) marker: $t"}
 if(-not $t.EndsWith("[14:22:00] isa`n`n$legacy`nFinal transcript: C:\x\rec_Transcript.txt`n")){throw $t}
}
}finally{
 try{[AudioEngine.LiveStore]::MinStatusIntervalMs=1000}catch{}
 Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}
"LIVE ENGINE RESULT $pass passed, $fail failed"
if($fail){exit 1}
