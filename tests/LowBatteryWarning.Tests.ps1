# tests\LowBatteryWarning.Tests.ps1
#
# When the 10% and 5% cards fire - above all on a charger that is too weak.
#
# Windows calls a laptop "plugged in" whenever a cable supplies anything at
# all. On an underpowered USB-C charger or dock the battery still drains, and
# the warnings were switched off for every plugged-in machine - so that laptop
# ran to zero and died without one word from its battery widget.

. (Join-Path $PSScriptRoot '_harness.ps1')
. (Import-WidgetFunction 'Update-FloatingBar', 'Get-PowerWatch', 'Test-BatteryRunningDown', 'Get-PillText',
    'Get-PowerText', 'Format-Duration')

Add-Type -AssemblyName System.Windows.Forms, System.Drawing

Write-Host 'LowBatteryWarning.Tests.ps1'

# The collaborators Update-FloatingBar calls, reduced to a recorder.
function Show-BatteryNotification {
    [OutputType([void])]
    param([string]$Message, [string]$SubMessage, [System.Drawing.Color]$Accent, [int]$HoldSeconds)
    $script:cards += @{ Message = $Message; Detail = $SubMessage }
}
function Update-PulseTimerState {
    [OutputType([void])]
    param()
}
function Get-AccentColor {
    [OutputType([System.Drawing.Color])]
    param([int]$Percent, [bool]$IsCharging)
    return [System.Drawing.Color]::Green
}

$script:t0 = [datetime]'2026-12-21T09:00:00'

function Reset-Pill {
    [OutputType([void])]
    param()
    if ($null -ne $script:floatingBar) { $script:floatingBar.Dispose() }
    $script:floatingBar = New-Object System.Windows.Forms.Form   # never shown
    $script:config = @{ DisplayMode = 'time'; Opacity = 0.85; RefreshInterval = 3000 }
    $script:cards = @()
    $script:animOK = $true
    $script:prevDisplayText = ''
    $script:lastBatteryInfo = @{}
    $script:currentDisplayColor = [System.Drawing.Color]::Green
    $script:lastPluggedState = $null
    $script:powerWatch = $null
    $script:plugCardPending = $null
    $script:wasFullyCharged = $false
    $script:fullChargeShown = $false
    $script:wasChargingLastUpdate = $false
    $script:lowBatCardRun10 = -1
    $script:lowBatCardRun5 = -1
    $script:lowBatPulseActive = $false
    $script:lowBatBorderAlpha = 0
    $script:lowBatOpacityPulse = $false
}

# One refresh tick, $At seconds in.
#   battery - unplugged   weak - plugged in, still draining
#   charging              holding - plugged in at a charge limit
function Send-Tick {
    [OutputType([void])]
    param([int]$At, [int]$Percent, [string]$State)
    $draining = $State -in @('battery', 'weak')
    Update-FloatingBar -Now $script:t0.AddSeconds($At) -BatteryInfo @{
        Percent        = $Percent
        IsCharging     = ($State -eq 'charging')
        IsPluggedIn    = ($State -ne 'battery')
        IsFullyCharged = $false
        NoBattery      = $false
        DischargeRate  = if ($draining) { 9000 } else { -1 }
        StatusText     = if ($State -eq 'charging') { 'Charging' }
        elseif ($State -eq 'holding') { 'Plugged In' }
        elseif ($Percent -le 10) { 'Critical' } else { 'Low' }
        TimeMinutes    = -1
        ETA            = ''
        PowerDrawWatts = -1.0
        PowerDrawKind  = ''
    }
}

# A held state, refreshed every 3 seconds the way the widget really does it.
function Send-Run {
    [OutputType([void])]
    param([int]$From, [int]$To, [int]$Percent, [string]$State)
    for ($s = $From; $s -le $To; $s += 3) { Send-Tick -At $s -Percent $Percent -State $State }
}

function Get-CardList {
    [OutputType([string])]
    param()
    return (@($script:cards | ForEach-Object { $_.Message }) -join ' | ')
}

Test-Case 'on battery: one card at 10%, one at 5% (the control case)' {
    Reset-Pill
    $at = 0
    foreach ($p in 12, 10, 9, 6, 5, 4) { Send-Tick -At ($at += 3) -Percent $p -State 'battery' }
    Assert-Equal 'Low Battery - 10% | Critical Battery - 5%' (Get-CardList)
    Assert-Equal 'Connect charger soon' $script:cards[0].Detail
}

Test-Case 'a weak charger does not mute the warnings while the battery drains' {
    Reset-Pill
    Send-Tick -At 0 -Percent 14 -State 'battery'
    Send-Run -From 3 -To 597 -Percent 14 -State 'weak'
    Send-Run -From 600 -To 1197 -Percent 10 -State 'weak'
    Assert-Equal $true $script:lowBatPulseActive
    Send-Tick -At 1200 -Percent 5 -State 'weak'
    Assert-Equal 'Low Battery - 10% | Critical Battery - 5%' (Get-CardList)
    # "Connect charger" is no help to someone who has
    Assert-True ($script:cards[0].Detail -match 'keeping up') $script:cards[0].Detail
    Assert-True ($script:cards[1].Detail -match 'keeping up') $script:cards[1].Detail
}

Test-Case 'a weak charger warns when BatteryPill starts on one already draining' {
    Reset-Pill
    Send-Run -From 0 -To 57 -Percent 8 -State 'weak'
    Assert-Equal '' (Get-CardList) 'not until the drain has lasted'
    Send-Run -From 60 -To 300 -Percent 8 -State 'weak'
    Assert-Equal 'Low Battery - 8%' (Get-CardList)
}

Test-Case 'one draining reading during a healthy charge is not a weak charger' {
    Reset-Pill
    Send-Run -From 0 -To 297 -Percent 6 -State 'charging'
    Send-Run -From 300 -To 597 -Percent 9 -State 'charging'
    Send-Tick -At 600 -Percent 9 -State 'weak'
    Send-Run -From 603 -To 900 -Percent 9 -State 'charging'
    Assert-Equal '' (Get-CardList)
}

Test-Case 'one draining reading right at launch is not a weak charger' {
    Reset-Pill
    Send-Tick -At 0 -Percent 9 -State 'weak'
    Send-Run -From 3 -To 300 -Percent 9 -State 'charging'
    Assert-Equal '' (Get-CardList)
    Assert-Equal $false $script:lowBatPulseActive
}

Test-Case 'a weak charger that flickers to charging still warns as the battery falls' {
    # Never a full minute of unbroken drain, but the level is going down.
    Reset-Pill
    $at = 0
    foreach ($p in 13, 12, 11, 10, 9, 8, 7, 6, 5, 4) {
        for ($i = 0; $i -lt 8; $i++) {
            Send-Run -From $at -To ($at + 6) -Percent $p -State 'weak'
            Send-Tick -At ($at + 9) -Percent $p -State 'charging'
            $at += 12
        }
    }
    Assert-Equal 'Low Battery - 10% | Critical Battery - 5%' (Get-CardList)
}

Test-Case 'a level wobbling by one point on a healthy charger never warns' {
    Reset-Pill
    for ($at = 0; $at -lt 600; $at += 12) {
        Send-Run -From $at -To ($at + 3) -Percent 9 -State 'charging'
        Send-Tick -At ($at + 6) -Percent 8 -State 'weak'
        Send-Tick -At ($at + 9) -Percent 8 -State 'charging'
    }
    Assert-Equal '' (Get-CardList)
}

Test-Case 'plugging in at 8% is never answered with a warning card' {
    # The rate lags the cable: for the first ticks (WMI polls behind .NET) and
    # up to half a minute on some firmware the pack still reads as draining.
    Reset-Pill
    Send-Tick -At 0 -Percent 8 -State 'battery'
    $script:cards = @()
    foreach ($s in 3, 6, 30, 45) { Send-Tick -At $s -Percent 8 -State 'weak' }
    Assert-Equal '' (Get-CardList)
    Assert-Equal $false $script:lowBatPulseActive 'the red pulse must stop the moment the cable goes in'
    Send-Tick -At 63 -Percent 8 -State 'charging'
    Assert-Equal '' (Get-CardList)
}

Test-Case 'a charger hovering at break-even warns once, not on every wobble' {
    Reset-Pill
    Send-Run -From 0 -To 99 -Percent 14 -State 'weak'
    for ($s = 102; $s -lt 160; $s += 6) {
        Send-Tick -At $s -Percent 9 -State 'weak'
        Send-Tick -At ($s + 3) -Percent 9 -State 'charging'
    }
    Assert-Equal 'Low Battery - 9%' (Get-CardList)
}

Test-Case 'charging or holding on the cable never warns' {
    Reset-Pill
    foreach ($s in 0, 100, 200) { Send-Tick -At $s -Percent 4 -State 'charging' }
    foreach ($s in 300, 400) { Send-Tick -At $s -Percent 4 -State 'holding' }
    Assert-Equal '' (Get-CardList)
    Assert-Equal $false $script:lowBatPulseActive
}

Test-Case 'unplugging again starts a new cycle: the 10% card returns' {
    Reset-Pill
    Send-Tick -At 0 -Percent 9 -State 'battery'
    Send-Tick -At 3 -Percent 9 -State 'charging'
    Send-Tick -At 60 -Percent 9 -State 'battery'
    Assert-Equal 'Low Battery - 9% | Low Battery - 9%' (Get-CardList)
}

Test-Case 'unplugging after a card on the cable starts a new cycle' {
    Reset-Pill
    Send-Run -From 0 -To 120 -Percent 9 -State 'weak'
    Assert-Equal 'Low Battery - 9%' (Get-CardList)
    Send-Run -From 123 -To 600 -Percent 11 -State 'charging'
    $script:cards = @()
    Send-Run -From 603 -To 900 -Percent 11 -State 'battery'
    Assert-Equal '' (Get-CardList)
    Send-Run -From 903 -To 1200 -Percent 6 -State 'battery'
    Assert-Equal 'Low Battery - 6%' (Get-CardList)
    Assert-Equal 'Connect charger soon' $script:cards[0].Detail
}

Test-Case 'unplugging after both cards on the cable brings both back' {
    Reset-Pill
    Send-Run -From 0 -To 120 -Percent 6 -State 'weak'
    Send-Run -From 123 -To 300 -Percent 4 -State 'weak'
    Assert-Equal 'Low Battery - 6% | Critical Battery - 4%' (Get-CardList)
    Send-Run -From 303 -To 600 -Percent 7 -State 'charging'
    $script:cards = @()
    $at = 603
    foreach ($p in 7, 6, 5, 4, 3, 2, 1, 0) {
        Send-Run -From $at -To ($at + 57) -Percent $p -State 'battery'
        $at += 60
    }
    Assert-Equal 'Low Battery - 7% | Critical Battery - 5%' (Get-CardList)
}

Test-Case 'a loose cable shows each card once, not on every reconnect' {
    foreach ($onCable in 'weak', 'charging') {
        Reset-Pill
        Send-Run -From 0 -To 120 -Percent 9 -State $onCable
        for ($at = 123; $at -lt 600; $at += 18) {
            Send-Run -From $at -To ($at + 6) -Percent 9 -State 'battery'
            Send-Run -From ($at + 9) -To ($at + 15) -Percent 9 -State $onCable
        }
        Send-Run -From 603 -To 900 -Percent 9 -State $onCable
        Assert-Equal 'Low Battery - 9%' (Get-CardList) $onCable
    }
}

Test-Case 'a brief reconnect on battery does not repeat the card afterwards' {
    Reset-Pill
    Send-Run -From 0 -To 60 -Percent 9 -State 'battery'
    Send-Run -From 63 -To 69 -Percent 9 -State 'charging'
    Send-Run -From 72 -To 600 -Percent 9 -State 'battery'
    Assert-Equal 'Low Battery - 9%' (Get-CardList)
}

Test-Case 'a clock set back mid-cycle does not repeat cards' {
    Reset-Pill
    Send-Run -From 7200 -To 7320 -Percent 9 -State 'weak'
    Send-Run -From 3600 -To 3900 -Percent 9 -State 'weak'
    Send-Run -From 3903 -To 4200 -Percent 9 -State 'battery'
    Assert-Equal 'Low Battery - 9% | Low Battery - 9%' (Get-CardList) 'one on the cable, one unplugged'
}

# ---- Sleep: no refreshes happen, so nothing was watched ----

Test-Case 'plugged in at 8%, asleep for two hours: waking up is not a weak charger' {
    # The last reading before sleep, and the first after it, still say draining
    Reset-Pill
    Send-Tick -At 0 -Percent 8 -State 'battery'
    $script:cards = @()
    Send-Run -From 3 -To 9 -Percent 8 -State 'weak'
    Send-Tick -At 7209 -Percent 8 -State 'weak'
    Assert-Equal '' (Get-CardList) 'the two hours asleep are not two hours of draining'
    Assert-Equal $false $script:lowBatPulseActive
    Send-Run -From 7212 -To 7500 -Percent 99 -State 'charging'
    Assert-Equal '' (Get-CardList)
}

Test-Case 'charge lost while asleep does not turn one draining reading into a warning' {
    Reset-Pill
    Send-Run -From 0 -To 300 -Percent 12 -State 'charging'
    Send-Tick -At 7500 -Percent 9 -State 'weak'
    Send-Run -From 7503 -To 7800 -Percent 9 -State 'charging'
    Assert-Equal '' (Get-CardList)
}

Test-Case 'a real weak charger still warns after waking, once the drain has lasted' {
    Reset-Pill
    Send-Run -From 0 -To 9 -Percent 8 -State 'weak'
    Send-Run -From 7209 -To 7266 -Percent 8 -State 'weak'
    Assert-Equal '' (Get-CardList)
    Send-Run -From 7269 -To 7500 -Percent 8 -State 'weak'
    Assert-Equal 'Low Battery - 8%' (Get-CardList)
    Assert-True ($script:cards[0].Detail -match 'keeping up') $script:cards[0].Detail
}

Test-Case 'unplugged and low on waking: the card does not wait' {
    Reset-Pill
    Send-Run -From 0 -To 60 -Percent 14 -State 'battery'
    Send-Tick -At 7260 -Percent 9 -State 'battery'
    Assert-Equal 'Low Battery - 9%' (Get-CardList)
}

Test-Case 'charged while asleep: the cards are ready again for the next drain' {
    Reset-Pill
    Send-Run -From 0 -To 60 -Percent 9 -State 'battery'
    Send-Tick -At 63 -Percent 9 -State 'charging'
    Send-Run -From 7263 -To 7300 -Percent 60 -State 'battery'
    Send-Tick -At 7302 -Percent 9 -State 'battery'
    Assert-Equal 'Low Battery - 9% | Low Battery - 9%' (Get-CardList)
}

Test-Case 'the first reading after waking can still be the one from before sleep' {
    # The battery is read in the background: the first refresh after waking
    # collects the answer that was already waiting when the laptop fell asleep.
    Reset-Pill
    Send-Run -From 0 -To 300 -Percent 12 -State 'charging'
    Send-Tick -At 7500 -Percent 12 -State 'charging'
    Send-Tick -At 7503 -Percent 9 -State 'weak'
    Send-Run -From 7506 -To 7800 -Percent 9 -State 'charging'
    Assert-Equal '' (Get-CardList) 'the 3 points were lost asleep, not on this charger'
}

Test-Case 'charged and unplugged while asleep: the next drain warns again' {
    # The cable came and went unseen, so for the widget it is all one cycle
    Reset-Pill
    foreach ($p in 9, 5) { Send-Run -From (60 * (9 - $p)) -To (60 * (9 - $p) + 30) -Percent $p -State 'battery' }
    Assert-Equal 'Low Battery - 9% | Critical Battery - 5%' (Get-CardList)
    $script:cards = @()
    Send-Run -From 28800 -To 28830 -Percent 100 -State 'battery'
    foreach ($p in 11, 10, 6, 5) { Send-Tick -At (40000 - 60 * $p) -Percent $p -State 'battery' }
    Assert-Equal 'Low Battery - 10% | Critical Battery - 5%' (Get-CardList)
}

Test-Case 'the slowest refresh setting is not mistaken for sleep' {
    Reset-Pill
    $script:config.RefreshInterval = 60000
    foreach ($s in 0, 60, 120, 180) { Send-Tick -At $s -Percent 8 -State 'weak' }
    Assert-Equal 'Low Battery - 8%' (Get-CardList)
}

if ($null -ne $script:floatingBar) { $script:floatingBar.Dispose() }

exit (Complete-Tests)
