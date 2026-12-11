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
"LIVE ENGINE RESULT $pass passed, $fail failed"
if($fail){exit 1}
