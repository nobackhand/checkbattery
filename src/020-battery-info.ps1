# ============================================================
# BATTERY DATA COLLECTION
# ============================================================

function Read-DeviceNumber {
    <#
    .SYNOPSIS
        Validated read of ONE numeric property coming from outside the app
        (WMI / battery firmware). Returns $null - "no reading" - for anything
        that is not a finite number inside [Min, Max].

        Every value on Win32_Battery is whatever the OEM's firmware felt like
        reporting, and PowerShell's casts turn that into a crash or a lie:
        [int]4294967295 (the UInt32 "unknown" pattern) THROWS, [int]$null is a
        silent 0, [int] of a dual-battery array THROWS, and a string property
        sails through `-gt 0` before throwing on the cast. Validate here once
        instead of guessing at each call site.
    #>
    [OutputType([object])]
    param(
        # any-typed: one raw WMI property - number, string, $null, or an array.
        [AllowNull()][object]$Raw,
        [double]$Min = 0,
        [double]$Max = 2147483647
    )
    if ($null -eq $Raw) { return $null }
    # The cast is the shape check too: [double] throws for a collection (the
    # dual-battery array, a REG_MULTI_SZ) and for a non-numeric string alike.
    $value = 0.0
    try { $value = [double]$Raw } catch { return $null }
    if ([double]::IsNaN($value) -or [double]::IsInfinity($value)) { return $null }
    if ($value -lt $Min -or $value -gt $Max) { return $null }
    return $value
}

function Read-PowerMeterMilliwatts {
    <#
    .SYNOPSIS
        Instantaneous whole-system power from the platform meter, in
        milliwatts. -1 when this PC has no meter or it reports nothing.

    .DESCRIPTION
        Machines with an ACPI Energy Meter (EMI) publish it as the "Power
        Meter" performance counter set: \Power Meter(_Total)\Power. It is the
        one source that measures the WHOLE machine, from the wall or the pack,
        so it still answers while plugged in - when the battery rates go quiet.

        Most laptops expose the counter set but report 0 (verified on a ZBook
        Ultra G1A: instances present, CookedValue 0), and desktops have no
        instances at all. 0 and every failure alike mean "no reading".

        The probe for the counter set runs OFF the UI thread (PowerMeterProbe,
        010-init): a process's first perf-category query reads every provider
        on the machine and was measured at 22.7s on a busy desktop - made here,
        on the UI thread at startup, it froze the app with no pill. Until the
        probe answers there is simply no meter reading yet, and the battery
        rates carry the power line as on any meterless machine. A machine
        without a meter is remembered as such and never re-probed.
    #>
    [OutputType([double])]
    param()
    if ($script:powerMeterState -eq 'unavailable') { return -1 }
    try {
        $probe = [PowerMeterProbe]::State()
        if ($probe -eq 0) { return -1 }
        if ($probe -lt 0) {
            $script:powerMeterState = 'unavailable'
            return -1
        }
        $script:powerMeterState = 'ok'
        $mw = [double][PowerMeterProbe]::Read()
        if ([double]::IsNaN($mw) -or $mw -le 0) { return -1 }
        return $mw
    } catch {
        # Perf counters are a registry-backed subsystem that can be corrupt or
        # disabled outright (lodctr /R territory). That must never reach the
        # timer tick - stop asking.
        $script:powerMeterState = 'unavailable'
        try { [PowerMeterProbe]::Close() } catch {}
        return -1
    }
}

function Get-PowerDraw {
    <#
    .SYNOPSIS
        One reading of "how much power is this PC using", from whichever
        source can answer this tick.

    .DESCRIPTION
        Returns @{ Watts; Kind; Source }:
          Watts  - the reading, -1 when nothing reported one
          Kind   - "draw"   : power the machine is consuming
                   "charge" : power flowing INTO the battery while charging.
                              That is not system draw (the wall is covering
                              both), so it is labelled as what it is rather
                              than passed off as consumption.
                   ""       : no reading
          Source - "meter" (platform power meter) or "battery" (pack rate)

        Ladder: the platform meter wins whenever it reports, because it
        measures the whole machine on AC or on battery. Otherwise the pack:
        while draining, DischargeRate IS the system draw - the battery is the
        only supply. Plugged in and not charging (full, or parked at a
        firmware charge cap) there is simply no number: the pack is idle and
        the wall is unmetered. Every caller treats "" as "say nothing".

        The rates are firmware mW that pass Read-DeviceNumber's range check
        yet can still be nonsense; a laptop pack does not move 300 W, so
        anything above that is dropped as a glitch rather than displayed.
    #>
    [OutputType([hashtable])]
    param(
        [double]$MeterMilliwatts = -1,
        [int]$DischargeRate = -1,
        [int]$ChargeRate = -1,
        [bool]$IsCharging = $false,
        [bool]$IsFullyCharged = $false,
        [bool]$NoBattery = $false
    )
    $none = @{ Watts = -1.0; Kind = ""; Source = "" }
    if ($MeterMilliwatts -gt 0 -and $MeterMilliwatts -le 5000000) {
        return @{ Watts = [math]::Round($MeterMilliwatts / 1000.0, 1); Kind = "draw"; Source = "meter" }
    }
    if ($NoBattery -or $IsFullyCharged) { return $none }
    if ($IsCharging) {
        if ($ChargeRate -gt 0 -and $ChargeRate -le 300000) {
            return @{ Watts = [math]::Round($ChargeRate / 1000.0, 1); Kind = "charge"; Source = "battery" }
        }
        return $none
    }
    if ($DischargeRate -gt 0 -and $DischargeRate -le 300000) {
        return @{ Watts = [math]::Round($DischargeRate / 1000.0, 1); Kind = "draw"; Source = "battery" }
    }
    return $none
}

function Join-BatteryPacks {
    <#
    .SYNOPSIS
        Adds the packs of a two-battery laptop (older ThinkPads, Surface Book)
        up into one battery that describes the whole laptop.

    .DESCRIPTION
        Returns @{ Battery; Count; RatesPartial; NetDrain }:
          Battery      - what Get-BatteryInfo reads. With one pack it is that
                         pack's own object, untouched.
          Count        - how many packs there are
          RatesPartial - a pack is charging or draining but did not say how
                         fast. The rate is then a lower bound: enough to know
                         the laptop is draining, not to print watts or a time.
          NetDrain     - the packs together are losing charge, even if one of
                         them is charging

        Capacity and charge are summed only when EVERY pack reports them in
        mWh. A pack that uses relative units, or reports nothing, leaves them
        empty, and Windows' own PowerStatus - which already covers every pack -
        answers instead. Leaving the odd pack out would bring the bug back:
        the one that is left could be the empty one.
    #>
    [OutputType([hashtable])]
    param(
        # any-typed: a WMI instance, an array of them, a BatteryQuery reading, or $null.
        [AllowNull()][object]$Battery = $null
    )
    $packs = @($Battery | Where-Object { $null -ne $_ })
    if ($packs.Count -eq 1 -and $null -ne $packs[0].Packs) { $packs = @($packs[0].Packs) }
    if ($packs.Count -le 1) {
        return @{ Battery = ($packs | Select-Object -First 1); Count = $packs.Count; RatesPartial = $false; NetDrain = $false }
    }

    $held = 0.0; $full = 0.0; $design = 0.0; $rateIn = 0.0; $rateOut = 0.0
    $summable = $true; $designKnown = $true; $ratesPartial = $false
    $anyCharging = $false; $pluggedIn = $false; $allFull = $true
    foreach ($p in $packs) {
        $status = Read-DeviceNumber -Raw $p.BatteryStatus -Min 1 -Max 11
        # The driver's flags when there are any, else Win32_Battery's code
        $charging = if ($null -ne $p.Charging) { $p.Charging -eq $true } else { $status -in @(6, 7, 8, 9) }
        $draining = if ($null -ne $p.Discharging) { $p.Discharging -eq $true } else { $status -in @(1, 4, 5) }
        if ($charging) { $anyCharging = $true }
        if ($p.PowerOnline -eq $true -or $status -in @(2, 3, 6, 7, 8, 9, 11)) { $pluggedIn = $true }
        if ($status -ne 3) { $allFull = $false }

        $packHeld = $null
        if ($p.Relative -eq $true) {
            $summable = $false
            $designKnown = $false
        } else {
            $packFull = Read-DeviceNumber -Raw $p.FullChargeCapacity -Min 1
            $packHeld = Read-DeviceNumber -Raw $p.RemainingCapacity
            if ($null -eq $packHeld -and $null -ne $packFull) {
                $pct = Read-DeviceNumber -Raw $p.EstimatedChargeRemaining -Min 0 -Max 100
                if ($null -ne $pct) { $packHeld = $packFull * $pct / 100 }
            }
            if ($null -eq $packFull -or $null -eq $packHeld) {
                $summable = $false
            } else {
                $full += $packFull
                $held += [math]::Min($packHeld, $packFull)
            }
            $packDesign = Read-DeviceNumber -Raw $p.DesignCapacity -Min 1
            if ($null -eq $packDesign) { $designKnown = $false } else { $design += $packDesign }
        }

        # An empty pack supplies nothing, whatever its flags claim. An explicit
        # 0 is a real "nothing flowing": firmware has its own code for unknown.
        $packIn = if ($p.Relative -eq $true) { $null } else { Read-DeviceNumber -Raw $p.ChargeRate }
        $packOut = if ($p.Relative -eq $true) { $null } else { Read-DeviceNumber -Raw $p.DischargeRate }
        if ($null -ne $packIn) { $rateIn += $packIn } elseif ($charging) { $ratesPartial = $true }
        if ($null -ne $packOut) { $rateOut += $packOut } elseif ($draining -and $packHeld -ne 0) { $ratesPartial = $true }
    }

    # One pack can charge while the other drains; the laptop does the difference
    $netDrain = $rateOut -gt $rateIn
    $isCharging = $anyCharging -and -not $netDrain
    $code = if ($isCharging) { 6 } elseif ($allFull -and -not $netDrain) { 3 } elseif ($pluggedIn) { 2 } else { 1 }
    return @{
        Count        = $packs.Count
        RatesPartial = $ratesPartial
        NetDrain     = $netDrain
        Battery      = [pscustomobject]@{
            # A whole percent, rounded down, as Windows reports one pack:
            # rounding 99.6 up would call a charging laptop fully charged
            EstimatedChargeRemaining = $(if ($summable) { [math]::Floor($held * 100 / $full) } else { $null })
            BatteryStatus            = $code
            FullChargeCapacity       = $(if ($summable) { $full } else { $null })
            DesignCapacity           = $(if ($designKnown) { $design } else { $null })
            # 0.0, not 0: an int there makes Max an int too, and it throws on
            # a sum beyond the int range
            DischargeRate            = [math]::Max(0.0, $rateOut - $rateIn)
            ChargeRate               = [math]::Max(0.0, $rateIn - $rateOut)
            # Per-pack times cannot be added (the packs take turns); without a
            # rate, PowerStatus has the whole laptop's
            EstimatedRunTime         = $null
            TimeToFullCharge         = $null
        }
    }
}

function Get-BatteryInfo {
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $false)][AllowNull()][Nullable[datetime]]$Now = $null,
        # Test seam: when bound, this stands in for the Win32_Battery instance
        # instead of querying WMI, so the adversarial suite can hand the parser
        # firmware values no real machine here would produce.
        # any-typed: a WMI instance, a stub with the same properties, or $null.
        [AllowNull()][object]$WmiBattery = $null,
        # Test seam: same, for the .NET PowerStatus fallback source.
        # any-typed: a PowerStatus instance or a stub with the same properties.
        [AllowNull()][object]$PowerStatus = $null,
        # Test seam: the platform power meter's reading in milliwatts. Unbound
        # = read the real counter, but only when the WMI seam is unbound too,
        # so a test never touches this machine's perf counters. -1 = no meter.
        [double]$MeterMilliwatts = -1
    )
    if ($null -eq $Now) { $Now = Get-Date }
    $info = @{
        Percent            = -1
        PercentExact       = -1.0
        IsCharging         = $false
        IsPluggedIn        = $false
        IsFullyCharged     = $false
        NoBattery          = $false
        StatusText         = "Unknown"
        TimeMinutes        = -1
        TimeString         = "Estimating..."
        TimeLabel          = "Time Remaining:"
        PowerSource        = "Unknown"
        DesignCapacity     = -1
        FullChargeCapacity = -1
        DischargeRate      = -1
        ChargeRate         = -1
        BatteryWearPercent = -1.0
        ETA                = ""
        FullRuntimeMinutes = -1
        ElapsedTime        = ""
        ElapsedSince       = ""
        # System power draw. Watts is -1 when nothing reported one. Kind is
        # "draw" (power the machine is consuming) or "charge" (power flowing
        # INTO the pack while charging - kept distinct, it is not consumption).
        # Source is "meter" (platform power meter) or "battery" (pack rate).
        PowerDrawWatts     = -1.0
        PowerDrawKind      = ""
        PowerDrawSource    = ""
    }

    # WMI primary source
    if (-not $PSBoundParameters.ContainsKey('WmiBattery')) {
        # Off the UI thread (BatteryQuery, 010-init): the latest finished
        # reading, with a fresh one already under way. The very first call
        # waits for the first reading (once), so launch sees complete data -
        # a .NET-only first tick flipped the charging state a tick later.
        # $null after that only when WMI fails or hangs; the .NET PowerStatus
        # source below then answers on its own.
        $wmiBattery = $null
        try {
            $snap = [BatteryQuery]::Poll()
            if ($null -eq $snap) { $snap = [BatteryQuery]::WaitFirst(10000) }
            if ($null -ne $snap -and $snap['Found']) { $wmiBattery = New-Object PSObject -Property $snap }
        } catch {
            $wmiBattery = $null
        }
    }
    # A two-battery laptop has several packs here: from now on they are one
    $joined = Join-BatteryPacks -Battery $wmiBattery
    $wmiBattery = $joined.Battery
    if ($joined.Count -gt 0) {
        # A pack pulled or added moves the capacity at once. That is not a
        # drain, so the capacity-derived rate starts over.
        if ($script:lastPackCount -gt 0 -and $script:lastPackCount -ne $joined.Count) {
            $script:lastCapacityCheck = $null
            $script:capacityRateMismatchCount = 0
        }
        $script:lastPackCount = $joined.Count
    }

    # .NET fallback source
    $dotnetPower = if ($PSBoundParameters.ContainsKey('PowerStatus')) { $PowerStatus }
    else { [System.Windows.Forms.SystemInformation]::PowerStatus }

    # Platform power meter (ACPI EMI, published as the "Power Meter" counters)
    $meterMw = $MeterMilliwatts
    if (-not $PSBoundParameters.ContainsKey('MeterMilliwatts') -and -not $PSBoundParameters.ContainsKey('WmiBattery')) {
        $meterMw = Read-PowerMeterMilliwatts
    }

    # No battery detection
    $dnChargeStatus = if ($dotnetPower) { Read-DeviceNumber -Raw $dotnetPower.BatteryChargeStatus -Min 0 -Max 255 } else { $null }
    if ($null -eq $wmiBattery) {
        if ($null -eq $dotnetPower -or ($null -ne $dnChargeStatus -and ([int]$dnChargeStatus -band 128) -eq 128)) {
            $info.NoBattery = $true
            $info.StatusText = "No Battery"
            $info.TimeString = "N/A"
            $info.PowerSource = "AC Power"
            # A desktop with a platform meter can still say what it is using
            $draw = Get-PowerDraw -MeterMilliwatts $meterMw -NoBattery $true
            $info.PowerDrawWatts = $draw.Watts
            $info.PowerDrawKind = $draw.Kind
            $info.PowerDrawSource = $draw.Source
            return $info
        }
    }

    # Charge percentage. Firmware lies here, so validate rather than trust:
    # a null EstimatedChargeRemaining casts to 0 via [int] - a false "0%" that
    # paints the pill critical-red and fires the 5% alarm - and 255 is the
    # documented "unknown" sentinel. Anything outside 0-100 is treated as no
    # reading so the .NET source can answer instead.
    $wmiPct = $null
    if ($wmiBattery) {
        $wmiPct = Read-DeviceNumber -Raw $wmiBattery.EstimatedChargeRemaining -Min 0 -Max 100
    }
    if ($null -ne $wmiPct) {
        $info.PercentExact = $wmiPct
        $info.Percent = [int]$wmiPct
    } elseif ($dotnetPower) {
        # BatteryLifePercent is 255 when the driver has no reading, so the
        # fraction is range-checked before it becomes a percentage.
        $dnFraction = Read-DeviceNumber -Raw $dotnetPower.BatteryLifePercent -Min 0 -Max 1
        if ($null -ne $dnFraction) {
            $dnPct = [math]::Round($dnFraction * 100, 1)
            $info.PercentExact = $dnPct
            $info.Percent = [int]$dnPct
        }
    }

    # Charging status from WMI
    if ($wmiBattery) {
        # BatteryStatus is a UInt16 code 1-11; anything else (a string, an
        # array, an out-of-range code) means "unknown", not a state.
        $batteryStatus = Read-DeviceNumber -Raw $wmiBattery.BatteryStatus -Min 1 -Max 11
        # 2 is only "on AC" - Microsoft: "the battery is not necessarily
        # charging". A firmware charge cap (ZBook, ThinkPad conservation, Dell
        # Primary AC Use) holds there for hours, and counting it as charging
        # showed "Charging" forever on a pack that was not taking any charge.
        # Whether it is really charging comes from .NET's Charging flag below.
        $info.IsCharging = $batteryStatus -in @(6, 7, 8, 9)
        $info.IsPluggedIn = $batteryStatus -in @(2, 3, 6, 7, 8, 9, 11)
        $info.IsFullyCharged = ($null -ne $batteryStatus -and $batteryStatus -eq 3)
    }

    # .NET cross-validation
    if ($dotnetPower) {
        if ($dotnetPower.PowerLineStatus -eq 'Online') {
            $info.IsPluggedIn = $true
        }
        # 255 is BatteryFlag "Unknown" - every bit set, Charging (8) included -
        # so it said "Charging" for a laptop draining on battery.
        # NetDrain: Windows also says Charging when one pack is, while the
        # other drains faster than that.
        if (-not $joined.NetDrain -and $null -ne $dnChargeStatus -and [int]$dnChargeStatus -ne 255 -and ([int]$dnChargeStatus -band 8) -eq 8) {
            $info.IsCharging = $true
        }
    }

    if ($info.Percent -ge 100 -and $info.IsPluggedIn) {
        $info.IsFullyCharged = $true
        $info.IsCharging = $false
    }

    # --- Extended WMI data (capacity, rates, wear) ---
    if ($wmiBattery) {
        # Every one of these is firmware-supplied: validate the range FIRST, so
        # a UInt32 sentinel or a string never reaches an [int] cast. Min 1
        # because a zero capacity/rate is "no reading", not a measurement.
        $designCap = Read-DeviceNumber -Raw $wmiBattery.DesignCapacity -Min 1
        if ($null -ne $designCap) { $info.DesignCapacity = [int]$designCap }

        $fullCap = Read-DeviceNumber -Raw $wmiBattery.FullChargeCapacity -Min 1
        if ($null -ne $fullCap) { $info.FullChargeCapacity = [int]$fullCap }

        $dischargeRate = Read-DeviceNumber -Raw $wmiBattery.DischargeRate -Min 1
        if ($null -ne $dischargeRate) { $info.DischargeRate = [int]$dischargeRate }

        $chargeRate = Read-DeviceNumber -Raw $wmiBattery.ChargeRate -Min 1
        if ($null -ne $chargeRate) { $info.ChargeRate = [int]$chargeRate }

        # Full runtime from WMI (71582788 is the documented "unknown" sentinel)
        $runTime = Read-DeviceNumber -Raw $wmiBattery.EstimatedRunTime -Min 1
        if ($null -ne $runTime -and $runTime -ne 71582788) { $info.FullRuntimeMinutes = [int]$runTime }
    }

    # Battery wear
    if ($info.DesignCapacity -gt 0 -and $info.FullChargeCapacity -gt 0) {
        $info.BatteryWearPercent = [math]::Round((($info.DesignCapacity - $info.FullChargeCapacity) / $info.DesignCapacity) * 100, 1)
        if ($info.BatteryWearPercent -lt 0) { $info.BatteryWearPercent = 0.0 }
    }

    # System power draw (Get-PowerDraw documents the source ladder). Part of
    # the packs' rate is not the laptop's, so neither watts nor time use it.
    $wholeOut = if ($joined.RatesPartial) { -1 } else { $info.DischargeRate }
    $wholeIn = if ($joined.RatesPartial) { -1 } else { $info.ChargeRate }
    $draw = Get-PowerDraw -MeterMilliwatts $meterMw -DischargeRate $wholeOut -ChargeRate $wholeIn `
        -IsCharging $info.IsCharging -IsFullyCharged $info.IsFullyCharged -NoBattery $false
    $info.PowerDrawWatts = $draw.Watts
    $info.PowerDrawKind = $draw.Kind
    $info.PowerDrawSource = $draw.Source

    # Time remaining — use EMA-smoothed calculation for stability
    $timeMinutes = -1
    if (-not $info.IsFullyCharged) {
        # Determine raw rate based on charging state
        $rawRate = if ($info.IsCharging) { $wholeIn } else { $wholeOut }

        # Try EMA-smoothed calculation first (more stable)
        $timeMinutes = Get-SmoothedTimeRemaining `
            -RawRate $rawRate `
            -FullChargeCapacity $info.FullChargeCapacity `
            -PercentExact $info.PercentExact `
            -IsCharging $info.IsCharging `
            -IsPluggedIn $info.IsPluggedIn `
            -Now $Now

        # Fallback to WMI/dotnet if smoothed calculation unavailable
        if ($timeMinutes -le 0) {
            if (-not $info.IsCharging) {
                # These reads used to cast straight to [int]: EstimatedRunTime
                # is a UInt32, so the 4294967295 "unknown" pattern threw out of
                # Get-BatteryInfo on every timer tick.
                $runFallback = if ($wmiBattery) { Read-DeviceNumber -Raw $wmiBattery.EstimatedRunTime -Min 1 } else { $null }
                $dnRemaining = if ($dotnetPower) { Read-DeviceNumber -Raw $dotnetPower.BatteryLifeRemaining -Min 1 } else { $null }
                if ($null -ne $runFallback -and $runFallback -ne 71582788) {
                    $timeMinutes = [int]$runFallback
                } elseif ($null -ne $dnRemaining) {
                    $timeMinutes = [math]::Round($dnRemaining / 60)
                }
            } elseif ($info.IsCharging) {
                $toFull = if ($wmiBattery) { Read-DeviceNumber -Raw $wmiBattery.TimeToFullCharge -Min 1 } else { $null }
                if ($null -ne $toFull) { $timeMinutes = [int]$toFull }
            }
        }
    }
    # Sanity clamp: a tiny/glitchy rate can compute absurd estimates
    # (56,270 mWh / 100 mW = 562h). Nothing with a battery runs 100h+;
    # treat those as "no estimate yet" rather than displaying garbage.
    if ($timeMinutes -gt 5999) { $timeMinutes = -1 }
    $info.TimeMinutes = $timeMinutes

    # Format time string
    if ($timeMinutes -gt 0) {
        $hours = [math]::Floor($timeMinutes / 60)
        $minutes = $timeMinutes % 60
        if ($hours -gt 0 -and $minutes -gt 0) {
            $hourLabel = if ($hours -ne 1) { "hours" } else { "hour" }
            $minuteLabel = if ($minutes -ne 1) { "minutes" } else { "minute" }
            $info.TimeString = "$hours $hourLabel $minutes $minuteLabel"
        } elseif ($hours -gt 0) {
            $hourLabel = if ($hours -ne 1) { "hours" } else { "hour" }
            $info.TimeString = "$hours $hourLabel"
        } else {
            $minuteLabel = if ($minutes -ne 1) { "minutes" } else { "minute" }
            $info.TimeString = "$minutes $minuteLabel"
        }
    } else {
        $info.TimeString = "Estimating..."
    }

    # ETA - only when it lands within 12h; an "h:mm tt" more than half a day
    # out is ambiguous ("ETA 2:56 PM" on a 27h estimate reads as today)
    if ($timeMinutes -gt 0 -and $timeMinutes -le 720) {
        $eta = $Now.AddMinutes($timeMinutes)
        $info.ETA = $eta.ToString("h:mm tt")
    }

    # Status text.
    # The `-ge 0` guards are load-bearing: Percent is -1 when NO source gave a
    # reading, and "-1 is <= 10" made an unreadable battery report itself as
    # Critical - red hero text and a "Critical" title on data we do not have.
    if ($info.IsFullyCharged) {
        $info.StatusText = "Fully Charged"
    } elseif ($info.IsCharging) {
        $info.StatusText = "Charging"
    } elseif ($info.IsPluggedIn -and $info.DischargeRate -le 0) {
        # Plugged in and HOLDING: neither charging, nor full, nor actually
        # draining. WMI BatteryStatus 11 ("Partially Charged") is where a
        # firmware charge cap parks for hours - ThinkPad conservation mode,
        # Dell Primary AC Use, ASUS 60% mode. Falling through to the percent
        # bands labelled that battery "Low" or "Critical" and titled the popup
        # "Discharging", directly above a PowerSource line reading "AC Power
        # (plugged in)".
        #
        # The DischargeRate test is load-bearing, not belt-and-braces:
        # IsPluggedIn comes from PowerLineStatus alone, so an underpowered
        # charger or dock under load reads as "plugged in" while the battery
        # genuinely drains. That battery IS discharging and must keep its
        # ordinary Low/Critical treatment - calling it "Plugged In" would mute
        # the warning on the one machine that needs it.
        $info.StatusText = "Plugged In"
    } elseif ($info.Percent -ge 0 -and $info.Percent -le 10) {
        $info.StatusText = "Critical"
    } elseif ($info.Percent -ge 0 -and $info.Percent -le 20) {
        $info.StatusText = "Low"
    } else {
        $info.StatusText = "Discharging"
    }

    # Labels
    $info.PowerSource = if ($info.IsPluggedIn) { "AC Power (plugged in)" } else { "Battery (unplugged)" }
    $info.TimeLabel = if ($info.IsCharging) { "Time to Full:" }
    elseif ($info.IsFullyCharged) { "Time Remaining:" }
    else { "Time Remaining:" }

    if ($info.IsFullyCharged) {
        $info.TimeString = "N/A (plugged in)"
    } elseif ($info.StatusText -eq "Plugged In") {
        # Holding at a charge limit: nothing is filling or draining, so there
        # is no time to report - not a pending one, and not the runtime some
        # firmware (or the 60s held rate) still offers on AC.
        $info.TimeMinutes = -1
        $info.TimeString = "N/A (plugged in)"
        $info.ETA = ""
    }

    # Elapsed time tracking
    if ($script:lastStateChange.State -eq "") {
        # First run — initialize
        $script:lastStateChange.Time = $Now
        $script:lastStateChange.Percent = $info.PercentExact
        $script:lastStateChange.State = $info.StatusText
    } elseif ($script:lastStateChange.State -ne $info.StatusText) {
        # State changed — reset
        $script:lastStateChange.Time = $Now
        $script:lastStateChange.Percent = $info.PercentExact
        $script:lastStateChange.State = $info.StatusText
    }

    # A backward wall-clock jump (DST, an NTP correction, the machine waking
    # with a stale RTC) makes this span negative, and [math]::Floor(-0.4) = -1
    # with .Minutes = -24 rendered as the nonsense "-1:-24". Resync the anchor
    # to now and report 0:00 - the same self-heal Get-CapacityDerivedRate does.
    if ($Now -lt $script:lastStateChange.Time) {
        $script:lastStateChange.Time = $Now
        $script:lastStateChange.Percent = $info.PercentExact
    }
    $elapsed = $Now - $script:lastStateChange.Time
    $elapsedHours = [math]::Floor($elapsed.TotalHours)
    $elapsedMins = $elapsed.Minutes
    $info.ElapsedTime = "{0}:{1:D2}" -f $elapsedHours, $elapsedMins
    $info.ElapsedSince = "$($script:lastStateChange.Percent)%"

    return $info
}

