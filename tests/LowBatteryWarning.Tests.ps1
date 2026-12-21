# tests\LowBatteryWarning.Tests.ps1
#
# When the 10% and 5% cards fire - above all on a charger that is too weak.
#
# Windows calls a laptop "plugged in" whenever a cable supplies anything at
# all. On an underpowered USB-C charger or dock the battery still drains, and
# the warnings were switched off for every plugged-in machine - so that laptop
# ran to zero and died without one word from its battery widget.

. (Join-Path $PSScriptRoot '_harness.ps1')
. (Import-WidgetFunction 'Update-FloatingBar', 'Test-BatteryRunningDown', 'Get-PillText', 'Get-PowerText',
    'Format-Duration')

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
    $script:config = @{ DisplayMode = 'time'; Opacity = 0.85 }
    $script:cards = @()
    $script:animOK = $true
    $script:prevDisplayText = ''
    $script:lastBatteryInfo = @{}
    $script:currentDisplayColor = [System.Drawing.Color]::Green
    $script:lastPluggedState = $null
    $script:acConnectedAt = $null
    $script:plugCardPending = $null
    $script:wasFullyCharged = $false
    $script:fullChargeShown = $false
    $script:wasChargingLastUpdate = $false
    $script:lowBatShown10 = $false
    $script:lowBatShown5 = $false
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
    Send-Tick -At 3 -Percent 14 -State 'weak'
    Send-Tick -At 600 -Percent 10 -State 'weak'
    Assert-Equal $true $script:lowBatPulseActive
    Send-Tick -At 1200 -Percent 5 -State 'weak'
    Assert-Equal 'Low Battery - 10% | Critical Battery - 5%' (Get-CardList)
    # "Connect charger" is no help to someone who has
    Assert-True ($script:cards[0].Detail -match 'keeping up') $script:cards[0].Detail
    Assert-True ($script:cards[1].Detail -match 'keeping up') $script:cards[1].Detail
}

Test-Case 'a weak charger warns when BatteryPill starts on one already draining' {
    Reset-Pill
    Send-Tick -At 0 -Percent 8 -State 'weak'
    Assert-Equal 'Low Battery - 8%' (Get-CardList)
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
    Send-Tick -At 0 -Percent 14 -State 'weak'
    for ($s = 100; $s -lt 160; $s += 6) {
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

if ($null -ne $script:floatingBar) { $script:floatingBar.Dispose() }

exit (Complete-Tests)
