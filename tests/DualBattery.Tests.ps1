# tests\DualBattery.Tests.ps1
#
# Laptops with two batteries (older ThinkPads, Surface Book). Only the first
# pack used to be read, so a ThinkPad that had drained pack 1 and was running
# happily on a full pack 2 showed 0%, "Critical", and fired the 5% alarm.
#
# Three layers, each tested on its own:
#   BatteryQuery (010-init, C#)  - reads EVERY pack, joined per pack
#   Join-BatteryPacks (020)      - adds them up into one whole-laptop battery
#   Get-BatteryInfo (020)        - what the pill, popup and alarms then see

. (Join-Path $PSScriptRoot '_harness.ps1')
. (Import-WidgetFunction @(
        'Read-DeviceNumber', 'Join-BatteryPacks', 'Get-BatteryInfo', 'Get-PowerDraw',
        'Get-SmoothedTimeRemaining', 'Update-EMARate', 'Get-CapacityDerivedRate'))

Write-Host 'DualBattery.Tests.ps1'

$t0 = [datetime]'2026-07-29T09:00:00'

function Reset-WidgetState {
    [OutputType([void])]
    param()
    $script:emaRate = -1
    $script:lastValidRate = -1
    $script:lastValidRateTime = $null
    $script:rateHistory = New-Object System.Collections.ArrayList
    $script:lastCapacityCheck = $null
    $script:capacityRateMismatchCount = 0
    $script:lastAcState = $null
    $script:lastChargingState = $null
    $script:stateChangeTime = $null
    $script:hysteresisSeconds = 2
    $script:lastPackCount = 0
    $script:lastStateChange = @{ Time = $null; Percent = -1; State = "" }
}

# One pack, as BatteryQuery hands it over (root\WMI values, mWh and mW)
function New-Pack {
    [OutputType([pscustomobject])]
    param(
        # any-typed: a firmware value - number, $null, or a UInt32 sentinel.
        [AllowNull()][object]$Remaining = 20000,
        # any-typed: ditto.
        [AllowNull()][object]$Full = 40000,
        # any-typed: ditto.
        [AllowNull()][object]$Design = 50000,
        # any-typed: ditto.
        [AllowNull()][object]$Out = 0,
        # any-typed: ditto.
        [AllowNull()][object]$In = 0,
        [string]$State = 'idle',
        [bool]$Ac = $false,
        [bool]$Relative = $false,
        # any-typed: ditto.
        [AllowNull()][object]$BatteryStatus = $null
    )
    return [pscustomobject]@{
        RemainingCapacity  = $Remaining
        FullChargeCapacity = $Full
        DesignCapacity     = $Design
        DischargeRate      = $Out
        ChargeRate         = $In
        Charging           = ($State -eq 'charging')
        Discharging        = ($State -eq 'discharging')
        PowerOnline        = $Ac
        Relative           = $Relative
        BatteryStatus      = $BatteryStatus
    }
}

# Windows' own status, which already covers the whole laptop
function New-Power {
    [OutputType([pscustomobject])]
    param([bool]$Ac = $false, [int]$Flags = 0, [double]$Fraction = 255, [int]$Seconds = -1)
    return [pscustomobject]@{
        BatteryChargeStatus  = $Flags
        BatteryLifePercent   = $Fraction
        BatteryLifeRemaining = $Seconds
        PowerLineStatus      = $(if ($Ac) { 'Online' } else { 'Offline' })
    }
}

function Read-Laptop {
    [OutputType([hashtable])]
    param([object[]]$Packs, [pscustomobject]$Power = (New-Power), [datetime]$At = $t0, [switch]$Continue)
    if (-not $Continue) { Reset-WidgetState }
    return (Get-BatteryInfo -Now $At -WmiBattery $Packs -PowerStatus $Power)
}

# ---- One empty pack: the reported bug ----

Test-Case 'the reported bug, in plain Win32_Battery terms: 0% + 100% is not Critical' {
    $win = @(0, 100 | ForEach-Object {
            [pscustomobject]@{ EstimatedChargeRemaining = $_; BatteryStatus = 1; FullChargeCapacity = 24000; DesignCapacity = 24000; EstimatedRunTime = 71582788 }
        })
    $i = Read-Laptop $win
    Assert-Equal 'Discharging' $i.StatusText
    Assert-Equal 50 $i.Percent
}

Test-Case 'one empty pack: a full second pack is not a Critical laptop' {
    $i = Read-Laptop @((New-Pack -Remaining 0 -Full 20000), (New-Pack -Remaining 60000 -Full 60000 -Out 10000 -State discharging))
    Assert-Equal 75 $i.Percent
    Assert-Equal 'Discharging' $i.StatusText
    Assert-Equal 80000 $i.FullChargeCapacity
    Assert-Equal 10.0 $i.PowerDrawWatts
    Assert-Equal 360 $i.TimeMinutes '60 Wh at 10 W'
}

Test-Case 'one empty pack: the order Windows lists them in does not matter' {
    $i = Read-Laptop @((New-Pack -Remaining 60000 -Full 60000 -Out 10000 -State discharging), (New-Pack -Remaining 0 -Full 20000))
    Assert-Equal 75 $i.Percent
    Assert-Equal 360 $i.TimeMinutes
}

Test-Case 'both packs nearly empty is still Critical (the alarm is not disabled)' {
    $i = Read-Laptop @((New-Pack -Remaining 0 -Full 20000), (New-Pack -Remaining 5000 -Full 60000 -Out 10000 -State discharging))
    Assert-Equal 6 $i.Percent
    Assert-Equal 'Critical' $i.StatusText
}

Test-Case 'an empty pack that claims to discharge with no rate does not hide the power draw' {
    $i = Read-Laptop @((New-Pack -Remaining 0 -Full 20000 -Out $null -State discharging), (New-Pack -Remaining 60000 -Full 60000 -Out 10000 -State discharging))
    Assert-Equal 10.0 $i.PowerDrawWatts
    Assert-Equal 360 $i.TimeMinutes
}

# ---- Draining and charging ----

Test-Case 'both packs draining: the rates add up' {
    $i = Read-Laptop @((New-Pack -Out 6000 -State discharging), (New-Pack -Out 4000 -State discharging))
    Assert-Equal 50 $i.Percent
    Assert-Equal 10000 $i.DischargeRate
    Assert-Equal 10.0 $i.PowerDrawWatts
    Assert-Equal 240 $i.TimeMinutes
}

Test-Case 'one pack charging while the other idles: charging, with time for the whole laptop' {
    $packs = @((New-Pack -Remaining 40000 -Ac $true), (New-Pack -Remaining 10000 -In 20000 -State charging -Ac $true))
    $i = Read-Laptop $packs (New-Power -Ac $true -Flags 8)
    Assert-True $i.IsCharging 'one pack is taking charge'
    Assert-Equal 'Charging' $i.StatusText
    Assert-Equal 62 $i.Percent
    Assert-Equal 'charge' $i.PowerDrawKind
    Assert-Equal 20.0 $i.PowerDrawWatts
    # 62% (whole percent, as Windows reports it) of 80 Wh leaves 30.4 Wh at 20 W
    Assert-Equal 91 $i.TimeMinutes
}

Test-Case 'a full first pack does not make the laptop Fully Charged while the second still charges' {
    $packs = @((New-Pack -Remaining 40000 -Ac $true), (New-Pack -Remaining 39900 -In 5000 -State charging -Ac $true))
    $i = Read-Laptop $packs (New-Power -Ac $true -Flags 8)
    Assert-Equal 99 $i.Percent
    Assert-Equal $false $i.IsFullyCharged
    Assert-Equal 'Charging' $i.StatusText
}

Test-Case 'both packs full on AC: Fully Charged' {
    $packs = @((New-Pack -Remaining 40000 -Ac $true), (New-Pack -Remaining 40000 -Ac $true))
    $i = Read-Laptop $packs (New-Power -Ac $true)
    Assert-Equal 100 $i.Percent
    Assert-Equal 'Fully Charged' $i.StatusText
}

Test-Case 'Windows calling every pack fully charged is believed, as with one battery' {
    $packs = @((New-Pack -Remaining 39500 -Ac $true -BatteryStatus 3), (New-Pack -Remaining 39500 -Ac $true -BatteryStatus 3))
    $i = Read-Laptop $packs (New-Power -Ac $true)
    Assert-Equal 'Fully Charged' $i.StatusText
}

Test-Case 'both packs holding at a charge limit: plugged in, no invented rate' {
    $packs = @((New-Pack -Remaining 32000 -Ac $true), (New-Pack -Remaining 32000 -Ac $true))
    $i = Read-Laptop $packs (New-Power -Ac $true)
    Assert-Equal 80 $i.Percent
    Assert-Equal 'Plugged In' $i.StatusText
    Assert-Equal (-1.0) $i.PowerDrawWatts
}

Test-Case 'a weak charger: draining more than it charges is a drain, and stays Critical when low' {
    # .NET says "Charging" because one pack is - the laptop as a whole is losing charge
    $packs = @((New-Pack -Remaining 2000 -In 3000 -State charging -Ac $true), (New-Pack -Remaining 4000 -Out 15000 -State discharging -Ac $true))
    $i = Read-Laptop $packs (New-Power -Ac $true -Flags 8)
    Assert-Equal $false $i.IsCharging
    Assert-Equal 12000 $i.DischargeRate
    Assert-Equal 'Critical' $i.StatusText
    Assert-True $i.IsPluggedIn 'the cable is in'
}

# ---- A pack with no rate ----

Test-Case 'a draining pack with no rate: no half-true watts, and Windows supplies the time' {
    foreach ($unknown in @($null, 2147483648, 4294967295)) {
        $packs = @((New-Pack -Out 8000 -State discharging), (New-Pack -Out $unknown -State discharging))
        $i = Read-Laptop $packs (New-Power -Seconds 7200)
        Assert-Equal 50 $i.Percent
        Assert-Equal (-1.0) $i.PowerDrawWatts 'part of the draw is not the draw'
        Assert-Equal 120 $i.TimeMinutes
    }
}

Test-Case 'a draining pack with no rate, on a weak charger: still seen as draining' {
    $packs = @((New-Pack -Remaining 2000 -Out 8000 -State discharging -Ac $true), (New-Pack -Remaining 2000 -Out $null -State discharging -Ac $true))
    $i = Read-Laptop $packs (New-Power -Ac $true)
    Assert-True ($i.DischargeRate -gt 0) 'the known drain must keep the low-battery warning alive'
    Assert-Equal 'Critical' $i.StatusText
}

Test-Case 'an IDLE pack with no rate is moving nothing: the draw is complete' {
    $i = Read-Laptop @((New-Pack -Out 8000 -State discharging), (New-Pack -Out $null -In $null))
    Assert-Equal 8.0 $i.PowerDrawWatts
}

Test-Case 'no pack reports a rate: nothing invented' {
    $i = Read-Laptop @((New-Pack -Out $null -State discharging), (New-Pack -Out $null -State discharging))
    Assert-Equal 50 $i.Percent
    Assert-Equal (-1) $i.DischargeRate
    Assert-Equal (-1) $i.TimeMinutes
}

Test-Case 'absurdly large rates do not crash the reading' {
    # 2147483647 is what a signed "unknown" looks like, and it passes for a number
    foreach ($other in @(5000, 2147483647)) {
        $out = @((New-Pack -Out 2147483647 -State discharging), (New-Pack -Out $other -State discharging))
        $i = Read-Laptop $out (New-Power -Seconds 7200)
        Assert-Equal 50 $i.Percent
        Assert-Equal (-1.0) $i.PowerDrawWatts
        Assert-Equal 120 $i.TimeMinutes
        $in = @((New-Pack -In 2147483647 -State charging -Ac $true), (New-Pack -In $other -State charging -Ac $true))
        Assert-Equal 'Charging' (Read-Laptop $in (New-Power -Ac $true -Flags 8)).StatusText
    }
}

# ---- Packs using different units ----

Test-Case 'a pack in relative units is never added to one in mWh: Windows supplies the percent' {
    $packs = @((New-Pack -Remaining 0 -Full 20000 -Out 0), (New-Pack -Remaining 90 -Full 100 -Design 100 -Out 5 -State discharging -Relative $true))
    $i = Read-Laptop $packs (New-Power -Fraction 0.66 -Seconds 3600)
    Assert-Equal 66 $i.Percent
    Assert-Equal 'Discharging' $i.StatusText
    Assert-Equal (-1) $i.FullChargeCapacity
    Assert-Equal (-1.0) $i.PowerDrawWatts '5 of an unknown unit is not milliwatts'
    Assert-Equal 60 $i.TimeMinutes
}

Test-Case 'different units while the mWh pack does all the work: its watts still count' {
    $packs = @((New-Pack -Out 9000 -State discharging), (New-Pack -Remaining 90 -Full 100 -Relative $true))
    $i = Read-Laptop $packs (New-Power -Fraction 0.7)
    Assert-Equal 9.0 $i.PowerDrawWatts
}

Test-Case 'one pack unreadable: Windows answers, and with nothing from Windows it is unknown, not 0%' {
    $packs = @((New-Pack -Remaining 0 -Full 20000), (New-Pack -Remaining 4294967295 -Full $null -Design $null))
    Assert-Equal 55 (Read-Laptop $packs (New-Power -Fraction 0.55)).Percent
    $i = Read-Laptop $packs
    Assert-Equal (-1) $i.Percent
    Assert-True ($i.StatusText -ne 'Critical') 'unknown must not read as Critical'
}

Test-Case 'one design capacity missing: no made-up battery health' {
    $i = Read-Laptop @((New-Pack), (New-Pack -Design $null))
    Assert-Equal (-1) $i.DesignCapacity
    Assert-Equal (-1.0) $i.BatteryWearPercent
}

Test-Case 'a pack holding more than its full charge counts as 100%, not more' {
    $i = Read-Laptop @((New-Pack -Remaining 44000), (New-Pack -Remaining 20000 -Out 5000 -State discharging))
    Assert-Equal 75 $i.Percent
}

# ---- A pack removed or added while running ----

Test-Case 'a pack pulled while running: the numbers follow, and it is not read as a sudden drain' {
    $two = @((New-Pack -Remaining 40000), (New-Pack -Remaining 30000 -Out 10000 -State discharging))
    $first = Read-Laptop $two
    Assert-Equal 87 $first.Percent
    # Two mismatches already on the books: one more bogus rate would take over
    $script:capacityRateMismatchCount = 2
    $one = [pscustomobject]@{
        EstimatedChargeRemaining = 75; BatteryStatus = 1; DesignCapacity = 50000; FullChargeCapacity = 40000
        DischargeRate = 10000; ChargeRate = 0; EstimatedRunTime = 180; TimeToFullCharge = $null
    }
    $i = Read-Laptop @($one) -At $t0.AddSeconds(33) -Continue
    Assert-Equal 75 $i.Percent
    Assert-Equal 40000 $i.FullChargeCapacity
    Assert-Equal 180 $i.TimeMinutes '30 Wh at 10 W'
}

Test-Case 'a pack added while running: percent, capacity and time grow with it' {
    $one = [pscustomobject]@{
        EstimatedChargeRemaining = 50; BatteryStatus = 1; DesignCapacity = 50000; FullChargeCapacity = 40000
        DischargeRate = 10000; ChargeRate = 0; EstimatedRunTime = 120; TimeToFullCharge = $null
    }
    Assert-Equal 120 (Read-Laptop @($one)).TimeMinutes
    $two = @((New-Pack -Remaining 20000 -Out 10000 -State discharging), (New-Pack -Remaining 40000))
    $i = Read-Laptop $two -At $t0.AddSeconds(3) -Continue
    Assert-Equal 75 $i.Percent
    Assert-Equal 360 $i.TimeMinutes
}

# ---- BatteryQuery: the real C#, with WMI replaced by a table ----

$errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput((Get-AssembledWidgetText), [ref]$null, [ref]$errs)
$csharp = $null
foreach ($cmd in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
    if ($cmd.GetCommandName() -ne 'Add-Type') { continue }
    foreach ($el in $cmd.CommandElements) {
        if ($el.PSObject.Properties['Value'] -and $el.Value -match 'class BatteryQuery') { $csharp = $el.Value }
    }
}
$querySrc = [regex]::Match($csharp, '(?s)public static class BatteryQuery \{.*?\r?\n\}').Value
$fakeInstances = 'static System.Collections.ArrayList Instances(string ns, string cls, string props) {
        System.Collections.ArrayList r = new System.Collections.ArrayList();
        if (Tables[cls] == null) return r;
        Reads[cls] = Convert.ToInt32(Reads[cls]) + 1;
        foreach (System.Collections.Hashtable row in (System.Collections.IEnumerable)Tables[cls]) {
            System.Collections.Hashtable o = new System.Collections.Hashtable();
            foreach (string p in props.Split((char)44)) o[p.Trim()] = row[p.Trim()];
            r.Add(o);
        }
        return r;
    }
'
$fakeFirst = 'static System.Collections.Hashtable FirstInstance(string cls, string props) {
        System.Collections.ArrayList all = Instances("", cls, props);
        return all.Count > 0 ? (System.Collections.Hashtable)all[0] : new System.Collections.Hashtable();
    }
'
$standIn = $querySrc.Replace('class BatteryQuery {', 'class BatteryQueryStandIn {
    public static System.Collections.Hashtable Tables = new System.Collections.Hashtable();
    public static System.Collections.Hashtable Reads = new System.Collections.Hashtable();')
$standIn = [regex]::Replace($standIn, '(?s)static System\.Collections\.ArrayList Instances\(.*?\r?\n    \}\r?\n', $fakeInstances)
$standIn = [regex]::Replace($standIn, '(?s)static System\.Collections\.Hashtable FirstInstance\(.*?\r?\n    \}\r?\n', $fakeFirst)
Add-Type -AssemblyName System.Management
Add-Type -ReferencedAssemblies System.Management -TypeDefinition ("using System;`r`n" + $standIn)

# Slots listed in a DIFFERENT order per class: packs must be matched by name
function Set-FakeWmi {
    [OutputType([void])]
    param([hashtable[]]$Slots)
    $t = [BatteryQueryStandIn]::Tables
    $t.Clear()
    [BatteryQueryStandIn]::Reads.Clear()
    $t['Win32_Battery'] = @($Slots | ForEach-Object { @{ EstimatedChargeRemaining = $_.Pct; BatteryStatus = $_.Status; EstimatedRunTime = 71582788 } })
    $t['BatteryStatus'] = @($Slots | ForEach-Object {
            @{ InstanceName = $_.Name; Tag = $_.Tag; RemainingCapacity = $_.Rem; DischargeRate = $_.Out; ChargeRate = 0
                Charging = $false; Discharging = ($_.Out -gt 0); PowerOnline = $false
            } })
    $rev = @($Slots); [array]::Reverse($rev)
    $t['BatteryFullChargedCapacity'] = @($rev | ForEach-Object { @{ InstanceName = $_.Name; FullChargedCapacity = $_.Full } })
    $t['BatteryStaticData'] = @($rev | ForEach-Object { @{ InstanceName = $_.Name; DesignedCapacity = $_.Design; Capabilities = $_.Caps } })
}

$slotA = @{ Name = 'BAT0'; Tag = 1; Pct = 0; Status = 1; Rem = 0; Out = 0; Full = 20000; Design = 23000; Caps = 0 }
$slotB = @{ Name = 'BAT1'; Tag = 2; Pct = 100; Status = 1; Rem = 60000; Out = 10000; Full = 60000; Design = 72000; Caps = 0 }

function ConvertTo-Laptop {
    [OutputType([hashtable])]
    param([hashtable]$Snap)
    Reset-WidgetState
    return (Get-BatteryInfo -Now $t0 -WmiBattery (New-Object PSObject -Property $Snap) -PowerStatus (New-Power))
}

Test-Case 'battery query: both packs are read and matched by name, end to end to the pill' {
    Set-FakeWmi @($slotA, $slotB)
    $snap = [BatteryQueryStandIn]::Read()
    Assert-Equal 2 @($snap['Packs']).Count
    Assert-Equal 60000 $snap['Packs'][1]['FullChargeCapacity']
    Assert-Equal 72000 $snap['Packs'][1]['DesignCapacity']
    $i = ConvertTo-Laptop $snap
    Assert-Equal 75 $i.Percent
    Assert-Equal 'Discharging' $i.StatusText
    Assert-Equal 360 $i.TimeMinutes
}

Test-Case 'battery query: one battery reads exactly as before, with no pack list' {
    Set-FakeWmi @($slotB)
    $snap = [BatteryQueryStandIn]::Read()
    Assert-Equal $null $snap['Packs']
    Assert-Equal 100 $snap['EstimatedChargeRemaining']
    Assert-Equal 60000 $snap['FullChargeCapacity']
    Assert-Equal 10000 $snap['DischargeRate']
}

Test-Case 'battery query: a pulled pack takes its cached capacity with it' {
    Set-FakeWmi @($slotA, $slotB)
    $null = [BatteryQueryStandIn]::Read()
    Set-FakeWmi @($slotA)
    Assert-Equal 20000 ([BatteryQueryStandIn]::Read())['FullChargeCapacity']
    Set-FakeWmi @($slotB)
    $null = [BatteryQueryStandIn]::Read()
    Set-FakeWmi @($slotB, $slotA)
    Assert-Equal 20000 ([BatteryQueryStandIn]::Read())['Packs'][1]['FullChargeCapacity']
}

Test-Case 'battery query: a different pack in the same slot is noticed; an unchanged one is not re-queried' {
    Set-FakeWmi @($slotA, $slotB)
    $null = [BatteryQueryStandIn]::Read()
    $before = [int][BatteryQueryStandIn]::Reads['BatteryStaticData']
    $null = [BatteryQueryStandIn]::Read()
    Assert-Equal $before ([int][BatteryQueryStandIn]::Reads['BatteryStaticData'])
    $swapped = $slotA.Clone(); $swapped.Tag = 9; $swapped.Full = 45000
    Set-FakeWmi @($swapped, $slotB)
    Assert-Equal 45000 ([BatteryQueryStandIn]::Read())['Packs'][0]['FullChargeCapacity']
}

Test-Case 'battery query: relative units are flagged per pack, not for the whole laptop' {
    $rel = $slotA.Clone(); $rel.Caps = 0x40000000
    Set-FakeWmi @($rel, $slotB)
    $snap = [BatteryQueryStandIn]::Read()
    Assert-Equal $true $snap['Packs'][0]['Relative']
    Assert-Equal $false $snap['Packs'][1]['Relative']
}

Test-Case 'battery query: the driver details missing a pack never leaves just the empty one' {
    Set-FakeWmi @($slotA, $slotB)
    [BatteryQueryStandIn]::Tables['BatteryStatus'] = @([BatteryQueryStandIn]::Tables['BatteryStatus'][0])
    $snap = [BatteryQueryStandIn]::Read()
    Assert-Equal 2 @($snap['Packs']).Count
    Assert-Equal (-1) (ConvertTo-Laptop $snap).Percent 'unknown, for Windows to answer - not 0%'
}

# The real Instances(), over a WMI that breaks off part way through its list
$fakeWmi = 'namespace FakeWmi {
    public class EnumerationOptions { public TimeSpan Timeout; }
    public class ManagementBaseObject {
        public System.Collections.Hashtable Row;
        public object this[string name] { get { return Row[name]; } }
    }
    public class ManagementObjectCollection : IDisposable, System.Collections.IEnumerable {
        public System.Collections.IEnumerator GetEnumerator() {
            for (int i = 0; i < ManagementObjectSearcher.Rows.Length; i++) {
                if (i == ManagementObjectSearcher.FailAt) throw new InvalidOperationException("WMI gave up");
                ManagementBaseObject o = new ManagementBaseObject();
                o.Row = ManagementObjectSearcher.Rows[i];
                yield return o;
            }
        }
        public void Dispose() { }
    }
    public class ManagementObjectSearcher : IDisposable {
        public static System.Collections.Hashtable[] Rows;
        public static int FailAt = -1;
        public ManagementObjectSearcher(string scope, string query, EnumerationOptions options) { }
        public ManagementObjectCollection Get() { return new ManagementObjectCollection(); }
        public void Dispose() { }
    }
}'
$broken = $querySrc.Replace('class BatteryQuery {', 'class BatteryQueryOverFakeWmi {').Replace('System.Management.', 'FakeWmi.')
Add-Type -TypeDefinition ("using System;`r`n" + $broken + "`r`n" + $fakeWmi)

Test-Case 'battery query: a list that breaks off after the empty pack is no reading, not one empty battery' {
    [FakeWmi.ManagementObjectSearcher]::Rows = @(@{ EstimatedChargeRemaining = 0; BatteryStatus = 1 }, @{ EstimatedChargeRemaining = 100; BatteryStatus = 1 })
    [FakeWmi.ManagementObjectSearcher]::FailAt = -1
    Assert-Equal 2 @([BatteryQueryOverFakeWmi]::Read()['Packs']).Count 'both packs when nothing breaks'
    [FakeWmi.ManagementObjectSearcher]::FailAt = 1
    Assert-Equal $false ([BatteryQueryOverFakeWmi]::Read())['Found'] 'Windows then answers for the whole laptop'
}

# ---- CheckBattery.ps1, the standalone CLI ----

function Invoke-CliWithTwo {
    [OutputType([string])]
    param([int]$StatusA, [int]$StatusB, [string]$Line, [int]$Flags)
    $cli = Join-Path (Split-Path -Parent $PSScriptRoot) 'CheckBattery.ps1'
    $probe = Join-Path ([System.IO.Path]::GetTempPath()) ('bp-dual-' + [guid]::NewGuid().ToString('N') + '.ps1')
    # The CLI reads PowerStatus off a type; swap that one expression for a stub
    $src = [System.IO.File]::ReadAllText($cli).Replace('[System.Windows.Forms.SystemInformation]::PowerStatus',
        "[pscustomobject]@{ BatteryChargeStatus = $Flags; BatteryLifePercent = 0.75; BatteryLifeRemaining = 7200; PowerLineStatus = '$Line' }")
    $stub = "function Get-CimInstance { foreach (`$b in @(@(0, $StatusA, 5), @(100, $StatusB, 300))) { [pscustomobject]@{ EstimatedChargeRemaining = `$b[0]; BatteryStatus = `$b[1]; EstimatedRunTime = `$b[2]; TimeToFullCharge = 5 } } }"
    [System.IO.File]::WriteAllText($probe, $src.Replace('# --- Query battery data from WMI (primary source) ---', $stub))
    try { return (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $probe 2>&1 | Out-String) }
    finally { Remove-Item $probe -Force -ErrorAction SilentlyContinue }
}

Test-Case 'CheckBattery.ps1: an empty first pack does not make the laptop Critical' {
    $out = Invoke-CliWithTwo -StatusA 1 -StatusB 1 -Line 'Offline' -Flags 0
    Assert-True ($out -match 'Battery Level:\s+75%') "the CLI said:`n$out"
    Assert-True ($out -match 'Status:\s+Discharging') "the CLI said:`n$out"
    Assert-True ($out -match '2 hours') "the CLI said:`n$out"
}

Test-Case 'CheckBattery.ps1: a full first pack is not Fully Charged while the second charges' {
    $out = Invoke-CliWithTwo -StatusA 3 -StatusB 6 -Line 'Online' -Flags 8
    Assert-True ($out -match 'Status:\s+Charging') "the CLI said:`n$out"
}

exit (Complete-Tests)
