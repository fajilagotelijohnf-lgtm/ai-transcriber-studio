$ErrorActionPreference='Continue'
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Run with powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File tests\Test-LiveUi.ps1' }
$root=Split-Path -Parent $PSScriptRoot
$path=Join-Path $root 'resources\Transcriber-UI.ps1'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$fixture=Join-Path $root ('test-results\live-ui-'+[guid]::NewGuid().ToString('N'));[void][IO.Directory]::CreateDirectory($fixture)
# Each run deletes its folder at the end; only the loaded test DLL survives. Sweep those leftovers.
foreach($old in @(Get-ChildItem -LiteralPath (Join-Path $root 'test-results') -Directory -Filter 'live-ui-*' -ErrorAction SilentlyContinue)){
 if($old.FullName -ne $fixture -and @(Get-ChildItem -LiteralPath $old.FullName -Recurse -File -ErrorAction SilentlyContinue|Where-Object Extension -ne '.dll').Count -eq 0){Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue}
}
try{

# The AudioEngine block (ProcRunner, WhisperServerClient, LiveStore, LiveTranscriber), compiled the way Test-LiveEngine.ps1 does.
$source=[IO.File]::ReadAllText($path)
$match=[regex]::Match($source,"Add-Type -TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
$engineDll=Join-Path $fixture 'AudioEngine.LiveUiTest.dll'
Add-Type -TypeDefinition $match.Groups[1].Value -OutputAssembly $engineDll
Add-Type -Path $engineDll
# The ScreenTools block too: the transcript feed keeps its view with ScreenTools.FeedNative (Task 20).
$stBlocks=[regex]::Matches($source,"Add-Type (?:-ReferencedAssemblies [^\r\n]+ )?-TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
if(-not ('ScreenTools.HotkeyWindow' -as [type])){Add-Type -ReferencedAssemblies System.Windows.Forms,System.Drawing -TypeDefinition $stBlocks[1].Groups[1].Value}
# The third block (Task 24, DPAPI key storage), found by its guard marker.
$ckAt=$source.IndexOf("PSTypeName]'CloudKey.KeyStore'")
if($ckAt -gt 0 -and -not ('CloudKey.KeyStore' -as [type])){
 $ck=[regex]::Match($source.Substring($ckAt),"-TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
 if($ck.Success){Add-Type -ReferencedAssemblies System.Security -TypeDefinition $ck.Groups[1].Value}
}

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
    public volatile bool Dead;   // a crashed server: in-flight requests get the connection dropped, no reply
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
        else if (path.StartsWith("/inference")) { LastPath = path; LastHeaders = hs; LastBody = Encoding.GetEncoding(28591).GetString(body, 0, got); json = InferenceBody; status = InferenceStatus; for (int w = 0; w < DelayMs && !Dead; w += 10) Thread.Sleep(10); if (Dead) return; }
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
$names=@('ConvertTo-CmdArg','Resolve-Language','Add-Line','Remove-FeedPartial','Reset-LiveFeed','Update-LiveFeed','Get-LiveDelaySeconds','Get-LiveLagSeconds','Get-LiveLoadingSeconds','Get-LiveEndNote',
 'Get-FreeLoopbackPort','Get-LiveServerArgs','Test-LoopbackListening','Get-LiveLanguageMode','Start-LiveEngine','Start-LiveServerAttempt','Step-LiveEngine',
 'Set-LiveEngineReady','Switch-LiveFallback','Remove-LiveServer','Invoke-LiveDrain','Stop-LiveEngine',
 'Get-LiveLanguageLabel','Get-LiveModelName','Get-ModelStatusText','Update-LiveLanguage','Restore-LanguageSelection','Update-ModelCombos','Get-LangCode','Get-FinalPassLanguage','Read-LiveServerLog','Get-LiveServerLogTail','Add-LiveChunkLine','Copy-ForAi','Copy-LiveAudio','Get-CopyRangeLabel','Show-Toast','Hide-Toast','Test-ClipboardBusy','Get-SplitArrowZone','Initialize-CopyAiButton','Update-ScreenSlowHint','Get-AgentConnectText','Copy-AgentConnectText','New-ConnectAgentDialog','Clear-FinishedChildren','Invoke-HotkeyTick',
 'Switch-CloudToLocal',
 'Get-LiveServerThreads','Get-LiveModelOrder','Get-LiveModelLabel','Get-ModelPrettyName','Get-SmallSuggestion','Invoke-SmallSuggestion','Show-AppPrompt','New-AppPromptForm','Open-AppLink','Get-SelectedModel','Export-AppSettings',
 'Get-LagPillText','Get-LagPillTip','Set-LagPillTip','Get-LagBannerText','Update-LagPill','Step-LagWarning','Reset-LagWarning','Stop-LagWarning','Switch-LiveModelNow','Set-FeedBanner','Show-Banner','Hide-Banner','Close-Banner','Invoke-BannerAction','Add-LiveMetricNote',
 'New-FinalPassJob','Add-FinalPassJob','Step-FinalPassJobs','Get-ActiveFinalPassJobs','Stop-FinalPassJobs','Confirm-CloseWithJobs','Suspend-FinalPassJobs','Resume-FinalPassJobs',
 'Test-FinalPassShown','Start-FinalPassRunner','Start-FinalPassWhisper','Receive-FinalPassRunner','Set-FinalPassFailed','Close-FinalPassJob','Close-FinalPassStore',
 'Get-ConvertArgs','Get-GainArgs','Get-GainDb','Format-Transcript','Save-Transcript','New-OutputJob','Close-OutputJob','Build-WhisperArgs','Exit-RecordStop',
 'Get-SessionMasterWav','Update-TranscriptHeaderPaths',
 'New-DoneSession','New-DoneEntry','Get-DoneDefaultName','Get-DoneDefaultFolder','Get-DoneTranscriptPath','Get-DoneFileList','Format-DoneFilesText','Get-DoneMoveItems',
 'Write-AppLog','Sync-DoneEntryFields','Set-DoneFinishFailed','Set-PendingSaveError','Set-DoneFieldsText','Get-DoneProgressCore','Get-DoneWarningText',
 'Get-DoneStateText','Get-DoneProgressText','Get-DoneTitleText','Save-DoneEntryFields','Update-DonePanel','Show-DoneEntry','Hide-DonePanel','Set-DonePanel',
 'Invoke-DoneListPick','Invoke-DoneNew','Invoke-DoneOpen','Update-DoneList','Request-DoneSave','Test-DoneReady','Start-DoneMove','Complete-DoneMove','Step-DoneSaves',
 'Get-DoneErrorText','Get-DoneScreenJob','Set-DoneError','Test-DoneJournalKept','Write-PendingSaves','Read-PendingSaves','Complete-SessionMove','Complete-JoblessStop','Restore-RecordControls','Test-DoneTranscriptExists',
 'Complete-FinalPassStore','Read-SharedText','Read-SessionStatus','Test-PlaceholderDir','Get-SessionDisplayName','Get-SessionWavDuration','Get-DeclinedFinals','Add-DeclinedFinal','Get-RecoveryOfferText','Move-RecoverySessionDir',
 'Find-UnfinishedSessions','Get-RecoveredJobArgs','Get-RecoveryMap','Invoke-StartupRecovery','Show-NextRecoveryOffer','Invoke-RecoveryOfferAnswer','Clear-RecoveryOffers',
 'Start-CopyAudio','Step-CopyAudio','Get-CopyAudioMinutes','Get-CopyAudioButtonText','Set-CopyAudioMinutes','New-CopyAudioMenu','Initialize-CopyAudioMenu',
 'Invoke-CopyAudio','Invoke-CopyAudioMenuItem','Initialize-SplitButton','Invoke-CopyForAiButton','Wait-CopyAudio','Complete-CopyAudio',
 'ConvertFrom-RangeTime','Get-RangeTimeText','Get-RangeDurationText','Get-RangeLineIndex','Get-RangeTextSample','New-AudioRangeDialog','Update-RangeDialog','Sync-RangeFromHandles','Sync-RangeFromText',
 'Set-RangeHandle','Set-RangeNow','Invoke-RangeAll','Complete-AudioRangeDialog','Get-RangeBarX','Get-RangeBarSample','Invoke-RangeBarMouse','Invoke-RangeBarPaint','Show-AudioRangeDialog',
 'Set-EngineSectionLocked','Sync-LanguageCombos','Set-LiveThreadsSetting',
 'Get-CloudEndpoint','Get-CloudKeyPresent','Get-CloudKeyStatusText','Update-CloudKeyStatus','Get-CloudNoticeText','Set-EngineChoice','Sync-EngineRadios',
 'Invoke-CloudKeyTest','Step-CloudKeyTest','Stop-CloudKeyTest','Save-TypedCloudKey','Remove-CloudKey','Test-CloudKeyCopyKey','Initialize-CloudKeyBox','Switch-CloudKeyShown',
 'Resolve-RecordEngine','Get-CloudCostText','Get-SingleInstanceNames','Enter-SingleInstance','Exit-SingleInstance',
 'Update-LevelDots',
 'Enter-FeedEdit','Exit-FeedEdit','Add-FeedText','Add-FeedLine','Limit-FeedLength','Test-FeedAtBottom','Invoke-FeedNewLines','Update-NewLinesPlace','Get-FeedLineAt',
 'Get-FeedSelectionLines','Get-FeedSelectionText','Get-FeedSelectionLabel','Update-FeedSelection','Update-FeedMenu','Copy-SelectedText','Invoke-FeedCopyAudio','Invoke-FeedCopyText','Invoke-FeedCaretPick',
 'Get-FitText','Set-FitText','Get-WordCut','Get-LanguageCaption','Get-AppErrorText','Get-WrapTextHeight')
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
$Theme=@{Ink=[Drawing.Color]::FromArgb(15,23,42);InkSoft=[Drawing.Color]::FromArgb(71,85,105);InkMuted=[Drawing.Color]::FromArgb(130,143,163);Amber=[Drawing.Color]::FromArgb(217,119,6);AmberSoft=[Drawing.Color]::FromArgb(255,251,235);Danger=[Drawing.Color]::FromArgb(220,38,38);Accent=[Drawing.Color]::FromArgb(37,99,235);AccentSoft=[Drawing.Color]::FromArgb(239,246,255);Border=[Drawing.Color]::FromArgb(226,232,240)}
$form=New-Object Windows.Forms.Form
$txtLiveFeed=New-Object Windows.Forms.RichTextBox;$txtLiveFeed.ReadOnly=$true;$txtLiveFeed.ForeColor=$Theme.Ink;$txtLiveFeed.DetectUrls=$false
$form.Controls.Add($txtLiveFeed);$null=$txtLiveFeed.Handle
$lblStreamInfo=New-Object Windows.Forms.Label;$lblStreamInfo.Width=2000   # as wide as the real caption line, so nothing is cut to fit
$pillLive=[pscustomobject]@{Caption='';Tone='idle';Tip=''}
$pillLag=[pscustomobject]@{Caption='';Tone='idle';Visible=$false}
$pnlBanner=New-Object Windows.Forms.Panel;$pnlBanner.Visible=$false
$lblBanner=New-Object Windows.Forms.Label;$pnlBanner.Controls.Add($lblBanner)
$btnBannerAction=New-Object Windows.Forms.Button;$btnBannerAlt=New-Object Windows.Forms.Button;$btnBannerClose=New-Object Windows.Forms.Button
foreach($b in @($btnBannerAction,$btnBannerAlt,$btnBannerClose)){$pnlBanner.Controls.Add($b)}
$btnCopyAudio=New-Object Windows.Forms.Button;$btnCopyAudio.Text='Copy Audio';$mnuCopyAudio=New-Object Windows.Forms.ContextMenuStrip   # Task 15 split button
$lblToast=New-Object Windows.Forms.Label;$lblToast.Visible=$false   # Task 19 note row of the banner area
# Task 17 Settings panel stand-ins. Parentless, so Enabled and Visible read back what was set.
$cmbLiveThreads=New-Object Windows.Forms.ComboBox;[void]$cmbLiveThreads.Items.AddRange(@('Automatic','4','5','6','7','8','9','10','11','12'))
$lblEngineLocked=New-Object Windows.Forms.Label;$lblEngineLocked.Visible=$false
$cmbDefaultLang=New-Object Windows.Forms.ComboBox
# Task 24 cloud controls of the Live engine section. Parentless, so each radio keeps what was set.
$rdoEngineLocal=New-Object Windows.Forms.RadioButton;$rdoEngineLocal.Checked=$true;$rdoEngineCloud=New-Object Windows.Forms.RadioButton
$txtCloudKey=New-Object Windows.Forms.TextBox;$txtCloudKey.UseSystemPasswordChar=$true
$btnCloudKeyShow=New-Object Windows.Forms.Button;$btnCloudKeyShow.Text='Show';$btnCloudKeyTest=New-Object Windows.Forms.Button;$btnCloudKeyDelete=New-Object Windows.Forms.Button
$lblCloudKeyStatus=New-Object Windows.Forms.Label
$cloudProbeTimer=New-Object Windows.Forms.Timer;$cloudProbeTimer.Interval=200
$script:CloudKeyPath=Join-Path $fixture 'appdata\AITranscriberStudio\cloud-key.bin'   # never the real %LOCALAPPDATA%
$script:liveEngineChoice='local'
$picLevels=New-Object Windows.Forms.PictureBox   # Task 18 control bar level dots
# Task 20 transcript floats and menu. Parentless, so Visible reads back what was set; the click is wired as the app wires it.
$btnNewLines=New-Object Windows.Forms.Button;$btnNewLines.Visible=$false;$btnNewLines.Add_Click({Invoke-FeedNewLines})
$pnlSelBar=New-Object Windows.Forms.Panel;$pnlSelBar.Visible=$false
$btnSelAudio=New-Object Windows.Forms.Button;$btnSelText=New-Object Windows.Forms.Button;$pnlSelBar.Controls.AddRange(@($btnSelAudio,$btnSelText))
$mnuFeed=New-Object Windows.Forms.ContextMenuStrip;$mnuFeedAudio=New-Object Windows.Forms.ToolStripMenuItem;$mnuFeedText=New-Object Windows.Forms.ToolStripMenuItem
[void]$mnuFeed.Items.Add($mnuFeedAudio);[void]$mnuFeed.Items.Add($mnuFeedText)
function Update-FeedLayout{}   # shell-range layout; Test-Layout checks it
function Set-Pill($Pill,[string]$Caption,[string]$Tone='idle',[string]$Tip=''){if($Pill){$Pill.Caption=$Caption;$Pill.Tone=$Tone;if($Pill.PSObject.Properties['Tip']){$Pill.Tip=$Tip}}}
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
$SettingsPath=Join-Path $fixture 'settings.json'   # Export-AppSettings writes here, never to %APPDATA%
$script:Settings=@{LiveThreads=0}                  # SETTINGS does not run here; Start-LiveServerAttempt reads LiveThreads
$script:LiveThreadsAutoCap=9                       # STATE value (checked against the source below)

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
 $script:copyAudioJob=$null
 $script:liveResumeSample=0;$script:cloudStreamedSeconds=0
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
 Require ($lblStreamInfo.Text -eq 'Live Engine: Basic (Slower)') "label [$($lblStreamInfo.Text)]"
 Require ($script:childProcs.Count -eq 0) 'dead runners left in childProcs'
 Require ($null -ne $script:liveStore) 'fallback lost the live store'
 Require ($script:liveStore.Info.Engine -eq 'fallback') "store engine [$($script:liveStore.Info.Engine)]"
}

Check 'missing whisper-server falls back without starting anything' {
 $saved=$WhisperDir;$WhisperDir=Join-Path $fixture 'old-install';[void][IO.Directory]::CreateDirectory($WhisperDir)
 try{
  $dir=New-SessionDir
  $r=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir $dir
  Require ($r -eq $false) "returned [$r]";Require ($script:startCalls.Count -eq 0) 'started a process';Require ($script:liveEngine -eq 'fallback') 'not fallback'
  $fs=New-Object IO.FileStream((Join-Path $dir 'transcript.md'),[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]'ReadWrite,Delete')
  try{$md=(New-Object IO.StreamReader($fs)).ReadToEnd()}finally{$fs.Dispose()}
  Require (($md -split "`n")[1] -match 'Engine: fallback$') ('transcript.md header: '+($md -split "`n")[1])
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
  Require ($lblStreamInfo.Text -eq 'Live Engine: Basic (Slower)') "label [$($lblStreamInfo.Text)]"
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

Check 'server death mid-request: the utterance is retried on the restarted server and failures reset' {
 $flags=[Reflection.BindingFlags]'Static,NonPublic';$ca=[AudioEngine.CoreAudio]
 $tail=$ca.GetField('_tail',$flags).GetValue($null)
 for($i=8000;$i -lt 40000;$i++){$tail[$i]=[int16](9830*[Math]::Sin(2*[Math]::PI*440*$i/16000.0))}
 $ca.GetField('_totalSamples',$flags).SetValue($null,[long]56000)
 $srv=New-Object FakeWhisperServer;$srv2=New-Object FakeWhisperServer
 try{
  $srv.InferenceBody='{"text":" kumusta po","language":"tagalog"}';$srv.DelayMs=5000
  $srv2.InferenceBody='{"text":" kumusta po","language":"tagalog"}'
  Use-FakePort $srv.Port
  $null=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($script:liveEngineState -eq 'ready') 'not ready'
  $t=$script:liveTranscriber
  $sw=[Diagnostics.Stopwatch]::StartNew();while(-not $srv.LastPath -and $sw.ElapsedMilliseconds -lt 8000){Start-Sleep -Milliseconds 20}
  Require ($srv.LastPath) 'no request reached the first server'
  $t.GetType().GetField('_failures',[Reflection.BindingFlags]'Instance,NonPublic').SetValue($t,2)   # failures from just before the crash
  # whisper-server dies with the commit in flight: the connection drops and the port closes.
  $srv.Dead=$true;$srv.Dispose();$script:runners[0].HasExited=$true
  Start-Sleep -Milliseconds 300   # the UI notices on its next 250 ms tick
  Use-FakePort $srv2.Port
  Step-LiveEngine
  Require ($script:liveServerRestarts -eq 1 -and $script:startCalls.Count -eq 2) "restarts $($script:liveServerRestarts) calls $($script:startCalls.Count)"
  Step-LiveEngine
  Require ($script:liveEngineState -eq 'ready') "state after restart [$($script:liveEngineState)]"
  Require ($t.ConsecutiveFailures -eq 0) "failures carried across the restart: $($t.ConsecutiveFailures)"
  $sw.Restart();while($script:liveStore.Lines().Length -lt 1 -and $sw.ElapsedMilliseconds -lt 10000){Start-Sleep -Milliseconds 50}
  $texts=@($script:liveStore.Lines()|ForEach-Object{$_.Text})
  Require ($texts.Count -ge 1 -and $texts[0] -eq 'kumusta po') ('lines: '+($texts -join '|'))
  Require (-not ($texts -contains '[could not transcribe this part]')) 'the in-flight utterance was marked failed'
  Require ($script:liveEngine -eq 'server' -and $t.ConsecutiveFailures -eq 0) "engine [$($script:liveEngine)] failures $($t.ConsecutiveFailures)"
 }finally{$srv.Dispose();$srv2.Dispose();$ca.GetField('_totalSamples',$flags).SetValue($null,[long]0);[Array]::Clear($tail,0,$tail.Length)}
}
Check 'feed shows committed lines in ink and the partial in muted gray' {
 $info=New-Object AudioEngine.LiveSessionInfo;$info.StartLocal=[datetime]'2026-12-11 14:21:00';$info.Model='small';$info.LanguageLabel='auto-detecting';$info.Engine='server';$info.MasterWav='';$info.FinalTranscript=''
 $script:liveStore=New-Object AudioEngine.LiveStore((New-SessionDir),$info,'')
 $script:liveEngine='server';$script:liveEngineState='ready'
 $txtLiveFeed.Clear();Reset-LiveFeed
 Add-Line $txtLiveFeed 'Session Started'
 foreach($i in 1..2){$l=New-Object AudioEngine.LiveLine;$l.StartSample=$i*16000;$l.WallClock=$info.StartLocal.AddSeconds($i);$l.Text="line $i";$script:liveStore.Commit($l)}
 $script:liveStore.SetPartial('ongoing words')
 Update-LiveFeed
 $lines=$txtLiveFeed.Text -split "`n"
 Require ($lines[1] -eq '[14:21:01]  line 1' -and $lines[2] -eq '[14:21:02]  line 2') ("committed lines: "+($lines -join '|'))
 Require ($lines[-1] -match 'ongoing words$') ("partial not last: "+($lines -join '|'))
 $at=$txtLiveFeed.Text.LastIndexOf('ongoing');$txtLiveFeed.Select($at,1)
 # A first partial has no stable prefix yet (Task 20): all of it is the light italic part.
 Require ($txtLiveFeed.SelectionColor.ToArgb() -eq $Theme.InkMuted.ToArgb() -and $txtLiveFeed.SelectionFont.Italic) "partial colour $($txtLiveFeed.SelectionColor) italic $($txtLiveFeed.SelectionFont.Italic)"
 $at=$txtLiveFeed.Text.IndexOf('line 2');$txtLiveFeed.Select($at,1)
 Require ($txtLiveFeed.SelectionColor.ToArgb() -eq $Theme.Ink.ToArgb()) "committed colour $($txtLiveFeed.SelectionColor)"
 $l=New-Object AudioEngine.LiveLine;$l.StartSample=48000;$l.WallClock=$info.StartLocal.AddSeconds(3);$l.Text='line 3';$script:liveStore.Commit($l)
 $script:liveStore.SetPartial('next words')
 Update-LiveFeed
 $text=$txtLiveFeed.Text
 Require ($text -notmatch 'ongoing words') 'old partial left behind'
 Require (([regex]::Matches($text,'line 3')).Count -eq 1) 'line 3 not rendered exactly once'
 Require ($text.TrimEnd() -match 'next words$') 'new partial not last'
 Add-Line $txtLiveFeed '[Warning] status'
 $text=$txtLiveFeed.Text
 Require ($text -notmatch 'next words') 'partial not cleared before a status line'
 Require ($text.TrimEnd() -match '\[warning\] status$') 'status line not last'
 $script:liveStore.SetPartial('again');Update-LiveFeed
 Require ($txtLiveFeed.Text.TrimEnd() -match 'again$') 'partial not redrawn after a status line'
 Require ($lblStreamInfo.Text -match ('^'+$bullet+' Local '+$dot+' Language: Auto-Detecting$')) "label [$($lblStreamInfo.Text)]"
}

Check 'lag pill tone follows the thresholds' {
 $script:liveEngine='server'
 foreach($v in @(@(0,'ok'),@(4.99,'ok'),@(5,'busy'),@(15,'busy'),@(15.01,'error'))){
  $tone=[AudioEngine.LagWarning]::Tone($v[0])
  Require ($tone -eq $v[1]) "Tone($($v[0])) [$tone], want $($v[1])"
  Update-LagPill $v[0]
  Require ($pillLag.Tone -eq $v[1]) "pill tone at $($v[0]) [$($pillLag.Tone)]"
 }
 Require ($pillLag.Caption -ceq ('Live '+$dot+' 15.0 s')) "pill caption [$($pillLag.Caption)]"
}

Check 'Get-LiveLagSeconds mirrors the engine states' {
 $flags=[Reflection.BindingFlags]'Static,NonPublic';$ca=[AudioEngine.CoreAudio]
 try{
  $script:liveEngine='server';$script:liveEngineState='ready';$script:liveTranscriber=[pscustomobject]@{LagSeconds=2.5;DelaySeconds=9.0}
  $v=Get-LiveLagSeconds;Require ($v -eq 2.5) "transcriber lag $v"
  $script:liveTranscriber=$null;$script:liveEngineState='loading'
  $ca.GetField('_totalSamples',$flags).SetValue($null,[long]32000)
  $v=Get-LiveLagSeconds;Require ($v -eq 2.0) "loading lag $v"
  $script:liveEngineState='stopped'
  $v=Get-LiveLagSeconds;Require ($v -eq 0) "stopped lag $v"
  $script:liveEngine='';$script:liveEngineState=''
  $v=Get-LiveLagSeconds;Require ($v -eq 0) "no engine lag $v"
 }finally{$ca.GetField('_totalSamples',$flags).SetValue($null,[long]0)}
}

# Task 23: a stand-in for a cloud engine that has given up, in a recording whose store already exists.
function New-CloudStandIn([int]$Auth=0){
 $c=[pscustomobject]@{GaveUp=$true;FirstUnfinalSample=[long]48000;AuthErrorCode=$Auth;StreamedSeconds=30.0;LastError='Soniox closed the connection';Stops=0;Disposed=$false;Notes=(New-Object Collections.ArrayList)}
 $c|Add-Member ScriptMethod Stop {param($ms)$this.Stops++;return $true}
 $c|Add-Member ScriptMethod Dispose {$this.Disposed=$true}
 $c|Add-Member ScriptMethod NoteMetric {param($n)[void]$this.Notes.Add([string]$n)}
 return $c
}
function Start-CloudStandIn([int]$Auth=0){
 if($script:liveStore){try{$script:liveStore.Dispose()}catch{}}
 $dir=New-SessionDir
 $info=New-Object AudioEngine.LiveSessionInfo;$info.StartLocal=[datetime]'2026-12-11 14:21:00';$info.Model='stt-rt-v6';$info.LanguageLabel='Taglish';$info.Engine='cloud';$info.MasterWav='';$info.FinalTranscript=''
 $script:liveStore=New-Object AudioEngine.LiveStore($dir,$info,'')
 $script:liveSessionDir=$dir;$script:liveModel=$model;$script:liveLanguageMode='taglish';$script:liveVocabulary=''
 $script:liveGate=$null;$script:liveClient=$null;$script:liveServer=$null;$script:livePendingNotes=@()
 $script:liveResumeSample=0;$script:cloudStreamedSeconds=0
 $c=New-CloudStandIn $Auth
 $script:liveEngine='cloud';$script:liveEngineState='ready';$script:liveTranscriber=$c
 $txtLiveFeed.Clear();Hide-Banner
 return $c
}
$fallbackTail=' This recording now uses Local.'

# Ruling 28: text never ends in an ellipsis. Text cut to fit stops at a word with no glyph.
Check 'text cut to fit stops at a word boundary with no ellipsis glyph' {
 $f=New-Object Drawing.Font('Segoe UI',9)
 try{
  $t='Audio kept. The final transcript could not be started because the model file is missing.'
  Require ((Get-FitText $t $f 5000) -ceq $t) 'a text that fits was changed'
  $w=[Windows.Forms.TextRenderer]::MeasureText('Audio kept. The final transcript',$f).Width+2
  $cut=Get-FitText $t $f $w
  Require ($cut -ceq 'Audio kept. The final transcript') "cut [$cut]"
  Require ([Windows.Forms.TextRenderer]::MeasureText($cut,$f).Width -le $w) 'the cut text does not fit'
  $one=Get-FitText 'Supercalifragilisticexpialidocious' $f 40
  Require ($one.Length -gt 0 -and 'Supercalifragilisticexpialidocious'.StartsWith($one) -and [Windows.Forms.TextRenderer]::MeasureText($one,$f).Width -le 40) "one long word [$one]"
  foreach($x in @($cut,$one)){Require (-not $x.EndsWith('...') -and -not $x.Contains([string][char]0x2026)) "glyph in [$x]"}
  Require ((Get-FitText 'Waiting for the device: C:\very\long\path' $f ([Windows.Forms.TextRenderer]::MeasureText('Waiting for the device:',$f).Width+2)) -ceq 'Waiting for the device') 'a cut keeps a trailing colon'
  # An unbalanced opening bracket is cut back with its word (m2).
  $dev='Realtek HD Audio 2nd output (Realtek(R) Audio)'
  $w2=[Windows.Forms.TextRenderer]::MeasureText('Realtek HD Audio 2nd output (Realtek(R)',$f).Width+2
  $b=Get-FitText $dev $f $w2
  Require ($b -ceq 'Realtek HD Audio 2nd output') "bracket cut [$b]"
  $w3=[Windows.Forms.TextRenderer]::MeasureText('Mic [USB Audio Device] x',$f).Width
  $b3=Get-FitText 'Mic [USB Audio Device] extra words' $f ([Windows.Forms.TextRenderer]::MeasureText('Mic [USB Audio',$f).Width+2)
  Require ($b3 -ceq 'Mic') "square bracket cut [$b3]"
  $b4=Get-FitText 'Headset (Realtek) Audio output device' $f ([Windows.Forms.TextRenderer]::MeasureText('Headset (Realtek) Audio output',$f).Width+2)
  Require ($b4 -ceq 'Headset (Realtek) Audio output') "balanced brackets kept [$b4]"
 }finally{$f.Dispose()}
 $l=New-Object Windows.Forms.Label;$l.Width=120;$tip=New-Object Windows.Forms.ToolTip
 try{
  Set-FitText $l 'Audio kept. The final transcript could not be started.' $tip
  Require ($l.Text.Length -lt 50 -and -not $l.Text.EndsWith([string][char]0x2026) -and $tip.GetToolTip($l) -ceq 'Audio kept. The final transcript could not be started.') "label [$($l.Text)] tip [$($tip.GetToolTip($l))]"
  $l.Width=2000
  Require ($l.Text -ceq 'Audio kept. The final transcript could not be started.' -and $tip.GetToolTip($l) -ceq '') "after a resize [$($l.Text)] tip [$($tip.GetToolTip($l))]"
  Set-FitText $l 'Short' $null
  Require ($l.Text -ceq 'Short') 'no tooltip object'
 }finally{$tip.Dispose();$l.Dispose()}
}

Check 'window titles are cut at a word with no ellipsis glyph' {
 Require ((Get-WordCut 'Zoom Meeting' 40) -ceq 'Zoom Meeting') 'a short title changed'
 $t='Quarterly planning review - Microsoft Teams meeting with the regional leads'
 $c=Get-WordCut $t 40
 Require ($c.Length -le 40 -and $t.StartsWith($c) -and $t[$c.Length] -eq ' ' -and -not $c.EndsWith(' ')) "cut [$c]"
 Require ($c -ceq 'Quarterly planning review - Microsoft') "cut [$c]"
 $n=Get-WordCut ('x'*90) 70
 Require ($n.Length -eq 70) "no space [$($n.Length)]"
}

Check 'the error box cuts a long error at a word and points to app.log' {
 $long=('word '*400).Trim()
 $msg=Get-AppErrorText $long
 Require ($msg.StartsWith('Something went wrong, but the app is still running.')) "start [$($msg.Substring(0,40))]"
 Require ($msg.EndsWith('The full error is in app.log.') -and -not $msg.Contains('...') -and -not $msg.Contains([string][char]0x2026)) 'no app.log pointer or a glyph'
 $body=$msg.Substring(0,$msg.Length-'The full error is in app.log.'.Length).TrimEnd()
 Require ($body.EndsWith('word') -and $body.Length -lt 1000) "body end [$($body.Substring($body.Length-20))]"
 $short=Get-AppErrorText 'Disk is full.'
 Require ($short.Contains('Disk is full.') -and -not $short.Contains('app.log')) "short [$short]"
}

Check 'the stream caption shows the language in Title Case' {
 Require ((Get-LanguageCaption 'auto-detecting') -ceq 'Auto-Detecting') 'auto'
 Require ((Get-LanguageCaption ('Taglish (tl) '+[char]0xB7+' auto')) -ceq ('Taglish (tl) '+[char]0xB7+' Auto')) 'locked auto'
 Require ((Get-LanguageCaption 'English (en)') -ceq 'English (en)') 'plain'
}

Check 'a cloud recording names Cloud in the stream label' {
 $c=Start-CloudStandIn
 $savedSnap=$script:snapActive
 try{
  $script:snapActive=$false;$lblStreamInfo.Text='Speakers 48 kHz stereo'
  $script:liveStore.SetPartial('kumusta');Update-LiveFeed -Force
  $want=$bullet+' Cloud (Soniox) '+$dot+' Language: Taglish'
  Require ($lblStreamInfo.Text -ceq $want) "label [$($lblStreamInfo.Text)]"
  # The snapshot note shows on Cloud as it does on Local.
  function Get-SnapLabel { 'Zoom Meeting' }
  $script:snapActive=$true
  $script:liveStore.SetPartial('kumusta po');Update-LiveFeed -Force
  Require ($lblStreamInfo.Text -ceq ($want+' '+$dot+' Capturing Zoom Meeting')) "label with snapshots [$($lblStreamInfo.Text)]"
 }finally{$script:snapActive=$savedSnap;$script:liveTranscriber=$null;$script:liveEngine=$null}
}

Check 'cloud gives up and local takes over from the first non-final sample' {
 $srv=New-Object FakeWhisperServer
 try{
  $srv.HealthStatus=503;Use-FakePort $srv.Port
  $c=Start-CloudStandIn
  Step-LiveEngine
  Require ($script:startCalls.Count -eq 1) "whisper-server starts: $($script:startCalls.Count)"
  Require ($script:liveEngine -eq 'server') "engine [$($script:liveEngine)]"
  Require ($script:liveEngineState -eq 'loading') "state [$($script:liveEngineState)]"
  Require ($script:liveStore.Info.Engine -eq 'server') "store engine [$($script:liveStore.Info.Engine)]"
  Require ($c.Stops -eq 1 -and $c.Disposed) "cloud engine stops $($c.Stops) disposed $($c.Disposed)"
  Require ($null -eq $script:liveTranscriber) 'the cloud engine is still the transcriber'
  Require ($script:liveResumeSample -eq 48000) "resume sample $($script:liveResumeSample)"
  Require ($script:cloudStreamedSeconds -eq 30.0) "cloud seconds $($script:cloudStreamedSeconds)"
  Require ($lblBanner.Text -ceq ('The Cloud connection was lost.'+$fallbackTail)) "banner [$($lblBanner.Text)]"
  Require ($pnlBanner.Visible -and $script:bannerMode -eq 'notice') "banner visible $($pnlBanner.Visible) mode [$($script:bannerMode)]"
  Require ($txtLiveFeed.Text.Contains('The Cloud connection was lost.'+$fallbackTail)) "feed [$($txtLiveFeed.Text)]"
  Require (@($c.Notes|Where-Object{$_ -like 'switched to local*'}).Count -eq 1) ('metric notes: '+($c.Notes -join '|'))
  $srv.HealthStatus=200;Step-LiveEngine
  Require ($script:liveEngineState -eq 'ready') "state after healthy [$($script:liveEngineState)]"
  Require ($null -ne $script:liveTranscriber -and $script:liveTranscriber -is [AudioEngine.LiveTranscriber]) 'no local transcriber'
  Require ($script:liveTranscriber.StartSample -eq 48000) "local StartSample $($script:liveTranscriber.StartSample)"
  Require ($script:startCalls.Count -eq 1) "whisper-server starts after ready: $($script:startCalls.Count)"
  Require ($script:liveEngine -eq 'server') "engine after ready [$($script:liveEngine)]"
  Require ($script:cloudStreamedSeconds -eq 30.0) "cloud seconds after ready $($script:cloudStreamedSeconds)"
 }finally{$srv.Dispose();Hide-Banner}
}

Check 'auth error switches with the plain key message' {
 try{
  $c=Start-CloudStandIn -Auth 401
  Step-LiveEngine
  Require ($lblBanner.Text -ceq ('The Soniox key is wrong or expired.'+$fallbackTail)) "401 banner [$($lblBanner.Text)]"
  Require ($lblBanner.Text -ceq ([AudioEngine.CloudTranscriber]::ProbeBadKeyText+$fallbackTail)) 'not the probe message'
  Require ($script:liveEngine -eq 'server') "401 engine [$($script:liveEngine)]"
  $null=Stop-LiveEngine -DrainMs 0
  $c=Start-CloudStandIn -Auth 402
  Step-LiveEngine
  Require ($lblBanner.Text -ceq ([AudioEngine.CloudTranscriber]::ProbeNoBalanceText+$fallbackTail)) "402 banner [$($lblBanner.Text)]"
 }finally{Hide-Banner}
}

Check 'a cloud engine that has not given up keeps running' {
 try{
  $c=Start-CloudStandIn;$c.GaveUp=$false
  Step-LiveEngine
  Require ($script:liveEngine -eq 'cloud' -and $script:liveTranscriber -eq $c) "engine [$($script:liveEngine)]"
  Require ($script:startCalls.Count -eq 0 -and $c.Stops -eq 0) 'switched without a give-up'
 }finally{Hide-Banner}
}

Check 'lag after a fallback counts only from the resume point' {
 $flags=[Reflection.BindingFlags]'Static,NonPublic';$ca=[AudioEngine.CoreAudio]
 try{
  $c=Start-CloudStandIn
  Step-LiveEngine
  Require ($script:liveEngine -eq 'server' -and $script:liveEngineState -eq 'loading' -and $null -eq $script:liveTranscriber) "state [$($script:liveEngine)/$($script:liveEngineState)]"
  $ca.GetField('_totalSamples',$flags).SetValue($null,[long](48000+32000))
  $v=Get-LiveLagSeconds;Require ($v -eq 2.0) "lag $v"
  $ca.GetField('_totalSamples',$flags).SetValue($null,[long]16000)
  $v=Get-LiveLagSeconds;Require ($v -eq 0) "lag before the resume point $v"
 }finally{$ca.GetField('_totalSamples',$flags).SetValue($null,[long]0);Hide-Banner}
}

Check 'a lag banner hiding leaves the fallback notice up' {
 try{
  $c=Start-CloudStandIn
  # The cloud was slow before it gave up: the lag warning is up when the switch comes.
  $script:lagWarning=New-Object AudioEngine.LagWarning
  $null=$script:lagWarning.Update(20,0);$null=$script:lagWarning.Update(20,20000)
  Require ($script:lagWarning.Visible) 'setup: the lag warning is not up'
  Step-LiveEngine
  Step-LagWarning -Lag 1 -NowMs 30000;Step-LagWarning -Lag 1 -NowMs 40000
  Require (-not $script:lagWarning.Visible) 'setup: the lag warning did not hide'
  Require ($script:bannerMode -eq 'notice' -and $pnlBanner.Visible) "mode [$($script:bannerMode)] visible $($pnlBanner.Visible)"
  Require ($lblBanner.Text -ceq ('The Cloud connection was lost.'+$fallbackTail)) "banner [$($lblBanner.Text)]"
  Close-Banner -Lag 0 -NowMs 0
  Require (-not $pnlBanner.Visible -and $script:bannerMode -eq '') 'x does not close the notice'
 }finally{$script:lagWarning=$null;Hide-Banner}
}

Check 'the next recording after a fallback starts at sample 0' {
 $srv=New-Object FakeWhisperServer
 try{
  Use-FakePort $srv.Port
  $c=Start-CloudStandIn
  Step-LiveEngine
  if($script:liveEngineState -eq 'loading'){Step-LiveEngine}
  Require ($script:liveTranscriber.StartSample -eq 48000) "fallback StartSample $($script:liveTranscriber.StartSample)"
  $null=Stop-LiveEngine -DrainMs 0
  try{$script:liveStore.Dispose()}catch{}
  $r=Start-LiveEngine -Model $model -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($r -eq $true -and $script:liveEngineState -eq 'ready') "start [$r] state [$($script:liveEngineState)]"
  Require ($script:liveResumeSample -eq 0) "resume sample $($script:liveResumeSample)"
  Require ($script:cloudStreamedSeconds -eq 0) "cloud seconds $($script:cloudStreamedSeconds)"
  Require ($script:liveTranscriber.StartSample -eq 0) "StartSample $($script:liveTranscriber.StartSample)"
 }finally{$srv.Dispose();Hide-Banner}
}

Check 'undrained note names the last live line' {
 $info=New-Object AudioEngine.LiveSessionInfo;$info.StartLocal=[datetime]'2026-12-11 14:21:00';$info.Model='small';$info.LanguageLabel='x';$info.Engine='server';$info.MasterWav='';$info.FinalTranscript=''
 $store=New-Object AudioEngine.LiveStore((New-SessionDir),$info,'')
 try{
  Require ((Get-LiveEndNote $store) -ceq 'The live transcript ends at 14:21:00; the final transcript has everything.') "empty [$(Get-LiveEndNote $store)]"
  $l=New-Object AudioEngine.LiveLine;$l.StartSample=16000*75;$l.WallClock=$info.StartLocal.AddSeconds(75);$l.Text='x';$store.Commit($l)
  Require ((Get-LiveEndNote $store) -ceq 'The live transcript ends at 14:22:15; the final transcript has everything.') "with line [$(Get-LiveEndNote $store)]"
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
 $order=@('[AudioEngine.CoreAudio]::StopRecording()','Stop-LiveEngine -DrainMs 10000','Get-LiveEndNote','New-FinalPassJob','Add-FinalPassJob')
 $last=$stop
 foreach($o in $order){$i=$src.IndexOf($o,$last);Require ($i -gt $last) "out of order or missing: $o";$last=$i}
 $step=$functions|Where-Object Name -eq 'Step-FinalPassJobs'|Select-Object -First 1
 Require ($null -ne $step) 'Step-FinalPassJobs not found'
 $body=$step.Extent.Text;$run=$body.IndexOf('Running Final Pass');$fin=$body.IndexOf('Complete-FinalPassStore $job $job.FinalTranscript')
 Require ($run -gt 0 -and $fin -gt $run) 'Step-FinalPassJobs does not announce the final pass before finishing the store'
 $closing=$src.Substring($src.IndexOf('$form.Add_FormClosing('))
 Require ($closing.IndexOf('Stop-LiveEngine') -gt 0 -and $closing.IndexOf('Stop-LiveEngine') -lt $closing.IndexOf('Stop-Children')) 'FormClosing does not stop the live engine before Stop-Children'
}

Check 'stop handler reads the live language after the drain, and says not recording at once' {
 $stop=$source.IndexOf('# ---------------- stop ----------------');Require ($stop -gt 0) 'stop marker'
 $drain=$source.IndexOf('Stop-LiveEngine -DrainMs 10000',$stop);$final=$source.IndexOf('New-FinalPassJob',$stop)
 Require ($drain -gt $stop -and $final -gt $drain) 'drain or final pass job not found'
 $before=$source.Substring($stop,$drain-$stop);$after=$source.Substring($drain,$final-$drain)
 Require (-not $before.Contains('.LockedLanguage') -and -not $before.Contains('.LanguageLabel')) 'language read before the drain (commits drained at Stop can still lock it)'
 Require ($after.Contains('.LockedLanguage') -and $after.Contains('.LanguageLabel')) 'language not read after the drain'
 $sr=$before.IndexOf('[AudioEngine.CoreAudio]::StopRecording()');$uf=$before.IndexOf('Update-LiveFeed -Force')
 Require ($sr -gt 0 -and $uf -gt $sr) 'status.json not told recording=false right after capture stops'
}

# Final pass jobs (spec 5.7). The stand-ins the jobs read, and a Start-Child whose
# runners exit on the Nth poll (0 = never) and whose whisper writes -ojf JSON.
$script:tempDir=Join-Path $fixture 'app-temp';[void][IO.Directory]::CreateDirectory($script:tempDir)
$script:FfmpegPath=Join-Path $WhisperDir 'ffmpeg.exe';[IO.File]::WriteAllText($script:FfmpegPath,'stub')
$WhisperExe=Join-Path $WhisperDir 'whisper-cli.exe';[IO.File]::WriteAllText($WhisperExe,'stub')
$script:screenJobs=New-Object Collections.ArrayList
$finalPassTimer=$null
$script:jobJson='{"result":{"language":"tl"},"transcription":[{"timestamps":{"from":"00:00:01,000","to":"00:00:03,000"},"text":" kumusta po"},{"timestamps":{"from":"00:00:04,000","to":"00:00:06,000"},"text":" salamat"}]}'
$script:jobStart=[datetime]'2026-12-15T09:30:00'
function New-PollRunner([int]$ExitAfter,[string]$Err=''){
 $r=[pscustomobject]@{Polls=0;ExitAfter=$ExitAfter;Killed=$false;Disposed=$false;ExitCode=0;Err=$Err;Id=-1;Seen=0;Suspended=$false;SuspendCalls=0;ResumeCalls=0}
 # A suspended child never exits; Seen counts every poll.
 $r|Add-Member ScriptProperty HasExited {$this.Seen++;if($this.Killed){return $true};if($this.Suspended -or $this.ExitAfter -le 0){return $false};$this.Polls++;return ($this.Polls -ge $this.ExitAfter)}
 $r|Add-Member ScriptMethod Suspend {$this.SuspendCalls++;$this.Suspended=$true;return $true}
 $r|Add-Member ScriptMethod Resume {$this.ResumeCalls++;$was=$this.Suspended;$this.Suspended=$false;return $was}
 $r|Add-Member ScriptProperty IsSuspended {return ($this.Suspended -and -not $this.Killed)}
 $r|Add-Member ScriptMethod Kill {$this.Killed=$true}
 $r|Add-Member ScriptMethod WaitForExit {param($ms)}
 $r|Add-Member ScriptMethod Dispose {$this.Disposed=$true}
 $r|Add-Member ScriptMethod DrainError {$e=$this.Err;$this.Err='';return $e}
 $r|Add-Member ScriptMethod DrainOutput {return ''}
 return $r
}
$script:jobStubs={
 function Start-Child{
  param([string]$FilePath,[string]$Arguments,[switch]$Redirect)
  [void]$script:jobStarts.Add([pscustomobject]@{File=$FilePath;Args=$Arguments})
  $err=''
  if($FilePath -eq $script:FfmpegPath){
   if($Arguments -match '(?:"([^"]+)"|(\S+))\s*$'){$out=if($matches[1]){$matches[1]}else{$matches[2]};[IO.File]::WriteAllBytes($out,[byte[]](1..64))}
  }elseif($Arguments -match '-of (?:"([^"]+)"|(\S+))'){
   $base=if($matches[1]){$matches[1]}else{$matches[2]};[IO.File]::WriteAllText($base+'.json',$script:jobJson);$err='whisper_print_progress_callback: progress =  50%'
  }
  $r=New-PollRunner $(if($FilePath -eq $script:FfmpegPath){$script:jobExitAfter}else{$script:jobWhisperExitAfter}) $err
  [void]$script:runners.Add($r);[void]$script:childProcs.Add($r)
  return $r
 }
 function Wait-ForProcess{throw 'must not wait'}
}
function Reset-FinalJobs{
 $script:finalJobs=New-Object Collections.ArrayList;$script:finalPassActive=$false;$script:currentJobId=0;$script:finalPassHold=$false
 $script:recordingSessionActive=$false;$script:finalizing=$false;$script:jobExitAfter=2;$script:jobWhisperExitAfter=2
 $script:jobStarts=New-Object Collections.ArrayList;$txtLiveFeed.Clear();$pillLive.Caption=''
}
function New-JobMaster([string]$Name,[switch]$Missing){
 $d=Join-Path $fixture ('jobs-'+[guid]::NewGuid().ToString('N').Substring(0,8));[void][IO.Directory]::CreateDirectory($d)
 $m=Join-Path $d ('Recording_'+$Name+'.wav');if(-not $Missing){[IO.File]::WriteAllBytes($m,[byte[]](1..64))}
 return $m
}
function Get-JobSessionDir([string]$Master){Join-Path ([IO.Path]::GetDirectoryName($Master)) ([IO.Path]::GetFileNameWithoutExtension($Master)+'_live')}
function New-JobStore([string]$Master){
 $info=New-Object AudioEngine.LiveSessionInfo
 $info.StartLocal=$script:jobStart;$info.Model='Small';$info.LanguageLabel='Taglish';$info.Engine='server';$info.MasterWav=$Master;$info.FinalTranscript=''
 return (New-Object AudioEngine.LiveStore((Get-JobSessionDir $Master),$info,[string]$script:LivePointerPath))
}
function New-TestJob($Store,[string]$Master,$Model,[string]$Duration='00:00:11',[string]$Vocabulary='',[string]$Note=''){
 return (New-FinalPassJob -Store $Store -MasterWav $Master -SessionDir (Get-JobSessionDir $Master) -Model $Model -Language 'taglish' -LiveLabel 'Taglish' `
  -Vocabulary $Vocabulary -Duration $Duration -StartLocal $script:jobStart -Note $Note)
}
function Read-JobStatus([string]$Master){Get-Content -LiteralPath (Join-Path (Get-JobSessionDir $Master) 'status.json') -Raw -Encoding UTF8|ConvertFrom-Json}
function Test-StoreDisposed($Store){[bool]$Store.GetType().GetField('_disposed',[Reflection.BindingFlags]'NonPublic,Instance').GetValue($Store)}
function Reset-Prompts{$script:PromptLog=New-Object Collections.ArrayList;$script:PromptAnswers=@{}}
function Step-JobUntil($Job,[string[]]$States,[int]$Max=40){for($i=0;$i -lt $Max -and $States -notcontains $Job.State;$i++){Step-FinalPassJobs}}

Check 'gain rule and conversion args match v1' {
 Require ((Get-GainDb -Stderr '[Parsed_volumedetect_1] max_volume: -20.0 dB') -eq 17) 'peak -20 dB'
 Require ((Get-GainDb -Stderr 'max_volume: -12.0 dB') -eq 0) 'peak -12 dB boosted'
 Require ((Get-GainDb -Stderr 'max_volume: -40.5 dB') -eq 20) 'boost not capped at 20'
 Require ((Get-GainDb -Stderr 'no volume line') -eq 0) 'no peak boosted'
 $c=Get-ConvertArgs -InputPath 'C:\a b\in.wav' -OutputPath 'C:\t\out.wav'
 Require ($c -ceq '-hide_banner -nostdin -y -protocol_whitelist file,pipe -i "C:\a b\in.wav" -vn -af highpass=f=80,volumedetect -ar 16000 -ac 1 -c:a pcm_s16le C:\t\out.wav') "convert [$c]"
 $g=Get-GainArgs -InputPath 'C:\t\out.wav' -OutputPath 'C:\t\out.wav.gain.wav' -Db 9.5
 Require ($g -ceq '-hide_banner -nostdin -y -protocol_whitelist file,pipe -i C:\t\out.wav -af volume=9.5dB -ar 16000 -ac 1 -c:a pcm_s16le C:\t\out.wav.gain.wav') "gain [$g]"
}

Check 'final pass runs as a polled job and Record is usable right after Stop' {
 . $script:jobStubs;Reset-FinalJobs
 $master=New-JobMaster 'poll';$store=New-JobStore $master
 try{
  $job=New-TestJob $store $master $model
  Require ($job -is [hashtable] -and $job.State -eq 'queued' -and $job.CloudSeconds -eq 0) 'job shape'
  Require ($job.TempWav -eq (Join-Path $script:tempDir ('ats_final_'+$PID+'_'+$job.Id+'.wav'))) "temp [$($job.TempWav)]"
  Add-FinalPassJob $job
  Require ($script:finalPassActive -and $script:currentJobId -eq $job.Id) 'not queued as the current active job'
  $states=New-Object Collections.ArrayList;$pills=New-Object Collections.ArrayList;$slow=@()
  for($i=0;$i -lt 40 -and $job.State -ne 'done';$i++){
   $before=$job.State;$sw=[Diagnostics.Stopwatch]::StartNew();Step-FinalPassJobs;$ms=$sw.ElapsedMilliseconds
   if($before -ne 'formatting' -and $ms -ge 300){$slow+=("{0}->{1} {2} ms" -f $before,$job.State,$ms)}
   if($states.Count -eq 0 -or $states[$states.Count-1] -ne $job.State){[void]$states.Add($job.State)}
   [void]$pills.Add($pillLive.Caption+'|'+$pillLive.Tip)
  }
  Require (($states -join ',') -eq 'converting,transcribing,formatting,done') ('states '+($states -join ','))
  Require ($slow.Count -eq 0) ('slow ticks: '+($slow -join '; '))
  Require ($script:jobStarts.Count -eq 2 -and $script:jobStarts[0].File -eq $script:FfmpegPath -and $script:jobStarts[1].File -eq $WhisperExe) 'not ffmpeg then whisper-cli'
  Require ($script:jobStarts[1].Args.Contains('-f '+$job.TempWav)) ('whisper did not read the converted wav: '+$script:jobStarts[1].Args)
  # Ruling 19: the pill stays one word; the progress goes to its tooltip.
  Require ($job.Progress -eq 50 -and $pills -contains ('Finalizing|Making the Final Transcript 50%')) ('progress '+$job.Progress+' pills '+($pills -join ','))
  Require (@($pills|Where-Object{$_ -match '%' -and $_ -notmatch '^FINALIZING\|'}).Count -eq 0) ('a pill caption shows the progress: '+($pills -join ','))
  Require ($pillLive.Caption -eq 'Complete') "pill [$($pillLive.Caption)]"
  $txt=[IO.Path]::ChangeExtension($master,$null).TrimEnd('.')+'_Transcript.txt'
  Require (Test-Path -LiteralPath $txt) 'no transcript'
  Require ($job.FinalTranscript -eq $txt) "job transcript [$($job.FinalTranscript)]"
  $text=[IO.File]::ReadAllText($txt)
  Require ($text.Contains('kumusta po') -and $text.Contains('LIVE SESSION TRANSCRIPT') -and $text.Contains('Language      : tl (live: Taglish)')) 'transcript body or header'
  Require ($text.Contains('Recorded      : '+$script:jobStart.ToString('MMMM d, yyyy  h:mm tt'))) 'Recorded is not the session start'
  $st=Read-JobStatus $master
  Require ($st.finished -eq $true -and $st.finalTranscript -eq $txt) "status finished=$($st.finished) final=$($st.finalTranscript)"
  Require (Test-StoreDisposed $store) 'store not disposed'
  Require (-not (Test-Path -LiteralPath $job.TempWav) -and @(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($master)) -Filter '*.ats-job.lock').Count -eq 0) 'temp wav or output lock left'
  # Ruling 32 F2: status fragments in Title Case with no end period, the model as ' - ' (one space each side).
  $feedLines=@($txtLiveFeed.Text -split "\r?\n")
  Require ($feedLines -ccontains 'Running Final Pass with Small (Multilingual)' -and $feedLines -ccontains "Transcript Saved: $txt") ('feed lines: '+($feedLines -join ' | '))
  Require ((Get-ModelStatusText ([pscustomobject]@{Display='Medium (Multilingual)  -  1463 MB'})) -ceq 'Medium (Multilingual) - 1463 MB') 'model status text'
  Require ($script:childProcs.Count -eq 0) 'finished runners left in childProcs'
  Step-FinalPassJobs
  Require (-not $script:finalPassActive -and @(Get-ActiveFinalPassJobs).Count -eq 0) 'job still active'
 }finally{$store.Dispose()}
}

Check 'job snapshots its inputs at Stop' {
 . $script:jobStubs;Reset-FinalJobs
 $other=[pscustomobject]@{File='ggml-medium.bin';Path=(Join-Path $WhisperDir 'ggml-medium.bin');IsEnglishOnly=$false;Rank=3;Display='Medium (Multilingual)'}
 [IO.File]::WriteAllText($other.Path,'stub')
 $script:ModelCatalog=@($model,$other)
 $cmbFinalModel=New-Object Windows.Forms.ComboBox;[void]$cmbFinalModel.Items.AddRange(@('small','medium'));$cmbFinalModel.SelectedIndex=0
 $txtLiveKeywords=New-Object Windows.Forms.TextBox;$txtLiveKeywords.Text='kumusta'
 $lblDuration=New-Object Windows.Forms.Label;$lblDuration.Text='00:00:11'
 $master=New-JobMaster 'snap';$script:masterWav=$master;$store=New-JobStore $master
 try{
  $job=New-TestJob $store $script:masterWav (Get-SelectedModel $cmbFinalModel) $lblDuration.Text $txtLiveKeywords.Text
  $exe=$WhisperExe
  $cmbFinalModel.SelectedIndex=1;$txtLiveKeywords.Text='changed';$lblDuration.Text='09:09:09'
  $script:masterWav=Join-Path $fixture 'next\Recording_next.wav';$WhisperExe=Join-Path $fixture 'moved\whisper-cli.exe'
  Add-FinalPassJob $job
  Step-JobUntil $job @('done','failed')
  Require ($job.State -eq 'done') "state $($job.State) $($job.Error)"
  $w=@($script:jobStarts|Where-Object{$_.File -eq $exe})
  Require ($w.Count -eq 1) ('whisper starts: '+(($script:jobStarts|ForEach-Object{$_.File}) -join ','))
  Require ($w[0].Args.Contains('-m '+$model.Path) -and $w[0].Args.Contains('--prompt kumusta')) ('args '+$w[0].Args)
  $text=[IO.File]::ReadAllText($job.FinalTranscript)
  Require ($text.Contains("Master audio  : $master") -and $text.Contains('Duration      : 00:00:11') -and $text.Contains('Model         : Small (Multilingual)')) 'header did not keep the Stop-time values'
 }finally{$store.Dispose();$script:masterWav=Join-Path $fixture 'Recording_test.wav'}
}

Check 'closing with a running job asks and cancels on Close' {
 . $script:jobStubs;Reset-FinalJobs;$script:jobWhisperExitAfter=0
 $master=New-JobMaster 'close';$store=New-JobStore $master
 try{
  $job=New-TestJob $store $master $model;Add-FinalPassJob $job
  Step-JobUntil $job @('transcribing')
  Require ($job.State -eq 'transcribing') "state $($job.State)"
  $runner=$job.Runner;Require ($null -ne $runner) 'no runner'
  Require (Test-Path -LiteralPath $job.TempWav) 'converted wav missing before close'
  Reset-Prompts;$script:PromptAnswers=@{'close-jobs'='Close'}
  Require (Confirm-CloseWithJobs) 'Close did not allow the close'
  Require (-not $runner.Killed -and $job.State -eq 'transcribing') 'asking stopped the job'
  Stop-FinalPassJobs -Closing
  Require ($script:PromptLog -contains 'close-jobs') ('prompts '+($script:PromptLog -join ','))
  Require ($runner.Killed) 'runner not killed'
  Require ($job.State -eq 'cancelled') "state $($job.State)"
  Require (-not (Test-Path -LiteralPath $job.TempWav)) 'temp wav left'
  Require (@(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($master)) -Filter '*.ats-job.lock').Count -eq 0) 'output lock left'
  $md=[IO.File]::ReadAllText((Join-Path (Get-JobSessionDir $master) 'transcript.md'))
  Require ($md.Contains('The final transcript did not finish because the app was closed.')) 'close note missing'
  $st=Read-JobStatus $master
  Require ($st.finished -eq $true -and $st.finalTranscript -eq '') "status finished=$($st.finished) final=[$($st.finalTranscript)]"
  Require (Test-StoreDisposed $store) 'store not disposed'
  Require (-not $script:finalPassActive) 'still active'
 }finally{Reset-Prompts;$store.Dispose()}
}

Check 'an undrained Stop leaves the store unfinished; the job writes its note' {
 $stop=$source.IndexOf('# ---------------- stop ----------------');$jobAt=$source.IndexOf('$job = New-FinalPassJob',$stop)
 Require ($stop -gt 0 -and $jobAt -gt $stop) 'stop marker or the final pass job not found'
 $sync=$source.Substring($stop,$jobAt-$stop)
 Require ($sync.Contains('Get-LiveEndNote') -and -not $sync.Contains('.Finish(')) 'the Stop part finishes the store before the final pass job runs'
 # Residual I1: a close during the drain no longer cancels the meeting, so there is no cancel branch.
 Require (-not $sync.Contains('if ($script:cancelRequested)')) 'the Stop part still branches on a close request'
 # The job-less body (job creation threw) lives in Complete-JoblessStop, which the tests call.
 $branch=$source.Substring($jobAt,$source.IndexOf('New-DoneEntry',$jobAt)-$jobAt)
 Require ($branch.Contains('Complete-JoblessStop -Note $note')) 'a failed job creation does not call Complete-JoblessStop'
 $cbNode=$functions|Where-Object Name -eq 'Complete-JoblessStop'|Select-Object -First 1
 Require ($null -ne $cbNode) 'Complete-JoblessStop not found'
 $cb=$cbNode.Extent.Text
 Require ($cb -match '\.Finish\(\$null, \$\(if \(\$note\) \{ \$note \}') 'the job-less path does not write the undrained note'
 $note='The live transcript ends at 09:31:00; the final transcript has everything.';$close='The final transcript did not finish because the app was closed.'
 $stores=@()
 try{
  foreach($end in @('done','failed','cancel','close')){
   . $script:jobStubs;Reset-FinalJobs
   if($end -eq 'close'){$script:jobWhisperExitAfter=0}
   $master=New-JobMaster ('note'+$end);$store=New-JobStore $master;$stores+=$store
   $store.UpdateStatus(0.0,'',$false)   # what Stop's Update-LiveFeed -Force does
   $job=New-TestJob $store $master $(if($end -eq 'failed'){$null}else{$model}) -Note $note
   Add-FinalPassJob $job
   $md=Join-Path (Get-JobSessionDir $master) 'transcript.md'
   $readMd={$fs=New-Object IO.FileStream($md,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]'ReadWrite,Delete');try{(New-Object IO.StreamReader($fs,[Text.Encoding]::UTF8)).ReadToEnd()}finally{$fs.Dispose()}}
   if($end -ne 'failed'){
    Step-JobUntil $job @('transcribing')
    Require ($job.State -eq 'transcribing') "${end}: state $($job.State)"
    $st=Read-JobStatus $master
    Require ($st.finished -eq $false) "${end}: status finished=$($st.finished) while the job runs"
    Require (-not (& $readMd).Contains($note)) "${end}: note written before the job ended"
   }
   switch($end){
    'done'{Step-JobUntil $job @('done','failed')}
    'failed'{Step-JobUntil $job @('done','failed')}
    'cancel'{$job.Cancel=$true;Step-FinalPassJobs}
    'close'{Stop-FinalPassJobs -Closing}
   }
   $want=@{done='done';failed='failed';cancel='cancelled';close='cancelled'}[$end]
   Require ($job.State -eq $want) "${end}: state $($job.State) $($job.Error)"
   $text=& $readMd
   Require (([regex]::Matches($text,[regex]::Escape($note))).Count -eq 1) "${end}: note not written once [$text]"
   $st=Read-JobStatus $master
   Require ($st.finished -eq $true) "${end}: status not finished"
   switch($end){
    'done'{Require ($text.Contains($note+"`nFinal transcript: "+$job.FinalTranscript)) "done: note and final transcript line [$text]";Require ($st.finalTranscript -eq $job.FinalTranscript) 'done: status finalTranscript'}
    'close'{Require ($text.Contains($note+' '+$close)) "close: both notes [$text]";Require ($st.finalTranscript -eq '') 'close: status finalTranscript'}
    default{Require ($st.finalTranscript -eq '') "${end}: status finalTranscript"}
   }
   Require (Test-StoreDisposed $store) "${end}: store not disposed"
  }
 }finally{foreach($s in $stores){$s.Dispose()}}
}

Check 'Keep open keeps the app and the job' {
 . $script:jobStubs;Reset-FinalJobs;$script:jobWhisperExitAfter=0
 $master=New-JobMaster 'keep';$store=New-JobStore $master
 try{
  $job=New-TestJob $store $master $model;Add-FinalPassJob $job
  Step-JobUntil $job @('transcribing')
  $runner=$job.Runner
  Reset-Prompts;$script:PromptAnswers=@{'close-jobs'='Keep Open'}
  Require (-not (Confirm-CloseWithJobs)) 'Keep open allowed the close'
  Require ($job.State -eq 'transcribing' -and -not $runner.Killed -and $script:PromptLog.Count -eq 1) "state $($job.State)"
  Require (-not (Test-StoreDisposed $store)) 'store disposed'
 }finally{Reset-Prompts;Stop-FinalPassJobs;$store.Dispose()}
}

Check 'no jobs closes without asking' {
 Reset-FinalJobs;Reset-Prompts
 try{
  Require (Confirm-CloseWithJobs) 'close refused with no jobs'
  Require ($script:PromptLog.Count -eq 0) ('prompted: '+($script:PromptLog -join ','))
 }finally{Reset-Prompts}
}

Check 'failed jobs keep the v1 messages and log' {
 . $script:jobStubs;Reset-FinalJobs
 $gone=[pscustomobject]@{File='ggml-gone.bin';Path=(Join-Path $WhisperDir 'ggml-gone.bin');IsEnglishOnly=$false;Rank=2;Display='Gone'}
 $missingExe=Join-Path $fixture 'old\whisper-cli.exe'
 $cases=@(
  @{Name='nomodel';Model=$null;Expect='[Error] No model selected for the final pass. Select or install a model.'},
  @{Name='noexe';Model=$model;Exe=$missingExe;Expect=('[Error] whisper-cli.exe not found at '+$missingExe+'. Run setup to repair the app.')},
  @{Name='nowav';Model=$model;Missing=$true;Expect='[Error] No master audio file was written.'},
  @{Name='gone';Model=$gone;Expect='[Error] Model is missing: ggml-gone.bin'}
 )
 $stores=@();$last=-1
 try{
  foreach($c in $cases){
   $master=New-JobMaster $c.Name -Missing:([bool]$c.Missing);$store=New-JobStore $master;$stores+=$store
   if($c.Name -eq 'gone'){[IO.File]::WriteAllText($gone.Path,'stub');Remove-Item -LiteralPath $gone.Path -Force}
   $job=& {if($c.Exe){$WhisperExe=$c.Exe};New-TestJob $store $master $c.Model}
   Add-FinalPassJob $job
   Step-JobUntil $job @('done','failed','cancelled')
   Require ($job.State -eq 'failed') "$($c.Name): state $($job.State)"
   $at=$txtLiveFeed.Text.IndexOf($c.Expect)
   Require ($at -gt $last) "$($c.Name): feed lacks [$($c.Expect)] in turn"
   $last=$at
   Require ($txtLiveFeed.Text.IndexOf('Diagnostic Log: '+$master+'.transcription.log',$at) -gt $at) "$($c.Name): no diagnostic log line"
   $log=$master+'.transcription.log'
   Require (Test-Path -LiteralPath $log) "$($c.Name): no log"
   $bytes=[IO.File]::ReadAllBytes($log)
   Require ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) "$($c.Name): log has no BOM"
   $lt=[IO.File]::ReadAllText($log)
   Require ($lt.Contains("`r`n"+$c.Expect.Substring(8)+"`r`nAudio: "+$master)) "$($c.Name): log [$lt]"
   Require (Test-StoreDisposed $store) "$($c.Name): store not disposed"
   Require ((Read-JobStatus $master).finished -eq $true) "$($c.Name): status not finished"
   Require ($pillLive.Caption -eq 'Failed') "$($c.Name): pill [$($pillLive.Caption)]"
  }
  Require ($script:jobStarts.Count -eq 0) ('a failed check still started: '+(($script:jobStarts|ForEach-Object{$_.File}) -join ','))
 }finally{foreach($s in $stores){$s.Dispose()}}
}

Check 'the FormClosing order' {
 $c=$source.Substring($source.IndexOf('$form.Add_FormClosing('))
 $fin=$c.IndexOf('$script:finalizing');$conf=$c.IndexOf('Confirm-CloseWithJobs');$rec=$c.IndexOf("'A recording is still running.")
 Require ($fin -gt 0 -and $conf -gt $fin -and $rec -gt $conf) "finalizing $fin, confirm $conf, recording prompt $rec"
 Require ($c -match 'if \(-not \(Confirm-CloseWithJobs\)\) \{ \$e\.Cancel = \$true; return \}') 'Keep open does not cancel the close'
 $drain=$c.IndexOf('Stop-LiveEngine -DrainMs 0');$jobs=$c.IndexOf('Stop-FinalPassJobs -Closing');$fs=$c.IndexOf('$script:liveStore.Finish($null, $null)')
 Require ($drain -gt 0 -and $jobs -gt $drain -and $fs -gt $jobs) "drain $drain, jobs $jobs, store finish $fs"
 $file=$source.Substring($source.IndexOf('$btnStart.Add_Click('));$file=$file.Substring(0,$file.IndexOf('$btnCancel.Add_Click('))
 $sp=$file.IndexOf('Suspend-FinalPassJobs');$fy=$file.LastIndexOf('finally');$rs=$file.IndexOf('Resume-FinalPassJobs')
 Require ($sp -gt 0 -and $fy -gt $sp -and $rs -gt $fy) 'File tab does not hold final pass launches for its run'
 Require ($source -match 'modelRefreshPending -and [^\r\n]*-not \$script:finalPassActive') 'model refresh does not wait for final pass jobs'
}

# Back-to-back recordings (spec 5.7): the running final pass is suspended at Record
# and resumed when the next Stop's drain is over; jobs run oldest first.
Check 'second recording suspends the running final pass and resumes it after its own drain' {
 $h=$source.IndexOf('$btnRecord.Add_Click(');$stop=$source.IndexOf('# ---------------- stop ----------------',$h)
 Require ($h -gt 0 -and $stop -gt $h) 'record handler or stop marker not found'
 $startPart=$source.Substring($h,$stop-$h)
 $sp=$startPart.IndexOf('Suspend-FinalPassJobs');$sr=$startPart.IndexOf('StartRecording(')
 Require ($sp -gt 0 -and $sp -lt $sr) "start part: Suspend-FinalPassJobs $sp, StartRecording( $sr"
 # Ruling 1: every early return after the suspend goes through Exit-RecordStop.
 $act=$startPart.IndexOf('$script:recordingSessionActive = $true');Require ($act -gt $sr) 'recording flag not found after StartRecording('
 $errs=$startPart.Substring($sp,$act-$sp)
 $nr=([regex]::Matches($errs,'\breturn\b')).Count;$ne=([regex]::Matches($errs,'Exit-RecordStop')).Count
 Require ($nr -ge 2 -and $ne -eq $nr) "start error branches: $nr returns, $ne Exit-RecordStop"
 $end=$source.IndexOf('#  FILE TRANSCRIPTION',$stop);$stopPart=$source.Substring($stop,$end-$stop)
 $dr=$stopPart.IndexOf('Stop-LiveEngine -DrainMs 10000');$aq=$stopPart.IndexOf('Add-FinalPassJob');$ex=$stopPart.IndexOf('Exit-RecordStop')
 Require ($dr -gt 0 -and $aq -gt $dr -and $ex -gt $aq) "stop part: drain $dr, queue $aq, Exit-RecordStop $ex"
 Require ($stopPart -match 'finally\s*\{\s*Restore-RecordControls[^\r\n]*\s*Exit-RecordStop') 'the stop part finally block does not start with Restore-RecordControls then Exit-RecordStop'
 . $script:jobStubs;Reset-FinalJobs;$script:jobWhisperExitAfter=0
 $master=New-JobMaster 'pauseA';$store=New-JobStore $master
 try{
  $job=New-TestJob $store $master $model;Add-FinalPassJob $job
  Step-JobUntil $job @('transcribing')
  Require ($job.State -eq 'transcribing' -and $null -ne $job.Runner) "state $($job.State)"
  $r=$job.Runner;$starts=$script:jobStarts.Count
  Suspend-FinalPassJobs
  Require ($r.SuspendCalls -eq 1 -and $job.Paused -eq $true -and $script:finalPassHold) "suspend calls $($r.SuspendCalls), paused $($job.Paused), hold $($script:finalPassHold)"
  $script:recordingSessionActive=$true
  $r.ExitAfter=1   # it would exit at its next poll if it were running
  1..5|ForEach-Object{Step-FinalPassJobs}
  Require ($script:jobStarts.Count -eq $starts) ('a process started while recording: '+(($script:jobStarts|ForEach-Object{$_.File}) -join ','))
  Require ($job.State -eq 'transcribing' -and [object]::ReferenceEquals($job.Runner,$r) -and $job.Paused) "the job moved while recording: $($job.State)"
  # B's Stop: capture ends, the drain runs, then the stop part's finally.
  $script:recordingSessionActive=$false
  Resume-FinalPassJobs
  Require ($r.ResumeCalls -eq 1 -and $job.Paused -eq $false -and -not $script:finalPassHold) "resume calls $($r.ResumeCalls), paused $($job.Paused)"
  Step-JobUntil $job @('done','failed')
  Require ($job.State -eq 'done') "state after resume $($job.State) $($job.Error)"
  Require ($r.ResumeCalls -eq 1 -and $r.SuspendCalls -eq 1) "calls suspend $($r.SuspendCalls) resume $($r.ResumeCalls)"
 }finally{Stop-FinalPassJobs;$store.Dispose();$script:recordingSessionActive=$false;$script:finalPassHold=$false}
}

Check 'a throw in the stop part still resumes the paused job' {
 . $script:jobStubs;Reset-FinalJobs;$script:jobWhisperExitAfter=0
 $master=New-JobMaster 'throwA';$store=New-JobStore $master
 try{
  $job=New-TestJob $store $master $model;Add-FinalPassJob $job
  Step-JobUntil $job @('transcribing')
  $r=$job.Runner;Require ($null -ne $r) 'no runner'
  Suspend-FinalPassJobs
  Require ($job.Paused -and $r.IsSuspended) 'not suspended'
  try{throw 'stop failed'}catch{}finally{Exit-RecordStop}
  Require ($job.Paused -eq $false -and $r.ResumeCalls -eq 1 -and -not $r.IsSuspended -and -not $script:finalPassHold) "paused $($job.Paused), resume calls $($r.ResumeCalls)"
  $seen=$r.Seen;Step-FinalPassJobs
  Require ($r.Seen -gt $seen) 'the next tick did not poll the job again'
  Exit-RecordStop
  Require ($r.ResumeCalls -eq 1) "a second Exit-RecordStop resumed again: $($r.ResumeCalls)"
 }finally{Stop-FinalPassJobs;$store.Dispose();$script:finalPassHold=$false}
}

Check 'two sessions back to back finish oldest first with correct files and status' {
 . $script:jobStubs;Reset-FinalJobs
 $savedPtr=$script:LivePointerPath
 $script:LivePointerPath=Join-Path $fixture ('b2b-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'\current-session.json')
 $script:finishOrder=New-Object Collections.ArrayList
 $finish=[AudioEngine.LiveStore].GetMethod('Finish',[Type[]]@([string],[string]))
 $stores=@()
 try{
  $masterA=New-JobMaster 'A';$storeA=New-JobStore $masterA;$stores+=$storeA
  $jobA=New-TestJob $storeA $masterA $model;Add-FinalPassJob $jobA
  Step-JobUntil $jobA @('transcribing')
  Require ($jobA.State -eq 'transcribing') "A state $($jobA.State)"
  # B's Record: A is suspended, then B's capture and store start.
  Suspend-FinalPassJobs;$script:recordingSessionActive=$true
  $masterB=New-JobMaster 'B';$storeB=New-JobStore $masterB;$stores+=$storeB
  foreach($p in @(@($storeA,'A'),@($storeB,'B'))){
   $p[0]|Add-Member NoteProperty TestLabel $p[1] -Force
   $p[0]|Add-Member NoteProperty TestFinish $finish -Force
   $p[0]|Add-Member ScriptMethod Finish {param($path,$note)[void]$script:finishOrder.Add($this.TestLabel);[void]$this.TestFinish.Invoke($this.PSObject.BaseObject,[object[]]@($path,$note))} -Force
  }
  1..3|ForEach-Object{Step-FinalPassJobs}
  Require ($jobA.State -eq 'transcribing' -and $jobA.Paused) "A moved while B recorded: $($jobA.State)"
  # B's Stop: B's job is appended, then the finally resumes A.
  $script:recordingSessionActive=$false
  $jobB=New-TestJob $storeB $masterB $model;Add-FinalPassJob $jobB
  Exit-RecordStop
  for($i=0;$i -lt 80 -and @(Get-ActiveFinalPassJobs).Count -gt 0;$i++){Step-FinalPassJobs}
  Require ($jobA.State -eq 'done' -and $jobB.State -eq 'done') "states A=$($jobA.State) $($jobA.Error) B=$($jobB.State) $($jobB.Error)"
  Require (($script:finishOrder -join ',') -eq 'A,B') ('finish order '+($script:finishOrder -join ','))
  foreach($c in @(@($jobA,$masterA),@($jobB,$masterB))){
   $j=$c[0];$m=$c[1]
   $txt=[IO.Path]::Combine([IO.Path]::GetDirectoryName($m),[IO.Path]::GetFileNameWithoutExtension($m)+'_Transcript.txt')
   Require ($j.FinalTranscript -eq $txt -and (Test-Path -LiteralPath $txt)) "transcript [$($j.FinalTranscript)] expected [$txt]"
   Require ([IO.File]::ReadAllText($txt).Contains("Master audio  : $m")) "transcript of $m names another master"
   $st=Read-JobStatus $m
   Require ($st.finished -eq $true -and $st.finalTranscript -eq $txt) "status of ${m}: finished=$($st.finished) final=$($st.finalTranscript)"
  }
  $dirB=Get-JobSessionDir $masterB
  Require ([AudioEngine.LiveStore]::PointerNames($script:LivePointerPath,$dirB)) 'the pointer does not name B'
  $ptr=[IO.File]::ReadAllText($script:LivePointerPath)|ConvertFrom-Json
  Require ($ptr.sessionDir -eq $dirB) "pointer [$($ptr.sessionDir)]"
 }finally{$script:LivePointerPath=$savedPtr;Stop-FinalPassJobs;foreach($s in $stores){$s.Dispose()}}
}

# The Task 8 tick counter, built into this fixture (Test-LiveEngine deletes its own).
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

Check 'close with a paused job ends the processes and finishes status' {
 Reset-FinalJobs
 $master=New-JobMaster 'closepaused';$store=New-JobStore $master
 $r=New-Object AudioEngine.ProcRunner
 try{
  if(-not $r.Start($ticker,('"'+(Join-Path $fixture 'ticks-close.txt')+'"'),$fixture,$true)){throw $r.Error}
  $procId=$r.Id;Require ($procId -gt 0) 'ticker did not start'
  $job=New-TestJob $store $master $model;Add-FinalPassJob $job
  $job.State='transcribing';$job.Runner=$r   # the whisper-cli of a running final pass
  Suspend-FinalPassJobs
  Require ($r.IsSuspended -and $job.Paused) "suspended $($r.IsSuspended), paused $($job.Paused)"
  Stop-FinalPassJobs -Closing
  $gone=$false;$sw=[Diagnostics.Stopwatch]::StartNew()
  while(-not $gone -and $sw.ElapsedMilliseconds -lt 2000){
   try{$p=[Diagnostics.Process]::GetProcessById($procId);$done=$p.HasExited;$p.Dispose();if($done){$gone=$true}else{Start-Sleep -Milliseconds 50}}catch{$gone=$true}
  }
  Require $gone 'the suspended process was still running 2 s after the close'
  Require ($job.State -eq 'cancelled') "state $($job.State)"
  $st=Read-JobStatus $master
  Require ($st.finished -eq $true -and $st.finalTranscript -eq '') "status finished=$($st.finished) final=[$($st.finalTranscript)]"
 }finally{try{$r.Kill();$r.WaitForExit(2000);$r.Dispose()}catch{};$store.Dispose();$script:finalPassHold=$false}
}
$form.Dispose()
Check 'language selector offers Taglish, Tagalog, English, Auto with Taglish default' {
 $src=$source
 Require ($src.Contains('[void]$cmbLang.Items.AddRange(@(''Taglish'', ''Tagalog'', ''English'', ''Auto''))')) 'live language items wrong'
 Require ($src.Contains('$cmbLang.Add_SelectedIndexChanged(')) 'combo change not wired'
 Require ($src.Contains('$script:LangCodes = @(''taglish'', ''tl'', ''en'', ''auto'')')) 'LangCodes not defined in item order'
 Require ($src.Contains('$script:LangExtraNames = @{es=''Spanish'';ja=''Japanese'';zh=''Chinese'';ko=''Korean''}')) 'extra language names missing'
 Require ($src.Contains("Language = 'taglish'")) 'settings default is not taglish'
 Require ($src.Contains('$script:Settings.Language       = Get-LangCode $cmbLang')) 'language not saved on close'
}
Check 'changing the language combo drives the live transcriber, else the fallback path' {
 $cmbLang=New-Object Windows.Forms.ComboBox;[void]$cmbLang.Items.AddRange(@('Auto Detect (Lock)','Taglish (Tagalog + English)','Filipino / Tagalog','English'))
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
 $cmbLang=New-Object Windows.Forms.ComboBox;[void]$cmbLang.Items.AddRange(@('Auto Detect (Lock)','Taglish (Tagalog + English)','Filipino / Tagalog','English'))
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

# ---- Live v2 Task 4: quick language selector, Taglish default ----
function New-QuickLangCombo {
 $script:LangCodes=@('taglish','tl','en','auto')
 $script:LangExtraNames=@{es='Spanish';ja='Japanese';zh='Chinese';ko='Korean'}
 $c=New-Object Windows.Forms.ComboBox;[void]$c.Items.AddRange(@('Taglish','Tagalog','English','Auto'));$c.SelectedIndex=0
 return $c
}
Check 'a saved v1 English choice is kept and shown on the bar' {
 $cmbLang=New-QuickLangCombo
 $script:Settings=@{Language='en'}
 Restore-LanguageSelection
 Require ($cmbLang.SelectedItem -eq 'English') "shown: $($cmbLang.SelectedItem)"
 Require ((Get-LangCode $cmbLang) -eq 'en') "code: $(Get-LangCode $cmbLang)"
 Require ($cmbLang.Items.Count -eq 4) "items: $($cmbLang.Items.Count)"
}
Check 'a saved Spanish choice is appended and shown' {
 $cmbLang=New-QuickLangCombo
 $script:Settings=@{Language='es'}
 Restore-LanguageSelection
 Require ($cmbLang.Items.Count -eq 5) "items: $($cmbLang.Items.Count)"
 Require ($cmbLang.SelectedItem -eq 'Spanish') "shown: $($cmbLang.SelectedItem)"
 Require ((Get-LangCode $cmbLang) -eq 'es') "code: $(Get-LangCode $cmbLang)"
 Require (($script:LangCodes -join ',') -eq 'taglish,tl,en,auto,es') "codes: $($script:LangCodes -join ',')"
}

# ---- Live v2 Task 3: thread setting, Small-first realtime list, one-time Small prompt ----
function New-CatModel([string]$File,[int]$Rank,[string]$Display){
 [pscustomobject]@{File=$File;Path=(Join-Path $WhisperDir $File);IsEnglishOnly=($File -match '\.en\.bin$');Rank=$Rank;Display=$Display}
}
$catTiny=New-CatModel 'ggml-tiny.bin' 0 'Tiny (Multilingual)  -  75 MB'
$catSmall=New-CatModel 'ggml-small.bin' 2 'Small (Multilingual)  -  465 MB'
$catSmallEn=New-CatModel 'ggml-small.en.bin' 2 'Small (English Only)  -  465 MB'
$catMedium=New-CatModel 'ggml-medium.bin' 3 'Medium (Multilingual)  -  1463 MB'
$liveSuffix=' (Recommended for Live)';$slowSuffix=' (Slow on PC)'
function New-ModelCombos{
 $script:t3Live=New-Object Windows.Forms.ComboBox;$script:t3Final=New-Object Windows.Forms.ComboBox;$script:t3File=New-Object Windows.Forms.ComboBox
}

Check 'live server thread cap follows the setting' {
 Require ((Get-LiveServerThreads 9 0) -eq 9) ('9 0 -> '+(Get-LiveServerThreads 9 0))
 Require ((Get-LiveServerThreads 4 0) -eq 4) ('4 0 -> '+(Get-LiveServerThreads 4 0))
 Require ((Get-LiveServerThreads 9 6) -eq 6) ('9 6 -> '+(Get-LiveServerThreads 9 6))
 Require ((Get-LiveServerThreads 9 3) -eq 9) ('9 3 -> '+(Get-LiveServerThreads 9 3))
 $want=[Math]::Min(12,[Environment]::ProcessorCount)
 Require ((Get-LiveServerThreads 9 12) -eq $want) ('9 12 -> '+(Get-LiveServerThreads 9 12)+", want $want")
 Require ((Get-LiveServerThreads 0 0) -eq 1) 'never fewer than one thread'
 Require ((Get-LiveServerThreads 9 0) -is [int]) 'not an int'
 Require ($source -match '\$script:LiveThreadsAutoCap\s*=\s*9\b') 'STATE does not set LiveThreadsAutoCap = 9 (Task 5 bench)'
 Require ($source -match "-Threads \(Get-LiveServerThreads -Threads \`$script:Threads -Setting \(\[int\]\`$script:Settings\['LiveThreads'\]\)\)") 'Start-LiveServerAttempt does not use Get-LiveServerThreads with the LiveThreads setting'
 Require ($source -match "LiveThreads = 0\b") 'settings defaults lack LiveThreads = 0'
 Require ($source -match "SmallPromptAnswer = ''") "settings defaults lack SmallPromptAnswer = ''"
}

Check 'realtime list puts Small first and labels speed' {
 New-ModelCombos;$cmbLiveModel=$script:t3Live;$cmbFinalModel=$script:t3Final;$cmbModel=$script:t3File
 $script:Settings=@{LiveModel='';FinalModel='';FileModel=''}
 $script:ModelCatalog=@($catTiny,$catSmall,$catMedium)
 $order=Get-LiveModelOrder $script:ModelCatalog
 Require ($order -is [int[]]) ('order type '+$(if($null -eq $order){'null'}else{$order.GetType().FullName}))
 Require (($order -join ',') -eq '1,0,2') "order [$($order -join ',')]"
 Update-ModelCombos
 Require ($cmbLiveModel.Items[0].EndsWith('(Recommended for Live)')) "first item [$($cmbLiveModel.Items[0])]"
 Require ([string]$cmbLiveModel.Items[0] -ceq $catSmall.Display+$liveSuffix) "small label [$($cmbLiveModel.Items[0])]"
 Require ([string]$cmbLiveModel.Items[1] -ceq $catTiny.Display) "tiny label [$($cmbLiveModel.Items[1])]"
 Require ($cmbLiveModel.Items[2].EndsWith('(Slow on PC)')) "medium item [$($cmbLiveModel.Items[2])]"
 $cmbLiveModel.SelectedIndex=0
 Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-small.bin') ('selected '+(Get-SelectedModel $cmbLiveModel).File)
 $cmbLiveModel.SelectedIndex=1
 Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-tiny.bin') ('position 1 '+(Get-SelectedModel $cmbLiveModel).File)
 Require ([string]$cmbFinalModel.Items[1] -ceq $catSmall.Display) "final item [$($cmbFinalModel.Items[1])]"
 Require ([string]$cmbModel.Items[1] -ceq $catSmall.Display) "file item [$($cmbModel.Items[1])]"
 Require ($null -eq $cmbFinalModel.Tag -and $null -eq $cmbModel.Tag) 'final/file combos got an index map'
 $cmbFinalModel.SelectedIndex=2;Require ((Get-SelectedModel $cmbFinalModel).File -eq 'ggml-medium.bin') 'final combo index is no longer the catalog index'
}

Check 'owner v1.3.0 settings: Small prompt fires once and the final model stays Medium' {
 New-ModelCombos;$cmbLiveModel=$script:t3Live;$cmbFinalModel=$script:t3Final;$cmbModel=$script:t3File
 $script:ModelCatalog=@($catTiny,$catSmall,$catMedium)
 $script:Settings=@{LiveModel='ggml-medium.bin';FinalModel='ggml-medium.bin';FileModel='';SmallPromptAnswer=''}
 Update-ModelCombos
 Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-medium.bin') 'saved live Medium not selected'
 Reset-Prompts;$script:PromptAnswers=@{'small-suggest'='Yes'}
 if(Test-Path -LiteralPath $SettingsPath){Remove-Item -LiteralPath $SettingsPath -Force}
 try{
  Invoke-SmallSuggestion
  Invoke-SmallSuggestion
  Require (@($script:PromptLog|Where-Object{$_ -eq 'small-suggest'}).Count -eq 1) ('prompts: '+($script:PromptLog -join ','))
  Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-small.bin') ('live '+(Get-SelectedModel $cmbLiveModel).File)
  Require ((Get-SelectedModel $cmbFinalModel).File -eq 'ggml-medium.bin') ('final '+(Get-SelectedModel $cmbFinalModel).File)
  Require ($script:Settings.SmallPromptAnswer -eq 'yes') "answer [$($script:Settings.SmallPromptAnswer)]"
  Require ($script:Settings.LiveModel -eq 'ggml-small.bin') "LiveModel [$($script:Settings.LiveModel)]"
  $saved=Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8|ConvertFrom-Json
  Require ($saved.SmallPromptAnswer -eq 'yes' -and $saved.LiveModel -eq 'ggml-small.bin' -and $saved.FinalModel -eq 'ggml-medium.bin') 'settings.json not exported with the answer'
 }finally{Reset-Prompts}
}

Check 'No keeps Medium and is remembered' {
 New-ModelCombos;$cmbLiveModel=$script:t3Live;$cmbFinalModel=$script:t3Final;$cmbModel=$script:t3File
 $script:ModelCatalog=@($catTiny,$catSmall,$catMedium)
 $script:Settings=@{LiveModel='ggml-medium.bin';FinalModel='ggml-medium.bin';FileModel='';SmallPromptAnswer=''}
 Update-ModelCombos
 Reset-Prompts;$script:PromptAnswers=@{'small-suggest'='No'}
 if(Test-Path -LiteralPath $SettingsPath){Remove-Item -LiteralPath $SettingsPath -Force}
 try{
  Invoke-SmallSuggestion
  Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-medium.bin') ('live '+(Get-SelectedModel $cmbLiveModel).File)
  Require ($script:Settings.SmallPromptAnswer -eq 'no') "answer [$($script:Settings.SmallPromptAnswer)]"
  Require ($script:Settings.LiveModel -eq 'ggml-medium.bin') "LiveModel [$($script:Settings.LiveModel)]"
  Require ((Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8|ConvertFrom-Json).SmallPromptAnswer -eq 'no') 'settings.json not exported'
  Invoke-SmallSuggestion
  Require ($script:PromptLog.Count -eq 1) ('second call prompted again: '+($script:PromptLog -join ','))
  # Closing the window changes nothing and remembers nothing.
  $script:Settings.SmallPromptAnswer='';Reset-Prompts;$script:PromptAnswers=@{'small-suggest'=$null}
  Invoke-SmallSuggestion
  Require ($script:PromptLog.Count -eq 1) 'closed prompt not asked'
  Require ($script:Settings.SmallPromptAnswer -eq '') "closed prompt remembered [$($script:Settings.SmallPromptAnswer)]"
  Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-medium.bin') 'closed prompt changed the model'
 }finally{Reset-Prompts}
}

Check 'no Small prompt when Small is not installed' {
 New-ModelCombos;$cmbLiveModel=$script:t3Live;$cmbFinalModel=$script:t3Final;$cmbModel=$script:t3File
 $script:ModelCatalog=@($catMedium)
 $script:Settings=@{LiveModel='ggml-medium.bin';FinalModel='ggml-medium.bin';FileModel='';SmallPromptAnswer=''}
 Update-ModelCombos
 Reset-Prompts;$script:PromptAnswers=@{'small-suggest'='Yes'}
 try{
  Invoke-SmallSuggestion
  Require ($script:PromptLog.Count -eq 0) ('prompted: '+($script:PromptLog -join ','))
  Require ($script:Settings.SmallPromptAnswer -eq '') 'answer stored without a prompt'
  Require ($null -eq (Get-SmallSuggestion -LiveModel $catSmall -Catalog @($catSmall,$catMedium) -Answer '')) 'Small itself got a suggestion'
  # A legacy answer ('oo'/'hindi', written before the English sweep) still counts as answered.
  foreach($ans in @('yes','no','oo','hindi')){Require ($null -eq (Get-SmallSuggestion -LiveModel $catMedium -Catalog @($catSmall,$catMedium) -Answer $ans)) "answered prompt suggested again [$ans]"}
  Require ((Get-SmallSuggestion -LiveModel $catMedium -Catalog @($catSmall,$catMedium) -Answer '').File -eq 'ggml-small.bin') 'Medium got no suggestion'
 }finally{Reset-Prompts}
}

Check 'prompt hook answers in order' {
 Reset-Prompts;$script:PromptAnswers=@{'x'=@('A','B')}
 try{
  $a=Show-AppPrompt -Id x -Text 't' -Buttons @('A','B')
  $b=Show-AppPrompt -Id x -Text 't' -Buttons @('A','B')
  Require ($a -eq 'A') "first [$a]";Require ($b -eq 'B') "second [$b]"
  Require (($script:PromptLog -join ',') -eq 'x,x') ('log '+($script:PromptLog -join ','))
 }finally{Reset-Prompts}
}

Check 'realtime list keeps the saved model after a refresh' {
 New-ModelCombos;$cmbLiveModel=$script:t3Live;$cmbFinalModel=$script:t3Final;$cmbModel=$script:t3File
 $script:ModelCatalog=@($catTiny,$catSmall,$catMedium)
 $script:Settings=@{LiveModel='ggml-medium.bin';FinalModel='';FileModel=''}
 Update-ModelCombos
 Require ($cmbLiveModel.Tag -is [int[]]) 'live combo has no index map'
 Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-medium.bin') ('saved Medium -> '+(Get-SelectedModel $cmbLiveModel).File)
 Require ($cmbLiveModel.SelectedIndex -eq 2) "index $($cmbLiveModel.SelectedIndex)"
 $cmbLiveModel.SelectedIndex=0
 $script:Settings.LiveModel='ggml-small.bin'
 Update-ModelCombos
 Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-small.bin') ('after refresh '+(Get-SelectedModel $cmbLiveModel).File)
 Require ($cmbLiveModel.SelectedIndex -eq 0) "small index $($cmbLiveModel.SelectedIndex)"
 $script:Settings.LiveModel='ggml-tiny.bin';Update-ModelCombos
 Require ($cmbLiveModel.SelectedIndex -eq 1 -and (Get-SelectedModel $cmbLiveModel).File -eq 'ggml-tiny.bin') 'saved tiny not mapped to position 1'
 $script:Settings.LiveModel='';Update-ModelCombos
 Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-small.bin') ('no saved model -> '+(Get-SelectedModel $cmbLiveModel).File)
}

Check 'small.en gets no live label' {
 New-ModelCombos;$cmbLiveModel=$script:t3Live;$cmbFinalModel=$script:t3Final;$cmbModel=$script:t3File
 $script:Settings=@{LiveModel='';FinalModel='';FileModel=''}
 $script:ModelCatalog=@($catSmall,$catSmallEn)
 Update-ModelCombos
 $labelled=@($cmbLiveModel.Items|Where-Object{([string]$_).EndsWith('(Recommended for Live)')})
 Require ($labelled.Count -eq 1 -and [string]$labelled[0] -ceq $catSmall.Display+$liveSuffix) ('labelled: '+($labelled -join ' | '))
 Require ((Get-LiveModelLabel $catSmallEn) -ceq $catSmallEn.Display) ('small.en label '+(Get-LiveModelLabel $catSmallEn))
 Require ((Get-LiveModelLabel $catTiny) -ceq $catTiny.Display) 'tiny got a suffix'
 Require ((Get-LiveModelLabel (New-CatModel 'ggml-large-v3-turbo-q5_0.bin' 4 'Large-v3-turbo-q5_0 (Multilingual)  -  547 MB')).EndsWith($slowSuffix)) 'large not labelled slow'
}

# The Task 3 prompt-fit check: each case's text and buttons, unshown, at 100-200 % scale.
function Assert-PromptFits($cases){
 $FontUI=New-Object Drawing.Font('Segoe UI',9)
 foreach($case in $cases){
  foreach($k in @(1.0,1.25,1.5,2.0)){
   $f=if($case.Link){New-AppPromptForm -Text $case.Text -Buttons $case.Buttons -LinkText $case.Link -LinkUrl 'https://example.invalid/terms'}else{New-AppPromptForm -Text $case.Text -Buttons $case.Buttons}
   try{
    Require ($f -is [Windows.Forms.Form]) 'not a form'
    $f.Scale([Drawing.SizeF]::new($k,$k))
    $ctls=@($f.Controls)
    $labels=@($ctls|Where-Object{$_ -is [Windows.Forms.Label] -and $_ -isnot [Windows.Forms.LinkLabel]});$links=@($ctls|Where-Object{$_ -is [Windows.Forms.LinkLabel]});$buttons=@($ctls|Where-Object{$_ -is [Windows.Forms.Button]}|Sort-Object Left)
    Require ($labels.Count -eq 1 -and $labels[0].Text -ceq $case.Text) "k=$k label"
    if($case.Link){
     Require ($links.Count -eq 1 -and $links[0].Text -ceq $case.Link) "k=$k link [$(($links|ForEach-Object Text) -join '|')]"
     Require ($links[0].PreferredSize.Width -le $links[0].Width -and $links[0].PreferredSize.Height -le $links[0].Height) ("k=$k link clipped: preferred $($links[0].PreferredSize) in $($links[0].Size)")
     Require ($links[0].Top -ge $labels[0].Bottom -and $links[0].Bottom -le ($buttons|Measure-Object Top -Minimum).Minimum) "k=$k the link is not between the text and the buttons"
    }else{Require ($links.Count -eq 0) "k=$k an unasked link"}
    Require (($buttons|ForEach-Object Text) -join '|' -ceq ($case.Buttons -join '|')) ("k=$k buttons "+(($buttons|ForEach-Object Text) -join '|'))
    $cs=$f.ClientSize
    foreach($c in $ctls){Require ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $cs.Width -and $c.Bottom -le $cs.Height) ("k=$k outside the dialog: "+$c.Text+' '+$c.Bounds+' in '+$cs)}
    for($i=0;$i -lt $ctls.Count;$i++){for($j=$i+1;$j -lt $ctls.Count;$j++){Require (-not $ctls[$i].Bounds.IntersectsWith($ctls[$j].Bounds)) ("k=$k overlap: "+$ctls[$i].Text+' / '+$ctls[$j].Text)}}
    Require ($labels[0].PreferredSize.Height -le $labels[0].Height) ("k=$k label clipped: preferred $($labels[0].PreferredSize.Height) > $($labels[0].Height)")
    # A short prompt (OneLine) fits on one line; the others must wrap, which proves the label is measured at 520 px.
    if($k -eq 1.0 -and -not $case.OneLine){Require ($labels[0].PreferredSize.Height -gt $labels[0].Font.Height) 'label does not wrap at 520 px'}
    foreach($b in $buttons){$w=[Windows.Forms.TextRenderer]::MeasureText($b.Text,$b.Font).Width;Require ($w+16 -le $b.Width) ("k=$k button text '"+$b.Text+"' needs $w px in "+$b.Width)}
    Require ([Math]::Abs($cs.Width-[int](520*$k)) -le 2) "k=$k width $($cs.Width)"
    $right=($buttons|Measure-Object Right -Maximum).Maximum
    Require ($cs.Width-$right -le [int](24*$k)) "k=$k buttons not right-aligned (right edge $right of $($cs.Width))"
   }finally{$f.Dispose()}
  }
 }
}
Check 'prompt dialogs fit at every scale' {
 Assert-PromptFits @(
  @{Text='Medium is slow for live on this PC. Use Small for live? (Medium still makes the final transcript.)';Buttons=@('Yes','No')},
  @{Text=('A final transcript is still being made ({0}). Close anyway? The audio and live notes are saved; the final transcript will not finish.' -f 2);Buttons=@('Close','Keep Open')}
 )
}

# ---- Copy for AI / Copy audio (Task 10) ----
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
public static class ClipHolder
{
    [DllImport("user32.dll", SetLastError = true)] static extern bool OpenClipboard(IntPtr h);
    [DllImport("user32.dll", SetLastError = true)] static extern bool CloseClipboard();
    // Holds the clipboard open on another thread; returns once it is open.
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, IntPtr l);
    public static void Mouse(IntPtr h, int msg, int x, int y) { SendMessage(h, msg, new IntPtr(msg == 0x201 ? 1 : 0), new IntPtr((y << 16) | (x & 0xFFFF))); }
    public static void SendHotkey(IntPtr h) { SendMessage(h, 0x0312, new IntPtr(7), IntPtr.Zero); }
    public static bool HoldFor(int ms)
    {
        ManualResetEvent opened = new ManualResetEvent(false); bool ok = false;
        Thread t = new Thread(delegate() { for (int i = 0; i < 40 && !ok; i++) { ok = OpenClipboard(IntPtr.Zero); if (!ok) Thread.Sleep(50); } opened.Set(); if (ok) { Thread.Sleep(ms); CloseClipboard(); } });
        t.IsBackground = true; t.Start(); opened.WaitOne(3000); return ok;
    }
}
public static class RampTool
{
    public static short[] Make(long start, int count, int mod) { short[] b = new short[count]; for (int i = 0; i < count; i++) b[i] = (short)((start + i) % mod); return b; }
    // The first sample after the 44-byte header that is not (index % mod), or -1.
    public static long FirstMismatch(byte[] wav, int mod) { long n = (wav.Length - 44) / 2; for (long i = 0; i < n; i++) if (BitConverter.ToInt16(wav, (int)(44 + 2 * i)) != (short)(i % mod)) return i; return -1; }
}
'@
$script:copyFx=Join-Path $root 'tests\fixtures\live-session'
$script:utf8=New-Object Text.UTF8Encoding($false)
function New-CopyStore([string]$name){
 $d=Join-Path $fixture $name
 $i=New-Object AudioEngine.LiveSessionInfo;$i.StartLocal=[datetime]'2026-12-11 14:21:00';$i.Model='small';$i.LanguageLabel='Taglish (tl)';$i.Engine='whisper-server';$i.MasterWav='C:\rec\master.wav';$i.FinalTranscript=''
 $s=New-Object AudioEngine.LiveStore($d,$i,(Join-Path $fixture "$name-ptr\current-session.json"))
 foreach($l in [IO.File]::ReadAllText((Join-Path $script:copyFx 'transcript.md'),$script:utf8).Split("`n")){
  $m=[regex]::Match($l,'^\[(\d\d:\d\d:\d\d)\] (.*)$');if(-not $m.Success){continue}
  $x=New-Object AudioEngine.LiveLine;$x.WallClock=[datetime]::ParseExact('2026-12-11 '+$m.Groups[1].Value,'yyyy-MM-dd HH:mm:ss',[Globalization.CultureInfo]::InvariantCulture);$x.Text=$m.Groups[2].Value;$x.Lang='tl';$s.Commit($x)
 }
 $s.SetPartial('so ang tanong ko lang is kung')
 $script:liveStore=$s;$script:liveSessionDir=$d;$script:liveLatestSnapshot=''
 $s
}
$script:copyNow=[datetime]'2026-12-11 14:41:05'
function Use-ClipboardGuard([scriptblock]$Body){
 $saved='';try{$saved=[Windows.Forms.Clipboard]::GetText()}catch{}
 try{& $Body}finally{try{if($saved){[Windows.Forms.Clipboard]::SetText($saved)}else{[Windows.Forms.Clipboard]::Clear()}}catch{}}
}
$ctype=[AudioEngine.CoreAudio];$cflags=[Reflection.BindingFlags]'Static,NonPublic'
function Set-CoreField($n,$v){$ctype.GetField($n,$cflags).SetValue($null,$v)}
function Get-CoreField($n){$ctype.GetField($n,$cflags).GetValue($null)}
function Open-CoreWav([string]$path){
 $w=Get-CoreField '_wav';if($w){try{$w.Dispose()}catch{}}
 [Array]::Clear((Get-CoreField '_tail'),0,(Get-CoreField '_tail').Length);Set-CoreField '_totalSamples' ([long]0);Set-CoreField '_lastExportEnd' ([long]0)
 $fs=New-Object IO.FileStream($path,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::Read,65536);$fs.Write((New-Object byte[] 44),0,44)
 Set-CoreField '_wav' $fs;Set-CoreField '_wavPath' $path;Set-CoreField '_dataBytes' ([long]0)
}
function Write-CoreRamp([int]$seconds,[long]$start=0){
 $write=$ctype.GetMethod('WriteSamples',$cflags);$n=16000*$seconds;$done=0
 while($done -lt $n){$c=[Math]::Min(16000,$n-$done);$b=[RampTool]::Make($start+$done,$c,30000);[void]$write.Invoke($null,[object[]]@(,[int16[]]$b)+@([int]$c));$done+=$c}
}
function Close-CoreWav{$w=Get-CoreField '_wav';if($w){try{$w.Dispose()}catch{}};Set-CoreField '_wav' $null;Set-CoreField '_wavPath' '';Set-CoreField '_totalSamples' ([long]0)}

Check 'Copy for AI places golden text on clipboard' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-golden'
  try{
   $msg=Copy-ForAi -Minutes 5 -Now $script:copyNow
   Require ($msg -eq 'Copied: Last 5 min') "msg [$msg]"
   $got=[Windows.Forms.Clipboard]::GetText()
   $want=[AudioEngine.LiveFormat]::ForAi($s.Info,$s.Lines(),$s.Partial,5,$script:copyNow)
   Require ($got -ceq $want) "clipboard differs:`n$got"
   Require ($got -ceq [IO.File]::ReadAllText((Join-Path $script:copyFx 'expected-last5.md'),$script:utf8)) 'not byte-equal to the golden fixture'
   Require ($got.Contains('(ongoing '+[char]0x2014+' may change)')) 'ongoing marker missing'
   $msg=Copy-ForAi -Minutes 0 -Now $script:copyNow
   Require ($msg -eq 'Copied: Whole Meeting') "msg0 [$msg]"
   Require ([Windows.Forms.Clipboard]::GetText() -ceq [IO.File]::ReadAllText((Join-Path $script:copyFx 'expected-all.md'),$script:utf8)) 'whole meeting differs'
  }finally{$s.Dispose()}
 }
}
Check 'Copy for AI adds the latest snapshot image' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-image'
  try{
   $jpg=Join-Path $fixture 'snap.jpg';$bmp=New-Object Drawing.Bitmap 40,30;$bmp.Save($jpg,[Drawing.Imaging.ImageFormat]::Jpeg);$bmp.Dispose()
   $script:liveLatestSnapshot=$jpg
   $msg=Copy-ForAi -Minutes 15 -Now $script:copyNow
   Require ($msg -eq 'Copied: Last 15 min + Snapshot') "msg [$msg]"
   Require ([Windows.Forms.Clipboard]::ContainsImage()) 'no image'
   Require ([Windows.Forms.Clipboard]::GetText().StartsWith('# Live meeting transcript (last 15 min)')) 'text lost beside image'
   Require ([IO.File]::Exists($jpg)) 'snapshot file locked/deleted'
   $script:liveLatestSnapshot=Join-Path $fixture 'missing.jpg'
   $msg=Copy-ForAi -Minutes 15 -Now $script:copyNow
   Require ($msg -eq 'Copied: Last 15 min') "missing image msg [$msg]"
  }finally{$s.Dispose();$script:liveLatestSnapshot=''}
 }
}
Check 'Copy for AI says so when there is no live session' {
 $script:liveStore=$null
 $msg=Copy-ForAi -Minutes 5
 Require ($msg -eq 'No Live Transcript Yet') "msg [$msg]"
}
Check 'Copy for AI reports busy clipboard instead of throwing' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-busy'
  try{
   Require ([ClipHolder]::HoldFor(2000)) 'could not hold the clipboard'
   $msg=$null;try{$msg=Copy-ForAi -Minutes 5 -Now $script:copyNow}catch{throw "threw: $($_.Exception.Message)"}
   Require ($msg -eq 'Clipboard Busy, Try Again') "msg [$msg]"
   Start-Sleep -Milliseconds 2200
  }finally{$s.Dispose()}
 }
}
Check 'Copy audio writes a valid wav and file drop' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-audio'
  try{
   Open-CoreWav (Join-Path $fixture 'copy-master.wav');Write-CoreRamp 3
   $msg=Copy-LiveAudio -Minutes 0 -Wait
   $list=[Windows.Forms.Clipboard]::GetFileDropList()
   Require ($list.Count -eq 1) "drop list $($list.Count)"
   $f=$list[0];Require ([IO.File]::Exists($f)) 'file missing'
   Require ([IO.Path]::GetFileName($f) -match '^audio_full_\d{6}\.wav$') "name $f"
   Require ([IO.Path]::GetDirectoryName($f) -eq $script:liveSessionDir) 'not in the session folder'
   Require ($msg -eq ('Copied Audio ('+[IO.Path]::GetFileName($f)+')')) "msg [$msg]"
   $b=[IO.File]::ReadAllBytes($f)
   Require ([Text.Encoding]::ASCII.GetString($b,0,4) -eq 'RIFF') 'no RIFF'
   Require ($b.Length -eq 44+3*32000) "length $($b.Length)"
   Require ([BitConverter]::ToInt16($b,44+2*16000) -eq 16000) 'sample data'
   $msg=Copy-LiveAudio -Minutes 5 -Wait
   $f5=[Windows.Forms.Clipboard]::GetFileDropList()[0]
   Require ([IO.Path]::GetFileName($f5) -match '^audio_last5min_\d{6}\.wav$') "name5 $f5"
  }finally{Close-CoreWav;$s.Dispose()}
 }
}
Check 'Copy audio without a recording says so' {
 $script:liveSessionDir='';$msg=Copy-LiveAudio -Minutes 0
 Require ($msg -eq 'No Live Recording Yet') "msg [$msg]"
}

Check 'hotkey window counts presses and reports conflicts' {
 $blocks=[regex]::Matches($source,"Add-Type (?:-ReferencedAssemblies [^\r\n]+ )?-TypeDefinition @'\r?\n([\s\S]*?)\r?\n'@")
 Require ($blocks.Count -ge 2) 'second Add-Type block missing'
 Require ($blocks[0].Groups[1].Value.Contains('namespace AudioEngine')) 'first block is not AudioEngine'
 Require ($blocks[1].Groups[1].Value.Contains('namespace ScreenTools')) 'second block is not ScreenTools'
 Require ($blocks.Count -ge 3 -and $blocks[2].Groups[1].Value.Contains('namespace CloudKey')) 'third block is not CloudKey'
 if(-not ('ScreenTools.HotkeyWindow' -as [type])){Add-Type -ReferencedAssemblies System.Windows.Forms,System.Drawing -TypeDefinition $blocks[1].Groups[1].Value}
 $a=New-Object ScreenTools.HotkeyWindow;$b=New-Object ScreenTools.HotkeyWindow
 try{
  Require ($a.Register(7,7,0x7A)) 'first register failed'   # Ctrl+Alt+Shift+F11
  Require (-not $b.Register(7,7,0x7A)) 'duplicate register should fail'
  Require ($a.TakePresses() -eq 0) 'phantom press'
  [ClipHolder]::SendHotkey($a.Handle);[ClipHolder]::SendHotkey($a.Handle)
  Require ($a.TakePresses() -eq 2) 'presses not counted'
  Require ($a.TakePresses() -eq 0) 'presses not cleared'
 }finally{$a.Dispose();$b.Dispose()}
}
Check 'last N min after Stop is measured from the recording end, not the clock' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-after-stop'
  try{
   Set-CoreField '_totalSamples' ([long](16000*(20*60+5)))   # 14:21:00 + 20:05 = 14:41:05
   $s.Finish($null,$null);$s.Dispose()
   $want=[AudioEngine.LiveFormat]::ForAi($s.Info,$s.Lines(),$s.Partial,5,$script:copyNow)
   $msg=Copy-ForAi -Minutes 5   # real clock is far past the end
   Require ($msg -eq 'Copied: Last 5 min') "msg [$msg]"
   $got=[Windows.Forms.Clipboard]::GetText()
   Require ($got -ceq $want) "differs:`n$got"
   Require ($got.Contains('[14:36:05] Eksaktong') -and -not $got.Contains('nothing new said')) 'lines missing after stop'
  }finally{Set-CoreField '_totalSamples' ([long]0)}
 }
}
Check 'failed or busy audio copies leave no orphan wav' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-orphan'
  try{
   Open-CoreWav (Join-Path $fixture 'copy-orphan.wav');Write-CoreRamp 2
   Require ([ClipHolder]::HoldFor(2000)) 'could not hold the clipboard'
   $msg=Copy-LiveAudio -Minutes 0 -Wait
   Require ($msg -eq 'Clipboard Busy, Try Again') "msg [$msg]"
   Require (@(Get-ChildItem -LiteralPath $script:liveSessionDir -Filter 'audio_*.wav').Count -eq 0) 'wav left after busy clipboard'
   Start-Sleep -Milliseconds 2200
  }finally{Close-CoreWav;$s.Dispose()}
 }
}
Check 'copy button: arrow zone opens the menu, main area and keyboard copy (real mouse messages)' {
 $script:UiScale=1.0
 $f=New-Object Windows.Forms.Form;$btn=New-Object Windows.Forms.Button;$btn.Size=New-Object Drawing.Size(250,46);$btn.Location=New-Object Drawing.Point(10,10)
 $btn.ContextMenuStrip=New-Object Windows.Forms.ContextMenuStrip
 $f.StartPosition='Manual';$f.Location=New-Object Drawing.Point(-3000,-3000);$f.ShowInTaskbar=$false;$f.Controls.Add($btn);$f.Show();$null=$btn.Handle   # Click only fires on a shown form
 $script:copyLog=New-Object Collections.ArrayList
 $script:Settings=@{CopyMinutes=5}
 function script:Show-CopyAiMenu($Button){[void]$script:copyLog.Add('menu')}
 function script:Invoke-CopyForAi([int]$Minutes){[void]$script:copyLog.Add("copy$Minutes")}
 try{
  Initialize-CopyAiButton $btn
  $zone=Get-SplitArrowZone $btn.Width $btn.Height
  $ax=$zone.Left+[int]($zone.Width/2);$mx=40;$y=23
  function Click-At($x){[ClipHolder]::Mouse($btn.Handle,0x201,$x,$y);[ClipHolder]::Mouse($btn.Handle,0x202,$x,$y)}
  Click-At $ax;Require (($script:copyLog -join ',') -eq 'menu') "arrow click: $($script:copyLog -join ',')"
  $script:copyLog.Clear();$btn.PerformClick();Require (($script:copyLog -join ',') -eq 'copy5') "keyboard after arrow: $($script:copyLog -join ',')"
  $script:copyLog.Clear();Click-At $mx;Require (($script:copyLog -join ',') -eq 'copy5') "main click: $($script:copyLog -join ',')"
  $script:copyLog.Clear();Click-At $ax;Click-At $mx;Require (($script:copyLog -join ',') -eq 'menu,copy5') "arrow then main: $($script:copyLog -join ',')"
  $script:copyLog.Clear();[ClipHolder]::Mouse($btn.Handle,0x201,$ax,$y);[ClipHolder]::Mouse($btn.Handle,0x2A3,0,0)   # WM_MOUSELEAVE: pressed in arrow, released elsewhere
  $btn.PerformClick();Require (($script:copyLog -join ',') -eq 'copy5') "stale after leave: $($script:copyLog -join ',')"
  $script:copyLog.Clear();$zone2=Get-SplitArrowZone 250 46;$script:UiScale=1.5;$z15=Get-SplitArrowZone 250 46;$script:UiScale=1.0
  Require ($z15.Width -eq 42 -and $zone2.Width -eq 28) "zone scaling $($zone2.Width)/$($z15.Width)"
 }finally{$f.Dispose();Remove-Item function:script:Show-CopyAiMenu,function:script:Invoke-CopyForAi -ErrorAction SilentlyContinue}
}
Check 'Copy for AI after Stop cuts from the whole-second session start, like MCP' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-after-stop-frac'
  try{
   $s.Info.StartLocal=[datetime]'2026-12-11 14:21:00.600'   # status.json sessionStart keeps whole seconds only
   Set-CoreField '_totalSamples' ([long](16000*(20*60+5)))
   $s.Finish($null,$null);$s.Dispose()
   $msg=Copy-ForAi -Minutes 5
   $got=[Windows.Forms.Clipboard]::GetText()
   Require ($got.Contains("`n[14:36:05] Eksaktong")) "cutoff not at 14:36:05 (whole-second start + recorded):`n$got"
  }finally{Set-CoreField '_totalSamples' ([long]0)}
 }
}
Check 'Connect AI agent texts name the install folder exactly' {
 $t=Get-AgentConnectText 'C:\Program Files\AI Transcriber Studio'
 Require ($t.Claude -ceq 'claude mcp add --scope user ai-transcriber "--" "C:\Program Files\AI Transcriber Studio\AITranscriber.exe" --mcp') "claude [$($t.Claude)]"
 Require ($t.Codex -ceq ("[mcp_servers.ai-transcriber]`r`ncommand = 'C:\Program Files\AI Transcriber Studio\AITranscriber.exe'`r`nargs = [`"--mcp`"]")) "codex [$($t.Codex)]"
 $q=Get-AgentConnectText "C:\Users\O'Neil\AI Transcriber Studio\"
 Require ($q.Claude -ceq "claude mcp add --scope user ai-transcriber `"--`" `"C:\Users\O'Neil\AI Transcriber Studio\AITranscriber.exe`" --mcp") "trailing slash [$($q.Claude)]"
 Require ($q.Codex.Contains('command = "C:\\Users\\O''Neil\\AI Transcriber Studio\\AITranscriber.exe"')) "apostrophe needs a TOML basic string [$($q.Codex)]"
}
Check 'Connect AI agent Copy uses the busy-clipboard handling' {
 Use-ClipboardGuard {
  $msg=Copy-AgentConnectText 'claude mcp add x'
  Require ($msg -eq 'Copied') "msg [$msg]"
  Require ([Windows.Forms.Clipboard]::GetText() -ceq 'claude mcp add x') 'clipboard text'
  Require ([ClipHolder]::HoldFor(2000)) 'could not hold the clipboard'
  $msg=$null;try{$msg=Copy-AgentConnectText 'y'}catch{throw "threw: $($_.Exception.Message)"}
  Require ($msg -eq 'Clipboard Busy, Try Again') "busy msg [$msg]"
  Start-Sleep -Milliseconds 2200
 }
}
Check 'Connect AI agent dialog shows both snippets read-only with Copy buttons' {
 Use-ClipboardGuard {
  $dir='C:\Program Files\AI Transcriber Studio'
  $d=New-ConnectAgentDialog $dir
  try{
   $d.StartPosition='Manual';$d.Location=New-Object Drawing.Point(-3000,-3000);$d.ShowInTaskbar=$false;$d.Show()
   Require ($d.Text -eq 'Connect AI Agent') "title [$($d.Text)]"
   $intro=@($d.Controls|Where-Object{$_ -is [Windows.Forms.Label] -and $_.Text.Contains('--mcp')})
   Require ($intro.Count -eq 1 -and -not $intro[0].Text.Contains('only reads') -and $intro[0].Text.Contains('saves the audio clips')) ('intro must say the server writes audio clips: '+$intro[0].Text)
   $all=New-Object Collections.ArrayList;$stack=New-Object Collections.Stack;$stack.Push($d)
   while($stack.Count){$c=$stack.Pop();[void]$all.Add($c);foreach($k in $c.Controls){$stack.Push($k)}}
   $boxes=@($all|Where-Object{$_ -is [Windows.Forms.TextBox]}|Sort-Object Top)
   $copies=@($all|Where-Object{$_ -is [Windows.Forms.Button] -and $_.Text -eq 'Copy'}|Sort-Object Top)
   $t=Get-AgentConnectText $dir
   Require ($boxes.Count -eq 2) "text boxes $($boxes.Count)"
   Require ($boxes[0].ReadOnly -and $boxes[1].ReadOnly) 'text boxes must be read-only'
   Require ($boxes[0].Text -ceq $t.Claude -and $boxes[1].Text -ceq $t.Codex) 'text box contents'
   Require ($boxes[1].Multiline) 'Codex block must be multi-line'
   Require ($copies.Count -eq 2) "copy buttons $($copies.Count)"
   $copies[0].PerformClick();Require ([Windows.Forms.Clipboard]::GetText() -ceq $t.Claude) 'first Copy'
   $copies[1].PerformClick();Require ([Windows.Forms.Clipboard]::GetText() -ceq $t.Codex) 'second Copy'
   Require (@($all|Where-Object{$_ -is [Windows.Forms.Label] -and $_.Text -eq 'Copied'}).Count -eq 1) 'copy status not shown in the dialog'
   foreach($b in @($boxes+$copies)){Require ($b.Right -le $d.ClientSize.Width -and $b.Bottom -le $d.ClientSize.Height) ('control outside the dialog: '+$b.Bounds)}
  }finally{$d.Dispose()}
 }
}
Check 'Connect AI agent dialog scales once and shows every text whole at 96, 120, 144 and 192 DPI' {
 # The DPI is simulated the way Test-Layout.ps1 does it (the dialog's 96 dpi baseline becomes host/scale),
 # and the fonts are sized so they render at the target DPI's pixel size. At 120 DPI the labels once
 # inherited the dialog's font and were scaled twice (1206 px wide in a 1000 px dialog).
 $g=[Drawing.Graphics]::FromHwnd([IntPtr]::Zero);try{$hostDpi=[double]$g.DpiY}finally{$g.Dispose()}
 $fnText=($functions|Where-Object Name -eq 'New-ConnectAgentDialog'|Select-Object -First 1).Extent.Text
 Require ($fnText.Contains('[System.Drawing.SizeF]::new(96, 96)')) 'the dialog no longer declares its 96 dpi layout'
 $longDir='C:\Program Files\A Much Longer Install Folder Name for the Layout Check\Another Folder Level\AI Transcriber Studio'
 $copied=@{Done=$false}   # the child scopes below set it, so it is a table
 foreach($dpi in @(96,120,144,192)){
  foreach($dir in @('C:\Program Files\AI Transcriber Studio',$longDir)){
   $base=($hostDpi*96/$dpi).ToString('R',[Globalization.CultureInfo]::InvariantCulture)
   $tag="$dpi DPI, $(if($dir -eq $longDir){'long'}else{'default'}) folder"
   & {
    $FontUI=New-Object Drawing.Font('Segoe UI',[single](9*$dpi/$hostDpi))
    $FontMono=New-Object Drawing.Font('Cascadia Mono',[single](9.5*$dpi/$hostDpi))
    if($FontMono.Name -ne 'Cascadia Mono'){$FontMono.Dispose();$FontMono=New-Object Drawing.Font('Consolas',[single](9.5*$dpi/$hostDpi))}
    . ([scriptblock]::Create($fnText.Replace('[System.Drawing.SizeF]::new(96, 96)','[System.Drawing.SizeF]::new('+$base+', '+$base+')')))
    $d=New-ConnectAgentDialog $dir
    try{
     $d.StartPosition='Manual';$d.Location=New-Object Drawing.Point(-3000,-3000);$d.ShowInTaskbar=$false;$d.Show();[Windows.Forms.Application]::DoEvents()
     $cs=$d.ClientSize
     # Windows keeps a window within the screen's track size: a dialog bigger than this PC's screen
     # (192 DPI on a small screen) is checked against the size it asked for.
     $max=[Windows.Forms.SystemInformation]::MaxWindowTrackSize
     if($d.Width -ge $max.Width -or $d.Height -ge $max.Height){
      $close=@($d.Controls|Where-Object{$_ -is [Windows.Forms.Button] -and $_.Text -eq 'Close'})[0]
      $cs=[Drawing.Size]::new([int](800*$dpi/96),$close.Bottom+[int](10*$dpi/96))
      Write-Output "INFO $tag is bigger than this screen ($($d.Size), track size $max); checked in $cs"
     }
     Require ([Math]::Abs($cs.Width-[int](800*$dpi/96)) -le 2) "$tag client $cs is not scaled once"
     $ctls=@($d.Controls)
     foreach($c in $ctls){Require ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $cs.Width -and $c.Bottom -le $cs.Height) ("$tag outside the dialog: "+$c.GetType().Name+' '+$c.Text+' '+$c.Bounds+' in '+$cs)}
     for($i=0;$i -lt $ctls.Count;$i++){for($j=$i+1;$j -lt $ctls.Count;$j++){Require (-not $ctls[$i].Bounds.IntersectsWith($ctls[$j].Bounds)) ("$tag overlap: "+$ctls[$i].Text+' / '+$ctls[$j].Text)}}
     foreach($l in @($ctls|Where-Object{$_ -is [Windows.Forms.Label] -and $_.Text})){
      $h=Get-WrapTextHeight $l.Text $l.Font $l.ClientSize.Width
      Require ($h -le $l.ClientSize.Height) ("$tag label cut: '"+$l.Text+"' needs $h px in "+$l.ClientSize)
     }
     foreach($b in @($ctls|Where-Object{$_ -is [Windows.Forms.Button]})){$w=[Windows.Forms.TextRenderer]::MeasureText($b.Text,$b.Font).Width;Require ($w+16 -le $b.Width) ("$tag button '"+$b.Text+"' needs $w px in "+$b.Width)}
     $t=Get-AgentConnectText $dir
     $boxes=@($ctls|Where-Object{$_ -is [Windows.Forms.TextBox]}|Sort-Object Top)
     Require ($boxes.Count -eq 2 -and $boxes[0].Text -ceq $t.Claude -and $boxes[1].Text -ceq $t.Codex) "$tag box texts"
     # The Claude Code command wraps on screen and shows every line, or scrolls when it cannot.
     $cb=$boxes[0]
     Require ($cb.Multiline -and $cb.WordWrap -and $cb.ReadOnly) "$tag the Claude Code box does not wrap"
     $lines=$cb.GetLineFromCharIndex($cb.TextLength-1)+1
     $shown=$lines*$cb.Font.Height -le $cb.ClientSize.Height
     Require ($shown -or $cb.ScrollBars -eq 'Vertical') "$tag the Claude Code command needs $lines lines in $($cb.ClientSize) with no scroll bar"
     if($dir -ne $longDir){Require ($shown -and $lines -ge 2) "$tag the default command is not shown whole: $lines lines in $($cb.ClientSize)"}
     # The Codex block keeps its lines and scrolls sideways; all three lines fit above the scroll bar.
     $xb=$boxes[1]
     Require ($xb.Multiline -and -not $xb.WordWrap -and $xb.ScrollBars -eq 'Horizontal') "$tag the Codex box does not scroll sideways"
     Require (3*$xb.Font.Height -le $xb.ClientSize.Height) "$tag the Codex lines need $(3*$xb.Font.Height) px in $($xb.ClientSize)"
     if(-not $copied.Done -and $dpi -eq 120){
      Use-ClipboardGuard {
       $copy=@($ctls|Where-Object{$_ -is [Windows.Forms.Button] -and $_.Text -eq 'Copy'}|Sort-Object Top)[0]
       $copy.PerformClick();Require ([Windows.Forms.Clipboard]::GetText() -ceq $t.Claude) "$tag Copy is not the exact one-line command"
      }
      $copied.Done=$true
     }
    }finally{$d.Dispose();$FontUI.Dispose();$FontMono.Dispose()}
   }
  }
 }
}
Check 'Choose a time range dialog scales once and nothing overlaps or is cut at 96, 120, 144 and 192 DPI' {
 # The same DPI simulation as the Connect AI agent check above. At 120 DPI the From, To and Length
 # captions once inherited the dialog's font and were scaled twice (the From caption covered 14 px of
 # the From field).
 $g=[Drawing.Graphics]::FromHwnd([IntPtr]::Zero);try{$hostDpi=[double]$g.DpiY}finally{$g.Dispose()}
 $fnText=($functions|Where-Object Name -eq 'New-AudioRangeDialog'|Select-Object -First 1).Extent.Text
 Require ($fnText.Contains('[System.Drawing.SizeF]::new(96, 96)')) 'the dialog no longer declares its 96 dpi layout'
 $ownVisible=[Windows.Forms.Control].GetMethod('GetState',[Reflection.BindingFlags]'Instance,NonPublic')
 $st=[datetime]'2026-12-11 14:21:00'
 $errTexts=@('From must be earlier than To.','The chosen time is outside the recording.','Type the time as HH:mm:ss.')
 $savedScale=$script:UiScale
 try{
  foreach($dpi in @(96,120,144,192)){
   foreach($rec in @($true,$false)){
    $base=($hostDpi*96/$dpi).ToString('R',[Globalization.CultureInfo]::InvariantCulture)
    $tag="$dpi DPI, $(if($rec){'recording'}else{'stopped'})"
    & {
     $script:UiScale=$dpi/96.0
     $FontUI=New-Object Drawing.Font('Segoe UI',[single](9*$dpi/$hostDpi))
     . ([scriptblock]::Create($fnText.Replace('[System.Drawing.SizeF]::new(96, 96)','[System.Drawing.SizeF]::new('+$base+', '+$base+')')))
     $lines=foreach($p in @(@((16000*12),'We agreed to move the release to Friday so the last test run can finish first.'),@((16000*540),'Then the notes go to the whole team before noon, with the open questions at the end.'))){
      $l=New-Object AudioEngine.LiveLine;$l.StartSample=$p[0];$l.WallClock=$st.AddTicks([long]$p[0]*625);$l.Text=$p[1];$l}
     $d=New-AudioRangeDialog -StartLocal $st -TotalSamples ([long]16000*600) -Recording $rec -Lines @($lines)
     try{
      $d.StartPosition='Manual';$d.Location=New-Object Drawing.Point(-3000,-3000);$d.ShowInTaskbar=$false;$d.Show();[Windows.Forms.Application]::DoEvents()
      $cs=$d.ClientSize
      $max=[Windows.Forms.SystemInformation]::MaxWindowTrackSize
      if($d.Width -ge $max.Width -or $d.Height -ge $max.Height){Write-Output "INFO $tag is bigger than this screen ($($d.Size), track size $max)"}
      Require ([Math]::Abs($cs.Width-[int](640*$dpi/96)) -le 2) "$tag client $cs is not scaled once"
      Require ($d.Controls['lblRangeFirst'].Text.Length -gt 0 -and $d.Controls['lblRangeLast'].Text.Length -gt 0) "$tag the line previews are empty"
      foreach($text in @($errTexts+'')){
       $err=$d.Controls['lblRangeError'];$err.Text=$text
       $ctls=@($d.Controls|Where-Object{[bool]$ownVisible.Invoke($_,@(2))})
       Require ((@($ctls|Where-Object Name -eq 'chkRangeNow').Count -eq 1) -eq $rec) "$tag Now check box visibility"
       foreach($c in $ctls){Require ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $cs.Width -and $c.Bottom -le $cs.Height) ("$tag outside the dialog: "+$c.Name+' '+$c.Text+' '+$c.Bounds+' in '+$cs)}
       for($i=0;$i -lt $ctls.Count;$i++){for($j=$i+1;$j -lt $ctls.Count;$j++){Require (-not $ctls[$i].Bounds.IntersectsWith($ctls[$j].Bounds)) ("$tag overlap: "+$ctls[$i].Name+' ['+$ctls[$i].Text+'] '+$ctls[$i].Bounds+' / '+$ctls[$j].Name+' ['+$ctls[$j].Text+'] '+$ctls[$j].Bounds)}}
       foreach($l in @($ctls|Where-Object{$_ -is [Windows.Forms.Label] -and $_.Text})){
        if($l.Name -eq 'lblRangeError'){$sz=[Drawing.Size]::new(0,(Get-WrapTextHeight $l.Text $l.Font $l.ClientSize.Width))}
        else{$sz=[Windows.Forms.TextRenderer]::MeasureText($l.Text,$l.Font,[Drawing.Size]::new([int]::MaxValue,[int]::MaxValue),[Windows.Forms.TextFormatFlags]'NoPrefix, SingleLine')}
        Require ($sz.Width -le $l.ClientSize.Width -and $sz.Height -le $l.ClientSize.Height) ("$tag label cut: '"+$l.Text+"' needs $sz in "+$l.ClientSize)
       }
      }
      foreach($n in @('txtRangeFrom','txtRangeTo')){$c=$d.Controls[$n];$w=[Windows.Forms.TextRenderer]::MeasureText('00:00:00',$c.Font).Width;Require ($w+8 -le $c.ClientSize.Width) "$tag $n needs $w px in $($c.ClientSize)"}
      $chk=$d.Controls['chkRangeNow'];$w=[Windows.Forms.TextRenderer]::MeasureText($chk.Text,$chk.Font).Width;Require ($w+24 -le $chk.Width) "$tag Now needs $w px in $($chk.Width)"
      foreach($b in @($d.Controls|Where-Object{$_ -is [Windows.Forms.Button]})){$w=[Windows.Forms.TextRenderer]::MeasureText($b.Text,$b.Font).Width;Require ($w+16 -le $b.Width) ("$tag button '"+$b.Text+"' needs $w px in "+$b.Width)}
      # The captions sit on the fields' row: each caption ends before its field starts.
      $from=$d.Controls['txtRangeFrom'];$to=$d.Controls['txtRangeTo'];$dur=$d.Controls['lblRangeDur']
      $caps=@($d.Controls|Where-Object{$_ -is [Windows.Forms.Label] -and -not $_.Name}|Sort-Object Left)
      Require ($caps.Count -eq 3 -and ((($caps|ForEach-Object Text) -join '|') -ceq 'From|To|Length')) "$tag captions [$(($caps|ForEach-Object Text) -join '|')]"
      Require ($caps[0].Right -le $from.Left -and $caps[1].Right -le $to.Left -and $caps[2].Right -le $dur.Left) "$tag a caption runs into its field"
     }finally{$d.Dispose();$FontUI.Dispose()}
    }
   }
  }
 }finally{$script:UiScale=$savedScale}
}
Check 'Connect AI agent button opens the dialog with the app install folder' {
 Require ($source.Contains("New-AppButton -Text 'Connect AI Agent'")) 'Connect AI agent button missing'
 Require ($source -match '\$btnConnectAgent\.Add_Click\(\{\s*Show-ConnectAgentDialog\s*\}\)') 'click handler missing'
 Require ($source -match 'function Show-ConnectAgentDialog \{[\s\S]*?New-ConnectAgentDialog \$WhisperDir[\s\S]*?ShowDialog\(\$form\)') 'dialog must use $WhisperDir (the install folder)'
}
Check 'Copy for AI after Stop, before the final transcript, matches the stopped golden' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-stopped'
  try{
   $s.SetPartial('')
   Set-CoreField '_totalSamples' ([long](16000*(20*60+5)))
   $s.UpdateStatus(0,'',$false)   # Update-LiveFeed once capture stops: status.json says recording false
   $msg=Copy-ForAi -Minutes 5
   Require ($msg -eq 'Copied: Last 5 min') "msg [$msg]"
   $got=[Windows.Forms.Clipboard]::GetText()
   Require ($got -ceq [IO.File]::ReadAllText((Join-Path $script:copyFx 'expected-stopped-last5.md'),$script:utf8)) "differs from expected-stopped-last5.md:`n$got"
   $s.Finish($null,$null)
   $null=Copy-ForAi -Minutes 5
   Require ([Windows.Forms.Clipboard]::GetText().EndsWith("Status: recording finished`n")) ('finished without a final path: '+[Windows.Forms.Clipboard]::GetText())
  }finally{Set-CoreField '_totalSamples' ([long]0);$s.Dispose()}
 }
}
Check 'Copy audio never overwrites or deletes another clip with the same name' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-collide'
  try{
   Open-CoreWav (Join-Path $fixture 'copy-collide.wav');Write-CoreRamp 2
   function script:Get-Date{param([string]$Format)'143005'}
   $taken=Join-Path $script:liveSessionDir 'audio_last5min_143005.wav';[IO.File]::WriteAllBytes($taken,[byte[]](1,2,3))
   $msg=Copy-LiveAudio -Minutes 5 -Wait
   $f=[Windows.Forms.Clipboard]::GetFileDropList()[0]
   Require ([IO.Path]::GetFileName($f) -eq 'audio_last5min_143005_2.wav') "name [$f] msg [$msg]"
   Require ($msg -eq 'Copied Audio (audio_last5min_143005_2.wav)') "msg [$msg]"
   Require ((([IO.File]::ReadAllBytes($taken)) -join ',') -eq '1,2,3') 'the existing clip was overwritten'
   Require ([ClipHolder]::HoldFor(2000)) 'could not hold the clipboard'
   $msg=Copy-LiveAudio -Minutes 5 -Wait
   Require ($msg -eq 'Clipboard Busy, Try Again') "busy msg [$msg]"
   Require ([IO.File]::Exists($taken) -and [IO.File]::Exists($f)) 'a busy copy deleted another clip'
   Require (-not [IO.File]::Exists((Join-Path $script:liveSessionDir 'audio_last5min_143005_3.wav'))) 'a busy copy left its own wav'
   Start-Sleep -Milliseconds 2200
   $msg=Copy-LiveAudio -Minutes 5 -Wait   # the name the busy copy freed is taken again
   Require ($msg -eq 'Copied Audio (audio_last5min_143005_3.wav)') "third msg [$msg]"
   Require ((([IO.File]::ReadAllBytes($taken)) -join ',') -eq '1,2,3') 'a later copy overwrote the existing clip'
  }finally{Remove-Item function:script:Get-Date -ErrorAction SilentlyContinue;Close-CoreWav;$s.Dispose()}
 }
}
# ---- Copy audio on a worker thread, quick menu (Task 15) ----
Check 'copy audio worker keeps the UI timer ticking' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-ticks'
  try{
   Open-CoreWav (Join-Path $fixture 'copy-ticks.wav');Write-CoreRamp 1200   # 20 min
   $script:uiTicks=0
   $t=New-Object Windows.Forms.Timer;$t.Interval=15;$t.Add_Tick({$script:uiTicks++})
   $w=[Diagnostics.Stopwatch]::StartNew();$t.Start()
   try{$msg=Copy-LiveAudio -Minutes 0 -Wait}finally{$t.Stop();$t.Dispose()}
   $ms=$w.ElapsedMilliseconds
   Require ($msg -like 'Copied Audio (audio_full_*.wav)') "msg [$msg]"
   Require ($script:uiTicks -ge [int]($ms/50)) "UI timer ticked $($script:uiTicks) times in $ms ms"
   $f=[Windows.Forms.Clipboard]::GetFileDropList()[0]
   Require ((New-Object IO.FileInfo($f)).Length -eq 44+1200*32000) 'clip length'
  }finally{Close-CoreWav;$s.Dispose()}
 }
}
Check 'quick menu offers 1/5/10/30/whole/range and remembers the choice' {
 $savedSettings=$script:Settings;$savedMenu=$script:mnuCopyAudio
 $script:Settings=@{CopyMinutes=15;CopyAudioMinutes=5}
 $script:liveSessionDir=''   # the copy a pick starts answers at once
 try{
  $script:mnuCopyAudio=New-CopyAudioMenu
  Require ((@($mnuCopyAudio.Items|ForEach-Object{[int]$_.Tag}) -join ',') -eq '1,5,10,30,0,-1') ('tags '+(@($mnuCopyAudio.Items|ForEach-Object{$_.Tag}) -join ','))
  $want=@('Last 1 min','Last 5 min','Last 10 min','Last 30 min','Whole Meeting','Choose a Time Range')
  Require ((@($mnuCopyAudio.Items|ForEach-Object{$_.Text}) -join '|') -ceq ($want -join '|')) ('texts '+(@($mnuCopyAudio.Items|ForEach-Object{$_.Text}) -join '|'))
  Initialize-CopyAudioMenu $mnuCopyAudio
  Require ((@($mnuCopyAudio.Items|Where-Object{$_.Checked}|ForEach-Object{[int]$_.Tag}) -join ',') -eq '5') 'the saved choice is not checked'
  $ten=@($mnuCopyAudio.Items|Where-Object{[int]$_.Tag -eq 10})[0]
  $ten.PerformClick()
  Require ($script:Settings.CopyAudioMinutes -eq 10) "CopyAudioMinutes [$($script:Settings.CopyAudioMinutes)]"
  Require ((@($mnuCopyAudio.Items|Where-Object{$_.Checked}|ForEach-Object{[int]$_.Tag}) -join ',') -eq '10') 'only the Tag-10 item is checked'
  Require ($btnCopyAudio.Text -eq 'Copy Audio (10 min)') "face [$($btnCopyAudio.Text)]"
  Require ($script:Settings.CopyMinutes -eq 15) 'Copy for AI range changed'
  Require ((Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8|ConvertFrom-Json).CopyAudioMinutes -eq 10) 'CopyAudioMinutes not exported'
  @($mnuCopyAudio.Items|Where-Object{[int]$_.Tag -eq -1})[0].PerformClick()
  Require ($script:Settings.CopyAudioMinutes -eq 10) 'Choose a time range changed the remembered choice'
  Require ($btnCopyAudio.Text -eq 'Copy Audio (10 min)') "the range item changed the face [$($btnCopyAudio.Text)]"
  Require ((Get-CopyAudioButtonText 10) -eq 'Copy Audio (10 min)') "text10 [$(Get-CopyAudioButtonText 10)]"
  Require ((Get-CopyAudioButtonText 0) -eq 'Copy Audio (Whole Meeting)') "text0 [$(Get-CopyAudioButtonText 0)]"
  foreach($v in @(@(0,0),@(1,1),@(5,5),@(10,10),@(30,30),@(15,5),@(2,5),@(200,5))){$script:Settings.CopyAudioMinutes=$v[0];Require ((Get-CopyAudioMinutes) -eq $v[1]) "CopyAudioMinutes $($v[0]) reads as $(Get-CopyAudioMinutes)"}
  $script:Settings.Remove('CopyAudioMinutes');Require ((Get-CopyAudioMinutes) -eq 5) 'a missing CopyAudioMinutes is not 5'
  Require ($source -match '(?m)^\s+CopyAudioMinutes = 5\b') 'CopyAudioMinutes default missing'
 }finally{$script:mnuCopyAudio.Dispose();$script:mnuCopyAudio=$savedMenu;$script:Settings=$savedSettings;$btnCopyAudio.Text='Copy Audio'}
}
Check 'Copy audio face remembers the choice' {
 $savedSettings=$script:Settings;$savedMenu=$script:mnuCopyAudio
 $script:Settings=@{CopyMinutes=15;CopyAudioMinutes=5}
 $script:liveSessionDir=''   # the copy a pick starts answers at once
 try{
  $script:mnuCopyAudio=New-CopyAudioMenu
  Initialize-CopyAudioMenu $mnuCopyAudio
  @($mnuCopyAudio.Items|Where-Object{[int]$_.Tag -eq 10})[0].PerformClick()
  Require ($btnCopyAudio.Text -eq 'Copy Audio (10 min)') "face after the 10 item [$($btnCopyAudio.Text)]"
  @($mnuCopyAudio.Items|Where-Object{[int]$_.Tag -eq 0})[0].PerformClick()
  Require ($btnCopyAudio.Text -eq 'Copy Audio (Whole Meeting)') "face after the whole-meeting item [$($btnCopyAudio.Text)]"
  Require ($script:Settings.CopyAudioMinutes -eq 0) "CopyAudioMinutes [$($script:Settings.CopyAudioMinutes)]"
  # At startup (after STATE) the face shows the remembered choice too.
  $st=$source.IndexOf('#  STATE')
  $m=[regex]::Match($source,'(?m)^\$btnCopyAudio\.Text = Get-CopyAudioButtonText \(Get-CopyAudioMinutes\)')
  Require ($st -gt 0 -and $m.Success -and $m.Index -gt $st) 'the startup face is not set from the remembered choice after STATE'
 }finally{$script:mnuCopyAudio.Dispose();$script:mnuCopyAudio=$savedMenu;$script:Settings=$savedSettings;$btnCopyAudio.Text='Copy Audio'}
}
Check 'copy audio while recording reads ring and WAV during capture' {
 $dir=Join-Path $fixture 'copy-rec';[void][IO.Directory]::CreateDirectory($dir)
 Open-CoreWav (Join-Path $fixture 'copy-rec.wav');Write-CoreRamp 130
 Set-CoreField '_recRunning' $true
 try{
  $j=[AudioEngine.CoreAudio]::BeginWriteRange(0,16000*130,$dir,'audio_rec')
  Write-CoreRamp 10 (16000*130)   # capture goes on while the clip is written
  $w=[Diagnostics.Stopwatch]::StartNew();while(-not $j.Done -and $w.ElapsedMilliseconds -lt 30000){Start-Sleep -Milliseconds 10}
  Require ($j.Done -and $j.Ok) "job [$($j.Done)] [$($j.Error)]"
  $b=[IO.File]::ReadAllBytes($j.Path)
  Require ($b.Length -eq 44+130*32000) "length $($b.Length)"
  $bad=[RampTool]::FirstMismatch($b,30000);Require ($bad -lt 0) "sample $bad is not the ramp"
  Require ((Get-CoreField '_dataBytes') -eq 140*32000) "core _dataBytes $(Get-CoreField '_dataBytes')"
 }finally{Set-CoreField '_recRunning' $false;Close-CoreWav}
}
Check 'clipboard busy is retried three times then reported' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-retry'
  try{
   Open-CoreWav (Join-Path $fixture 'copy-retry.wav');Write-CoreRamp 3
   Require ([ClipHolder]::HoldFor(150)) 'could not hold the clipboard'
   $msg=Copy-LiveAudio -Minutes 0 -Wait
   Require ($msg -like 'Copied Audio (audio_full_*.wav)') "short hold [$msg]"
   $f=[Windows.Forms.Clipboard]::GetFileDropList()[0];Require ([IO.File]::Exists($f)) 'clip missing'
   $before=@(Get-ChildItem -LiteralPath $script:liveSessionDir -Filter 'audio_*.wav').Count
   Require ([ClipHolder]::HoldFor(2000)) 'could not hold the clipboard'
   $msg=Copy-LiveAudio -Minutes 0 -Wait
   Require ($msg -eq 'Clipboard Busy, Try Again') "long hold [$msg]"
   Require ($script:copyAudioLast.Tries -eq 3) "tries $($script:copyAudioLast.Tries)"
   Require (@(Get-ChildItem -LiteralPath $script:liveSessionDir -Filter 'audio_*.wav').Count -eq $before) 'orphan wav after a busy clipboard'
   Start-Sleep -Milliseconds 2200
  }finally{Close-CoreWav;$s.Dispose()}
 }
}
Check 'whole-meeting copy works after the session was moved' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-moved\Recording_mv_live'
  $live=$script:liveSessionDir;$master=Join-Path $fixture 'copy-moved\Recording_mv.wav'
  try{
   Open-CoreWav $master;Write-CoreRamp 130
   [void]$ctype.GetMethod('FinalizeRecordingFile',$cflags).Invoke($null,@())
   $s.Dispose()
   $newWav=Join-Path $fixture 'copy-moved\Team.wav';$newLive=Join-Path $fixture 'copy-moved\Team - Live'
   [IO.File]::Move($master,$newWav);[IO.Directory]::Move($live,$newLive)
   [AudioEngine.CoreAudio]::SetFinishedWavPath($newWav)
   $script:liveSessionDir=$newLive
   $msg=Copy-LiveAudio -Minutes 0 -Wait
   $f=[Windows.Forms.Clipboard]::GetFileDropList()[0]
   Require ($msg -eq ('Copied Audio ('+[IO.Path]::GetFileName($f)+')')) "msg [$msg]"
   Require ([IO.Path]::GetDirectoryName($f) -eq $newLive) "folder [$f]"
   $b=[IO.File]::ReadAllBytes($f)
   Require ($b.Length -eq 44+130*32000) "length $($b.Length)"
   Require ([BitConverter]::ToInt16($b,44) -eq 0 -and [BitConverter]::ToInt16($b,44+2*5) -eq 5) 'first samples'
  }finally{Close-CoreWav;$script:liveSessionDir=''}
 }
}
Check 'Start-CopyAudio names range and line clips by wall clock' {
 Use-ClipboardGuard {
  $s=New-CopyStore 'copy-range'
  try{
   Open-CoreWav (Join-Path $fixture 'copy-range.wav');Write-CoreRamp 3
   function script:Get-Date{param([string]$Format)'143005'}
   foreach($k in @('range','lines')){
    Require (-not (Start-CopyAudio -From 16000 -To 48000 -Kind $k)) 'start refused'
    $msg=Wait-CopyAudio
    $f=[Windows.Forms.Clipboard]::GetFileDropList()[0]
    $want=if($k -eq 'range'){'audio_142101-142103_143005.wav'}else{'audio_142101-142103_143005_2.wav'}
    Require ([IO.Path]::GetFileName($f) -eq $want) "$k name [$f] [$msg]"
    $b=[IO.File]::ReadAllBytes($f);Require ($b.Length -eq 44+2*32000 -and [BitConverter]::ToInt16($b,44) -eq 16000) "$k samples"
   }
  }finally{Remove-Item function:script:Get-Date -ErrorAction SilentlyContinue;Close-CoreWav;$s.Dispose()}
 }
}
# ---- Copy audio range dialog and line ranges (Task 16) ----
function New-RangeLines([datetime]$start,[long[]]$starts){
 $i=0;foreach($s in $starts){$i++;$l=New-Object AudioEngine.LiveLine;$l.StartSample=$s;$l.WallClock=$start.AddTicks($s*625);$l.Text="line $i";$l}
}
function Get-RangePart($d,[string]$name){$c=$d.Controls[$name];if($null -eq $c){throw "no control $name"};$c}
function Show-Offscreen($d){$d.StartPosition='Manual';$d.Location=New-Object Drawing.Point(-3000,-3000);$d.ShowInTaskbar=$false;$d.Show();[Windows.Forms.Application]::DoEvents()}
$script:ctlGetState=[Windows.Forms.Control].GetMethod('GetState',[Reflection.BindingFlags]'Instance,NonPublic')
function Test-OwnVisible($c){[bool]$script:ctlGetState.Invoke($c,@(2))}   # STATE_VISIBLE: the control's own Visible, shown parent or not
$script:rangeOrder='From must be earlier than To.';$script:rangeOutside='The chosen time is outside the recording.'
Check 'range across midnight maps to the right samples' {
 $st=[datetime]'2026-12-14 23:58:00'
 $t=ConvertFrom-RangeTime -Text '23:59:00' -StartLocal $st
 Require ($t -eq [datetime]'2026-12-14 23:59:00') "23:59:00 -> $t"
 Require ([AudioEngine.ClipRange]::SampleAt($st,$t) -eq 960000) "23:59:00 sample $([AudioEngine.ClipRange]::SampleAt($st,$t))"
 $t=ConvertFrom-RangeTime -Text '00:01:00' -StartLocal $st
 Require ($t -eq [datetime]'2026-12-15 00:01:00') "00:01:00 -> $t"
 Require ([AudioEngine.ClipRange]::SampleAt($st,$t) -eq 2880000) "00:01:00 sample $([AudioEngine.ClipRange]::SampleAt($st,$t))"
 foreach($bad in @('','abc','25:00:00','23:61:00','23:59')){Require ($null -eq (ConvertFrom-RangeTime -Text $bad -StartLocal $st)) "[$bad] parsed"}
 # The start's own second never jumps a day ahead, even when the start has a fraction.
 $t=ConvertFrom-RangeTime -Text '14:21:00' -StartLocal ([datetime]'2026-12-11 14:21:00.400')
 Require ($t -eq [datetime]'2026-12-11 14:21:00') "start second -> $t"
 $d=New-AudioRangeDialog -StartLocal $st -TotalSamples (16000*240) -Recording $false -Lines @()
 try{
  (Get-RangePart $d 'txtRangeFrom').Text='23:59:00';(Get-RangePart $d 'txtRangeTo').Text='00:01:00'
  $r=(Get-RangePart $d 'rangeBar').Tag
  Require ($r.From -eq 960000 -and $r.To -eq 2880000) "dialog range $($r.From)-$($r.To)"
  Require ((Get-RangePart $d 'lblRangeDur').Text -ceq '00:02:00') "duration [$((Get-RangePart $d 'lblRangeDur').Text)]"
  Require ((Get-RangePart $d 'btnRangeCopy').Enabled) 'Copy disabled for a valid range across midnight'
 }finally{$d.Dispose()}
}
Check 'range dialog fields and handles stay in sync' {
 $st=[datetime]'2026-12-11 14:21:00';$total=[long]16000*600
 $d=New-AudioRangeDialog -StartLocal $st -TotalSamples $total -Recording $false -Lines @(New-RangeLines $st @(16000,(16000*65),(16000*130),(16000*200)))
 try{
  $bar=Get-RangePart $d 'rangeBar';$from=Get-RangePart $d 'txtRangeFrom';$to=Get-RangePart $d 'txtRangeTo'
  Require ($bar.Tag.From -eq 0 -and $bar.Tag.To -eq $total) "initial $($bar.Tag.From)-$($bar.Tag.To)"
  Require ($from.Text -ceq '14:21:00' -and $to.Text -ceq '14:31:00') "initial text [$($from.Text)] [$($to.Text)]"
  $x0=Get-RangeBarX $bar $bar.Tag.From
  $from.Text='14:22:00'
  Require ($bar.Tag.From -eq 960000) "typing From: handle at $($bar.Tag.From)"
  Require ((Get-RangeBarX $bar $bar.Tag.From) -gt $x0) 'typing From did not move the handle'
  $to.Text='14:24:00'
  Require ($bar.Tag.To -eq 2880000) "typing To: handle at $($bar.Tag.To)"
  Require ((Get-RangePart $d 'lblRangeDur').Text -ceq '00:02:00') "duration [$((Get-RangePart $d 'lblRangeDur').Text)]"
  Require ((Get-RangePart $d 'lblRangeFirst').Text -ceq '[14:22:05] line 2') "first [$((Get-RangePart $d 'lblRangeFirst').Text)]"
  Require ((Get-RangePart $d 'lblRangeLast').Text -ceq '[14:23:10] line 3') "last [$((Get-RangePart $d 'lblRangeLast').Text)]"
  Set-RangeHandle -Dialog $d -Which From -Sample (16000*90+8000)
  Require ($from.Text -ceq '14:22:30') "handle -> From text [$($from.Text)]"
  Require ($bar.Tag.From -eq 16000*90+8000) "the text round trip moved the handle to $($bar.Tag.From)"
  Set-RangeHandle -Dialog $d -Which To -Sample (16000*150)
  Require ($to.Text -ceq '14:23:30') "handle -> To text [$($to.Text)]"
  Require ((Get-RangePart $d 'lblRangeDur').Text -ceq '00:00:59') "duration after handles [$((Get-RangePart $d 'lblRangeDur').Text)]"
  Require ((Get-RangePart $d 'lblRangeFirst').Text -ceq '[14:23:10] line 3' -and (Get-RangePart $d 'lblRangeLast').Text -ceq '') 'one line in range: first shows it, last is empty'
  Set-RangeHandle -Dialog $d -Which From -Sample ($total*2)
  Require ($bar.Tag.From -eq $bar.Tag.To) "a handle never passes the other one: $($bar.Tag.From)-$($bar.Tag.To)"
  Set-RangeHandle -Dialog $d -Which From -Sample 0
  # Real mouse messages: drag the From handle to 14:22:00.
  Show-Offscreen $d
  $y=[int]($bar.ClientSize.Height/4);$xa=Get-RangeBarX $bar 0;$xb=Get-RangeBarX $bar 960000
  [ClipHolder]::Mouse($bar.Handle,0x201,$xa,$y);[ClipHolder]::Mouse($bar.Handle,0x200,[int](($xa+$xb)/2),$y);[ClipHolder]::Mouse($bar.Handle,0x200,$xb,$y);[ClipHolder]::Mouse($bar.Handle,0x202,$xb,$y)
  [Windows.Forms.Application]::DoEvents()
  $px=[long][Math]::Ceiling($total/[double]((Get-RangeBarX $bar $total)-(Get-RangeBarX $bar 0)))
  Require ([Math]::Abs($bar.Tag.From-960000) -le $px) "dragged From to $($bar.Tag.From), want 960000 +- $px"
  Require ($bar.Tag.To -eq 16000*150) "the drag moved To: $($bar.Tag.To)"
  Require ($from.Text -ceq (Get-RangeTimeText -StartLocal $st -Sample $bar.Tag.From)) "drag text [$($from.Text)]"
  # A click near the To handle takes the To handle.
  $xt=Get-RangeBarX $bar (16000*150);$xn=Get-RangeBarX $bar (16000*200)
  [ClipHolder]::Mouse($bar.Handle,0x201,$xt+1,$y);[ClipHolder]::Mouse($bar.Handle,0x200,$xn,$y);[ClipHolder]::Mouse($bar.Handle,0x202,$xn,$y)
  [Windows.Forms.Application]::DoEvents()
  Require ([Math]::Abs($bar.Tag.To-16000*200) -le $px) "dragged To to $($bar.Tag.To)"
  [ClipHolder]::Mouse($bar.Handle,0x200,$xa,$y);[Windows.Forms.Application]::DoEvents()
  Require ([Math]::Abs($bar.Tag.To-16000*200) -le $px) 'a move after the button went up still drags'
 }finally{$d.Dispose()}
}
Check 'invalid ranges disable Copy and say why' {
 $st=[datetime]'2026-12-11 14:21:00';$total=[long]16000*600
 $d=New-AudioRangeDialog -StartLocal $st -TotalSamples $total -Recording $false -Lines @()
 try{
  $from=Get-RangePart $d 'txtRangeFrom';$to=Get-RangePart $d 'txtRangeTo';$btn=Get-RangePart $d 'btnRangeCopy';$err=Get-RangePart $d 'lblRangeError'
  Require ($btn.Enabled -and $err.Text -eq '') "initial whole range [$($err.Text)]"
  $from.Text='14:25:00';$to.Text='14:24:00'
  Require ($btn.Enabled -eq $false) 'Copy enabled with From after To'
  Require ($err.Text -ceq $script:rangeOrder) "order reason [$($err.Text)]"
  $from.Text='14:24:00'
  Require ($btn.Enabled -eq $false -and $err.Text -ceq $script:rangeOrder) "From = To [$($err.Text)]"
  $from.Text='14:22:00';$to.Text='14:40:00'
  Require ($btn.Enabled -eq $false -and $err.Text -ceq $script:rangeOutside) "To after the end [$($err.Text)]"
  $to.Text='14:20:00'   # earlier than the start reads as the next day (midnight rule): past the end
  Require ($btn.Enabled -eq $false -and $err.Text -ceq $script:rangeOutside) "To before the start [$($err.Text)]"
  $to.Text='14:24:00';$from.Text='14:20:00'
  Require ($btn.Enabled -eq $false -and $err.Text -ceq $script:rangeOrder) "From before the start [$($err.Text)]"
  $from.Text='14:22:00'
  Require ($btn.Enabled -and $err.Text -eq '') "a fixed range stays refused [$($err.Text)]"
  $from.Text='14:2x:00'
  Require ($btn.Enabled -eq $false -and $err.Text -ceq 'Type the time as HH:mm:ss.') "unreadable time [$($err.Text)]"
  Require ($d.Tag -eq $null) 'the dialog has a result before Copy'
 }finally{$d.Dispose()}
 # A start with a fraction: its own second, as shown, is the start, not "outside".
 $d=New-AudioRangeDialog -StartLocal ([datetime]'2026-12-11 14:21:00.400') -TotalSamples $total -Recording $false -Lines @()
 try{
  $from=Get-RangePart $d 'txtRangeFrom';$to=Get-RangePart $d 'txtRangeTo'
  $to.Text='14:23:00';$from.Text='14:22:00';$from.Text='14:21:00'
  Require ((Get-RangePart $d 'rangeBar').Tag.From -eq 0 -and (Get-RangePart $d 'btnRangeCopy').Enabled) "start second: From $((Get-RangePart $d 'rangeBar').Tag.From) [$((Get-RangePart $d 'lblRangeError').Text)]"
 }finally{$d.Dispose()}
}
Check 'now follows the live end' {
 $st=[datetime]'2026-12-11 14:21:00';$total=[long]16000*600
 $d=New-AudioRangeDialog -StartLocal $st -TotalSamples $total -Recording $true -Lines @()
 try{
  $chk=Get-RangePart $d 'chkRangeNow';$to=Get-RangePart $d 'txtRangeTo';$copy=Get-RangePart $d 'btnRangeCopy'
  Require ($chk.Text -ceq 'Now' -and (Test-OwnVisible $chk)) 'now hidden while recording'
  Require ($chk.Checked -and -not $to.Enabled) 'while recording the end starts at now'
  Show-Offscreen $d
  (Get-RangePart $d 'txtRangeFrom').Text='14:22:00'
  $copy.PerformClick()
  Require ($null -ne $d.Tag) 'Copy set no result'
  Require ($d.Tag.Now -eq $true -and $d.Tag.From -eq 960000 -and $d.Tag.To -eq $total) "result $($d.Tag.From)-$($d.Tag.To) now=$($d.Tag.Now)"
  $chk.Checked=$false
  Require ($to.Enabled) 'To stays locked without now'
  $to.Text='14:24:00';$copy.PerformClick()
  Require ($d.Tag.Now -eq $false -and $d.Tag.To -eq 2880000) "result without now $($d.Tag.From)-$($d.Tag.To) now=$($d.Tag.Now)"
  $chk.Checked=$true
  Require ((Get-RangePart $d 'rangeBar').Tag.To -eq $total -and $to.Text -ceq '14:31:00') "now moves the end back to the live end: $((Get-RangePart $d 'rangeBar').Tag.To) [$($to.Text)]"
  (Get-RangePart $d 'txtRangeFrom').Text='14:23:00';$chk.Checked=$false;$to.Text='14:22:00'
  (Get-RangePart $d 'btnRangeAll').PerformClick()
  $r=(Get-RangePart $d 'rangeBar').Tag
  Require ($r.From -eq 0 -and $r.To -eq $total -and $chk.Checked) "Whole meeting while recording: $($r.From)-$($r.To) now=$($chk.Checked)"
 }finally{$d.Dispose()}
 $d=New-AudioRangeDialog -StartLocal $st -TotalSamples $total -Recording $false -Lines @()
 try{
  Require (-not (Test-OwnVisible (Get-RangePart $d 'chkRangeNow'))) 'now shown after Stop'
  Show-Offscreen $d
  (Get-RangePart $d 'btnRangeCopy').PerformClick()
  Require ($d.Tag.Now -eq $false -and $d.Tag.From -eq 0 -and $d.Tag.To -eq $total) "stopped result $($d.Tag.From)-$($d.Tag.To) now=$($d.Tag.Now)"
 }finally{$d.Dispose()}
}
Check 'range dialog fits at every scale' {
 $FontUI=New-Object Drawing.Font('Segoe UI',9)
 $savedScale=$script:UiScale
 $st=[datetime]'2026-12-11 23:58:00'
 try{
  foreach($rec in @($true,$false)){
   foreach($k in @(1.0,1.25,1.5,2.0)){
    $script:UiScale=$k
    $d=New-AudioRangeDialog -StartLocal $st -TotalSamples ([long]16000*36000) -Recording $rec -Lines @(New-RangeLines $st @(16000,(16000*30)))
    try{
     $d.Scale([Drawing.SizeF]::new($k,$k))
     $cs=$d.ClientSize
     Require ([Math]::Abs($cs.Width-[int](640*$k)) -le 2 -and [Math]::Abs($cs.Height-[int](300*$k)) -le 2) "k=$k client $cs"
     Require ($d.MinimumSize -eq $d.Size) "k=$k minimum $($d.MinimumSize) is not the starting size $($d.Size)"
     $ctls=@($d.Controls|Where-Object{Test-OwnVisible $_})
     Require ((Test-OwnVisible (Get-RangePart $d 'chkRangeNow')) -eq $rec) "k=$k recording=$rec now visibility"
     foreach($n in @('rangeBar','txtRangeFrom','txtRangeTo','lblRangeDur','lblRangeFirst','lblRangeLast','lblRangeError','btnRangeAll','btnRangeCopy')){Require (@($ctls|Where-Object Name -eq $n).Count -eq 1) "k=$k $n not shown"}
     Require ((Get-RangePart $d 'btnRangeAll').Text -ceq 'Whole Meeting' -and (Get-RangePart $d 'btnRangeCopy').Text -ceq 'Copy') 'button texts'
     Require (@($ctls|Where-Object{$_ -is [Windows.Forms.Button] -and $_.Text -ceq 'Cancel'}).Count -eq 1) 'Cancel button'
     foreach($c in $ctls){Require ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $cs.Width -and $c.Bottom -le $cs.Height) ("k=$k outside the dialog: "+$c.Name+' '+$c.Bounds+' in '+$cs)}
     for($i=0;$i -lt $ctls.Count;$i++){for($j=$i+1;$j -lt $ctls.Count;$j++){Require (-not $ctls[$i].Bounds.IntersectsWith($ctls[$j].Bounds)) ("k=$k overlap: "+$ctls[$i].Name+' '+$ctls[$i].Text+' / '+$ctls[$j].Name+' '+$ctls[$j].Text)}}
     foreach($b in @($ctls|Where-Object{$_ -is [Windows.Forms.Button]})){$w=[Windows.Forms.TextRenderer]::MeasureText($b.Text,$b.Font).Width;Require ($w+16 -le $b.Width) ("k=$k button text '"+$b.Text+"' needs $w px in "+$b.Width)}
     foreach($c in @($ctls|Where-Object{$_ -is [Windows.Forms.CheckBox]})){$w=[Windows.Forms.TextRenderer]::MeasureText($c.Text,$c.Font).Width;Require ($w+24 -le $c.Width) ("k=$k check box text '"+$c.Text+"' needs $w px in "+$c.Width)}
     foreach($c in @($ctls|Where-Object{$_ -is [Windows.Forms.TextBox]})){$w=[Windows.Forms.TextRenderer]::MeasureText('00:00:00',$c.Font).Width;Require ($w+8 -le $c.Width) ("k=$k time field needs $w px in "+$c.Width)}
     $err=Get-RangePart $d 'lblRangeError'
     foreach($text in @($script:rangeOrder,$script:rangeOutside,'Type the time as HH:mm:ss.')){$err.Text=$text
      $sz=[Windows.Forms.TextRenderer]::MeasureText($text,$err.Font,[Drawing.Size]::new($err.Width,0),[Windows.Forms.TextFormatFlags]::WordBreak)
      Require ($sz.Width -le $err.Width -and $sz.Height -le $err.Height) "k=$k error text needs $sz in $($err.Size)"}
     (Get-RangePart $d 'lblRangeDur').Text='00:00:00';(Get-RangePart $d 'lblRangeDur').Text='10:00:00'
     foreach($l in @($ctls|Where-Object{$_ -is [Windows.Forms.Label] -and $_.Name -ne 'lblRangeError'})){$sz=[Windows.Forms.TextRenderer]::MeasureText($l.Text,$l.Font);Require ($sz.Width -le $l.Width -and $sz.Height -le $l.Height) ("k=$k label '"+$l.Text+"' needs $sz in "+$l.Size)}
    }finally{$d.Dispose()}
   }
  }
 }finally{$script:UiScale=$savedScale}
}
Check 'Choose a time range opens the range dialog and copies the chosen range' {
 $savedNew=${function:New-AudioRangeDialog};$savedStart=${function:Start-CopyAudio};$savedSettings=$script:Settings;$savedMenu=$script:mnuCopyAudio
 $script:rangeCalls=New-Object Collections.ArrayList;$script:copyCalls=New-Object Collections.ArrayList
 $script:rangeAnswer=$null
 $dir=Join-Path $fixture 'range-pick';[void][IO.Directory]::CreateDirectory($dir)
 try{
  $script:Settings=@{CopyMinutes=15;CopyAudioMinutes=5}
  $s=New-CopyStore 'range-pick-store';$script:liveSessionDir=$dir
  Set-CoreField '_totalSamples' ([long]16000*120);Set-CoreField '_recRunning' $true
  Set-Item function:script:New-AudioRangeDialog {
   param([datetime]$StartLocal,[long]$TotalSamples,[bool]$Recording,[object[]]$Lines)
   [void]$script:rangeCalls.Add(@{StartLocal=$StartLocal;Total=$TotalSamples;Recording=$Recording;Lines=@($Lines).Count})
   $o=[pscustomobject]@{Tag=$null}
   $o|Add-Member ScriptMethod ShowDialog {param($owner)Set-CoreField '_totalSamples' ([long]16000*125);$this.Tag=$script:rangeAnswer;if($null -ne $this.Tag){'OK'}else{'Cancel'}}
   $o|Add-Member ScriptMethod Dispose {}
   $o
  }
  Set-Item function:script:Start-CopyAudio {param([long]$From,[long]$To,[string]$Kind='full',[int]$Minutes=0)[void]$script:copyCalls.Add("$Kind $From $To");''}
  $script:mnuCopyAudio=New-CopyAudioMenu;Initialize-CopyAudioMenu $mnuCopyAudio
  $pick=@($mnuCopyAudio.Items|Where-Object{[int]$_.Tag -eq -1})[0]
  $script:rangeAnswer=@{From=[long]16000*10;To=[long]16000*20;Now=$true};$pick.PerformClick()
  Require ($script:rangeCalls.Count -eq 1) "dialogs opened $($script:rangeCalls.Count)"
  $c=$script:rangeCalls[0]
  Require ($c.StartLocal -eq [datetime]'2026-12-11 14:21:00' -and $c.Total -eq 16000*120 -and $c.Recording -and $c.Lines -eq $s.Lines().Count) "dialog args $($c.StartLocal) $($c.Total) $($c.Recording) $($c.Lines)"
  Require (($script:copyCalls -join '|') -eq "range 160000 $(16000*125)") "now copy: $($script:copyCalls -join '|')"
  $script:copyCalls.Clear();$script:rangeAnswer=@{From=[long]16000*10;To=[long]16000*20;Now=$false};$pick.PerformClick()
  Require (($script:copyCalls -join '|') -eq 'range 160000 320000') "fixed copy: $($script:copyCalls -join '|')"
  $script:copyCalls.Clear();$script:rangeAnswer=$null;$pick.PerformClick()
  Require ($script:copyCalls.Count -eq 0) 'Cancel copied'
  Require ($script:Settings.CopyAudioMinutes -eq 5) 'the range dialog changed the remembered quick choice'
  $script:liveSessionDir='';$script:rangeCalls.Clear();$pick.PerformClick()
  Require ($script:rangeCalls.Count -eq 0) 'the dialog opened with no session'
 }finally{
  Set-Item function:script:New-AudioRangeDialog $savedNew;Set-Item function:script:Start-CopyAudio $savedStart
  Set-CoreField '_recRunning' $false;Set-CoreField '_totalSamples' ([long]0)
  if($script:mnuCopyAudio -ne $savedMenu){$script:mnuCopyAudio.Dispose()};$script:mnuCopyAudio=$savedMenu;$script:Settings=$savedSettings;$script:liveSessionDir=''
 }
}
Check 'hotkey presses during a busy period copy at once and are never queued' {
 $script:hotkeyLog=New-Object Collections.ArrayList
 $savedSettings=$script:Settings;$script:Settings=@{CopyMinutes=5}
 function script:Invoke-CopyForAi([int]$Minutes){[void]$script:hotkeyLog.Add("copy$Minutes")}
 $hw=[pscustomobject]@{Presses=0};$hw|Add-Member ScriptMethod TakePresses {$n=$this.Presses;$this.Presses=0;return $n}
 $savedHw=$script:hotkeyWindow;$script:hotkeyWindow=$hw
 try{
  $script:uiBusy=$true;$hw.Presses=1
  Invoke-HotkeyTick
  Require (($script:hotkeyLog -join ',') -eq 'copy5') "press during the drain/final pass: [$($script:hotkeyLog -join ',')]"
  Require ($hw.Presses -eq 0) 'press left queued'
  $script:uiBusy=$false;Invoke-HotkeyTick
  Require ($script:hotkeyLog.Count -eq 1) 'a press was replayed after the busy period'
  Require ($source -match '\$hotkeyTimer\.Add_Tick\(\{\s*try \{ Invoke-HotkeyTick \} catch \{ \}\s*\}\)') 'hotkey timer does not call Invoke-HotkeyTick'
 }finally{$script:uiBusy=$false;$script:hotkeyWindow=$savedHw;$script:Settings=$savedSettings;Remove-Item function:script:Invoke-CopyForAi -ErrorAction SilentlyContinue}
}
Check 'Clear-FinishedChildren keeps the runner the snapshot job still owns' {
 $snap=New-StubRunner $true;$other=New-StubRunner $true;$alive=New-StubRunner $false
 $script:childProcs=New-Object Collections.ArrayList
 foreach($r in @($snap,$other,$alive)){[void]$script:childProcs.Add($r)}
 $script:snapJob=@{Runner=$snap}
 try{
  Clear-FinishedChildren
  Require (-not $snap.Disposed) 'the snapshot runner was disposed before Receive-SnapFallback read it'
  Require ($other.Disposed -and -not $alive.Disposed) 'finished runner not disposed, or a running one was'
  $left=@($script:childProcs)
  Require ($left.Count -eq 2 -and [object]::ReferenceEquals($left[0],$snap) -and [object]::ReferenceEquals($left[1],$alive)) "childProcs count $($left.Count)"
 }finally{$script:snapJob=$null}
}
# ---- Live v2 Task 7: lag pill, delay warning banner, switch to Small now ----
function Reset-Banner{$script:lagWarning=$null;$script:lagClock=$null;Hide-Banner}
function Read-SharedLines([string]$file){
 $fs=New-Object IO.FileStream($file,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]'ReadWrite,Delete')
 try{$all=(New-Object IO.StreamReader($fs)).ReadToEnd()}finally{$fs.Dispose()}
 return ,@($all -split "`r?`n")
}
$bannerHeavy='The model is too heavy for this PC.'
Check 'lag pill text' {
 $a=Get-LagPillText local 1.84;Require ($a -ceq ('Live '+$dot+' 1.8 s')) "local [$a]"
 # Ruling 19: the Cloud caption has no engine word (the pill tooltip names the engine).
 $b=Get-LagPillText cloud 0.9 -CostUsd 0.034;Require ($b -ceq ('0.9 s '+$dot+' ~$0.03')) "cloud [$b]"
 $c=Get-LagPillText cloud 0.9;Require ($c -ceq '0.9 s') "cloud without cost [$c]"
 Require ((Get-LagPillTip local) -ceq 'Live Transcript Lag') "local tip [$(Get-LagPillTip local)]"
 Require ((Get-LagPillTip cloud) -ceq 'Cloud (Soniox): Transcript Lag and Running Cost Estimate') "cloud tip [$(Get-LagPillTip cloud)]"
 $saved=[Threading.Thread]::CurrentThread.CurrentCulture
 try{
  [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::GetCultureInfo('de-DE')
  $d=Get-LagPillText cloud 12.25 -CostUsd 1.5;Require ($d -ceq ('12.3 s '+$dot+' ~$1.50') -or $d -ceq ('12.2 s '+$dot+' ~$1.50')) "not invariant [$d]"
 }finally{[Threading.Thread]::CurrentThread.CurrentCulture=$saved}
}
Check 'banner text picks the right fix' {
 $live='Live is falling behind (20 s). '
 $r=Get-LagBannerText 20.4 3 $true $false
 Require ($r.Text -ceq $live+$bannerHeavy) "heavy+small text [$($r.Text)]"
 Require ($r.Action -eq 'small' -and $r.ButtonText -ceq 'Switch to Small Now') "heavy+small action [$($r.Action)] [$($r.ButtonText)]"
 $r=Get-LagBannerText 20 3 $false $true
 Require ($r.Text -ceq $live+$bannerHeavy+' Download Small in Models after the recording.') "heavy, no small text [$($r.Text)]"
 Require ($r.Action -eq '' -and $r.ButtonText -eq '') "heavy, no small action [$($r.Action)] [$($r.ButtonText)]"
 $r=Get-LagBannerText 19.6 2 $true $true
 Require ($r.Text -ceq $live+'You can use Cloud (paid) for the next recording.') "small+key text [$($r.Text)]"
 Require ($r.Action -eq 'settings' -and $r.ButtonText -ceq 'Open Settings') "small+key action [$($r.Action)] [$($r.ButtonText)]"
 $r=Get-LagBannerText 20 2 $true $false
 Require ($r.Text -ceq $live+'Close other heavy apps, or lower Live Threads.') "otherwise text [$($r.Text)]"
 Require ($r.Action -eq '' -and $r.ButtonText -eq '') "otherwise action [$($r.Action)]"
 $r=Get-LagBannerText 20 3 $true $true -Engine cloud
 Require ($r.Text -ceq 'Cloud is falling behind (20 s). The connection to Soniox is slow; the app switches to Local if it drops.') "cloud text [$($r.Text)]"
 Require ($r.Action -eq '' -and $r.ButtonText -eq '') "cloud offered [$($r.Action)] [$($r.ButtonText)]"
 $r=Get-LagBannerText 20 2 $true $true -Engine local
 Require ($r.Action -eq 'settings') 'explicit local engine'
}
Check 'small switch is never offered when ggml-small.bin is missing' {
 $srv=New-Object FakeWhisperServer
 try{
  Use-FakePort $srv.Port
  $script:ModelCatalog=@($catMedium)
  $null=Start-LiveEngine -Model $catMedium -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($script:liveEngine -eq 'server' -and $script:liveEngineState -eq 'ready') "engine [$($script:liveEngine)] state [$($script:liveEngineState)]"
  $r=Get-LagBannerText 20 3 $false $false
  Require ($r.Action -eq '') "action [$($r.Action)]"
  $n=$script:startCalls.Count
  $ok=Switch-LiveModelNow
  Require ($ok -is [bool] -and -not $ok) "returned [$ok]"
  Require ($script:startCalls.Count -eq $n) "start calls $n -> $($script:startCalls.Count)"
  Require ($script:liveModel.File -eq 'ggml-medium.bin' -and $script:liveEngineState -eq 'ready') 'state changed'
  # The live banner itself shows no switch button.
  Reset-Banner
  for($ms=0;$ms -le 20000;$ms+=100){Step-LagWarning -Lag 20 -NowMs $ms}
  Require ($pnlBanner.Visible) 'banner not shown'
  Require ($script:bannerAction -eq '' -and $btnBannerAction.Text -eq '' -and -not $btnBannerAction.Visible) "switch offered: [$($script:bannerAction)] [$($btnBannerAction.Text)]"
  Require ($lblBanner.Text.EndsWith('Download Small in Models after the recording.')) "text [$($lblBanner.Text)]"
  Invoke-BannerAction
  Require ($script:startCalls.Count -eq $n) 'the action button restarted the server'
 }finally{$srv.Dispose();Reset-Banner}
}
Check 'switch to small restarts the server without using the automatic restart' {
 $srv=New-Object FakeWhisperServer;$srv2=New-Object FakeWhisperServer
 New-ModelCombos;$cmbLiveModel=$script:t3Live;$cmbFinalModel=$script:t3Final;$cmbModel=$script:t3File
 $script:ModelCatalog=@($catTiny,$catSmall,$catMedium)
 $savedSettings=$script:Settings;$script:Settings=@{LiveModel='ggml-medium.bin';FinalModel='';FileModel='';LiveThreads=0}
 try{
  Update-ModelCombos
  Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-medium.bin') 'setup: Medium not selected'
  Use-FakePort $srv.Port
  $null=Start-LiveEngine -Model $catMedium -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($script:liveEngineState -eq 'ready') 'not ready on Medium'
  $t=$script:liveTranscriber
  Use-FakePort $srv2.Port
  $ok=Switch-LiveModelNow
  Require ($ok -is [bool] -and $ok) "returned [$ok]"
  Require ($script:startCalls.Count -eq 2) "start calls $($script:startCalls.Count)"
  Require ($script:startCalls[1] -match 'ggml-small\.bin') "last start [$($script:startCalls[1])]"
  Require ($script:startCalls[1] -match ('--port '+$srv2.Port+' ')) 'not started on the new port'
  Require ($script:runners[0].Killed) 'the Medium server was not killed'
  Require ($script:liveServerRestarts -eq 0) "restarts $($script:liveServerRestarts)"
  Require ([object]::ReferenceEquals($t,$script:liveTranscriber)) 'the transcriber was replaced'
  Require ($script:liveStore.Info.Model -eq 'small') "store model [$($script:liveStore.Info.Model)]"
  Require ($pillLive.Caption -eq 'Loading') "pill [$($pillLive.Caption)]"
  Require ((Get-SelectedModel $cmbLiveModel).File -eq 'ggml-small.bin') ('combo '+(Get-SelectedModel $cmbLiveModel).File)
  Step-LiveEngine
  Require ($script:liveEngineState -eq 'ready' -and $pillLive.Caption -eq 'Recording') "after load: state [$($script:liveEngineState)] pill [$($pillLive.Caption)]"
  # The one automatic restart after a server death is still unused.
  $srv2.Dead=$true;$script:runners[1].HasExited=$true
  Step-LiveEngine
  Require ($script:liveServerRestarts -eq 1 -and $script:liveEngine -eq 'server') "restarts $($script:liveServerRestarts) engine [$($script:liveEngine)]"
  Require ($script:startCalls.Count -eq 3 -and $script:startCalls[2] -match 'ggml-small\.bin') 'the automatic restart did not reload Small'
 }finally{$srv.Dispose();$srv2.Dispose();$script:Settings=$savedSettings}
}
Check 'switch to small loses no audio' {
 $flags=[Reflection.BindingFlags]'Static,NonPublic';$ca=[AudioEngine.CoreAudio]
 $tail=$ca.GetField('_tail',$flags).GetValue($null)
 for($i=8000;$i -lt 40000;$i++){$tail[$i]=[int16](9830*[Math]::Sin(2*[Math]::PI*440*$i/16000.0))}
 $ca.GetField('_totalSamples',$flags).SetValue($null,[long]56000)
 $srv=New-Object FakeWhisperServer;$srv2=New-Object FakeWhisperServer
 New-ModelCombos;$cmbLiveModel=$script:t3Live;$cmbFinalModel=$script:t3Final;$cmbModel=$script:t3File
 $script:ModelCatalog=@($catSmall,$catMedium)
 $savedSettings=$script:Settings;$script:Settings=@{LiveModel='ggml-medium.bin';FinalModel='';FileModel='';LiveThreads=0}
 try{
  Update-ModelCombos
  $srv.InferenceBody='{"text":" kumusta po","language":"tagalog"}';$srv.DelayMs=5000
  $srv2.InferenceBody='{"text":" kumusta po","language":"tagalog"}'
  Use-FakePort $srv.Port
  $null=Start-LiveEngine -Model $catMedium -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($script:liveEngineState -eq 'ready') 'not ready'
  $sw=[Diagnostics.Stopwatch]::StartNew();while(-not $srv.LastPath -and $sw.ElapsedMilliseconds -lt 8000){Start-Sleep -Milliseconds 20}
  Require ($srv.LastPath) 'no request reached the Medium server'
  Use-FakePort $srv2.Port
  Require (Switch-LiveModelNow) 'switch refused'
  # The killed Medium server drops the request it was working on.
  $srv.Dead=$true;$srv.Dispose()
  Step-LiveEngine
  Require ($script:liveEngineState -eq 'ready') "state after the switch [$($script:liveEngineState)]"
  $sw.Restart();while($script:liveStore.Lines().Length -lt 1 -and $sw.ElapsedMilliseconds -lt 10000){Start-Sleep -Milliseconds 50}
  Start-Sleep -Milliseconds 1500   # a duplicate would land by now
  $lines=$script:liveStore.Lines()
  $texts=@($lines|ForEach-Object{$_.Text})
  Require (($texts -join '|') -ceq 'kumusta po') ('lines: '+($texts -join '|'))
  Require (-not ($texts -contains '[could not transcribe this part]')) 'the in-flight utterance was marked failed'
  Require ($lines[0].StartSample -le 8000) "line starts at sample $($lines[0].StartSample)"
  Require ($srv2.LastPath) 'the Small server never got the utterance'
  Require ($script:liveServerRestarts -eq 0 -and $script:liveEngine -eq 'server') "restarts $($script:liveServerRestarts) engine [$($script:liveEngine)]"
 }finally{$srv.Dispose();$srv2.Dispose();$script:Settings=$savedSettings;$ca.GetField('_totalSamples',$flags).SetValue($null,[long]0);[Array]::Clear($tail,0,$tail.Length)}
}
Check 'switch to small works while the model is still loading' {
 $srv=New-Object FakeWhisperServer;$srv2=New-Object FakeWhisperServer
 $script:ModelCatalog=@($catSmall,$catMedium)
 try{
  $srv.HealthStatus=503   # Medium never finishes loading
  Use-FakePort $srv.Port
  $dir=New-SessionDir
  $null=Start-LiveEngine -Model $catMedium -Language 'auto' -Vocabulary '' -SessionDir $dir
  Require ($script:liveEngineState -eq 'loading' -and $null -eq $script:liveTranscriber) "state [$($script:liveEngineState)]"
  Reset-Banner
  for($ms=0;$ms -le 20000;$ms+=100){Step-LagWarning -Lag 16 -NowMs $ms}
  Require ($pnlBanner.Visible -and $script:bannerAction -eq 'small' -and $btnBannerAction.Visible) "switch not offered: [$($script:bannerAction)] [$($btnBannerAction.Text)]"
  Use-FakePort $srv2.Port
  Invoke-BannerAction
  Require (-not $pnlBanner.Visible -and $script:bannerMode -eq '') "the banner stayed up: mode [$($script:bannerMode)]"
  Require ($script:startCalls.Count -eq 2 -and $script:startCalls[1] -match 'ggml-small\.bin') ('start calls: '+($script:startCalls -join ' | '))
  Require ($script:startCalls[1] -match ('--port '+$srv2.Port+' ')) 'not started on the new port'
  Require ($script:runners[0].Killed) 'the loading Medium server was not killed'
  Require ($script:liveServerRestarts -eq 0) "restarts $($script:liveServerRestarts)"
  Require ($script:liveModel.File -eq 'ggml-small.bin' -and $script:liveStore.Info.Model -eq 'small') "model [$($script:liveModel.File)] store [$($script:liveStore.Info.Model)]"
  Require ($script:liveEngineState -eq 'loading' -and $pillLive.Caption -eq 'Loading') "state [$($script:liveEngineState)] pill [$($pillLive.Caption)]"
  Step-LiveEngine
  Require ($script:liveEngineState -eq 'ready' -and $null -ne $script:liveTranscriber) "Small did not become ready: [$($script:liveEngineState)]"
  # The notes made before the transcriber existed still reach live-metrics.csv.
  $null=Stop-LiveEngine -DrainMs 2000
  $csv=Read-SharedLines (Join-Path $dir 'live-metrics.csv')
  Require (@($csv|Where-Object{$_.EndsWith(',warning shown; lag 16 s')}).Count -eq 1) ('shown notes: '+($csv -join ' | '))
  Require (@($csv|Where-Object{$_.EndsWith(',switched to small')}).Count -eq 1) ('switch notes: '+($csv -join ' | '))
 }finally{$srv.Dispose();$srv2.Dispose();Reset-Banner}
}
Check 'switch to small works during the automatic restart' {
 $srv=New-Object FakeWhisperServer;$srv2=New-Object FakeWhisperServer;$srv3=New-Object FakeWhisperServer
 $script:ModelCatalog=@($catSmall,$catMedium)
 try{
  Use-FakePort $srv.Port
  $null=Start-LiveEngine -Model $catMedium -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($script:liveEngineState -eq 'ready') 'not ready on Medium'
  $t=$script:liveTranscriber
  # Medium dies; the automatic restart is still loading it.
  $srv2.HealthStatus=503;Use-FakePort $srv2.Port
  $script:runners[0].HasExited=$true
  Step-LiveEngine
  Require ($script:liveServerRestarts -eq 1 -and $script:liveEngineState -eq 'loading') "restarts $($script:liveServerRestarts) state [$($script:liveEngineState)]"
  Reset-Banner
  for($ms=0;$ms -le 20000;$ms+=100){Step-LagWarning -Lag 16 -NowMs $ms}
  Require ($script:bannerAction -eq 'small' -and $btnBannerAction.Visible) 'switch not offered'
  Use-FakePort $srv3.Port
  Invoke-BannerAction
  Require (-not $pnlBanner.Visible) 'the banner stayed up'
  Require ($script:startCalls.Count -eq 3 -and $script:startCalls[2] -match 'ggml-small\.bin') ('start calls: '+($script:startCalls -join ' | '))
  Require ($script:runners[1].Killed) 'the restarting Medium server was not killed'
  Require ($script:liveServerRestarts -eq 1) "restarts $($script:liveServerRestarts)"
  Step-LiveEngine
  Require ($script:liveEngineState -eq 'ready' -and $script:liveEngine -eq 'server') "state [$($script:liveEngineState)] engine [$($script:liveEngine)]"
  Require ([object]::ReferenceEquals($t,$script:liveTranscriber)) 'the transcriber was replaced'
 }finally{$srv.Dispose();$srv2.Dispose();$srv3.Dispose();Reset-Banner}
}
Check 'a refused switch leaves no dead button' {
 $srv=New-Object FakeWhisperServer
 $script:ModelCatalog=@($catSmall,$catMedium)
 try{
  Use-FakePort $srv.Port
  $null=Start-LiveEngine -Model $catMedium -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($script:liveEngineState -eq 'ready') 'not ready on Medium'
  Reset-Banner
  for($ms=0;$ms -le 20000;$ms+=100){Step-LagWarning -Lag 16 -NowMs $ms}
  Require ($script:bannerAction -eq 'small' -and $btnBannerAction.Visible) 'switch not offered'
  $text=$lblBanner.Text
  Switch-LiveFallback ''   # the server engine is gone; Small cannot be loaded now
  $n=$script:startCalls.Count
  Invoke-BannerAction
  Require ($script:startCalls.Count -eq $n) 'a server was started after the fallback'
  Require ($pnlBanner.Visible -and $script:bannerMode -eq 'lag' -and $lblBanner.Text -ceq $text) "banner [$($script:bannerMode)] [$($lblBanner.Text)]"
  Require ($script:bannerAction -eq '' -and $btnBannerAction.Text -eq '' -and -not $btnBannerAction.Visible) "dead button left: [$($script:bannerAction)] [$($btnBannerAction.Text)]"
 }finally{$srv.Dispose();Reset-Banner}
}
Check 'banner shows after 20 s and logs a note' {
 $srv=New-Object FakeWhisperServer
 try{
  Use-FakePort $srv.Port
  $script:ModelCatalog=@($catSmall,$catMedium)
  $null=Start-LiveEngine -Model $catMedium -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($script:liveEngineState -eq 'ready' -and $null -ne $script:liveTranscriber) 'no real transcriber'
  $dir=$script:liveSessionDir
  Reset-Banner
  for($ms=0;$ms -le 19900;$ms+=100){Step-LagWarning -Lag 16 -NowMs $ms}
  Require (-not $pnlBanner.Visible) 'shown before 20 s'
  Step-LagWarning -Lag 16 -NowMs 20000
  Require ($pnlBanner.Visible) 'not shown at 20 s'
  Require ($script:bannerMode -eq 'lag') "mode [$($script:bannerMode)]"
  Require ($lblBanner.Text -ceq ('Live is falling behind (16 s). '+$bannerHeavy)) "text [$($lblBanner.Text)]"
  Require ($btnBannerAction.Text -ceq 'Switch to Small Now' -and $btnBannerAction.Visible) "action [$($btnBannerAction.Text)]"
  Require (-not $btnBannerAlt.Visible) 'the offer button shows on a lag banner'
  # Below 5 s for 10 s hides it.
  for($ms=20100;$ms -le 30000;$ms+=100){Step-LagWarning -Lag 4 -NowMs $ms}
  Require ($pnlBanner.Visible) 'hidden before 10 s below 5'
  Step-LagWarning -Lag 4 -NowMs 30100
  Require (-not $pnlBanner.Visible -and $script:bannerMode -eq '') 'not hidden after 10 s below 5'
  # Shown again, then x: hidden at once and kept hidden.
  for($ms=30200;$ms -le 50200;$ms+=100){Step-LagWarning -Lag 16 -NowMs $ms}
  Require ($pnlBanner.Visible) 'not shown again'
  Close-Banner -Lag 16 -NowMs 50300
  Require (-not $pnlBanner.Visible) 'x did not hide the banner'
  for($ms=50400;$ms -le 80000;$ms+=100){Step-LagWarning -Lag 16 -NowMs $ms}
  Require (-not $pnlBanner.Visible) 'shown again within 5 minutes of x'
  # An offer banner is never overwritten by the lag warning; x on it is not a dismissal.
  Show-Banner -Mode offer -Text 'offer' -Action 'final' -ButtonText 'Yes' -AltText 'No'
  Require ($btnBannerAlt.Visible -and $btnBannerAlt.Text -ceq 'No' -and $btnBannerAction.Text -ceq 'Yes') 'offer buttons'
  Step-LagWarning -Lag 40 -NowMs 80100
  Require ($lblBanner.Text -ceq 'offer' -and $script:bannerMode -eq 'offer') "offer overwritten [$($lblBanner.Text)]"
  Close-Banner
  Require (-not $pnlBanner.Visible) 'x did not close the offer'
  $null=Stop-LiveEngine -DrainMs 2000
  $csv=Read-SharedLines (Join-Path $dir 'live-metrics.csv')
  Require (@($csv|Where-Object{$_.EndsWith(',warning shown; lag 16 s')}).Count -eq 2) ('shown notes: '+($csv -join ' | '))
  Require (@($csv|Where-Object{$_.EndsWith(',warning hidden')}).Count -eq 1) ('hidden notes: '+($csv -join ' | '))
  Require (@($csv|Where-Object{$_.EndsWith(',warning dismissed')}).Count -eq 1) ('dismissed notes: '+($csv -join ' | '))
 }finally{$srv.Dispose();Reset-Banner}
}
Check 'a note never hides the delay warning' {
 try{
  Reset-Banner
  for($ms=0;$ms -le 20000;$ms+=100){Step-LagWarning -Lag 16 -NowMs $ms}
  Require ($pnlBanner.Visible -and $script:bannerMode -eq 'lag') "the warning did not show: mode [$($script:bannerMode)]"
  $warn=$lblBanner.Text
  Require ($warn) 'the warning has no text'
  $note='Writing Audio 40%'
  Show-Toast $note
  Require ($lblToast.Text -ceq $note -and $lblToast.Visible) "note [$($lblToast.Text)] visible [$($lblToast.Visible)]"
  Require ($lblBanner.Text -ceq $warn -and $pnlBanner.Visible) "the note changed the warning [$($lblBanner.Text)]"
  Require ($script:toastTimer.Interval -eq 2500 -and $script:toastTimer.Enabled) 'the 2.5 s timer is not running'
  Hide-Toast   # the 2.5 s tick
  Require (-not $lblToast.Visible) 'the note did not hide'
  Require ($pnlBanner.Visible -and $lblBanner.Text -ceq $warn) "hiding the note touched the warning [$($lblBanner.Text)] visible [$($pnlBanner.Visible)]"
  Require (-not $script:toastTimer.Enabled) 'the timer still runs after the note hid'
  # The timer's tick is Hide-Toast, and neither function touches the warning row.
  Require ($source -match '\.Add_Tick\(\{\s*Hide-Toast\s*\}\)') 'the toast timer does not tick Hide-Toast'
  foreach($n in @('Show-Toast','Hide-Toast')){
   $fn=$functions|Where-Object Name -eq $n|Select-Object -First 1
   Require ($fn -and $fn.Body.Extent.Text -notmatch 'Banner') "$n touches the banner"
  }
 }finally{Hide-Toast;Reset-Banner}
}
Check 'lag pill shows only while recording and the feed drives the warning' {
 $srv=New-Object FakeWhisperServer
 try{
  Use-FakePort $srv.Port
  $script:ModelCatalog=@($catSmall)
  $null=Start-LiveEngine -Model $catSmall -Language 'auto' -Vocabulary '' -SessionDir (New-SessionDir)
  $pillLag.Visible=$false
  Reset-LagWarning
  Require ($pillLag.Visible -and $pillLag.Caption -ceq ('Live '+$dot+' 0.0 s') -and $pillLag.Tone -eq 'ok') "after start: [$($pillLag.Caption)] [$($pillLag.Tone)] $($pillLag.Visible)"
  Require ($script:lagClock -is [Diagnostics.Stopwatch] -and $script:lagWarning -is [AudioEngine.LagWarning]) 'no clock or warning'
  $script:recordingSessionActive=$true
  $real=$script:liveTranscriber
  $script:liveTranscriber=[pscustomobject]@{LagSeconds=7.25;DelaySeconds=1.0;LanguageLabel=''}
  Update-LiveFeed -Force
  Require ($pillLag.Caption -ceq ('Live '+$dot+' 7.3 s') -or $pillLag.Caption -ceq ('Live '+$dot+' 7.2 s')) "feed caption [$($pillLag.Caption)]"
  Require ($pillLag.Tone -eq 'busy') "feed tone [$($pillLag.Tone)]"
  Require ($source.Contains('Update-LiveFeed') -and $source -match 'Step-LagWarning -Lag \$lag -NowMs \$script:lagClock\.ElapsedMilliseconds') 'Update-LiveFeed does not step the warning on the lag clock'
  Stop-LagWarning
  Require (-not $pillLag.Visible) 'pill still visible after Stop'
 }finally{$script:recordingSessionActive=$false;if($null -ne $real){$script:liveTranscriber=$real};$srv.Dispose();Reset-Banner}
}
Check 'record and stop wire the lag warning' {
 $start=$source.IndexOf('$btnRecord.Add_Click(');$stop=$source.IndexOf('# ---------------- stop ----------------',$start)
 $startPart=$source.Substring($start,$stop-$start)
 Require ($startPart.IndexOf('Reset-LagWarning') -gt $startPart.IndexOf('StartRecording(')) 'Reset-LagWarning not called after capture starts'
 $sr=$source.IndexOf('[AudioEngine.CoreAudio]::StopRecording()',$stop);$sl=$source.IndexOf('Stop-LagWarning',$stop)
 Require ($sl -gt $sr -and $sl -lt $source.IndexOf('Stop-LiveEngine -DrainMs 10000',$stop)) 'Stop-LagWarning not called right after capture stops'
 Require ($source -notmatch 'function Get-LiveDelayColor') 'Get-LiveDelayColor still exists'
 Require ($source -match '\$btnBannerClose\.Add_Click\(\{\s*try \{ Close-Banner \} catch \{ \}\s*\}\)') 'x is not wired to Close-Banner'
 Require ($source -match '\$btnBannerAction\.Add_Click\(\{\s*try \{ Invoke-BannerAction \} catch \{ \}\s*\}\)') 'the action button is not wired'
}
# ---- Task 12: the PowerShell twin of LiveSession.MasterWavPath and the moved transcript header ----
function New-WavStub([string]$Path){[IO.File]::WriteAllBytes($Path,(New-Object byte[] 64))}
function New-SessionFixture([string]$Dir,[string]$MasterWav){
 [void][IO.Directory]::CreateDirectory($Dir)
 [IO.File]::WriteAllText((Join-Path $Dir 'status.json'),(@{sessionStart='2026-12-11T14:21:00+08:00';finished=$true;masterWav=$MasterWav}|ConvertTo-Json),(New-Object Text.UTF8Encoding($false)))
}
Check 'Get-SessionMasterWav matches the MCP rule' {
 # 1: <folder>\<name> - Live with <folder>\<name>.wav (status names it).
 $r1=Join-Path $fixture 'mw1';$d1=Join-Path $r1 'Meeting X - Live';$w1=Join-Path $r1 'Meeting X.wav'
 New-SessionFixture $d1 $w1;New-WavStub $w1
 Require ((Get-SessionMasterWav $d1) -eq $w1) "moved session: $(Get-SessionMasterWav $d1)"
 Require ((Get-SessionMasterWav ($d1+'\')) -eq $w1) 'a trailing separator changes the answer'
 # Derived from the " - Live" name alone when status.json names nothing usable.
 New-SessionFixture $d1 '';Require ((Get-SessionMasterWav $d1) -eq $w1) "derived - Live: $(Get-SessionMasterWav $d1)"
 # 2: a status masterWav in the parent folder wins over the derived Recording_Y.wav.
 $r2=Join-Path $fixture 'mw2';$d2=Join-Path $r2 'Recording_Y_live';$other=Join-Path $r2 'Other.wav'
 New-SessionFixture $d2 $other;New-WavStub (Join-Path $r2 'Recording_Y.wav');New-WavStub $other
 Require ((Get-SessionMasterWav $d2) -eq $other) "status wins: $(Get-SessionMasterWav $d2)"
 # 3: (McpTests 200-218) a missing status masterWav, or one in another folder, is ignored.
 $r3=Join-Path $fixture 'mw3';$d3=Join-Path $r3 'Recording_Z_live';$derived=Join-Path $r3 'Recording_Z.wav'
 New-SessionFixture $d3 (Join-Path $r3 'moved-elsewhere.wav');New-WavStub $derived
 Require ((Get-SessionMasterWav $d3) -eq $derived) "missing status wav: $(Get-SessionMasterWav $d3)"
 $elsewhere=Join-Path $fixture 'mw3-other\Recording_other.wav';[void][IO.Directory]::CreateDirectory((Split-Path $elsewhere));New-WavStub $elsewhere
 New-SessionFixture $d3 $elsewhere
 Require ((Get-SessionMasterWav $d3) -eq $derived) "status wav in another folder: $(Get-SessionMasterWav $d3)"
 foreach($bad in @(('\\?\'+$other),('\\.\'+$other),(Join-Path $r3 'Recording_Z.mp3'),'Recording_Z.wav')){
  New-SessionFixture $d3 $bad;Require ((Get-SessionMasterWav $d3) -eq $derived) "status wav '$bad' was used"
 }
 [IO.File]::Delete($derived);Require ($null -eq (Get-SessionMasterWav $d3)) 'no wav at all is not $null'
 Require ($null -eq (Get-SessionMasterWav (Join-Path $r2 'Not a session'))) 'a folder without a known suffix gave a wav'
}
Check 'transcript header follows the moved wav' {
 $p=Join-Path $fixture 'Meeting H - Transcript.txt'
 $oldWav='C:\rec\Recording_20261211_142100.wav';$newWav='D:\Pulong\Se'+[char]0xF1+'or '+[char]0x2014+' Meeting H.wav'
 $bom=New-Object Text.UTF8Encoding($true)
 $lines=@(('='*78),'LIVE SESSION TRANSCRIPT',('='*78),"Master audio  : $oldWav",'Recorded      : December 11, 2026  2:21 PM',('='*78),'',('[00:00:01] sabi ni Se'+[char]0xF1+'or: Master audio  : '+$oldWav),'[END OF TRANSCRIPT]')
 [IO.File]::WriteAllLines($p,$lines,$bom)
 Require (Update-TranscriptHeaderPaths -Path $p -OldWav $oldWav -NewWav $newWav) 'returned false'
 $want=Join-Path $fixture 'want.txt';$lines[3]="Master audio  : $newWav";[IO.File]::WriteAllLines($want,$lines,$bom)
 $got=[IO.File]::ReadAllBytes($p)
 Require ($got[0] -eq 0xEF -and $got[1] -eq 0xBB -and $got[2] -eq 0xBF) 'BOM lost'
 Require ([Convert]::ToBase64String($got) -eq [Convert]::ToBase64String([IO.File]::ReadAllBytes($want))) 'more than the header line changed'
 Require (-not (Update-TranscriptHeaderPaths -Path $p -OldWav $oldWav -NewWav $newWav)) 'second call returned true'
 Require (@(Get-ChildItem -LiteralPath $fixture -Filter '*Meeting H - Transcript.txt*.tmp').Count -eq 0) 'temp file left behind'
}

# ---- Task 13: the Finished panel, the save flow and the finished-meetings list (spec 5.5) ----
$tick=[string][char]0x2713;$dash=[string][char]0x2014;$tail=' Nothing was moved; all files are still in the old place.'
# Panel and chip stand-ins. Visible on a real control reads false while its form is hidden, so the
# panel and the chip (whose Visible the code under test sets) are plain objects.
$pnlDone=[pscustomobject]@{Visible=$false}
$btnDoneList=[pscustomobject]@{Text='';Visible=$false}
$mnuDoneList=New-Object Windows.Forms.ContextMenuStrip
$lblDoneTitle=New-Object Windows.Forms.Label;$lblDoneProgress=New-Object Windows.Forms.Label;$lblDoneCost=New-Object Windows.Forms.Label;$lblDoneFiles=New-Object Windows.Forms.Label
$txtDoneName=New-Object Windows.Forms.TextBox;$txtDoneFolder=New-Object Windows.Forms.TextBox;$txtDoneFolder.ReadOnly=$true
$btnDoneBrowse=New-Object Windows.Forms.Button;$btnDoneSave=New-Object Windows.Forms.Button;$btnDoneOpen=New-Object Windows.Forms.Button;$btnDoneNew=New-Object Windows.Forms.Button
$feedTimer=New-Object Windows.Forms.Timer
# The shared form was disposed above (with the feed in it); the Task 13 tests get a live feed of their own.
$doneForm=New-Object Windows.Forms.Form
$txtLiveFeed=New-Object Windows.Forms.RichTextBox;$txtLiveFeed.ReadOnly=$true;$txtLiveFeed.DetectUrls=$false;$doneForm.Controls.Add($txtLiveFeed);$null=$txtLiveFeed.Handle
function Update-AppLayout{}   # shell-range layout; Test-Layout checks the chip
$AppDataDir=Join-Path $fixture 'appdata';[void][IO.Directory]::CreateDirectory($AppDataDir)   # pending-save.json goes here, never to %APPDATA%
$script:pendingPath=Join-Path $AppDataDir 'pending-save.json'
$script:AppLogPath=Join-Path $fixture 'localappdata\AITranscriberStudio\app.log'   # the app log goes here, never to %LOCALAPPDATA%
function Read-AppLog{if([IO.File]::Exists($script:AppLogPath)){[IO.File]::ReadAllText($script:AppLogPath)}else{''}}
function Reset-Done{
 $script:doneEntries=New-Object Collections.ArrayList;$script:doneSeq=0;$script:doneShown=$null;$script:doneMoving=$null
 $script:doneListOn=$false;$script:doneSig='';$script:donePanelOn=$false;$script:doneStepping=$false;$script:doneFieldsLoading=$false;$script:pendingSaveError=''
 $pnlDone.Visible=$false;$btnDoneList.Visible=$false;$btnDoneList.Text='';$mnuDoneList.Items.Clear();$txtDoneName.Text='';$txtDoneFolder.Text=''
 $script:screenJobs.Clear();$script:recordingSessionActive=$false;$script:finalizing=$false
 $script:Settings.SaveFolder=Join-Path $fixture 'save-default';[void][IO.Directory]::CreateDirectory($script:Settings.SaveFolder);$script:Settings.LastSaveFolder=''
 if([IO.File]::Exists($script:pendingPath)){[IO.File]::Delete($script:pendingPath)}
}
function New-SaveFolder{$d=Join-Path $fixture ('save-'+[guid]::NewGuid().ToString('N').Substring(0,8));[void][IO.Directory]::CreateDirectory($d);$d}
function New-StubJob([string]$State='done',[int]$Progress=0,[bool]$Paused=$false){@{Id=0;State=$State;Progress=$Progress;Paused=$Paused;Store=$null;ScreenJob=$null;FinalTranscript=$null;MasterWav='';SessionDir=''}}
# A stopped session on disk: master WAV, a real live store (finished and disposed unless -Open),
# the final transcript with its v1 header, whisper's .json, and the session record.
function New-DoneFixture([string]$Tag,[switch]$Open){
 $d=Join-Path $fixture ('done-'+$Tag+'-'+[guid]::NewGuid().ToString('N').Substring(0,6));[void][IO.Directory]::CreateDirectory($d)
 $m=Join-Path $d ('Recording_'+$Tag+'.wav');[IO.File]::WriteAllBytes($m,[byte[]](1..64))
 $live=Join-Path $d ('Recording_'+$Tag+'_live')
 $info=New-Object AudioEngine.LiveSessionInfo;$info.StartLocal=[datetime]'2026-12-15 10:15:30';$info.Model='Small';$info.LanguageLabel='Taglish';$info.Engine='server';$info.MasterWav=$m;$info.FinalTranscript=''
 $store=New-Object AudioEngine.LiveStore($live,$info,[string]$script:LivePointerPath)
 $txt=Join-Path $d ('Recording_'+$Tag+'_Transcript.txt')
 [IO.File]::WriteAllLines($txt,@(('='*78),'LIVE SESSION TRANSCRIPT',('='*78),"Master audio  : $m",('='*78),'','[00:00:01] kumusta po'),(New-Object Text.UTF8Encoding($true)))
 [IO.File]::WriteAllText((Join-Path $d ('Recording_'+$Tag+'.json')),'{}')
 if(-not $Open){$store.Finish($txt,'');$store.Dispose()}
 $s=New-DoneSession -SessionDir $live -MasterWav $m -StartLocal $info.StartLocal -Duration '00:42:10' -Store $store -LatestSnapshot ''
 return @{Dir=$d;Master=$m;Live=$live;Txt=$txt;Store=$store;Session=$s}
}
function Step-DoneUntil($Entry,[int]$Max=400){for($i=0;$i -lt $Max -and @('saved','error') -notcontains $Entry.State;$i++){Step-DoneSaves;if($Entry.State -eq 'moving'){Start-Sleep -Milliseconds 10}}}
function Read-Pending{Get-Content -LiteralPath $script:pendingPath -Raw -Encoding UTF8|ConvertFrom-Json}
function Read-StatusAt([string]$Dir){Get-Content -LiteralPath (Join-Path $Dir 'status.json') -Raw -Encoding UTF8|ConvertFrom-Json}

Check 'default name and folder' {
 Reset-Done
 $n=Get-DoneDefaultName ([datetime]'2026-12-15 10:15:30')
 Require ($n -ceq 'Meeting 2026-12-15 10-15') "name [$n]"
 $script:Settings.LastSaveFolder=''
 Require ((Get-DoneDefaultFolder) -eq $script:Settings.SaveFolder) 'empty LastSaveFolder did not give SaveFolder'
 $last=New-SaveFolder;$script:Settings.LastSaveFolder=$last
 Require ((Get-DoneDefaultFolder) -eq $last) 'an existing LastSaveFolder was not used'
 $script:Settings.LastSaveFolder=Join-Path $fixture 'gone-save-folder'
 Require ((Get-DoneDefaultFolder) -eq $script:Settings.SaveFolder) 'a missing LastSaveFolder was used'
 # Residual M2 (spec 5.5): the first-time default is what Settings shows now, not the app-start
 # value; for a stopped meeting, the folder it was recorded into.
 $script:Settings.LastSaveFolder=''
 $now=New-SaveFolder;$txtLiveDest=[pscustomobject]@{Text=(' '+$now+' ')}
 Require ((Get-DoneDefaultFolder) -eq $now) "a Save recordings to folder changed in this run was not used [$(Get-DoneDefaultFolder)]"
 $recDir=New-SaveFolder;$recWav=Join-Path $recDir 'Recording_m2.wav';[IO.File]::WriteAllBytes($recWav,[byte[]](1..8))
 $rs=New-DoneSession -SessionDir (Join-Path $recDir 'Recording_m2_live') -MasterWav $recWav -StartLocal ([datetime]'2026-12-15 10:15:30') -Duration '00:00:10'
 Require ((Get-DoneDefaultFolder -Session $rs) -eq $recDir) "the meeting's own folder was not the default [$(Get-DoneDefaultFolder -Session $rs)]"
 $re=New-DoneEntry -Session $rs
 Require ($re.Folder -eq $recDir) "a new entry's folder [$($re.Folder)]"
 $script:doneEntries.Clear();$script:doneSeq=0
 $gone=New-DoneSession -SessionDir '' -MasterWav (Join-Path $fixture 'gone-m2\x.wav') -StartLocal ([datetime]'2026-12-15 10:15:30') -Duration '00:00:10'
 Require ((Get-DoneDefaultFolder -Session $gone) -eq $now) "a session whose folder is gone [$(Get-DoneDefaultFolder -Session $gone)]"
 $txtLiveDest=[pscustomobject]@{Text='  '}
 Require ((Get-DoneDefaultFolder) -eq $script:Settings.SaveFolder) 'an empty Settings box did not fall back to the saved setting'
 Remove-Variable txtLiveDest
 $script:Settings.LastSaveFolder=$last
 Require ((Get-DoneDefaultFolder -Session $rs) -eq $last) 'an existing LastSaveFolder did not win over the meeting folder'
 $s=New-DoneSession -SessionDir (Join-Path $fixture 'x_live') -MasterWav (Join-Path $fixture 'x.wav') -StartLocal ([datetime]'2026-12-15 10:15:30') -Duration '00:42:10'
 $e=New-DoneEntry -Session $s
 Require ($e.Name -ceq 'Meeting 2026-12-15 10-15' -and $e.Folder -eq $last -and $e.State -eq 'idle' -and $null -eq $e.Job) "entry [$($e.Name)] [$($e.Folder)] [$($e.State)]"
 Require ($script:doneEntries.Count -eq 1 -and $script:doneEntries[0] -eq $e) 'the entry was not added to the list'
 Require ((Get-DoneTitleText $e) -ceq ($tick+' Recording Finished '+[char]0xB7+' 42:10')) "title [$(Get-DoneTitleText $e)]"
 $s.Duration='01:02:03';Require ((Get-DoneTitleText $e) -ceq ($tick+' Recording Finished '+[char]0xB7+' 1:02:03')) "title 1h [$(Get-DoneTitleText $e)]"
}

Check 'state texts follow the table' {
 Reset-Done
 $s=New-DoneSession -SessionDir (Join-Path $fixture 'nowhere_live') -MasterWav (Join-Path $fixture 'nowhere.wav') -StartLocal $script:jobStart -Duration '00:01:00'
 $msg='This folder no longer exists: C:\Pulong'+$tail
 $rows=@(
  @{E='idle';J=(New-StubJob 'queued' 0 $true);S='Paused While Recording';P='Paused While Recording'},
  @{E='idle';J=(New-StubJob 'transcribing' 63 $true);S='Paused While Recording';P='Paused While Recording'},
  @{E='idle';J=(New-StubJob 'queued');S='Waiting';P='Waiting for the Final Transcript'},
  @{E='idle';J=(New-StubJob 'converting' 0);S='Working 0%';P='Making the Final Transcript 0%'},
  @{E='idle';J=(New-StubJob 'transcribing' 63);S='Working 63%';P='Making the Final Transcript 63%'},
  @{E='idle';J=(New-StubJob 'formatting' 100);S='Working 100%';P='Making the Final Transcript 100%'},
  @{E='waiting';J=(New-StubJob 'transcribing' 63);S='Working 63%';P='Will Save After the Final Transcript'},
  @{E='idle';J=(New-StubJob 'failed');S='No Final Transcript';P='The final transcript did not finish.'},
  @{E='idle';J=(New-StubJob 'cancelled');S='No Final Transcript';P='The final transcript did not finish.'},
  @{E='idle';J=(New-StubJob 'done');S=($tick+' Ready');P=($tick+' Final Transcript Ready')},
  @{E='idle';J=$null;S='No Final Transcript';P='The final transcript did not finish.'},   # residual I1: no job and no transcript on disk
  @{E='saved';J=(New-StubJob 'done');S=($tick+' Saved');P=($tick+' Saved to C:\Pulong')},
  @{E='moving';J=(New-StubJob 'done');S='Moving';P='Moving the Files'},
  @{E='error';J=(New-StubJob 'done');S='Not Saved';P=$msg}
 )
 $i=0
 foreach($r in $rows){
  $e=New-DoneEntry -Session $s -Job $r.J;$e.State=$r.E;$e.Folder='C:\Pulong';if($r.E -eq 'error'){$e.Message=$msg}
  $st=Get-DoneStateText $e;$pt=Get-DoneProgressText $e
  Require ($st -ceq $r.S) "row ${i}: state text [$st] want [$($r.S)]"
  Require ($pt -ceq $r.P) "row ${i}: progress text [$pt] want [$($r.P)]"
  $i++
 }
}

Check 'the chip counts entries and opens the picked one' {
 Reset-Done
 Update-DoneList
 Require (-not $btnDoneList.Visible) 'chip shown with no entries'
 Require ($mnuDoneList.Items.Count -eq 0) 'menu items with no entries'
 $sA=New-DoneSession -SessionDir (Join-Path $fixture 'a_live') -MasterWav (Join-Path $fixture 'a.wav') -StartLocal $script:jobStart -Duration '00:01:00'
 $sB=New-DoneSession -SessionDir (Join-Path $fixture 'b_live') -MasterWav (Join-Path $fixture 'b.wav') -StartLocal $script:jobStart.AddHours(1) -Duration '00:02:00'
 $a=New-DoneEntry -Session $sA -Job (New-StubJob 'transcribing' 10 $true);$a.Name='A'
 $b=New-DoneEntry -Session $sB -Job (New-StubJob 'done');$b.Name='B'
 Update-DoneList
 Require ($btnDoneList.Visible) 'chip hidden with two entries'
 Require ($btnDoneList.Text -ceq 'Finished Meetings (2)') "chip [$($btnDoneList.Text)]"
 Require ($mnuDoneList.Items.Count -eq 2) "items $($mnuDoneList.Items.Count)"
 Require ($mnuDoneList.Items[0].Text -ceq ('A '+$dash+' Paused While Recording')) "item 0 [$($mnuDoneList.Items[0].Text)]"
 Require ($mnuDoneList.Items[1].Text -ceq ('B '+$dash+' '+$tick+' Ready')) "item 1 [$($mnuDoneList.Items[1].Text)]"
 Require ([int]$mnuDoneList.Items[0].Tag -eq $a.Id -and [int]$mnuDoneList.Items[1].Tag -eq $b.Id) 'item tags are not the entry ids'
 Show-DoneEntry -Entry $a
 Require ($pnlDone.Visible -and $script:doneShown -eq $a -and $txtDoneName.Text -ceq 'A') 'A not shown'
 Require ($lblDoneProgress.Text -ceq 'Paused While Recording') "A progress [$($lblDoneProgress.Text)]"
 $txtDoneName.Text='Team A'
 Invoke-DoneListPick -Id $b.Id
 Require ($script:doneShown -eq $b -and $txtDoneName.Text -ceq 'B') "after picking B [$($txtDoneName.Text)]"
 Require ($lblDoneProgress.Text -ceq ($tick+' Final Transcript Ready')) "B progress [$($lblDoneProgress.Text)]"
 Invoke-DoneListPick -Id $a.Id
 Require ($txtDoneName.Text -ceq 'Team A' -and $a.Name -ceq 'Team A') "typing lost [$($txtDoneName.Text)] [$($a.Name)]"
 Require ($btnDoneNew.Text -ceq 'New Recording') "new button [$($btnDoneNew.Text)]"
 # During a recording: the chip still opens an entry, and Hide hides it without touching the feed.
 try{
  $script:recordingSessionActive=$true
  Hide-DonePanel
  Require (-not $pnlDone.Visible -and -not $script:donePanelOn) 'Hide-DonePanel left the panel shown'
  $txtLiveFeed.Text='[10:00:01] live na linya'
  Invoke-DoneListPick -Id $b.Id
  Require ($pnlDone.Visible -and $script:donePanelOn) 'not shown while recording'
  Require ($btnDoneNew.Text -ceq 'Hide') "new button while recording [$($btnDoneNew.Text)]"
  Invoke-DoneNew
  Require (-not $pnlDone.Visible) 'Hide did not hide the panel'
  Require ($txtLiveFeed.Text -ceq '[10:00:01] live na linya') "Hide touched the feed [$($txtLiveFeed.Text)]"
 }finally{$script:recordingSessionActive=$false;$txtLiveFeed.Clear()}
}

Check 'a meeting whose final pass could not start still gets an entry and can be saved' {
 Reset-Done
 $f=New-DoneFixture 'jobless' -Open
 try{
  # Residual I1/M1: the job-less Stop path finishes and disposes the store (ruling 4: no pre-disposed store).
  [IO.File]::Delete($f.Txt)   # no final pass ran, so there is no final transcript
  $script:liveStore=$f.Store;$script:masterWav=$f.Master;$script:liveSessionDir=$f.Live
  Require (-not $f.Store.IsDisposed) 'fixture store already disposed'
  Complete-JoblessStop -Note '' -Message 'The final transcript could not be started: job broke'
  Require ($f.Store.IsDisposed) 'the job-less path did not dispose the store'
  Require ((Read-StatusAt $f.Live).finished -eq $true) 'the job-less path did not finish the store'
  Require ([IO.File]::Exists($f.Master+'.transcription.log')) 'no diagnostic log'
  Require ([IO.File]::ReadAllText($f.Master+'.transcription.log').Contains('job broke')) 'the diagnostic log does not say why'
  Require ($txtLiveFeed.Text.Contains('[Error] The final transcript could not be started: job broke')) "feed [$($txtLiveFeed.Text)]"
  Require ($pillLive.Caption -eq 'Failed') "pill [$($pillLive.Caption)]"
  $e=New-DoneEntry -Session $f.Session
  Require ($null -eq $e.Job) 'a job-less session has a job'
  # Residual I1: a job-less entry with no final transcript on disk never claims it is ready.
  Require ((Get-DoneStateText $e) -ceq 'No Final Transcript') "state [$(Get-DoneStateText $e)]"
  Require ((Get-DoneProgressCore $e) -ceq 'The final transcript did not finish.') "progress [$(Get-DoneProgressCore $e)]"
  $folder=New-SaveFolder
  Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
  Require ($lblDoneProgress.Text -ceq 'The final transcript did not finish.') "panel [$($lblDoneProgress.Text)]"
  Request-DoneSave $e
  Require ($e.State -eq 'waiting') "state after Save here [$($e.State)]"
  Step-DoneUntil $e
  Require ($e.State -eq 'saved') "state [$($e.State)] [$($e.Message)]"
  foreach($n in @('Team.wav','Team.json','Team.wav.transcription.log','Team - Live\status.json','Team - Live\transcript.md')){
   Require ([IO.File]::Exists((Join-Path $folder $n))) "missing $n"
  }
  Require (-not [IO.File]::Exists($f.Master) -and -not [IO.Directory]::Exists($f.Live)) 'sources left behind'
  Require ((Read-StatusAt (Join-Path $folder 'Team - Live')).masterWav -eq (Join-Path $folder 'Team.wav')) 'status.json masterWav not rewritten'
  Require ($lblDoneProgress.Text -ceq ($tick+' Saved to '+$folder)) "progress [$($lblDoneProgress.Text)]"
 }finally{$script:liveStore=$null;$script:liveSessionDir='';$script:masterWav=Join-Path $fixture 'Recording_test.wav';$f.Store.Dispose()}
}

Check 'a job-less entry is ready only when its final transcript exists' {
 Reset-Done
 $f=New-DoneFixture 'restored'
 try{
  $e=New-DoneEntry -Session $f.Session   # a pending save restored at startup: no job, transcript on disk
  Require ((Get-DoneStateText $e) -ceq ($tick+' Ready')) "with a transcript: state [$(Get-DoneStateText $e)]"
  Require ((Get-DoneProgressCore $e) -ceq ($tick+' Final Transcript Ready')) "with a transcript: progress [$(Get-DoneProgressCore $e)]"
  [IO.File]::Delete($f.Txt)
  Require ((Get-DoneStateText $e) -ceq 'No Final Transcript') "without: state [$(Get-DoneStateText $e)]"
  Require ((Get-DoneProgressCore $e) -ceq 'The final transcript did not finish.') "without: progress [$(Get-DoneProgressCore $e)]"
  $e.State='waiting'
  Require ((Get-DoneProgressCore $e) -ceq 'The final transcript did not finish.') "waiting without: progress [$(Get-DoneProgressCore $e)]"
 }finally{$f.Store.Dispose()}
}

# Residual I1 + M1: the real Record handler's stop part, run with a fake CoreAudio. A close asked
# for during the drain (FormClosing sets cancelRequested and closeAfterCancel) must not cancel the
# meeting: its final pass is queued, the close then runs and counts it. A throwing job creation
# still resets Record and the device controls, logs, and says so.
function New-StopHandlerFixture{
 $rec=$ast.FindAll({param($n)$n -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Expression.Extent.Text -eq '$btnRecord' -and $n.Member.Extent.Text -eq 'Add_Click'},$true)|Select-Object -First 1
 Require ($null -ne $rec) 'record handler not found'
 $body=$rec.Arguments[0].ScriptBlock.Extent.Text;$body=$body.Substring(1,$body.Length-2)
 return [scriptblock]::Create($body.Replace('[AudioEngine.CoreAudio]::','$fakeCore.'))
}
function New-StopButton{
 $b=[pscustomobject]@{Text='Stop';Kind='Success';Enabled=$true;Invalidated=0}
 $b|Add-Member ScriptMethod Invalidate {$this.Invalidated++}
 return $b
}
$script:stopStubs={
 function Stop-Snapshots {}
 function Request-ScreenStop {}
 function Stop-LagWarning {}
 function Update-LiveFeed { param([switch]$Force) }
 function Sync-MicMonitor { $script:t4Mic++ }
 function Get-SelectedModel { param($Combo) return $model }
 function Get-LangCode { param($Combo) return 'tl' }
 function Update-DoneList {}
}
Check 'a close during the Stop drain still queues the final pass, then asks before closing' {
 Reset-Done;. $script:jobStubs;Reset-FinalJobs;Reset-Prompts;. $script:stopStubs
 $handler=New-StopHandlerFixture
 $f=New-DoneFixture 'closedrain' -Open
 [IO.File]::Delete($f.Txt)
 $btnRecord=New-StopButton
 $liveTimer=New-Object Windows.Forms.Timer;$liveEngineTimer=New-Object Windows.Forms.Timer;$feedTimer=New-Object Windows.Forms.Timer
 $chkSys=New-Object Windows.Forms.CheckBox;$chkMic=New-Object Windows.Forms.CheckBox;$cmbOutputDev=New-Object Windows.Forms.ComboBox;$cmbInputDev=New-Object Windows.Forms.ComboBox
 $btnRefreshDev=New-Object Windows.Forms.Button;$btnTabFile=New-Object Windows.Forms.Button;$chkScreenRec=New-Object Windows.Forms.CheckBox
 foreach($c in @($chkSys,$chkMic,$cmbOutputDev,$cmbInputDev,$btnRefreshDev,$btnTabFile,$chkScreenRec)){$c.Enabled=$false}
 $cmbFinalModel=New-Object Windows.Forms.ComboBox;$txtLiveKeywords=New-Object Windows.Forms.TextBox;$lblDuration=New-Object Windows.Forms.Label;$lblDuration.Text='00:00:11'
 # The click on X during the 10 s drain: the app's FormClosing defers it (finalizing and uiBusy are set).
 function Stop-LiveEngine { param([int]$DrainMs) $script:cancelRequested=$true;$script:closeAfterCancel=$true;return $true }
 $script:t4Close=New-Object Collections.ArrayList
 $form=[pscustomobject]@{}
 $form|Add-Member ScriptMethod Close {
  # What FormClosing does next: no deferral now, so it asks about unfinished final passes (spec 5.7).
  [void]$script:t4Close.Add([pscustomobject]@{Active=@(Get-ActiveFinalPassJobs).Count;Cancel=$script:cancelRequested;Finalizing=$script:finalizing;Asked=(Confirm-CloseWithJobs)})
 }
 $script:PromptAnswers=@{'close-jobs'='Keep Open'}
 $fakeCore=[pscustomobject]@{Stops=0};$fakeCore|Add-Member ScriptMethod StopRecording {$this.Stops++}
 try{
  $script:uiBusy=$false;$script:closeAfterCancel=$false;$script:cancelRequested=$false;$script:t4Mic=0
  $script:recordingSessionActive=$true;$script:liveStore=$f.Store;$script:masterWav=$f.Master;$script:liveSessionDir=$f.Live
  $script:liveTranscriber=$null;$script:chunkBusy=$false;$script:chunkRunner=$null;$script:chunkWav=Join-Path $fixture 'none-chunk.wav'
  $script:liveStart=$script:jobStart;$script:liveLatestSnapshot='';$script:cloudStreamedSeconds=0
  Set-EngineSectionLocked $true
  & $handler
  $jobs=@($script:finalJobs)
  Require ($jobs.Count -eq 1) "final pass jobs queued: $($jobs.Count)"
  Require ($jobs[0].State -eq 'queued' -and [object]::ReferenceEquals($jobs[0].Store,$f.Store)) "job [$($jobs[0].State)]"
  Require (-not $f.Store.IsDisposed -and (Read-StatusAt $f.Live).finished -ne $true) 'the store was finished although its final pass is queued'
  Require (-not $txtLiveFeed.Text.Contains('Cancelled by user.')) "the meeting was cancelled: $($txtLiveFeed.Text)"
  $e=@($script:doneEntries)
  Require ($e.Count -eq 1 -and [object]::ReferenceEquals($e[0].Job,$jobs[0])) 'the Finished entry has no job'
  Require ((Get-DoneStateText $e[0]) -ceq 'Waiting') "entry [$(Get-DoneStateText $e[0])]"
  Require ($script:t4Close.Count -eq 1) "Close calls: $($script:t4Close.Count)"
  $c=$script:t4Close[0]
  Require ($c.Active -eq 1 -and -not $c.Cancel -and -not $c.Finalizing) "at the close: active $($c.Active), cancel $($c.Cancel), finalizing $($c.Finalizing)"
  Require ($script:PromptLog -contains 'close-jobs' -and $c.Asked -eq $false) ('the close did not ask about this meeting: '+($script:PromptLog -join ','))
  Require (-not $script:closeAfterCancel -and -not $script:cancelRequested) "left behind: closeAfterCancel $($script:closeAfterCancel), cancel $($script:cancelRequested)"
  # Keep open: the meeting's final pass runs in this run.
  Step-JobUntil $jobs[0] @('done','failed')
  Require ($jobs[0].State -eq 'done' -and [IO.File]::Exists($jobs[0].FinalTranscript)) "after Keep open the final pass [$($jobs[0].State)] [$($jobs[0].Error)]"
  Require ($btnRecord.Text -eq 'Record' -and $btnRecord.Enabled -and $btnRecord.Kind -eq 'Danger') "Record [$($btnRecord.Text)] $($btnRecord.Enabled)"
 }finally{
  $liveTimer.Dispose();$liveEngineTimer.Dispose();$feedTimer.Dispose();Reset-Prompts
  $script:recordingSessionActive=$false;$script:finalizing=$false;$script:finalPassHold=$false;$script:cancelRequested=$false;$script:closeAfterCancel=$false
  $script:liveStore=$null;$script:liveSessionDir='';$script:masterWav=Join-Path $fixture 'Recording_test.wav';$f.Store.Dispose()
 }
}

Check 'a throwing final pass job at Stop still resets Record, logs and says so' {
 Reset-Done;. $script:jobStubs;Reset-FinalJobs;Reset-Prompts;. $script:stopStubs
 $handler=New-StopHandlerFixture
 $f=New-DoneFixture 'jobthrow' -Open
 [IO.File]::Delete($f.Txt)
 $btnRecord=New-StopButton
 $liveTimer=New-Object Windows.Forms.Timer;$liveEngineTimer=New-Object Windows.Forms.Timer;$feedTimer=New-Object Windows.Forms.Timer
 $chkSys=New-Object Windows.Forms.CheckBox;$chkMic=New-Object Windows.Forms.CheckBox;$cmbOutputDev=New-Object Windows.Forms.ComboBox;$cmbInputDev=New-Object Windows.Forms.ComboBox
 $btnRefreshDev=New-Object Windows.Forms.Button;$btnTabFile=New-Object Windows.Forms.Button;$chkScreenRec=New-Object Windows.Forms.CheckBox
 foreach($c in @($chkSys,$chkMic,$cmbOutputDev,$cmbInputDev,$btnRefreshDev,$btnTabFile,$chkScreenRec)){$c.Enabled=$false}
 $cmbFinalModel=New-Object Windows.Forms.ComboBox;$txtLiveKeywords=New-Object Windows.Forms.TextBox;$lblDuration=New-Object Windows.Forms.Label;$lblDuration.Text='00:00:11'
 function Stop-LiveEngine { param([int]$DrainMs) return $true }
 function New-FinalPassJob { throw 'job broke' }
 $cmbLiveModel=New-Object Windows.Forms.ComboBox
 $form=[pscustomobject]@{Closes=0};$form|Add-Member ScriptMethod Close {$this.Closes++}
 $fakeCore=[pscustomobject]@{Stops=0};$fakeCore|Add-Member ScriptMethod StopRecording {$this.Stops++}
 $logBefore=Read-AppLog
 try{
  $script:uiBusy=$false;$script:closeAfterCancel=$false;$script:cancelRequested=$false;$script:t4Mic=0
  $script:recordingSessionActive=$true;$script:liveStore=$f.Store;$script:masterWav=$f.Master;$script:liveSessionDir=$f.Live
  $script:liveTranscriber=$null;$script:chunkBusy=$false;$script:chunkRunner=$null;$script:chunkWav=Join-Path $fixture 'none-chunk.wav'
  $script:liveStart=$script:jobStart;$script:liveLatestSnapshot='';$script:cloudStreamedSeconds=0
  Set-EngineSectionLocked $true
  $threw=$null
  try{& $handler}catch{$threw=$_.Exception.Message}
  Require ($null -eq $threw) "the handler threw: $threw"
  Require ($btnRecord.Text -eq 'Record' -and $btnRecord.Enabled -and $btnRecord.Kind -eq 'Danger') "Record stuck [$($btnRecord.Text)] enabled $($btnRecord.Enabled) kind $($btnRecord.Kind)"
  foreach($c in @($chkSys,$chkMic,$cmbOutputDev,$cmbInputDev,$btnRefreshDev,$btnTabFile,$chkScreenRec)){Require $c.Enabled "a control stayed disabled: $($c.GetType().Name)"}
  Require ($script:t4Mic -ge 1) 'the mic monitor was not synced again'
  Require (-not $script:finalizing -and -not $script:recordingSessionActive) "finalizing $($script:finalizing), active $($script:recordingSessionActive)"
  Require ($cmbLiveModel.Enabled -and -not $lblEngineLocked.Visible) 'the Live engine section stayed locked'
  Require ((Read-AppLog).Length -gt $logBefore.Length -and (Read-AppLog).Contains('job broke')) "app.log [$(Read-AppLog)]"
  Require ($txtLiveFeed.Text -match '\[error\][^\r\n]*job broke') "the feed does not say so: $($txtLiveFeed.Text)"
  Require ($f.Store.IsDisposed -and (Read-StatusAt $f.Live).finished -eq $true) 'the store was not finished and disposed'
  $e=@($script:doneEntries)
  Require ($e.Count -eq 1 -and $null -eq $e[0].Job) "entries $($e.Count)"
  Require ((Get-DoneStateText $e[0]) -ceq 'No Final Transcript') "entry [$(Get-DoneStateText $e[0])]"
  Require ($form.Closes -eq 0) 'the app closed'
 }finally{
  $liveTimer.Dispose();$liveEngineTimer.Dispose();$feedTimer.Dispose()
  $script:recordingSessionActive=$false;$script:finalizing=$false;$script:finalPassHold=$false;$script:cancelRequested=$false;$script:closeAfterCancel=$false
  $script:liveStore=$null;$script:liveSessionDir='';$script:masterWav=Join-Path $fixture 'Recording_test.wav';$f.Store.Dispose()
 }
}

Check 'save waits for the final pass and the mux' {
 Reset-Done
 $f=New-DoneFixture 'wait'
 $sj=@{State='waitmux';Wav=$f.Master;Mkv=(Join-Path $f.Dir 'Recording_wait_screen.mkv');Mp4=(Join-Path $f.Dir 'Recording_wait.mp4')}
 [IO.File]::WriteAllBytes($sj.Mkv,[byte[]](1..16))
 [void]$script:screenJobs.Add($sj);$f.Session.ScreenJob=$sj
 $job=New-StubJob 'transcribing' 63;$job.Store=$f.Store;$job.ScreenJob=$sj;$job.MasterWav=$f.Master;$job.SessionDir=$f.Live
 $e=New-DoneEntry -Session $f.Session -Job $job
 $folder=New-SaveFolder
 Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
 Require ($lblDoneFiles.Text.Replace([char]0xA0,' ').Contains('Screen Recording (.mp4)')) "files [$($lblDoneFiles.Text)]"
 Request-DoneSave $e
 Require ($e.State -eq 'waiting') "state [$($e.State)]"
 Require (-not $txtDoneName.ReadOnly -and $btnDoneBrowse.Enabled -and -not $btnDoneSave.Enabled) 'name or folder locked while waiting (spec 5.5), or Save here still on'
 for($i=0;$i -lt 3;$i++){Step-DoneSaves}
 Require ($null -eq $e.Mover -and $e.State -eq 'waiting') 'moved while the final pass runs'
 Require ($lblDoneProgress.Text -ceq 'Will Save After the Final Transcript') "progress [$($lblDoneProgress.Text)]"
 $job.State='done';$job.FinalTranscript=$f.Txt
 for($i=0;$i -lt 3;$i++){Step-DoneSaves}
 Require ($null -eq $e.Mover -and $e.State -eq 'waiting') 'moved before the mux finished'
 # The mux finishes: the mp4 is in place, the mkv is gone and the job leaves the list.
 [IO.File]::WriteAllBytes($sj.Mp4,[byte[]](1..32));[IO.File]::Delete($sj.Mkv);$script:screenJobs.Remove($sj)
 Step-DoneUntil $e
 Require ($e.State -eq 'saved') "state [$($e.State)] [$($e.Message)]"
 foreach($n in @('Team.wav','Team - Transcript.txt','Team.json','Team - Screen.mp4','Team - Live\status.json')){
  Require ([IO.File]::Exists((Join-Path $folder $n))) "missing $n"
 }
 $st=Read-StatusAt (Join-Path $folder 'Team - Live')
 Require ($st.masterWav -eq (Join-Path $folder 'Team.wav')) "status masterWav [$($st.masterWav)]"
 Require ($st.finalTranscript -eq (Join-Path $folder 'Team - Transcript.txt')) "status finalTranscript [$($st.finalTranscript)]"
 Require ($script:Settings.LastSaveFolder -eq $folder) "LastSaveFolder [$($script:Settings.LastSaveFolder)]"
 Require ((Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8|ConvertFrom-Json).LastSaveFolder -eq $folder) 'LastSaveFolder not exported'
 Require ($job.MasterWav -eq (Join-Path $folder 'Team.wav') -and $job.FinalTranscript -eq (Join-Path $folder 'Team - Transcript.txt') -and $job.SessionDir -eq (Join-Path $folder 'Team - Live')) 'the job kept the old paths'
}

# Residual ui M2 (spec 5.4, Ruling 28): the file list wraps between whole items instead of being cut
# with an ellipsis, the full list is in a tooltip, and a list that changes lays the panel out again
# (its height follows the lines). Test-Layout checks the fit at every size and DPI.
Check 'Finished panel file list: whole items, the full list in a tooltip, a relayout when it changes' {
 Reset-Done
 $f=New-DoneFixture 'files'
 $job=New-StubJob 'transcribing' 10;$job.Store=$f.Store;$job.MasterWav=$f.Master;$job.SessionDir=$f.Live
 $e=New-DoneEntry -Session $f.Session -Job $job
 $script:t3Layouts=0
 function script:Update-FeedLayout{$script:t3Layouts++}
 $script:tipControlBar=New-Object Windows.Forms.ToolTip   # only here: other checks run with no tooltip object
 try{
  Show-DoneEntry -Entry $e
  $nb=[string][char]0xA0;$sep=' '+[char]0xB7+' '
  [string[]]$items=Get-DoneFileList $e
  Require ($items.Count -eq 3 -and $items[0] -ceq 'Audio (.wav)') "items [$($items -join '|')]"
  $want=((@('Will Move: '+$items[0])+@($items|Select-Object -Skip 1))|ForEach-Object{$_.Replace(' ',$nb)}) -join $sep
  Require ($lblDoneFiles.Text -ceq $want) "files [$($lblDoneFiles.Text)]"
  Require (($lblDoneFiles.Text -split $sep).Count -eq 3) "the items are not separate: [$($lblDoneFiles.Text)]"
  Require (-not $lblDoneFiles.Text.Contains('...') -and -not $lblDoneFiles.Text.Contains([string][char]0x2026)) 'the file list has an ellipsis'
  Require ($tipControlBar.GetToolTip($lblDoneFiles) -ceq ("Will Move:`r`n"+($items -join "`r`n"))) "tooltip [$($tipControlBar.GetToolTip($lblDoneFiles))]"
  Require (-not $source.Contains('$lblDoneFiles.AutoEllipsis = $true')) 'the file list label still cuts with an ellipsis'
  $script:t3Layouts=0
  Update-DonePanel
  Require ($script:t3Layouts -eq 0) "an unchanged list laid the panel out again ($($script:t3Layouts))"
  $snaps=Join-Path $f.Live 'snapshots';[void][IO.Directory]::CreateDirectory($snaps)
  $bmp=New-Object Drawing.Bitmap 8,8;$bmp.Save((Join-Path $snaps 'snap_101500.jpg'),[Drawing.Imaging.ImageFormat]::Jpeg);$bmp.Dispose()
  Update-DonePanel
  Require ($lblDoneFiles.Text.Contains('Snapshots') -and $tipControlBar.GetToolTip($lblDoneFiles).Contains("`r`nSnapshots")) "files [$($lblDoneFiles.Text)] tooltip [$($tipControlBar.GetToolTip($lblDoneFiles))]"
  Require ($script:t3Layouts -eq 1) "a longer list did not lay the panel out again ($($script:t3Layouts))"
  $e.State='saved'
  Update-DonePanel
  Require ($lblDoneFiles.Text.StartsWith('Moved:'+$nb) -and $tipControlBar.GetToolTip($lblDoneFiles).StartsWith("Moved:`r`n")) "saved files [$($lblDoneFiles.Text)]"
 }finally{function script:Update-FeedLayout{};$script:tipControlBar.Dispose();Remove-Variable -Name tipControlBar -Scope Script}
}

# The Complete-SessionMove set-up: a finished current session with a 130 s WAV (longer than the
# 120 s ring, so sample 0 is read from the file), a snapshot and a final transcript, moved by SessionMove.
function Write-CoreFast([int]$seconds){
 $write=$ctype.GetMethod('WriteSamples',$cflags);$b=New-Object 'int16[]' 16000;for($i=0;$i -lt 16000;$i++){$b[$i]=[int16]$i}
 for($k=0;$k -lt $seconds;$k++){[void]$write.Invoke($null,[object[]]@(,[int16[]]$b)+@([int]16000))}
}
function New-MovedSession{
 $parent=Join-Path $fixture ('cm-'+[guid]::NewGuid().ToString('N').Substring(0,6))
 $s=New-CopyStore ((Split-Path -Leaf $parent)+'\Recording_cm_live')
 $live=$script:liveSessionDir
 $master=Join-Path $parent 'Recording_cm.wav'
 Open-CoreWav $master;Write-CoreFast 130
 [void]$ctype.GetMethod('FinalizeRecordingFile',$cflags).Invoke($null,@())
 $script:masterWav=$master
 $snapDir=Join-Path $live 'snapshots';[void][IO.Directory]::CreateDirectory($snapDir)
 $snap=Join-Path $snapDir 'snap_101500.jpg';$bmp=New-Object Drawing.Bitmap 40,30;$bmp.Save($snap,[Drawing.Imaging.ImageFormat]::Jpeg);$bmp.Dispose()
 $script:liveLatestSnapshot=$snap
 $txt=Join-Path $parent 'Recording_cm_Transcript.txt'
 [IO.File]::WriteAllLines($txt,@(('='*78),'LIVE SESSION TRANSCRIPT',('='*78),"Master audio  : $master",('='*78),'','[00:00:01] kumusta po'),(New-Object Text.UTF8Encoding($true)))
 $s.Finish($txt,'');$s.Dispose()
 $job=New-StubJob 'done';$job.Store=$s;$job.MasterWav=$master;$job.SessionDir=$live;$job.FinalTranscript=$txt
 $sess=New-DoneSession -SessionDir $live -MasterWav $master -StartLocal $s.Info.StartLocal -Duration '00:02:10' -Store $s -LatestSnapshot $snap
 $e=New-DoneEntry -Session $sess -Job $job
 $folder=New-SaveFolder;$e.Name='Team';$e.Folder=$folder
 $items=@(Get-DoneMoveItems $e 'Team')
 $m=[AudioEngine.SessionMove]::Begin($folder,(Join-Path $folder 'Team.move.json'),[AudioEngine.MoveItem[]]$items)
 $w=[Diagnostics.Stopwatch]::StartNew();while(-not $m.Done -and $w.ElapsedMilliseconds -lt 10000){Start-Sleep -Milliseconds 10}
 Require ($m.Done -and $m.Ok) "move failed: $($m.ErrorKind) $($m.ErrorMessage)"
 $map=@{};foreach($it in $items){$map[$it.Source]=$it.Target}
 return @{Store=$s;Entry=$e;Job=$job;Folder=$folder;Old=$master;OldLive=$live;Ptr=(Join-Path $fixture ((Split-Path -Leaf $parent)+'\Recording_cm_live-ptr\current-session.json'));Map=$map}
}

Check 'Complete-SessionMove updates the app state' {
 Reset-Done;$ptr=$script:LivePointerPath
 try{
  $x=New-MovedSession;$folder=$x.Folder
  $script:LivePointerPath=$x.Ptr
  Complete-SessionMove -Entry $x.Entry -Map $x.Map
  $newWav=Join-Path $folder 'Team.wav';$newLive=Join-Path $folder 'Team - Live';$newTxt=Join-Path $folder 'Team - Transcript.txt'
  Require ($script:masterWav -eq $newWav) "masterWav [$($script:masterWav)]"
  Require ($script:liveSessionDir -eq $newLive) "liveSessionDir [$($script:liveSessionDir)]"
  Require ($script:liveLatestSnapshot -eq (Join-Path $newLive 'snapshots\snap_101500.jpg')) "snapshot [$($script:liveLatestSnapshot)]"
  Require (-not [IO.File]::Exists($x.Old)) 'old wav still there'
  $buf=New-Object 'int16[]' 100
  $n=[AudioEngine.CoreAudio]::ReadSamples(0,$buf,100)
  Require ($n -eq 100 -and $buf[5] -eq 5) "ReadSamples after the move: n=$n buf[5]=$($buf[5])"
  $md=[IO.File]::ReadAllText((Join-Path $newLive 'transcript.md'))
  Require ($md.Contains("Final transcript: $newTxt")) 'transcript.md Final transcript line not rewritten'
  Require ([IO.File]::ReadAllText($newTxt).Contains("Master audio  : $newWav")) 'transcript header not rewritten'
  $st=Read-StatusAt $newLive
  Require ($st.masterWav -eq $newWav -and $st.finalTranscript -eq $newTxt -and $st.latestSnapshot -eq (Join-Path $newLive 'snapshots\snap_101500.jpg')) "status [$($st.masterWav)] [$($st.finalTranscript)] [$($st.latestSnapshot)]"
  Require ((Get-Content -LiteralPath $x.Ptr -Raw|ConvertFrom-Json).sessionDir -eq $newLive) 'pointer not moved'
  Require ($x.Entry.Session.MasterWav -eq $newWav -and $x.Entry.Session.SessionDir -eq $newLive -and $x.Entry.Session.FinalTranscript -eq $newTxt) 'entry session kept the old paths'
  Require ($x.Job.MasterWav -eq $newWav -and $x.Job.SessionDir -eq $newLive -and $x.Job.FinalTranscript -eq $newTxt) 'job kept the old paths'
 }finally{$script:LivePointerPath=$ptr;Close-CoreWav;$script:liveLatestSnapshot='';$script:liveSessionDir='';$script:masterWav=Join-Path $fixture 'Recording_test.wav'}
}

Check 'Copy for AI works after the move, snapshot included' {
 Use-ClipboardGuard {
  Reset-Done;$ptr=$script:LivePointerPath
  try{
   $x=New-MovedSession;$script:LivePointerPath=$x.Ptr
   Complete-SessionMove -Entry $x.Entry -Map $x.Map
   $s=$x.Store;$script:liveStore=$s
   Require ([IO.File]::Exists($script:liveLatestSnapshot) -and $script:liveLatestSnapshot.StartsWith($x.Folder)) "snapshot [$($script:liveLatestSnapshot)]"
   $msg=Copy-ForAi -Minutes 0 -Now $script:copyNow
   Require ($msg -eq 'Copied: Whole Meeting + Snapshot') "msg [$msg]"
   $want=[AudioEngine.LiveFormat]::ForAi($s.Info,$s.Lines(),$s.Partial,0,$script:copyNow)
   Require ([Windows.Forms.Clipboard]::GetText() -ceq $want) 'clipboard text differs from the store golden'
   Require ([Windows.Forms.Clipboard]::ContainsImage()) 'no image'
  }finally{$script:LivePointerPath=$ptr;Close-CoreWav;$script:liveLatestSnapshot='';$script:liveSessionDir='';$script:masterWav=Join-Path $fixture 'Recording_test.wav'}
 }
}

Check 'a pending save is written and removed when done' {
 Reset-Done
 $f=New-DoneFixture 'pend'
 $job=New-StubJob 'done';$job.Store=$f.Store;$job.MasterWav=$f.Master;$job.SessionDir=$f.Live;$job.FinalTranscript=$f.Txt
 $e=New-DoneEntry -Session $f.Session -Job $job
 $folder=New-SaveFolder
 Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
 Request-DoneSave $e
 $p=Read-Pending
 Require ($p.version -eq 1 -and @($p.entries).Count -eq 1) "pending after Save here: $(Get-Content -LiteralPath $script:pendingPath -Raw)"
 $x=@($p.entries)[0]
 Require ($x.sessionDir -eq $f.Live -and $x.masterWav -eq $f.Master -and $x.finalTranscript -eq $f.Txt -and $x.name -ceq 'Team' -and $x.folder -eq $folder -and $x.journal -eq '') 'pending entry fields'
 $r=@(Read-PendingSaves)
 Require ($r.Count -eq 1 -and $r[0].name -ceq 'Team' -and $r[0].folder -eq $folder) 'Read-PendingSaves'
 Step-DoneSaves
 Require ($e.State -eq 'moving' -or $e.State -eq 'saved') "state after the first tick [$($e.State)] [$($e.Message)]"
 if($e.State -eq 'moving'){Require ((@((Read-Pending).entries)[0]).journal -eq (Join-Path $folder 'Team.move.json')) 'the journal path is not in pending-save.json while moving'}
 Step-DoneUntil $e
 Require ($e.State -eq 'saved') "state [$($e.State)] [$($e.Message)]"
 Require (@((Read-Pending).entries).Count -eq 0) "pending after saved: $(Get-Content -LiteralPath $script:pendingPath -Raw)"
 Require (@(Read-PendingSaves).Count -eq 0) 'Read-PendingSaves after saved'
 Require (@(Get-ChildItem -LiteralPath $AppDataDir -Filter '*.tmp').Count -eq 0) 'temp file left behind'
}

Check 'save errors leave everything in place and show a plain message' {
 Reset-Done
 $f=New-DoneFixture 'err'
 $job=New-StubJob 'done';$job.Store=$f.Store;$job.FinalTranscript=$f.Txt
 $e=New-DoneEntry -Session $f.Session -Job $job
 $folder=New-SaveFolder
 Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
 [IO.Directory]::Delete($folder)
 Request-DoneSave $e
 Step-DoneUntil $e
 Require ($e.State -eq 'error') "state [$($e.State)]"
 Require ($e.Message -ceq ('This folder no longer exists: '+$folder+' Nothing was moved; all files are still in the old place.')) "message [$($e.Message)]"
 Require ($lblDoneProgress.Text -ceq $e.Message) "panel [$($lblDoneProgress.Text)]"
 Require ((Get-DoneStateText $e) -ceq 'Not Saved') 'chip text'
 foreach($p in @($f.Master,$f.Txt,(Join-Path $f.Live 'status.json'))){Require ([IO.File]::Exists($p)) "source moved: $p"}
 Require (@((Read-Pending).entries).Count -eq 0) 'pending entry kept although nothing moved'
 Require (-not $txtDoneName.ReadOnly -and $btnDoneSave.Enabled -and $btnDoneBrowse.Enabled) 'fields not editable again after the error'
 Require ($script:Settings.LastSaveFolder -eq '') 'LastSaveFolder set by a failed save'
 Require ((Read-AppLog).Contains('missing') -and (Read-AppLog).Contains($folder)) "the failed move is not in the app log: $(Read-AppLog)"
 # The other kinds, exactly.
 $F='D:\Pulong'
 Require ((Get-DoneErrorText 'denied' $F $F) -ceq ('No permission to write to the folder: D:\Pulong'+$tail)) 'denied'
 Require ((Get-DoneErrorText 'full' $F $F) -ceq ('The disk is full at D:\Pulong.'+$tail)) 'full'
 Require ((Get-DoneErrorText 'inuse' 'C:\rec\Recording_1.wav' $F) -ceq ('Recording_1.wav is in use by another app. Close it and try again.'+$tail)) 'inuse'
 Require ((Get-DoneErrorText 'toolong' '' $F) -ceq ('The name or folder path is too long.'+$tail)) 'toolong'
 Require ((Get-DoneErrorText 'other' '' $F 'boom') -ceq ('Could not move: boom'+$tail)) 'other'
 Require ((Get-DoneErrorText 'leftover' 'C:\rec\Recording_1.wav' $F) -ceq 'Moved, but an old copy of Recording_1.wav was left behind.') 'leftover'
 # A retry after the folder is back saves the set.
 [void][IO.Directory]::CreateDirectory($folder)
 Request-DoneSave $e
 Step-DoneUntil $e
 Require ($e.State -eq 'saved' -and [IO.File]::Exists((Join-Path $folder 'Team.wav'))) "retry [$($e.State)] [$($e.Message)]"
}

Check 'a failed move that kept its journal cannot be retried and keeps the journal' {
 # Rename mode writes the journal once, then after each item: CrashAfterStep=3 stops after two
 # items moved, journal kept - the split set only the next start may finish or roll back.
 Reset-Done
 $f=New-DoneFixture 'kept'
 $job=New-StubJob 'done';$job.Store=$f.Store;$job.FinalTranscript=$f.Txt
 $e=New-DoneEntry -Session $f.Session -Job $job
 $folder=New-SaveFolder
 $journal=Join-Path $folder 'Team.move.json'
 Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
 [AudioEngine.SessionMove]::ForceCrossVolume=$false;[AudioEngine.SessionMove]::CrashAfterStep=3
 try{
  Request-DoneSave $e
  Step-DoneUntil $e
 }finally{[AudioEngine.SessionMove]::CrashAfterStep=-1}
 Require ($e.State -eq 'error') "state [$($e.State)] [$($e.Message)]"
 Require ([IO.File]::Exists($journal)) 'the mover did not keep its journal'
 Require ($e.Journal -eq $journal) "entry journal [$($e.Journal)]"
 Require ([IO.File]::Exists((Join-Path $folder 'Team.wav')) -and -not [IO.File]::Exists($f.Master)) 'the WAV did not move before the crash (the set is not split)'
 Require (-not $e.Message.Contains('Nothing was moved')) "message claims nothing moved [$($e.Message)]"
 Require ($e.Message.StartsWith('The move did not finish: ') -and $e.Message.Contains('next time the app opens') -and $e.Message.Contains($folder)) "message [$($e.Message)]"
 Require ($lblDoneProgress.Text -ceq $e.Message) "panel [$($lblDoneProgress.Text)]"
 Require (-not $btnDoneSave.Enabled -and -not $btnDoneBrowse.Enabled -and $txtDoneName.ReadOnly) 'Save here or the fields are usable while the journal is kept'
 $x=@((Read-Pending).entries)
 Require ($x.Count -eq 1 -and $x[0].journal -eq $journal -and $x[0].name -ceq 'Team' -and $x[0].folder -eq $folder) "pending-save.json lost the journal: $(Get-Content -LiteralPath $script:pendingPath -Raw)"
 # A retry (a click that got through, or a typed new name) changes nothing.
 $txtDoneName.Text='Other'
 Request-DoneSave $e
 for($i=0;$i -lt 3;$i++){Step-DoneSaves}
 Require ($e.State -eq 'error' -and $e.Journal -eq $journal -and $e.Name -ceq 'Team' -and $e.Folder -eq $folder) "retry changed the entry [$($e.State)] [$($e.Journal)] [$($e.Name)]"
 Require ($null -eq $script:doneMoving) 'a second move started'
 Require (@(Get-ChildItem -LiteralPath $folder -Filter '*(2)*').Count -eq 0 -and @(Get-ChildItem -LiteralPath $folder -Filter 'Other*').Count -eq 0) 'a retry moved files under a new name'
 $x=@((Read-Pending).entries)
 Require ($x.Count -eq 1 -and $x[0].journal -eq $journal) 'pending-save.json lost the journal after the retry'
 Require ($script:Settings.LastSaveFolder -eq '') 'LastSaveFolder set by a failed save'
 Require (Test-DoneJournalKept $e) 'Test-DoneJournalKept is false'
 # Once the next start has recovered (journal gone), the entry may be saved again.
 $err='x';Require ([AudioEngine.SessionMove]::Recover($journal,[ref]$err)) "Recover: $err"
 Require (-not (Test-DoneJournalKept $e)) 'still kept after recovery'
 Update-DonePanel
 Require ($btnDoneSave.Enabled -and -not $txtDoneName.ReadOnly) 'Save stays off after the journal is gone'
}

# ---- Ruling 16 fix wave (spec 5.5): edits while waiting, a throwing completion, logged failures ----
Check 'name and folder stay editable while the save waits; an edit re-targets the pending save' {
 Reset-Done
 $f=New-DoneFixture 'retarget'
 $job=New-StubJob 'transcribing' 40;$job.Store=$f.Store;$job.MasterWav=$f.Master;$job.SessionDir=$f.Live
 $e=New-DoneEntry -Session $f.Session -Job $job
 $os=New-DoneSession -SessionDir (Join-Path $fixture 'other_live') -MasterWav (Join-Path $fixture 'other.wav') -StartLocal ([datetime]'2026-12-15 09:00:00') -Duration '00:01:00'
 $other=New-DoneEntry -Session $os;$otherFolder=[string]$other.Folder
 $folder=New-SaveFolder;$folder2=New-SaveFolder
 # The app wires TextChanged to Sync-DoneEntryFields; the stand-ins get the same handler here.
 $sync={ Sync-DoneEntryFields }
 $txtDoneName.Add_TextChanged($sync);$txtDoneFolder.Add_TextChanged($sync)
 try{
  Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
  Request-DoneSave $e
  Require ($e.State -eq 'waiting') "state [$($e.State)]"
  Require (-not $txtDoneName.ReadOnly -and $btnDoneBrowse.Enabled) 'name or folder locked while the save waits'
  Require (-not $btnDoneSave.Enabled) 'Save here still on while the save already waits'
  $txtDoneName.Text='Team Renamed';$txtDoneFolder.Text=$folder2
  Require ($e.Name -ceq 'Team Renamed' -and $e.Folder -eq $folder2) "entry not re-targeted [$($e.Name)] [$($e.Folder)]"
  $x=@((Read-Pending).entries)
  Require ($x.Count -eq 1 -and $x[0].name -ceq 'Team Renamed' -and $x[0].folder -eq $folder2 -and $x[0].journal -eq '') "pending-save.json not re-targeted: $(Get-Content -LiteralPath $script:pendingPath -Raw)"
  Require ($e.State -eq 'waiting' -and $lblDoneProgress.Text -ceq 'Will Save After the Final Transcript') "an edit changed the wait [$($e.State)] [$($lblDoneProgress.Text)]"
  # Showing another entry loads its own fields and changes neither entry.
  Show-DoneEntry -Entry $other
  Require ($other.Name -ceq 'Meeting 2026-12-15 09-00' -and $other.Folder -eq $otherFolder) "the other entry took the typed fields [$($other.Name)] [$($other.Folder)]"
  Require ($e.Name -ceq 'Team Renamed' -and $e.Folder -eq $folder2) "the waiting entry changed when another was shown [$($e.Name)] [$($e.Folder)]"
  Show-DoneEntry -Entry $e
  Require ($txtDoneName.Text -ceq 'Team Renamed' -and $txtDoneFolder.Text -eq $folder2) 'the fields were not reloaded'
  # Names resolve at move start: the last edit (sanitized there) is the target.
  $txtDoneName.Text='Team Final.'
  Require ((@((Read-Pending).entries)[0]).name -ceq 'Team Final.') 'the last edit is not in pending-save.json'
  $job.State='done';$job.FinalTranscript=$f.Txt
  Step-DoneUntil $e
  Require ($e.State -eq 'saved') "state [$($e.State)] [$($e.Message)]"
  foreach($n in @('Team Final.wav','Team Final - Transcript.txt','Team Final - Live\status.json')){Require ([IO.File]::Exists((Join-Path $folder2 $n))) "missing $n in the edited folder"}
  Require (@(Get-ChildItem -LiteralPath $folder).Count -eq 0) 'files went to the first folder'
  Require ($e.Name -ceq 'Team Final' -and $txtDoneName.Text -ceq 'Team Final') "name not sanitized at move start [$($e.Name)] [$($txtDoneName.Text)]"
  Require ($txtDoneName.ReadOnly -and -not $btnDoneBrowse.Enabled -and -not $btnDoneSave.Enabled) 'fields editable after the save'
  Require ($other.Name -ceq 'Meeting 2026-12-15 09-00') 'the other entry changed'
 }finally{$txtDoneName.Remove_TextChanged($sync);$txtDoneFolder.Remove_TextChanged($sync)}
 Require ($source -match '\$txtDoneName\.Add_TextChanged\(\{\s*try \{ Sync-DoneEntryFields \} catch \{ \}\s*\}\)') 'the name box is not wired to Sync-DoneEntryFields'
 Require ($source -match '\$txtDoneFolder\.Text = \$dlg\.SelectedPath; Sync-DoneEntryFields') 'Change does not re-target the pending save'
}

Check 'an exception while completing a move marks the entry as error, never moving forever' {
 Reset-Done
 $f=New-DoneFixture 'throw'
 $job=New-StubJob 'done';$job.Store=$f.Store;$job.MasterWav=$f.Master;$job.SessionDir=$f.Live;$job.FinalTranscript=$f.Txt
 $e=New-DoneEntry -Session $f.Session -Job $job
 $folder=New-SaveFolder
 Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
 $real=${function:Complete-DoneMove}
 $threw=$null
 try{
  Set-Item -Path function:script:Complete-DoneMove -Value {param($Entry) throw 'boom in Complete-DoneMove'}
  Request-DoneSave $e
  for($i=0;$i -lt 400 -and $e.State -ne 'error';$i++){try{Step-DoneSaves}catch{$threw=$_.Exception.Message};if($e.State -eq 'moving'){Start-Sleep -Milliseconds 10}}
 }finally{Set-Item -Path function:script:Complete-DoneMove -Value $real}
 Require ($null -eq $threw) "Step-DoneSaves threw [$threw]"
 Require ($e.State -eq 'error') "state [$($e.State)] (stuck moving)"
 Require ($null -eq $script:doneMoving -and $null -eq $e.Mover) 'the entry still holds its mover'
 Require ($e.Message.Contains('boom in Complete-DoneMove') -and -not $e.Message.Contains('Nothing was moved') -and $e.Message.Contains($folder)) "message [$($e.Message)]"
 Require ($lblDoneProgress.Text -ceq $e.Message) "panel [$($lblDoneProgress.Text)]"
 Require ((Get-DoneStateText $e) -ceq 'Not Saved') "chip [$(Get-DoneStateText $e)]"
 Require ((Read-AppLog).Contains('boom in Complete-DoneMove')) "not in the app log: $(Read-AppLog)"
 Require (@((Read-Pending).entries).Count -eq 0) "pending-save.json still names a finished move: $(Get-Content -LiteralPath $script:pendingPath -Raw)"
 for($i=0;$i -lt 3;$i++){Step-DoneSaves}
 Require ($e.State -eq 'error' -and $null -eq $script:doneMoving) 'the entry left the error state by itself'
}

Check 'a status.json the save could not update is logged and shown, not a plain Saved' {
 Reset-Done
 $f=New-DoneFixture 'stale'
 $job=New-StubJob 'done';$job.Store=$f.Store;$job.MasterWav=$f.Master;$job.SessionDir=$f.Live;$job.FinalTranscript=$f.Txt
 $e=New-DoneEntry -Session $f.Session -Job $job
 $folder=New-SaveFolder
 Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
 $st=Join-Path $f.Live 'status.json';$newSt=Join-Path $folder 'Team - Live\status.json'
 [IO.File]::SetAttributes($st,[IO.FileAttributes]::ReadOnly)   # the move keeps it; the rewrite cannot replace it
 try{
  Request-DoneSave $e
  Step-DoneUntil $e
  Require ($e.State -eq 'saved') "state [$($e.State)] [$($e.Message)]"
  Require ([IO.File]::Exists($newSt) -and [IO.File]::Exists((Join-Path $folder 'Team.wav'))) 'the set did not move'
  Require ((Read-StatusAt (Join-Path $folder 'Team - Live')).masterWav -eq $f.Master) 'status.json was rewritten after all (the stand-in failure did not happen)'
  $chip=Get-DoneStateText $e
  Require ($chip -cne ($tick+' Saved') -and $chip -ceq 'Saved with a Warning') "chip [$chip]"
  $p=$lblDoneProgress.Text
  Require (-not $p.StartsWith($tick) -and $p.Contains('status.json') -and $p.Contains($folder) -and $p.Contains('app.log')) "panel [$p]"
  Require ((Read-AppLog).Contains('status.json') -and (Read-AppLog).Contains('Team')) "not in the app log: $(Read-AppLog)"
 }finally{foreach($p in @($st,$newSt)){if([IO.File]::Exists($p)){[IO.File]::SetAttributes($p,[IO.FileAttributes]::Normal)}}}
 Require ($source -match "\`$script:AppLogPath\s*=\s*Join-Path \`$env:LOCALAPPDATA 'AITranscriberStudio\\app\.log'") 'the app log is not under LOCALAPPDATA'
}

Check 'a pending-save.json that cannot be written is logged and shown' {
 Reset-Done
 $f=New-DoneFixture 'nopend'
 $job=New-StubJob 'transcribing' 10;$job.Store=$f.Store;$job.MasterWav=$f.Master;$job.SessionDir=$f.Live
 $e=New-DoneEntry -Session $f.Session -Job $job
 $folder=New-SaveFolder
 Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
 $saved=$script:AppDataDir
 $blocker=Join-Path $fixture ('blocker-'+[guid]::NewGuid().ToString('N').Substring(0,6));[IO.File]::WriteAllText($blocker,'x')
 try{
  $script:AppDataDir=Join-Path $blocker 'appdata'   # under a file: nothing can be written there
  Request-DoneSave $e
  Require ($e.State -eq 'waiting') "state [$($e.State)]"
  $p=$lblDoneProgress.Text
  Require ($p.StartsWith('Will Save After the Final Transcript') -and $p.Contains('pending-save.json')) "panel [$p]"
  Require ((Read-AppLog).Contains('pending-save.json')) "not in the app log: $(Read-AppLog)"
 }finally{$script:AppDataDir=$saved}
 # Written again: the warning goes away.
 Write-PendingSaves
 Update-DonePanel
 Require ($lblDoneProgress.Text -ceq 'Will Save After the Final Transcript') "panel after a good write [$($lblDoneProgress.Text)]"
 Require (@((Read-Pending).entries).Count -eq 1) 'the good write did not land'
 $job.State='done';$job.FinalTranscript=$f.Txt
 Step-DoneUntil $e
 Require ($e.State -eq 'saved') "state [$($e.State)] [$($e.Message)]"
}

Check 'New recording never starts capture' {
 Reset-Done
 $s=New-DoneSession -SessionDir (Join-Path $fixture 'n_live') -MasterWav (Join-Path $fixture 'n.wav') -StartLocal $script:jobStart -Duration '00:01:00'
 $e=New-DoneEntry -Session $s
 Show-DoneEntry -Entry $e
 $txtLiveFeed.Text='old feed'
 Invoke-DoneNew
 Require (-not [AudioEngine.CoreAudio]::IsRecording) 'capture started'
 Require (-not $pnlDone.Visible -and -not $script:donePanelOn) 'panel still shown'
 Require (-not $script:recordingSessionActive) 'a recording session started'
 Require ($txtLiveFeed.Text -eq '') "feed not cleared [$($txtLiveFeed.Text)]"
 $fn=$functions|Where-Object Name -eq 'Invoke-DoneNew'|Select-Object -First 1
 Require ($null -ne $fn) 'Invoke-DoneNew not found'
 Require (-not $fn.Extent.Text.Contains('StartRecording') -and -not $fn.Extent.Text.Contains('PerformClick')) 'Invoke-DoneNew can start capture'
 Require ($source -match '\$btnDoneNew\.Add_Click\(\{\s*try \{ Invoke-DoneNew \} catch \{ \}\s*\}\)') 'New recording is not wired to Invoke-DoneNew'
}

Check 'Stop makes an entry for every session, Record hides the panel, the timer steps the saves' {
 $start=$source.IndexOf('$btnRecord.Add_Click(');$stop=$source.IndexOf('# ---------------- stop ----------------',$start)
 $startPart=$source.Substring($start,$stop-$start)
 $sr=$startPart.IndexOf('StartRecording(');$hd=$startPart.IndexOf('Hide-DonePanel')
 Require ($hd -gt $sr) 'Record does not hide the Finished panel after capture starts'
 $jobAt=$source.IndexOf('$job = New-FinalPassJob',$stop);$end=$source.IndexOf('# ==============================================================================',$stop)
 $ds=$source.IndexOf('New-DoneSession',$stop);$de=$source.IndexOf('New-DoneEntry',$stop);$fj=$source.IndexOf('Add-FinalPassJob',$stop)
 Require ($ds -gt $stop -and $ds -lt $jobAt) 'the session record is not built before the final pass job'
 Require ($de -gt $fj -and $de -lt $end) 'the entry is not made after the job (or its failure)'
 Require ($source.Substring($de,$end-$de).Contains('Show-DoneEntry')) 'Stop does not show the entry'
 Require ($source -match '\$finalPassTimer\.Add_Tick\(\{ try \{ Step-FinalPassJobs \} catch \{ \}; try \{ Step-DoneSaves \} catch \{ \} \}\)') 'the timer does not step the saves'
 Require ($source -match "LastSaveFolder = ''") 'LastSaveFolder default missing'
}

# ---- Task 14: startup recovery ----
# A restart: nothing in memory, pending-save.json and the files stay.
function Restart-DoneState{
 $script:doneEntries=New-Object Collections.ArrayList;$script:doneSeq=0;$script:doneShown=$null;$script:doneMoving=$null
 $script:doneListOn=$false;$script:doneSig='';$script:donePanelOn=$false;$script:doneStepping=$false
 $script:recoveryOffer=$null;$script:recoveryOffers=@();$script:lagWarning=$null;$script:lagClock=$null;Hide-Banner
}
# status.json written by hand the way a crash or v1 leaves it; 'updated' is long ago (no window owns it).
function New-RecoveryStatus([string]$Dir,[hashtable]$Fields){
 [void][IO.Directory]::CreateDirectory($Dir)
 $o=[ordered]@{sessionStart='2026-12-14T09:10:54+08:00';recording=$false;finished=$false;language='Taglish (tl)';languageLocked=$true;model='Small';engine='server'
  delaySeconds=0.0;lagSeconds=0.0;partial='';latestSnapshot='';masterWav='';finalTranscript='';transcriptPath=(Join-Path $Dir 'transcript.md');updated='2026-12-14T10:00:00+08:00'}
 foreach($k in $Fields.Keys){$o[$k]=$Fields[$k]}
 [IO.File]::WriteAllText((Join-Path $Dir 'status.json'),(ConvertTo-Json $o),(New-Object Text.UTF8Encoding($false)))
}
# A master WAV of Seconds of 16 kHz mono 16-bit audio (44-byte header, zero data).
function New-RecoveryWav([string]$Path,[int]$Seconds=1){$fs=[IO.File]::Create($Path);try{$fs.SetLength(44+[long]$Seconds*32000)}finally{$fs.Dispose()}}
# A session a crash left: a real store that never finished, its heartbeat long stopped.
function New-CrashedSession([string]$Parent,[string]$Name,[int]$Seconds=70){
 $dir=Join-Path $Parent ($Name+'_live');$wav=Join-Path $Parent ($Name+'.wav')
 New-RecoveryWav $wav $Seconds
 $info=New-Object AudioEngine.LiveSessionInfo;$info.StartLocal=[datetime]'2026-12-14 09:10:54';$info.Model='Small';$info.LanguageLabel='Taglish (tl)';$info.Engine='server';$info.MasterWav=$wav;$info.FinalTranscript=''
 $s=New-Object AudioEngine.LiveStore($dir,$info,[string]$script:LivePointerPath)
 $s.Dispose()
 $st=Join-Path $dir 'status.json'
 $t=[regex]::Replace([IO.File]::ReadAllText($st),'"updated": "[^"]*"','"updated": "2026-12-14T10:00:00+08:00"')
 [IO.File]::WriteAllText($st,$t,(New-Object Text.UTF8Encoding($false)))
 return @{Dir=$dir;Wav=$wav}
}
function New-RecoveryCombos{
 $script:ModelCatalog=@($model)
 $c=New-Object Windows.Forms.ComboBox;[void]$c.Items.Add('small');$c.SelectedIndex=0
 $l=New-Object Windows.Forms.ComboBox;[void]$l.Items.AddRange(@('Taglish','Tagalog','English','Auto'));$l.SelectedIndex=2
 $k=New-Object Windows.Forms.TextBox;$k.Text='Soniox, Lito'
 return @{Final=$c;Lang=$l;Keys=$k}
}
function Get-RegexCount([string]$Text,[string]$Pattern){return ([regex]::Matches($Text,$Pattern)).Count}

Check 'startup completes a journal left by a crash before anything else' {
 Reset-Done
 $f=New-DoneFixture 'crash'
 $job=New-StubJob 'done';$job.Store=$f.Store;$job.FinalTranscript=$f.Txt;$job.MasterWav=$f.Master;$job.SessionDir=$f.Live
 $e=New-DoneEntry -Session $f.Session -Job $job
 $folder=New-SaveFolder;$journal=Join-Path $folder 'Team.move.json'
 Show-DoneEntry -Entry $e;$txtDoneName.Text='Team';$txtDoneFolder.Text=$folder
 [AudioEngine.SessionMove]::ForceCrossVolume=$false;[AudioEngine.SessionMove]::CrashAfterStep=2
 try{Request-DoneSave $e;Step-DoneUntil $e}finally{[AudioEngine.SessionMove]::CrashAfterStep=-1}
 Require ($e.State -eq 'error' -and [IO.File]::Exists($journal)) "the crash left no journal [$($e.State)] [$($e.Message)]"
 Require (@((Read-Pending).entries)[0].journal -eq $journal) 'pending-save.json does not hold the journal'
 Require ([IO.File]::Exists((Join-Path $folder 'Team.wav')) -and [IO.Directory]::Exists($f.Live)) 'the crash did not leave a split set'
 Restart-DoneState
 $notes=@(Invoke-StartupRecovery)
 foreach($n in @('Team.wav','Team - Transcript.txt','Team.json','Team - Live\status.json','Team - Live\transcript.md')){
  Require ([IO.File]::Exists((Join-Path $folder $n))) "missing $n"
 }
 Require (-not [IO.File]::Exists($f.Master) -and -not [IO.Directory]::Exists($f.Live) -and -not [IO.File]::Exists($journal)) 'sources or the journal left behind'
 $st=Read-StatusAt (Join-Path $folder 'Team - Live')
 Require ($st.masterWav -eq (Join-Path $folder 'Team.wav')) "status masterWav [$($st.masterWav)]"
 Require ($st.finalTranscript -eq (Join-Path $folder 'Team - Transcript.txt')) "status finalTranscript [$($st.finalTranscript)]"
 Require ([IO.File]::ReadAllText((Join-Path $folder 'Team - Transcript.txt')).Contains('Master audio  : '+(Join-Path $folder 'Team.wav'))) 'transcript header not rewritten'
 $x=@($script:doneEntries)
 Require ($x.Count -eq 1 -and $x[0].State -eq 'saved' -and $x[0].Folder -eq $folder -and $x[0].Name -ceq 'Team') "entries [$($x.Count)] [$($x[0].State)] [$($x[0].Message)]"
 Require ($notes.Count -ge 1 -and ($notes -join ' ').Contains('Team')) ('notes: '+($notes -join ' | '))
 Step-DoneSaves
 Require (@((Read-Pending).entries).Count -eq 0) "pending after recovery: $(Get-Content -LiteralPath $script:pendingPath -Raw)"
 Require ($script:bannerMode -ne 'offer') 'a final transcript was offered for a finished session'
}

Check 'a pending save across a restart completes' {
 Reset-Done
 $f=New-DoneFixture 'restart'
 $folder=New-SaveFolder
 $p=[ordered]@{version=1;entries=@([ordered]@{sessionDir=$f.Live;masterWav=$f.Master;finalTranscript=$f.Txt;name='Team';folder=$folder;journal=''})}
 [IO.File]::WriteAllText($script:pendingPath,(ConvertTo-Json $p -Depth 4),(New-Object Text.UTF8Encoding($false)))
 Restart-DoneState
 $null=@(Invoke-StartupRecovery)
 $e=@($script:doneEntries)[0]
 Require ($script:doneEntries.Count -eq 1 -and $null -eq $e.Job -and $e.Name -ceq 'Team' -and $e.Folder -eq $folder) "entry [$($script:doneEntries.Count)] [$($e.Name)] [$($e.Folder)]"
 Require ($e.State -eq 'waiting') "state [$($e.State)] [$($e.Message)]"
 Require (@((Read-Pending).entries).Count -eq 1) 'the pending save was dropped before it moved'
 for($i=0;$i -lt 50 -and @('saved','error') -notcontains $e.State;$i++){Step-DoneSaves;if($e.State -eq 'moving'){Start-Sleep -Milliseconds 50}}
 Require ($e.State -eq 'saved') "state [$($e.State)] [$($e.Message)]"
 foreach($n in @('Team.wav','Team - Transcript.txt','Team.json','Team - Live\status.json','Team - Live\transcript.md')){
  Require ([IO.File]::Exists((Join-Path $folder $n))) "missing $n"
 }
 Require ((Read-StatusAt (Join-Path $folder 'Team - Live')).masterWav -eq (Join-Path $folder 'Team.wav')) 'status.json masterWav not rewritten'
 Require (@((Read-Pending).entries).Count -eq 0) "pending after saved: $(Get-Content -LiteralPath $script:pendingPath -Raw)"
}

Check 'only unfinished sessions with audio are offered' {
 Reset-Done
 $save=New-SaveFolder
 $a=Join-Path $save 'A_live';New-RecoveryStatus $a @{finished=$true;finalTranscript=(Join-Path $save 'A_Transcript.txt')};New-RecoveryWav (Join-Path $save 'A.wav')
 $b=Join-Path $save 'B_live';New-RecoveryStatus $b @{};New-RecoveryWav (Join-Path $save 'B.wav')
 $c=Join-Path $save 'C_live';New-RecoveryStatus $c @{finished=$true}
 $d=Join-Path $save 'D - Live';New-RecoveryStatus $d @{};New-RecoveryWav (Join-Path $save 'D.wav')
 # Not offered either: a folder that is not a session name, and a session another window still writes.
 $e=Join-Path $save 'E';New-RecoveryStatus $e @{};New-RecoveryWav (Join-Path $save 'E.wav')
 $now=[DateTimeOffset]::Now.ToString("yyyy-MM-dd'T'HH:mm:sszzz",[Globalization.CultureInfo]::InvariantCulture)
 $g=Join-Path $save 'G_live';New-RecoveryStatus $g @{updated=$now};New-RecoveryWav (Join-Path $save 'G.wav')
 $h=Join-Path $save 'H_live';New-RecoveryStatus $h @{};New-RecoveryWav (Join-Path $save 'H.wav')
 [IO.File]::SetAttributes($h,[IO.FileAttributes]'Directory, Offline')
 try{
  $script:Settings.DeclinedFinals=$d
  $r=@(Find-UnfinishedSessions -Folders @($save) -BudgetMs 2000)
  Require (($r.Name -join ',') -eq 'B') ('offered: '+($r.Name -join ','))
  Require ($r[0].Dir -eq $b -and $r[0].MasterWav -eq (Join-Path $save 'B.wav')) "B [$($r[0].Dir)] [$($r[0].MasterWav)]"
  $script:Settings.DeclinedFinals=''
  $r=@(Find-UnfinishedSessions -Folders @($save) -BudgetMs 2000)
  Require ((@($r.Name|Sort-Object) -join ',') -eq 'B,D') ('offered without the decline: '+($r.Name -join ','))
  # Pending-save and pointer sessions are candidates wherever they are; each dir once.
  $other=New-SaveFolder;$o=Join-Path $other 'O - Live';New-RecoveryStatus $o @{};New-RecoveryWav (Join-Path $other 'O.wav')
  $r=@(Find-UnfinishedSessions -Folders @($save) -SessionDirs @($o,($o+'\'),$b) -BudgetMs 2000)
  Require ((@($r.Name|Sort-Object) -join ',') -eq 'B,D,O') ('with session dirs: '+($r.Name -join ','))
  Require (@(Find-UnfinishedSessions -Folders @($save) -BudgetMs 0).Count -eq 0) 'a spent budget still scanned'
  # At most 50 session dirs per folder.
  $many=New-SaveFolder
  for($i=0;$i -lt 55;$i++){$n='M'+$i.ToString('00');New-RecoveryStatus (Join-Path $many ($n+'_live')) @{};New-RecoveryWav (Join-Path $many ($n+'.wav'))}
  $r=@(Find-UnfinishedSessions -Folders @($many) -BudgetMs 10000)
  Require ($r.Count -eq 50) "from 55 session dirs: $($r.Count)"
 }finally{[IO.File]::SetAttributes($h,[IO.FileAttributes]::Directory);$script:Settings.DeclinedFinals=''}
}

Check 'placeholder dirs are skipped' {
 # 0x400000 (RecallOnDataAccess) is not a member of the .NET Framework enum, so a plain cast is refused.
 Require (Test-PlaceholderDir ([pscustomobject]@{Attributes=[Enum]::ToObject([IO.FileAttributes],0x400010)})) 'RecallOnDataAccess not a placeholder'
 Require (Test-PlaceholderDir ([pscustomobject]@{Attributes=[IO.FileAttributes]0x1010})) 'Offline not a placeholder'
 Require (-not (Test-PlaceholderDir ([pscustomobject]@{Attributes=[IO.FileAttributes]::Directory}))) 'a plain dir is a placeholder'
 Require (-not (Test-PlaceholderDir (New-Object IO.DirectoryInfo($fixture)))) 'the fixture dir is a placeholder'
}

Check 'a recovered job takes its inputs from the session files' {
 . $script:jobStubs;Reset-FinalJobs
 $p=New-SaveFolder;$dir=Join-Path $p 'Recording_args_live';$wav=Join-Path $p 'Recording_args.wav'
 New-RecoveryStatus $dir @{sessionStart='2026-12-14T09:10:54+08:00';language='Taglish (tl)';languageLocked=$true};New-RecoveryWav $wav 70
 $u=New-RecoveryCombos;$cmbFinalModel=$u.Final;$cmbLang=$u.Lang;$txtLiveKeywords=$u.Keys
 $a=Get-RecoveredJobArgs -Dir $dir
 Require ($a -is [hashtable]) 'not a hashtable'
 Require ($a.ContainsKey('Store') -and $null -eq $a.Store) 'Store is not $null'
 Require ($a.SessionDir -eq $dir -and $a.MasterWav -eq $wav) "dir [$($a.SessionDir)] wav [$($a.MasterWav)]"
 Require ($a.Duration -eq '00:01:10') "duration [$($a.Duration)]"
 Require ($a.LiveLabel -ceq 'Taglish (tl)') "live label [$($a.LiveLabel)]"
 Require ($a.Language -eq 'tl') "language [$($a.Language)]"
 Require ($a.StartLocal -eq ([DateTimeOffset]::Parse('2026-12-14T09:10:54+08:00')).LocalDateTime) "start [$($a.StartLocal)]"
 Require ($a.Model -eq $model) 'model is not the selected final model'
 Require ($a.Vocabulary -ceq 'Soniox, Lito' -and $a.Note -ceq '' -and $a.CloudSeconds -eq 0) "vocabulary [$($a.Vocabulary)] note [$($a.Note)] cloud [$($a.CloudSeconds)]"
 $job=New-FinalPassJob @a
 Require ($null -eq $job.Store -and $job.SessionDir -eq $dir -and $job.MasterWav -eq $wav -and $job.Duration -eq '00:01:10' -and $job.Language -eq 'tl' -and $job.StartLocal -eq $a.StartLocal) 'the splat did not bind'
 # Not locked: the language selected now.
 New-RecoveryStatus $dir @{language='auto-detecting';languageLocked=$false}
 $b=Get-RecoveredJobArgs -Dir $dir
 Require ($b.Language -eq 'en' -and $b.LiveLabel -ceq 'auto-detecting') "unlocked [$($b.Language)] [$($b.LiveLabel)]"
}

Check 'final transcript offer finishes the existing session files' {
 . $script:jobStubs;Reset-FinalJobs;Reset-Done;Reset-Prompts
 $savedPtr=$script:LivePointerPath;$script:LivePointerPath=Join-Path $fixture ('offer-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'\current-session.json')
 try{
  $save=New-SaveFolder;$script:Settings.SaveFolder=$save;$script:Settings.DeclinedFinals=''
  $x=New-CrashedSession $save 'Recording_20261214_091054'
  $u=New-RecoveryCombos;$cmbFinalModel=$u.Final;$cmbLang=$u.Lang;$txtLiveKeywords=$u.Keys
  Restart-DoneState
  $null=@(Invoke-StartupRecovery)
  Require ($script:PromptLog.Count -eq 0) 'startup asked a modal question'
  Require ($pnlBanner.Visible -and $script:bannerMode -eq 'offer') "no offer [$($script:bannerMode)]"
  Require ($lblBanner.Text -ceq 'Make the final transcript for Recording_20261214_091054?') "text [$($lblBanner.Text)]"
  Require ($btnBannerAction.Text -ceq 'Yes' -and $btnBannerAlt.Text -ceq 'No' -and $btnBannerAction.Visible -and $btnBannerAlt.Visible) "buttons [$($btnBannerAction.Text)] [$($btnBannerAlt.Text)]"
  Require ($script:finalJobs.Count -eq 0) 'a job was queued before the owner answered'
  Invoke-BannerAction
  Require (-not $pnlBanner.Visible -and $script:bannerMode -eq '') "the banner stayed [$($script:bannerMode)]"
  Require ($script:finalJobs.Count -eq 1) "jobs $($script:finalJobs.Count)"
  $job=$script:finalJobs[0]
  Require ($null -eq $job.Store -and $job.SessionDir -eq $x.Dir -and $job.MasterWav -eq $x.Wav -and $job.Duration -eq '00:01:10') "job [$($job.SessionDir)] [$($job.MasterWav)] [$($job.Duration)]"
  $e=@($script:doneEntries)
  Require ($e.Count -eq 1 -and $e[0].Job -eq $job -and $e[0].Session.SessionDir -eq $x.Dir) "done entries $($e.Count)"
  Step-JobUntil $job @('done','failed')
  Require ($job.State -eq 'done') "job [$($job.State)] [$($job.Error)]"
  $txt=Join-Path $save 'Recording_20261214_091054_Transcript.txt'
  Require ($job.FinalTranscript -eq $txt -and [IO.File]::Exists($txt)) "transcript [$($job.FinalTranscript)]"
  $md=[IO.File]::ReadAllText((Join-Path $x.Dir 'transcript.md'))
  Require ((Get-RegexCount $md '(?m)^--- recording finished ---\r?$') -eq 1) "end markers: $(Get-RegexCount $md '(?m)^--- recording finished ---\r?$')"
  Require ((Get-RegexCount $md '(?m)^Final transcript: ') -eq 1 -and $md.Contains('Final transcript: '+$txt)) 'Final transcript line not written once'
  $st=Read-StatusAt $x.Dir
  Require ($st.finished -eq $true -and $st.recording -eq $false -and $st.finalTranscript -eq $txt) "status finished=$($st.finished) final=[$($st.finalTranscript)]"
  # The next start offers nothing: the session is finished with a final transcript.
  Restart-DoneState;Reset-FinalJobs
  $null=@(Invoke-StartupRecovery)
  Require ($script:bannerMode -eq '' -and $script:finalJobs.Count -eq 0) "offered again [$($script:bannerMode)]"
 }finally{$script:LivePointerPath=$savedPtr;Stop-FinalPassJobs;Restart-DoneState}
}

Check 'No records the decline, x and Record do not' {
 Reset-Done;Reset-Prompts;Reset-FinalJobs
 $save=New-SaveFolder;$script:Settings.SaveFolder=$save
 $s1=Join-Path $save 'One_live';New-RecoveryStatus $s1 @{};New-RecoveryWav (Join-Path $save 'One.wav')
 $s2=Join-Path $save 'Two - Live';New-RecoveryStatus $s2 @{};New-RecoveryWav (Join-Path $save 'Two.wav')
 $script:Settings.DeclinedFinals=((1..50|ForEach-Object{'C:\old\'+$_+'_live'}) -join '|')
 try{
  Restart-DoneState
  $null=@(Invoke-StartupRecovery)
  Require ($script:bannerMode -eq 'offer' -and $null -ne $script:recoveryOffer) 'no offer'
  $first=$script:recoveryOffer.Dir
  Invoke-RecoveryOfferAnswer -Answer 'no'
  $list=@($script:Settings.DeclinedFinals -split '\|')
  Require ($list.Count -eq 50 -and $list[49] -eq $first -and $list[0] -eq 'C:\old\2_live') "declined list [$($list.Count)] last [$($list[49])] first [$($list[0])]"
  Require ((Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8|ConvertFrom-Json).DeclinedFinals -ceq $script:Settings.DeclinedFinals) 'DeclinedFinals not exported'
  Require ($script:bannerMode -eq 'offer' -and $null -ne $script:recoveryOffer -and $script:recoveryOffer.Dir -ne $first) 'the next session was not offered after No'
  $second=$script:recoveryOffer.Dir
  $before=$script:Settings.DeclinedFinals
  Close-Banner
  Require (-not $pnlBanner.Visible -and $script:bannerMode -eq '' -and $null -eq $script:recoveryOffer) 'x did not close the offer'
  Require ($script:Settings.DeclinedFinals -ceq $before -and $script:finalJobs.Count -eq 0) 'x declined or queued'
  # The next start: only the session x closed is offered again.
  Restart-DoneState
  $null=@(Invoke-StartupRecovery)
  Require ($script:bannerMode -eq 'offer' -and $script:recoveryOffer.Dir -eq $second) "offered [$($script:recoveryOffer.Dir)]"
  # Record start clears the offer and the rest of the queue.
  Reset-LagWarning
  Require ($script:bannerMode -eq '' -and $null -eq $script:recoveryOffer -and @($script:recoveryOffers).Count -eq 0) 'Record kept the offer'
  Require ($source -match "\`$btnBannerAlt\.Add_Click\(\{\s*try \{ Invoke-RecoveryOfferAnswer -Answer 'no' \} catch \{ \}\s*\}\)") 'No is not wired'
  Require ($source -match "DeclinedFinals = ''") 'DeclinedFinals default missing'
 }finally{$script:Settings.DeclinedFinals='';$pillLag.Visible=$false;Restart-DoneState}
}

# A session closed with Close while its Save here waited: finished with no final transcript, and
# pending-save.json holds its save. At the next start its save moves it while the offer shows.
function New-PendingClosedSession([string]$Tag,[string]$Folder){
 $f=New-DoneFixture $Tag -Open
 $f.Store.Finish('','The final transcript did not finish because the app was closed.');$f.Store.Dispose()
 [IO.File]::Delete($f.Txt)
 $p=[ordered]@{version=1;entries=@([ordered]@{sessionDir=$f.Live;masterWav=$f.Master;finalTranscript='';name='Team';folder=$Folder;journal=''})}
 [IO.File]::WriteAllText($script:pendingPath,(ConvertTo-Json $p -Depth 4),(New-Object Text.UTF8Encoding($false)))
 return $f
}

Check 'No sticks to a session its pending save moves' {
 Reset-Done;Reset-Prompts;Reset-FinalJobs
 $savedPtr=$script:LivePointerPath;$script:LivePointerPath=Join-Path $fixture ('decl-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'\current-session.json')
 $script:Settings.DeclinedFinals=''
 try{
  # No before the move: the decline follows the files to <folder>\Team - Live.
  $folder=New-SaveFolder;$f=New-PendingClosedSession 'declbefore' $folder
  Restart-DoneState
  $null=@(Invoke-StartupRecovery)
  $e=@($script:doneEntries)[0]
  Require ($e.State -eq 'waiting' -and $script:bannerMode -eq 'offer' -and $script:recoveryOffer.Dir -eq $f.Live) "before: state [$($e.State)] offer [$($script:recoveryOffer.Dir)]"
  Invoke-RecoveryOfferAnswer -Answer 'no'
  Step-DoneUntil $e
  $new=Join-Path $folder 'Team - Live'
  Require ($e.State -eq 'saved' -and [IO.Directory]::Exists($new)) "before: not moved [$($e.State)] [$($e.Message)]"
  $list=@(Get-DeclinedFinals)
  Require (($list -contains $new) -and -not ($list -contains $f.Live)) ('before: declined ['+($list -join '|')+']')
  Require ((Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8|ConvertFrom-Json).DeclinedFinals -ceq $script:Settings.DeclinedFinals) 'before: the carried decline was not exported'
  Restart-DoneState
  $null=@(Invoke-StartupRecovery)
  Require ($script:bannerMode -eq '' -and $null -eq $script:recoveryOffer) "before: offered again [$($script:recoveryOffer.Dir)]"
  # No after the move: the offer already names the moved session, and that is what is declined.
  Reset-Done;$script:Settings.DeclinedFinals=''
  $folder2=New-SaveFolder;$g=New-PendingClosedSession 'declafter' $folder2
  Restart-DoneState
  $null=@(Invoke-StartupRecovery)
  $e2=@($script:doneEntries)[0]
  Step-DoneUntil $e2
  $new2=Join-Path $folder2 'Team - Live'
  Require ($e2.State -eq 'saved' -and $script:bannerMode -eq 'offer') "after: [$($e2.State)] [$($script:bannerMode)]"
  Require ($script:recoveryOffer.Dir -eq $new2 -and $lblBanner.Text -ceq 'Make the final transcript for Team?') "after: offer [$($script:recoveryOffer.Dir)] text [$($lblBanner.Text)]"
  Invoke-RecoveryOfferAnswer -Answer 'no'
  $list=@(Get-DeclinedFinals)
  Require (($list -contains $new2) -and -not ($list -contains $g.Live)) ('after: declined ['+($list -join '|')+']')
  Restart-DoneState
  $null=@(Invoke-StartupRecovery)
  Require ($script:bannerMode -eq '' -and $null -eq $script:recoveryOffer) "after: offered again [$($script:recoveryOffer.Dir)]"
 }finally{$script:LivePointerPath=$savedPtr;$script:Settings.DeclinedFinals='';Stop-FinalPassJobs;Restart-DoneState}
}

Check 'a recovered job ended by a close finishes its session files once' {
 . $script:jobStubs;Reset-FinalJobs
 $savedPtr=$script:LivePointerPath;$script:LivePointerPath=Join-Path $fixture ('close-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'\current-session.json')
 try{
  $p=New-SaveFolder;$x=New-CrashedSession $p 'Recording_closed' 3
  $u=New-RecoveryCombos;$cmbFinalModel=$u.Final;$cmbLang=$u.Lang;$txtLiveKeywords=$u.Keys
  $a=Get-RecoveredJobArgs -Dir $x.Dir;$job=New-FinalPassJob @a;Add-FinalPassJob $job
  Step-JobUntil $job @('transcribing')
  # A store-less job of a session with no status.json (its store never opened) writes nothing.
  $bare=Join-Path $p 'Recording_bare_live';[void][IO.Directory]::CreateDirectory($bare);New-RecoveryWav (Join-Path $p 'Recording_bare.wav')
  $a2=Get-RecoveredJobArgs -Dir $bare;$job2=New-FinalPassJob @a2;Add-FinalPassJob $job2
  Stop-FinalPassJobs -Closing
  Require ($job.State -eq 'cancelled' -and $job2.State -eq 'cancelled') "states [$($job.State)] [$($job2.State)]"
  $md=[IO.File]::ReadAllText((Join-Path $x.Dir 'transcript.md'))
  Require ((Get-RegexCount $md '(?m)^--- recording finished ---\r?$') -eq 1) 'end marker not written once'
  Require ((Get-RegexCount $md 'The final transcript did not finish because the app was closed\.') -eq 1) 'close note not written once'
  Require ((Get-RegexCount $md '(?m)^Final transcript: ') -eq 0) 'a Final transcript line was written'
  $st=Read-StatusAt $x.Dir
  Require ($st.finished -eq $true -and $st.recording -eq $false -and $st.finalTranscript -eq '') "status finished=$($st.finished) final=[$($st.finalTranscript)]"
  Stop-FinalPassJobs -Closing
  Require ((Get-RegexCount ([IO.File]::ReadAllText((Join-Path $x.Dir 'transcript.md'))) 'the app was closed') -eq 1) 'a second close wrote again'
  Require (@(Get-ChildItem -LiteralPath $bare).Count -eq 0) ('files written into a session with no status: '+(@(Get-ChildItem -LiteralPath $bare|ForEach-Object Name) -join ','))
 }finally{$script:LivePointerPath=$savedPtr;Stop-FinalPassJobs}
}

Check 'startup recovery runs at Shown and never asks a modal question' {
 $shown=$source.IndexOf('$form.Add_Shown({');$end=$source.IndexOf('$form.Add_FormClosing(',$shown)
 Require ($shown -gt 0 -and $end -gt $shown) 'first Shown handler not found'
 Require ($source.Substring($shown,$end-$shown).Contains('Invoke-StartupRecovery')) 'the first Shown handler does not call Invoke-StartupRecovery'
 foreach($n in @('Invoke-StartupRecovery','Find-UnfinishedSessions','Show-NextRecoveryOffer','Invoke-RecoveryOfferAnswer','Get-RecoveredJobArgs')){
  $fn=$functions|Where-Object Name -eq $n|Select-Object -First 1
  Require ($null -ne $fn) "$n not found"
  Require (-not $fn.Extent.Text.Contains('Show-AppPrompt') -and -not $fn.Extent.Text.Contains('MessageBox') -and -not $fn.Extent.Text.Contains('ShowDialog')) "$n can show a modal"
 }
}

Check 'smoke runners isolate LOCALAPPDATA under their results' {
 foreach($r in @(@('Run-Smoke.ps1','\$results'),@('Run-Recording-Smoke.ps1','\$caseDir'))){
  $t=[IO.File]::ReadAllText((Join-Path $PSScriptRoot $r[0]))
  Require ($t -match ("\`$localappdata=Join-Path "+$r[1]+" 'isolated-localappdata'")) "$($r[0]): no isolated LOCALAPPDATA under the results dir"
  $set=$t.IndexOf("EnvironmentVariables['LOCALAPPDATA']=`$localappdata");$start=$t.IndexOf('$process.Start()')
  Require ($set -gt 0 -and $start -gt $set) "$($r[0]): LOCALAPPDATA not set before the child starts"
 }
}
# ---- Live v2 Task 17: Settings panel ----
function New-DefaultLangCombo {
 $script:DefaultLangCodes=@('auto','taglish','tl','en','es','ja','zh','ko')
 $c=New-Object Windows.Forms.ComboBox
 [void]$c.Items.AddRange(@('Auto Detect (Lock)','Taglish (Tagalog + English)','Filipino / Tagalog','English','Spanish','Japanese','Chinese','Korean'));$c.SelectedIndex=1
 return $c
}
Check 'default language and quick selector stay in sync' {
 $cmbLang=New-QuickLangCombo;$cmbDefaultLang=New-DefaultLangCombo
 # Wired the way the app wires them: each change syncs the other combo, which fires its own event.
 $cmbDefaultLang.Add_SelectedIndexChanged({ Sync-LanguageCombos -From $cmbDefaultLang })
 $cmbLang.Add_SelectedIndexChanged({ Sync-LanguageCombos -From $cmbLang })
 try{
 $cmbDefaultLang.SelectedItem='Japanese'
 Require ($cmbLang.SelectedItem -eq 'Japanese') "bar shows [$($cmbLang.SelectedItem)]"
 Require ((Get-LangCode $cmbLang) -eq 'ja') "bar code [$(Get-LangCode $cmbLang)]"
 Require ($cmbDefaultLang.SelectedItem -eq 'Japanese') "settings moved to [$($cmbDefaultLang.SelectedItem)]"
 Require (($script:LangCodes -join ',') -eq 'taglish,tl,en,auto,ja') "codes: $($script:LangCodes -join ',')"
 $cmbLang.SelectedItem='English'
 Require ($cmbDefaultLang.SelectedItem -eq 'English') "settings shows [$($cmbDefaultLang.SelectedItem)]"
 $cmbDefaultLang.SelectedItem='Japanese'
 Require ($cmbLang.Items.Count -eq 5 -and $cmbLang.SelectedItem -eq 'Japanese') "a second Japanese pick appended again: $($cmbLang.Items.Count) items"
 $cmbLang.SelectedItem='Taglish'
 Require ($cmbDefaultLang.SelectedItem -eq 'Taglish (Tagalog + English)') "Taglish on the bar -> [$($cmbDefaultLang.SelectedItem)]"
 $cmbDefaultLang.SelectedItem='Auto Detect (Lock)'
 Require ((Get-LangCode $cmbLang) -eq 'auto') "auto -> [$(Get-LangCode $cmbLang)]"
 Require ($source.Contains("[void]`$cmbDefaultLang.Items.AddRange(@('Auto Detect (Lock)', 'Taglish (Tagalog + English)', 'Filipino / Tagalog', 'English', 'Spanish', 'Japanese', 'Chinese', 'Korean'))")) 'default language items are not the v1 eight'
 Require ($source.Contains("`$script:DefaultLangCodes = @('auto', 'taglish', 'tl', 'en', 'es', 'ja', 'zh', 'ko')")) 'default language codes not defined in item order'
 Require ($source -match '\$cmbDefaultLang\.Add_SelectedIndexChanged\(\{\s*Sync-LanguageCombos -From \$cmbDefaultLang') 'the default language combo is not synced on change'
 Require ($source -match '\$cmbLang\.Add_SelectedIndexChanged\(\{\s*Sync-LanguageCombos -From \$cmbLang') 'the quick selector is not synced on change'
 }finally{$script:LangCodes=@('taglish','tl','en','auto')}
}

# Ruling 18 (M2): the quick selector keeps one extra (fifth) item, as Restore-LanguageSelection does;
# each new es/ja/zh/ko pick in Settings renames it instead of adding another.
Check 'the quick selector keeps a single extra language item' {
 $cmbLang=New-QuickLangCombo;$cmbDefaultLang=New-DefaultLangCombo
 $script:t17LiveLang=0
 function Update-LiveLanguage { $script:t17LiveLang++ }
 $cmbDefaultLang.Add_SelectedIndexChanged({ Sync-LanguageCombos -From $cmbDefaultLang })
 $cmbLang.Add_SelectedIndexChanged({ Sync-LanguageCombos -From $cmbLang; if ($script:recordingSessionActive) { Update-LiveLanguage } })
 try{
  $cmbDefaultLang.SelectedItem='Japanese'
  $cmbDefaultLang.SelectedItem='Korean'
  Require ($cmbLang.Items.Count -eq 5) "Japanese then Korean: $($cmbLang.Items.Count) items ($(@($cmbLang.Items) -join ','))"
  Require ($cmbLang.SelectedItem -eq 'Korean' -and (Get-LangCode $cmbLang) -eq 'ko') "bar shows [$($cmbLang.SelectedItem)] code [$(Get-LangCode $cmbLang)]"
  Require (($script:LangCodes -join ',') -eq 'taglish,tl,en,auto,ko') "codes: $($script:LangCodes -join ',')"
  foreach($n in @('Spanish','Chinese','Japanese','Korean')){$cmbDefaultLang.SelectedItem=$n}
  Require ($cmbLang.Items.Count -eq 5 -and @($script:LangCodes).Count -eq 5) "all four picked: $($cmbLang.Items.Count) items, codes $($script:LangCodes -join ',')"
  Require ((@($cmbLang.Items) -join ',') -eq 'Taglish,Tagalog,English,Auto,Korean') ('items: '+(@($cmbLang.Items) -join ','))
  # The extra item is not the one shown: it is renamed and then selected.
  $cmbLang.SelectedItem='English'
  Require ($cmbDefaultLang.SelectedItem -eq 'English') "settings shows [$($cmbDefaultLang.SelectedItem)]"
  $cmbDefaultLang.SelectedItem='Chinese'
  Require ($cmbLang.Items.Count -eq 5 -and $cmbLang.SelectedItem -eq 'Chinese' -and (Get-LangCode $cmbLang) -eq 'zh') "from English: $($cmbLang.Items.Count) items, bar [$($cmbLang.SelectedItem)]"
  # While recording, renaming the shown extra item still tells the live engine.
  $script:recordingSessionActive=$true;$script:t17LiveLang=0
  $cmbDefaultLang.SelectedItem='Spanish'
  Require ((Get-LangCode $cmbLang) -eq 'es') "recording: bar code [$(Get-LangCode $cmbLang)]"
  Require ($script:t17LiveLang -ge 1) 'recording: the live engine did not hear the renamed language'
  # Restore-LanguageSelection's startup extra is the same single slot.
  $cmbLang=New-QuickLangCombo;$cmbDefaultLang=New-DefaultLangCombo
  $cmbDefaultLang.Add_SelectedIndexChanged({ Sync-LanguageCombos -From $cmbDefaultLang })
  $cmbLang.Add_SelectedIndexChanged({ Sync-LanguageCombos -From $cmbLang })
  $script:recordingSessionActive=$false
  $savedSettings=$script:Settings;$script:Settings=@{Language='es'}
  try{Restore-LanguageSelection}finally{$script:Settings=$savedSettings}
  Require ($cmbLang.Items.Count -eq 5 -and $cmbLang.SelectedItem -eq 'Spanish') "restored: $($cmbLang.Items.Count) items, [$($cmbLang.SelectedItem)]"
  $cmbDefaultLang.SelectedItem='Japanese'
  Require ($cmbLang.Items.Count -eq 5 -and $cmbLang.SelectedItem -eq 'Japanese' -and (($script:LangCodes -join ',') -eq 'taglish,tl,en,auto,ja')) "after restore: $($cmbLang.Items.Count) items, codes $($script:LangCodes -join ',')"
 }finally{$script:LangCodes=@('taglish','tl','en','auto');$script:recordingSessionActive=$false}
}

Check 'the live engine section is read-only while recording' {
 $cmbLiveModel=New-Object Windows.Forms.ComboBox
 $cmbLiveThreads.Enabled=$true;$lblEngineLocked.Visible=$false
 try{
 $script:recordingSessionActive=$false
 Set-EngineSectionLocked $true
 Require ($cmbLiveModel.Enabled -eq $false -and $cmbLiveThreads.Enabled -eq $false) "locked: model $($cmbLiveModel.Enabled) threads $($cmbLiveThreads.Enabled)"
 Require ($lblEngineLocked.Visible) 'the locked label is hidden while recording'
 # Ruling 18 (M1): an Exit-RecordStop while the recording still runs (a failed StopRecording) keeps it locked.
 $script:recordingSessionActive=$true
 Exit-RecordStop
 Require ($cmbLiveModel.Enabled -eq $false -and $cmbLiveThreads.Enabled -eq $false -and $lblEngineLocked.Visible) "still recording: model $($cmbLiveModel.Enabled) threads $($cmbLiveThreads.Enabled) label $($lblEngineLocked.Visible)"
 $script:recordingSessionActive=$false
 Exit-RecordStop
 Require ($cmbLiveModel.Enabled -and $cmbLiveThreads.Enabled) "after Stop: model $($cmbLiveModel.Enabled) threads $($cmbLiveThreads.Enabled)"
 Require (-not $lblEngineLocked.Visible) 'the locked label still shows after Stop'
 }finally{$script:recordingSessionActive=$false;$script:finalPassHold=$false}
 Require ($source.Contains("`$lblEngineLocked.Text = 'Can Be Changed After Recording'")) 'locked label text'
 Require ($source.Contains("[void]`$cmbLiveThreads.Items.AddRange(@('Automatic', '4',")) 'live threads items'
 Require ($source.Contains("`$secLang = New-SettingsSection -Title 'Language and Vocabulary'")) 'language section title'
 $h=$source.IndexOf('$btnRecord.Add_Click(');$stop=$source.IndexOf('# ---------------- stop ----------------',$h)
 $startPart=$source.Substring($h,$stop-$h)
 $sm=$startPart.IndexOf('Invoke-SmallSuggestion');$lk=$startPart.IndexOf('Set-EngineSectionLocked $true');$sr=$startPart.IndexOf('StartRecording(')
 Require ($sm -gt 0 -and $lk -gt $sm -and $lk -lt $sr) "start part: prompts $sm, lock $lk, StartRecording( $sr"
 $fn=$functions|Where-Object Name -eq 'Exit-RecordStop'|Select-Object -First 1
 Require ($fn.Extent.Text.Contains('Set-EngineSectionLocked $false')) 'Exit-RecordStop does not unlock the section'
}

# Ruling 1: the start part's error returns go through Exit-RecordStop, so a failed start never
# leaves the section locked. The real handler runs with a fake CoreAudio and a fake MessageBox.
Check 'a failed Record start leaves the live engine section unlocked' {
 $rec=$ast.FindAll({param($n)$n -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Expression.Extent.Text -eq '$btnRecord' -and $n.Member.Extent.Text -eq 'Add_Click'},$true)|Select-Object -First 1
 Require ($null -ne $rec) 'record handler not found'
 $body=$rec.Arguments[0].ScriptBlock.Extent.Text;$body=$body.Substring(1,$body.Length-2)
 foreach($lit in @('[AudioEngine.CoreAudio]::StartRecording(','[AudioEngine.CoreAudio]::RecordError','[System.Windows.Forms.MessageBox]::Show(')){Require ($body.Contains($lit)) "handler has no $lit"}
 $handler=[scriptblock]::Create($body.Replace('[AudioEngine.CoreAudio]::','$fakeCore.').Replace('[System.Windows.Forms.MessageBox]::Show(','$fakeBox.Show('))
 $cmbLiveModel=New-Object Windows.Forms.ComboBox
 $chkSys=New-Object Windows.Forms.CheckBox;$chkSys.Checked=$true;$chkMic=New-Object Windows.Forms.CheckBox
 $cmbOutputDev=New-Object Windows.Forms.ComboBox;$cmbInputDev=New-Object Windows.Forms.ComboBox
 $txtLiveDest=[pscustomobject]@{Text=$fixture}
 function Invoke-SmallSuggestion {}
 function Sync-MicMonitor {}
 function Add-Line {}
 function Get-Date { return [DateTime]::Now }   # an earlier check may leave a string-returning stand-in behind
 $saved=@{Catalog=$script:ModelCatalog;Master=$script:masterWav;Chunk=$script:chunkWav;Temp=$script:tempDir}
 try{
  $script:ModelCatalog=@($model);$script:tempDir=$fixture;$script:uiBusy=$false
  foreach($case in @('throw','nodevice')){
   $script:recordingSessionActive=$false;$script:finalPassHold=$false
   $cmbLiveModel.Enabled=$true;$cmbLiveThreads.Enabled=$true;$lblEngineLocked.Visible=$false
   $fakeBox=[pscustomobject]@{Calls=0};$fakeBox|Add-Member ScriptMethod Show {$this.Calls++;return 'OK'}
   $fakeCore=[pscustomobject]@{Case=$case;Watch=$cmbLiveModel;LockedAtStart=$null;RecordError='';IsRecording=$false;StreamInfo='';Stops=0}
   $fakeCore|Add-Member ScriptMethod StopMonitor {}
   $fakeCore|Add-Member ScriptMethod StopRecording {$this.Stops++}
   $fakeCore|Add-Member ScriptMethod StartRecording {
    $this.LockedAtStart=(-not $this.Watch.Enabled)
    if($this.Case -eq 'throw'){throw 'device gone'}
    $this.RecordError='no device'
   }
   & $handler
   Require ($fakeCore.LockedAtStart -eq $true) "${case}: the section was not locked when capture started"
   Require ($fakeBox.Calls -eq 1) "${case}: $($fakeBox.Calls) error boxes"
   Require (-not $script:recordingSessionActive) "${case}: the session is marked active"
   Require ($cmbLiveModel.Enabled -and $cmbLiveThreads.Enabled -and -not $lblEngineLocked.Visible) "${case}: the section stayed locked (model $($cmbLiveModel.Enabled), threads $($cmbLiveThreads.Enabled), label $($lblEngineLocked.Visible))"
   Require (-not $script:finalPassHold) "${case}: the final pass stayed held"
  }
 }finally{$script:ModelCatalog=$saved.Catalog;$script:masterWav=$saved.Master;$script:chunkWav=$saved.Chunk;$script:tempDir=$saved.Temp;$script:recordingSessionActive=$false;$script:finalPassHold=$false}
}

# Ruling 18 (M1): when StopRecording throws, the stop part returns through its finally with the
# recording still running; the section must stay read-only (spec 5.2). The real handler runs with
# a fake CoreAudio; a second, working Stop then unlocks it.
Check 'a failed StopRecording keeps the live engine section locked' {
 $rec=$ast.FindAll({param($n)$n -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Expression.Extent.Text -eq '$btnRecord' -and $n.Member.Extent.Text -eq 'Add_Click'},$true)|Select-Object -First 1
 Require ($null -ne $rec) 'record handler not found'
 $body=$rec.Arguments[0].ScriptBlock.Extent.Text;$body=$body.Substring(1,$body.Length-2)
 $stopAt=$body.IndexOf('# ---------------- stop ----------------')
 Require ($stopAt -gt 0 -and $body.IndexOf('[AudioEngine.CoreAudio]::StopRecording()',$stopAt) -gt $stopAt) 'the stop part does not call StopRecording'
 $handler=[scriptblock]::Create($body.Replace('[AudioEngine.CoreAudio]::','$fakeCore.'))
 $cmbLiveModel=New-Object Windows.Forms.ComboBox
 $btnRecord=[pscustomobject]@{Enabled=$true}
 $liveTimer=New-Object Windows.Forms.Timer;$liveEngineTimer=New-Object Windows.Forms.Timer
 function Stop-Snapshots {}
 function Request-ScreenStop {}
 function Stop-LagWarning {}
 function Update-LiveFeed { param([switch]$Force) }
 # The working Stop below is cut short right after the capture stopped (the drain's warning line
 # throws out of its catch): only the unlock in the finally is checked here.
 function Stop-LiveEngine { param([int]$DrainMs) throw 't17 stop here' }
 function Add-Line { param($Box,$Text) if ("$Text" -like '*t17 stop here*') { throw 't17 stop here' } }
 try{
  $script:uiBusy=$false;$script:closeAfterCancel=$false;$script:finalPassHold=$false
  $script:recordingSessionActive=$true
  $cmbLiveModel.Enabled=$true;$cmbLiveThreads.Enabled=$true;$lblEngineLocked.Visible=$false
  Set-EngineSectionLocked $true
  $fakeCore=[pscustomobject]@{Fail=$true;Stops=0}
  $fakeCore|Add-Member ScriptMethod StopRecording {$this.Stops++;if($this.Fail){throw 'capture will not stop'}}
  & $handler
  Require ($fakeCore.Stops -eq 1) "StopRecording calls: $($fakeCore.Stops)"
  Require ($script:recordingSessionActive) 'the session is no longer marked active'
  Require ($cmbLiveModel.Enabled -eq $false -and $cmbLiveThreads.Enabled -eq $false -and $lblEngineLocked.Visible) "the section unlocked while recording (model $($cmbLiveModel.Enabled), threads $($cmbLiveThreads.Enabled), label $($lblEngineLocked.Visible))"
  Require ($btnRecord.Enabled -and -not $script:finalizing) "Stop cannot be retried: button $($btnRecord.Enabled), finalizing $($script:finalizing)"
  $fakeCore.Fail=$false
  try{& $handler}catch{Require ($_.Exception.Message -eq 't17 stop here') "second Stop: $($_.Exception.Message)"}
  Require ($fakeCore.Stops -eq 2 -and -not $script:recordingSessionActive) "second Stop: calls $($fakeCore.Stops), active $($script:recordingSessionActive)"
  Require ($cmbLiveModel.Enabled -and $cmbLiveThreads.Enabled -and -not $lblEngineLocked.Visible) "the section stayed locked after a working Stop (model $($cmbLiveModel.Enabled), threads $($cmbLiveThreads.Enabled), label $($lblEngineLocked.Visible))"
 }finally{$liveTimer.Dispose();$liveEngineTimer.Dispose();$script:recordingSessionActive=$false;$script:finalizing=$false;$script:finalPassHold=$false}
}

Check 'live threads choice is saved as 0 or 4-12' {
 $saved=$script:Settings
 try{
  $script:Settings=@{LiveThreads=0}
  $cmbLiveThreads.SelectedIndex=5;Set-LiveThreadsSetting
  Require ($script:Settings.LiveThreads -eq 8) "index 5 -> $($script:Settings.LiveThreads)"
  $cmbLiveThreads.SelectedIndex=9;Set-LiveThreadsSetting
  Require ($script:Settings.LiveThreads -eq 12) "index 9 -> $($script:Settings.LiveThreads)"
  $cmbLiveThreads.SelectedIndex=0;Set-LiveThreadsSetting
  Require ($script:Settings.LiveThreads -eq 0) "Automatic -> $($script:Settings.LiveThreads)"
  Require ($source -match '\$cmbLiveThreads\.Add_SelectedIndexChanged\(\{\s*Set-LiveThreadsSetting') 'the threads combo is not saved on change'
 }finally{$script:Settings=$saved}
}

Check 'the banner settings action opens the Live engine section' {
 $script:t17Section=$null
 function Show-SettingsPanel { param([string]$Section='') $script:t17Section=$Section }
 $savedMode=$script:bannerMode;$savedAction=$script:bannerAction
 try{
  $script:bannerMode='lag';$script:bannerAction='settings'
  Invoke-BannerAction
  Require ($script:t17Section -eq 'engine') "opened [$($script:t17Section)]"
 }finally{$script:bannerMode=$savedMode;$script:bannerAction=$savedAction}
}

# ---- Task 24: cloud key storage and the Live engine settings ----
$script:t24Notice=@('The meeting audio is sent to Soniox over the internet.','About $0.12 per hour, billed to your own Soniox account.',
 'Ask the people in the meeting for permission.','Soniox says real-time audio is not stored and not used for training. See their terms.') -join "`r`n"
function Reset-CloudKeyFixture{
 [void][CloudKey.KeyStore]::Delete($script:CloudKeyPath)
 $txtCloudKey.Text='';$lblCloudKeyStatus.Text='';$script:liveEngineChoice='local';$script:recordingSessionActive=$false
 $rdoEngineLocal.Checked=$true;$rdoEngineCloud.Checked=$false
 $script:PromptLog=New-Object Collections.ArrayList;$script:PromptAnswers=@{}
}
Check 'DPAPI round-trip and the file never contains the key' {
 $p=Join-Path $fixture 'dpapi\sub folder\cloud-key.bin'
 [CloudKey.KeyStore]::Save($p,'sk-test-ABC123')
 Require ([IO.File]::Exists($p)) 'no key file'
 Require ([CloudKey.KeyStore]::Exists($p)) 'Exists is false after Save'
 $raw=[Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($p))
 foreach($form in @([Text.Encoding]::ASCII,[Text.Encoding]::Unicode)){
  $needle=[Text.Encoding]::GetEncoding(28591).GetString($form.GetBytes('sk-test-ABC123'))
  Require (-not $raw.Contains($needle)) "the file holds the key as $($form.EncodingName)"
 }
 Require ([CloudKey.KeyStore]::Load($p) -ceq 'sk-test-ABC123') 'Load did not give the key back'
 [CloudKey.KeyStore]::Save($p,'sk-test-XYZ789')
 Require ([CloudKey.KeyStore]::Load($p) -ceq 'sk-test-XYZ789') 'a second Save did not replace the key'
 Require (@(Get-ChildItem -LiteralPath (Split-Path $p) -File).Count -eq 1) ('leftover files: '+((Get-ChildItem -LiteralPath (Split-Path $p) -File|ForEach-Object Name) -join ','))
 [IO.File]::WriteAllBytes(($p+'.bad'),[byte[]](1,2,3,4))
 Require ($null -eq [CloudKey.KeyStore]::Load($p+'.bad')) 'an undecryptable file did not load as null'
 Require ([CloudKey.KeyStore]::Delete($p)) 'Delete returned false'
 Require ($null -eq [CloudKey.KeyStore]::Load($p) -and -not [CloudKey.KeyStore]::Exists($p)) 'the key is still there after Delete'
 Require ($null -eq [CloudKey.KeyStore]::Load((Join-Path $fixture 'dpapi\missing.bin'))) 'a missing file did not load as null'
}
Check 'engine choice resets to Local at start' {
 $a=$source.IndexOf('#  STATE');$b=$source.IndexOf('#  SMALL HELPERS',$a)
 Require ($a -gt 0 -and $b -gt $a) 'STATE not found'
 Require ($source.Substring($a,$b-$a).Contains("`$script:liveEngineChoice = 'local'")) 'STATE does not set the choice to local'
 Require ($source.Substring($a,$b-$a).Contains("`$script:CloudKeyPath = Join-Path `$env:LOCALAPPDATA 'AITranscriberStudio\cloud-key.bin'")) 'STATE has no cloud key path'
 $d=[regex]::Match($source,'\$script:Settings = @\{[\s\S]*?\n\}')
 Require ($d.Success) 'settings defaults not found'
 Require (-not ($d.Value -match '(?i)\b\w*engine\w*\s*=')) 'the settings defaults hold an engine key'
 Require ($d.Value -match 'CloudNoticeAccepted = \$false') 'CloudNoticeAccepted is not a settings default'
 $set=[regex]::Matches($source,"\`$script:liveEngineChoice\s*=\s*'cloud'")
 Require ($set.Count -eq 1) "cloud assignments: $($set.Count)"
 $fn=$functions|Where-Object Name -eq 'Set-EngineChoice'|Select-Object -First 1
 Require ($null -ne $fn -and $set[0].Index -gt $fn.Extent.StartOffset -and $set[0].Index -lt $fn.Extent.EndOffset) 'the cloud assignment is not inside Set-EngineChoice'
 Require ($source.Contains("`$rdoEngineLocal.Checked = `$true")) 'the Local radio is not checked at start'
}
Check 'turning cloud on needs a key and the notice' {
 $savedSettings=$script:Settings
 try{
  Reset-CloudKeyFixture
  $script:Settings=@{CloudNoticeAccepted=$false}
  Require ((Set-EngineChoice -Choice 'cloud') -eq 'local') 'no key: not local'
  Require ($lblCloudKeyStatus.Text -ceq 'Enter a Soniox API key first.') "no key status [$($lblCloudKeyStatus.Text)]"
  Require ($script:liveEngineChoice -eq 'local' -and $rdoEngineLocal.Checked -and -not $rdoEngineCloud.Checked) 'no key: the radios moved'
  Require ($script:PromptLog.Count -eq 0) 'no key: the notice was asked'
  $txtCloudKey.Text='sk-test-typed1';$script:PromptAnswers=@{'cloud-notice'='Decline'}
  Require ((Set-EngineChoice -Choice 'cloud') -eq 'local') 'Decline: not local'
  Require ($script:PromptLog -contains 'cloud-notice') 'Decline: no notice'
  Require (-not $script:Settings.CloudNoticeAccepted -and $script:liveEngineChoice -eq 'local' -and $rdoEngineLocal.Checked) 'Decline changed the choice'
  Require ($txtCloudKey.Text -eq '' -and [CloudKey.KeyStore]::Load($script:CloudKeyPath) -ceq 'sk-test-typed1') 'the typed key was not saved and cleared'
  Require ($lblCloudKeyStatus.Text -ceq 'Key Saved') "status after save [$($lblCloudKeyStatus.Text)]"
  $script:PromptAnswers=@{'cloud-notice'='Accept'}
  Require ((Set-EngineChoice -Choice 'cloud') -eq 'cloud') 'Accept: not cloud'
  Require ($script:Settings.CloudNoticeAccepted -eq $true) 'CloudNoticeAccepted not set'
  Require ($script:liveEngineChoice -eq 'cloud' -and $rdoEngineCloud.Checked -and -not $rdoEngineLocal.Checked) 'Accept: the radios do not show Cloud'
  $saved=Get-Content -LiteralPath $SettingsPath -Raw|ConvertFrom-Json
  Require ($saved.CloudNoticeAccepted -eq $true) 'the accepted notice was not exported'
  Require (-not (Get-Content -LiteralPath $SettingsPath -Raw).Contains('sk-test')) 'settings.json holds the key'
  Require ([CloudKey.KeyStore]::Load($script:CloudKeyPath) -ceq 'sk-test-typed1') 'the key is not at CloudKeyPath'
  $n=@($script:PromptLog|Where-Object{$_ -eq 'cloud-notice'}).Count
  Require ((Set-EngineChoice -Choice 'local') -eq 'local' -and $rdoEngineLocal.Checked) 'back to local failed'
  Require ((Set-EngineChoice -Choice 'cloud') -eq 'cloud') 'second enable: not cloud'
  Require (@($script:PromptLog|Where-Object{$_ -eq 'cloud-notice'}).Count -eq $n) 'the notice was asked a second time'
  # Never from Local to Cloud while a recording runs.
  [void](Set-EngineChoice -Choice 'local');$script:recordingSessionActive=$true
  Require ((Set-EngineChoice -Choice 'cloud') -eq 'local' -and $script:liveEngineChoice -eq 'local') 'cloud turned on during a recording'
 }finally{$script:Settings=$savedSettings;Reset-CloudKeyFixture}
}
Check 'cloud notice text is exact' {
 Require ((Get-CloudNoticeText) -ceq $script:t24Notice) "notice [$(Get-CloudNoticeText)]"
 $fn=$functions|Where-Object Name -eq 'Set-EngineChoice'|Select-Object -First 1
 Require ($fn.Extent.Text -match "Show-AppPrompt -Id 'cloud-notice' -Text \(Get-CloudNoticeText\) -Buttons @\('Accept', 'Decline'\)") 'Set-EngineChoice does not ask the notice with Accept / Decline'
}
Check 'Delete key removes the key' {
 try{
  Reset-CloudKeyFixture
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-del')
  $script:liveEngineChoice='cloud';$rdoEngineCloud.Checked=$true;$rdoEngineLocal.Checked=$false;$txtCloudKey.Text='sk-test-typed'
  Remove-CloudKey
  Require (-not [IO.File]::Exists($script:CloudKeyPath) -and -not (Get-CloudKeyPresent)) 'the key file is still there'
  Require ($script:liveEngineChoice -eq 'local' -and $rdoEngineLocal.Checked -and -not $rdoEngineCloud.Checked) 'the choice is not local'
  Require ($lblCloudKeyStatus.Text -ceq 'No Key') "status [$($lblCloudKeyStatus.Text)]"
  Require ($txtCloudKey.Text -eq '') 'the typed key is still in the field'
 }finally{Reset-CloudKeyFixture}
}
Check 'Test key reports the plain message' {
 if(-not ('RejectingSoniox' -as [type])){
  Add-Type -TypeDefinition @'
using System;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Threading;
// A Soniox stand-in on 127.0.0.1 that answers every upgrade request with one HTTP status (Test-CloudEngine's RejectCode).
public sealed class RejectingSoniox : IDisposable
{
    readonly HttpListener _l = new HttpListener();
    public readonly int Port; public readonly int Code; public int Requests;
    public RejectingSoniox(int code)
    {
        Code = code;
        TcpListener t = new TcpListener(IPAddress.Loopback, 0); t.Start(); Port = ((IPEndPoint)t.LocalEndpoint).Port; t.Stop();
        _l.Prefixes.Add("http://127.0.0.1:" + Port.ToString(CultureInfo.InvariantCulture) + "/");
        _l.Start();
        Thread th = new Thread(Loop); th.IsBackground = true; th.Start();
    }
    public string Url { get { return "ws://127.0.0.1:" + Port.ToString(CultureInfo.InvariantCulture) + "/transcribe-websocket"; } }
    void Loop()
    {
        while (true)
        {
            HttpListenerContext c;
            try { c = _l.GetContext(); } catch (Exception) { return; }
            try { Interlocked.Increment(ref Requests); c.Response.StatusCode = Code; c.Response.Close(); } catch (Exception) { }
        }
    }
    public void Dispose() { try { _l.Close(); } catch (Exception) { } }
}
'@
 }
 $f=New-Object RejectingSoniox 401
 try{
  Reset-CloudKeyFixture
  $script:CloudEndpointOverride=$null
  Require ((Get-CloudEndpoint) -ceq (New-Object AudioEngine.CloudOptions).Endpoint) "default endpoint [$(Get-CloudEndpoint)]"
  $script:CloudEndpointOverride=$f.Url
  Require ((Get-CloudEndpoint) -ceq $f.Url) 'the override is not used'
  $txtCloudKey.Text='sk-test-probe401'
  Invoke-CloudKeyTest
  Require ($null -ne $script:cloudProbe -and $cloudProbeTimer.Enabled) 'the probe did not start the timer'
  $sw=[Diagnostics.Stopwatch]::StartNew()
  while($null -ne $script:cloudProbe -and $sw.ElapsedMilliseconds -lt 15000){Step-CloudKeyTest;Start-Sleep -Milliseconds 50}
  Require ($null -eq $script:cloudProbe -and -not $cloudProbeTimer.Enabled) 'the probe did not finish'
  Require ($lblCloudKeyStatus.Text -ceq 'The Soniox key is wrong or expired.') "status [$($lblCloudKeyStatus.Text)]"
  Require ($f.Requests -ge 1) 'the fake got no request'
  Require ($txtCloudKey.Text -ceq 'sk-test-probe401') 'Test changed the field'
  Require (-not [IO.File]::Exists($script:CloudKeyPath)) 'Test saved the key'
  # With the field empty, the saved key is the one tested.
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-saved');$txtCloudKey.Text=''
  Invoke-CloudKeyTest
  $sw.Restart()
  while($null -ne $script:cloudProbe -and $sw.ElapsedMilliseconds -lt 15000){Step-CloudKeyTest;Start-Sleep -Milliseconds 50}
  Require ($lblCloudKeyStatus.Text -ceq 'The Soniox key is wrong or expired.' -and $f.Requests -ge 2) "saved-key status [$($lblCloudKeyStatus.Text)] requests $($f.Requests)"
  # No key anywhere: the plain message, no request.
  [void][CloudKey.KeyStore]::Delete($script:CloudKeyPath);$before=$f.Requests
  Invoke-CloudKeyTest;Step-CloudKeyTest
  Require ($lblCloudKeyStatus.Text -ceq 'Enter a Soniox API key first.' -and $f.Requests -eq $before) "no-key status [$($lblCloudKeyStatus.Text)]"
 }finally{$f.Dispose();$script:CloudEndpointOverride=$null;$script:cloudProbe=$null;$cloudProbeTimer.Stop();Reset-CloudKeyFixture}
}
Check 'a typed key that Test says works is saved' {
 $f=New-Object RejectingSoniox 401
 try{
  # Cloud is already selected (the radio cannot fire again) with an old saved key.
  Reset-CloudKeyFixture
  $script:CloudEndpointOverride=$f.Url
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-old-A')
  $script:liveEngineChoice='cloud';$rdoEngineCloud.Checked=$true;$rdoEngineLocal.Checked=$false
  $txtCloudKey.Text='sk-test-new-B'
  Invoke-CloudKeyTest
  Require ($txtCloudKey.ReadOnly) 'the field can change while its key is tested'
  # The probe answers that the key works.
  $p=New-Object AudioEngine.CloudProbe;$p.Ok=$true;$p.Code=0;$p.Message=[AudioEngine.CloudTranscriber]::ProbeOkText;$p.Done=$true
  $script:cloudProbe=$p
  Step-CloudKeyTest
  Require ([CloudKey.KeyStore]::Load($script:CloudKeyPath) -ceq 'sk-test-new-B') 'the tested key was not saved'
  Require ($txtCloudKey.Text -eq '' -and -not $txtCloudKey.ReadOnly) "field [$($txtCloudKey.Text.Length) chars] read-only $($txtCloudKey.ReadOnly)"
  Require ($lblCloudKeyStatus.Text -ceq 'The key works. Key saved.') "status [$($lblCloudKeyStatus.Text)]"
  Require ($script:liveEngineChoice -eq 'cloud') 'the choice moved'
  # A key the probe refuses stays in the field and is not saved.
  $txtCloudKey.Text='sk-test-bad-C'
  Invoke-CloudKeyTest
  $p=New-Object AudioEngine.CloudProbe;$p.Ok=$false;$p.Code=401;$p.Message='The Soniox key is wrong or expired.';$p.Done=$true
  $script:cloudProbe=$p
  Step-CloudKeyTest
  Require ([CloudKey.KeyStore]::Load($script:CloudKeyPath) -ceq 'sk-test-new-B') 'a refused key was saved'
  Require ($txtCloudKey.Text -ceq 'sk-test-bad-C' -and -not $txtCloudKey.ReadOnly) 'a refused key left the field or kept it read-only'
  Require ($lblCloudKeyStatus.Text -ceq 'The Soniox key is wrong or expired.') "refused status [$($lblCloudKeyStatus.Text)]"
  # Delete key during a test: the late answer neither saves nor replaces 'No Key'.
  $txtCloudKey.Text='sk-test-late-D'
  Invoke-CloudKeyTest
  Remove-CloudKey
  Require ($null -eq $script:cloudProbe -and -not $cloudProbeTimer.Enabled -and $btnCloudKeyTest.Enabled -and -not $txtCloudKey.ReadOnly) 'Delete key did not end the running test'
  Step-CloudKeyTest
  Require ($lblCloudKeyStatus.Text -ceq 'No Key' -and -not [IO.File]::Exists($script:CloudKeyPath)) "after Delete key: status [$($lblCloudKeyStatus.Text)]"
 }finally{$f.Dispose();$script:CloudEndpointOverride=$null;$script:cloudProbe=$null;$cloudProbeTimer.Stop();$txtCloudKey.ReadOnly=$false;$btnCloudKeyTest.Enabled=$true;Reset-CloudKeyFixture}
}
Check 'the key field accepts paste and refuses copy' {
 Use-ClipboardGuard {
  $box=New-Object Windows.Forms.TextBox
  $savedBox=$txtCloudKey;$savedShow=$btnCloudKeyShow.Text
  try{
   Initialize-CloudKeyBox $box
   Require ($box.UseSystemPasswordChar -and $box.ShortcutsEnabled) "masked $($box.UseSystemPasswordChar) shortcuts $($box.ShortcutsEnabled)"
   [Windows.Forms.Clipboard]::SetText('sk-paste-1')
   $box.Paste()
   Require ($box.Text -ceq 'sk-paste-1') "pasted [$($box.Text)]"
   [Windows.Forms.Clipboard]::SetText('x')
   $box.SelectAll();$box.Copy()
   Require ([Windows.Forms.Clipboard]::GetText() -ceq 'x') 'a masked key was copied'
   $box.SelectAll();$box.Cut()
   Require ([Windows.Forms.Clipboard]::GetText() -ceq 'x' -and $box.Text -ceq 'sk-paste-1') 'a masked key was cut'
   $K=[Windows.Forms.Keys]
   foreach($k in @(($K::Control -bor $K::C),($K::Control -bor $K::X),($K::Control -bor $K::Insert),($K::Shift -bor $K::Delete))){
    Require (Test-CloudKeyCopyKey $k) "not a copy key: $k"
   }
   foreach($k in @(($K::Control -bor $K::V),($K::Shift -bor $K::Insert),$K::C,$K::Delete,($K::Control -bor $K::A))){
    Require (-not (Test-CloudKeyCopyKey $k)) "a copy key: $k"
   }
   $txtCloudKey=$box;$btnCloudKeyShow.Text='Show'
   Switch-CloudKeyShown
   Require (-not $box.UseSystemPasswordChar -and $btnCloudKeyShow.Text -ceq 'Hide') "shown: masked $($box.UseSystemPasswordChar) button [$($btnCloudKeyShow.Text)]"
   Require ($null -ne $box.ContextMenu -and $box.ContextMenu.MenuItems.Count -eq 0) 'the shown key has a context menu with items'
   Switch-CloudKeyShown
   Require ($box.UseSystemPasswordChar -and $btnCloudKeyShow.Text -ceq 'Show' -and $null -eq $box.ContextMenu) "hidden again: masked $($box.UseSystemPasswordChar) button [$($btnCloudKeyShow.Text)]"
  }finally{$txtCloudKey=$savedBox;$btnCloudKeyShow.Text=$savedShow;$box.Dispose()}
 }
 Require ($source -match '\$txtCloudKey = New-AppText[^\r\n]*\r?\nInitialize-CloudKeyBox \$txtCloudKey') 'the shell key field is not set up by Initialize-CloudKeyBox'
 $fn=$functions|Where-Object Name -eq 'Initialize-CloudKeyBox'|Select-Object -First 1
 Require ($fn.Extent.Text -match 'SuppressKeyPress = \$true' -and $fn.Extent.Text.Contains('Test-CloudKeyCopyKey $e.KeyData')) 'the key field does not suppress copy keys'
}
Check 'the cloud controls are read-only while recording' {
 $cmbLiveModel=New-Object Windows.Forms.ComboBox
 $ctls=@($rdoEngineLocal,$rdoEngineCloud,$txtCloudKey,$btnCloudKeyShow,$btnCloudKeyTest,$btnCloudKeyDelete)
 try{
  foreach($c in $ctls){$c.Enabled=$true}
  $script:recordingSessionActive=$false
  Set-EngineSectionLocked $true
  foreach($c in $ctls){Require ($c.Enabled -eq $false) "still enabled while recording: $($c.GetType().Name) [$($c.Text)]"}
  $script:recordingSessionActive=$false
  Exit-RecordStop
  foreach($c in $ctls){Require ($c.Enabled) "still disabled after Stop: $($c.GetType().Name) [$($c.Text)]"}
 }finally{foreach($c in $ctls){$c.Enabled=$true};$script:recordingSessionActive=$false;$script:finalPassHold=$false}
}
Check 'the banner offers Settings only when a key is saved' {
 $savedModel=$script:liveModel;$savedCatalog=$script:ModelCatalog;$savedEngine=$script:liveEngine
 try{
  Reset-CloudKeyFixture;Hide-Banner
  $script:liveModel=$model;$script:ModelCatalog=@($model);$script:liveEngine='server';$script:liveTranscriber=$null
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-banner')
  $want=(Get-LagBannerText -Lag 20 -ModelRank 2 -SmallInstalled $true -CloudKeyPresent $true).ButtonText
  Require ($want) 'no button text for the cloud suggestion'
  $script:lagWarning=$null
  Step-LagWarning -Lag 20 -NowMs 0;Step-LagWarning -Lag 20 -NowMs 21000
  Require ($script:bannerMode -eq 'lag' -and $script:bannerAction -eq 'settings') "with a key: mode [$($script:bannerMode)] action [$($script:bannerAction)]"
  Require ($btnBannerAction.Text -ceq $want -and $btnBannerAction.Visible) "with a key: button [$($btnBannerAction.Text)]"
  Hide-Banner
  Remove-CloudKey
  $script:lagWarning=$null
  Step-LagWarning -Lag 20 -NowMs 0;Step-LagWarning -Lag 20 -NowMs 21000
  Require ($script:bannerMode -eq 'lag' -and $script:bannerAction -eq '') "after Delete key: action [$($script:bannerAction)]"
  Require ($btnBannerAction.Text -eq '' -and -not $btnBannerAction.Visible) "after Delete key: button [$($btnBannerAction.Text)]"
 }finally{Hide-Banner;$script:lagWarning=$null;$script:liveModel=$savedModel;$script:ModelCatalog=$savedCatalog;$script:liveEngine=$savedEngine;$script:livePendingNotes=@();Reset-CloudKeyFixture}
}
Check 'cloud notice fits at every scale' {
 Assert-PromptFits @(@{Text=(Get-CloudNoticeText);Buttons=@('Accept','Decline');Link='Soniox Terms of Service'})
}
Check 'the Soniox terms link is the only soniox.com web page' {
 $urls=[regex]::Matches($source,'https?://[^''"\s]*soniox\.com[^''"\s]*')
 Require ($urls.Count -eq 1 -and $urls[0].Value -ceq 'https://soniox.com/policies/terms-of-service') ('urls: '+(($urls|ForEach-Object Value) -join ' '))
 $line=$source.Substring($source.LastIndexOf("`n",$urls[0].Index)+1);$line=$line.Substring(0,$line.IndexOf("`n"))
 Require ($line.Trim() -ceq "`$script:SonioxTermsUrl = 'https://soniox.com/policies/terms-of-service'") "terms line [$line]"
 Require ($source.Contains('$lnkCloudTerms.Add_LinkClicked({ try { Open-AppLink $script:SonioxTermsUrl } catch { } })')) 'the Settings link does not open the terms constant'
 Require (([regex]::Matches($source,'stt-rt\.soniox\.com')).Count -eq 1) 'the Soniox host is named more than once'
}
# Residual cloud M2 (spec 5.3): the first-enable notice comes with a link to Soniox's terms. The link
# opens them in the browser and the notice stays open, not accepted; nothing opens them unasked.
Check 'the cloud notice opens the Soniox terms without closing or accepting' {
 $script:SonioxTermsUrl=[regex]::Match($source,"\`$script:SonioxTermsUrl = '([^']+)'").Groups[1].Value   # the app sets it in the shell range
 $fn=$functions|Where-Object Name -eq 'Set-EngineChoice'|Select-Object -First 1
 Require ($fn.Extent.Text.Contains("Show-AppPrompt -Id 'cloud-notice' -Text (Get-CloudNoticeText) -Buttons @('Accept', 'Decline') -LinkText 'Soniox Terms of Service' -LinkUrl `$script:SonioxTermsUrl")) 'the notice does not carry the terms link'
 foreach($m in [regex]::Matches($source,'Open-AppLink\b')){
  $ls=$source.LastIndexOf("`n",$m.Index)+1;$line=$source.Substring($ls,$source.IndexOf("`n",$m.Index)-$ls)
  Require ($line.Contains('function Open-AppLink') -or $line.Contains('.Add_LinkClicked(')) "Open-AppLink outside a link click [$line]"
 }
 $origOpen=${function:Open-AppLink}
 $script:t5Opened=New-Object Collections.ArrayList
 function script:Open-AppLink{param([string]$Url)[void]$script:t5Opened.Add($Url)}
 $FontUI=New-Object Drawing.Font('Segoe UI',9)
 $f=New-AppPromptForm -Text (Get-CloudNoticeText) -Buttons @('Accept','Decline') -LinkText 'Soniox Terms of Service' -LinkUrl $script:SonioxTermsUrl
 $tm=New-Object Windows.Forms.Timer;$tm.Interval=100
 try{
  $f.StartPosition='Manual';$f.Location=[Drawing.Point]::new(-4000,-4000)
  $lnk=@($f.Controls|Where-Object{$_ -is [Windows.Forms.LinkLabel]})[0]
  Require ($null -ne $lnk -and $lnk.Text -ceq 'Soniox Terms of Service') 'no terms link in the notice'
  $script:t5Step=0;$script:t5AfterClick=$null
  $tm.Add_Tick({
   $script:t5Step++
   if($script:t5Step -eq 1){
    # A real click on the link: LinkLabel raises LinkClicked from OnLinkClicked.
    [Windows.Forms.LinkLabel].GetMethod('OnLinkClicked',[Reflection.BindingFlags]'NonPublic,Instance').Invoke($lnk,@([Windows.Forms.LinkLabelLinkClickedEventArgs]::new($lnk.Links[0])))
   }elseif($script:t5Step -eq 2){
    $script:t5AfterClick=@{Visible=$f.Visible;Tag=$f.Tag;Result=$f.DialogResult}
    (@($f.Controls|Where-Object{$_ -is [Windows.Forms.Button] -and $_.Text -eq 'Decline'})[0]).PerformClick()
   }elseif($script:t5Step -gt 50){$f.Close()}
  })
  $tm.Start()
  [void]$f.ShowDialog()
  $tm.Stop()
  Require ($script:t5Opened.Count -eq 1 -and $script:t5Opened[0] -ceq 'https://soniox.com/policies/terms-of-service') "opened [$($script:t5Opened -join ' ')]"
  Require ($null -ne $script:t5AfterClick -and $script:t5AfterClick.Visible -and $null -eq $script:t5AfterClick.Tag -and $script:t5AfterClick.Result -eq 'None') 'the link closed or answered the notice'
  Require ($f.Tag -ceq 'Decline') "the answer after the link [$($f.Tag)]"
  # A preset answer (the harness) still answers without a window, with the link passed through.
  $script:PromptAnswers=@{'cloud-notice'='Accept'};$script:PromptLog=New-Object Collections.ArrayList
  Require ((Show-AppPrompt -Id 'cloud-notice' -Text 'x' -Buttons @('Accept','Decline') -LinkText 'Soniox Terms of Service' -LinkUrl $script:SonioxTermsUrl) -ceq 'Accept') 'a preset answer with a link'
  Require ($script:t5Opened.Count -eq 1) 'the terms opened without a click'
 }finally{$tm.Dispose();$f.Dispose();$script:PromptAnswers=$null;Set-Item -Path function:script:Open-AppLink -Value $origOpen}
}

Check 'meters and the mic monitor run while Settings or Live shows' {
 Require ($source.Contains('if (-not ($pnlSettings.Visible -or $pnlLive.Visible)) { return }')) 'the meter timer is not gated on Settings or Live'
 $fn=$functions|Where-Object Name -eq 'Sync-MicMonitor'|Select-Object -First 1
 Require ($fn.Extent.Text.Contains('($pnlSettings.Visible -or $pnlLive.Visible)')) 'Sync-MicMonitor is not gated on Settings or Live'
 Require ($source -match '\$pnlSettings\.Add_VisibleChanged\(\{[^}]*Sync-MicMonitor') 'showing Settings does not start the mic monitor'
}
Check 'level dots follow the meters' {
 $picLevels.Tag=$null
 Update-LevelDots -Sys 0.5 -Mic 0
 $t=@($picLevels.Tag)
 Require ($t.Count -eq 2 -and $t[0] -eq 0.5 -and $t[1] -eq 0) "Tag [$($t -join ',')]"
 Update-LevelDots -Sys 0 -Mic 0.25
 $t=@($picLevels.Tag)
 Require ($t[0] -eq 0 -and $t[1] -eq 0.25) "Tag after the second tick [$($t -join ',')]"
 # The meter timer gives the dots the very values it gives the two meters (the peaks are taken once).
 $a=$source.IndexOf('$vuTimer.Add_Tick(');$b=$source.IndexOf('#  LIVE CHUNK TRANSCRIPTION')
 Require ($a -gt 0 -and $b -gt $a) 'meter timer not found'
 $tick=$source.Substring($a,$b-$a)
 Require ($tick -match 'Set-VuLevel -Meter \$vuSys -Value \$sysLevel\b') 'the system meter does not take $sysLevel'
 Require ($tick -match 'Set-VuLevel -Meter \$vuMic -Value \$micLevel\b') 'the mic meter does not take $micLevel'
 Require ($tick -match 'Update-LevelDots -Sys \$sysLevel -Mic \$micLevel') 'the meter timer does not feed the level dots'
}
# ---- Live v2 Task 20: selection-safe transcript, stable prefix, line selection (spec 5.1.7, 5.4, 5.6 C) ----
# A feed box of a known size on its own form; the earlier sections' box comes back at the end.
$feedBoxSaved=$txtLiveFeed
$feedForm=New-Object Windows.Forms.Form;$feedForm.ClientSize=New-Object Drawing.Size(520,160)
$txtLiveFeed=New-Object Windows.Forms.RichTextBox;$txtLiveFeed.ReadOnly=$true;$txtLiveFeed.DetectUrls=$false;$txtLiveFeed.ForeColor=$Theme.Ink
$txtLiveFeed.Font=New-Object Drawing.Font('Consolas',9);$txtLiveFeed.Bounds=New-Object Drawing.Rectangle(0,0,500,150)
$feedForm.Controls.Add($txtLiveFeed);$null=$txtLiveFeed.Handle;$txtLiveFeed.Add_SelectionChanged({Update-FeedSelection})   # as the shell wires it
# Lines at 14:21:01, 14:21:07, 14:21:13, ... ('line 1', 'line 2', ...), one every 6 s.
function Add-FeedTestLine($s,[int]$k,[string]$text=''){
 $x=New-Object AudioEngine.LiveLine;$sec=1+6*$k;$x.StartSample=[long]$sec*16000;$x.WallClock=$s.Info.StartLocal.AddSeconds($sec)
 $x.Text=$(if($text){$text}else{'line '+($k+1)});$x.Lang='tl';$s.Commit($x)
}
function New-FeedStore([string]$name,[int]$count){
 $d=Join-Path $fixture $name
 $i=New-Object AudioEngine.LiveSessionInfo;$i.StartLocal=[datetime]'2026-12-11 14:21:00';$i.Model='small';$i.LanguageLabel='Taglish (tl)';$i.Engine='whisper-server';$i.MasterWav='';$i.FinalTranscript=''
 $s=New-Object AudioEngine.LiveStore($d,$i,(Join-Path $fixture "$name-ptr\current-session.json"))
 for($k=0;$k -lt $count;$k++){Add-FeedTestLine $s $k}
 $script:liveStore=$s;$script:liveSessionDir=$d;$script:liveLatestSnapshot='';$script:liveEngine='server';$script:liveEngineState='ready'
 $txtLiveFeed.Clear();Reset-LiveFeed
 $s
}
function Get-FeedLineStart([int]$n){$t=$txtLiveFeed.Text;$at=0;for($k=0;$k -lt $n;$k++){$at=$t.IndexOf("`n",$at)+1};$at}
function Get-FeedChar([int]$at){$txtLiveFeed.Select($at,1);[pscustomobject]@{Color=$txtLiveFeed.SelectionColor.ToArgb();Italic=[bool]$txtLiveFeed.SelectionFont.Italic;Char=$txtLiveFeed.SelectedText}}
function Get-FeedTopChar{$txtLiveFeed.GetCharIndexFromPosition((New-Object Drawing.Point(0,0)))}
function Test-FeedLastVisible{$p=$txtLiveFeed.GetPositionFromCharIndex($txtLiveFeed.TextLength-1);($p.Y -ge 0 -and $p.Y -lt $txtLiveFeed.ClientSize.Height)}

Check 'selection survives partial updates' {
 $s=New-CopyStore 'feed-sel'
 $txtLiveFeed.Clear();Reset-LiveFeed;Update-LiveFeed -Force
 $a=Get-FeedLineStart 2;$len=(Get-FeedLineStart 3)-1-$a
 $txtLiveFeed.Select($a,$len)
 foreach($p in @('ang','ang budget','ang budget natin','ang budget natin ay','ang budget natin ay okay')){
  $s.SetPartial($p);Update-LiveFeed -Force
  Require ($txtLiveFeed.Text.EndsWith($p)) "partial [$p] not rendered last"
  Require ($txtLiveFeed.SelectionStart -eq $a -and $txtLiveFeed.SelectionLength -eq $len) "selection moved to $($txtLiveFeed.SelectionStart),$($txtLiveFeed.SelectionLength) (was $a,$len) at [$p]"
 }
}
Check 'an upward selection keeps its direction across feed updates' {
 if(-not ('FeedSelDir' -as [type])){
  Add-Type -TypeDefinition @'
using System;
using System.Reflection;
using System.Runtime.InteropServices;
// Test-only: sets a directed RichEdit selection (EM_SETSEL anchor, active) and reads the TOM selection flags.
public static class FeedSelDir
{
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, out IntPtr l);
    public static void Set(IntPtr h, int anchor, int active) { SendMessage(h, 0xB1, new IntPtr(anchor), new IntPtr(active)); }
    // 1 = the start is the active end (tomSelStartActive), 0 = the end is, -1 = unreadable.
    public static int StartActive(IntPtr h)
    {
        IntPtr ole; SendMessage(h, 0x400 + 60, IntPtr.Zero, out ole);
        if (ole == IntPtr.Zero) return -1;
        try
        {
            Guid iid = new Guid("8CC497C0-A1DF-11CE-8098-00AA0047BE5D"); IntPtr pd;
            if (Marshal.QueryInterface(ole, ref iid, out pd) != 0) return -1;
            try
            {
                object doc = Marshal.GetObjectForIUnknown(pd);
                object sel = doc.GetType().InvokeMember("Selection", BindingFlags.GetProperty, null, doc, null);
                int f = (int)sel.GetType().InvokeMember("Flags", BindingFlags.GetProperty, null, sel, null);
                Marshal.ReleaseComObject(sel); Marshal.ReleaseComObject(doc);
                return (f & 1) != 0 ? 1 : 0;
            }
            finally { Marshal.Release(pd); }
        }
        finally { Marshal.Release(ole); }
    }
}
'@
 }
 $s=New-CopyStore 'feed-seldir'
 $txtLiveFeed.Clear();Reset-LiveFeed;Update-LiveFeed -Force
 $h=$txtLiveFeed.Handle
 $a=Get-FeedLineStart 1;$b=(Get-FeedLineStart 3)-1
 # An upward drag: the anchor at the bottom, the active end at the top.
 [FeedSelDir]::Set($h,$b,$a)
 Require ([FeedSelDir]::StartActive($h) -eq 1) "the test selection is not upward: $([FeedSelDir]::StartActive($h))"
 foreach($p in @('ang','ang budget','ang budget natin')){
  $s.SetPartial($p);Update-LiveFeed -Force
  Require ($txtLiveFeed.SelectionStart -eq $a -and $txtLiveFeed.SelectionLength -eq ($b-$a)) "selection moved to $($txtLiveFeed.SelectionStart),$($txtLiveFeed.SelectionLength) (was $a,$($b-$a)) at [$p]"
  Require ([FeedSelDir]::StartActive($h) -eq 1) "the upward selection turned downward at [$p]"
 }
 # A downward selection stays downward.
 [FeedSelDir]::Set($h,$a,$b)
 $s.SetPartial('ang budget natin ay');Update-LiveFeed -Force
 Require ($txtLiveFeed.SelectionStart -eq $a -and $txtLiveFeed.SelectionLength -eq ($b-$a) -and [FeedSelDir]::StartActive($h) -eq 0) 'a downward selection changed'
}
Check 'scrolled up: no auto-scroll and New lines shows' {
 $s=New-FeedStore 'feed-scroll' 60
 Update-LiveFeed -Force
 Require (Test-FeedLastVisible) 'the first render did not follow the end'
 Require (-not $btnNewLines.Visible) 'New lines shows while at the bottom'
 [ScreenTools.FeedNative]::SetScrollPos($txtLiveFeed.Handle,0,0)
 $top=Get-FeedTopChar
 Require ($top -eq 0 -and -not (Test-FeedLastVisible)) "not scrolled to the top: $top"
 Add-FeedTestLine $s 60;Update-LiveFeed -Force
 Require ((Get-FeedTopChar) -eq $top) "the view moved: top char $(Get-FeedTopChar), was $top"
 Require ($btnNewLines.Visible) 'New lines does not show'
 Require ($source.Contains("([string][char]0x2193 + ' New Lines')")) 'New lines text'
 $s.SetPartial('may bago');Update-LiveFeed -Force
 Require ((Get-FeedTopChar) -eq $top) 'a partial update moved the view'
 $btnNewLines.PerformClick()
 Require (-not $btnNewLines.Visible) 'New lines still shows after the click'
 Require (Test-FeedLastVisible) 'the last line is not visible after the click'
 Add-FeedTestLine $s 61;Update-LiveFeed -Force
 Require ((Test-FeedLastVisible) -and -not $btnNewLines.Visible) 'at the bottom again: no auto-scroll or New lines shows'
}
Check 'stable prefix grey, rest light italic' {
 $s=New-FeedStore 'feed-stable' 2
 Update-LiveFeed -Force
 $s.SetPartial('ang budget natin');Update-LiveFeed -Force
 $s.SetPartial('ang budget natin ay okay');Update-LiveFeed -Force
 $t=$txtLiveFeed.Text;$p=$t.LastIndexOf('ang budget natin ay okay')
 Require ($p -gt 0 -and $t.EndsWith('ang budget natin ay okay')) "partial not last [$t]"
 $c=Get-FeedChar $p
 Require ($c.Color -eq $Theme.InkSoft.ToArgb() -and -not $c.Italic) "prefix start colour $($c.Color) italic $($c.Italic)"
 $c=Get-FeedChar ($p+'ang budget nati'.Length)
 Require ($c.Color -eq $Theme.InkSoft.ToArgb() -and -not $c.Italic) "prefix end colour $($c.Color) italic $($c.Italic)"
 $c=Get-FeedChar ($p+'ang budget natin '.Length)
 Require ($c.Char -eq 'a' -and $c.Color -eq $Theme.InkMuted.ToArgb() -and $c.Italic) "[ay] colour $($c.Color) italic $($c.Italic) char [$($c.Char)]"
 # Display only: the store keeps the whole partial for Copy for AI and MCP.
 Require ($s.Partial -ceq 'ang budget natin ay okay') "store partial [$($s.Partial)]"
}
Check 'stable prefix resets at each commit' {
 $s=New-FeedStore 'feed-reset' 1
 Update-LiveFeed -Force
 $s.SetPartial('ang budget natin');Update-LiveFeed -Force
 Add-FeedTestLine $s 1 'ang budget natin ay okay'
 $s.SetPartial('ang bagong usapan');Update-LiveFeed -Force
 $t=$txtLiveFeed.Text;$p=$t.LastIndexOf('ang bagong usapan')
 Require ($p -gt 0 -and $t.EndsWith('ang bagong usapan')) "partial not last [$t]"
 for($k=0;$k -lt 'ang bagong usapan'.Length;$k++){
  $c=Get-FeedChar ($p+$k)
  Require ($c.Color -ne $Theme.InkSoft.ToArgb()) "char $k [$($c.Char)] is the stable grey"
  Require ($c.Color -eq $Theme.InkMuted.ToArgb() -and $c.Italic) "char $k [$($c.Char)] colour $($c.Color) italic $($c.Italic)"
 }
}
Check 'timestamps are muted grey' {
 Use-ClipboardGuard {
  $s=New-FeedStore 'feed-stamp' 1
  Update-LiveFeed -Force
  Require ($txtLiveFeed.Text -ceq '[14:21:01]  line 1') "feed text [$($txtLiveFeed.Text)]"
  $c=Get-FeedChar 1
  Require ($c.Color -eq $Theme.InkMuted.ToArgb() -and -not $c.Italic) "timestamp colour $($c.Color) italic $($c.Italic)"
  $c=Get-FeedChar ($txtLiveFeed.Text.IndexOf('] ')+2)
  Require ($c.Color -eq $Theme.Ink.ToArgb() -and -not $c.Italic) "first char after '] ' colour $($c.Color)"
  $c=Get-FeedChar ($txtLiveFeed.Text.IndexOf('line 1'))
  Require ($c.Color -eq $Theme.Ink.ToArgb() -and -not $c.Italic) "text colour $($c.Color)"
  $txtLiveFeed.Select(3,4)
  $msg=Copy-SelectedText
  Require ([Windows.Forms.Clipboard]::GetText() -ceq '[14:21:01] line 1') "clipboard [$([Windows.Forms.Clipboard]::GetText())] [$msg]"
 }
}
Check 'line selection maps to LiveLines and ignores info lines' {
 $s=New-FeedStore 'feed-map' 0
 Add-Line $txtLiveFeed 'Session Started'
 Add-Line $txtLiveFeed 'Audio: 16 kHz mono'
 foreach($k in 0..2){Add-FeedTestLine $s $k}
 Update-LiveFeed -Force
 $map=@($script:feedLineMap)
 Require (($map -join ',') -eq '-1,-1,0,1,2') "map [$($map -join ',')]"
 Require ($map.Count -eq $txtLiveFeed.Lines.Count) "map $($map.Count) vs lines $($txtLiveFeed.Lines.Count)"
 $a=$txtLiveFeed.Text.IndexOf('Audio')+2;$b=$txtLiveFeed.Text.IndexOf('line 2')+2
 $txtLiveFeed.Select($a,$b-$a);Update-FeedSelection
 $sel=@(Get-FeedSelectionLines)
 Require (($sel -join ',') -eq '0,1') "selection lines [$($sel -join ',')]"
 Require ($pnlSelBar.Visible) 'the selection bar does not show'
 Require ($btnSelAudio.Text -ceq 'Copy Audio of Selection (2 Lines)') "bar audio [$($btnSelAudio.Text)]"
 Require ($btnSelText.Text -ceq 'Copy Text') "bar text [$($btnSelText.Text)]"
 Update-FeedMenu
 Require ($mnuFeedAudio.Text -ceq 'Copy Audio of Selection (2 Lines)' -and $mnuFeedAudio.Enabled) "menu audio [$($mnuFeedAudio.Text)]"
 Require ($mnuFeedText.Text -ceq 'Copy Text' -and $mnuFeedText.Enabled) "menu text [$($mnuFeedText.Text)]"
 # A caret the user did not place (an edit or a trim moved it) selects nothing.
 $txtLiveFeed.Select(($txtLiveFeed.Text.IndexOf('line 3')+1),0);Update-FeedSelection
 Require (@(Get-FeedSelectionLines).Count -eq 0 -and -not $pnlSelBar.Visible) 'a caret moved by code counts as a line pick'
 # A click (no selection) on a transcript line selects that line; info lines alone select nothing.
 Invoke-FeedCaretPick   # what the shell's MouseUp/KeyUp handlers run
 Require ((@(Get-FeedSelectionLines) -join ',') -eq '2' -and $btnSelAudio.Text -ceq 'Copy Audio of Selection (1 Line)') "click [$(@(Get-FeedSelectionLines) -join ',')] [$($btnSelAudio.Text)]"
 $txtLiveFeed.Select(2,5);Update-FeedSelection
 Require (@(Get-FeedSelectionLines).Count -eq 0 -and -not $pnlSelBar.Visible) 'an info-line selection shows the bar'
 Update-FeedMenu
 Require (-not $mnuFeedAudio.Enabled -and -not $mnuFeedText.Enabled) 'the menu offers a copy with no transcript line selected'
 # The ongoing line is not a LiveLine.
 $s.SetPartial('hindi pa tapos');Update-LiveFeed -Force
 Require ($script:feedLineMap.Count -eq $txtLiveFeed.Lines.Count -and $script:feedLineMap[$script:feedLineMap.Count-1] -eq -1) 'the partial line is not mapped to -1'
 $txtLiveFeed.Select(($txtLiveFeed.Text.IndexOf('hindi')),3);Update-FeedSelection
 Require (@(Get-FeedSelectionLines).Count -eq 0) 'the partial line counts as a LiveLine'
}
Check 'Copy text uses the Copy for AI line format' {
 Use-ClipboardGuard {
  $s=New-FeedStore 'feed-copy' 3
  $s.SetPartial('ongoing');Update-LiveFeed -Force
  $a=$txtLiveFeed.Text.IndexOf('line 1')+2;$b=$txtLiveFeed.Text.IndexOf('line 2')+2
  $txtLiveFeed.Select($a,$b-$a)
  $msg=Copy-SelectedText
  Require ([Windows.Forms.Clipboard]::GetText() -ceq "[14:21:01] line 1`n[14:21:07] line 2") "clipboard [$([Windows.Forms.Clipboard]::GetText())]"
  Require ($msg -ceq 'Copied 2 Lines') "msg [$msg]"
  $txtLiveFeed.Select(($txtLiveFeed.Text.IndexOf('ongoing')),3)
  Require ((Copy-SelectedText) -ceq 'No Transcript Lines Selected') 'the partial was copied as a line'
 }
}
Check 'feed trim keeps the line map aligned' {
 $s=New-FeedStore 'feed-trim' 0
 Add-Line $txtLiveFeed 'Session Started'
 $pad='x'*1200
 for($k=0;$k -lt 240;$k++){Add-FeedTestLine $s $k ("line $($k+1) $pad");if($k % 40 -eq 39){Update-LiveFeed -Force}}
 Update-LiveFeed -Force
 Require ($txtLiveFeed.TextLength -le 262144 -and $txtLiveFeed.TextLength -gt 150000) "length $($txtLiveFeed.TextLength)"
 $lines=$txtLiveFeed.Lines;$map=$script:feedLineMap
 Require ($map.Count -eq $lines.Count) "map $($map.Count) vs lines $($lines.Count)"
 Require ($map[$map.Count-1] -eq 239) "last entry $($map[$map.Count-1])"
 # The caret was never placed by the user (it sat on 'Session Started'): a trim that leaves it on a
 # transcript line does not make that line a pick, so the selection bar stays hidden.
 Require ($txtLiveFeed.SelectionStart -eq 0 -and $txtLiveFeed.SelectionLength -eq 0) "caret $($txtLiveFeed.SelectionStart),$($txtLiveFeed.SelectionLength)"
 Require (-not $pnlSelBar.Visible -and @(Get-FeedSelectionLines).Count -eq 0) "the selection bar showed after a trim [$($btnSelAudio.Text)]"
 Update-FeedSelection   # a resize or scroll refresh
 Require (-not $pnlSelBar.Visible) 'the selection bar showed on a refresh after a trim'
 for($i=0;$i -lt $lines.Count;$i++){
  $m=[regex]::Match($lines[$i],'^\[\d\d:\d\d:\d\d\]  line (\d+) x+$')
  Require ($m.Success) "line $i is not a whole line [$($lines[$i].Substring(0,[Math]::Min(30,$lines[$i].Length)))]"
  Require ($map[$i] -eq [int]$m.Groups[1].Value-1) "line $i maps to $($map[$i])"
 }
 # Scrolled up to a line a trim keeps: the trim takes lines off the top and that line stays first in view.
 $at=$txtLiveFeed.Text.IndexOf('line 200 ');$txtLiveFeed.Select($at,4);$txtLiveFeed.ScrollToCaret();$txtLiveFeed.Select(0,0)
 $topLine=$txtLiveFeed.Lines[(Get-FeedLineAt $txtLiveFeed.Text (Get-FeedTopChar))]
 Require ($topLine -match '  line (\d+) ' -and [int]$matches[1] -ge 190 -and -not (Test-FeedLastVisible)) "not scrolled near line 200 [$($topLine.Substring(0,24))]"
 $before=$txtLiveFeed.TextLength
 for($k=240;$k -lt 300;$k++){Add-FeedTestLine $s $k ("line $($k+1) $pad")}
 Update-LiveFeed -Force
 Require ($txtLiveFeed.TextLength -lt $before+60*1225) 'no trim happened'
 $now=$txtLiveFeed.Lines[(Get-FeedLineAt $txtLiveFeed.Text (Get-FeedTopChar))]
 Require ($now -ceq $topLine) "the view moved after a trim: top [$($now.Substring(0,24))]"
 Require ($script:feedLineMap.Count -eq $txtLiveFeed.Lines.Count -and $script:feedLineMap[$script:feedLineMap.Count-1] -eq 299) 'map after the second trim'
 Require ($btnNewLines.Visible) 'New lines does not show after lines arrived above a scrolled-up view'
 Require (-not $pnlSelBar.Visible) 'the selection bar showed after the second trim'
 # A line the user clicked, then trimmed away: the caret lands on another line, which is not a pick.
 $first=$script:feedLineMap[0]
 $txtLiveFeed.Select(5,0);Invoke-FeedCaretPick
 Require ($pnlSelBar.Visible -and (@(Get-FeedSelectionLines) -join ',') -eq "$first") "a click on the first line [$(@(Get-FeedSelectionLines) -join ',')]"
 for($k=300;$k -lt 360;$k++){Add-FeedTestLine $s $k ("line $($k+1) $pad")}
 Update-LiveFeed -Force
 Require ($script:feedLineMap[0] -gt $first) "the clicked line was not trimmed (first entry $($script:feedLineMap[0]))"
 Require (-not $pnlSelBar.Visible -and @(Get-FeedSelectionLines).Count -eq 0) "the bar moved to another line after the clicked one was trimmed [$($btnSelAudio.Text)]"
}
Check 'selection Copy audio copies the selected lines range' {
 Use-ClipboardGuard {
  $s=New-FeedStore 'feed-audio' 3
  try{
   Open-CoreWav (Join-Path $fixture 'feed-audio.wav');Write-CoreRamp 20
   Update-LiveFeed -Force
   $a=$txtLiveFeed.Text.IndexOf('line 1');$b=$txtLiveFeed.Text.IndexOf('line 2')+2
   $txtLiveFeed.Select($a,$b-$a)
   Invoke-FeedCopyAudio
   $msg=Wait-CopyAudio
   $f=[Windows.Forms.Clipboard]::GetFileDropList()[0]
   Require ([IO.Path]::GetFileName($f) -like 'audio_142101-142113_*.wav') "name [$f] [$msg]"
   $bytes=[IO.File]::ReadAllBytes($f)
   Require ($bytes.Length -eq 44+2*192000 -and [BitConverter]::ToInt16($bytes,44) -eq 16000) "samples: length $($bytes.Length) first $([BitConverter]::ToInt16($bytes,44))"
  }finally{Close-CoreWav;Hide-Toast}
 }
}
Check 'transcript floats and menu are wired in the shell' {
 Require ($source.Contains('$txtLiveFeed.ContextMenuStrip = $mnuFeed')) 'the feed has no right-click menu'
 Require ($source -match '\$txtLiveFeed\.Add_SelectionChanged\(\{\s*Update-FeedSelection') 'a selection change does not update the bar'
 Require ($source -match '\$btnNewLines\.Add_Click\(\{\s*Invoke-FeedNewLines') 'New lines is not wired'
 Require ($source -match '\$btnSelAudio\.Add_Click\(\{\s*Invoke-FeedCopyAudio' -and $source -match '\$mnuFeedAudio\.Add_Click\(\{\s*Invoke-FeedCopyAudio') 'Copy audio of selection is not wired'
 Require ($source -match '\$btnSelText\.Add_Click\(\{\s*Invoke-FeedCopyText' -and $source -match '\$mnuFeedText\.Add_Click\(\{\s*Invoke-FeedCopyText') 'Copy text is not wired'
 Require ($source -match '\$mnuFeed\.Add_Opening\(\{\s*Update-FeedMenu') 'the menu is not refreshed when it opens'
 Require ($source -match '\$txtLiveFeed\.Add_MouseUp\(\{\s*Invoke-FeedCaretPick' -and $source -match '\$txtLiveFeed\.Add_KeyUp\(\{\s*Invoke-FeedCaretPick') 'a click or key in the transcript does not count as a line pick'
 $md=[regex]::Match($source,'\$txtLiveFeed\.Add_MouseDown\(\{[\s\S]*?\n\}\)').Value
 Require ($md.Contains('$script:feedCaretPick = $true')) 'a right-click does not pick the clicked line'
 $fn=$functions|Where-Object Name -eq 'Invoke-DoneNew'|Select-Object -First 1
 Require ($fn.Extent.Text.Contains('Reset-LiveFeed')) 'clearing the feed does not reset the line map'
}
$txtLiveFeed=$feedBoxSaved
try{$feedForm.Dispose()}catch{}

# ---- Live v2 Task 25: Cloud at Record (spec 5.3): the prompt, the engine start, the cost, the key and host guards ----
$script:t25RecordText='Use Cloud for this recording? It is paid (about $0.12 per hour) and the meeting audio leaves this PC.'
$script:t25RecordButtons=@('Yes, Cloud','Local Instead','Cancel')
$script:t25NoKeyText='No Soniox key is saved. Enter it in Settings, Live Engine.'
# The Task 21 fake Soniox (CloudFakes.FakeSoniox), taken from Test-CloudEngine.ps1 and compiled against this run's engine DLL.
$script:t25FakesError=$null
try{
 $cf=[regex]::Match([IO.File]::ReadAllText((Join-Path $root 'tests\Test-CloudEngine.ps1')),"\`$cloudFakes=@'\r?\n([\s\S]*?)\r?\n'@")
 if(-not $cf.Success){throw 'the cloud fakes were not found in Test-CloudEngine.ps1'}
 Add-Type -TypeDefinition $cf.Groups[1].Value -ReferencedAssemblies $engineDll
}catch{$script:t25FakesError=$_.Exception.Message}
function New-T25Fake{if($script:t25FakesError){throw "cloud fakes do not compile: $($script:t25FakesError)"};New-Object CloudFakes.FakeSoniox}
# $Seconds of a 440 Hz tone in the capture ring, as if the recording had captured it.
function Set-T25Ring([int]$Seconds){
 $tail=Get-CoreField '_tail';$n=16000*$Seconds
 for($i=0;$i -lt $n;$i++){$tail[$i]=[int16](9830*[Math]::Sin(2*[Math]::PI*440*$i/16000.0))}
 Set-CoreField '_totalSamples' ([long]$n)
}
function Clear-T25Ring{$tail=Get-CoreField '_tail';[Array]::Clear($tail,0,$tail.Length);Set-CoreField '_totalSamples' ([long]0)}
function Wait-T25([scriptblock]$Cond,[int]$Ms){$sw=[Diagnostics.Stopwatch]::StartNew();while(-not (& $Cond) -and $sw.ElapsedMilliseconds -lt $Ms){Start-Sleep -Milliseconds 20};[bool](& $Cond)}
# True when $Bytes hold the key as ASCII/UTF-8 or as UTF-16.
function Test-T25HasKey([byte[]]$Bytes,[string]$Key){
 if($null -eq $Bytes -or $Bytes.Length -eq 0){return $false}
 $l1=[Text.Encoding]::GetEncoding(28591);$raw=$l1.GetString($Bytes)
 foreach($enc in @([Text.Encoding]::ASCII,[Text.Encoding]::Unicode)){if($raw.Contains($l1.GetString($enc.GetBytes($Key)))){return $true}}
 return $false
}

Check 'Record asks every time while Cloud is selected' {
 try{
  Reset-CloudKeyFixture
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-record')
  $script:liveEngineChoice='cloud'
  $script:PromptAnswers=@{'cloud-record'=@('Local Instead','Yes, Cloud','Cancel')}
  $r=Resolve-RecordEngine;Require ($r -ceq 'local') "first answer gave [$r]"
  Require ($script:liveEngineChoice -eq 'cloud') 'Local instead changed the choice'
  $r=Resolve-RecordEngine;Require ($r -ceq 'cloud') "second answer gave [$r]"
  Require ($script:liveEngineChoice -eq 'cloud') 'Yes, Cloud changed the choice'
  $r=Resolve-RecordEngine;Require ($null -eq $r) "Cancel gave [$r]"
  Require ($script:liveEngineChoice -eq 'cloud') 'Cancel changed the choice'
  Require (@($script:PromptLog|Where-Object{$_ -eq 'cloud-record'}).Count -eq 3) ('prompt log: '+($script:PromptLog -join ','))
  # A closed prompt records nothing either.
  $script:PromptAnswers=@{'cloud-record'=@()}
  $r=Resolve-RecordEngine;Require ($null -eq $r -and $script:liveEngineChoice -eq 'cloud') "closed prompt gave [$r]"
  # Local: no question at all.
  $script:liveEngineChoice='local';$n=$script:PromptLog.Count
  $r=Resolve-RecordEngine;Require ($r -ceq 'local' -and $script:PromptLog.Count -eq $n) "local gave [$r], prompts $($script:PromptLog.Count - $n)"
  $fn=$functions|Where-Object Name -eq 'Resolve-RecordEngine'|Select-Object -First 1
  $want="Show-AppPrompt -Id 'cloud-record' -Text '"+$script:t25RecordText+"' -Buttons @('Yes, Cloud', 'Local Instead', 'Cancel')"
  Require ($fn.Extent.Text.Contains($want)) 'Resolve-RecordEngine does not ask the exact cloud-record prompt'
 }finally{Reset-CloudKeyFixture}
}
Check 'the key never goes through a cmdlet argument' {
 # PowerShell module logging records New-Object's ArgumentList (event 4103); a static ::new call is not a command.
 Require (-not ($source -match 'New-Object\s+(?:-TypeName\s+)?AudioEngine\.CloudTranscriber\b')) 'CloudTranscriber is built with New-Object (its ArgumentList holds the key)'
 Require ($source.Contains('[AudioEngine.CloudTranscriber]::new($audio, $script:liveStore, $o, [string]$key)')) 'Start-LiveEngine does not build CloudTranscriber with ::new'
}
Check 'Record with Cloud uses a key typed while Cloud was already selected' {
 try{
  # A fallback after a 401 leaves the choice on Cloud; the owner pastes a new key and records.
  Reset-CloudKeyFixture
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-old-A')
  $script:liveEngineChoice='cloud';$rdoEngineCloud.Checked=$true;$rdoEngineLocal.Checked=$false
  $txtCloudKey.Text='sk-test-new-B'
  $script:PromptAnswers=@{'cloud-record'=@('Local Instead','Cancel','Yes, Cloud')}
  # Local instead and Cancel do not touch the key.
  Require ((Resolve-RecordEngine) -ceq 'local') 'Local instead did not record locally'
  Require ($null -eq (Resolve-RecordEngine)) 'Cancel recorded'
  Require ([CloudKey.KeyStore]::Load($script:CloudKeyPath) -ceq 'sk-test-old-A' -and $txtCloudKey.Text -ceq 'sk-test-new-B') 'Local instead or Cancel saved the typed key'
  $r=Resolve-RecordEngine
  Require ($r -ceq 'cloud') "Yes, Cloud gave [$r]"
  Require ([CloudKey.KeyStore]::Load($script:CloudKeyPath) -ceq 'sk-test-new-B') 'Record uses the old saved key, not the typed one'
  Require ($txtCloudKey.Text -eq '' -and $lblCloudKeyStatus.Text -ceq 'Key Saved') "field [$($txtCloudKey.Text.Length) chars] status [$($lblCloudKeyStatus.Text)]"
 }finally{Reset-CloudKeyFixture}
}
# Re-review N1: when the typed key cannot be saved at 'Yes, Cloud', the recording uses the saved key.
# That shows at Record (a note now, a warning line in the new feed), not only in Settings.
Check 'Record with Cloud says so when the typed key cannot be saved and the saved key is used' {
 $blocker=$script:CloudKeyPath+'.tmp'
 $want='Could not save the typed Soniox key. This recording uses the saved key.'
 try{
  Reset-CloudKeyFixture;Hide-Toast;$script:recordKeyNote=''
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-old-A')
  [void][IO.Directory]::CreateDirectory($blocker)   # a real failure: the save cannot make its temp file
  $script:liveEngineChoice='cloud';$rdoEngineCloud.Checked=$true;$rdoEngineLocal.Checked=$false
  $txtCloudKey.Text='sk-test-new-B'
  $script:PromptAnswers=@{'cloud-record'='Yes, Cloud';'cloud-nokey'='OK'}
  $r=Resolve-RecordEngine
  Require ($r -ceq 'cloud') "Yes, Cloud gave [$r]"
  Require ([CloudKey.KeyStore]::Load($script:CloudKeyPath) -ceq 'sk-test-old-A') 'the saved key changed'
  Require ($lblToast.Visible -and $lblToast.Text -ceq $want) "note [$($lblToast.Text)] visible [$($lblToast.Visible)]"
  Require ($script:recordKeyNote -ceq $want) "feed note [$($script:recordKeyNote)]"
  Require ($lblCloudKeyStatus.Text -ceq 'Could not save the key.' -and $txtCloudKey.Text -ceq 'sk-test-new-B') "status [$($lblCloudKeyStatus.Text)], typed key kept: $($txtCloudKey.Text -ceq 'sk-test-new-B')"
  # The Record handler puts it in the new feed: after the feed is cleared and the session line written.
  $start=$source.IndexOf('$btnRecord.Add_Click(');$stop=$source.IndexOf('# ---------------- stop ----------------',$start)
  $sp=$source.Substring($start,$stop-$start)
  $a=$sp.IndexOf("Add-Line `$txtLiveFeed ('Session Started");$b=$sp.IndexOf("if (`$script:recordKeyNote) { Add-Line `$txtLiveFeed ('[Warning] ' + `$script:recordKeyNote) }")
  Require ($a -gt 0 -and $b -gt $a -and $sp.IndexOf('$txtLiveFeed.Clear()') -lt $a) "the feed warning is not written after the session line ($a, $b)"
  # A save that works says nothing.
  Hide-Toast;[IO.Directory]::Delete($blocker)
  $txtCloudKey.Text='sk-test-new-C'
  $r=Resolve-RecordEngine
  Require ($r -ceq 'cloud' -and [CloudKey.KeyStore]::Load($script:CloudKeyPath) -ceq 'sk-test-new-C') "a working save gave [$r]"
  Require (-not $lblToast.Visible -and $script:recordKeyNote -ceq '') "a working save left a note [$($lblToast.Text)] [$($script:recordKeyNote)]"
  # No saved key to use: the no-key prompt, and no claim that a saved key is used.
  [void][CloudKey.KeyStore]::Delete($script:CloudKeyPath);[void][IO.Directory]::CreateDirectory($blocker)
  $txtCloudKey.Text='sk-test-new-D';$script:PromptLog=New-Object Collections.ArrayList
  $r=Resolve-RecordEngine
  Require ($null -eq $r -and $script:PromptLog -contains 'cloud-nokey') "no saved key gave [$r] log $($script:PromptLog -join ',')"
  Require (-not $lblToast.Visible -and $script:recordKeyNote -ceq '') "no saved key still says the saved key is used [$($lblToast.Text)]"
 }finally{if([IO.Directory]::Exists($blocker)){[IO.Directory]::Delete($blocker)};Hide-Toast;$script:recordKeyNote='';Reset-CloudKeyFixture}
}

Check 'Record is the only start path and goes through the prompt' {
 $n=([regex]::Matches($source,'StartRecording\(')).Count
 Require ($n -eq 2) "StartRecording( appears $n times"
 $start=$source.IndexOf('$btnRecord.Add_Click(');$stop=$source.IndexOf('# ---------------- stop ----------------',$start)
 Require ($start -gt 0 -and $stop -gt $start) 'record handler not found'
 $sp=$source.Substring($start,$stop-$start)
 Require ($sp.Contains('[AudioEngine.CoreAudio]::StartRecording(')) 'the StartRecording call is not in the Record handler'
 $last=-1
 foreach($o in @('$engine = Resolve-RecordEngine','Invoke-SmallSuggestion','Suspend-FinalPassJobs','[AudioEngine.CoreAudio]::StartRecording(','Start-LiveEngine -Engine $engine')){
  $i=$sp.IndexOf($o);Require ($i -gt $last) "out of order or missing: $o";$last=$i
 }
 Require ($sp -match 'if \(\$null -eq \$engine\) \{ return \}') 'a declined prompt does not stop the start'
 Require ($sp -match "if \(\`$engine -eq 'local'\) \{ Invoke-SmallSuggestion \}") 'the Small suggestion is not limited to the local engine'
 $v=$sp.IndexOf('$script:ModelCatalog.Count -eq 0');Require ($v -gt 0 -and $v -lt $sp.IndexOf('Resolve-RecordEngine')) 'the prompt comes before the validations'
}

Check 'only one non-loopback host in the app' {
 $hosts=@([regex]::Matches($source,'(?:https?|wss?)://([A-Za-z0-9.-]+)')|ForEach-Object{$_.Groups[1].Value}|Sort-Object -Unique)
 Require ($hosts.Count -ge 1) 'no URL found at all'
 foreach($h in $hosts){Require (@('127.0.0.1','stt-rt.soniox.com','soniox.com') -contains $h) "unexpected host [$h]"}
 $one=[regex]::Matches($source,'stt-rt\.soniox\.com')
 Require ($one.Count -eq 1) "stt-rt.soniox.com appears $($one.Count) times"
 $ls=$source.LastIndexOf("`n",$one[0].Index)+1;$line=$source.Substring($ls,$source.IndexOf("`n",$one[0].Index)-$ls)
 Require ($line -match 'public string Endpoint = "wss://stt-rt\.soniox\.com/') "the host is not the CloudOptions.Endpoint default [$line]"
 foreach($u in [regex]::Matches($source,'(?:https?|wss?)://soniox\.com[^\s''"]*')){
  $ls=$source.LastIndexOf("`n",$u.Index)+1;$line=$source.Substring($ls,$source.IndexOf("`n",$u.Index)-$ls)
  Require ($line.Trim().StartsWith('$script:SonioxTermsUrl = ')) "a soniox.com URL outside the terms constant [$line]"
 }
 Require (-not ($source -match '(?:https?|wss?)://docs\.soniox\.com')) 'a docs.soniox.com URL carries a scheme'
}

Check 'the key never appears in any written file' {
 $fake=New-T25Fake
 $key='sk-test-'+[guid]::NewGuid().ToString('N')
 $savedSettings=$script:Settings;$t=$null;$clip='';$dir=New-SessionDir
 try{
  Reset-CloudKeyFixture;Reset-Done
  $script:Settings=@{LiveThreads=0;CloudNoticeAccepted=$true;SaveFolder=(Join-Path $fixture 'save-default');LastSaveFolder=''}
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,$key)
  $msg=[CloudFakes.FakeSoniox]::Message(@([CloudFakes.FakeSoniox]::Token('kumusta',100,600,$true,'tl'),[CloudFakes.FakeSoniox]::Token(' po',600,900,$true,'tl'),[CloudFakes.FakeSoniox]::Token('<end>',0,0,$true,'')))
  $fake.Add(0,32000,$msg)
  $fake.Start();$script:CloudEndpointOverride=$fake.Url
  Set-T25Ring 3
  $r=Start-LiveEngine -Engine 'cloud' -Model $model -Language 'taglish' -Vocabulary '' -SessionDir $dir
  Require ($r -eq $true) "start returned [$r]"
  Require ($script:liveEngine -eq 'cloud' -and $script:liveEngineState -eq 'ready') "engine [$($script:liveEngine)/$($script:liveEngineState)]"
  $t=$script:liveTranscriber
  Require ($t -is [AudioEngine.CloudTranscriber]) 'the transcriber is not the cloud engine'
  Require ($script:liveStore.Info.Engine -ceq 'cloud' -and $script:liveStore.Info.Model -ceq 'stt-rt-v6') "store [$($script:liveStore.Info.Engine)/$($script:liveStore.Info.Model)]"
  Require (Wait-T25 {$fake.BytesReceived -ge 96000} 10000) "the fake got $($fake.BytesReceived) bytes"
  Require (Wait-T25 {$script:liveStore.Lines().Length -ge 1} 5000) 'no line from the fake'
  Require ($fake.AuthHeader -ceq ('Bearer '+$key)) 'the key did not go in the Authorization header'
  $script:recordingSessionActive=$true
  Update-LiveFeed -Force
  $script:recordingSessionActive=$false
  $drained=Stop-LiveEngine -DrainMs 3000
  Require ($drained -eq $true) "drained [$drained] [$($t.LastError)]"
  Require ($script:cloudStreamedSeconds -ge 2.9) "cloud seconds $($script:cloudStreamedSeconds)"
  Use-ClipboardGuard {
   # Another program may hold the clipboard for a moment: try a few times.
   $script:t25Clip=''
   for($i=0;$i -lt 5 -and -not $script:t25Clip;$i++){
    $script:t25CopyMsg=Copy-ForAi -Minutes 0
    try{$script:t25Clip=[Windows.Forms.Clipboard]::GetText()}catch{$script:t25Clip=''}
    if(-not $script:t25Clip){Start-Sleep -Milliseconds 200}
   }
  }
  $clip=[string]$script:t25Clip
  Require ($clip.Contains('kumusta po')) "Copy for AI did not copy the transcript [$clip] [$($script:t25CopyMsg)] lines $($script:liveStore.Lines().Length)"
  # The written files: the session folder, settings.json, pending-save.json, the pointer and the app log.
  Export-AppSettings
  $s=New-DoneSession -SessionDir $dir -MasterWav '' -StartLocal $script:liveStore.Info.StartLocal -Duration '00:00:03' -Store $script:liveStore -CloudSeconds $script:cloudStreamedSeconds
  $e=New-DoneEntry -Session $s -Job $null;$e.State='waiting';Write-PendingSaves
  $files=@(Get-ChildItem -LiteralPath $dir -Recurse -File|ForEach-Object FullName)
  Require (@($files|Where-Object{$_ -like '*transcript.md'}).Count -eq 1 -and @($files|Where-Object{$_ -like '*status.json'}).Count -eq 1 -and @($files|Where-Object{$_ -like '*live-metrics.csv'}).Count -eq 1) ('session files: '+($files -join ', '))
  $files+=@($SettingsPath,$script:pendingPath,$script:LivePointerPath,$script:AppLogPath)
  foreach($p in @($SettingsPath,$script:pendingPath,$script:LivePointerPath)){Require ([IO.File]::Exists($p)) "not written: $p"}
  foreach($p in $files){
   if(-not [IO.File]::Exists($p)){continue}
   $fs=New-Object IO.FileStream($p,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]'ReadWrite,Delete')
   try{$ms=New-Object IO.MemoryStream;$fs.CopyTo($ms);$bytes=$ms.ToArray()}finally{$fs.Dispose()}
   Require (-not (Test-T25HasKey $bytes $key)) "the key is in $p"
  }
  # What is shown or handed on: the feed, the banner, command lines, the clipboard and the engine's error.
  $texts=@{feed=$txtLiveFeed.Text;banner=$lblBanner.Text;commands=($script:startCalls -join ' ');clipboard=$clip;error=[string]$t.LastError;status=$lblStreamInfo.Text;pill=$pillLag.Caption}
  foreach($k in $texts.Keys){Require (-not ([string]$texts[$k]).Contains($key)) "the key is in the $k"}
 }finally{
  $script:liveEngine='';try{if($t){$t.Dispose()}}catch{}
  $fake.Dispose();$script:CloudEndpointOverride=$null;Clear-T25Ring
  $script:Settings=$savedSettings;$script:recordingSessionActive=$false;Reset-Done;Reset-CloudKeyFixture
 }
}

Check 'cost estimate in pill and Finished panel' {
 Require ((Get-CloudCostText 900) -ceq 'Cloud: ~$0.03 (Estimate)') "900 s [$(Get-CloudCostText 900)]"
 Require ((Get-CloudCostText 600) -ceq 'Cloud: ~$0.02 (Estimate)') "600 s [$(Get-CloudCostText 600)]"
 Require ((Get-CloudCostText 36000) -ceq 'Cloud: ~$1.20 (Estimate)') "10 h [$(Get-CloudCostText 36000)]"
 $saved=[Threading.Thread]::CurrentThread.CurrentCulture
 try{
  [Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]'de-DE'
  Require ((Get-CloudCostText 900) -ceq 'Cloud: ~$0.03 (Estimate)') "de-DE [$(Get-CloudCostText 900)]"
 }finally{[Threading.Thread]::CurrentThread.CurrentCulture=$saved}
 try{
  $c=Start-CloudStandIn;$c.GaveUp=$false;$c.StreamedSeconds=900.0
  $c|Add-Member NoteProperty LagSeconds 0.9
  $script:recordingSessionActive=$true;$script:lagClock=$null
  Update-LiveFeed -Force
  Require ($pillLag.Caption.EndsWith(' '+$dot+' ~$0.03')) "pill [$($pillLag.Caption)]"
  Require ($pillLag.Caption -ceq ('0.9 s '+$dot+' ~$0.03')) "pill [$($pillLag.Caption)]"
  # Seconds streamed before a reconnect or by an engine that is gone count too.
  $script:cloudStreamedSeconds=900.0
  Update-LiveFeed -Force
  Require ($pillLag.Caption.EndsWith(' '+$dot+' ~$0.06')) "pill with earlier seconds [$($pillLag.Caption)]"
  # The local engine shows no cost.
  $script:liveEngine='server';$script:liveTranscriber=$null;$script:liveEngineState='ready'
  Update-LiveFeed -Force
  Require ($pillLag.Caption -ceq ('Live '+$dot+' 0.0 s')) "local pill [$($pillLag.Caption)]"
 }finally{$script:recordingSessionActive=$false;Hide-Banner}
}

Check 'cloud never turns itself on' {
 $savedModel=$script:liveModel;$savedCatalog=$script:ModelCatalog
 try{
  Reset-CloudKeyFixture;Hide-Banner
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-never')
  $script:liveEngineChoice='local'
  $script:liveModel=$model;$script:ModelCatalog=@($model);$script:liveEngine='server';$script:liveTranscriber=$null
  $script:lagWarning=$null
  Step-LagWarning -Lag 20 -NowMs 0;Step-LagWarning -Lag 20 -NowMs 21000
  Require ($script:bannerMode -eq 'lag') "setup: the lag warning did not show [$($script:bannerMode)]"
  Require ($script:liveEngineChoice -eq 'local') 'the lag warning turned Cloud on'
  Hide-Banner;$script:lagWarning=$null
  # The fallback changes only this recording's engine, never the choice.
  $script:liveEngineChoice='cloud'
  $c=Start-CloudStandIn
  Step-LiveEngine
  Require ($script:liveEngine -eq 'server' -and $c.Stops -eq 1) "setup: no fallback [$($script:liveEngine)]"
  Require ($script:liveEngineChoice -eq 'cloud') "the fallback changed the choice to [$($script:liveEngineChoice)]"
  # A restart runs STATE again: Local.
  $a=$source.IndexOf('#  STATE');$b=$source.IndexOf('#  SMALL HELPERS',$a)
  $lines=@([regex]::Matches($source.Substring($a,$b-$a),'(?m)^\$script:liveEngineChoice\s*=.*$')|ForEach-Object{$_.Value.TrimEnd("`r")})
  Require ($lines.Count -eq 1) "STATE choice assignments: $($lines.Count)"
  . ([scriptblock]::Create($lines[0]))
  Require ($script:liveEngineChoice -eq 'local') "after a restart the choice is [$($script:liveEngineChoice)]"
 }finally{Hide-Banner;$script:lagWarning=$null;$script:liveModel=$savedModel;$script:ModelCatalog=$savedCatalog;$script:livePendingNotes=@();Reset-CloudKeyFixture}
}

Check 'cost survives a fallback and reaches the Finished panel' {
 try{
  Reset-Done
  $c=Start-CloudStandIn;$c.StreamedSeconds=600.0
  Step-LiveEngine
  Require ($script:liveEngine -eq 'server' -and $null -eq $script:liveTranscriber) "setup: no fallback [$($script:liveEngine)]"
  $null=Stop-LiveEngine -DrainMs 0
  Require ($script:cloudStreamedSeconds -eq 600) "cloud seconds after Stop $($script:cloudStreamedSeconds)"
  # The stop part hands that total to the final pass job and to the session record.
  $stop=$source.IndexOf('# ---------------- stop ----------------');$end=$source.IndexOf('$btnStart.Add_Click(',$stop)
  $sp=$source.Substring($stop,$end-$stop)
  $jobCall=$sp.Substring($sp.IndexOf('New-FinalPassJob '));$jobCall=$jobCall.Substring(0,$jobCall.IndexOf('Add-FinalPassJob'))
  Require ($jobCall.Contains('-CloudSeconds $script:cloudStreamedSeconds')) "the stop part's New-FinalPassJob has no CloudSeconds [$jobCall]"
  $doneCall=$sp.Substring($sp.IndexOf('New-DoneSession '));$doneCall=$doneCall.Substring(0,$doneCall.IndexOf('} catch'))
  Require ($doneCall.Contains('-CloudSeconds $script:cloudStreamedSeconds')) "the stop part's New-DoneSession has no CloudSeconds [$doneCall]"
  Require ($sp.IndexOf('Stop-LiveEngine -DrainMs 10000') -lt $sp.IndexOf('New-DoneSession ')) 'the session record is made before the cost step'
  $job=New-FinalPassJob -Store $null -MasterWav '' -SessionDir $script:liveSessionDir -Model $model -Language 'tl' -LiveLabel '' -Vocabulary '' -Duration '00:10:00' -StartLocal ([datetime]'2026-12-11 14:21:00') -Note '' -CloudSeconds $script:cloudStreamedSeconds
  Require ($job.CloudSeconds -eq 600) "job CloudSeconds $($job.CloudSeconds)"
  $s=New-DoneSession -SessionDir $script:liveSessionDir -MasterWav '' -StartLocal ([datetime]'2026-12-11 14:21:00') -Duration '00:10:00' -Store $null -CloudSeconds $script:cloudStreamedSeconds
  $e=New-DoneEntry -Session $s -Job $job
  $lblDoneCost.Text='';$lblDoneCost.Visible=$false
  Show-DoneEntry -Entry $e
  Require ($lblDoneCost.Text -ceq 'Cloud: ~$0.02 (Estimate)') "cost label [$($lblDoneCost.Text)]"
  Require ($lblDoneCost.Visible) 'the cost label is hidden'
  # A session that never used Cloud shows no cost.
  $s2=New-DoneSession -SessionDir $script:liveSessionDir -MasterWav '' -StartLocal ([datetime]'2026-12-11 14:21:00') -Duration '00:10:00' -Store $null
  Show-DoneEntry -Entry (New-DoneEntry -Session $s2 -Job $job)
  Require (-not $lblDoneCost.Visible) 'a local session shows a cost'
 }finally{Hide-Banner;Reset-Done}
}

Check 'closing the app during a cloud recording closes the socket' {
 $fake=New-T25Fake
 try{
  Reset-CloudKeyFixture
  [CloudKey.KeyStore]::Save($script:CloudKeyPath,'sk-test-close')
  $fake.Start();$script:CloudEndpointOverride=$fake.Url
  Set-CoreField '_recRunning' $true   # still recording: the engine keeps its socket open
  Set-T25Ring 1
  $r=Start-LiveEngine -Engine 'cloud' -Model $model -Language 'taglish' -Vocabulary '' -SessionDir (New-SessionDir)
  Require ($r -eq $true -and $script:liveEngine -eq 'cloud') "start [$r] engine [$($script:liveEngine)]"
  Require (Wait-T25 {$fake.BytesReceived -ge 32000} 10000) "the fake got $($fake.BytesReceived) bytes"
  Require (-not $fake.Closed) 'setup: the socket closed before Stop'
  $null=Stop-LiveEngine -DrainMs 0   # what FormClosing runs
  Require (Wait-T25 {$fake.Closed} 1000) 'the fake did not see the socket close within 1 s'
  Start-Sleep -Milliseconds 1000
  Require ($fake.ConnectionCount -eq 1) "connections $($fake.ConnectionCount)"
  Require ($null -eq $script:liveTranscriber) 'the transcriber is still set'
  $closing=$source.Substring($source.IndexOf('$form.Add_FormClosing('))
  Require ($closing.Contains('Stop-LiveEngine -DrainMs 0')) 'FormClosing does not stop the live engine with no drain'
 }finally{Set-CoreField '_recRunning' $false;$fake.Dispose();$script:CloudEndpointOverride=$null;Clear-T25Ring;Reset-CloudKeyFixture}
}

Check 'cloud prompts fit at every scale' {
 Assert-PromptFits @(
  @{Text=$script:t25RecordText;Buttons=$script:t25RecordButtons},
  @{Text=$script:t25NoKeyText;Buttons=@('OK');OneLine=$true}
 )
}

Check 'no key gives a plain prompt, not a MessageBox' {
 try{
  Reset-CloudKeyFixture
  $script:liveEngineChoice='cloud'
  $script:PromptAnswers=@{'cloud-record'='Yes, Cloud';'cloud-nokey'='OK'}
  $r=Resolve-RecordEngine
  Require ($null -eq $r) "no key gave [$r]"
  Require ($script:PromptLog -contains 'cloud-nokey') ('prompt log: '+($script:PromptLog -join ','))
  Require ($script:liveEngineChoice -eq 'cloud') 'the choice changed'
  # A key file that no longer decrypts counts as no key.
  [void][IO.Directory]::CreateDirectory((Split-Path $script:CloudKeyPath));[IO.File]::WriteAllBytes($script:CloudKeyPath,[byte[]](1,2,3,4))
  $script:PromptLog=New-Object Collections.ArrayList
  $r=Resolve-RecordEngine
  Require ($null -eq $r -and $script:PromptLog -contains 'cloud-nokey') "a damaged key gave [$r] log $($script:PromptLog -join ',')"
  $fn=$functions|Where-Object Name -eq 'Resolve-RecordEngine'|Select-Object -First 1
  Require ($fn.Extent.Text.Contains("Show-AppPrompt -Id 'cloud-nokey' -Text '"+$script:t25NoKeyText+"' -Buttons @('OK')")) 'Resolve-RecordEngine does not ask the exact cloud-nokey prompt'
  $n=([regex]::Matches($source,'MessageBox\]::Show\(')).Count
  # 8, plus the 'already open' notice of a second launch, which runs before the app's UI exists.
  Require ($n -eq 9) "MessageBox]::Show( appears $n times"
 }finally{Reset-CloudKeyFixture}
}

# Residual I2: one window per set of data folders. A second launch must not run startup recovery
# or touch pending-save.json; it brings the open window to the front or says the app is open.
function Invoke-SingleInstanceChild([string]$Body,[hashtable]$Env=@{},[int]$TimeoutSec=60){
 $dir=Join-Path $fixture ('si-'+[guid]::NewGuid().ToString('N'));[void][IO.Directory]::CreateDirectory($dir)
 $fnText=(@('Get-SingleInstanceNames','Enter-SingleInstance','Exit-SingleInstance')|ForEach-Object{($functions|Where-Object Name -eq $_|Select-Object -First 1).Extent.Text}) -join "`r`n"
 $scriptPath=Join-Path $dir 'child.ps1';$out=Join-Path $dir 'out.json'
 [IO.File]::WriteAllText($scriptPath,("param([string]`$Out)`r`n"+$fnText+"`r`n"+$Body),(New-Object Text.UTF8Encoding($true)))
 $ps=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
 $info=New-Object Diagnostics.ProcessStartInfo($ps,('-NoProfile -STA -ExecutionPolicy Bypass -File "'+$scriptPath+'" -Out "'+$out+'"'))
 $info.UseShellExecute=$false;$info.CreateNoWindow=$true
 foreach($k in $Env.Keys){$info.EnvironmentVariables[$k]=$Env[$k]}
 $p=[Diagnostics.Process]::Start($info);$clock=[Diagnostics.Stopwatch]::StartNew()
 try{
  # Pump while waiting: the child may look at (and activate) a window of this process.
  while(-not $p.WaitForExit(50)){
   [Windows.Forms.Application]::DoEvents()
   if($clock.Elapsed.TotalSeconds -gt $TimeoutSec){try{$p.Kill()}catch{};throw "the child did not end within $TimeoutSec s"}
  }
 }finally{$p.Dispose()}
 if(-not [IO.File]::Exists($out)){throw 'the child wrote no result'}
 return ([IO.File]::ReadAllText($out)|ConvertFrom-Json)
}
Check 'single instance: one name per data folder, stable and private' {
 $a=@(Get-SingleInstanceNames @('C:\Users\X\AppData\Roaming\AITranscriberStudio','C:\Users\X\AppData\Local\AITranscriberStudio'))
 Require ($a.Count -eq 2 -and $a[0] -ne $a[1]) "names [$($a -join ',')]"
 foreach($n in $a){Require ($n -match '^Local\\AITranscriberStudio-[0-9A-F]{32}$' -and -not $n.Contains('Users')) "name [$n]"}
 $b=@(Get-SingleInstanceNames @('c:\users\x\appdata\roaming\AITRANSCRIBERSTUDIO\','C:\Users\X\AppData\Local\AITranscriberStudio'))
 Require ($b[0] -ceq $a[0] -and $b[1] -ceq $a[1]) 'case or a trailing slash changed the name'
 $c=@(Get-SingleInstanceNames @((Join-Path $fixture 'other\AITranscriberStudio'),'',(Join-Path $fixture 'other\AITranscriberStudio')))
 Require ($c.Count -eq 1 -and $a -notcontains $c[0]) "an isolated folder [$($c -join ',')]"
}
Check 'single instance: a second holder is refused until the first lets go' {
 $names=@(Get-SingleInstanceNames @((Join-Path $fixture 'si-hold\roaming'),(Join-Path $fixture 'si-hold\local')))
 $held=Enter-SingleInstance $names
 try{
  Require (@($held).Count -eq 2) "this process holds $(@($held).Count)"
  $body="`$h=Enter-SingleInstance @('"+($names -join "','")+"');[IO.File]::WriteAllText(`$Out,(ConvertTo-Json @{Held=[int]@(`$h).Count;Null=(`$null -eq `$h)}));Exit-SingleInstance `$h"
  $r=Invoke-SingleInstanceChild $body
  Require ($r.Null -eq $true) "a second process got the names too: $($r.Held)"
  Exit-SingleInstance $held;$held=$null
  $r=Invoke-SingleInstanceChild $body
  Require ($r.Null -eq $false -and $r.Held -eq 2) "after the release: null $($r.Null), held $($r.Held)"
 }finally{if($null -ne $held){Exit-SingleInstance $held}}
}
Check 'a second launch ends before startup recovery and leaves pending-save.json alone' {
 $iso=Join-Path $fixture 'si-app';$roam=Join-Path $iso 'roaming';$local=Join-Path $iso 'local'
 $data=Join-Path $roam 'AITranscriberStudio';[void][IO.Directory]::CreateDirectory($data);[void][IO.Directory]::CreateDirectory((Join-Path $local 'AITranscriberStudio'))
 $pending=Join-Path $data 'pending-save.json'
 $pendingText='{"saves":[{"sessionDir":"C:\\elsewhere\\Recording_x_live","name":"Team","folder":"C:\\Pulong","state":"waiting"}]}'
 [IO.File]::WriteAllText($pending,$pendingText)
 $held=Enter-SingleInstance @(Get-SingleInstanceNames @($data,(Join-Path $local 'AITranscriberStudio')))
 $win=$null
 try{
  Require (@($held).Count -eq 2) 'this process could not hold the names'
  $body=@"
`$script:PromptAnswers=@{'already-open'='OK'}
`$clock=[Diagnostics.Stopwatch]::StartNew()
. '$path'
`$res=@{Log=@(`$script:PromptLog);Form=(`$null -ne `$form);Engine=[bool]('AudioEngine.CoreAudio' -as [type]);Found=[bool]`$script:singleInstanceFound;Ms=`$clock.ElapsedMilliseconds}
[IO.File]::WriteAllText(`$Out,(ConvertTo-Json `$res))
"@
  $envs=@{APPDATA=$roam;LOCALAPPDATA=$local}
  # No open window to bring forward: the launch says so and ends.
  $r=Invoke-SingleInstanceChild $body $envs
  Require (-not $r.Form -and -not $r.Engine) "the second launch built the app: form $($r.Form), engine $($r.Engine)"
  Require (@($r.Log) -contains 'already-open' -and -not $r.Found) "no notice: log [$(@($r.Log) -join ',')] found $($r.Found)"
  Require ([IO.File]::ReadAllText($pending) -ceq $pendingText) 'pending-save.json changed'
  Require (@(Get-ChildItem -LiteralPath $data).Count -eq 1) ('the second launch wrote into the data folder: '+(@(Get-ChildItem -LiteralPath $data|ForEach-Object Name) -join ','))
  # The open window (here a stand-in in this process): the launch finds it to bring it forward.
  # Shown in the taskbar like the app's window: WinForms gives a ShowInTaskbar=false form a hidden owner.
  $win=New-Object Windows.Forms.Form;$win.Text='AI Transcriber Studio';$win.StartPosition='Manual'
  $win.Location=[Drawing.Point]::new(-4000,-4000);$win.Size=[Drawing.Size]::new(200,120);$win.Show();[Windows.Forms.Application]::DoEvents()
  $r=Invoke-SingleInstanceChild $body $envs
  Require ($r.Found -and -not $r.Form -and -not $r.Engine) "with a window: found $($r.Found), form $($r.Form), engine $($r.Engine)"
  Require ([IO.File]::ReadAllText($pending) -ceq $pendingText) 'pending-save.json changed (window case)'
  # Where it runs: before the AudioEngine block and before the Shown handler's startup recovery.
  $g=$source.IndexOf('$script:singleInstanceHeld = Enter-SingleInstance');$ae=$source.IndexOf('#  AUDIO ENGINE')
  Require ($g -gt 0 -and $g -lt $ae) "the guard is not before the AudioEngine block ($g, $ae)"
  Require ($source.IndexOf('Exit-SingleInstance $script:singleInstanceHeld') -gt $source.IndexOf('[void]$form.ShowDialog()')) 'the names are not let go after the window closes'
 }finally{if($null -ne $win){$win.Dispose()};Exit-SingleInstance $held}
}
Check 'Ruling 29: the failure part names are lower case inside the sentence and the no-models warning ends in a path after a colon' {
 Require ($source -cmatch '\[void\]\$failed\.Add\(''copy audio''\)') "the Copy Audio failure part is not 'copy audio'"
 Require ($source -cnotmatch '\$failed\.Add\(''Copy Audio''\)') "a capitalised 'Copy Audio' failure part is still fed into the warning sentence"
 Require ($source.Contains('No ggml-*.bin models were found in this folder: $WhisperDir"')) 'the no-models warning does not end with the folder after a colon'
 Require (-not $source.Contains('models were found in $WhisperDir.')) 'the no-models warning still ends a path with a full stop'
 Require ((Get-LiveModelLabel ([pscustomobject]@{File='ggml-medium.bin';Rank=3;Display='Medium (Multilingual)  -  1463 MB'})) -ceq 'Medium (Multilingual)  -  1463 MB (Slow on PC)') 'the slow label is not the short form'
}

}finally{
 try{if($script:liveStore){$script:liveStore.Dispose()}}catch{}
 try{if($doneForm){$doneForm.Dispose()}}catch{}
 Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output "LIVE UI RESULT $script:pass passed, $script:fail failed"
if($script:fail){exit 1}
