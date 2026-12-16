# Ruling 29 report

Fixes: N1 installer heading 'Set Up AI Transcriber Studio' (src/SetupForm.cs; spec section 7 example; UiTests TitleMinor no longer lists 'up', plus an explicit heading check); N2 failure part 'copy audio'; N3 no-models warning ends 'in this folder: <path>' with no full stop; live-model combo slow suffix shortened to ' (Slow on PC)'.

RED (before fixes): InstallerTests ui-state failed 'setup heading capitalises the verb particle'; Test-LiveUi failed the new Ruling 29 check; Test-Layout failed 'Every live-model item fits the closed combo' (Large-v3-turbo-q5_0 label 385 px in an item area of 339; with ' (Slow on This PC)' still 343 px, so 'Slow on PC' was chosen).
GREEN: Build.ps1 -Test ok; InstallerTests all 641 passed; Test-LiveUi 183/0; Test-Layout 674/0; Test-Snapshots 17/0.
Transcriber-UI.ps1 has 12 CR bytes; dependencies.json is CRLF, no final newline, only ScriptSha256 changed.
