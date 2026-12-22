# tests\AutoStart.Tests.ps1
#
# Regression suite for the "Start with Windows" shortcut.
#
# BatteryPill ships as BatteryPill-<version>.exe, so every update leaves the
# previous target missing. That makes the shortcut's TARGET, not its mere
# existence, the thing that decides whether the app actually starts - and the
# thing the Settings checkbox has to report honestly. A checkbox that says
# "on" while nothing starts is worse than one that says "off".

. (Join-Path $PSScriptRoot '_harness.ps1')
. (Import-WidgetFunction 'Get-AutoStartEnabled', 'Get-AutoStartTarget',
    'Repair-AutoStartShortcut', 'Get-BatteryPillExeVersion', 'Set-AutoStart', 'Get-StartupShortcutPath', 'Get-ExePath',
    'Write-IoFailure', 'Show-BatteryNotification')

Write-Host 'AutoStart.Tests.ps1'

# Write-IoFailure's module state
$script:ioFailures = New-Object System.Collections.ArrayList
$script:ioNotifyEnabled = $false
$script:ioFailureAccent = $null

$script:asDir = Join-Path $env:TEMP ("batterypill-autostart-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $script:asDir
# Long form: GitHub's Windows runners set TEMP to an 8.3 short path
# (C:\Users\RUNNER~1\...), while a shortcut's TargetPath always reads back
# long - so comparing the two failed three cases in CI only, for the same file.
$script:asDir = (Get-Item -LiteralPath $script:asDir).FullName
$script:lnk = Join-Path $script:asDir 'BatteryPill.lnk'

function New-FakeExe {
    [OutputType([string])]
    param([string]$Name)
    $p = Join-Path $script:asDir $Name
    Set-Content -LiteralPath $p -Value 'not really an exe' -Encoding Ascii
    return $p
}

function New-VersionedExe {
    # A real exe carrying the version info Build.ps1 stamps. Never run.
    [OutputType([string])]
    param([string]$Name, [string]$Version, [string]$Title = 'BatteryPill')
    $p = Join-Path $script:asDir $Name
    $code = '[assembly: System.Reflection.AssemblyTitle("{0}")] [assembly: System.Reflection.AssemblyFileVersion("{1}")] class P {{ static void Main() {{ }} }}' -f $Title, $Version
    Add-Type -TypeDefinition $code -OutputAssembly $p -OutputType ConsoleApplication
    return $p
}

function New-ShortcutTo {
    [OutputType([void])]
    param([string]$Target)
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($script:lnk)
    $sc.TargetPath = $Target
    $sc.Save()
}

function Remove-Shortcut {
    [OutputType([void])]
    param()
    if (Test-Path $script:lnk) { Remove-Item $script:lnk -Force }
}

Test-Case 'no shortcut means auto-start is off' {
    Remove-Shortcut
    Assert-Equal $false (Get-AutoStartEnabled -ShortcutPath $script:lnk)
    Assert-Equal '' (Get-AutoStartTarget -ShortcutPath $script:lnk)
}

Test-Case 'a shortcut pointing at a real exe means auto-start is on' {
    $exe = New-FakeExe -Name 'BatteryPill-1.3.2.exe'
    New-ShortcutTo -Target $exe
    Assert-Equal $true (Get-AutoStartEnabled -ShortcutPath $script:lnk)
    Assert-Equal $exe (Get-AutoStartTarget -ShortcutPath $script:lnk)
}

Test-Case 'a shortcut pointing at a DELETED exe does not count as on' {
    # The update case: BatteryPill-1.3.2.exe is replaced by 1.3.3 and the old
    # file goes away. The .lnk survives, so a bare Test-Path reported the
    # checkbox as ON while nothing started with Windows any more.
    $exe = New-FakeExe -Name 'BatteryPill-1.3.2.exe'
    New-ShortcutTo -Target $exe
    Remove-Item -LiteralPath $exe -Force
    Assert-Equal $false (Get-AutoStartEnabled -ShortcutPath $script:lnk)
}

Test-Case 'an orphaned shortcut is repaired to the running exe' {
    $old = New-FakeExe -Name 'BatteryPill-1.3.2.exe'
    New-ShortcutTo -Target $old
    Remove-Item -LiteralPath $old -Force
    $new = New-FakeExe -Name 'BatteryPill-1.3.3.exe'
    Assert-Equal $true (Repair-AutoStartShortcut -ShortcutPath $script:lnk -ExePath $new)
    Assert-Equal $new (Get-AutoStartTarget -ShortcutPath $script:lnk)
    Assert-Equal $true (Get-AutoStartEnabled -ShortcutPath $script:lnk)
}

Test-Case 'a healthy shortcut is left alone, even pointing at another build' {
    # Deliberately narrow: only a target that is MISSING or provably an older
    # BatteryPill is replaced. These files carry no version, so nothing is
    # proven and the user's shortcut stands.
    $keep = New-FakeExe -Name 'BatteryPill-1.3.2.exe'
    New-ShortcutTo -Target $keep
    $other = New-FakeExe -Name 'BatteryPill-1.3.3.exe'
    Assert-Equal $false (Repair-AutoStartShortcut -ShortcutPath $script:lnk -ExePath $other)
    Assert-Equal $keep (Get-AutoStartTarget -ShortcutPath $script:lnk)
}

Test-Case 'after an update, auto-start moves to the new version even if the old exe is still there' {
    # The website serves one file name, so a second download lands next to the
    # first as "BatteryPill (1).exe". The old one still exists, so the next
    # sign-in started the OLD version again - and it offered the update again.
    $old = New-VersionedExe -Name 'BatteryPill.exe' -Version '1.4.0.0'
    $new = New-VersionedExe -Name 'BatteryPill (1).exe' -Version '1.10.0.0'
    New-ShortcutTo -Target $old
    Assert-Equal $true (Repair-AutoStartShortcut -ShortcutPath $script:lnk -ExePath $new)
    Assert-Equal $new (Get-AutoStartTarget -ShortcutPath $script:lnk)
}

Test-Case 'running an OLDER or the same version never moves auto-start' {
    $newer = New-VersionedExe -Name 'keep-newer.exe' -Version '1.10.0.0'
    $older = New-VersionedExe -Name 'run-older.exe' -Version '1.9.0.0'
    $same = New-VersionedExe -Name 'run-same.exe' -Version '1.10.0.0'
    New-ShortcutTo -Target $newer
    Assert-Equal $false (Repair-AutoStartShortcut -ShortcutPath $script:lnk -ExePath $older)
    Assert-Equal $false (Repair-AutoStartShortcut -ShortcutPath $script:lnk -ExePath $same)
    Assert-Equal $newer (Get-AutoStartTarget -ShortcutPath $script:lnk)
}

Test-Case 'a shortcut to some other program is never taken over' {
    $foreign = New-VersionedExe -Name 'launcher.exe' -Version '1.0.0.0' -Title 'My Launcher'
    $new = New-VersionedExe -Name 'pill-new.exe' -Version '1.10.0.0'
    New-ShortcutTo -Target $foreign
    Assert-Equal $false (Repair-AutoStartShortcut -ShortcutPath $script:lnk -ExePath $new)
    Assert-Equal $foreign (Get-AutoStartTarget -ShortcutPath $script:lnk)
}

Test-Case 'version reading: real builds only, $null for anything else' {
    $exe = New-VersionedExe -Name 'ver.exe' -Version '1.3.3.0'
    Assert-Equal '1.3.3.0' ([string](Get-BatteryPillExeVersion -Path $exe))
    # Early releases (v1.1.0 and before) shipped under the old title
    $first = New-VersionedExe -Name 'ver-first.exe' -Version '1.0.0.0' -Title 'Battery Widget'
    Assert-Equal '1.0.0.0' ([string](Get-BatteryPillExeVersion -Path $first))
    Assert-Equal $null (Get-BatteryPillExeVersion -Path (New-FakeExe -Name 'fake.exe'))
    Assert-Equal $null (Get-BatteryPillExeVersion -Path (Join-Path $script:asDir 'missing.exe'))
}

Test-Case 'repairing when there is no shortcut at all does nothing' {
    Remove-Shortcut
    $exe = New-FakeExe -Name 'BatteryPill-1.3.3.exe'
    Assert-Equal $false (Repair-AutoStartShortcut -ShortcutPath $script:lnk -ExePath $exe)
    Assert-Equal $false (Test-Path $script:lnk)
}

Test-Case 'an unreadable shortcut is not reported as off' {
    # A shortcut we cannot inspect (locked by another process, odd format) is
    # still sitting in the Startup folder and Windows will most likely run it.
    # Claiming "off" would be the same lie in the other direction.
    Remove-Shortcut
    Set-Content -LiteralPath $script:lnk -Value 'not a real shortcut' -Encoding Ascii
    Assert-Equal '' (Get-AutoStartTarget -ShortcutPath $script:lnk)
    Assert-Equal $true (Get-AutoStartEnabled -ShortcutPath $script:lnk)
    # ...and it must not be "repaired" either - we cannot know what it meant.
    $exe = New-FakeExe -Name 'BatteryPill-1.3.3.exe'
    Assert-Equal $false (Repair-AutoStartShortcut -ShortcutPath $script:lnk -ExePath $exe)
    Remove-Shortcut
}

Test-Case 'turning auto-start off removes the shortcut' {
    $exe = New-FakeExe -Name 'BatteryPill-1.3.3.exe'
    New-ShortcutTo -Target $exe
    Assert-Equal $true (Set-AutoStart -Enable $false -ShortcutPath $script:lnk)
    Assert-Equal $false (Get-AutoStartEnabled -ShortcutPath $script:lnk)
}

Remove-Item -LiteralPath $script:asDir -Recurse -Force -ErrorAction SilentlyContinue

exit (Complete-Tests)
