param(
    [string]$SourcePath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'resources\Transcriber-UI.ps1'),
    [string]$ResultDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'test-results\layout')
)
$ErrorActionPreference = 'Stop'
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Run with powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -File tests\Test-Layout.ps1' }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# Ruling 22: the native combo's item area (COMBOBOXINFO.rcItem), where a DropDownList draws its text.
if (-not ('LayoutTests.ComboItemArea' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace LayoutTests {
    public static class ComboItemArea {
        [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)] struct COMBOBOXINFO { public int cbSize; public RECT rcItem; public RECT rcButton; public int stateButton; public IntPtr hwndCombo; public IntPtr hwndItem; public IntPtr hwndList; }
        [DllImport("user32.dll")] static extern bool GetComboBoxInfo(IntPtr hwnd, ref COMBOBOXINFO info);
        // The item area's width in pixels, or -1 when the call fails.
        public static int Width(IntPtr hwnd) {
            COMBOBOXINFO info = new COMBOBOXINFO();
            info.cbSize = Marshal.SizeOf(typeof(COMBOBOXINFO));
            if (!GetComboBoxInfo(hwnd, ref info)) return -1;
            return info.rcItem.Right - info.rcItem.Left;
        }
    }
}
'@
}
# Ruling 32 F1: a real WM_MOUSEWHEEL, sent to a control's window the way Windows delivers a wheel notch.
if (-not ('LayoutTests.Wheel' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace LayoutTests {
    public static class Wheel {
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
        // delta: +120 one notch up, -120 one notch down; x, y: the pointer in screen pixels.
        public static void Send(IntPtr hwnd, int delta, int x, int y) {
            long w = (long)(((uint)delta & 0xFFFFu) << 16);
            long l = (long)((((uint)y & 0xFFFFu) << 16) | ((uint)x & 0xFFFFu));
            SendMessage(hwnd, 0x020A, new IntPtr(w), new IntPtr(l));
        }
    }
}
'@
}
[Windows.Forms.Application]::EnableVisualStyles()
$source = [IO.File]::ReadAllText([IO.Path]::GetFullPath($SourcePath))
$tokens = $null; $parseErrors = $null
$sourceAst = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$parseErrors)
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
# Show-Tab lives after STATE (it also syncs the mic monitor); the File tab checks call it.
$showTab = $sourceAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Show-Tab' }, $true) | Select-Object -First 1
if ($null -eq $showTab) { throw 'Cannot find Show-Tab' }
. ([scriptblock]::Create($showTab.Extent.Text))
function Sync-MicMonitor { }   # no audio devices here
# Show-Toast and Hide-Toast live after STATE too; the banner area checks call them.
foreach ($fnName in @('Show-Toast','Hide-Toast','Get-LagPillText','Get-LiveModelLabel')) {
    $fnAst = $sourceAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fnName }, $true) | Select-Object -First 1
    if ($null -ne $fnAst) { . ([scriptblock]::Create($fnAst.Extent.Text)) }
}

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

# Ruling 28 (owner, 2026-12-15): label-style text is Title Case. Every word is capitalised except
# a/an/the, and/but/or/nor/so/yet and the short prepositions, which stay lower case unless first
# or last (or first after a ':' or ' - '). Units, codes, file names and product names keep their
# own form. Returns '' when $Text conforms, else the first offending word.
$script:TitleMinor = @('a','an','the','and','but','or','nor','so','yet','as','at','by','for','from','in','into','of','off','on','onto','out','over','per','to','up','via','with')
$script:TitleKeepForm = @('min','s','ms','fps','dB','kHz','x','vs')
function Get-TitleCaseError([string]$Text) {
    $words = @([regex]::Matches($Text, "[^\s]+") | ForEach-Object { $_.Value })
    $clean = @($words | ForEach-Object { $_.Trim('(', ')', '[', ']', ',', ';', ':', '"', "'", '!', '?', '.', [char]0xB7, [char]0x2014, [char]0x2013, [char]0x2713, [char]0x2193) })
    $idx = @(); for ($i = 0; $i -lt $clean.Count; $i++) { if ($clean[$i] -match '[A-Za-z]') { $idx += $i } }
    if ($idx.Count -eq 0) { return '' }
    for ($k = 0; $k -lt $idx.Count; $k++) {
        $i = $idx[$k]; $w = $clean[$i]
        if (($w -match '[0-9\\/%*~$+]') -or $w.StartsWith('.') -or ($w -match '\.[a-z0-9]+$')) { continue }   # codes, file names, figures
        if ($script:TitleKeepForm -ccontains $w) { continue }
        $first = ($k -eq 0); $last = ($k -eq $idx.Count - 1)
        $prev = if ($i -gt 0) { $words[$i - 1] } else { '' }
        $starts = $first -or $prev.EndsWith(':') -or $prev -eq '-' -or $prev -eq [string][char]0x2014 -or $words[$i].StartsWith('(')
        foreach ($part in $w.Split('-')) {
            if (-not $part) { continue }
            $isMinor = $script:TitleMinor -contains $part.ToLowerInvariant()
            if ([char]::IsLower($part[0])) {
                if (-not $isMinor -or $first -or $last -or $w.Contains('-')) { return $w }
            } elseif ($isMinor -and -not $starts -and -not $last -and -not $w.Contains('-') -and $part -cne $part.ToUpperInvariant()) { return $w }
        }
    }
    return ''
}
Check-Layout 'Title Case checker accepts the house style and rejects sentence case' {
    foreach ($ok in @('Copy for AI (Whole Meeting)','Save To:','Local (Free, on This PC)','Copy Audio (30 min)','Live Notes (transcript.md + Status + Metrics)',
                      'Capture Stopped: Finish the Recording','Built-In','Switch to Small Now','Mic Off','Audio or Video File  -  You Can Also Drag a File onto This Window',
                      ([string][char]0x2713 + ' Recording Finished ' + [char]0xB7 + ' 12:34'),'Taglish (Tagalog + English)','Vocabulary (Comma Separated)')) {
        Require-Layout ((Get-TitleCaseError $ok) -eq '') ('Rejected a Title Case text: ' + $ok + ' at ' + (Get-TitleCaseError $ok))
    }
    foreach ($bad in @('Copy audio','Save here','Choose a time range','Copy For AI','Built-in','Reading settings and master data','now')) {
        Require-Layout ((Get-TitleCaseError $bad) -ne '') ('Accepted a text that is not Title Case: ' + $bad)
    }
}
# Ruling 28: no ellipsis anywhere in user-facing text, and no text the app cuts with one.
Check-Layout 'source has no ellipsis glyph, no user-facing ... and no AutoEllipsis (Ruling 28)' {
    Require-Layout ($source -notmatch '\[char\]0x2026') 'The script still builds an ellipsis with [char]0x2026'
    Require-Layout ($source -notmatch 'AutoEllipsis\s*=\s*\$true') 'A label still sets AutoEllipsis = $true'
    Require-Layout ($source -notmatch 'EndEllipsis|PathEllipsis|WordEllipsis|EllipsisCharacter') 'A text draw still asks for an ellipsis'
    $kinds = @([Management.Automation.Language.TokenKind]::StringLiteral, [Management.Automation.Language.TokenKind]::StringExpandable)
    foreach ($t in $tokens) {
        if ($kinds -notcontains $t.Kind) { continue }
        Require-Layout (-not $t.Text.Contains('...') -and -not $t.Text.Contains([string][char]0x2026)) ('A string still has an ellipsis at line ' + $t.Extent.StartLineNumber + ': ' + $t.Text)
    }
    # The C# blocks: no string literal with one either (the word-punctuation set is a character class, not text).
    foreach ($m in [regex]::Matches($source, '"(?:[^"\\\r\n]|\\.)*"')) {
        if (-not ($m.Value.Contains('...') -or $m.Value.Contains([string][char]0x2026))) { continue }
        $line = $source.Substring(0, $m.Index).Split("`n").Count
        $text = $source.Split("`n")[$line - 1]
        Require-Layout ($text.Contains('WordPunct')) ('A C# string still has an ellipsis at line ' + $line + ': ' + $m.Value)
    }
}

# Ruling 32 F1 (owner's real use: scrolling Settings over a closed combo changed Default Language):
# every combo the app makes comes from New-AppCombo, which hooks the wheel, so none is missed.
Check-Layout 'every ComboBox is made by New-AppCombo, which guards the wheel (Ruling 32 F1)' {
    $fn = $sourceAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'New-AppCombo' }, $true) | Select-Object -First 1
    Require-Layout ($null -ne $fn) 'New-AppCombo not found'
    $from = $fn.Extent.StartOffset; $to = $fn.Extent.EndOffset
    $made = @([regex]::Matches($source, '(?i)New-Object\s+(?:-TypeName\s+)?(?:System\.)?(?:Windows\.Forms\.)?ComboBox\b|ComboBox\]::new|\bnew\s+(?:System\.Windows\.Forms\.)?ComboBox\s*\('))
    Require-Layout ($made.Count -ge 1) 'No ComboBox creation found'
    foreach ($m in $made) {
        $line = $source.Substring(0, $m.Index).Split("`n").Count
        Require-Layout ($m.Index -ge $from -and $m.Index -lt $to) ('A ComboBox is made outside New-AppCombo at line ' + $line + ': ' + $m.Value)
    }
    Require-Layout ($fn.Extent.Text -match 'Add_MouseWheel\(\{[^}]*Invoke-ComboWheel') 'New-AppCombo does not route the wheel through Invoke-ComboWheel'
    # The installer (src\*.cs) makes no combo; if one is added it needs the same guard.
    foreach ($cs in @(Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'src') -Filter '*.cs')) {
        $text = [IO.File]::ReadAllText($cs.FullName)
        Require-Layout ($text -notmatch '\bComboBox\b') ('The installer has a ComboBox without the wheel guard: ' + $cs.Name)
    }
}
# Ruling 32 F2: the status lines the app writes to the live feed and the File tab output (Add-Line,
# not transcript text) follow Ruling 28 alike: a status fragment is Title Case with no end period;
# a real sentence (a warning, an error, an explanation) stays in sentence case. [Warning] and [Error]
# lines are sentences; the other sentences are listed here, so a new one is a decision.
Check-Layout 'feed and File tab status fragments are Title Case with no end period (Ruling 32 F2)' {
    $sentences = @('Ready. Choose your sources and press Record.', 'Ready. Select a media file, or drag one onto this window.',
                   'Model list refreshed. Newly downloaded models are available.', '   FFmpeg was not found. Install it with:  winget install Gyan.FFmpeg')
    $seenSentences = @{}
    $fragments = 0
    $calls = @($sourceAst.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Add-Line' }, $true))
    Require-Layout ($calls.Count -ge 60) ('Only ' + $calls.Count + ' Add-Line calls found')
    foreach ($c in $calls) {
        if ($c.CommandElements.Count -lt 3) { continue }
        $str = $c.CommandElements[2].FindAll({ param($n) $n -is [Management.Automation.Language.StringConstantExpressionAst] -or $n -is [Management.Automation.Language.ExpandableStringExpressionAst] }, $true) | Select-Object -First 1
        if ($null -eq $str) { continue }
        $v = [string]$str.Value
        if ($str -is [Management.Automation.Language.ExpandableStringExpressionAst]) { $v = [regex]::Replace($v, '\$\((?:[^()]|\([^()]*\))*\)|\$\{?[\w:]+\}?', 'X1') }
        $v = [regex]::Replace($v, '\{\d+(?::[^}]*)?\}', 'X1')
        if ($v -notmatch '[A-Za-z]' -or $v.TrimStart().StartsWith('[')) { continue }
        if ($sentences -ccontains $v) { $seenSentences[$v] = $true; continue }
        $fragments++
        $where = ' (line ' + $c.Extent.StartLineNumber + '): ' + $v
        Require-Layout (-not $v.TrimEnd().EndsWith('.')) ('A status fragment ends with a period' + $where)
        $bad = Get-TitleCaseError $v
        Require-Layout ($bad -eq '') ('A status fragment is not Title Case at ''' + $bad + '''' + $where)
    }
    Require-Layout ($fragments -ge 20) ('Only ' + $fragments + ' status fragments found')
    foreach ($s in $sentences) { Require-Layout ($seenSentences.ContainsKey($s)) ('A listed status sentence is gone: ' + $s) }
    # The screen recorder's notes are prefixed like '[Warning] Screen Recording: ...' elsewhere.
    Require-Layout ($source -cnotmatch "'Screen recording: ") 'A screen recording note still starts with ''Screen recording:'''
}
Check-Layout 'the wheel over a closed combo scrolls the panel and keeps the value (Ruling 32 F1)' {
    $wf = New-Object Windows.Forms.Form
    try {
        $wf.StartPosition = 'Manual'; $wf.Location = [Drawing.Point]::new(-4000, -4000)
        $wf.ShowInTaskbar = $false; $wf.FormBorderStyle = 'None'; $wf.ClientSize = [Drawing.Size]::new(360, 240)
        $wp = New-Object Windows.Forms.Panel; $wp.Dock = 'Fill'; $wp.AutoScroll = $true
        $wtop = New-Object Windows.Forms.Panel; $wtop.Dock = 'Top'; $wtop.Height = 40   # not scrollable, like the control bar
        $wf.Controls.Add($wp); $wf.Controls.Add($wtop)
        $wc = New-AppCombo -X 10 -Y 20 -W 200
        $wb = New-AppCombo -X 10 -Y 6 -W 200
        foreach ($c in @($wc, $wb)) { foreach ($it in @('English', 'Auto Detect (Lock)', 'Tagalog', 'Taglish (Tagalog + English)')) { [void]$c.Items.Add($it) } }
        $wp.Controls.Add($wc); $wtop.Controls.Add($wb)
        $tall = New-Object Windows.Forms.Label; $tall.Location = [Drawing.Point]::new(10, 1200); $tall.Size = [Drawing.Size]::new(40, 20); $wp.Controls.Add($tall)
        $wf.Show(); [Windows.Forms.Application]::DoEvents()
        $wc.SelectedIndex = 0; $wb.SelectedIndex = 0
        Require-Layout ($wp.VerticalScroll.Visible -and $wp.VerticalScroll.Value -eq 0) ('Test panel does not scroll: ' + $wp.VerticalScroll.Value)
        $pt = $wc.PointToScreen([Drawing.Point]::new(20, 8))
        [LayoutTests.Wheel]::Send($wc.Handle, -120, $pt.X, $pt.Y); [Windows.Forms.Application]::DoEvents()
        Require-Layout ($wc.SelectedIndex -eq 0) ('A wheel notch down changed the closed combo to ' + $wc.SelectedItem)
        $down = $wp.VerticalScroll.Value
        Require-Layout ($down -gt 0) 'A wheel notch down over the closed combo did not scroll the panel'
        $pt = $wc.PointToScreen([Drawing.Point]::new(20, 8))
        [LayoutTests.Wheel]::Send($wc.Handle, 120, $pt.X, $pt.Y); [Windows.Forms.Application]::DoEvents()
        Require-Layout ($wc.SelectedIndex -eq 0) ('A wheel notch up changed the closed combo to ' + $wc.SelectedItem)
        Require-Layout ($wp.VerticalScroll.Value -lt $down) ('A wheel notch up over the closed combo did not scroll the panel back: ' + $wp.VerticalScroll.Value)
        # A combo with no scrolling ancestor (the control bar's language box): the wheel does nothing.
        $pt = $wb.PointToScreen([Drawing.Point]::new(20, 8))
        [LayoutTests.Wheel]::Send($wb.Handle, -120, $pt.X, $pt.Y); [LayoutTests.Wheel]::Send($wb.Handle, -120, $pt.X, $pt.Y); [Windows.Forms.Application]::DoEvents()
        Require-Layout ($wb.SelectedIndex -eq 0) ('The wheel changed a closed combo outside a scrolling panel to ' + $wb.SelectedItem)
        # With the list open the combo keeps the notch (its list scrolls) and the panel stays put.
        $wp.AutoScrollPosition = [Drawing.Point]::Empty; [Windows.Forms.Application]::DoEvents()
        $wf.Activate(); [void]$wc.Focus(); $wc.DroppedDown = $true; [Windows.Forms.Application]::DoEvents()
        try {
            if ($wc.DroppedDown) {
                $pt = $wc.PointToScreen([Drawing.Point]::new(20, 8))
                [LayoutTests.Wheel]::Send($wc.Handle, -120, $pt.X, $pt.Y); [Windows.Forms.Application]::DoEvents()
                Require-Layout ($wp.VerticalScroll.Value -eq 0) ('The panel scrolled while the combo list was open: ' + $wp.VerticalScroll.Value)
            } else { Write-Output 'INFO the test combo list did not open (no foreground); the open-list case is not measured' }
        } finally { $wc.DroppedDown = $false }
    } finally { $wf.Dispose() }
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
            Check-Layout ($label + ' label-style texts are Title Case and nothing cuts with an ellipsis (Ruling 28)') {
                $texts = New-Object Collections.ArrayList
                $walk = New-Object Collections.Stack
                $walk.Push($form)
                while ($walk.Count -gt 0) {
                    $c = $walk.Pop()
                    foreach ($child in $c.Controls) { $walk.Push($child) }
                    if (($c -is [Windows.Forms.Label] -or $c -is [Windows.Forms.ButtonBase]) -and $c.AutoEllipsis) { throw ('A control still cuts its text with an ellipsis: ' + $c.GetType().Name + ' ' + $c.Text) }
                    if ($c.PSObject.Properties['CardTitle'] -and $c.CardTitle) { [void]$texts.Add([string]$c.CardTitle) }
                    $isField = ($c -is [Windows.Forms.Label] -and -not ($c -is [Windows.Forms.LinkLabel]) -and [object]::ReferenceEquals($c.Font, $FontLabel))
                    if ($isField) { Require-Layout ($c.Text -cne $c.Text.ToUpperInvariant()) ('A field label is painted in capitals: ' + $c.Text) }
                    if ($c -is [Windows.Forms.ButtonBase] -or $c -is [Windows.Forms.LinkLabel] -or $isField) {
                        if ($c.Text -match '[A-Za-z]') { [void]$texts.Add([string]$c.Text) }
                    }
                }
                foreach ($l in @($lblDoneNameCap, $lblDoneFolderCap, $lblEngineLocked, $lblSettingsTitle)) { [void]$texts.Add([string]$l.Text) }
                foreach ($m in @($mnuCopyAudio, $mnuCopyAi, $mnuFeed)) { foreach ($mi in $m.Items) { [void]$texts.Add([string]$mi.Text) } }
                foreach ($cb in @($cmbDefaultLang, $cmbFileLang, $cmbLang, $cmbLiveThreads, $cmbSnapTarget)) { foreach ($it in $cb.Items) { if ([string]$it -match '[A-Za-z]') { [void]$texts.Add([string]$it) } } }
                foreach ($cap in (Get-StatePillCaptions)) { [void]$texts.Add($cap); $tip = Get-StatePillTip $cap; if ($tip) { [void]$texts.Add($tip) } }
                foreach ($face in @('Record','Stop','Finish')) { [void]$texts.Add((Get-RecordTip $face)) }
                Require-Layout ($texts.Count -gt 60) ('Too few label texts found to check: ' + $texts.Count)
                foreach ($t in $texts) {
                    $why = Get-TitleCaseError $t
                    Require-Layout ($why -eq '') ('Label text is not Title Case: [' + $t + '] at [' + $why + ']')
                    Require-Layout (-not $t.Contains('...') -and -not $t.Contains([string][char]0x2026)) ('Label text has an ellipsis: ' + $t)
                }
            }
            Check-Layout ($label + ' startup fills width and fits workarea') {
                Require-Layout ($header.Width -eq $form.ClientSize.Width) ('Header leaves blank width: header=' + $header.Width + ', client=' + $form.ClientSize.Width)
                Require-Layout ($tabStrip.Parent -eq $header -and $tabStrip.Right -eq $header.ClientSize.Width) ('Tab strip is not the right part of the header: ' + $tabStrip.Bounds + ' in ' + $header.ClientSize)
                Require-Layout ($form.Width -le $area.Width -and $form.Height -le $area.Height) 'Window exceeds workarea'
                Require-Layout ($form.Left -ge $area.Left -and $form.Top -ge $area.Top -and $form.Right -le $area.Right -and $form.Bottom -le $area.Bottom) 'Window lies outside workarea'
                Require-Layout ($contentViewport.Bottom -le $form.ClientSize.Height) 'Viewport extends below client area'
            }
            Check-Layout ($label + ' custom paints scale and restore graphics state') {
                $vuSys.Level = 0.55; $vuSys.Peak = 0.7
                $progressBar.Value = 0.6
                $pillLive.Tone = 'rec'; $pillLive.Pulse = 0.5
                $pillLag.Tone = 'busy'; $pillLag.Caption = 'Live 7.3 s'
                $picLevels.Tag = @(0.6, 0.0)
                foreach ($control in @($header,$secAudio,$btnTabLive,$vuSys,$progressBar,$pillLive,$pillLag,$btnDoneList,$btnDoneSave,
                                       $pnlControl,$pnlActions,$btnSettings,$picLevels,$lblSources,$btnRecord,$btnSnapshot,$lblCaptureIcons)) {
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
            $sizes = @(@($form.ClientSize.Width,$form.ClientSize.Height),@(960,600),@(1280,900),@(640,480))
            foreach ($size in $sizes) {
                $form.ClientSize = New-Object Drawing.Size($size[0],$size[1])
                Update-AppLayout -WorkingArea $area
                $sizeLabel = $label + (' / client {0}x{1}' -f $form.ClientSize.Width,$form.ClientSize.Height)
                Check-Layout ($sizeLabel + ' header is one row and every header button is reachable') {
                    $agentBefore = $btnConnectAgent.Bounds; $settingsBefore = $btnSettings.Bounds
                    $btnDoneList.Text = 'Finished Meetings (99)'
                    $script:doneListOn = $true   # the chip is made visible for the check
                    Update-AppLayout -WorkingArea $area
                    try {
                        Require-Layout ($tabStrip.Parent -eq $header) 'Tab strip is not part of the header'
                        Require-Layout ($header.Top -eq 0 -and $header.Height -le [Math]::Round(64 * $scale) + [Windows.Forms.SystemInformation]::HorizontalScrollBarHeight) ('Header is not one row: ' + $header.Bounds)
                        Require-Layout ($tabStrip.Top -ge 0 -and $tabStrip.Bottom -le $header.Height) ('Tab strip is outside the header: ' + $tabStrip.Bounds)
                        Require-Layout ($tabStrip.Left -ge [Math]::Floor(70 * $scale)) ('Tab strip covers the logo: ' + $tabStrip.Bounds)
                        Require-Layout ($contentViewport.Top -ge $header.Bottom) ('Content starts inside the header: ' + $contentViewport.Bounds)
                        $headBtns = @($btnTabLive,$btnTabFile,$btnDoneList,$btnConnectAgent,$btnSettings)
                        foreach ($b in $headBtns) {
                            Require-Layout ($b.Parent -eq $tabStrip) ('Header button is not in the tab strip: ' + $b.Text)
                            Require-Layout ($b.Top -eq $btnTabLive.Top -and $b.Height -eq $btnTabLive.Height) ('Header buttons do not share one row: ' + $b.Text + ' ' + $b.Bounds)
                            Require-Layout ($b.Left -ge 0 -and $b.Top -ge 0 -and $b.Bottom -le $tabStrip.ClientSize.Height) ('Header button is clipped: ' + $b.Text + ' ' + $b.Bounds + ' in ' + $tabStrip.ClientSize)
                            $inside = ($tabStrip.Left + $b.Right -le $header.ClientSize.Width)
                            $scrolls = ($tabStrip.AutoScroll -and $tabStrip.AutoScrollMinSize.Width -ge $b.Right)
                            Require-Layout ($inside -or $scrolls) ('Header button is outside the header with no scroll reachability: ' + $b.Text + ' ' + $b.Bounds)
                            $tw = Get-AppButtonContentWidth $b
                            Require-Layout ($tw -le $b.Width - [Math]::Floor(12 * $scale)) ('Header button label does not fit: ' + $b.Text + ' ' + $tw + ' in ' + $b.Width)
                        }
                        for ($i = 1; $i -lt $headBtns.Count; $i++) {
                            Require-Layout ($headBtns[$i - 1].Right -le $headBtns[$i].Left) ('Header buttons overlap or are out of order: ' + $headBtns[$i - 1].Text + ' / ' + $headBtns[$i].Text)
                        }
                        Require-Layout ($btnSettings.Icon -eq [string][char]0xE713) 'Settings button has no gear icon'
                    } finally { $script:doneListOn = $false; $btnDoneList.Text = ''; Update-AppLayout -WorkingArea $area }
                    Require-Layout ($btnConnectAgent.Bounds -eq $agentBefore -and $btnSettings.Bounds -eq $settingsBefore) 'Header buttons did not return without the chip'
                }
                Check-Layout ($sizeLabel + ' control bar fits without overlap') {
                    Require-Layout ($pnlControl.Parent -eq $pnlLive -and $pnlControl.Top -eq 0 -and $pnlControl.Left -eq 0) ('Control bar is not at the top of the Live canvas: ' + $pnlControl.Bounds)
                    Require-Layout ($pnlControl.Height -eq [Math]::Round(64 * $scale)) ('Control bar height: ' + $pnlControl.Height)
                    Require-Layout ($pnlControl.Right -le $pnlLive.ClientSize.Width) ('Control bar is wider than the canvas: ' + $pnlControl.Bounds)
                    $bar = @($btnRecord,$lblDuration,$pillLive,$pillLag,$lblSources,$picLevels,$cmbLang)
                    $all = $bar + @($lblCaptureIcons)
                    foreach ($c in $all) {
                        Require-Layout ($c.Parent -eq $pnlControl) ('Control bar item is not in the control bar: ' + $c.GetType().Name + ' ' + $c.Text)
                        Require-Layout ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $pnlControl.ClientSize.Width -and $c.Bottom -le $pnlControl.ClientSize.Height) ('Control bar item is clipped: ' + $c.Text + ' ' + $c.Bounds + ' in ' + $pnlControl.ClientSize)
                    }
                    for ($i = 1; $i -lt $bar.Count; $i++) {
                        Require-Layout ($bar[$i - 1].Right -le $bar[$i].Left) ('Control bar items overlap or are out of order: ' + $bar[$i - 1].Bounds + ' / ' + $bar[$i].Bounds)
                    }
                    for ($i = 0; $i -lt $all.Count; $i++) { for ($j = $i + 1; $j -lt $all.Count; $j++) {
                        Require-Layout (-not $all[$i].Bounds.IntersectsWith($all[$j].Bounds)) ('Control bar items overlap: ' + $all[$i].Bounds + ' / ' + $all[$j].Bounds)
                    } }
                    Require-Layout ($btnRecord.Kind -eq 'Danger' -and $btnRecord.Radius -eq 14 -and $btnRecord.StateGlyph) 'Record is not the round red state-glyph button'
                    # Ruling 19: short Record faces (glyph + one word); the long meaning is the tooltip.
                    Require-Layout ($btnRecord.Text -ceq 'Record') ('Record text: ' + $btnRecord.Text)
                    Require-Layout ($tipControlBar.GetToolTip($btnRecord) -ceq 'Start Recording') ('Record tooltip: ' + $tipControlBar.GetToolTip($btnRecord))
                    $recTips = @{ 'Record' = 'Start Recording'; 'Stop' = 'Stop and Build the Final Transcript'; 'Finish' = 'Capture Stopped: Finish the Recording' }
                    try {
                        foreach ($t in @('Stop','Finish','Record')) {
                            $btnRecord.Text = $t
                            Require-Layout ($tipControlBar.GetToolTip($btnRecord) -ceq $recTips[$t]) ('Record tooltip for ' + $t + ': ' + $tipControlBar.GetToolTip($btnRecord))
                        }
                    } finally { $btnRecord.Text = 'Record' }
                    foreach ($t in @('Record','Stop','Finish')) {
                        $glyph = if ($t -eq 'Record') { [string][char]0x25CF } else { [string][char]0x25A0 }
                        Require-Layout ((Get-AppButtonGlyph $btnRecord $t).Text -eq $glyph) ('Record glyph for ' + $t)
                        $tw = [Windows.Forms.TextRenderer]::MeasureText($t, $btnRecord.Font).Width + [Windows.Forms.TextRenderer]::MeasureText($glyph, $btnRecord.Font).Width
                        Require-Layout ($tw -le $btnRecord.Width - [Math]::Floor(16 * $scale)) ('Record text and glyph do not fit: ' + $t + ' ' + $tw + ' in ' + $btnRecord.Width)
                    }
                    Require-Layout ($lblDuration.Font.Name -eq 'Segoe UI Semibold' -and [Math]::Abs($lblDuration.Font.SizeInPoints - 18) -lt 0.01) ('Timer font: ' + $lblDuration.Font)
                    $tw = [Windows.Forms.TextRenderer]::MeasureText('00:00:00', $lblDuration.Font)
                    Require-Layout ($tw.Width -le $lblDuration.Width -and $tw.Height -le $lblDuration.Height + 4) ('Timer does not fit: ' + $tw + ' in ' + $lblDuration.Size)
                    # Ruling 19 fix round 1: one-word state captions, each with its long meaning as the tooltip.
                    $stateCaps = @(Get-StatePillCaptions)
                    foreach ($cap in @('Idle','Recording','Loading','Stopped','Finalizing','Complete','Failed','Cancelled')) {
                        Require-Layout ($stateCaps -ccontains $cap) ('State pill caption missing from Get-StatePillCaptions: ' + $cap)
                    }
                    foreach ($cap in $stateCaps) {
                        Require-Layout ($cap -cnotmatch ' ') ('State pill caption is not one word: ' + $cap)
                        $tw = [Windows.Forms.TextRenderer]::MeasureText($cap, $FontLabel).Width
                        Require-Layout ($tw -le $pillLive.Width - [Math]::Floor(28 * $scale)) ('State pill caption does not fit: ' + $cap + ' ' + $tw + ' in ' + $pillLive.Width)
                        $pw = Get-PaintTextWidth $cap $FontLabel
                        Require-Layout ($pw -le ($pillLive.Width / $scale) - 28) ('State pill painted caption does not fit: ' + $cap + ' ' + $pw + ' in ' + (($pillLive.Width / $scale) - 28))
                    }
                    $oldCap = $pillLive.Caption; $oldTone = $pillLive.Tone; $oldLag = $pillLag.Caption; $oldLagTone = $pillLag.Tone
                    $lagTip = $tipControlBar.GetToolTip($pillLag)
                    try {
                        foreach ($cap in $stateCaps) {
                            Set-Pill $pillLive $cap 'busy'
                            $tip = $tipControlBar.GetToolTip($pillLive)
                            if ($cap -ceq 'Idle') { Require-Layout ($tip -ceq '') ('IDLE pill has a tooltip: ' + $tip) }
                            else { Require-Layout ($tip.Length -gt $cap.Length) ('State pill tooltip missing for ' + $cap + ': [' + $tip + ']') }
                        }
                        $pTip = 'Making the Final Transcript 63%'
                        Set-Pill $pillLive 'Finalizing' 'busy' -Tip $pTip
                        Require-Layout ($pillLive.Caption -ceq 'Finalizing' -and $tipControlBar.GetToolTip($pillLive) -ceq $pTip) ('Finalizing progress tooltip: ' + $tipControlBar.GetToolTip($pillLive))
                        Set-Pill $pillLag 'Finalizing' 'busy'
                        Require-Layout ($tipControlBar.GetToolTip($pillLag) -ceq $lagTip) ('Set-Pill changed the lag pill tooltip: ' + $tipControlBar.GetToolTip($pillLag))
                    } finally { Set-Pill $pillLive $oldCap $oldTone; $pillLag.Caption = $oldLag; $pillLag.Tone = $oldLagTone }
                    # Every Set-Pill call on the Live state pill in the app uses one of those captions.
                    foreach ($m in [regex]::Matches($source, 'Set-Pill \$pillLive (\S+)')) {
                        $arg = $m.Groups[1].Value
                        Require-Layout ($arg.StartsWith("'") -and $stateCaps -ccontains $arg.Trim("'")) ('Live state pill set to a caption outside Get-StatePillCaptions: ' + $m.Value)
                    }
                    # Task 25: the real captions, including the Cloud running cost (spec 5.3), fit as
                    # TextRenderer measures them and as the pill paints them (GDI+, 28 logical px of chrome).
                    if (-not (Get-Command Get-LagPillText -ErrorAction SilentlyContinue)) { throw 'Missing Get-LagPillText' }
                    $lagCaps = @((Get-LagPillText -Engine local -Lag 99.9), (Get-LagPillText -Engine local -Lag 999.9),
                                 (Get-LagPillText -Engine cloud -Lag 0.9 -CostUsd 0.034), (Get-LagPillText -Engine cloud -Lag 99.9 -CostUsd 9.99))
                    # Ruling 19: the Cloud caption drops the engine word (it is in the pill tooltip and the stream label).
                    Require-Layout ($lagCaps[2] -ceq ('0.9 s ' + [char]0xB7 + ' ~$0.03')) ('Cloud pill caption: ' + $lagCaps[2])
                    foreach ($capText in $lagCaps) {
                        $tw = [Windows.Forms.TextRenderer]::MeasureText($capText, $FontLabel).Width
                        Require-Layout ($tw -le $pillLag.Width - [Math]::Floor(28 * $scale)) ('Lag pill caption does not fit: ' + $capText + ' ' + $tw + ' in ' + $pillLag.Width)
                        $pw = Get-PaintTextWidth $capText $FontLabel
                        Require-Layout ($pw -le ($pillLag.Width / $scale) - 28) ('Lag pill painted caption does not fit: ' + $capText + ' ' + $pw + ' in ' + (($pillLag.Width / $scale) - 28))
                    }
                    Require-Layout ($pillLag.Top -eq $pillLive.Top -and $pillLag.Height -eq $pillLive.Height) 'Lag pill is not aligned with the state pill'
                    # The summary follows Settings > Audio: a source turned off reads 'off' and its runs are
                    # marked Off (greyed and struck); the width never changes.
                    if (-not (Get-Command Update-SourceSummary -ErrorAction SilentlyContinue)) { throw 'Missing Update-SourceSummary' }
                    $srcDot = ' ' + [char]0xB7 + ' '
                    $srcSaved = @($chkMic.Checked, $chkSys.Checked)
                    try {
                        foreach ($srcCase in @(@($true,$true,('Mic' + $srcDot + 'Speakers')), @($false,$true,('Mic Off' + $srcDot + 'Speakers')),
                                               @($true,$false,('Mic' + $srcDot + 'Speakers Off')), @($false,$false,('Mic Off' + $srcDot + 'Speakers Off')))) {
                            $chkMic.Checked = $srcCase[0]; $chkSys.Checked = $srcCase[1]
                            Update-SourceSummary
                            Require-Layout ($lblSources.Text -ceq $srcCase[2]) ('Sources text: ' + $lblSources.Text + ', want ' + $srcCase[2])
                            $srcTip = $tipControlBar.GetToolTip($lblSources)
                            Require-Layout ($srcTip -like 'Records: *Settings > Audio.') ('Sources tooltip: ' + $srcTip)
                            foreach ($srcCompact in @($false, $true)) {
                                $srcRuns = Get-SourceSummaryRuns $srcCompact $srcCase[0] $srcCase[1]
                                $srcOff = @($srcRuns | Where-Object { $_.Off }).Count
                                $srcWant = (([int](-not $srcCase[0])) + ([int](-not $srcCase[1]))) * $(if ($srcCompact -or $null -eq $FontIcon) { 1 } else { 2 })
                                Require-Layout ($srcOff -eq $srcWant) ('Source runs marked off: ' + $srcOff + ', want ' + $srcWant)
                                $srcAll = Get-SourceSummaryRuns $srcCompact
                                Require-Layout ((($srcRuns | ForEach-Object { $_.Text }) -join '|') -ceq (($srcAll | ForEach-Object { $_.Text }) -join '|')) 'The off text differs from the on text (the width would change)'
                            }
                            Require-Layout ((Get-SourceSummaryWidth $lblSources.Compact) -le $lblSources.Width) ('Source summary does not fit: ' + $lblSources.Width)
                        }
                    } finally { $chkMic.Checked = $srcSaved[0]; $chkSys.Checked = $srcSaved[1]; Update-SourceSummary }
                    # Ruling 22: every language name (the four quick choices and the fifth a saved v1 code
                    # adds) fits the selector's real item area: the combo less its drop button and edges,
                    # as GetComboBoxInfo reports it. A probe with the same style, font and width is
                    # measured, so the harness never creates the real control's (and form's) handle.
                    $probeCombo = New-Object Windows.Forms.ComboBox
                    try {
                        $probeCombo.DropDownStyle = $cmbLang.DropDownStyle; $probeCombo.FlatStyle = $cmbLang.FlatStyle
                        $probeCombo.DrawMode = $cmbLang.DrawMode; $probeCombo.Font = $cmbLang.Font; $probeCombo.Width = $cmbLang.Width
                        $itemW = [LayoutTests.ComboItemArea]::Width($probeCombo.Handle)
                    } finally { $probeCombo.Dispose() }
                    Require-Layout ($itemW -gt 0) ('GetComboBoxInfo failed for the quick language selector: ' + $itemW)
                    foreach ($item in @($cmbLang.Items) + @($script:LangExtraNames.Values)) {
                        $tw = [Windows.Forms.TextRenderer]::MeasureText([string]$item, $cmbLang.Font).Width
                        Require-Layout ($tw -le $itemW) ('Language item is clipped by the quick selector: ' + $item + ' ' + $tw + ' px in an item area of ' + $itemW + ' (combo ' + $cmbLang.Width + ')')
                    }
                    $iconsW = Get-CaptureIconsWidth
                    Require-Layout ($iconsW -le $lblCaptureIcons.Width) ('Capture icons do not fit: ' + $iconsW + ' in ' + $lblCaptureIcons.Width)
                }
                Check-Layout ($sizeLabel + ' Every live-model item fits the closed combo (Ruling 29)') {
                    # Every label the realtime model combo can hold (each catalog model, at its real
                    # size, through Get-LiveModelLabel) is measured at the combo's own font against the
                    # item area GetComboBoxInfo reports (the width less the drop button and edges), so
                    # no closed item is clipped at this DPI. A probe combo is used as for the language selector.
                    $liveDeps = (Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'resources\dependencies.json') -Raw | ConvertFrom-Json)
                    $liveProbe = New-Object Windows.Forms.ComboBox
                    try {
                        $liveProbe.DropDownStyle = $cmbLiveModel.DropDownStyle; $liveProbe.FlatStyle = $cmbLiveModel.FlatStyle
                        $liveProbe.DrawMode = $cmbLiveModel.DrawMode; $liveProbe.Font = $cmbLiveModel.Font; $liveProbe.Width = $cmbLiveModel.Width
                        $liveItemW = [LayoutTests.ComboItemArea]::Width($liveProbe.Handle)
                    } finally { $liveProbe.Dispose() }
                    Require-Layout ($liveItemW -gt 0) ('GetComboBoxInfo failed for the live model combo: ' + $liveItemW)
                    $liveSeen = 0
                    foreach ($dm in @($liveDeps.Models)) {
                        $liveBase = ([string]$dm.FileName) -replace '^ggml-', '' -replace '\.bin$', ''
                        $liveEn = $liveBase -match '\.en$'
                        $liveRank = switch -Regex ($liveBase) { '^tiny' { 0 } '^base' { 1 } '^small' { 2 } '^medium' { 3 } '^large' { 4 } default { 5 } }
                        $livePretty = $liveBase -replace '\.en$', ''
                        $livePretty = $livePretty.Substring(0, 1).ToUpper() + $livePretty.Substring(1)
                        $liveKind = if ($liveEn) { 'English Only' } else { 'Multilingual' }
                        $liveModel = [pscustomobject]@{ File = [string]$dm.FileName; Rank = $liveRank; Display = ('{0} ({1})  -  {2} MB' -f $livePretty, $liveKind, [Math]::Round([double]$dm.DownloadBytes / 1MB)) }
                        $liveLabel = Get-LiveModelLabel $liveModel
                        $liveTw = [Windows.Forms.TextRenderer]::MeasureText($liveLabel, $cmbLiveModel.Font).Width
                        Require-Layout ($liveTw -le $liveItemW) ('Live model item is clipped by the closed combo: ' + $liveLabel + ' ' + $liveTw + ' px in an item area of ' + $liveItemW + ' (combo ' + $cmbLiveModel.Width + ')')
                        $liveSeen++
                    }
                    Require-Layout ($liveSeen -eq 10) ('Expected 10 catalog models, measured ' + $liveSeen)
                }
                Check-Layout ($sizeLabel + ' Live tab does not scroll sideways where its canvas fits (Ruling 19)') {
                    # The control bar fits 664 logical px, so the Live canvas needs at most 680 (bar + 16 px
                    # gap) and a 960 px window at 125% (the owner's case: 900 px of viewport, 879 px with
                    # the vertical scroll bar the Finished panel brings) holds all of it. Every 960 px or
                    # wider client whose viewport holds that canvas, its side margins and a vertical scroll
                    # bar has no sideways scroll; at 96 and 120 DPI that includes 960x600. The canvas
                    # minimum stays max(616, bar + 16) logical (Get-LiveMinWidth).
                    $bar = Get-ControlBarMinWidth
                    Require-Layout ($bar -le [Math]::Round(664 * $scale)) ('Control bar needs ' + $bar + ' px, more than 664 logical px at ' + $targetDpi + ' DPI')
                    # (or the Finished panel's name and folder row, which only binds at the emulated DPIs,
                    # where text keeps the host size while the field minimums scale)
                    $doneNeed = (Get-DoneMinWidth $scale) + [Math]::Round(61 * $scale)
                    Require-Layout ((Get-LiveMinWidth) -le [Math]::Max([Math]::Max([Math]::Round(616 * $scale), $bar + [Math]::Round(16 * $scale)), $doneNeed)) ('Live canvas minimum: ' + (Get-LiveMinWidth))
                    $sideMargins = 2 * [Math]::Round($M * $scale)
                    # The vertical scroll bar at this DPI (the host's scaled like the rest of the case).
                    $vsb = [int][Math]::Ceiling([Windows.Forms.SystemInformation]::VerticalScrollBarWidth * $targetDpi / $hostDpi)
                    if ($targetDpi -le 120 -and $form.ClientSize.Width -eq 960) { Require-Layout ($contentViewport.ClientSize.Width -ge [Math]::Round(680 * $scale) + $sideMargins + $vsb) ('960x600 viewport: ' + $contentViewport.ClientSize) }
                    if ($form.ClientSize.Width -ge 960 -and $contentViewport.ClientSize.Width -ge [Math]::Round(680 * $scale) + $sideMargins + $vsb) {
                        Require-Layout ($contentViewport.AutoScrollMinSize.Width -le $contentViewport.ClientSize.Width) ('The Live tab scrolls sideways: needs ' + $contentViewport.AutoScrollMinSize.Width + ' in ' + $contentViewport.ClientSize.Width)
                        Require-Layout ($pnlLive.Right -le $contentViewport.ClientSize.Width) ('The Live canvas is wider than the viewport: ' + $pnlLive.Bounds + ' in ' + $contentViewport.ClientSize)
                        # Review I1: the Finished panel (and the lag banner) after Stop make the canvas taller
                        # than a short viewport, so a vertical scroll bar takes its width; the canvas minimum
                        # must still fit beside it. The harness form is never shown, so the bar is counted here.
                        $btnBannerAction.Text = 'Switch to Small Now'; $btnBannerAlt.Text = ''
                        Set-DonePanel $true; Set-FeedBanner $true
                        try {
                            $vertical = ($contentViewport.AutoScrollMinSize.Height -gt $contentViewport.ClientSize.Height)
                            $room = $contentViewport.Width - $(if ($vertical) { $vsb } else { 0 })
                            Require-Layout ((Get-LiveMinWidth) + $sideMargins -le $room) ('The Live tab scrolls sideways under the Finished panel: needs ' + ((Get-LiveMinWidth) + $sideMargins) + ' in ' + $room + ' (vertical scroll bar: ' + $vertical + ')')
                        } finally { Set-FeedBanner $false; Set-DonePanel $false }
                    }
                    # Review I1: the emulated DPIs measure text at the host's size, so the real width at 125%
                    # is projected from a case whose text is measured for real (target DPI = host DPI): every
                    # width is text + chrome and both scale with the DPI. A 960 px window at 100% and 125%
                    # must hold the canvas, its side margins and a vertical scroll bar, with 16 px to spare
                    # for font hinting.
                    if ([int]$targetDpi -eq [int][Math]::Round($hostDpi)) {
                        $logical = (Get-LiveMinWidth) / $scale
                        foreach ($d in @(96, 120)) {
                            $k = $d / 96.0
                            $need = [int][Math]::Ceiling($logical * $k) + 2 * [Math]::Round($M * $k) + [int][Math]::Ceiling(17 * $k)
                            Require-Layout ($need + 16 -le 960) ('At a real ' + $d + ' DPI a 960 px window needs ' + $need + ' px (+16 spare) for the Live tab with a vertical scroll bar')
                        }
                    }
                }
                Check-Layout ($sizeLabel + ' transcript fills the rest') {
                    Require-Layout ($pnlLive.Parent -eq $contentViewport) 'Live canvas must be in the scroll viewport'
                    foreach ($c in @($pnlControl,$cardFeed,$pnlActions)) { Require-Layout ($c.Parent -eq $pnlLive) 'Live canvas part is not in the canvas' }
                    Require-Layout (-not $script:donePanelOn -and -not $script:feedBannerOn -and -not $script:toastOn) 'Panel, banner or note unexpectedly shown'
                    Require-Layout ($cardFeed.Top -eq $pnlControl.Bottom) ('Transcript card does not start under the control bar: ' + $cardFeed.Bounds + ' vs ' + $pnlControl.Bounds)
                    Require-Layout ($cardFeed.Top -ge $pnlControl.Bottom) ('Transcript card overlaps the control bar: ' + $cardFeed.Bounds + ' vs ' + $pnlControl.Bounds)
                    Require-Layout ($cardFeed.Bottom -le $pnlActions.Top) ('Transcript card overlaps the action bar: ' + $cardFeed.Bounds + ' vs ' + $pnlActions.Bounds)
                    Require-Layout ($pnlActions.Bottom -le $pnlLive.ClientSize.Height) ('Action bar extends outside the canvas: ' + $pnlActions.Bounds)
                    Require-Layout ($txtLiveFeed.Parent -eq $cardFeed) 'Transcript is not in the transcript card'
                    Require-Layout ($txtLiveFeed.Left -ge 0 -and $txtLiveFeed.Right -le $cardFeed.ClientSize.Width -and $txtLiveFeed.Bottom -le $cardFeed.ClientSize.Height) ('Transcript is clipped by its card: ' + $txtLiveFeed.Bounds)
                    Require-Layout ($txtLiveFeed.Height -ge [Math]::Floor(160 * $scale)) ('Transcript collapsed: ' + $txtLiveFeed.Bounds)
                    # Task 20: "New lines" sits inside the transcript, clear of its scroll bar, and its text fits.
                    Require-Layout ($btnNewLines.Parent -eq $cardFeed -and $pnlSelBar.Parent -eq $cardFeed) 'Transcript floats are not in the transcript card'
                    Require-Layout ($btnNewLines.Left -ge $txtLiveFeed.Left -and $btnNewLines.Top -ge $txtLiveFeed.Top -and $btnNewLines.Bottom -le $txtLiveFeed.Bottom -and $btnNewLines.Right -le $txtLiveFeed.Right - [Windows.Forms.SystemInformation]::VerticalScrollBarWidth) ('New lines is outside the transcript: ' + $btnNewLines.Bounds + ' vs ' + $txtLiveFeed.Bounds)
                    Require-Layout ([Windows.Forms.TextRenderer]::MeasureText($btnNewLines.Text, $btnNewLines.Font).Width -le $btnNewLines.Width - [Math]::Floor(12 * $scale)) ('New lines text does not fit: ' + $btnNewLines.Width)
                    $margin = [Math]::Round(24 * $scale)
                    Require-Layout ($pnlLive.Width -ge [Math]::Floor(616 * $scale) -and $pnlLive.Height -ge [Math]::Floor(360 * $scale)) ('Live canvas below its minimum: ' + $pnlLive.Size)
                    Require-Layout ($pnlLive.Height -ge $contentViewport.ClientSize.Height - $margin) ('Transcript does not fill the window height: ' + $pnlLive.Height + ' in ' + $contentViewport.ClientSize)
                    Require-Layout ($pnlLive.Width -ge $contentViewport.ClientSize.Width - 2 * $margin) ('Live canvas does not fill the window width: ' + $pnlLive.Width + ' in ' + $contentViewport.ClientSize)
                    Require-Layout ($contentViewport.AutoScroll) 'Tab viewport must scroll when the canvas cannot fit'
                    Require-Layout ($contentViewport.AutoScrollMinSize.Height -ge $pnlLive.Height + [Math]::Floor(20 * $scale)) 'Bottom of the Live canvas is not reachable with a lower margin'
                    Require-Layout ($contentViewport.AutoScrollMinSize.Width -ge $pnlLive.Width + [Math]::Floor(40 * $scale)) 'Right edge of the Live canvas is not reachable with side margins'
                }
                Check-Layout ($sizeLabel + ' action bar sits below the transcript') {
                    $acts = @($btnCopyAi,$btnCopyAudio,$btnSnapshot)
                    Require-Layout ($pnlActions.Top -ge $cardFeed.Bottom) 'Action bar is not below the transcript'
                    foreach ($b in $acts) {
                        Require-Layout ($b.Parent -eq $pnlActions) ('Action is not in the action bar: ' + $b.Text)
                        Require-Layout ($b.Left -ge 0 -and $b.Top -ge 0 -and $b.Right -le $pnlActions.ClientSize.Width -and $b.Bottom -le $pnlActions.ClientSize.Height) ('Action is clipped: ' + $b.Text + ' ' + $b.Bounds + ' in ' + $pnlActions.ClientSize)
                    }
                    Require-Layout ($btnCopyAi.Right -le $btnCopyAudio.Left -and $btnCopyAudio.Right -le $btnSnapshot.Left) 'Action bar buttons overlap or are out of order'
                    Require-Layout ($btnCopyAi.Width -ge [Math]::Floor(220 * $scale) -and $btnCopyAudio.Width -ge [Math]::Floor(220 * $scale)) ('Copy buttons are narrower than 220: ' + $btnCopyAi.Width + ' / ' + $btnCopyAudio.Width)
                    $zone = Get-SplitArrowZone $btnCopyAi.Width $btnCopyAi.Height
                    foreach ($lbl in @('Copy for AI (5 min)','Copy for AI (15 min)','Copy for AI (Whole Meeting)')) {
                        $glyph = Get-SplitArrowGlyphBounds $btnCopyAi.Width $btnCopyAi.Height $btnCopyAi.Font
                        Require-Layout ($zone.Contains($glyph)) ('Arrow glyph is outside the arrow hit zone for ' + $lbl)
                        $tw = [Windows.Forms.TextRenderer]::MeasureText($lbl, $btnCopyAi.Font).Width
                        Require-Layout ($tw -le $zone.Left - [Math]::Floor(8 * $scale)) ('Label overlaps the arrow zone: ' + $lbl)
                    }
                    # Task 15: Copy audio is a split button too (its face is checked in 'Copy audio face fits').
                    Require-Layout ($btnCopyAudio.SplitArrow -and $btnCopyAudio.ContextMenuStrip -eq $mnuCopyAudio) 'Copy audio is not a split button with its quick menu'
                    $zoneA = Get-SplitArrowZone $btnCopyAudio.Width $btnCopyAudio.Height
                    $glyphA = Get-SplitArrowGlyphBounds $btnCopyAudio.Width $btnCopyAudio.Height $btnCopyAudio.Font
                    Require-Layout ($zoneA.Contains($glyphA)) 'Copy audio arrow glyph is outside its hit zone'
                    Require-Layout ($btnSnapshot.Icon -eq [string][char]0xE722) 'Snapshot has no camera icon'
                    $tw = Get-AppButtonContentWidth $btnSnapshot
                    Require-Layout ($tw -le $btnSnapshot.Width - [Math]::Floor(16 * $scale)) ('Snapshot label does not fit: ' + $tw + ' in ' + $btnSnapshot.Width)
                }
                Check-Layout ($sizeLabel + ' Copy audio face fits') {
                    # Task 19: the face follows the remembered choice. The button is sized for the longest
                    # face, so a menu pick needs no relayout; a relayout with that face keeps it fitting.
                    $oldFace = $btnCopyAudio.Text
                    $faces = @('Copy Audio (Whole Meeting)','Copy Audio (30 min)','Copy Audio (10 min)','Copy Audio (5 min)','Copy Audio (1 min)')
                    $assertFace = {
                        $zoneA = Get-SplitArrowZone $btnCopyAudio.Width $btnCopyAudio.Height
                        foreach ($face in $faces) {
                            $tw = Get-AppButtonContentWidth $btnCopyAudio $face
                            Require-Layout ($tw -le $zoneA.Left - [Math]::Floor(8 * $scale)) ('Copy audio face overlaps its arrow zone: ' + $face + ' ' + $tw + ' in ' + $zoneA.Left)
                        }
                        Require-Layout ($btnCopyAudio.Right -le $btnSnapshot.Left -and $btnSnapshot.Right -le $pnlActions.ClientSize.Width) ('Action bar does not fit the Copy audio face: ' + $btnCopyAudio.Bounds + ' / ' + $btnSnapshot.Bounds + ' in ' + $pnlActions.ClientSize)
                    }
                    try {
                        $btnCopyAudio.Text = 'Copy Audio (Whole Meeting)'
                        & $assertFace
                        Update-AppLayout -WorkingArea $area
                        Require-Layout ($btnCopyAudio.Text -eq 'Copy Audio (Whole Meeting)') 'The relayout changed the face'
                        & $assertFace
                    } finally { $btnCopyAudio.Text = $oldFace; Update-AppLayout -WorkingArea $area }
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
                Check-Layout ($sizeLabel + ' stream info fits the feed card') {
                    # Task 18: the pills moved to the control bar ('control bar fits without overlap');
                    # the stream info is a one-line caption at the top of the transcript card.
                    Require-Layout ($lblStreamInfo.Parent -eq $cardFeed) 'Stream info is not in the feed card'
                    Require-Layout ($lblStreamInfo.Left -ge 0 -and $lblStreamInfo.Top -ge 0 -and $lblStreamInfo.Right -le $cardFeed.ClientSize.Width) ('Stream info is outside the feed card: ' + $lblStreamInfo.Bounds)
                    Require-Layout ($lblStreamInfo.Bottom -le $txtLiveFeed.Top -and -not $lblStreamInfo.Bounds.IntersectsWith($txtLiveFeed.Bounds)) ('Stream info overlaps the transcript: ' + $lblStreamInfo.Bounds + ' vs ' + $txtLiveFeed.Bounds)
                    Require-Layout ($lblStreamInfo.Width -ge [Math]::Floor(240 * $scale)) ('Stream info too narrow: ' + $lblStreamInfo.Width)
                    Require-Layout ($lblStreamInfo.Height -ge $lblStreamInfo.Font.Height) ('Stream info is not one full line: ' + $lblStreamInfo.Height)
                    # Ruling 28: a caption too long for the line is cut at a word with no glyph; the whole text is the tooltip.
                    Require-Layout (-not $lblStreamInfo.AutoEllipsis) 'The stream info still cuts its text with an ellipsis'
                    $longInfo = 'Audio kept. ' + ('The final transcript could not be started because C:\Users\Someone\Videos\Captures\A Long Meeting Folder Name could not be read. ' * 3).Trim()
                    try {
                        Set-FitText $lblStreamInfo $longInfo $tipControlBar
                        $shown = $lblStreamInfo.Text
                        Require-Layout ($shown.Length -lt $longInfo.Length -and $longInfo.StartsWith($shown) -and $longInfo[$shown.Length] -eq ' ') ('The long caption is not cut at a word: [' + $shown + ']')
                        Require-Layout (-not $shown.EndsWith('...') -and -not $shown.EndsWith([string][char]0x2026)) ('The cut caption ends in an ellipsis: ' + $shown)
                        Require-Layout ([Windows.Forms.TextRenderer]::MeasureText($shown, $lblStreamInfo.Font).Width -le $lblStreamInfo.ClientSize.Width) ('The cut caption does not fit: ' + $shown)
                        Require-Layout ($tipControlBar.GetToolTip($lblStreamInfo) -ceq $longInfo) 'The cut caption has no tooltip with the whole text'
                        Set-FitText $lblStreamInfo 'Live Engine: Basic (Slower)' $tipControlBar
                        Require-Layout ($lblStreamInfo.Text -ceq 'Live Engine: Basic (Slower)' -and $tipControlBar.GetToolTip($lblStreamInfo) -ceq '') ('A caption that fits is changed or keeps a tooltip: ' + $lblStreamInfo.Text)
                    } finally { Set-FitText $lblStreamInfo '' $tipControlBar }
                }
                Check-Layout ($sizeLabel + ' banner area sits between the control bar and the transcript') {
                    # Task 19 (replaces the banner part of Task 7's check): the warning row and the note
                    # row sit in the Live canvas under the control bar; the transcript card moves down by
                    # their height and the transcript keeps its 160 px (the canvas grows and scrolls).
                    $gap = [Math]::Floor(8 * $scale)
                    $oldCard = $cardFeed.Bounds; $oldFeed = $txtLiveFeed.Bounds; $oldCanvas = $pnlLive.Height; $oldActions = $pnlActions.Bounds
                    $assertArea = {
                        param([object[]]$Rows)
                        $stack = @($pnlControl) + $Rows + @($cardFeed, $pnlActions)
                        foreach ($c in $stack) {
                            Require-Layout ($c.Parent -eq $pnlLive) ('Banner area part is not in the Live canvas: ' + $c.Name + ' ' + $c.Bounds)
                            Require-Layout ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $pnlLive.ClientSize.Width -and $c.Bottom -le $pnlLive.ClientSize.Height) ('Banner area part is outside the Live canvas: ' + $c.Bounds + ' in ' + $pnlLive.ClientSize)
                        }
                        for ($i = 1; $i -lt $stack.Count; $i++) {
                            Require-Layout ($stack[$i - 1].Bottom -le $stack[$i].Top) ('Banner area rows are out of order or overlap: ' + $stack[$i - 1].Bounds + ' / ' + $stack[$i].Bounds)
                        }
                        for ($i = 0; $i -lt $stack.Count; $i++) { for ($j = $i + 1; $j -lt $stack.Count; $j++) {
                            Require-Layout (-not $stack[$i].Bounds.IntersectsWith($stack[$j].Bounds)) ('Banner area parts overlap: ' + $stack[$i].Bounds + ' / ' + $stack[$j].Bounds)
                        } }
                        Require-Layout ($txtLiveFeed.Parent -eq $cardFeed -and $txtLiveFeed.Bottom -le $cardFeed.ClientSize.Height) ('Transcript is clipped by its card: ' + $txtLiveFeed.Bounds + ' in ' + $cardFeed.ClientSize)
                        Require-Layout ($txtLiveFeed.Height -ge [Math]::Floor(160 * $scale)) ('Transcript collapsed under the banner area: ' + $txtLiveFeed.Bounds)
                        Require-Layout ($contentViewport.AutoScrollMinSize.Height -ge $pnlLive.Height + [Math]::Floor(20 * $scale)) 'The Live canvas is not reachable with a lower margin under the banner area'
                    }
                    $btnBannerAction.Text = 'Switch to Small Now'; $btnBannerAlt.Text = 'No'
                    try {
                        Set-FeedBanner $true
                        Show-Toast 'Writing Audio 40%'
                        & $assertArea -Rows @($pnlBanner, $lblToast)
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
                        $lineH = [Math]::Max([Math]::Round(32 * $scale), $lblToast.Font.Height + [Math]::Round(8 * $scale))
                        Require-Layout (-not $lblToast.AutoEllipsis -and $lblToast.Height -ge $lblToast.Font.Height -and $lblToast.Height -le $lineH) ('A short note is not one line: ' + $lblToast.Bounds)
                        Require-Layout ($lblToast.Width -ge [Math]::Floor(240 * $scale)) ('Note row too narrow: ' + $lblToast.Width)
                        Set-FeedBanner $false
                        & $assertArea -Rows @($lblToast)
                    } finally { Hide-Toast; Set-FeedBanner $false }
                    Require-Layout ($cardFeed.Top -eq $pnlControl.Bottom -and $cardFeed.Bounds -eq $oldCard) ('Transcript card did not move back: ' + $cardFeed.Bounds + ' vs ' + $oldCard)
                    Require-Layout ($txtLiveFeed.Bounds -eq $oldFeed) ('Transcript did not move back: ' + $txtLiveFeed.Bounds + ' vs ' + $oldFeed)
                    Require-Layout ($pnlLive.Height -eq $oldCanvas -and $pnlActions.Bounds -eq $oldActions) ('Canvas did not shrink back: ' + $pnlLive.Height + ' vs ' + $oldCanvas)
                }
                Check-Layout ($sizeLabel + ' banner and note wrap a long text whole (Ruling 28)') {
                    $wrap = [Windows.Forms.TextFormatFlags]'WordBreak,TextBoxControl,NoPrefix'
                    $longOffer = 'Make the final transcript for ' + ('Quarterly planning review with the regional sales and operations teams ' * 5).Trim() + '?'
                    $longNote = 'Could Not Copy the Audio: ' + ('The process cannot access the file because it is being used by another process. ' * 4).Trim()
                    $oldCard = $cardFeed.Bounds; $oldFeed = $txtLiveFeed.Bounds
                    try {
                        $lblBanner.Text = $longOffer; $btnBannerAction.Text = 'Yes'; $btnBannerAlt.Text = 'No'
                        Set-FeedBanner $true
                        Show-Toast $longNote
                        foreach ($l in @($lblBanner, $lblToast)) {
                            Require-Layout (-not $l.AutoEllipsis) ('A banner row still cuts its text with an ellipsis: ' + $l.Name)
                            $room = $l.ClientSize.Width - $l.Padding.Horizontal
                            $need = [Windows.Forms.TextRenderer]::MeasureText($l.Text, $l.Font, [Drawing.Size]::new($room, [int]::MaxValue), $wrap)
                            Require-Layout ($need.Height -le $l.ClientSize.Height - $l.Padding.Vertical) ('A long banner row text is clipped: needs ' + $need + ' in ' + $l.ClientSize)
                        }
                        Require-Layout ($lblBanner.Text -ceq $longOffer -and $lblToast.Text -ceq $longNote) 'A long banner row text was changed'
                        # The long offer needs more than one line, and the banner keeps room for all of them
                        # (it grows past 40 px when they need more).
                        $needB = [Windows.Forms.TextRenderer]::MeasureText($lblBanner.Text, $lblBanner.Font, [Drawing.Size]::new($lblBanner.ClientSize.Width, [int]::MaxValue), $wrap)
                        Require-Layout ($needB.Height -gt $lblBanner.Font.Height) ('The long offer is not wrapped: ' + $needB + ' at ' + $lblBanner.ClientSize)
                        Require-Layout ($pnlBanner.Height -ge [Math]::Max([Math]::Round(40 * $scale), $needB.Height + [Math]::Round(12 * $scale))) ('The banner did not grow for a long text: ' + $pnlBanner.Bounds + ' needs ' + $needB)
                        foreach ($b in @($btnBannerAction, $btnBannerAlt, $btnBannerClose)) {
                            Require-Layout ($b.Top -ge 0 -and $b.Bottom -le $pnlBanner.ClientSize.Height -and -not $b.Bounds.IntersectsWith($lblBanner.Bounds)) ('A banner button is clipped or covers the text: ' + $b.Bounds)
                        }
                        Require-Layout ($pnlBanner.Bottom -le $lblToast.Top -and $lblToast.Bottom -le $cardFeed.Top) ('The grown rows overlap: ' + $pnlBanner.Bounds + ' / ' + $lblToast.Bounds + ' / ' + $cardFeed.Bounds)
                        Require-Layout ($txtLiveFeed.Height -ge [Math]::Floor(160 * $scale)) ('Transcript collapsed under the grown rows: ' + $txtLiveFeed.Bounds)
                        # A short text brings the rows back to one line.
                        $lblBanner.Text = 'Live is falling behind (16 s).'
                        Show-Toast 'Copied: Last 5 min'
                        Require-Layout ($pnlBanner.Height -eq [Math]::Round(40 * $scale)) ('The banner kept its grown height: ' + $pnlBanner.Bounds)
                        $lineH = [Math]::Max([Math]::Round(32 * $scale), $lblToast.Font.Height + [Math]::Round(8 * $scale))
                        Require-Layout ($lblToast.Height -le $lineH) ('The note kept its grown height: ' + $lblToast.Bounds)
                    } finally { Hide-Toast; Set-FeedBanner $false; $lblBanner.Text = ''; $btnBannerAction.Text = ''; $btnBannerAlt.Text = '' }
                    Require-Layout ($cardFeed.Bounds -eq $oldCard -and $txtLiveFeed.Bounds -eq $oldFeed) ('The transcript did not move back: ' + $cardFeed.Bounds + ' ' + $txtLiveFeed.Bounds)
                }
                Check-Layout ($sizeLabel + ' toast never covers the transcript') {
                    try {
                        Show-Toast 'x'
                        Require-Layout ($lblToast.Parent -eq $pnlLive) 'Note row is not in the Live canvas'
                        $feed = [Drawing.Rectangle]::new($cardFeed.Left + $txtLiveFeed.Left, $cardFeed.Top + $txtLiveFeed.Top, $txtLiveFeed.Width, $txtLiveFeed.Height)
                        Require-Layout (-not $lblToast.Bounds.IntersectsWith($feed)) ('Note covers the transcript: ' + $lblToast.Bounds + ' vs ' + $feed)
                        Require-Layout (-not $lblToast.Bounds.IntersectsWith($cardFeed.Bounds)) ('Note covers the transcript card: ' + $lblToast.Bounds + ' vs ' + $cardFeed.Bounds)
                        # Re-review N1's note at Record fits on the row whole (Ruling 28: never cut), also with
                        # its text at the real-DPI size (the emulation keeps the host's text size).
                        $keyNote = [regex]::Match($source, "recordKeyNote = '([^']+)'").Groups[1].Value
                        Require-Layout ($keyNote.Length -gt 20) 'The key note text was not found'
                        Show-Toast $keyNote
                        $room = $lblToast.ClientSize.Width - $lblToast.Padding.Horizontal
                        $realNoteFont = New-Object Drawing.Font($lblToast.Font.FontFamily, [float]($lblToast.Font.Size * $targetDpi / $hostDpi), $lblToast.Font.Style)
                        try { $nw = [Windows.Forms.TextRenderer]::MeasureText($keyNote, $realNoteFont).Width } finally { $realNoteFont.Dispose() }
                        Require-Layout ($nw -le $room) ('The key note is cut: ' + $nw + ' px in ' + $room)
                    } finally { Hide-Toast }
                }
                Check-Layout ($sizeLabel + ' Finished panel fits') {
                    $gap = [Math]::Floor(8 * $scale)
                    $oldFeed = $txtLiveFeed.Bounds; $oldCanvas = $pnlLive.Height; $oldActions = $pnlActions.Bounds
                    $lblDoneTitle.Text = [string][char]0x2713 + ' Recording Finished ' + [char]0xB7 + ' 42:10'
                    $lblDoneProgress.Text = 'Making the Final Transcript 63%'
                    # Residual ui M2: the longest list (every item, the longer prefix), built the way Update-DonePanel builds it.
                    $doneItems = @('Audio (.wav)','Final Transcript (.txt)','Live Notes (transcript.md + Status + Metrics)','Snapshots','Screen Recording (.mp4)')
                    $lblDoneFiles.Text = Format-DoneFilesText 'Will Move: ' $doneItems
                    $inner = @($lblDoneTitle,$lblDoneCost,$lblDoneProgress,$lblDoneNameCap,$txtDoneName,$lblDoneFolderCap,$txtDoneFolder,$btnDoneBrowse,$lblDoneFiles,$btnDoneSave,$btnDoneOpen,$btnDoneNew)
                    $assertPanel = {
                        Require-Layout ($pnlDone.Parent -eq $cardFeed) 'Finished panel is not in the feed card'
                        Require-Layout ($pnlDone.Left -ge 0 -and $pnlDone.Right -le $cardFeed.ClientSize.Width -and $pnlDone.Bottom -le $cardFeed.ClientSize.Height) ('Panel is outside the feed card: ' + $pnlDone.Bounds)
                        Require-Layout ($pnlDone.Top -ge $lblStreamInfo.Bottom) 'Panel overlaps the stream info'
                        Require-Layout ($pnlDone.Bottom + $gap -le $txtLiveFeed.Top) ('Panel overlaps the transcript: ' + $pnlDone.Bounds + ' vs ' + $txtLiveFeed.Bounds)
                        Require-Layout ($txtLiveFeed.Height -ge [Math]::Floor(120 * $scale)) ('Transcript too short under the panel: ' + $txtLiveFeed.Height)
                        # Task 18: Record left this card; the action bar sits below it.
                        Require-Layout ($pnlActions.Top -ge $cardFeed.Bottom) 'Action bar overlaps the transcript card under the panel'
                        Require-Layout ($pnlActions.Bottom -le $pnlLive.Height) 'Action bar is outside the canvas under the panel'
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
                            foreach ($t in @($b.Text,$(if ($b -eq $btnDoneNew) { 'Hide' }))) {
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
                        # Ruling 28: the title, the cost and the progress line are never cut (no ellipsis): the title
                        # row holds the widest title and cost, and the progress line wraps.
                        foreach ($c in @($lblDoneTitle, $lblDoneCost, $lblDoneProgress)) { Require-Layout (-not $c.AutoEllipsis) ('A panel label still cuts with an ellipsis: ' + $c.Text) }
                        foreach ($c in @($lblDoneTitle, $lblDoneCost)) {
                            if (-not $c.Text) { continue }
                            $tw = [Windows.Forms.TextRenderer]::MeasureText($c.Text, $c.Font).Width
                            Require-Layout ($tw -le $c.ClientSize.Width) ('Panel title row text does not fit: ' + $c.Text + ' ' + $tw + ' in ' + $c.ClientSize.Width)
                        }
                        $progNeed = [Windows.Forms.TextRenderer]::MeasureText($lblDoneProgress.Text, $lblDoneProgress.Font, [Drawing.Size]::new($lblDoneProgress.ClientSize.Width, [int]::MaxValue), [Windows.Forms.TextFormatFlags]'WordBreak,TextBoxControl,NoPrefix')
                        Require-Layout ($progNeed.Height -le $lblDoneProgress.ClientSize.Height) ('The progress line is clipped: needs ' + $progNeed + ' in ' + $lblDoneProgress.ClientSize)
                        # Spec 5.4 and Ruling 28: the file list is never cut and never ends in an ellipsis. It wraps
                        # between items (each item whole on one line) and the panel grows to hold every line.
                        Require-Layout (-not $lblDoneFiles.AutoEllipsis) 'The file list still cuts its text with an ellipsis'
                        $wrapFlags = [Windows.Forms.TextFormatFlags]'WordBreak,TextBoxControl'
                        $filesNeed = [Windows.Forms.TextRenderer]::MeasureText($lblDoneFiles.Text, $lblDoneFiles.Font, [Drawing.Size]::new($lblDoneFiles.ClientSize.Width, [int]::MaxValue), $wrapFlags)
                        Require-Layout ($filesNeed.Height -le $lblDoneFiles.ClientSize.Height) ('The file list is clipped: needs ' + $filesNeed + ' in ' + $lblDoneFiles.ClientSize)
                        foreach ($piece in ($lblDoneFiles.Text -split (' ' + [char]0xB7 + ' '))) {
                            $pw = [Windows.Forms.TextRenderer]::MeasureText($piece, $lblDoneFiles.Font).Width
                            Require-Layout ($pw -le $lblDoneFiles.ClientSize.Width) ('A file list item does not fit on one line: ' + $piece + ' ' + $pw + ' in ' + $lblDoneFiles.ClientSize.Width)
                        }
                    }
                    Set-DonePanel $true
                    try {
                        & $assertPanel
                        # With the lag banner too (Task 19): the banner sits in the Live canvas between the
                        # control bar and the transcript card; inside the card the panel sits above the transcript.
                        $btnBannerAction.Text = 'Switch to Small Now'; $btnBannerAlt.Text = ''
                        Set-FeedBanner $true
                        try {
                            & $assertPanel
                            Require-Layout ($pnlBanner.Parent -eq $pnlLive) 'Banner is not in the Live canvas under the panel'
                            Require-Layout ($pnlControl.Bottom -le $pnlBanner.Top -and $pnlBanner.Bottom -le $cardFeed.Top) ('Banner is not between the control bar and the transcript card: ' + $pnlBanner.Bounds + ' vs ' + $pnlControl.Bounds + ' / ' + $cardFeed.Bounds)
                            Require-Layout ($lblStreamInfo.Bottom -le $pnlDone.Top -and $pnlDone.Bottom + $gap -le $txtLiveFeed.Top) ('Panel does not stack between the stream info and the transcript: ' + $pnlDone.Bounds + ' vs ' + $txtLiveFeed.Bounds)
                        } finally { Set-FeedBanner $false }
                        & $assertPanel
                    } finally { Set-DonePanel $false }
                    Require-Layout ($txtLiveFeed.Bounds -eq $oldFeed) ('Transcript did not move back: ' + $txtLiveFeed.Bounds + ' vs ' + $oldFeed)
                    Require-Layout ($pnlLive.Height -eq $oldCanvas) ('Canvas did not shrink back: ' + $pnlLive.Height + ' vs ' + $oldCanvas)
                    Require-Layout ($pnlActions.Bounds -eq $oldActions) 'Action bar did not move back'
                    # A relayout while the panel shows starts from the plain layout again.
                    Set-DonePanel $true
                    try { Update-AppLayout -WorkingArea $area; & $assertPanel } finally { Set-DonePanel $false }
                    Require-Layout ($txtLiveFeed.Bounds -eq $oldFeed -and $pnlLive.Height -eq $oldCanvas) ('Relayout with the panel left the transcript moved: ' + $txtLiveFeed.Bounds)
                    # The emulated DPIs keep the host's text size, but at a real 125% (the owner's 960 px window)
                    # the list's text is 1.25 times as wide too: the list must still fit with its text at that size.
                    $hostFilesFont = $lblDoneFiles.Font
                    $realFilesFont = New-Object Drawing.Font($hostFilesFont.FontFamily, [float]($hostFilesFont.Size * $targetDpi / $hostDpi), $hostFilesFont.Style)
                    $lblDoneFiles.Font = $realFilesFont
                    try {
                        Set-DonePanel $true
                        try { & $assertPanel } finally { Set-DonePanel $false }
                    } finally { $lblDoneFiles.Font = $hostFilesFont; $realFilesFont.Dispose() }
                    Require-Layout ($txtLiveFeed.Bounds -eq $oldFeed -and $pnlLive.Height -eq $oldCanvas) ('The larger list text left the transcript moved: ' + $txtLiveFeed.Bounds)
                    # The widest title (an hour-long meeting), the widest cost, and a long progress sentence.
                    $lblDoneTitle.Text = [string][char]0x2713 + ' Recording Finished ' + [char]0xB7 + ' 10:42:10'
                    $lblDoneCost.Text = 'Cloud: ~$99.99 (Estimate)'; $lblDoneCost.Visible = $true
                    $lblDoneProgress.Text = 'The move did not finish: the file is in use by another process. It will be finished or undone the next time the app opens; do not touch the files in C:\Users\Someone\Videos\Captures\Transcript\December\12142026\WEEKLY METRICS REVIEW until then.'
                    try {
                        Set-DonePanel $true
                        try { & $assertPanel } finally { Set-DonePanel $false }
                    } finally { $lblDoneCost.Text = ''; $lblDoneCost.Visible = $false }
                }
                Check-Layout ($sizeLabel + ' finished meetings chip fits the tab strip') {
                    $agentBefore = $btnConnectAgent.Bounds; $settingsBefore = $btnSettings.Bounds
                    $btnDoneList.Text = 'Finished Meetings (99)'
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
                Check-Layout ($sizeLabel + ' file status remains reachable') {
                    Show-Tab 'file'
                    try { Assert-LayoutBody $pnlFile $cardFileRun $txtStatus $btnStart $scale } finally { Show-Tab 'live' }
                }
                Check-Layout ($sizeLabel + ' file tab sits under the one-row header') {
                    Show-Tab 'file'
                    try {
                        Require-Layout ($script:activeTab -eq 'file') 'Show-Tab did not make the File tab active'
                        Require-Layout ($contentViewport.Top + $pnlFile.Top -ge $header.Bottom) ('File tab starts inside the header: ' + $pnlFile.Bounds + ' under ' + $header.Bounds)
                        $cards = @($cardFileSrc,$cardFileAi,$cardFileRun)
                        foreach ($c in $cards) {
                            Require-Layout ($c.Parent -eq $pnlFile) ('File card is not in the File tab: ' + $c.CardTitle)
                            Require-Layout ($c.Left -ge 0 -and $c.Top -ge 0 -and $c.Right -le $pnlFile.ClientSize.Width -and $c.Bottom -le $pnlFile.ClientSize.Height) ('File card is outside the File tab: ' + $c.CardTitle + ' ' + $c.Bounds + ' in ' + $pnlFile.ClientSize)
                        }
                        for ($i = 0; $i -lt $cards.Count; $i++) { for ($j = $i + 1; $j -lt $cards.Count; $j++) {
                            Require-Layout (-not $cards[$i].Bounds.IntersectsWith($cards[$j].Bounds)) ('File cards overlap: ' + $cards[$i].Bounds + ' / ' + $cards[$j].Bounds)
                        } }
                        Require-Layout ($contentViewport.AutoScrollMinSize.Height -ge $pnlFile.Height + [Math]::Floor(20 * $scale)) 'The scroll extent does not follow the File tab'
                    } finally { Show-Tab 'live' }
                    Require-Layout ($contentViewport.AutoScrollMinSize.Height -ge $pnlLive.Height + [Math]::Floor(20 * $scale) -and $contentViewport.AutoScrollMinSize.Height -le $pnlLive.Height + [Math]::Ceiling(24 * $scale) + 1) ('The scroll extent does not follow the Live tab back: ' + $contentViewport.AutoScrollMinSize + ' vs ' + $pnlLive.Size)
                }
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
                    $tw = Get-AppButtonContentWidth $btnSettings   # the gear icon and the text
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
                        @($secEngine, @($rdoEngineLocal,$rdoEngineCloud,$txtCloudKey,$btnCloudKeyShow,$lnkCloudTerms,$btnCloudKeyTest,$btnCloudKeyDelete,$lblCloudKeyStatus,$cmbLiveModel,$cmbLiveThreads,$lblEngineLocked)),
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
                    Require-Layout ($lblEngineLocked.Text -ceq 'Can Be Changed After Recording') ('Locked label text: ' + $lblEngineLocked.Text)
                    # Ruling 28: the one-line Settings labels fit whole (their longest text) and never cut with a glyph.
                    $oldEngine = $lblEngine.Text
                    try {
                        $lblEngine.Text = '99 Models  |  99 Threads  |  FFmpeg: Not Found'
                        foreach ($l in @($lblEngineLocked, $lblEngine, $lblSrcHint)) {
                            Require-Layout (-not $l.AutoEllipsis) ('A Settings label still cuts with an ellipsis: ' + $l.Text)
                            if (-not $l.Text) { continue }
                            $tw = [Windows.Forms.TextRenderer]::MeasureText($l.Text, $l.Font).Width
                            Require-Layout ($tw -le $l.ClientSize.Width) ('A Settings label does not fit: ' + $l.Text + ' ' + $tw + ' in ' + $l.ClientSize.Width)
                        }
                    } finally { $lblEngine.Text = $oldEngine }
                    $hint = '2 Playback and 3 Recording Device(s) Detected'
                    Require-Layout ([Windows.Forms.TextRenderer]::MeasureText($hint, $lblSrcHint.Font).Width -le $lblSrcHint.ClientSize.Width) ('The device count does not fit: ' + $lblSrcHint.ClientSize.Width)
                    # Task 24: the cloud controls of the Live engine section, their text whole and in order.
                    Require-Layout ($rdoEngineLocal.Text -ceq 'Local (Free, on This PC)' -and $rdoEngineLocal.Checked) ('Local radio: ' + $rdoEngineLocal.Text)
                    Require-Layout ($rdoEngineCloud.Text -ceq ('Cloud ' + [char]0x2013 + ' Soniox (Paid, Faster)') -and -not $rdoEngineCloud.Checked) ('Cloud radio: ' + $rdoEngineCloud.Text)
                    Require-Layout ($txtCloudKey.UseSystemPasswordChar -and $txtCloudKey.ShortcutsEnabled) 'The key field is not masked with shortcuts on'
                    Require-Layout ($lnkCloudTerms -is [Windows.Forms.LinkLabel] -and $lnkCloudTerms.Text -ceq 'Soniox Terms') ('Terms link: ' + $lnkCloudTerms.Text)
                    Require-Layout ($lblCloudKeyStatus.Text -eq '') ('Key status is set in the shell: ' + $lblCloudKeyStatus.Text)
                    foreach ($r in @($rdoEngineLocal, $rdoEngineCloud, $lnkCloudTerms)) {
                        $tw = [Windows.Forms.TextRenderer]::MeasureText($r.Text, $r.Font).Width
                        Require-Layout ($tw -le $r.Width) ('Text does not fit: ' + $r.Text + ' needs ' + $tw + ' in ' + $r.Width)
                    }
                    foreach ($pair in @(@($btnCloudKeyShow, 'Show'), @($btnCloudKeyShow, 'Hide'), @($btnCloudKeyTest, 'Test'), @($btnCloudKeyDelete, 'Delete Key'))) {
                        $tw = Get-AppButtonContentWidth $pair[0] $pair[1]
                        Require-Layout ($tw -le $pair[0].Width - [Math]::Floor(12 * $scale)) ('Button text does not fit: ' + $pair[1] + ' needs ' + $tw + ' in ' + $pair[0].Width)
                    }
                    Require-Layout ($rdoEngineLocal.Bottom -le $rdoEngineCloud.Top -and $rdoEngineCloud.Bottom -le $txtCloudKey.Top -and $txtCloudKey.Bottom -le $btnCloudKeyTest.Top -and $btnCloudKeyTest.Bottom -le $lnkCloudTerms.Top -and $lnkCloudTerms.Bottom -le $lblCloudKeyStatus.Top -and $lblCloudKeyStatus.Bottom -le $cmbLiveModel.Top) 'Live engine rows are out of order'
                    Require-Layout ($txtCloudKey.Right -le $btnCloudKeyShow.Left -and $btnCloudKeyTest.Right -le $btnCloudKeyDelete.Left) 'Live engine row items are out of order'
                    Require-Layout ($secLang.CardTitle -ceq 'Language and Vocabulary') ('Language section title: ' + $secLang.CardTitle)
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
                Check-Layout ($sizeLabel + ' a long device name: the closed box cuts it at a word, the list shows it whole (Ruling 32 F3)') {
                    # Device names are unbounded ('Realtek HD Audio 2nd output (Realtek(R) Auc' was cut mid-word).
                    $long = 'Realtek HD Audio 2nd output (Realtek(R) Audio) with a Very Long Fake Device Name for the Layout Test, Plugged into a Docking Station Behind a USB Hub in Meeting Room Two of the Third Floor'
                    $big = [Drawing.Size]::new([int]::MaxValue, [int]::MaxValue)
                    $flags = [Windows.Forms.TextFormatFlags]'NoPrefix, SingleLine'
                    foreach ($c in @($cmbOutputDev, $cmbInputDev)) {
                        $keep = @($c.Items); $keepIdx = $c.SelectedIndex
                        try {
                            Require-Layout ($c.DrawMode -eq [Windows.Forms.DrawMode]::OwnerDrawFixed) ('The device combo is not owner drawn: ' + $c.DrawMode)
                            $c.Items.Clear(); [void]$c.Items.Add('Speakers (Short)'); [void]$c.Items.Add($long); $c.SelectedIndex = 1
                            Update-DeviceComboFit $c
                            $itemW = [LayoutTests.ComboItemArea]::Width($c.Handle)
                            Require-Layout ($itemW -gt 0) ('GetComboBoxInfo failed for a device combo: ' + $itemW)
                            $bmp = New-Object Drawing.Bitmap ([Math]::Max(1, $c.DropDownWidth)), ([Math]::Max(1, $c.ItemHeight))
                            $g = [Drawing.Graphics]::FromImage($bmp)
                            try {
                                $editRect = [Drawing.Rectangle]::new(0, 0, $itemW, $c.ItemHeight)
                                Invoke-DeviceComboDraw $c (New-Object Windows.Forms.DrawItemEventArgs($g, $c.Font, $editRect, 1, [Windows.Forms.DrawItemState]::ComboBoxEdit))
                                $shown = [string]$c.ClosedText
                                Require-Layout ($shown.Length -gt 0 -and $shown -cne $long) ('The closed box does not cut the long name: [' + $shown + ']')
                                Require-Layout ($long.StartsWith($shown) -and $long.Substring($shown.Length) -match '^[\s,;:\-]') ('The closed box cuts the name mid-word: [' + $shown + ']')
                                Require-Layout (-not $shown.Contains([string][char]0x2026) -and -not $shown.EndsWith('...')) ('The closed box shows an ellipsis: ' + $shown)
                                $tw = [Windows.Forms.TextRenderer]::MeasureText($shown, $c.Font, $big, $flags).Width
                                Require-Layout ($tw -le $itemW) ('The closed text does not fit: ' + $tw + ' px in ' + $itemW)
                                Require-Layout ($tipControlBar.GetToolTip($c) -ceq $long) ('The tooltip is not the whole name: [' + $tipControlBar.GetToolTip($c) + ']')
                                # The open list: whole names, as wide as the longest (capped to the screen's working area).
                                $need = [Windows.Forms.TextRenderer]::MeasureText($long, $c.Font, $big, $flags).Width + [Windows.Forms.SystemInformation]::VerticalScrollBarWidth
                                $cap = [Windows.Forms.Screen]::FromControl($c).WorkingArea.Width
                                Require-Layout ($c.DropDownWidth -ge [Math]::Min($need, $cap) -and $c.DropDownWidth -le [Math]::Max($cap, $c.Width)) ('The open list is ' + $c.DropDownWidth + ' px for a name of ' + $need + ' (cap ' + $cap + ')')
                                # A short name is shown whole with no tooltip.
                                $c.SelectedIndex = 0
                                Invoke-DeviceComboDraw $c (New-Object Windows.Forms.DrawItemEventArgs($g, $c.Font, $editRect, 0, [Windows.Forms.DrawItemState]::ComboBoxEdit))
                                Require-Layout ([string]$c.ClosedText -ceq 'Speakers (Short)' -and $tipControlBar.GetToolTip($c) -eq '') ('A short name: [' + $c.ClosedText + '] tip [' + $tipControlBar.GetToolTip($c) + ']')
                                # A list row (not the closed box) is drawn whole and leaves the closed text alone.
                                Invoke-DeviceComboDraw $c (New-Object Windows.Forms.DrawItemEventArgs($g, $c.Font, [Drawing.Rectangle]::new(0, 0, $c.DropDownWidth, $c.ItemHeight), 1, [Windows.Forms.DrawItemState]::None))
                                Require-Layout ([string]$c.ClosedText -ceq 'Speakers (Short)') 'Drawing a list row changed the closed text'
                                # A real paint reaches the hook: the DrawItem handler (not this test) sets the tooltip.
                                # The main form is never shown here, so the real combo is borrowed by a shown scratch form.
                                $origParent = $c.Parent; $homeLoc = $c.Location; $homeSize = $c.Size
                                $pf = New-Object Windows.Forms.Form
                                try {
                                    $pf.StartPosition = 'Manual'; $pf.Location = [Drawing.Point]::new(40, 40); $pf.ClientSize = [Drawing.Size]::new([Math]::Max(300, $c.Width + 40), 120); $pf.ShowInTaskbar = $false
                                    $pf.Controls.Add($c); $c.Location = [Drawing.Point]::new(10, 10)
                                    $pf.Show(); [Windows.Forms.Application]::DoEvents()
                                    $c.SelectedIndex = 1
                                    $tipControlBar.SetToolTip($c, ''); $c.ClosedText = ''
                                    $c.Refresh(); $c.Update(); [Windows.Forms.Application]::DoEvents()
                                } finally { $origParent.Controls.Add($c); $c.Location = $homeLoc; $c.Size = $homeSize; $pf.Dispose() }
                                Require-Layout ($tipControlBar.GetToolTip($c) -ceq $long -and [string]$c.ClosedText.Length -gt 0) ('A real paint did not run the DrawItem hook: tip [' + $tipControlBar.GetToolTip($c) + '] closed [' + $c.ClosedText + ']')
                                # An emptied list leaves no stale tooltip (index -1).
                                $c.Items.Clear()
                                Invoke-DeviceComboDraw $c (New-Object Windows.Forms.DrawItemEventArgs($g, $c.Font, $editRect, -1, [Windows.Forms.DrawItemState]::ComboBoxEdit))
                                Require-Layout ($tipControlBar.GetToolTip($c) -eq '') ('An emptied device list kept the tooltip: [' + $tipControlBar.GetToolTip($c) + ']')
                            } finally { $g.Dispose(); $bmp.Dispose() }
                        } finally { $c.Items.Clear(); foreach ($i in $keep) { [void]$c.Items.Add($i) }; if ($keepIdx -lt $c.Items.Count) { $c.SelectedIndex = $keepIdx }; $tipControlBar.SetToolTip($c, '') }
                    }
                }
                Check-Layout ($sizeLabel + ' the wheel over a closed Settings combo scrolls Settings, not the value (Ruling 32 F1)') {
                    $oldLang = $cmbDefaultLang.SelectedIndex
                    try {
                        Show-SettingsPanel -Section 'lang'
                        $pnlSettings.AutoScrollPosition = [Drawing.Point]::Empty
                        Require-Layout ($cmbDefaultLang.Items.Count -ge 3) ('Default Language has ' + $cmbDefaultLang.Items.Count + ' items')
                        $cmbDefaultLang.SelectedIndex = 0
                        $canScroll = $pnlSettings.VerticalScroll.Visible
                        $before = $pnlSettings.VerticalScroll.Value
                        foreach ($notch in @(-120, -120, 120)) {
                            $pt = $cmbDefaultLang.PointToScreen([Drawing.Point]::new(20, 8))
                            [LayoutTests.Wheel]::Send($cmbDefaultLang.Handle, $notch, $pt.X, $pt.Y)
                            Require-Layout ($cmbDefaultLang.SelectedIndex -eq 0) ('The wheel changed Default Language to ' + $cmbDefaultLang.SelectedItem)
                        }
                        if (-not $canScroll) { Write-Output ('INFO ' + $sizeLabel + ': Settings fits, so the wheel scroll is not measured here') }
                        if ($canScroll) { Require-Layout ($pnlSettings.VerticalScroll.Value -gt $before) ('The wheel over Default Language did not scroll Settings: ' + $before + ' -> ' + $pnlSettings.VerticalScroll.Value) }
                        foreach ($c in @($cmbOutputDev, $cmbInputDev, $cmbLiveModel, $cmbLiveThreads, $cmbFinalModel, $cmbSnapTarget, $cmbLang, $cmbModel, $cmbFileLang)) {
                            if ($c.Items.Count -lt 2) { continue }
                            $keep = $c.SelectedIndex; $c.SelectedIndex = 0
                            try {
                                $pt = $c.PointToScreen([Drawing.Point]::new(20, 8))
                                [LayoutTests.Wheel]::Send($c.Handle, -120, $pt.X, $pt.Y)
                                Require-Layout ($c.SelectedIndex -eq 0) ('The wheel changed a closed combo to ' + $c.SelectedItem)
                            } finally { $c.SelectedIndex = $keep }
                        }
                    } finally { $cmbDefaultLang.SelectedIndex = $oldLang; Hide-SettingsPanel; $pnlSettings.AutoScrollPosition = [Drawing.Point]::Empty; Update-AppLayout -WorkingArea $area }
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
