$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$source=[IO.File]::ReadAllText((Join-Path $root 'resources\Transcriber-UI.ps1'))
$match=[regex]::Match($source,"Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
$fixture=Join-Path $root ('test-results\save-after-'+[guid]::NewGuid().ToString('N'));[void][IO.Directory]::CreateDirectory($fixture)
# Each run deletes its folder at the end; only the loaded test DLL survives. Sweep those leftovers.
foreach($old in @(Get-ChildItem -LiteralPath (Join-Path $root 'test-results') -Directory -Filter 'save-after-*' -ErrorAction SilentlyContinue)){
 if($old.FullName -ne $fixture -and @(Get-ChildItem -LiteralPath $old.FullName -Recurse -File -ErrorAction SilentlyContinue|Where-Object Extension -ne '.dll').Count -eq 0){Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue}
}
try{
# Compiled to a file (not in memory), like Test-LiveEngine.
$engineDll=Join-Path $fixture 'AudioEngine.SaveAfterTest.dll'
Add-Type -TypeDefinition $match.Groups[1].Value -OutputAssembly $engineDll
Add-Type -Path $engineDll
$pass=0;$fail=0
function Reset-Hooks{
 $t=[AudioEngine.SessionMove]
 $t::ForceCrossVolume=$false;$t::FreeBytesOverride=[long]-1;$t::FailCopyAtIndex=-1;$t::FailHResult=0;$t::CrashAfterStep=-1
 $t::RetryMs=[int[]]@(100,200,400,800,1600)
}
function Check($name,[scriptblock]$body){try{&$body;$script:pass++;"PASS $name"}catch{$script:fail++;"FAIL $name : $($_.Exception.Message)"}finally{try{Reset-Hooks}catch{}}}
$script:setNo=0
$enc=New-Object Text.UTF8Encoding($false)
function New-RampWav([string]$path,[int]$seconds){
 $n=16000*$seconds;$fs=[IO.File]::Create($path);$bw=New-Object IO.BinaryWriter($fs)
 try{
  $bw.Write([Text.Encoding]::ASCII.GetBytes('RIFF'));$bw.Write([int](36+$n*2));$bw.Write([Text.Encoding]::ASCII.GetBytes('WAVEfmt '))
  $bw.Write([int]16);$bw.Write([int16]1);$bw.Write([int16]1);$bw.Write([int]16000);$bw.Write([int]32000);$bw.Write([int16]2);$bw.Write([int16]16)
  $bw.Write([Text.Encoding]::ASCII.GetBytes('data'));$bw.Write([int]($n*2))
  $buf=New-Object byte[] ($n*2)
  for($i=0;$i -lt $n;$i++){$v=$i % 32768;$buf[2*$i]=[byte]($v -band 0xFF);$buf[2*$i+1]=[byte](($v -shr 8) -band 0xFF)}
  $bw.Write($buf)
 }finally{$bw.Dispose()}
}
# A v1 set in a fresh source folder, plus a fresh empty target folder.
function New-Set{
 $script:setNo++
 $src=Join-Path $fixture ('src'+$script:setNo);$dst=Join-Path $fixture ('dst'+$script:setNo)
 [void][IO.Directory]::CreateDirectory($src);[void][IO.Directory]::CreateDirectory($dst)
 $wav=Join-Path $src 'Recording_X.wav';New-RampWav $wav 3
 [IO.File]::WriteAllText((Join-Path $src 'Recording_X_Transcript.txt'),"Master audio  : $wav`r`nhello`r`n",$enc)
 [IO.File]::WriteAllText((Join-Path $src 'Recording_X.json'),'{"segments":[]}',$enc)
 $live=Join-Path $src 'Recording_X_live';[void][IO.Directory]::CreateDirectory((Join-Path $live 'snapshots'))
 [IO.File]::WriteAllText((Join-Path $live 'transcript.md'),"# Live`n[10:15:01] hi`n",$enc)
 [IO.File]::WriteAllText((Join-Path $live 'status.json'),'{"status":"finished"}',$enc)
 [IO.File]::WriteAllText((Join-Path $live 'live-metrics.csv'),"a,b`n1,2`n",$enc)
 [IO.File]::WriteAllBytes((Join-Path $live 'snapshots\snap_101500.jpg'),[byte[]](1..200|ForEach-Object{$_ % 256}))
 New-RampWav (Join-Path $live 'audio_full_101530.wav') 1
 $items=@(
  (New-Item2 $wav (Join-Path $dst 'Team.wav') $false),
  (New-Item2 (Join-Path $src 'Recording_X_Transcript.txt') (Join-Path $dst 'Team - Transcript.txt') $false),
  (New-Item2 (Join-Path $src 'Recording_X.json') (Join-Path $dst 'Team.json') $false),
  (New-Item2 $live (Join-Path $dst 'Team - Live') $true))
 $files=@()
 foreach($it in $items){
  if($it.IsDirectory){foreach($f in [IO.Directory]::GetFiles($it.Source,'*',[IO.SearchOption]::AllDirectories)){$rel=$f.Substring($it.Source.Length);$files+=,@($f,($it.Target+$rel),(Get-Sha $f))}}
  else{$files+=,@($it.Source,$it.Target,(Get-Sha $it.Source))}
 }
 @{Src=$src;Dst=$dst;Live=$live;Wav=$wav;Items=[AudioEngine.MoveItem[]]$items;Files=$files;Journal=(Join-Path $dst 'Team.move.json')}
}
function New-Item2($s,$t,$d){$m=New-Object AudioEngine.MoveItem;$m.Source=$s;$m.Target=$t;$m.IsDirectory=$d;$m}
function Get-Sha($p){(Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash}
function Wait-Move($m,[int]$seconds=10){
 $sw=[Diagnostics.Stopwatch]::StartNew()
 while(-not $m.Done){if($sw.Elapsed.TotalSeconds -gt $seconds){throw "mover not done after $seconds s"};Start-Sleep -Milliseconds 10}
}
function Assert-AllAtTarget($set){
 foreach($f in $set.Files){
  if([IO.File]::Exists($f[0])){throw "source still exists: $($f[0])"}
  if(-not [IO.File]::Exists($f[1])){throw "target missing: $($f[1])"}
  if((Get-Sha $f[1]) -ne $f[2]){throw "target hash differs: $($f[1])"}
 }
 if([IO.Directory]::Exists($set.Live)){throw 'source live dir still exists'}
 if([IO.File]::Exists($set.Journal)){throw 'journal remains'}
 if(@(Get-ChildItem -LiteralPath $set.Dst -Recurse -Force -Filter '*.move.json').Count){throw '.move.json remains'}
}
function Assert-AllAtSource($set){
 foreach($f in $set.Files){
  if(-not [IO.File]::Exists($f[0])){throw "source missing: $($f[0])"}
  if((Get-Sha $f[0]) -ne $f[2]){throw "source hash differs: $($f[0])"}
  if([IO.File]::Exists($f[1])){throw "target exists: $($f[1])"}
 }
 foreach($it in $set.Items){if([IO.File]::Exists($it.Target) -or [IO.Directory]::Exists($it.Target)){throw "target exists: $($it.Target)"}}
}
function Assert-NoParts($set){if(@(Get-ChildItem -LiteralPath $set.Dst -Recurse -Force -Filter '*.ats-part').Count){throw '.ats-part left in the target'}}
# Every original file exists exactly once (source or target) with its original hash. Returns 'source', 'target' or 'mixed'.
function Assert-ExactlyOnce($set){
 $atS=0;$atT=0
 foreach($f in $set.Files){
  $s=[IO.File]::Exists($f[0]);$t=[IO.File]::Exists($f[1])
  if($s -and $t){throw "both copies exist: $($f[0])"}
  if(-not $s -and -not $t){throw "file lost: $($f[0])"}
  $p=if($s){$f[0]}else{$f[1]};if((Get-Sha $p) -ne $f[2]){throw "hash differs: $p"}
  if($s){$atS++}else{$atT++}
 }
 if($atT -eq 0){'source'}elseif($atS -eq 0){'target'}else{'mixed'}
}
function Set-DenyWrite($dir){$o=& icacls $dir /deny '*S-1-1-0:(W)' 2>&1;if($LASTEXITCODE){throw "icacls deny failed: $o"}}
function Clear-DenyWrite($dir){[void](& icacls $dir /remove:d '*S-1-1-0' 2>&1)}
$suffixes=[string[]]@('.wav',' - Transcript.txt','.json','.wav.transcription.log',' - Screen.mp4',' - Screen.mkv',' - Live')

Check 'names are sanitized' {
 $cases=@(@('a/b:c*?','a_b_c__'),@('CON','CON_'),@('lpt1.notes','lpt1_.notes'),@('Meeting. ','Meeting'),@('   ','Meeting'))
 foreach($c in $cases){$got=[AudioEngine.SessionNames]::Sanitize($c[0]);if($got -cne $c[1]){throw "Sanitize('$($c[0])') = '$got', expected '$($c[1])'"}}
}
Check 'collisions add (2) to the whole set' {
 $dst=Join-Path $fixture 'collide';[void][IO.Directory]::CreateDirectory($dst)
 [IO.File]::WriteAllText((Join-Path $dst 'Team - Screen.mp4'),'x')
 $err='x';$got=[AudioEngine.SessionNames]::Resolve($dst,'Team',$suffixes,[ref]$err)
 if($got -cne 'Team (2)'){throw "Resolve gave '$got'"};if($null -ne $err){throw "error '$err'"}
 [void][IO.Directory]::CreateDirectory((Join-Path $dst 'Team (2) - Live'))
 $got=[AudioEngine.SessionNames]::Resolve($dst,'Team',$suffixes,[ref]$err);if($got -cne 'Team (3)'){throw "Resolve with (2) taken gave '$got'"}
 $got=[AudioEngine.SessionNames]::Resolve($dst,'Other',$suffixes,[ref]$err);if($got -cne 'Other'){throw "Resolve free name gave '$got'"}
}
Check 'path length is checked against the folder' {
 $long=$fixture+'\'+('a'*(215-$fixture.Length-1));if($long.Length -ne 215){throw "folder length $($long.Length)"}
 $err=$null;$got=[AudioEngine.SessionNames]::Resolve($long,'Meeting 2026-12-15 10-15',$suffixes,[ref]$err)
 if($err -ne 'toolong'){throw "error '$err', name '$got'"};if($null -ne $got){throw "name '$got' for a too-long path"}
 $err='x';$got=[AudioEngine.SessionNames]::Resolve($fixture,'Meeting 2026-12-15 10-15',$suffixes,[ref]$err)
 if($null -ne $err -or $got -cne 'Meeting 2026-12-15 10-15'){throw "short folder: '$got' '$err'"}
}
Check 'same-volume move renames every item' {
 $s=New-Set
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 if(-not $m.Ok){throw "move failed: $($m.ErrorKind) $($m.ErrorMessage)"}
 Assert-AllAtTarget $s;Assert-NoParts $s
 if($m.Progress -ne 100){throw "Progress $($m.Progress)"}
}
Check 'cross-volume move copies, verifies, then deletes' {
 [AudioEngine.SessionMove]::ForceCrossVolume=$true
 $s=New-Set
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 if(-not $m.Ok){throw "move failed: $($m.ErrorKind) $($m.ErrorMessage)"}
 Assert-AllAtTarget $s;Assert-NoParts $s
}
Check 'a failed cross-volume copy keeps sources and removes partial copies' {
 [AudioEngine.SessionMove]::ForceCrossVolume=$true;[AudioEngine.SessionMove]::FailCopyAtIndex=2;[AudioEngine.SessionMove]::FailHResult=0
 $s=New-Set
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 if($m.Ok -or $m.ErrorKind -ne 'other'){throw "Ok=$($m.Ok) kind=$($m.ErrorKind)"}
 Assert-AllAtSource $s;Assert-NoParts $s
 if([IO.File]::Exists($s.Journal)){throw 'journal remains after a clean rollback'}
}
Check 'disk full is reported and nothing moves' {
 [AudioEngine.SessionMove]::ForceCrossVolume=$true;[AudioEngine.SessionMove]::FreeBytesOverride=[long]0
 $s=New-Set
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 if($m.Ok -or $m.ErrorKind -ne 'full'){throw "preflight: Ok=$($m.Ok) kind=$($m.ErrorKind)"}
 Assert-AllAtSource $s;Assert-NoParts $s
 [AudioEngine.SessionMove]::FreeBytesOverride=[long]-1;[AudioEngine.SessionMove]::FailCopyAtIndex=1;[AudioEngine.SessionMove]::FailHResult=[int]0x80070070
 $s=New-Set
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 if($m.Ok -or $m.ErrorKind -ne 'full'){throw "copy: Ok=$($m.Ok) kind=$($m.ErrorKind)"}
 Assert-AllAtSource $s;Assert-NoParts $s
}
Check 'a mover exception never reaches PowerShell' {
 # Ruling 7: FailCopyAtIndex acts only on copies, so this needs the cross-volume path.
 [AudioEngine.SessionMove]::ForceCrossVolume=$true;[AudioEngine.SessionMove]::FailCopyAtIndex=0;[AudioEngine.SessionMove]::FailHResult=[int]0x80070005
 $s=New-Set
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m 5
 if($m.Ok){throw 'Ok after an injected failure'};if([string]::IsNullOrEmpty($m.ErrorKind)){throw 'ErrorKind not set'}
 if([string]::IsNullOrEmpty($m.ErrorMessage)){throw 'ErrorMessage not set'}
 Assert-AllAtSource $s
}
Check 'directory move with an open handle inside reports in-use and moves nothing' {
 [AudioEngine.SessionMove]::RetryMs=[int[]]@(50,50)
 $s=New-Set
 $h=[IO.File]::Open((Join-Path $s.Live 'transcript.md'),'Open','Read','ReadWrite,Delete')
 try{
  $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 }finally{$h.Dispose()}
 if($m.Ok -or $m.ErrorKind -ne 'inuse'){throw "Ok=$($m.Ok) kind=$($m.ErrorKind) msg=$($m.ErrorMessage)"}
 if(-not "$($m.ErrorPath)".EndsWith('Recording_X_live')){throw "ErrorPath '$($m.ErrorPath)'"}
 Assert-AllAtSource $s
 if([IO.File]::Exists($s.Journal)){throw 'journal remains after a clean rollback'}
}
Check 'a handle released during retries lets the move finish' {
 [AudioEngine.SessionMove]::RetryMs=[int[]]@(100,200,400)
 $s=New-Set
 $h=[IO.File]::Open((Join-Path $s.Live 'transcript.md'),'Open','Read','ReadWrite,Delete')
 try{
  $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items)
  Start-Sleep -Milliseconds 150
 }finally{$h.Dispose()}
 Wait-Move $m
 if(-not $m.Ok){throw "move failed: $($m.ErrorKind) $($m.ErrorMessage)"}
 Assert-AllAtTarget $s
}
Check 'a wav open in a player is in use' {
 [AudioEngine.SessionMove]::RetryMs=[int[]]@(50,50)
 $s=New-Set
 $h=[IO.File]::Open($s.Wav,'Open','Read','Read')
 try{
  $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 }finally{$h.Dispose()}
 if($m.Ok -or $m.ErrorKind -ne 'inuse'){throw "Ok=$($m.Ok) kind=$($m.ErrorKind) msg=$($m.ErrorMessage)"}
 if($m.ErrorPath -ne $s.Wav){throw "ErrorPath '$($m.ErrorPath)'"}
 Assert-AllAtSource $s
}
Check 'missing folder and access denied' {
 $s=New-Set
 [IO.Directory]::Delete($s.Dst)
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 if($m.Ok -or $m.ErrorKind -ne 'missing'){throw "missing: Ok=$($m.Ok) kind=$($m.ErrorKind)"}
 Assert-AllAtSource $s
 $s=New-Set
 Set-DenyWrite $s.Dst
 try{
  $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 }finally{Clear-DenyWrite $s.Dst}
 if($m.Ok -or $m.ErrorKind -ne 'denied'){throw "denied: Ok=$($m.Ok) kind=$($m.ErrorKind) msg=$($m.ErrorMessage)"}
 Assert-AllAtSource $s
 if(@(Get-ChildItem -LiteralPath $s.Dst -Force).Count){throw 'the write probe left a file'}
}
Check 'crash at any step recovers to old or new place, never neither' {
 # The journal is written before the first change and after every item. CrashAfterStep=k
 # stops right after k writes, so k=0..N are the crash points (k=N: every item done, the
 # journal not yet deleted) and k=N+1 finishes normally. Rename mode: N = 1 + 4 items.
 # Copy mode: N = 3 phases x (1 + 10 entries: 3 files, the live dir, its 5 files, snapshots\).
 foreach($mode in @(@{Cross=$false;Steps=6},@{Cross=$true;Steps=34})){
  $dirs=@{}
  for($k=0;;$k++){
   if($k -gt 100){throw 'no run finished without a crash'}
   [AudioEngine.SessionMove]::ForceCrossVolume=$mode.Cross;[AudioEngine.SessionMove]::CrashAfterStep=$k
   $s=New-Set
   $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
   [AudioEngine.SessionMove]::CrashAfterStep=-1
   if($m.Ok){
    if($k -ne $mode.Steps){throw "cross=$($mode.Cross): first normal finish at k=$k, expected $($mode.Steps)"}
    Assert-AllAtTarget $s;Assert-NoParts $s;break
   }
   if($m.ErrorKind -ne 'crash'){throw "cross=$($mode.Cross) k=$k kind=$($m.ErrorKind) msg=$($m.ErrorMessage)"}
   $err='x';$ok=[AudioEngine.SessionMove]::Recover($s.Journal,[ref]$err)
   if(-not $ok){throw "cross=$($mode.Cross) k=$k Recover false: $err"}
   try{$where=Assert-ExactlyOnce $s}catch{throw "cross=$($mode.Cross) k=${k}: $($_.Exception.Message)"}
   if($where -eq 'mixed'){throw "cross=$($mode.Cross) k=${k}: the set is split between the folders"}
   $dirs[$where]=1
   Assert-NoParts $s
   if([IO.File]::Exists($s.Journal) -or [IO.File]::Exists($s.Journal+'.tmp')){throw "cross=$($mode.Cross) k=${k}: journal remains"}
  }
  if(-not $dirs['source'] -or -not $dirs['target']){throw "cross=$($mode.Cross): recovery went only to $(@($dirs.Keys) -join ',')"}
 }
}
Check 'recovery rolls back when the target cannot be written' {
 # Rename mode writes the journal once before the first change, then after each item: 3 writes = 2 items.
 [AudioEngine.SessionMove]::CrashAfterStep=3
 $s=New-Set
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 [AudioEngine.SessionMove]::CrashAfterStep=-1
 if($m.ErrorKind -ne 'crash'){throw "kind=$($m.ErrorKind)"}
 foreach($i in 0,1){if(-not [IO.File]::Exists($s.Items[$i].Target)){throw "item $i was not moved before the crash"}}
 if([IO.File]::Exists($s.Items[2].Target)){throw 'a third item was moved before the crash'}
 Set-DenyWrite $s.Dst
 try{$err='x';$ok=[AudioEngine.SessionMove]::Recover($s.Journal,[ref]$err)}finally{Clear-DenyWrite $s.Dst}
 if(-not $ok){throw "Recover false: $err"}
 Assert-AllAtSource $s
 if([IO.File]::Exists($s.Journal)){throw 'journal remains'}
}
# Copy mode: 11 journal writes in phase copy, then 1 for phase place and 1 per entry, so
# CrashAfterStep=14 stops with Team.wav and Team - Transcript.txt placed, everything else still a part.
function New-PlaceCrash{
 [AudioEngine.SessionMove]::ForceCrossVolume=$true;[AudioEngine.SessionMove]::CrashAfterStep=14
 $s=New-Set
 $m=[AudioEngine.SessionMove]::Begin($s.Dst,$s.Journal,$s.Items);Wait-Move $m
 [AudioEngine.SessionMove]::CrashAfterStep=-1
 if($m.ErrorKind -ne 'crash'){throw "kind=$($m.ErrorKind)"}
 $j=[IO.File]::ReadAllText($s.Journal)
 if($j -notmatch '"phase":"place"'){throw "journal is not in phase place: $j"}
 foreach($i in 0,1){if(-not [IO.File]::Exists($s.Items[$i].Target)){throw "item $i was not placed before the crash"}}
 if(-not [IO.File]::Exists($s.Items[2].Target+'.ats-part')){throw 'item 2 is not a part'}
 $s.JournalText=$j
 $s
}
Check 'a copy rollback stopped halfway is rolled back at next start' {
 # A failed live run in phase place marks its rollback (phase copy) before it deletes its copies.
 # Emulate that cleanup stopping after it deleted one of the two placed targets.
 $s=New-PlaceCrash
 [IO.File]::WriteAllText($s.Journal,$s.JournalText.Replace('"phase":"place"','"phase":"copy"'),$enc)
 [IO.File]::Delete($s.Items[0].Target)
 $err='x';$ok=[AudioEngine.SessionMove]::Recover($s.Journal,[ref]$err)
 if(-not $ok -or $null -ne $err){throw "Recover ok=$ok error '$err'"}
 Assert-AllAtSource $s;Assert-NoParts $s
 if([IO.File]::Exists($s.Journal)){throw 'journal remains'}
}
Check 'forward recovery with a missing copy fails and deletes no source' {
 # Phase place, but a placed target is gone: the move cannot finish forward. It must not be
 # reported as moved, and no source may be deleted.
 $s=New-PlaceCrash
 [IO.File]::Delete($s.Items[0].Target)
 $err=$null;$ok=[AudioEngine.SessionMove]::Recover($s.Journal,[ref]$err)
 if($ok){throw "Recover true, error '$err'"}
 if("$err" -notmatch 'missing'){throw "error '$err'"}
 if(-not [IO.File]::Exists($s.Journal)){throw 'journal deleted'}
 foreach($f in $s.Files){
  if(-not [IO.File]::Exists($f[0])){throw "source deleted: $($f[0])"}
  if((Get-Sha $f[0]) -ne $f[2]){throw "source hash differs: $($f[0])"}
 }
}
Check 'json reader' {
 $v=[AudioEngine.JsonLite]::Parse('{"a":[1,"x",true,null],"b":{"c":"\u00e9"}}')
 if($v -isnot [Collections.Generic.Dictionary[string,object]]){throw "root is $($v.GetType())"}
 $a=$v['a'];if($a -isnot [Collections.Generic.List[object]] -or $a.Count -ne 4){throw 'a is not a 4-item list'}
 if($a[0] -isnot [double] -or $a[0] -ne 1){throw "a[0]=$($a[0])"};if($a[1] -cne 'x'){throw "a[1]=$($a[1])"}
 if($a[2] -isnot [bool] -or -not $a[2]){throw "a[2]=$($a[2])"};if($null -ne $a[3]){throw 'a[3] not null'}
 if($v['b']['c'] -cne [string][char]0xE9){throw "b.c=$($v['b']['c'])"}
 $n=[AudioEngine.JsonLite]::Parse(' [-1.5e2, "q\"\\\/\n", {}] ');if($n[0] -ne -150 -or $n[1] -cne "q`"\/`n" -or $n[2].Count -ne 0){throw 'escapes or numbers wrong'}
 foreach($bad in @('{"a":}','[1,]','{"a":1} x','"abc','')){$threw=$false;try{[void][AudioEngine.JsonLite]::Parse($bad)}catch{$threw=$true};if(-not $threw){throw "no error for '$bad'"}}
}
}finally{
 try{Reset-Hooks}catch{}
 Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}
"SAVE AFTER RESULT $pass passed, $fail failed"
if($fail){exit 1}
