param(
    [Parameter(Mandatory=$true)][string]$InstallDir,
    [Parameter(Mandatory=$true)][string]$ResultDir,
    [ValidateSet('ZeroModels','SingleModel','MultipleModels','MissingEngine','EngineFailure','MalformedJson','MissingModel','CloseDuringFinalization','CloseWithFinalPass','BackToBack')][string]$Case='SingleModel',
    [switch]$CheckDesktopIdentity
)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$resultFile=Join-Path $ResultDir 'recording-ui-result.json'
$script:recordingSmokeHandled=$false
$script:recordingSmokeResult=@{Success=$false;Case=$Case;Message='Application.Idle did not run'}

function Assert-RecordingSmoke([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }

# BackToBack: a seeded session gets a real live store (the one Start-LiveEngine
# would create), so status.json and the pointer are written as in a recording.
function New-RecordingSmokeStore([string]$Master,[string]$SessionDir) {
    $info=New-Object AudioEngine.LiveSessionInfo
    $info.StartLocal=$script:liveStart;$info.Model='Small';$info.LanguageLabel='Taglish';$info.Engine='fallback'
    $info.MasterWav=$Master;$info.FinalTranscript=''
    return (New-Object AudioEngine.LiveStore($SessionDir,$info,[string]$script:LivePointerPath))
}
# The ids of ended final pass jobs, in the order they ended.
function Update-RecordingSmokeEndOrder {
    foreach ($j in @($script:finalJobs)) {
        if ($null -ne $j -and @('done','failed','cancelled') -contains $j.State -and $script:recordingSmokeEndOrder -notcontains $j.Id) { [void]$script:recordingSmokeEndOrder.Add($j.Id) }
    }
}
function Wait-RecordingSmokeJobs([double]$Seconds,[string]$What) {
    $pump=[Diagnostics.Stopwatch]::StartNew()
    while (@(Get-ActiveFinalPassJobs).Count -gt 0) {
        if ($pump.Elapsed.TotalSeconds -gt $Seconds) { throw ('The final pass jobs did not finish within '+$Seconds+' s ('+$What+'). '+$txtLiveFeed.Text) }
        [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50
        Update-RecordingSmokeEndOrder
    }
    Update-RecordingSmokeEndOrder
}

# The installed app is loaded unchanged. Idle runs after its real Shown handler,
# then seeds the state that capture normally leaves for the actual Stop button.
# No capture/monitor API is started, and isolated settings disable both sources.
[Windows.Forms.Application]::add_Idle({
    if ($script:recordingSmokeHandled) { return }
    $script:recordingSmokeHandled=$true
    try {
        Assert-RecordingSmoke (-not $chkSys.Checked -and -not $chkMic.Checked) 'Audio source settings were not isolated'
        Assert-RecordingSmoke (-not [AudioEngine.CoreAudio]::IsRecording -and -not [AudioEngine.CoreAudio]::IsMonitoring) 'Capture or monitoring unexpectedly started'
        if ($CheckDesktopIdentity) {
            $identity=[AITranscriberInstaller.DesktopIdentity]::CurrentId()
            Assert-RecordingSmoke ($identity -eq 'AITranscriberStudio.Desktop') ('Unexpected taskbar desktop identity: '+$identity)
            $script:recordingSmokeResult.DesktopIdentity=$identity
        }
        $models=@($cmbFinalModel.Items | ForEach-Object { [string]$_ })
        $expectedCount=if ($Case -eq 'ZeroModels') { 0 } elseif ($Case -eq 'MultipleModels') { 2 } else { 1 }
        Assert-RecordingSmoke ($models.Count -eq $expectedCount) ('Unexpected model dropdown: '+($models -join ', '))
        $selection=@(foreach ($combo in @($cmbLiveModel,$cmbFinalModel,$cmbModel)) {
            $selected=Get-SelectedModel $combo
            [pscustomobject]@{Index=$combo.SelectedIndex;File=if ($null -ne $selected) {$selected.File} else {$null}}
        })
        # Retain discovery evidence even when a regression makes selection null.
        $script:recordingSmokeResult.Models=$models
        $script:recordingSmokeResult.Selections=$selection
        $script:recordingSmokeResult.CatalogType=if ($null -eq $script:ModelCatalog) {'null'} else {$script:ModelCatalog.GetType().FullName}
        $script:recordingSmokeResult.CatalogCount=$script:ModelCatalog.Count
        $master=Join-Path $ResultDir 'Recording_smoke.wav'
        $json=Join-Path $ResultDir 'Recording_smoke.json'
        $transcript=Join-Path $ResultDir 'Recording_smoke_Transcript.txt'
        Assert-RecordingSmoke (-not (Test-Path -LiteralPath $json) -and -not (Test-Path -LiteralPath $transcript)) 'Output directory was not fresh'
        Copy-Item -LiteralPath (Join-Path $ResultDir 'jfk.wav') -Destination $master
        $masterHash=(Get-FileHash -LiteralPath $master -Algorithm SHA256).Hash
        $script:masterWav=$master
        # Never rewrite the owner's real current-session.json from a smoke run.
        $script:LivePointerPath=Join-Path $ResultDir 'current-session.json'
        # New app versions already own a private session directory. Legacy
        # reproduction versions used the shared temp root, so isolate those.
        if ((Split-Path -Leaf $script:tempDir) -notlike 'AITranscriber-*') {
            $script:tempDir=Join-Path $ResultDir 'app-temp'
            [void][IO.Directory]::CreateDirectory($script:tempDir)
        }
        $script:chunkWav=Join-Path $script:tempDir 'unused-chunk.wav'
        $script:liveStart=[DateTime]::Now.AddSeconds(-11)
        $script:recordingSessionActive=$true
        $script:recordErrorShown=$true # Seeded capture has already stopped.
        $script:chunkBusy=$false
        $script:chunkRunner=$null
        $script:cancelRequested=$false
        $txtLiveDest.Text=$ResultDir
        $btnRecord.Text='Stop'
        $txtLiveFeed.Clear()
        if ($Case -eq 'BackToBack') {
            $script:recordingSmokeEndOrder=New-Object Collections.ArrayList
            $script:liveSessionDir=Join-Path $ResultDir 'Recording_smoke_live'
            $script:liveStore=New-RecordingSmokeStore -Master $master -SessionDir $script:liveSessionDir
        }
        if ($Case -eq 'MissingEngine') { $WhisperExe=Join-Path $InstallDir 'missing-whisper-cli.exe' }
        if ($Case -eq 'EngineFailure') { $WhisperExe=$script:FfmpegPath }
        if ($Case -eq 'MissingModel') {
            # Only the isolated hardlink is removed; its source model is untouched.
            $model=Get-SelectedModel $cmbFinalModel
            Assert-RecordingSmoke ($null -ne $model) 'Cannot test a disappearing model because model selection was null'
            Remove-Item -LiteralPath $model.Path -Force
        }
        if ($Case -eq 'MalformedJson') {
            $script:recordingSmokeFormat=${function:Format-Transcript}
            function Format-Transcript {
                param([string]$JsonPath,[string[]]$Vocabulary,[string[]]$Header)
                [IO.File]::WriteAllText($JsonPath,'{ deliberately malformed JSON')
                & $script:recordingSmokeFormat -JsonPath $JsonPath -Vocabulary $Vocabulary -Header $Header
            }
        }
        if ($Case -eq 'CloseDuringFinalization') {
            $script:recordingSmokeCloseRequested=$false
            $script:recordingSmokeCloseDeferred=$false
            $script:recordingSmokeCloseAccepted=$false
            $form.Add_FormClosing({
                param($sender,$event)
                if ($script:recordingSmokeCloseRequested -and -not $event.Cancel -and -not $script:finalizing -and -not $script:uiBusy) {
                    $script:recordingSmokeCloseAccepted=$true
                }
            })
            # Dispatch Close from the Stop handler's first real DoEvents pump.
            # The form must defer disposal while finalization unwinds/cancels.
            [void]$form.BeginInvoke([Action]{
                $script:recordingSmokeCloseRequested=$true
                $form.Close()
                $script:recordingSmokeCloseDeferred=(-not $form.IsDisposed -and $script:cancelRequested -and $script:closeAfterCancel)
            })
        }
        if ($Case -eq 'CloseWithFinalPass') {
            # Added after the app's own FormClosing handler, so it sees the final decision.
            $script:recordingSmokeLastClose=''
            $form.Add_FormClosing({
                param($sender,$event)
                $script:recordingSmokeLastClose=if ($event.Cancel) {'cancelled'} else {'accepted'}
            })
        }
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $btnRecord.PerformClick()
        $script:recordingSmokeResult.ElapsedSeconds=[Math]::Round($clock.Elapsed.TotalSeconds,2)
        $script:recordingSmokeResult.Feed=$txtLiveFeed.Text
        if ($Case -ne 'CloseDuringFinalization') {
            # Live v2 5.7: Stop queues the final pass as a background job and returns at once.
            Assert-RecordingSmoke (-not $script:recordingSessionActive -and $btnRecord.Enabled -and $btnRecord.Text -eq 'Record') 'Record was not usable right after Stop'
        }
        if ($Case -eq 'CloseWithFinalPass') {
            $pump=[Diagnostics.Stopwatch]::StartNew()
            while (@(Get-ActiveFinalPassJobs | Where-Object { $_.State -eq 'transcribing' }).Count -eq 0) {
                if (@(Get-ActiveFinalPassJobs).Count -eq 0) { throw ('The final pass ended before the close. '+$txtLiveFeed.Text) }
                if ($pump.Elapsed.TotalSeconds -gt 240) { throw 'The final pass did not reach whisper-cli within 240 s' }
                [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50
            }
            $job=@(Get-ActiveFinalPassJobs)[0]
            $runnerId=$job.Runner.Id
            Assert-RecordingSmoke ($runnerId -gt 0) 'The transcribing job has no whisper-cli process'
            $form.Close()   # close-jobs answer 1: Keep open
            Assert-RecordingSmoke (-not $form.IsDisposed -and $script:recordingSmokeLastClose -eq 'cancelled') 'Keep open did not keep the app open'
            Assert-RecordingSmoke (@(Get-ActiveFinalPassJobs).Count -eq 1 -and $job.State -eq 'transcribing') 'Keep open changed the final pass'
            $form.Close()   # close-jobs answer 2: Close
            # A modal form is disposed only after ShowDialog returns, which is after this
            # Idle callback; the accepted close shows in FormClosing and DialogResult now.
            Assert-RecordingSmoke ($script:recordingSmokeLastClose -eq 'accepted' -and $form.DialogResult -ne [Windows.Forms.DialogResult]::None) 'Close did not close the app'
            Assert-RecordingSmoke ($job.State -eq 'cancelled') ('Close left the final pass '+$job.State)
            $gone=$false
            $exitClock=[Diagnostics.Stopwatch]::StartNew()
            while (-not $gone -and $exitClock.Elapsed.TotalSeconds -lt 2) {
                try { $p=[Diagnostics.Process]::GetProcessById($runnerId); $exited=$p.HasExited; $p.Dispose(); if ($exited) { $gone=$true } else { Start-Sleep -Milliseconds 50 } }
                catch { $gone=$true }
            }
            Assert-RecordingSmoke $gone 'whisper-cli was still running 2 s after the close'
            Assert-RecordingSmoke (-not (Test-Path -LiteralPath $transcript)) 'A cancelled final pass wrote a transcript'
            Assert-RecordingSmoke (@(Get-ChildItem -LiteralPath $ResultDir -Filter '*.ats-job.lock').Count -eq 0) 'Close left output reservations behind'
            if (Test-Path -LiteralPath $script:tempDir) {
                Assert-RecordingSmoke (@(Get-ChildItem -LiteralPath $script:tempDir -Filter 'ats_final_*').Count -eq 0) 'Close left temporary final-pass audio behind'
            }
            Assert-RecordingSmoke (@($script:PromptLog | Where-Object { $_ -eq 'close-jobs' }).Count -eq 2) ('close-jobs prompts: '+(@($script:PromptLog) -join ','))
            $script:recordingSmokeResult.CloseWithFinalPass=$true
            $script:recordingSmokeResult.Success=$true
            $script:recordingSmokeResult.Message='Keep open kept the final pass; Close cancelled it, ended whisper-cli and left no transcript'
            return
        }
        if ($Case -eq 'BackToBack') {
            # Meeting A is stopped; its final pass runs in the background.
            $jobA=@(Get-ActiveFinalPassJobs)[0]
            Assert-RecordingSmoke ($null -ne $jobA) 'Stop of A queued no final pass job'
            $dirA=$script:liveSessionDir
            $pump=[Diagnostics.Stopwatch]::StartNew()
            while ($jobA.State -ne 'transcribing') {
                if (@('done','failed','cancelled') -contains $jobA.State) { throw ('A''s final pass ended before B''s Record: '+$jobA.State+'. '+$txtLiveFeed.Text) }
                if ($pump.Elapsed.TotalSeconds -gt 240) { throw 'A''s final pass did not reach whisper-cli within 240 s' }
                [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50
            }
            $runnerA=$jobA.Runner
            Assert-RecordingSmoke ($null -ne $runnerA -and $runnerA.Id -gt 0) 'A''s transcribing job has no whisper-cli process'
            # Meeting B's Record, with seeded capture: the harness opens no audio device,
            # so it runs the start part's own Suspend-FinalPassJobs (Test-LiveUi pins that
            # it comes before StartRecording) and seeds what capture and the live engine leave.
            Suspend-FinalPassJobs
            $masterB=Join-Path $ResultDir 'Recording_smokeB.wav'
            Copy-Item -LiteralPath (Join-Path $ResultDir 'jfk.wav') -Destination $masterB
            $script:masterWav=$masterB
            $script:liveStart=[DateTime]::Now.AddSeconds(-11)
            $script:recordingSessionActive=$true
            $script:recordErrorShown=$true
            $script:cancelRequested=$false
            $script:liveSessionDir=Join-Path $ResultDir 'Recording_smokeB_live'
            $dirB=$script:liveSessionDir
            $script:liveStore=New-RecordingSmokeStore -Master $masterB -SessionDir $dirB
            $btnRecord.Text='Stop'
            Assert-RecordingSmoke ($jobA.Paused -and $runnerA.IsSuspended) ('B''s Record did not pause A: Paused='+$jobA.Paused+' IsSuspended='+$runnerA.IsSuspended)
            $hold=[Diagnostics.Stopwatch]::StartNew()
            while ($hold.Elapsed.TotalSeconds -lt 1.5) { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50 }
            Assert-RecordingSmoke ($jobA.State -eq 'transcribing' -and $jobA.Paused -and $runnerA.IsSuspended -and -not $runnerA.HasExited) ('A moved while B recorded: '+$jobA.State)
            # Stop B: the stop part queues B's job and resumes A after B's drain.
            $btnRecord.PerformClick()
            Assert-RecordingSmoke (-not $script:recordingSessionActive -and $btnRecord.Enabled -and $btnRecord.Text -eq 'Record') 'Record was not usable right after B''s Stop'
            Assert-RecordingSmoke (-not $jobA.Paused -and -not $runnerA.IsSuspended) 'A was still paused after B''s Stop'
            $active=@(Get-ActiveFinalPassJobs)
            Assert-RecordingSmoke ($active.Count -eq 2 -and [object]::ReferenceEquals($active[0],$jobA)) ('Jobs after B''s Stop: '+$active.Count)
            $jobB=$active[1]
            Wait-RecordingSmokeJobs 240 'A then B'
            $script:recordingSmokeResult.Feed=$txtLiveFeed.Text
            Assert-RecordingSmoke ($jobA.State -eq 'done' -and $jobB.State -eq 'done') ('Final passes A='+$jobA.State+' '+$jobA.Error+' B='+$jobB.State+' '+$jobB.Error)
            Assert-RecordingSmoke ((@($script:recordingSmokeEndOrder) -join ',') -eq ([string]$jobA.Id+','+[string]$jobB.Id)) ('End order '+(@($script:recordingSmokeEndOrder) -join ',')+'; A='+$jobA.Id+' B='+$jobB.Id)
            $transcriptB=Join-Path $ResultDir 'Recording_smokeB_Transcript.txt'
            foreach ($c in @(@($master,$transcript,$dirA),@($masterB,$transcriptB,$dirB))) {
                Assert-RecordingSmoke (Test-Path -LiteralPath $c[1] -PathType Leaf) ('No final transcript '+$c[1])
                $text=Get-Content -LiteralPath $c[1] -Raw -Encoding UTF8
                Assert-RecordingSmoke ($text.Contains('Master audio  : '+$c[0]) -and $text -match 'LIVE SESSION TRANSCRIPT') ('Transcript '+$c[1]+' does not name its own master')
                $st=Get-Content -LiteralPath (Join-Path $c[2] 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                Assert-RecordingSmoke ($st.finished -eq $true -and $st.finalTranscript -eq $c[1]) ('Status of '+$c[2]+': finished='+$st.finished+' final='+$st.finalTranscript)
            }
            Assert-RecordingSmoke ([AudioEngine.LiveStore]::PointerNames([string]$script:LivePointerPath,$dirB)) 'The pointer does not name B''s session'
            $ptr=Get-Content -LiteralPath $script:LivePointerPath -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-RecordingSmoke ($ptr.sessionDir -eq $dirB) ('Pointer names '+$ptr.sessionDir)
            Assert-RecordingSmoke (@($script:childProcs).Count -eq 0) 'Back-to-back left process runners behind'
            Assert-RecordingSmoke (@(Get-ChildItem -LiteralPath $ResultDir -Filter '*.ats-job.lock').Count -eq 0) 'Back-to-back left output reservations behind'
            if (Test-Path -LiteralPath $script:tempDir) {
                Assert-RecordingSmoke (@(Get-ChildItem -LiteralPath $script:tempDir -Filter 'ats_final_*').Count -eq 0) 'Back-to-back left temporary final-pass audio behind'
            }
            $script:recordingSmokeResult.BackToBack=$true
            $script:recordingSmokeResult.Transcript=$transcript
            $script:recordingSmokeResult.TranscriptB=$transcriptB
            $script:recordingSmokeResult.Success=$true
            $script:recordingSmokeResult.Message='A was paused during B and resumed after B''s drain; A then B finished with their own files, status and the pointer on B'
            return
        }
        if ($Case -ne 'CloseDuringFinalization') {
            $pump=[Diagnostics.Stopwatch]::StartNew()
            while (@(Get-ActiveFinalPassJobs).Count -gt 0) {
                if ($pump.Elapsed.TotalSeconds -gt 240) { throw ('The final pass job did not finish within 240 s. '+$txtLiveFeed.Text) }
                [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50
            }
            $script:recordingSmokeResult.Feed=$txtLiveFeed.Text
        }
        Assert-RecordingSmoke (-not $script:recordingSessionActive -and $btnRecord.Enabled -and $btnRecord.Text -eq 'Record') 'Stop did not restore the recording controls'
        Assert-RecordingSmoke (-not [AudioEngine.CoreAudio]::IsRecording -and -not [AudioEngine.CoreAudio]::IsMonitoring) 'Stop test unexpectedly activated audio hardware'
        Assert-RecordingSmoke ((Get-FileHash -LiteralPath $master -Algorithm SHA256).Hash -eq $masterHash) 'Stop changed or removed the master recording'
        Assert-RecordingSmoke (@($script:childProcs).Count -eq 0) 'Stop left process runners behind'
        Assert-RecordingSmoke (@(Get-ChildItem -LiteralPath $ResultDir -Filter '*.ats-job.lock').Count -eq 0) 'Stop left output reservations behind'
        if (Test-Path -LiteralPath $script:tempDir) {
            Assert-RecordingSmoke (@(Get-ChildItem -LiteralPath $script:tempDir -Filter 'ats_final_*.wav*').Count -eq 0) 'Stop left temporary final-pass audio behind'
        }
        if ($Case -eq 'CloseDuringFinalization') {
            Assert-RecordingSmoke ($script:recordingSmokeCloseRequested -and $script:recordingSmokeCloseDeferred) 'Close disposed the form during finalization instead of deferring cancellation'
            # ShowDialog hides/disposes only after this enclosing Idle callback
            # returns. Its accepted second FormClosing is observable right now.
            Assert-RecordingSmoke $script:recordingSmokeCloseAccepted 'Close was not honored after finalization unwound'
            # Residual I1: the close does not cancel the stopped meeting. Its final pass was queued,
            # the close then asked about it (spec 5.7), and only the answer Close ended it.
            $closeJobs=@($script:finalJobs)
            Assert-RecordingSmoke ($closeJobs.Count -eq 1) ('Final pass jobs after a close during Stop: '+$closeJobs.Count)
            Assert-RecordingSmoke (@($script:PromptLog | Where-Object { $_ -eq 'close-jobs' }).Count -eq 1) ('close-jobs prompts: '+(@($script:PromptLog) -join ','))
            Assert-RecordingSmoke ($closeJobs[0].State -eq 'cancelled') ('The close left the final pass '+$closeJobs[0].State)
            Assert-RecordingSmoke (-not (Test-Path -LiteralPath $transcript)) 'Cancelled finalization wrote a transcript'
            Assert-RecordingSmoke ($txtLiveFeed.Text -notmatch 'Cancelled by user') ('The stop was cancelled instead of finished: '+$txtLiveFeed.Text)
            $script:recordingSmokeResult.CloseDeferred=$true
        } elseif ($Case -in @('SingleModel','MultipleModels')) {
            Assert-RecordingSmoke ($pillLive.Caption -eq 'Complete') ('Recording final pass did not complete. '+$txtLiveFeed.Text)
            foreach ($item in $selection) { Assert-RecordingSmoke (-not [string]::IsNullOrWhiteSpace($item.File)) 'An installed model could not be selected' }
            Assert-RecordingSmoke (Test-Path -LiteralPath $transcript -PathType Leaf) ('No final transcript. '+$txtLiveFeed.Text)
            $text=Get-Content -LiteralPath $transcript -Raw -Encoding UTF8
            Assert-RecordingSmoke ($text -match 'country' -and $text -match 'LIVE SESSION TRANSCRIPT' -and $text -match '\[END OF TRANSCRIPT\]') 'Expected complete JFK recording transcript was missing'
            $parsed=Get-Content -LiteralPath $json -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-RecordingSmoke (@($parsed.transcription).Count -gt 0) 'Final JSON contains no transcription segments'
            Assert-RecordingSmoke ($script:FfmpegPath -and $txtLiveFeed.Text -cmatch 'Running Final Pass') 'Real FFmpeg/Whisper recording path was not used'
            $script:recordingSmokeResult.Transcript=$transcript
            $script:recordingSmokeResult.Json=$json
            $script:recordingSmokeResult.Segments=@($parsed.transcription).Count
        } else {
            Assert-RecordingSmoke ($pillLive.Caption -ne 'Complete' -and -not (Test-Path -LiteralPath $transcript)) 'A failed final pass reported success or wrote a transcript'
            $expected= switch ($Case) {
                'ZeroModels' { 'model' }
                'MissingEngine' { 'whisper-cli.exe.*not found|not found.*whisper-cli.exe' }
                'EngineFailure' { 'exit|failed|error' }
                'MalformedJson' { 'JSON|ConvertFrom-Json|Invalid|primitive|serialization' }
                'MissingModel' { 'model|failed|exit' }
            }
            Assert-RecordingSmoke ($txtLiveFeed.Text -match '\[error\]' -and $txtLiveFeed.Text -match $expected) ('Missing actionable error diagnostic. '+$txtLiveFeed.Text)
            Assert-RecordingSmoke ($pillLive.Caption -eq 'Failed') 'Failed finalization did not display its failure state'
            if ($Case -eq 'ZeroModels') {
                foreach ($item in $selection) { Assert-RecordingSmoke ($null -eq $item.File) 'Zero-model selection returned a model' }
            }
        }
        # A close during Stop is not a failed final pass any more (residual I1): like CloseWithFinalPass,
        # the owner's Close ended a queued job, so there is no failure log beside the recording.
        if ($Case -notin @('SingleModel','MultipleModels','CloseDuringFinalization')) {
            $diagnostic=$master+'.transcription.log'
            Assert-RecordingSmoke (Test-Path -LiteralPath $diagnostic -PathType Leaf) 'Failed finalization did not preserve a diagnostic log beside the recording'
            $diagnosticText=Get-Content -LiteralPath $diagnostic -Raw -Encoding UTF8
            Assert-RecordingSmoke ($diagnosticText.Contains($master) -and $diagnosticText.Length -gt $master.Length) 'Diagnostic log omitted the audio path or failure details'
            $script:recordingSmokeResult.DiagnosticLog=$diagnostic
        }
        if (-not $form.IsDisposed) {
            $bitmap=New-Object Drawing.Bitmap($form.Width,$form.Height)
            try { $form.DrawToBitmap($bitmap,(New-Object Drawing.Rectangle(0,0,$form.Width,$form.Height)));$bitmap.Save((Join-Path $ResultDir 'recording-main-ui.png')) } finally { $bitmap.Dispose() }
        }
        $script:recordingSmokeResult.Success=$true
        $script:recordingSmokeResult.Message=if ($Case -in @('SingleModel','MultipleModels')) {
            'Actual Stop button, JFK final transcript and cleanup checks passed'
        } elseif ($Case -eq 'CloseDuringFinalization') {
            'Close deferred until Stop finished, queued the final pass, asked, then cancelled it and cleaned up'
        } else { 'Actual Stop button preserved the recording and reported the expected failure' }
    } catch {
        $script:recordingSmokeResult.Message=$_.Exception.Message
        $script:recordingSmokeResult.ErrorPosition=$_.InvocationInfo.PositionMessage
    } finally {
        $script:recordingSessionActive=$false
        $script:recordingSmokeResult.Feed=$txtLiveFeed.Text
        try { $script:recordingSmokeResult | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $resultFile -Encoding UTF8 }
        finally { if (-not $form.IsDisposed) { $form.Close() } }
    }
})
# Prompt answers are preset before the app loads (its STATE keeps a preset table).
if ($Case -eq 'CloseWithFinalPass') { $script:PromptAnswers=@{'close-jobs'=@('Keep Open','Close')} }
# A close during Stop's drain finishes the Stop first; the close that follows asks about its final pass.
if ($Case -eq 'CloseDuringFinalization') { $script:PromptAnswers=@{'close-jobs'='Close'} }
# A failed BackToBack check closes with jobs still running; answer instead of hanging hidden.
if ($Case -eq 'BackToBack') { $script:PromptAnswers=@{'close-jobs'='Close'} }
try { . (Join-Path $InstallDir 'Transcriber-UI.ps1') }
catch { $script:recordingSmokeResult.Message=$_.Exception.Message;$script:recordingSmokeResult | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $resultFile -Encoding UTF8;exit 1 }
if (-not $script:recordingSmokeResult.Success) { exit 1 }
