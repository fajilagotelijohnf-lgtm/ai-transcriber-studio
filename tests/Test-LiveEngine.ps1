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
"LIVE ENGINE RESULT $pass passed, $fail failed"
if($fail){exit 1}
