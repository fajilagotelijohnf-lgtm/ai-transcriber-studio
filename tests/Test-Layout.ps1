param(
    [string]$SourcePath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'resources\Transcriber-UI.ps1'),
    [string]$ResultDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'test-results\layout')
)
$ErrorActionPreference = 'Stop'
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Run with powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -File tests\Test-Layout.ps1' }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$source = [IO.File]::ReadAllText([IO.Path]::GetFullPath($SourcePath))
$tokens = $null; $parseErrors = $null
$null = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ('UI parse error: ' + $parseErrors[0].Message) }

# Execute only the real visual construction code. No application settings,
# AudioEngine, audio devices, lifecycle handlers, timers or child processes run.
$helperStart = $source.IndexOf('function C (')
$helperEnd = $source.IndexOf('#  TOOL / MODEL DISCOVERY')
$shellStart = $source.IndexOf('$M      = 24')
$shellEnd = $source.IndexOf('#  STATE')
if ($helperStart -lt 0 -or $helperEnd -le $helperStart -or $shellStart -lt 0 -or $shellEnd -le $shellStart) { throw 'Cannot find isolated visual construction boundaries' }
$helpers = $source.Substring($helperStart, $helperEnd - $helperStart)
$shell = $source.Substring($shellStart, $shellEnd - $shellStart)
$WhisperDir = Join-Path $ResultDir 'empty-app'
[void][IO.Directory]::CreateDirectory($WhisperDir)
$script:Settings = @{UseSystem=$false;UseMic=$false;SaveFolder='';Vocabulary='';FileVocabulary=''}
. ([scriptblock]::Create($helpers))

$probe = New-Object Windows.Forms.Form
$graphics = $probe.CreateGraphics()
try { $hostDpi = [double]$graphics.DpiX } finally { $graphics.Dispose(); $probe.Dispose() }
$script:layoutPass = 0
$script:layoutFail = 0
$script:layoutSamples = New-Object Collections.ArrayList
$script:layoutFailures = New-Object Collections.ArrayList
$paintMethod = [Windows.Forms.Control].GetMethod('OnPaint', [Reflection.BindingFlags]'NonPublic,Instance')
function Require-Layout([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Check-Layout([string]$Name, [scriptblock]$Body) {
    try { & $Body; $script:layoutPass++; Write-Output ('PASS ' + $Name) }
    catch {
        $script:layoutFail++
        [void]$script:layoutFailures.Add([ordered]@{Name=$Name;Message=$_.Exception.Message})
        Write-Output ('FAIL ' + $Name + ': ' + $_.Exception.Message)
    }
}
function Assert-LayoutBody($Body, $RunCard, $Log, $Action, [double]$Scale) {
    Require-Layout ($Body.Parent -eq $contentViewport) 'Tab body must be in the scroll viewport'
    Require-Layout ($Log.Height -ge [Math]::Floor(160 * $Scale)) ('Transcript/status area collapsed: ' + $Log.Bounds)
    Require-Layout ($Action.Top -ge $Log.Bottom + [Math]::Floor(8 * $Scale)) 'Action overlaps the transcript/status area'
    Require-Layout ($Action.Bottom -le $RunCard.ClientSize.Height) 'Action extends outside its card'
    Require-Layout ($RunCard.Bottom -le $Body.Height) 'Run card extends outside its tab canvas'
    Require-Layout ($contentViewport.AutoScroll) 'Tab viewport must scroll when the canvas cannot fit'
    # AutoScrollMinSize is a physical extent and must include both the entire
    # canvas and the lower/right margins, even with a nested action button.
    Require-Layout ($contentViewport.AutoScrollMinSize.Height -ge $Body.Height + [Math]::Floor(20 * $Scale)) 'Bottom action is not reachable with a lower margin'
    Require-Layout ($contentViewport.AutoScrollMinSize.Width -ge $Body.Width + [Math]::Floor(40 * $Scale)) 'Right edge is not reachable with side margins'
}

# These exercise the same WinForms DPI scale operation without changing the
# user's monitor configuration. Fonts remain rendered at the host monitor DPI;
# this suite verifies geometry, not high-DPI raster/text rendering.
foreach ($targetDpi in @(96,120,144,192)) {
    $scale = $targetDpi / 96.0
    $baseline = ($hostDpi / $scale).ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    $caseShell = [regex]::Replace($shell,
        '\[System\.Drawing\.SizeF\]::new\(96,\s*96\)',
        ('[System.Drawing.SizeF]::new(' + $baseline + ', ' + $baseline + ')'))
    # Layout's scale must agree with the simulated AutoScaleDimensions ratio.
    $caseShell = $caseShell.Replace('$form.CurrentAutoScaleDimensions.Width', [string]$targetDpi)
    foreach ($workSize in @(@(1366,728),@(1920,1040))) {
        $area = New-Object Drawing.Rectangle(73,41,$workSize[0],$workSize[1])
        $label = ('{0} DPI / workarea {1}x{2}' -f $targetDpi,$workSize[0],$workSize[1])
        $form = $null
        try {
            . ([scriptblock]::Create($caseShell))
            $form.ResumeLayout($true)
            Check-Layout ($label + ' construction scales the whole tree together') {
                Require-Layout ($header.Width -eq $form.ClientSize.Width) ('Mixed DPI construction leaves blank width: header=' + $header.Width + ', client=' + $form.ClientSize.Width)
            }
            if (-not (Get-Command Update-AppLayout -ErrorAction SilentlyContinue)) { throw 'Missing Update-AppLayout scroll and workarea helper' }
            Update-AppLayout -WorkingArea $area -ConstrainWindow
            Check-Layout ($label + ' startup fills width and fits workarea') {
                Require-Layout ($header.Width -eq $form.ClientSize.Width) ('Header leaves blank width: header=' + $header.Width + ', client=' + $form.ClientSize.Width)
                Require-Layout ($tabStrip.Width -eq $form.ClientSize.Width) 'Tab strip leaves blank width'
                Require-Layout ($form.Width -le $area.Width -and $form.Height -le $area.Height) 'Window exceeds workarea'
                Require-Layout ($form.Left -ge $area.Left -and $form.Top -ge $area.Top -and $form.Right -le $area.Right -and $form.Bottom -le $area.Bottom) 'Window lies outside workarea'
                Require-Layout ($contentViewport.Bottom -le $form.ClientSize.Height) 'Viewport extends below client area'
            }
            Check-Layout ($label + ' custom paints scale and restore graphics state') {
                $vuSys.Level = 0.55; $vuSys.Peak = 0.7
                $progressBar.Value = 0.6
                $pillLive.Tone = 'rec'; $pillLive.Pulse = 0.5
                $pillLag.Tone = 'busy'; $pillLag.Caption = 'Live 7.3 s'
                foreach ($control in @($header,$secAudio,$btnTabLive,$vuSys,$progressBar,$pillLive,$pillLag,$btnDoneList,$btnDoneSave)) {
                    # Render only our own isolated control into a memory bitmap.
                    # This never reads the desktop or another application's UI.
                    $bitmap = [Drawing.Bitmap]::new($control.Width,$control.Height)
                    $graphics = [Drawing.Graphics]::FromImage($bitmap)
                    $paintArgs = [Windows.Forms.PaintEventArgs]::new($graphics,[Drawing.Rectangle]::new(0,0,$bitmap.Width,$bitmap.Height))
                    try {
                        $unit = $graphics.PageUnit
                        $transform = $graphics.Transform.Elements -join ','
                        $previousErrors = $Error.Count
                        $null = $paintMethod.Invoke($control,@($paintArgs))
                        Require-Layout ($Error.Count -eq $previousErrors) 'A custom paint handler raised an error'
                        Require-Layout ($graphics.PageUnit -eq $unit -and ($graphics.Transform.Elements -join ',') -eq $transform) 'A custom paint handler leaked its Graphics transform'
                    } finally { $paintArgs.Dispose(); $graphics.Dispose(); $bitmap.Dispose() }
                }
                $paintFont = Get-AppPaintFont $FontTitle
                Require-Layout ([Object]::ReferenceEquals($paintFont,(Get-AppPaintFont $FontTitle))) 'Repaints allocate another font instead of reusing the cache'
                Require-Layout ($paintFont.Unit -eq [Drawing.GraphicsUnit]::Pixel) 'Paint fonts must use pixels to avoid a second DPI expansion'
                Require-Layout ([Math]::Abs($paintFont.Size - $FontTitle.SizeInPoints * 96.0 / 72.0) -lt 0.01) 'Paint font has the wrong logical pixel size'
            }
            Check-Layout ($label + ' Record button is 40% of the bottom row') {
                $share = $btnRecord.Width / [double]($btnCopyAudio.Right - $btnRecord.Left)
                Require-Layout ([Math]::Abs($share - 0.40) -lt 0.02) ('Record share is ' + [Math]::Round($share, 3))
            }
            $sizes = @(@($form.ClientSize.Width,$form.ClientSize.Height),@(960,600),@(1280,900),@(640,480))
            foreach ($size in $sizes) {
                $form.ClientSize = New-Object Drawing.Size($size[0],$size[1])
                Update-AppLayout -WorkingArea $area
                $sizeLabel = $label + (' / client {0}x{1}' -f $form.ClientSize.Width,$form.ClientSize.Height)
                Check-Layout ($sizeLabel + ' live transcript remains reachable') { Assert-LayoutBody $pnlLive $cardFeed $txtLiveFeed $btnRecord $scale }
                Check-Layout ($sizeLabel + ' copy buttons sit in the feed card below the log') {
                    foreach ($b in @($btnCopyAi,$btnSnapshot,$btnCopyAudio)) {
                        Require-Layout ($b.Parent -eq $cardFeed) 'Copy button is not inside the feed card'
                        Require-Layout ($b.Top -ge $txtLiveFeed.Bottom + [Math]::Floor(8 * $scale)) 'Copy button overlaps the transcript log'
                        Require-Layout ($b.Bottom -le $cardFeed.ClientSize.Height -and $b.Right -le $cardFeed.ClientSize.Width) 'Copy button is outside the feed card'
                    }
                    Require-Layout ($btnRecord.Right -le $btnCopyAi.Left -and $btnCopyAi.Right -le $btnSnapshot.Left -and $btnSnapshot.Right -le $btnCopyAudio.Left) 'Bottom-row buttons overlap'
                    Require-Layout ($btnCopyAi.Width -ge [Math]::Floor(180 * $scale)) 'Copy for AI button is too narrow for its label'
                    $zone = Get-SplitArrowZone $btnCopyAi.Width $btnCopyAi.Height
                    foreach ($lbl in @('Copy for AI (5 min)','Copy for AI (15 min)','Copy for AI (buong meeting)')) {
                        $glyph = Get-SplitArrowGlyphBounds $btnCopyAi.Width $btnCopyAi.Height $btnCopyAi.Font
                        Require-Layout ($zone.Contains($glyph)) ('Arrow glyph is outside the arrow hit zone for ' + $lbl)
                        $tw = [Windows.Forms.TextRenderer]::MeasureText($lbl, $btnCopyAi.Font).Width
                        Require-Layout ($tw -le $zone.Left - [Math]::Floor(8 * $scale)) ('Label overlaps the arrow zone: ' + $lbl)
                    }
                    # Task 15: Copy audio is a split button too; its face stays 'Copy audio' until Task 19.
                    Require-Layout ($btnCopyAudio.SplitArrow -and $btnCopyAudio.ContextMenuStrip -eq $mnuCopyAudio) 'Copy audio is not a split button with its quick menu'
                    $zoneA = Get-SplitArrowZone $btnCopyAudio.Width $btnCopyAudio.Height
                    $glyphA = Get-SplitArrowGlyphBounds $btnCopyAudio.Width $btnCopyAudio.Height $btnCopyAudio.Font
                    Require-Layout ($zoneA.Contains($glyphA)) 'Copy audio arrow glyph is outside its hit zone'
                    $tw = [Windows.Forms.TextRenderer]::MeasureText($btnCopyAudio.Text, $btnCopyAudio.Font).Width
                    Require-Layout ($btnCopyAudio.Text -eq 'Copy audio' -and $tw -le $zoneA.Left - [Math]::Floor(8 * $scale)) ('Copy audio label overlaps its arrow zone: ' + $tw + ' in ' + $zoneA.Left)
                    $tw = [Windows.Forms.TextRenderer]::MeasureText($btnSnapshot.Text, $btnSnapshot.Font).Width
                    Require-Layout ($tw -le $btnSnapshot.Width - [Math]::Floor(16 * $scale)) ('Snapshot label does not fit: ' + $tw + ' in ' + $btnSnapshot.Width)
                }
                Check-Layout ($sizeLabel + ' settings panel fits and every section is reachable') {
                    $sections = @($secAudio,$secEngine,$secFinal,$secLang,$secCapture,$secSaving,$secModels)
                    $pnlSettings.Visible = $true
                    try {
                        Require-Layout ($pnlSettings.Parent -eq $form) 'Settings panel is not an overlay on the form'
                        Require-Layout ($pnlSettings.Right -eq $contentViewport.Right) ('Settings panel is not docked to the right of the content: ' + $pnlSettings.Bounds + ' vs ' + $contentViewport.Bounds)
                        Require-Layout ($pnlSettings.Top -ge $header.Bottom) ('Settings panel covers the header: ' + $pnlSettings.Bounds)
                        Require-Layout ($pnlSettings.Left -ge 0 -and $pnlSettings.Bottom -le $form.ClientSize.Height) ('Settings panel is outside the window: ' + $pnlSettings.Bounds + ' in ' + $form.ClientSize)
                        Require-Layout ($pnlSettings.Width -le [Math]::Round(440 * $scale)) ('Settings panel is wider than 440: ' + $pnlSettings.Width)
                        Require-Layout ($pnlSettings.AutoScroll) 'Settings panel does not scroll'
                        $inner = $pnlSettings.Width - [Windows.Forms.SystemInformation]::VerticalScrollBarWidth
                        for ($i = 0; $i -lt $sections.Count; $i++) {
                            $sec = $sections[$i]
                            Require-Layout ($sec.Parent -eq $pnlSettings) ('Section is not in the settings panel: ' + $sec.CardTitle)
                            Require-Layout ($sec.Left -ge 0 -and $sec.Right -le $inner) ('Section is clipped by the panel or its scroll bar: ' + $sec.CardTitle + ' ' + $sec.Bounds + ' in ' + $inner)
                            if ($i -gt 0) { Require-Layout ($sec.Top -ge $sections[$i - 1].Bottom) ('Sections overlap: ' + $sections[$i - 1].CardTitle + ' / ' + $sec.CardTitle) }
                            $kids = @($sec.Controls)
                            foreach ($c in $kids) {
                                Require-Layout ($c.Left -ge 0 -and $c.Top -ge 0) ('Settings control starts outside its section: ' + $c.Text + ' ' + $c.Bounds)
                                Require-Layout ($c.Right -le $sec.ClientSize.Width - [Math]::Floor(16 * $scale)) ('Settings control is clipped by the section edge: ' + $sec.CardTitle + ' / ' + $c.Text + ' ' + $c.Bounds + ' in ' + $sec.ClientSize)
                                Require-Layout ($c.Bottom -le $sec.Height) ('Settings control extends below its section: ' + $sec.CardTitle + ' / ' + $c.Text + ' ' + $c.Bounds + ' in ' + $sec.Size)
                            }
                            for ($a = 0; $a -lt $kids.Count; $a++) { for ($b = $a + 1; $b -lt $kids.Count; $b++) {
                                Require-Layout (-not $kids[$a].Bounds.IntersectsWith($kids[$b].Bounds)) ('Settings controls overlap: ' + $sec.CardTitle + ' / ' + $kids[$a].Text + ' ' + $kids[$a].Bounds + ' / ' + $kids[$b].Text + ' ' + $kids[$b].Bounds)
                            } }
                        }
                        Require-Layout ($pnlSettings.AutoScrollMinSize.Height -ge $sections[-1].Bottom) ('Last section is not reachable: ' + $pnlSettings.AutoScrollMinSize + ' vs ' + $sections[-1].Bounds)
                        Require-Layout ($cmbSnapTarget.Width -ge [Math]::Floor(240 * $scale)) ('Snapshot target too narrow: ' + $cmbSnapTarget.Width)
                    } finally { $pnlSettings.Visible = $false }
                }
                Check-Layout ($sizeLabel + ' lag pill and banner fit the feed card') {
                    $gap = [Math]::Floor(8 * $scale)
                    Require-Layout ($pillLag.Parent -eq $cardFeed -and $lblStreamInfo.Parent -eq $cardFeed) 'Lag pill or stream info is not in the feed card'
                    Require-Layout ($pillLag.Left -ge $pillLive.Right + $gap) ('Lag pill overlaps the state pill: ' + $pillLag.Bounds + ' vs ' + $pillLive.Bounds)
                    Require-Layout ($lblStreamInfo.Left -ge $pillLag.Right + $gap) ('Stream info sits under the lag pill: ' + $lblStreamInfo.Bounds + ' vs ' + $pillLag.Bounds)
                    # Task 17: the quick language selector sits in the feed header until Task 18's control bar.
                    Require-Layout ($cmbLang.Parent -eq $cardFeed) 'Quick language selector is not in the feed card'
                    Require-Layout ($lblStreamInfo.Right -le $cmbLang.Left) ('Stream info overlaps the language selector: ' + $lblStreamInfo.Bounds + ' vs ' + $cmbLang.Bounds)
                    Require-Layout ($cmbLang.Right -le $lblDuration.Left) ('Language selector overlaps the timer: ' + $cmbLang.Bounds + ' vs ' + $lblDuration.Bounds)
                    Require-Layout ($cmbLang.Bottom -le $txtLiveFeed.Top) ('Language selector overlaps the transcript: ' + $cmbLang.Bounds + ' vs ' + $txtLiveFeed.Bounds)
                    Require-Layout ($cmbLang.Width -ge [Math]::Floor(120 * $scale)) ('Language selector too narrow: ' + $cmbLang.Width)
                    Require-Layout ($pillLag.Top -eq $pillLive.Top -and $pillLag.Height -eq $pillLive.Height) 'Lag pill is not aligned with the state pill'
                    $oldTop = $txtLiveFeed.Top; $oldBottom = $txtLiveFeed.Bottom
                    $btnBannerAction.Text = 'Lumipat sa Small ngayon'; $btnBannerAlt.Text = 'Hindi'
                    Set-FeedBanner $true
                    try {
                        Require-Layout ($pnlBanner.Parent -eq $cardFeed) 'Banner is not in the feed card'
                        Require-Layout ($pnlBanner.Left -ge 0 -and $pnlBanner.Right -le $cardFeed.ClientSize.Width -and $pnlBanner.Bottom -le $cardFeed.ClientSize.Height) ('Banner is outside the feed card: ' + $pnlBanner.Bounds)
                        Require-Layout ($pnlBanner.Top -ge $pillLive.Bottom -and $pnlBanner.Top -ge $lblDuration.Bottom) 'Banner overlaps the header row'
                        Require-Layout ($pnlBanner.Bottom -le $txtLiveFeed.Top) ('Banner overlaps the transcript: ' + $pnlBanner.Bounds + ' vs ' + $txtLiveFeed.Bounds)
                        Require-Layout ($txtLiveFeed.Top -ge $oldTop + $pnlBanner.Height) 'Transcript did not move down by the banner height'
                        Require-Layout ($txtLiveFeed.Bottom -eq $oldBottom) 'Transcript bottom moved with the banner'
                        $inner = @($lblBanner,$btnBannerAlt,$btnBannerAction,$btnBannerClose)
                        foreach ($c in $inner) {
                            Require-Layout ($c.Parent -eq $pnlBanner) 'Banner control is not in the banner'
                            Require-Layout ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $pnlBanner.ClientSize.Width -and $c.Bottom -le $pnlBanner.ClientSize.Height) ('Banner control is clipped: ' + $c.Text + ' ' + $c.Bounds + ' in ' + $pnlBanner.ClientSize)
                        }
                        for ($i = 0; $i -lt $inner.Count; $i++) { for ($j = $i + 1; $j -lt $inner.Count; $j++) {
                            Require-Layout (-not $inner[$i].Bounds.IntersectsWith($inner[$j].Bounds)) ('Banner controls overlap: ' + $inner[$i].Text + ' / ' + $inner[$j].Text)
                        } }
                        foreach ($b in @($btnBannerAlt,$btnBannerAction)) {
                            $tw = [Windows.Forms.TextRenderer]::MeasureText($b.Text, $b.Font).Width
                            Require-Layout ($tw -le $b.Width - $gap) ('Banner button label does not fit: ' + $b.Text + ' ' + $tw + ' in ' + $b.Width)
                        }
                        Require-Layout ($lblBanner.Width -ge [Math]::Floor(240 * $scale)) ('Banner text area too narrow: ' + $lblBanner.Width)
                    } finally { Set-FeedBanner $false }
                    Require-Layout ($txtLiveFeed.Top -eq $oldTop -and $txtLiveFeed.Bottom -eq $oldBottom) ('Transcript did not move back: ' + $txtLiveFeed.Bounds)
                }
                Check-Layout ($sizeLabel + ' Tapos na panel fits') {
                    $gap = [Math]::Floor(8 * $scale)
                    $oldFeed = $txtLiveFeed.Bounds; $oldCanvas = $pnlLive.Height; $oldRecord = $btnRecord.Bounds
                    $lblDoneTitle.Text = [string][char]0x2713 + ' Tapos na ang recording ' + [char]0xB7 + ' 42:10'
                    $lblDoneProgress.Text = 'Ginagawa ang final transcript' + [char]0x2026 + ' 63%'
                    $lblDoneFiles.Text = 'Ililipat: Audio (.wav) ' + [char]0xB7 + ' Final transcript (.txt) ' + [char]0xB7 + ' Live notes (transcript.md + status + metrics) ' + [char]0xB7 + ' Snapshots ' + [char]0xB7 + ' Screen recording (.mp4)'
                    $inner = @($lblDoneTitle,$lblDoneCost,$lblDoneProgress,$lblDoneNameCap,$txtDoneName,$lblDoneFolderCap,$txtDoneFolder,$btnDoneBrowse,$lblDoneFiles,$btnDoneSave,$btnDoneOpen,$btnDoneNew)
                    $assertPanel = {
                        Require-Layout ($pnlDone.Parent -eq $cardFeed) 'Tapos na panel is not in the feed card'
                        Require-Layout ($pnlDone.Left -ge 0 -and $pnlDone.Right -le $cardFeed.ClientSize.Width -and $pnlDone.Bottom -le $cardFeed.ClientSize.Height) ('Panel is outside the feed card: ' + $pnlDone.Bounds)
                        Require-Layout ($pnlDone.Top -ge $pillLive.Bottom -and $pnlDone.Top -ge $lblDuration.Bottom) 'Panel overlaps the header row'
                        Require-Layout ($pnlDone.Bottom + $gap -le $txtLiveFeed.Top) ('Panel overlaps the transcript: ' + $pnlDone.Bounds + ' vs ' + $txtLiveFeed.Bounds)
                        Require-Layout ($txtLiveFeed.Height -ge [Math]::Floor(120 * $scale)) ('Transcript too short under the panel: ' + $txtLiveFeed.Height)
                        Require-Layout ($btnRecord.Top -ge $txtLiveFeed.Bottom + $gap) 'Record overlaps the transcript under the panel'
                        Require-Layout ($btnRecord.Bottom -le $cardFeed.ClientSize.Height) 'Record is outside the feed card under the panel'
                        Require-Layout ($cardFeed.Bottom -le $pnlLive.Height) 'Feed card extends outside the canvas under the panel'
                        Require-Layout ($contentViewport.AutoScrollMinSize.Height -ge $pnlLive.Height + [Math]::Floor(20 * $scale)) 'The grown canvas is not reachable with a lower margin'
                        $right = $pnlDone.ClientSize.Width - [Math]::Floor(16 * $scale)
                        foreach ($c in $inner) {
                            Require-Layout ($c.Parent -eq $pnlDone) ('Panel control is not in the panel: ' + $c.Text)
                            Require-Layout ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $right -and $c.Bottom -le $pnlDone.ClientSize.Height) ('Panel control is clipped: ' + $c.Text + ' ' + $c.Bounds + ' in ' + $pnlDone.ClientSize)
                        }
                        for ($i = 0; $i -lt $inner.Count; $i++) { for ($j = $i + 1; $j -lt $inner.Count; $j++) {
                            Require-Layout (-not $inner[$i].Bounds.IntersectsWith($inner[$j].Bounds)) ('Panel controls overlap: ' + $inner[$i].Text + ' ' + $inner[$i].Bounds + ' / ' + $inner[$j].Text + ' ' + $inner[$j].Bounds)
                        } }
                        foreach ($b in @($btnDoneBrowse,$btnDoneSave,$btnDoneOpen,$btnDoneNew)) {
                            foreach ($t in @($b.Text,$(if ($b -eq $btnDoneNew) { 'Itago' }))) {
                                if (-not $t) { continue }
                                $tw = [Windows.Forms.TextRenderer]::MeasureText($t, $b.Font).Width
                                Require-Layout ($tw -le $b.Width - $gap) ('Panel button label does not fit: ' + $t + ' ' + $tw + ' in ' + $b.Width)
                            }
                        }
                        foreach ($c in @($lblDoneNameCap,$lblDoneFolderCap)) {
                            $tw = [Windows.Forms.TextRenderer]::MeasureText($c.Text, $c.Font).Width
                            Require-Layout ($tw -le $c.Width) ('Panel caption does not fit: ' + $c.Text)
                        }
                        Require-Layout ($txtDoneName.Width -ge [Math]::Floor(200 * $scale)) ('Name field too narrow: ' + $txtDoneName.Width)
                        Require-Layout ($txtDoneFolder.Width -ge [Math]::Floor(160 * $scale)) ('Folder field too narrow: ' + $txtDoneFolder.Width)
                        Require-Layout ($lblDoneTitle.Width -ge [Math]::Floor(240 * $scale)) ('Panel title too narrow: ' + $lblDoneTitle.Width)
                    }
                    Set-DonePanel $true
                    try {
                        & $assertPanel
                        # With the lag banner too: banner, panel and transcript stack top to bottom.
                        $btnBannerAction.Text = 'Lumipat sa Small ngayon'; $btnBannerAlt.Text = ''
                        Set-FeedBanner $true
                        try {
                            & $assertPanel
                            Require-Layout ($pnlBanner.Top -ge $pillLive.Bottom) 'Banner overlaps the header row under the panel'
                            Require-Layout ($pnlBanner.Bottom + $gap -le $pnlDone.Top) ('Banner overlaps the panel: ' + $pnlBanner.Bounds + ' vs ' + $pnlDone.Bounds)
                        } finally { Set-FeedBanner $false }
                        & $assertPanel
                    } finally { Set-DonePanel $false }
                    Require-Layout ($txtLiveFeed.Bounds -eq $oldFeed) ('Transcript did not move back: ' + $txtLiveFeed.Bounds + ' vs ' + $oldFeed)
                    Require-Layout ($pnlLive.Height -eq $oldCanvas) ('Canvas did not shrink back: ' + $pnlLive.Height + ' vs ' + $oldCanvas)
                    Require-Layout ($btnRecord.Bounds -eq $oldRecord) 'Record did not move back'
                    # A relayout while the panel shows starts from the plain layout again.
                    Set-DonePanel $true
                    try { Update-AppLayout -WorkingArea $area; & $assertPanel } finally { Set-DonePanel $false }
                    Require-Layout ($txtLiveFeed.Bounds -eq $oldFeed -and $pnlLive.Height -eq $oldCanvas) ('Relayout with the panel left the transcript moved: ' + $txtLiveFeed.Bounds)
                }
                Check-Layout ($sizeLabel + ' finished meetings chip fits the tab strip') {
                    $agentBefore = $btnConnectAgent.Bounds; $settingsBefore = $btnSettings.Bounds
                    $btnDoneList.Text = 'Mga natapos na meeting (99)'
                    $script:doneListOn = $true
                    Update-AppLayout -WorkingArea $area
                    try {
                        Require-Layout ($btnDoneList.Parent -eq $tabStrip) 'Chip is not in the tab strip'
                        Require-Layout ($btnDoneList.Left -ge $btnTabFile.Right + [Math]::Floor(8 * $scale)) 'Chip overlaps the File tab button'
                        Require-Layout ($btnConnectAgent.Left -ge $btnDoneList.Right + [Math]::Floor(8 * $scale)) 'Chip overlaps Connect AI agent'
                        Require-Layout ($btnSettings.Left -ge $btnConnectAgent.Right + [Math]::Floor(4 * $scale)) 'Connect AI agent overlaps the Settings button with the chip'
                        Require-Layout ($btnDoneList.Top -eq $btnTabFile.Top -and $btnDoneList.Height -eq $btnTabFile.Height) 'Chip is not aligned with the tab buttons'
                        $tw = [Windows.Forms.TextRenderer]::MeasureText($btnDoneList.Text, $btnDoneList.Font).Width
                        Require-Layout ($tw -le $btnDoneList.Width - [Math]::Floor(12 * $scale)) ('Chip label does not fit: ' + $tw + ' in ' + $btnDoneList.Width)
                        if ($btnSettings.Right -gt $tabStrip.ClientSize.Width) {
                            Require-Layout ($tabStrip.AutoScroll -and $tabStrip.AutoScrollMinSize.Width -ge $btnSettings.Right) 'Settings button is outside the tab strip with no scroll reachability'
                        }
                    } finally { $script:doneListOn = $false; $btnDoneList.Text = ''; Update-AppLayout -WorkingArea $area }
                    Require-Layout ($btnConnectAgent.Bounds -eq $agentBefore -and $btnSettings.Bounds -eq $settingsBefore) 'Tab actions did not return without the chip'
                }
                Check-Layout ($sizeLabel + ' file status remains reachable') { Assert-LayoutBody $pnlFile $cardFileRun $txtStatus $btnStart $scale }
                Check-Layout ($sizeLabel + ' resizing fills header width') { Require-Layout ($header.Width -eq $form.ClientSize.Width) 'Header width failed after resize' }
                Check-Layout ($sizeLabel + ' file language field retains its right margin') {
                    Require-Layout ($cmbFileLang.Right -le $cardFileAi.ClientSize.Width - [Math]::Floor(16 * $scale)) 'File language field is clipped by its card edge'
                }
                Check-Layout ($sizeLabel + ' tab actions remain separate and reachable') {
                    Require-Layout ($btnTabFile.Left -ge $btnTabLive.Right) 'Live and File tab buttons overlap'
                    Require-Layout ($btnSettings.Left -ge $btnTabFile.Right) 'Settings button overlaps the File tab button'
                    Require-Layout ($btnConnectAgent.Parent -eq $tabStrip) 'Connect AI agent is not in the tab strip'
                    Require-Layout ($btnConnectAgent.Left -ge $btnTabFile.Right + [Math]::Floor(8 * $scale)) 'Connect AI agent overlaps the File tab button'
                    Require-Layout ($btnSettings.Left -ge $btnConnectAgent.Right + [Math]::Floor(4 * $scale)) 'Connect AI agent overlaps the Settings button'
                    Require-Layout ($btnConnectAgent.Top -eq $btnSettings.Top -and $btnConnectAgent.Height -eq $btnSettings.Height) 'Connect AI agent is not aligned with the Settings button'
                    $tw = [Windows.Forms.TextRenderer]::MeasureText($btnConnectAgent.Text, $btnConnectAgent.Font).Width
                    Require-Layout ($tw -le $btnConnectAgent.Width - [Math]::Floor(12 * $scale)) ('Connect AI agent label does not fit: ' + $tw + ' in ' + $btnConnectAgent.Width)
                    $tw = [Windows.Forms.TextRenderer]::MeasureText($btnSettings.Text, $btnSettings.Font).Width
                    Require-Layout ($tw -le $btnSettings.Width - [Math]::Floor(12 * $scale)) ('Settings label does not fit: ' + $tw + ' in ' + $btnSettings.Width)
                    if ($btnSettings.Right -gt $tabStrip.ClientSize.Width) {
                        Require-Layout ($tabStrip.AutoScroll -and $tabStrip.AutoScrollMinSize.Width -ge $btnSettings.Right) 'Settings button is outside the tab strip with no scroll reachability'
                    }
                }
                [void]$script:layoutSamples.Add([ordered]@{
                    TargetDpi=$targetDpi;HostDpi=$hostDpi;WorkWidth=$area.Width;WorkHeight=$area.Height
                    ClientWidth=$form.ClientSize.Width;ClientHeight=$form.ClientSize.Height
                    HeaderWidth=$header.Width;ViewportWidth=$contentViewport.Width;ViewportHeight=$contentViewport.Height
                    CanvasWidth=$pnlLive.Width;CanvasHeight=$pnlLive.Height
                    FeedHeight=$txtLiveFeed.Height;StatusHeight=$txtStatus.Height
                    ScrollWidth=$contentViewport.AutoScrollMinSize.Width;ScrollHeight=$contentViewport.AutoScrollMinSize.Height
                })
            }
            # WinForms scrolls only created controls, and nothing above creates a handle. The handles
            # are created here, hidden (nothing is shown on screen), after every other check of this
            # case, so the checks above keep running on handle-less controls as before.
            $createControl = [Windows.Forms.Control].GetMethod('CreateControl',[Reflection.BindingFlags]'NonPublic,Instance',$null,[Type[]]@([bool]),$null)
            [void]$createControl.Invoke($form,@($true))
            foreach ($size in $sizes) {
                $form.ClientSize = New-Object Drawing.Size($size[0],$size[1])
                Update-AppLayout -WorkingArea $area
                $sizeLabel = $label + (' / client {0}x{1}' -f $form.ClientSize.Width,$form.ClientSize.Height)
                Check-Layout ($sizeLabel + ' settings panel holds the setup controls') {
                    $homes = @(
                        @($secAudio, @($chkSys,$cmbOutputDev,$btnRefreshDev,$vuSys,$chkMic,$cmbInputDev,$vuMic,$lblSrcHint)),
                        @($secEngine, @($cmbLiveModel,$cmbLiveThreads,$lblEngineLocked)),
                        @($secFinal, @($cmbFinalModel)),
                        @($secLang, @($cmbDefaultLang,$txtLiveKeywords)),
                        @($secCapture, @($chkSnap,$cmbSnapTarget,$chkScreenRec)),
                        @($secSaving, @($txtLiveDest,$btnLiveBrowse)),
                        @($secModels, @($btnManageModels,$lblEngine)))
                    foreach ($h in $homes) {
                        foreach ($c in $h[1]) {
                            Require-Layout ($null -ne $c) ('A setup control is missing from section ' + $h[0].CardTitle)
                            Require-Layout ($c.Parent -eq $h[0]) ('Setup control is not in section ' + $h[0].CardTitle + ': ' + $c.Text)
                            $p = $c.Parent; while ($null -ne $p -and $p -ne $pnlSettings) { $p = $p.Parent }
                            Require-Layout ($p -eq $pnlSettings) ('Setup control does not reach the settings panel: ' + $c.Text)
                        }
                    }
                    Require-Layout (@($cmbLiveThreads.Items) -join ',' -ceq 'Automatic,4,5,6,7,8,9,10,11,12') ('Live threads items: ' + (@($cmbLiveThreads.Items) -join ','))
                    Require-Layout ($lblEngineLocked.Text -ceq 'Can be changed after recording') ('Locked label text: ' + $lblEngineLocked.Text)
                    Require-Layout ($secLang.CardTitle -ceq 'Language and vocabulary') ('Language section title: ' + $secLang.CardTitle)
                    Require-Layout ($btnSettings.Parent -eq $tabStrip) 'Settings button is not in the tab strip'
                    try {
                        Show-SettingsPanel -Section 'engine'
                        Require-Layout ($script:settingsOn) 'Show-SettingsPanel did not show the panel'
                        Require-Layout ($secEngine.Top -ge 0 -and $secEngine.Top -lt $pnlSettings.ClientSize.Height) ('Live engine section is not scrolled into view: ' + $secEngine.Bounds + ' in ' + $pnlSettings.ClientSize)
                        Show-SettingsPanel -Section 'models'
                        Require-Layout ($secModels.Top -ge 0 -and $secModels.Top -lt $pnlSettings.ClientSize.Height) ('Models section is not scrolled into view: ' + $secModels.Bounds + ' in ' + $pnlSettings.ClientSize)
                        Hide-SettingsPanel
                        Require-Layout (-not $script:settingsOn) 'Hide-SettingsPanel did not hide the panel'
                    } finally { Hide-SettingsPanel; $pnlSettings.AutoScrollPosition = [Drawing.Point]::Empty; Update-AppLayout -WorkingArea $area }
                }
            }
        } catch {
            $script:layoutFail++
            [void]$script:layoutFailures.Add([ordered]@{Name=$label;Message=$_.Exception.Message})
            Write-Output ('FAIL ' + $label + ': ' + $_.Exception.Message)
        }
        finally { if ($null -ne $form) { $form.Dispose() } }
    }
}
[ordered]@{Passed=$script:layoutPass;Failed=$script:layoutFail;GeometrySimulation=$true;Failures=@($script:layoutFailures);Samples=@($script:layoutSamples)} |
    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $ResultDir 'layout-results.json') -Encoding UTF8
Write-Output ('Layout checks: {0} passed, {1} failed; results: {2}' -f $script:layoutPass,$script:layoutFail,(Join-Path $ResultDir 'layout-results.json'))
foreach ($paintFont in $script:PaintFontCache.Values) { $paintFont.Dispose() }
$script:PaintFontCache.Clear()
if ($script:layoutFail) { exit 1 }
