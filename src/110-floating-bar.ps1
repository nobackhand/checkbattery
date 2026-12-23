# ============================================================
# FLOATING BAR — FORM
# ============================================================

# Moment-animation durations in milliseconds. ONE home for these numbers: the
# pill's Paint handler computes each effect's progress from them, and
# Clear-ExpiredMoments retires a finished moment from them.
$script:momentDurations = @{ Shimmer = 700; BoltPop = 1200; Ripple = 350 }

function Clear-ExpiredMoments {
    [OutputType([void])]
    param([datetime]$Now = (Get-Date))
    # Retire moment animations whose time is up.
    #
    # These flags used to be cleared ONLY by the Paint handler, which made
    # them dependent on the pill being painted at all. A hidden pill never
    # receives WM_PAINT - so plugging in or reaching 100% while the pill was
    # hidden ("Hide Pill", "Hide Bar", or fullscreen auto-hide) raised a flag
    # nothing could clear, and Update-PulseTimerState kept the 33ms timer
    # running forever on an invisible window. In a widget whose whole purpose
    # is saving battery, that is the worst kind of bug: invisible and endless.
    $d = $script:momentDurations
    if ($null -ne $script:shimmerStart -and
        ($Now - $script:shimmerStart).TotalMilliseconds -ge $d.Shimmer) {
        $script:shimmerStart = $null
    }
    if ($null -ne $script:boltPopStart -and
        ($Now - $script:boltPopStart).TotalMilliseconds -ge $d.BoltPop) {
        $script:boltPopStart = $null
    }
    if ($null -ne $script:rippleState -and
        ($Now - $script:rippleState.Start).TotalMilliseconds -ge $d.Ripple) {
        $script:rippleState = $null
    }
}

$script:cachedDpiScale = $null

function Get-DpiScale {
    [OutputType([double])]
    param()
    # System DPI scale (1.0 at 100%, 2.0 at 200%). The process is
    # SetProcessDPIAware - system-DPI-aware - so this is fixed for its
    # lifetime and safe to cache.
    if ($null -eq $script:cachedDpiScale) {
        $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
        $script:cachedDpiScale = $g.DpiX / 96.0
        $g.Dispose()
    }
    return $script:cachedDpiScale
}

function Get-PillDimensions {
    [OutputType([hashtable])]
    param([double]$DpiScale = 0)
    # Returns @{ Width, Height, FontSize } based on PillSize and DisplayMode.
    #
    # Width/Height are PIXELS and must scale with the display, but the fonts
    # are POINTS and are scaled by GDI+ already. The box used to be fixed
    # pixels while its text grew with the DPI, so the text outgrew the pill:
    # at 200%, "12h 45m" needs 116px of a 108px pill and rendered as
    # "12h 45" - the widget silently dropping a character off the one number
    # it exists to show. (Measured with the app's own font and format.)
    if ($DpiScale -le 0) { $DpiScale = Get-DpiScale }
    $mode = $script:config.DisplayMode
    $size = $script:config.PillSize
    $dims = switch ($size) {
        "compact" { @{ Width = 80; Height = 28; FontSize = 9.0; FontSize2 = 0 } }
        "expanded" { @{ Width = 140; Height = 42; FontSize = 10.2; FontSize2 = 7.5 } }
        default {
            # normal — grows if DisplayMode is "both"
            if ($mode -eq "both") {
                @{ Width = 108; Height = 42; FontSize = 10.0; FontSize2 = 7.5 }
            } else {
                @{ Width = 108; Height = 34; FontSize = 10.2; FontSize2 = 0 }
            }
        }
    }
    $dims.Width = [int][math]::Round($dims.Width * $DpiScale)
    $dims.Height = [int][math]::Round($dims.Height * $DpiScale)
    return $dims
}

function Update-PillSize {
    [OutputType([void])]
    param()
    # Rebuild pill dimensions and region without recreating the form
    if ($null -eq $script:floatingBar -or $script:floatingBar.IsDisposed) { return }
    $dims = Get-PillDimensions
    $sz = New-Object System.Drawing.Size($dims.Width, $dims.Height)
    $script:floatingBar.MinimumSize = New-Object System.Drawing.Size(0, 0)
    $script:floatingBar.MaximumSize = New-Object System.Drawing.Size(0, 0)
    $script:floatingBar.Size = $sz
    $script:floatingBar.MinimumSize = $sz
    $script:floatingBar.MaximumSize = $sz
    # A bigger pill under an unchanged position can hang off the screen edge
    Set-PillWithinScreen
    # Rebuild region — use pill radius capped at half height for fully rounded ends
    # True capsule: radius = half the height (minus the path helper's -1 inset).
    # The app is named after this shape - it should draw it.
    $script:pillRadius = [int](($dims.Height - 2) / 2)
    $rd = $script:pillRadius * 2
    $rPath = New-RoundedRectPath -Right ($dims.Width - $rd - 1) -Bottom ($dims.Height - $rd - 1) -Diameter $rd
    $script:floatingBar.Region = New-Object System.Drawing.Region($rPath)
    $rPath.Dispose()
    # Update font
    if ($null -ne $script:pillFont) { $script:pillFont.Dispose() }
    $script:pillFont = New-Object System.Drawing.Font("Segoe UI Semibold", $dims.FontSize, [System.Drawing.FontStyle]::Bold)
    if ($dims.FontSize2 -gt 0) {
        if ($null -ne $script:pillFont2) { $script:pillFont2.Dispose() }
        $script:pillFont2 = New-Object System.Drawing.Font("Segoe UI", $dims.FontSize2, [System.Drawing.FontStyle]::Regular)
    } else {
        # No room for a second line at this size (e.g. compact) - clear the font so the
        # paint handler deterministically takes the single-line branch instead of
        # depending on which size the user visited previously
        if ($null -ne $script:pillFont2) { $script:pillFont2.Dispose() }
        $script:pillFont2 = $null
    }
    $script:floatingBar.Invalidate()
}

function Invoke-CycleDisplayMode {
    [OutputType([void])]
    param()
    # Left-click on the pill cycles what it shows: time -> percent -> both -> power -> time
    $order = @("time", "percent", "both", "power")
    $idx = [array]::IndexOf($order, [string]$script:config.DisplayMode)
    if ($idx -lt 0) { $idx = 0 }
    $newIdx = ($idx + 1) % $order.Count
    $script:config.DisplayMode = $order[$newIdx]
    Update-PillSize
    if ($null -ne $script:lastBatteryInfo) {
        Update-FloatingBar -BatteryInfo $script:lastBatteryInfo
    }
    # Keep an open Settings panel's Display combo in sync so touching it later
    # can't write a stale mode back over this one
    if ($null -ne $script:settingsDisplayCombo -and -not $script:settingsDisplayCombo.IsDisposed) {
        if ($script:settingsDisplayCombo.SelectedIndex -ne $newIdx) {
            $script:settingsDisplayCombo.SelectedIndex = $newIdx
        }
    }
    Save-Config
}

function Test-PositionOnScreen {
    [OutputType([bool])]
    param([int]$X, [int]$Y, [int]$Width, [int]$Height)
    # Check if the center of the pill falls within any connected screen's working area
    $centerX = $X + [int]($Width / 2)
    $centerY = $Y + [int]($Height / 2)
    foreach ($scr in [System.Windows.Forms.Screen]::AllScreens) {
        if ($scr.WorkingArea.Contains($centerX, $centerY)) { return $true }
    }
    return $false
}

function Get-SnappedLocation {
    [OutputType([hashtable])]
    param([int]$X, [int]$Y, [int]$Width, [int]$Height, [int]$Threshold)
    # Edge magnetism: a position within $Threshold of a screen edge snaps to
    # 8px off that edge. Returns the (possibly unchanged) resting point.
    $margin = 8
    $wa = [System.Windows.Forms.Screen]::FromPoint((New-Object System.Drawing.Point(($X + [int]($Width / 2)), ($Y + [int]($Height / 2))))).WorkingArea
    if ([math]::Abs($X - $wa.Left) -lt $Threshold) { $X = $wa.Left + $margin }
    if ([math]::Abs(($X + $Width) - $wa.Right) -lt $Threshold) { $X = $wa.Right - $Width - $margin }
    if ([math]::Abs($Y - $wa.Top) -lt $Threshold) { $Y = $wa.Top + $margin }
    if ([math]::Abs(($Y + $Height) - $wa.Bottom) -lt $Threshold) { $Y = $wa.Bottom - $Height - $margin }
    return @{ X = $X; Y = $Y }
}

function Get-ClampedPosition {
    [OutputType([hashtable])]
    param(
        [int]$X, [int]$Y, [int]$Width, [int]$Height,
        [int]$AreaLeft, [int]$AreaTop, [int]$AreaRight, [int]$AreaBottom
    )
    # Pull a position back inside a working area so the whole pill is visible.
    #
    # Needed because the pill's SIZE can change under a saved position: the
    # pill is DPI-scaled now, so a position saved by an earlier build for a
    # 108px-wide pill describes a 216px one at 200% - anchored near the right
    # edge, the extra width hangs off the screen. Test-PositionOnScreen only
    # checks the pill's CENTRE, so it considers such a position perfectly
    # valid and nothing corrects it. Changing pill SIZE in Settings has the
    # same effect, which is why Update-PillSize clamps too.
    if ($Width -le ($AreaRight - $AreaLeft)) {
        if (($X + $Width) -gt $AreaRight) { $X = $AreaRight - $Width }
        if ($X -lt $AreaLeft) { $X = $AreaLeft }
    }
    if ($Height -le ($AreaBottom - $AreaTop)) {
        if (($Y + $Height) -gt $AreaBottom) { $Y = $AreaBottom - $Height }
        if ($Y -lt $AreaTop) { $Y = $AreaTop }
    }
    return @{ X = $X; Y = $Y }
}

function Set-PillWithinScreen {
    [OutputType([void])]
    param()
    # Apply Get-ClampedPosition to the live pill, on its own screen.
    if ($null -eq $script:floatingBar -or $script:floatingBar.IsDisposed) { return }
    $wa = [System.Windows.Forms.Screen]::FromPoint($script:floatingBar.Location).WorkingArea
    $c = Get-ClampedPosition -X $script:floatingBar.Left -Y $script:floatingBar.Top `
        -Width $script:floatingBar.Width -Height $script:floatingBar.Height `
        -AreaLeft $wa.Left -AreaTop $wa.Top -AreaRight $wa.Right -AreaBottom $wa.Bottom
    if ($c.X -ne $script:floatingBar.Left -or $c.Y -ne $script:floatingBar.Top) {
        $script:floatingBar.Location = New-Object System.Drawing.Point($c.X, $c.Y)
        $script:config.X = $c.X
        $script:config.Y = $c.Y
    }
}

function Get-DisplayChangeAction {
    [OutputType([string])]
    param(
        [bool]$SavedPositionValid,
        [bool]$CurrentPositionValid,
        [bool]$AtSavedPosition
    )
    # What to do with the pill when the display layout changes. Returns
    # 'restore' (move back to the user's saved spot), 'park' (move somewhere
    # visible) or 'none'.
    #
    # The rule that matters is what this function does NOT say: park. The old
    # handler relocated the pill to the primary screen's corner and WROTE THAT
    # TO CONFIG immediately, so one transient layout blip - undocking, Win+P,
    # a monitor sleeping, a game changing resolution, an RDP session
    # attaching - permanently destroyed the position the user had chosen.
    # Re-docking did not bring it back, because the saved spot was gone. The
    # saved position is the user's INTENT; the runtime position may deviate
    # from it while a monitor is missing, and must be restored when it
    # returns.
    if ($SavedPositionValid) {
        if ($AtSavedPosition) { return 'none' }
        return 'restore'
    }
    if ($CurrentPositionValid) { return 'none' }
    return 'park'
}

function Complete-PillRest {
    [OutputType([void])]
    param()
    # Shared landing logic for glide/drag endings: snap to a near edge (eased),
    # persist the final resting spot.
    if ($null -eq $script:floatingBar -or $script:floatingBar.IsDisposed) { return }
    $snap = Get-SnappedLocation -X $script:floatingBar.Left -Y $script:floatingBar.Top `
        -Width $script:floatingBar.Width -Height $script:floatingBar.Height -Threshold 28
    $script:config.X = $snap.X
    $script:config.Y = $snap.Y
    $script:pendingLandingSave = $false   # landed and persisted
    Save-Config
    if ($snap.X -ne $script:floatingBar.Left -or $snap.Y -ne $script:floatingBar.Top) {
        Start-PillSettle -TargetX $snap.X -TargetY $snap.Y
    }
}

function Start-PillGlide {
    [OutputType([void])]
    param([double]$Vx, [double]$Vy)
    # Momentum: released with speed, the pill keeps moving and decelerates
    # with friction (x0.90 per 16ms), stopping dead at screen edges. Velocity
    # is px/ms, capped so a wild fling can't rocket across the desktop.
    if ($null -eq $script:floatingBar -or $script:floatingBar.IsDisposed) { return }
    $maxV = 3.0
    $speed = [math]::Sqrt($Vx * $Vx + $Vy * $Vy)
    if ($speed -gt $maxV) { $Vx = $Vx * $maxV / $speed; $Vy = $Vy * $maxV / $speed }
    if ($null -ne $script:glideTimer) { $script:glideTimer.Stop(); $script:glideTimer.Dispose(); $script:glideTimer = $null }
    $script:pendingLandingSave = $true
    $script:glideState = @{
        Vx    = $Vx
        Vy    = $Vy
        Px    = [double]$script:floatingBar.Left
        Py    = [double]$script:floatingBar.Top
        LastT = (Get-Date).Ticks
    }
    $script:glideTimer = New-Object System.Windows.Forms.Timer
    $script:glideTimer.Interval = 16
    $script:glideTimer.Add_Tick({
            # Plain scriptblock + $script: state (see GetNewClosure gotcha)
            if ($null -eq $script:floatingBar -or $script:floatingBar.IsDisposed -or $script:isDragging) {
                $script:glideTimer.Stop(); $script:glideTimer.Dispose(); $script:glideTimer = $null
                return
            }
            $gs = $script:glideState
            $now = (Get-Date).Ticks
            $dt = [math]::Min(40.0, ($now - $gs.LastT) / 10000.0)   # ms, capped across hitches
            $gs.LastT = $now
            $gs.Px += $gs.Vx * $dt
            $gs.Py += $gs.Vy * $dt
            # Friction scaled to real elapsed time
            $decay = [math]::Pow(0.90, $dt / 16.0)
            $gs.Vx *= $decay; $gs.Vy *= $decay
            # Hard stop at the working-area edges of whatever screen we're on
            $bw = $script:floatingBar.Width; $bh = $script:floatingBar.Height
            $wa = [System.Windows.Forms.Screen]::FromPoint((New-Object System.Drawing.Point(([int]$gs.Px + [int]($bw / 2)), ([int]$gs.Py + [int]($bh / 2))))).WorkingArea
            if ($gs.Px -lt $wa.Left) { $gs.Px = $wa.Left; $gs.Vx = 0 }
            if ($gs.Px -gt ($wa.Right - $bw)) { $gs.Px = $wa.Right - $bw; $gs.Vx = 0 }
            if ($gs.Py -lt $wa.Top) { $gs.Py = $wa.Top; $gs.Vy = 0 }
            if ($gs.Py -gt ($wa.Bottom - $bh)) { $gs.Py = $wa.Bottom - $bh; $gs.Vy = 0 }
            $script:floatingBar.Location = New-Object System.Drawing.Point([int]$gs.Px, [int]$gs.Py)
            if (([math]::Sqrt($gs.Vx * $gs.Vx + $gs.Vy * $gs.Vy)) -lt 0.05) {
                $script:glideTimer.Stop(); $script:glideTimer.Dispose(); $script:glideTimer = $null
                Complete-PillRest
            }
        })
    $script:glideTimer.Start()
}

function Start-PillSettle {
    [OutputType([void])]
    param([int]$TargetX, [int]$TargetY)
    # Short eased glide (160ms) from the pill's current spot to a snapped
    # resting position after a drag release. Cosmetic only - the caller has
    # already written the target to config. Instant when animations are off.
    if ($null -eq $script:floatingBar -or $script:floatingBar.IsDisposed) { return }
    if (-not $script:animOK) {
        $script:floatingBar.Location = New-Object System.Drawing.Point($TargetX, $TargetY)
        return
    }
    if ($null -ne $script:settleTimer) { $script:settleTimer.Stop(); $script:settleTimer.Dispose(); $script:settleTimer = $null }
    $script:pendingLandingSave = $true
    $script:settleState = @{
        Start = Get-Date
        FromX = $script:floatingBar.Left
        FromY = $script:floatingBar.Top
        ToX   = $TargetX
        ToY   = $TargetY
    }
    $script:settleTimer = New-Object System.Windows.Forms.Timer
    $script:settleTimer.Interval = 16
    $script:settleTimer.Add_Tick({
            # Plain scriptblock + $script: state on purpose (GetNewClosure would
            # resolve $script: against the closure module - see CLAUDE.md)
            if ($null -eq $script:floatingBar -or $script:floatingBar.IsDisposed -or $script:isDragging) {
                $script:settleTimer.Stop(); $script:settleTimer.Dispose(); $script:settleTimer = $null
                return
            }
            $st = $script:settleState
            $t = [math]::Min(1.0, ((Get-Date) - $st.Start).TotalMilliseconds / 180.0)
            # Ease-out-back: a whisper of overshoot past the target and a
            # spring back - the liquid landing, not a mechanical stop
            $c1 = 1.2; $c3 = $c1 + 1.0
            $eased = 1.0 + $c3 * [math]::Pow($t - 1.0, 3) + $c1 * [math]::Pow($t - 1.0, 2)
            $nx = [int]($st.FromX + ($st.ToX - $st.FromX) * $eased)
            $ny = [int]($st.FromY + ($st.ToY - $st.FromY) * $eased)
            $script:floatingBar.Location = New-Object System.Drawing.Point($nx, $ny)
            if ($t -ge 1.0) {
                $script:floatingBar.Location = New-Object System.Drawing.Point($st.ToX, $st.ToY)
                $script:settleTimer.Stop(); $script:settleTimer.Dispose(); $script:settleTimer = $null
            }
        })
    $script:settleTimer.Start()
}

function New-FloatingBar {
    [OutputType([System.Windows.Forms.Form])]
    param()
    # Paint state — updated by Update-FloatingBar, read by Paint handler
    $script:barAccentColor = [System.Drawing.Color]::FromArgb(45, 212, 100)
    $script:barDisplayText = "..."
    $script:barDisplayPercent = 50
    $script:barIsCharging = $false

    # Pulse animation state for charging effect
    $script:pulseAlpha = 105
    $script:wasChargingLastUpdate = $false

    # One gate for every animation this file starts. This is an APP setting
    # (config.Animations, default on) - it deliberately does NOT follow the
    # Windows "animate controls" toggle, which users switch off for OS-chrome
    # snappiness (gaming rigs especially) without meaning "still-life my
    # battery widget". Discovered the hard way: that flag was off on the
    # primary dev machine and every animation in five releases was invisible.
    $script:animOK = [bool]$script:config.Animations

    # Smooth value transitions: the painted fill level eases toward the real
    # percent (pulse timer), and the pill text fades back in when it changes
    $script:displayedFillPct = 50.0
    $script:textFadeAlpha = 255
    $script:prevDisplayText = ""

    # Moment animations: full-charge shimmer sweep, plug-in bolt pop,
    # click ripple
    $script:shimmerStart = $null
    $script:boltPopStart = $null
    $script:rippleState = $null
    $script:wasFullyCharged = $false
    $script:fullChargeShown = $false
    $script:plugCardPending = $null

    # Theme crossfade + fast accent fade (driven by the pulse timer)
    $script:themeFade = $null
    $script:colorFadeActive = $false

    # Eased edge-settle + momentum glide after a drag release
    $script:settleState = $null
    $script:glideState = $null
    # True while a glide/settle is in flight: the pill is moving under its own
    # momentum, so wherever it stops IS the user's new chosen position and has
    # to be persisted even when a click cuts the motion short. This is what
    # distinguishes that from the pill being PARKED by a display change, where
    # config deliberately still holds the user's real position on the monitor
    # that went away.
    $script:pendingLandingSave = $false
    $script:dragSamples = New-Object System.Collections.ArrayList

    # Smooth color transition state
    $script:currentDisplayColor = [System.Drawing.Color]::FromArgb(45, 212, 100)
    $script:targetAccentColor = [System.Drawing.Color]::FromArgb(45, 212, 100)

    # Plug/unplug flash state
    $script:flashAlpha = 0
    $script:lastPluggedState = $null
    $script:powerWatch = $null   # cable and drain history, see Get-PowerWatch

    # Low battery warning state
    $script:lowBatPulseActive = $false
    $script:lowBatBorderAlpha = 0
    $script:lowBatBorderDir = 1
    $script:lowBatOpacityPulse = $false
    # Which power run (Get-PowerWatch) each card last fired in; -1 = ready to fire
    $script:lowBatCardRun10 = -1
    $script:lowBatCardRun5 = -1

    # Cached GDI objects for paint handler (avoid per-frame allocation)
    Initialize-PillBrushes
    $dims = Get-PillDimensions
    $script:pillFont = New-Object System.Drawing.Font("Segoe UI Semibold", $dims.FontSize, [System.Drawing.FontStyle]::Bold)
    $script:pillFont2 = $null
    if ($dims.FontSize2 -gt 0) {
        $script:pillFont2 = New-Object System.Drawing.Font("Segoe UI", $dims.FontSize2, [System.Drawing.FontStyle]::Regular)
    }
    $script:pillStringFormat = New-Object System.Drawing.StringFormat
    $script:pillStringFormat.Alignment = [System.Drawing.StringAlignment]::Center
    $script:pillStringFormat.LineAlignment = [System.Drawing.StringAlignment]::Center

    # Secondary display text for "both" mode
    $script:barDisplayText2 = ""

    # Hover popup state
    $script:hoverPopup = $null
    $script:hoverPopupVisible = $false
    $script:estimatingLabel = $null

    $form = New-Object System.Windows.Forms.Form
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $pillSz = New-Object System.Drawing.Size($dims.Width, $dims.Height)
    $form.Size = $pillSz
    $form.MinimumSize = $pillSz
    $form.MaximumSize = $pillSz
    $form.TopMost = $true
    $form.ShowInTaskbar = $false
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.Opacity = $script:config.Opacity

    # Region-based clipping for rounded corners (no TransparencyKey = no purple fringe)
    $form.BackColor = $script:theme.PillBg  # themed: hardcoded dark left a fringe ring around the pill in Light theme
    # $script:pillRadius is what the Paint handler measures its own path from.
    # It used to be set ONLY by Update-PillSize, which nothing calls at startup:
    # every fresh launch painted the fill/border as a radius-8 rounded rect
    # inside a radius-16 capsule Region, so the pill's ends looked clipped flat
    # until the user happened to change pill size or display mode.
    $script:pillRadius = [int](($dims.Height - 2) / 2)
    $rd = $script:pillRadius * 2   # capsule: corner diameter spans the pill height
    $regionPath = New-RoundedRectPath -Right ($dims.Width - $rd - 1) -Bottom ($dims.Height - $rd - 1) -Diameter $rd
    $form.Region = New-Object System.Drawing.Region($regionPath)
    $regionPath.Dispose()

    # Enable double-buffering to reduce flicker
    Enable-DoubleBuffering -Form $form

    # Custom paint — the entire pill is the battery: fill level + text
    $form.Add_Paint({
            param($sender, $e)
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
            $w = $sender.Width
            $h = $sender.Height
            $radius = if ($null -ne $script:pillRadius) { $script:pillRadius } else { 8 }

            # --- Rounded rectangle path (full pill), 1px inset from region ---
            $d = ($radius - 1) * 2
            $path = New-RoundedRectPath -Right ($w - $d - 1) -Bottom ($h - $d - 1) -Diameter $d

            # --- Background (entire pill, theme-aware — cached brush) ---
            # Hover: slightly lifted surface so the pill reads as touchable
            if ($script:pillHovered -and $null -ne $script:pillBgHoverBrush) {
                $g.FillPath($script:pillBgHoverBrush, $path)
            } else {
                $g.FillPath($script:pillBgBrush, $path)
            }

            # --- Battery charge fill (left-to-right, clipped to pill shape) ---
            # Painted from the EASED level, not the raw one - the pulse timer
            # glides displayedFillPct toward barDisplayPercent so level changes
            # slide instead of snapping
            $pct = [math]::Max(0, [math]::Min(100, $script:displayedFillPct))
            $fillWidth = [math]::Max(0, [math]::Round(($pct / 100) * $w))
            if ($fillWidth -gt 0) {
                # Clip to the rounded pill shape
                $fillState = $g.Save()
                $g.SetClip($path)

                # Semi-transparent accent gradient fill (left brighter, right slightly darker)
                # Use pulse alpha when charging for animated glow effect
                $ac = $script:barAccentColor
                $baseAlpha = if ($script:barIsCharging) { $script:pulseAlpha } else { 100 }
                $fillLeft = [System.Drawing.Color]::FromArgb([math]::Min(255, $baseAlpha + 20), $ac.R, $ac.G, $ac.B)
                $fillRight = [System.Drawing.Color]::FromArgb([math]::Max(60, $baseAlpha - 20), $ac.R, $ac.G, $ac.B)
                $fillRect = New-Object System.Drawing.Rectangle(0, 0, [math]::Max(1, $fillWidth), $h)
                # Brush rect gets 4px of headroom past the fill: a gradient
                # brush TILES outside its rectangle, and the meniscus wave
                # crests ~2px beyond fillWidth - without the headroom the crest
                # painted in the wrapped (brightest) color as a glitchy sliver
                $brushRect = New-Object System.Drawing.Rectangle(0, 0, ([math]::Max(1, $fillWidth) + 4), $h)
                $fillBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                    $brushRect, $fillLeft, $fillRight,
                    [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal)
                if ($script:barIsCharging -and $script:animOK -and $fillWidth -gt 5 -and $fillWidth -lt ($w - 5)) {
                    # Liquid meniscus: while charging, the fill's edge is a
                    # gently undulating surface instead of a hard vertical line
                    # (repainted by the pulse timer that's already running)
                    $mAmp = 2.2
                    $mT = (Get-Date).Ticks / 10000000.0
                    $mPath = New-Object System.Drawing.Drawing2D.GraphicsPath
                    $mPts = New-Object System.Collections.Generic.List[System.Drawing.PointF]
                    $mPts.Add((New-Object System.Drawing.PointF(0, 0)))
                    for ($my = 0; $my -le $h; $my += 4) {
                        $mx = $fillWidth + $mAmp * [math]::Sin(($my / [double]$h) * 6.283 + $mT * 2.1)
                        $mPts.Add((New-Object System.Drawing.PointF($mx, $my)))
                    }
                    $mPts.Add((New-Object System.Drawing.PointF(0, $h)))
                    $mPath.AddLines($mPts.ToArray())
                    $mPath.CloseFigure()
                    $g.FillPath($fillBrush, $mPath)
                    $mPath.Dispose()
                } else {
                    $g.FillRectangle($fillBrush, $fillRect)
                }
                $fillBrush.Dispose()

                $g.Restore($fillState)
            }

            # --- Glass effect: full-height convex sheen (top ~45% of the pill) ---
            # The old 6px sliver read as a scratch; a tall soft falloff is what
            # makes the surface read as curved glass
            $glassState = $g.Save()
            $g.SetClip($path)
            $sheenH = [math]::Max(6, [int]($h * 0.45))
            $topBandRect = New-Object System.Drawing.Rectangle(0, 0, $w, $sheenH)
            $topBandBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                $topBandRect,
                [System.Drawing.Color]::FromArgb(32, 255, 255, 255),
                [System.Drawing.Color]::FromArgb(0, 255, 255, 255),
                [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
            $g.FillRectangle($topBandBrush, $topBandRect)
            $topBandBrush.Dispose()

            # --- Glass effect: bottom shade (lower ~30%) grounds the shape ---
            $shadeH = [math]::Max(4, [int]($h * 0.30))
            $botBandRect = New-Object System.Drawing.Rectangle(0, ($h - $shadeH), $w, $shadeH)
            $botBandBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                $botBandRect,
                [System.Drawing.Color]::FromArgb(0, 0, 0, 0),
                [System.Drawing.Color]::FromArgb(34, 0, 0, 0),
                [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
            $g.FillRectangle($botBandBrush, $botBandRect)
            $botBandBrush.Dispose()

            # --- Glass effect: charge boundary glow ---
            if ($fillWidth -gt 2 -and $fillWidth -lt $w) {
                $glowX = $fillWidth - 2
                $glowRect = New-Object System.Drawing.Rectangle($glowX, 0, 5, $h)
                $ac2 = $script:barAccentColor
                $glowBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                    $glowRect,
                    [System.Drawing.Color]::FromArgb(60, $ac2.R, $ac2.G, $ac2.B),
                    [System.Drawing.Color]::FromArgb(0, $ac2.R, $ac2.G, $ac2.B),
                    [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal)
                $g.FillRectangle($glowBrush, $glowRect)
                $glowBrush.Dispose()
            }

            # --- Inner rim: a 1px dark line just inside the border adds depth.
            # Pen width 2 stroked on the path while clipped INSIDE it leaves
            # exactly the inner half - no second inset path needed.
            $rimAlpha = if ($script:theme.PillBg.R -gt 128) { 22 } else { 55 }
            $rimPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb($rimAlpha, 0, 0, 0), 2)
            $g.DrawPath($rimPen, $path)
            $rimPen.Dispose()
            $g.Restore($glassState)

            # --- Text rendering (supports single-line and dual-line modes) ---
            # Press feedback: text sinks 1px while the button is held (not dragging)
            $pressY = if ($script:leftPressed -and -not $script:isDragging) { 1 } else { 0 }
            # Text crossfade: when the value changes, the new text fades in
            # (pulse timer ramps textFadeAlpha back to 255)
            $txA = [int][math]::Max(0, [math]::Min(255, $script:textFadeAlpha))
            # Soft text shadow on the dark pill: separates light text from a
            # bright accent fill behind it (skipped on light theme - dark text
            # needs no lift)
            $txtShadowBrush = $null
            if ($script:theme.PillBg.R -le 128) {
                $txtShadowBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb([int](0.42 * $txA), 0, 0, 0))
            }
            if ($script:barDisplayText2 -and $script:barDisplayText2.Length -gt 0 -and $null -ne $script:pillFont2) {
                # Dual-line mode: top = accent-colored primary, bottom = dim secondary
                $ac3 = $script:barAccentColor
                $topBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($txA, $ac3.R, $ac3.G, $ac3.B))
                $topRect = New-Object System.Drawing.RectangleF(0, (2 + $pressY), $w, ($h / 2))
                if ($null -ne $txtShadowBrush) {
                    $topShadowRect = New-Object System.Drawing.RectangleF(0, (3 + $pressY), $w, ($h / 2))
                    $g.DrawString($script:barDisplayText, $script:pillFont, $txtShadowBrush, $topShadowRect, $script:pillStringFormat)
                }
                $g.DrawString($script:barDisplayText, $script:pillFont, $topBrush, $topRect, $script:pillStringFormat)
                $topBrush.Dispose()
                $td = $script:theme.TextDim
                $botBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($txA, $td.R, $td.G, $td.B))
                # NOTE: the inner subtraction MUST be fully parenthesized - in an argument list the
                # comma binds tighter than minus, so "($h / 2) - 2, $w" parses as array subtraction
                # and throws op_Subtraction every paint, silently killing this second line.
                $botRect = New-Object System.Drawing.RectangleF(0, ((($h / 2) - 2) + $pressY), $w, ($h / 2))
                if ($null -ne $txtShadowBrush) {
                    $botShadowRect = New-Object System.Drawing.RectangleF(0, ((($h / 2) - 1) + $pressY), $w, ($h / 2))
                    $g.DrawString($script:barDisplayText2, $script:pillFont2, $txtShadowBrush, $botShadowRect, $script:pillStringFormat)
                }
                $g.DrawString($script:barDisplayText2, $script:pillFont2, $botBrush, $botRect, $script:pillStringFormat)
                $botBrush.Dispose()
            } else {
                $textRect = New-Object System.Drawing.RectangleF(0, $pressY, $w, $h)
                if ($null -ne $txtShadowBrush) {
                    $shadowRect = New-Object System.Drawing.RectangleF(0, (1 + $pressY), $w, $h)
                    $g.DrawString($script:barDisplayText, $script:pillFont, $txtShadowBrush, $shadowRect, $script:pillStringFormat)
                }
                if ($txA -lt 255) {
                    $tp = $script:theme.TextPrimary
                    $fadeBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($txA, $tp.R, $tp.G, $tp.B))
                    $g.DrawString($script:barDisplayText, $script:pillFont, $fadeBrush, $textRect, $script:pillStringFormat)
                    $fadeBrush.Dispose()
                } else {
                    # Single-line mode (centered — cached brush)
                    $g.DrawString($script:barDisplayText, $script:pillFont, $script:pillTextBrush, $textRect, $script:pillStringFormat)
                }
            }
            if ($null -ne $txtShadowBrush) { $txtShadowBrush.Dispose() }

            # --- Press feedback: gentle darkening while held ---
            if ($pressY -gt 0) {
                $pressBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(26, 0, 0, 0))
                $g.FillPath($pressBrush, $path)
                $pressBrush.Dispose()
            }

            # --- Click ripple: a soft ring expands from the click point ---
            if ($null -ne $script:rippleState) {
                $rpMs = ((Get-Date) - $script:rippleState.Start).TotalMilliseconds
                $rpT = $rpMs / $script:momentDurations.Ripple
                if ($rpT -ge 1.0) {
                    $script:rippleState = $null
                } else {
                    $rpEased = 1.0 - [math]::Pow(1.0 - $rpT, 3)
                    $rpR = 6.0 + $rpEased * ($w * 0.7)
                    $rpAlpha = [int](60 * (1.0 - $rpT))
                    $rpState = $g.Save()
                    $g.SetClip($path)
                    $rpBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($rpAlpha, 255, 255, 255))
                    $g.FillEllipse($rpBrush, ($script:rippleState.X - $rpR), ($script:rippleState.Y - $rpR), ($rpR * 2), ($rpR * 2))
                    $rpBrush.Dispose()
                    $g.Restore($rpState)
                }
            }

            # --- Full-charge shimmer: one bright band sweeps left-to-right ---
            if ($null -ne $script:shimmerStart) {
                $smMs = ((Get-Date) - $script:shimmerStart).TotalMilliseconds
                $smT = $smMs / $script:momentDurations.Shimmer
                if ($smT -ge 1.0) {
                    $script:shimmerStart = $null
                } else {
                    $bandW = [math]::Max(10, [int]($w * 0.45))
                    $bandX = [int]( - $bandW + (($w + 2 * $bandW) * $smT))
                    $shimState = $g.Save()
                    $g.SetClip($path)
                    $bandRect = New-Object System.Drawing.Rectangle($bandX, 0, $bandW, $h)
                    $shimBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                        $bandRect,
                        [System.Drawing.Color]::FromArgb(0, 255, 255, 255),
                        [System.Drawing.Color]::FromArgb(110, 255, 255, 255),
                        [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal)
                    # Triangular blend: transparent -> bright at the middle -> transparent
                    $shimBrush.SetBlendTriangularShape(0.5)
                    $g.FillRectangle($shimBrush, $bandRect)
                    $shimBrush.Dispose()
                    $g.Restore($shimState)
                }
            }

            # --- Plug-in moment: a bolt pops in with overshoot, then fades ---
            if ($null -ne $script:boltPopStart) {
                $bpMs = ((Get-Date) - $script:boltPopStart).TotalMilliseconds
                if ($bpMs -ge $script:momentDurations.BoltPop) {
                    $script:boltPopStart = $null
                } else {
                    # Ease-out-back over the first 280ms (slight overshoot = "pop")
                    $bpT = [math]::Min(1.0, $bpMs / 280.0)
                    $c1 = 1.70158; $c3 = $c1 + 1.0
                    $bpScale = 1.0 + $c3 * [math]::Pow($bpT - 1.0, 3) + $c1 * [math]::Pow($bpT - 1.0, 2)
                    $bpAlpha = if ($bpMs -gt 900) { [int](255 * (1.0 - (($bpMs - 900) / 300.0))) } else { 255 }
                    $bpAlpha = [math]::Max(0, [math]::Min(255, $bpAlpha))
                    if ($bpScale -gt 0.05) {
                        # Bolt sized from pill height, centered
                        $bu = ($h * 0.62) * $bpScale
                        $bcx = $w / 2.0; $bcy = $h / 2.0
                        [System.Drawing.PointF[]]$boltPts = @(
                            (New-Object System.Drawing.PointF(($bcx + 0.12 * $bu), ($bcy - 0.50 * $bu))),
                            (New-Object System.Drawing.PointF(($bcx - 0.28 * $bu), ($bcy + 0.10 * $bu))),
                            (New-Object System.Drawing.PointF(($bcx - 0.02 * $bu), ($bcy + 0.10 * $bu))),
                            (New-Object System.Drawing.PointF(($bcx - 0.12 * $bu), ($bcy + 0.50 * $bu))),
                            (New-Object System.Drawing.PointF(($bcx + 0.28 * $bu), ($bcy - 0.12 * $bu))),
                            (New-Object System.Drawing.PointF(($bcx + 0.02 * $bu), ($bcy - 0.12 * $bu)))
                        )
                        $boltEdge = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb([int]($bpAlpha * 0.6), 0, 0, 0), 1.6)
                        # Round joins - a miter join spikes far past the bolt's
                        # sharp tips (same fix as the tray icon's bolt)
                        $boltEdge.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
                        $g.DrawPolygon($boltEdge, $boltPts); $boltEdge.Dispose()
                        $boltFill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($bpAlpha, 255, 255, 255))
                        $g.FillPolygon($boltFill, $boltPts); $boltFill.Dispose()
                    }
                }
            }

            # --- Plug/unplug flash overlay (green tint on light theme, white on dark) ---
            if ($script:flashAlpha -gt 0) {
                $isLight = ($script:theme.PillBg.R -gt 128)
                if ($isLight) {
                    $flashBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($script:flashAlpha, 45, 212, 100))
                } else {
                    $flashBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($script:flashAlpha, 255, 255, 255))
                }
                $g.FillPath($flashBrush, $path)
                $flashBrush.Dispose()
            }

            # --- Low battery warning: pulsing red border at 15% ---
            if ($null -ne $script:lowBatBorderAlpha -and $script:lowBatBorderAlpha -gt 0) {
                $warnPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb($script:lowBatBorderAlpha, 235, 85, 75), 2)
                $g.DrawPath($warnPen, $path)
                $warnPen.Dispose()
            } elseif ($script:pillHovered -and $null -ne $script:pillBorderHoverPen) {
                # --- Hover affordance: stronger border while the cursor is on the pill (cached pen) ---
                $g.DrawPath($script:pillBorderHoverPen, $path)
            } elseif ($null -ne $script:barAccentColor) {
                # --- Border with a whisper of the accent (35% blend) so the
                # state color reads at the rim, not just in the fill ---
                $bc = $script:theme.Border; $acB = $script:barAccentColor
                $tintPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255,
                        [int]($bc.R + ($acB.R - $bc.R) * 0.35),
                        [int]($bc.G + ($acB.G - $bc.G) * 0.35),
                        [int]($bc.B + ($acB.B - $bc.B) * 0.35)), 1)
                $g.DrawPath($tintPen, $path)
                $tintPen.Dispose()
            } else {
                # --- Border (cached pen) ---
                $g.DrawPath($script:pillBorderPen, $path)
            }

            $path.Dispose()
        })

    # Hover timer for delayed popup (350ms - snappy but not twitchy)
    $script:hoverTimer = New-Object System.Windows.Forms.Timer
    $script:hoverTimer.Interval = 350
    $script:hoverTimer.Add_Tick({
            $script:hoverTimer.Stop()
            if (-not $script:hoverPopupVisible -and -not $script:floatingBar.ContextMenuStrip.Visible -and
                -not $script:isDragging -and -not $script:leftPressed) {
                Show-HoverPopup
            }
        })

    # Dismiss check timer (100ms delay to allow moving to popup)
    $script:dismissTimer = New-Object System.Windows.Forms.Timer
    $script:dismissTimer.Interval = 100
    $script:dismissTimer.Add_Tick({
            # Check if mouse is over pill or popup
            $mousePos = [System.Windows.Forms.Cursor]::Position
            $overPill = $false
            $overPopup = $false

            if ($null -ne $script:floatingBar -and -not $script:floatingBar.IsDisposed -and $script:floatingBar.Visible) {
                $pillRect = New-Object System.Drawing.Rectangle($script:floatingBar.Location, $script:floatingBar.Size)
                $pillRect.Inflate(10, 10)   # 10px grace area around pill
                $overPill = $pillRect.Contains($mousePos)
            }

            if ($null -ne $script:hoverPopup -and -not $script:hoverPopup.IsDisposed -and $script:hoverPopup.Visible) {
                $popupRect = New-Object System.Drawing.Rectangle($script:hoverPopup.Location, $script:hoverPopup.Size)
                $popupRect.Inflate(10, 10)  # 10px grace area around popup
                $overPopup = $popupRect.Contains($mousePos)
            }

            if (-not $overPill -and -not $overPopup) {
                $script:dismissTimer.Stop()
                Close-HoverPopup
            }
        })

    # Mouse enter - start hover timer + hover affordance
    $form.Add_MouseEnter({
            $script:pillHovered = $true
            $script:floatingBar.Invalidate()
            if (-not $script:hoverPopupVisible -and -not $script:isDragging) {
                $script:hoverTimer.Start()
            }
        })

    # Mouse leave - stop timer, start dismiss check, clear hover affordance
    $form.Add_MouseLeave({
            $script:pillHovered = $false
            $script:floatingBar.Invalidate()
            $script:hoverTimer.Stop()
            if ($script:hoverPopupVisible) {
                $script:dismissTimer.Start()
            }
        })

    # Drag handling — track if mouse actually moved to distinguish click vs drag
    $script:isDragging = $false
    $script:didDrag = $false
    $script:leftPressed = $false
    $script:pillHovered = $false
    $script:dragOffset = New-Object System.Drawing.Point(0, 0)

    $dragDown = {
        param($sender, $e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            # Track the press even when position is locked - click-to-cycle must still work
            $script:leftPressed = $true
            $script:didDrag = $false
            $script:dragOffset = $e.Location
            # Repaint for the press-down visual (text sinks, slight darkening)
            $script:floatingBar.Invalidate()
            # A press is manipulation, not a hover - never let the popup interrupt a drag
            $script:hoverTimer.Stop()
            # ...and close one that is ALREADY open. The popup's position is
            # computed once, when it opens, so dragging the pill away left it
            # stranded at the pill's old coordinates as a detached TopMost
            # panel. Nothing tore it down either: the dismiss timer is started
            # by the pill's MouseLeave, which does not fire while the cursor
            # stays on the pill through the drag and release. The context
            # menu's Opening handler already does exactly this; the drag path
            # was the missing case.
            if ($script:hoverPopupVisible) { Close-HoverPopup }
            if (-not $script:positionLocked) {
                $script:isDragging = $true
                $script:floatingBar.Cursor = [System.Windows.Forms.Cursors]::SizeAll
            }
        }
    }
    $dragMove = {
        param($sender, $e)
        if (-not $script:isDragging -and $script:leftPressed -and $script:positionLocked) {
            # Locked: the pill never moves, but still track cursor travel so a
            # held-and-dragged press is not treated as a click on release
            $ldx = [math]::Abs($e.X - $script:dragOffset.X)
            $ldy = [math]::Abs($e.Y - $script:dragOffset.Y)
            if ($ldx -gt 3 -or $ldy -gt 3) { $script:didDrag = $true }
        }
        if ($script:isDragging) {
            $dx = [math]::Abs($e.X - $script:dragOffset.X)
            $dy = [math]::Abs($e.Y - $script:dragOffset.Y)
            if ($dx -gt 3 -or $dy -gt 3) {
                $script:didDrag = $true
                $newX = $script:floatingBar.Left + $e.X - $script:dragOffset.X
                $newY = $script:floatingBar.Top + $e.Y - $script:dragOffset.Y

                # Snap-to-edge: magnetic snap within 15px of screen edge → 8px from edge
                $snapThreshold = 15
                $snapMargin = 8
                $cursorPos = [System.Windows.Forms.Cursor]::Position
                $screen = [System.Windows.Forms.Screen]::FromPoint($cursorPos).WorkingArea
                $barW = $script:floatingBar.Width
                $barH = $script:floatingBar.Height
                # Left edge
                if ([math]::Abs($newX - $screen.Left) -lt $snapThreshold) { $newX = $screen.Left + $snapMargin }
                # Right edge
                if ([math]::Abs(($newX + $barW) - $screen.Right) -lt $snapThreshold) { $newX = $screen.Right - $barW - $snapMargin }
                # Top edge
                if ([math]::Abs($newY - $screen.Top) -lt $snapThreshold) { $newY = $screen.Top + $snapMargin }
                # Bottom edge
                if ([math]::Abs(($newY + $barH) - $screen.Bottom) -lt $snapThreshold) { $newY = $screen.Bottom - $barH - $snapMargin }

                $script:floatingBar.Location = New-Object System.Drawing.Point($newX, $newY)

                # Velocity samples for the release glide (keep the last ~6)
                $script:dragSamples.Add(@{
                        T = (Get-Date).Ticks
                        X = $script:floatingBar.Left
                        Y = $script:floatingBar.Top
                    }) | Out-Null
                if ($script:dragSamples.Count -gt 6) { $script:dragSamples.RemoveAt(0) }
            }
        }
    }
    $dragUp = {
        param($sender, $e)
        if ($script:isDragging) {
            $script:isDragging = $false
            $script:floatingBar.Cursor = [System.Windows.Forms.Cursors]::Default
            if ($script:didDrag) {
                # Momentum: released while still moving, the pill keeps its
                # velocity and glides to rest (friction + edge stops), then
                # snaps/saves. A stationary release goes straight to the
                # snap-and-save. Config records the FINAL resting spot.
                $glided = $false
                if ($script:animOK -and $script:dragSamples.Count -ge 2) {
                    $lastS = $script:dragSamples[$script:dragSamples.Count - 1]
                    # Oldest sample within the last 100ms = the velocity window
                    $baseS = $null
                    foreach ($smp in $script:dragSamples) {
                        if (($lastS.T - $smp.T) -le 1000000) { $baseS = $smp; break }
                    }
                    if ($null -ne $baseS -and $lastS.T -gt $baseS.T) {
                        $dtMs = ($lastS.T - $baseS.T) / 10000.0
                        $vx = ($lastS.X - $baseS.X) / $dtMs
                        $vy = ($lastS.Y - $baseS.Y) / $dtMs
                        if (([math]::Sqrt($vx * $vx + $vy * $vy)) -gt 0.35) {
                            Start-PillGlide -Vx $vx -Vy $vy
                            $glided = $true
                        }
                    }
                }
                if (-not $glided) { Complete-PillRest }
            }
            $script:dragSamples.Clear()
        }
        # Left-click without drag cycles the display mode (works even when position is locked)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left -and $script:leftPressed -and -not $script:didDrag) {
            # A click is also how you STOP a glide mid-flight - the natural
            # gesture after a fling. That path leaves the pill somewhere new
            # while config still holds the pre-fling spot, and nothing else
            # would ever persist it: the glide tick aborts silently on
            # $script:isDragging, and this branch is the not-a-drag branch.
            # Persist the landing spot without snapping (a click should not
            # move the pill).
            #
            # GATED ON A PENDING LANDING, never on "position differs from
            # config". The pill is also legitimately away from its saved spot
            # while PARKED after a display change - and there, config holds
            # the user's real position on the monitor that went away. An
            # unconditional save meant one ordinary click while undocked
            # overwrote it with the parked corner and lost it for good,
            # undoing the whole point of Get-DisplayChangeAction.
            if ($script:pendingLandingSave) {
                $script:pendingLandingSave = $false
                if ($script:floatingBar.Left -ne $script:config.X -or $script:floatingBar.Top -ne $script:config.Y) {
                    $script:config.X = $script:floatingBar.Left
                    $script:config.Y = $script:floatingBar.Top
                    Save-Config
                }
            }
            if ($script:animOK) {
                # Ripple out from the click point (pulse timer repaints it)
                $script:rippleState = @{ X = $e.X; Y = $e.Y; Start = Get-Date }
            }
            Invoke-CycleDisplayMode
            Update-PulseTimerState
        }
        # Middle-click opens the Battery Health card - the one screen the pill
        # had no direct route to (it lived only in the right-click menu).
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Middle) {
            $script:hoverTimer.Stop()
            if ($script:hoverPopupVisible) { Close-HoverPopup }
            Show-BatteryHealthCard
        }
        $script:leftPressed = $false
        $script:floatingBar.Invalidate()
    }

    # Apply drag/click events to form only (no label — everything is paint-drawn)
    $form.Add_MouseDown($dragDown)
    $form.Add_MouseMove($dragMove)
    $form.Add_MouseUp($dragUp)

    # Set position from config (validate against current screens).
    # Only the exact (-1,-1) pair means "never saved" - monitors left of or above
    # the primary have legitimate negative coordinates, and Test-PositionOnScreen
    # is the real validity check.
    $useDefault = $true
    if (-not ($script:config.X -eq -1 -and $script:config.Y -eq -1)) {
        if (Test-PositionOnScreen -X $script:config.X -Y $script:config.Y -Width $form.Width -Height $form.Height) {
            $form.Location = New-Object System.Drawing.Point($script:config.X, $script:config.Y)
            $useDefault = $false
        }
    }
    if ($useDefault) {
        $screen = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $form.Location = New-Object System.Drawing.Point(
            ($screen.Right - $form.Width - 10),
            ($screen.Bottom - $form.Height - 10)
        )
        # Only claim this fallback as the user's position on a genuine FIRST
        # RUN. A saved position that merely fails validation today is almost
        # always a monitor that is currently absent - launching once while
        # undocked used to overwrite the docked spot in memory, and
        # FormClosing's Save-Config then persisted the loss. Same class of
        # bug as the display-change handler, same reasoning: the saved
        # position is intent, and the runtime position may deviate from it.
        if ($script:config.X -eq -1 -and $script:config.Y -eq -1) {
            $script:config.X = $form.Left
            $script:config.Y = $form.Top
        }
    }

    return $form
}

function Get-SparklinePoints {
    [OutputType([System.Drawing.PointF[]])]
    param(
        # any-typed: the history buffer, an ArrayList of sample hashtables.
        [AllowNull()][object]$History,
        [int]$Width,
        [int]$Height
    )
    # The sparkline's polyline: at most about one point per pixel column,
    # always including the first and last sample. A full two-hour history is
    # 2400 samples across a 380px graph; building a point for every one -
    # with New-Object, on every paint - cost ~150-200ms per paint, and the
    # graph repaints on every refresh tick, every frame of its draw-in, and
    # every mouse move while scrubbing. Percent is an integer that moves a
    # point at a time, so the stride is invisible.
    $count = if ($null -eq $History) { 0 } else { $History.Count }
    if ($count -lt 2) { return , ([System.Drawing.PointF[]]@()) }
    $denom = [double]($count - 1)
    $step = [math]::Max(1, [int][math]::Floor($count / [double][math]::Max(1, $Width)))
    $idx = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt $count; $i += $step) { $idx.Add($i) }
    if ($idx[$idx.Count - 1] -ne $count - 1) { $idx.Add($count - 1) }
    $points = New-Object System.Drawing.PointF[] $idx.Count
    for ($k = 0; $k -lt $idx.Count; $k++) {
        $i = $idx[$k]
        $points[$k] = [System.Drawing.PointF]::new(
            [float](($i / $denom) * $Width),
            [float]($Height - (($History[$i].Percent / 100.0) * ($Height - 4)) - 2))
    }
    return , $points
}

function Get-ChargingRuns {
    [OutputType([object[]])]
    param(
        # any-typed: the history buffer, an ArrayList of sample hashtables.
        [AllowNull()][object]$History
    )
    # Contiguous charging stretches as @(startIndex, endIndex) pairs, so the
    # sparkline tints each with ONE rectangle. It used to fill one per
    # charging sample - thousands of calls on a full history, and since each
    # was translucent and they overlapped, the tint got darker the more
    # samples the history held.
    $runs = New-Object System.Collections.ArrayList
    if ($null -eq $History) { return , $runs.ToArray() }
    $start = -1
    for ($i = 0; $i -lt $History.Count; $i++) {
        if ($History[$i].IsCharging) {
            if ($start -lt 0) { $start = $i }
        } elseif ($start -ge 0) {
            $null = $runs.Add(@($start, ($i - 1)))
            $start = -1
        }
    }
    if ($start -ge 0) { $null = $runs.Add(@($start, ($History.Count - 1))) }
    return , $runs.ToArray()
}

function New-SparklinePanel {
    [OutputType([System.Windows.Forms.Panel])]
    param([int]$Y, [System.Drawing.Color]$AccentColor)
    # Creates a 380x40 panel that draws battery history sparkline
    $panel = New-Object System.Windows.Forms.Panel
    $panel.Location = New-Object System.Drawing.Point(20, $Y)
    $panel.Size = New-Object System.Drawing.Size(380, 40)
    $panel.BackColor = [System.Drawing.Color]::Transparent
    # Reveal: 0..1 fraction of the line drawn so far - animated below so the
    # graph draws itself left-to-right when the popup opens.
    # HoverX: cursor position for the scrub readout (-1 = not hovering).
    $panel.Tag = @{ AccentColor = $AccentColor; Reveal = 1.0; HoverX = -1 }
    $panel.Cursor = [System.Windows.Forms.Cursors]::Cross
    $panel.Add_MouseMove({ param($sender, $e) $sender.Tag.HoverX = $e.X; $sender.Invalidate() })
    $panel.Add_MouseLeave({ param($sender, $e) $sender.Tag.HoverX = -1; $sender.Invalidate() })
    $panel.Add_Paint({
            param($sender, $e)
            $sg = $e.Graphics
            $sg.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $sw = $sender.Width
            $sh = $sender.Height

            # Rounded background — the sparkline was the one sharp-cornered box in an
            # app built on rounded corners. Round it with the shared primitive and
            # clip the graph inside so nothing squares off the corners.
            $d = 6
            $rPath = New-RoundedRectPath -Right ($sw - $d - 1) -Bottom ($sh - $d - 1) -Diameter $d
            $bgBrush = New-Object System.Drawing.SolidBrush($script:theme.SparkBg)
            $sg.FillPath($bgBrush, $rPath)
            $bgBrush.Dispose()

            $clipState = $sg.Save()
            $sg.SetClip($rPath)

            $guide = $script:theme.SparkGuide

            $history = $script:batteryHistory
            if ($null -eq $history -or $history.Count -lt 2) {
                # Not enough data yet — a friendly, centered placeholder with a faint baseline
                $baseY = $sh - 9
                $basePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(45, $guide.R, $guide.G, $guide.B), 1)
                $basePen.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash
                $sg.DrawLine($basePen, 8, $baseY, $sw - 8, $baseY)
                $basePen.Dispose()
                $noDataFont = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Regular)
                $noDataBrush = New-Object System.Drawing.SolidBrush($script:theme.TextDim)
                $noDataFmt = New-Object System.Drawing.StringFormat
                $noDataFmt.Alignment = [System.Drawing.StringAlignment]::Center
                $noDataFmt.LineAlignment = [System.Drawing.StringAlignment]::Center
                $sg.DrawString("Charting your battery...", $noDataFont, $noDataBrush, (New-Object System.Drawing.RectangleF(0, 0, $sw, ($sh - 6))), $noDataFmt)
                $noDataFmt.Dispose(); $noDataBrush.Dispose(); $noDataFont.Dispose()
            } else {
                $count = $history.Count
                $acColor = $sender.Tag.AccentColor

                # Draw charging background bands (green tinted regions), one
                # rectangle per contiguous charging run
                $chargeBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(15, 45, 212, 100))
                $denom = [double][math]::Max(1, $count - 1)
                # Everything derived from the history, computed once per
                # history change: recorded samples never change, so count +
                # first/last timestamp identify the content. Scrub moves and
                # draw-in frames repaint far more often than samples arrive.
                $cacheKey = "{0}|{1}|{2}|{3}x{4}" -f $count, $history[0].Time.Ticks, $history[$count - 1].Time.Ticks, $sw, $sh
                $cache = $sender.Tag.Cache
                if ($null -eq $cache -or $cache.Key -ne $cacheKey) {
                    $cache = @{
                        Key    = $cacheKey
                        Points = (Get-SparklinePoints -History $history -Width $sw -Height $sh)
                        Runs   = (Get-ChargingRuns -History $history)
                        Span   = (Get-HistorySpanMinutes -History $history)
                    }
                    $sender.Tag.Cache = $cache
                }
                $sampleW = [math]::Max(2, [int]($sw / $count) + 1)
                foreach ($run in $cache.Runs) {
                    $x1 = [int](($run[0] / $denom) * $sw)
                    $x2 = [int](($run[1] / $denom) * $sw) + $sampleW
                    $sg.FillRectangle($chargeBrush, $x1, 0, [math]::Max(2, $x2 - $x1), $sh)
                }
                $chargeBrush.Dispose()

                # Draw sparkline - only the revealed prefix, so the line draws
                # itself left-to-right when the popup opens
                $points = $cache.Points
                $pc = $points.Length
                $reveal = [double]$sender.Tag.Reveal
                $drawCount = [int][math]::Ceiling($pc * $reveal)
                $drawCount = [math]::Max(0, [math]::Min($pc, $drawCount))
                $linePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(200, $acColor.R, $acColor.G, $acColor.B), 1.5)
                if ($drawCount -ge 2) {
                    # Gradient area fill under the line (accent fading to
                    # transparent toward the baseline) - the detail that turns
                    # a bare polyline into a real chart
                    $areaPts = New-Object System.Drawing.PointF[] ($drawCount + 2)
                    [System.Array]::Copy($points, $areaPts, $drawCount)
                    $areaPts[$drawCount] = [System.Drawing.PointF]::new($points[$drawCount - 1].X, $sh)
                    $areaPts[$drawCount + 1] = [System.Drawing.PointF]::new($points[0].X, $sh)
                    $areaRect = New-Object System.Drawing.Rectangle(0, 0, $sw, $sh)
                    $areaBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                        $areaRect,
                        [System.Drawing.Color]::FromArgb(52, $acColor.R, $acColor.G, $acColor.B),
                        [System.Drawing.Color]::FromArgb(0, $acColor.R, $acColor.G, $acColor.B),
                        [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
                    $sg.FillPolygon($areaBrush, $areaPts)
                    $areaBrush.Dispose()
                    $linePts = $points
                    if ($drawCount -lt $pc) {
                        $linePts = New-Object System.Drawing.PointF[] $drawCount
                        [System.Array]::Copy($points, $linePts, $drawCount)
                    }
                    $sg.DrawLines($linePen, $linePts)
                }
                $linePen.Dispose()

                # Current value dot at the end of the sparkline (once fully drawn)
                if ($pc -ge 2 -and $reveal -ge 1.0) {
                    $lastPt = $points[$pc - 1]
                    $dotBrush = New-Object System.Drawing.SolidBrush(
                        [System.Drawing.Color]::FromArgb(255, $acColor.R, $acColor.G, $acColor.B))
                    $sg.FillEllipse($dotBrush, $lastPt.X - 3, $lastPt.Y - 3, 6, 6)
                    $dotBrush.Dispose()
                }

                # 50% dashed guide line
                $halfY = $sh - ((50.0 / 100.0) * ($sh - 4)) - 2
                $dashPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(50, $guide.R, $guide.G, $guide.B), 1)
                $dashPen.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash
                $sg.DrawLine($dashPen, 0, [int]$halfY, $sw, [int]$halfY)
                $dashPen.Dispose()
                $guideFont = New-Object System.Drawing.Font("Segoe UI", 7, [System.Drawing.FontStyle]::Regular)
                $guideBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(120, $guide.R, $guide.G, $guide.B))
                $sg.DrawString("50%", $guideFont, $guideBrush, 4, [int]$halfY - 12)
                $guideBrush.Dispose()

                # Time range label (right edge)
                if ($count -ge 2) {
                    # Recorded time, not wall-clock time - see Get-HistorySpanMinutes
                    $spanMin = $cache.Span
                    $spanText = if ($spanMin -ge 60) { "{0}h" -f [math]::Round($spanMin / 60.0, 1) } else { "{0} min" -f $spanMin }
                    $spanSize = $sg.MeasureString($spanText, $guideFont)
                    $spanBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(120, $guide.R, $guide.G, $guide.B))
                    $sg.DrawString($spanText, $guideFont, $spanBrush, ($sw - $spanSize.Width - 5), ($sh - $spanSize.Height - 2))
                    $spanBrush.Dispose()
                }

                # Scrub readout: hovering the graph pins the nearest sample -
                # crosshair, dot, and "84% - 2:15 PM"
                $hvX = [int]$sender.Tag.HoverX
                if ($hvX -ge 0 -and $count -ge 2) {
                    $hvIdx = [int][math]::Round(($hvX / [double]$sw) * ($count - 1))
                    $hvIdx = [math]::Max(0, [math]::Min($count - 1, $hvIdx))
                    # From the full history, not the thinned polyline: the
                    # readout names the exact sample under the cursor
                    $hvPt = [System.Drawing.PointF]::new(
                        [float](($hvIdx / $denom) * $sw),
                        [float]($sh - (($history[$hvIdx].Percent / 100.0) * ($sh - 4)) - 2))
                    $hvPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(90, $guide.R, $guide.G, $guide.B), 1)
                    $hvPen.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash
                    $sg.DrawLine($hvPen, $hvPt.X, 0, $hvPt.X, $sh)
                    $hvPen.Dispose()
                    $hvDot = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, $acColor.R, $acColor.G, $acColor.B))
                    $sg.FillEllipse($hvDot, ($hvPt.X - 2.5), ($hvPt.Y - 2.5), 5, 5)
                    $hvDot.Dispose()
                    $hvText = "{0}% - {1}" -f $history[$hvIdx].Percent, $history[$hvIdx].Time.ToString('h:mm tt')
                    $hvSize = $sg.MeasureString($hvText, $guideFont)
                    $hvTx = if (($hvPt.X + 6 + $hvSize.Width) -gt $sw) { $hvPt.X - $hvSize.Width - 6 } else { $hvPt.X + 6 }
                    $hvBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(235, $guide.R, $guide.G, $guide.B))
                    $sg.DrawString($hvText, $guideFont, $hvBrush, $hvTx, 2)
                    $hvBrush.Dispose()
                }
                $guideFont.Dispose()
            }

            # Restore clip and stroke a soft rounded border on top
            $sg.Restore($clipState)
            $bdrPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(150, $script:theme.Border.R, $script:theme.Border.G, $script:theme.Border.B), 1)
            $sg.DrawPath($bdrPen, $rPath)
            $bdrPen.Dispose()
            $rPath.Dispose()
        })

    # Draw-on animation: reveal the line over 450ms (eased). Closure over the
    # panel + timer LOCALS is the correct pattern here (same as the
    # notification cards) - no $script: state is touched at fire time.
    if ($script:animOK -and $null -ne $script:batteryHistory -and $script:batteryHistory.Count -ge 2) {
        $panel.Tag.Reveal = 0.0
        $revStart = Get-Date
        $revTimer = New-Object System.Windows.Forms.Timer
        $revTimer.Interval = 16
        $revTimer.Add_Tick({
                if ($null -eq $panel -or $panel.IsDisposed) {
                    $revTimer.Stop(); $revTimer.Dispose(); return
                }
                $t = [math]::Min(1.0, ((Get-Date) - $revStart).TotalMilliseconds / 450.0)
                $panel.Tag.Reveal = 1.0 - [math]::Pow(1.0 - $t, 3)
                $panel.Invalidate()
                if ($t -ge 1.0) {
                    $panel.Tag.Reveal = 1.0
                    $revTimer.Stop(); $revTimer.Dispose()
                }
            }.GetNewClosure())
        $revTimer.Start()
    }
    return $panel
}

function Format-Duration {
    # The one way a duration is written anywhere in the app: "3h 8m" / "42m".
    # No zero-padding - the pill and popup previously formatted the same
    # value two different ways ("3h 8m" vs "3h 08m").
    [OutputType([string])]
    param([int]$Minutes)
    $h = [math]::Floor($Minutes / 60)
    $m = $Minutes % 60
    if ($h -gt 0) { return "{0}h {1}m" -f $h, $m }
    return "{0}m" -f $m
}

function Get-BatteryStateTitle {
    [OutputType([string])]
    param([hashtable]$BatteryInfo)
    # The one wording of the popup's state title (builder + live refresh)
    if ($BatteryInfo.IsFullyCharged) { return "Fully Charged" }
    if ($BatteryInfo.IsCharging) { return "Charging" }
    if ($BatteryInfo.NoBattery) { return "No Battery" }
    # Plugged in but neither charging nor full (a firmware charge cap holding
    # the pack): saying "Discharging" here contradicted the popup's own
    # PowerSource line one row below. Keyed on StatusText, which Get-BatteryInfo
    # already computed - re-deriving it from IsPluggedIn here would miss that
    # a plugged-in battery can still be genuinely draining on an underpowered
    # charger, and would mute that warning.
    if ($BatteryInfo.StatusText -eq 'Plugged In') { return "Plugged In" }
    return "Discharging"
}

function Get-TimeSentence {
    [OutputType([string])]
    param([hashtable]$BatteryInfo)
    # The one wording of the popup's time line (builder + live refresh):
    # "3h 8m left - 6:42 PM" / "1h 3m to full - 5:10 PM" / "Fully charged" /
    # "Not charging" (plugged in, holding at a charge limit)
    if ($BatteryInfo.IsFullyCharged) { return "Fully charged" }
    # Holding at a charge limit: no estimate is ever coming, so the
    # "Estimating..." placeholder below would sit there (and keep its 30fps
    # pulse running) for as long as the laptop stays on the cable.
    if ($BatteryInfo.StatusText -eq 'Plugged In') { return "Not charging" }
    if ($BatteryInfo.TimeMinutes -gt 0) {
        $dur = Format-Duration -Minutes $BatteryInfo.TimeMinutes
        $suffix = if ($BatteryInfo.IsCharging) { "to full" } else { "left" }
        if ($BatteryInfo.ETA) {
            return "$dur $suffix $([char]0x2014) $($BatteryInfo.ETA)"
        }
        return "$dur $suffix"
    }
    return "Estimating..."
}

function Get-FullChargeDetail {
    [OutputType([string])]
    param([int]$Percent)
    # Firmware with a charge limit reports "Fully Charged" AT the limit, so the
    # card quotes the reading - it used to announce 100% on a pack at 60%.
    if ($Percent -lt 0) { return "Free to unplug" }
    return "Battery at $Percent% - free to unplug"
}

function Get-HeroPercentColor {
    [OutputType([System.Drawing.Color])]
    param([string]$Status)
    # Status color, darkened for readability on the light popup surface
    $statusColor = Get-StatusColor -Status $Status
    if ($script:theme.PopupBg.GetBrightness() -gt 0.5) {
        return [System.Drawing.Color]::FromArgb(
            [int]($statusColor.R * 0.62),
            [int]($statusColor.G * 0.62),
            [int]($statusColor.B * 0.62))
    }
    return $statusColor
}

function Get-HistorySpanMinutes {
    [OutputType([int])]
    param(
        # any-typed: the history buffer, an ArrayList of sample hashtables.
        [AllowNull()][object]$History,
        [int]$MaxGapMinutes = 15
    )
    # How much RECORDED time a history buffer covers.
    #
    # The sparkline's x-axis is index-linear (every sample gets equal width),
    # so a gap where nothing was recorded occupies a single pixel and reads as
    # a continuous line. Labelling the graph with last.Time - first.Time
    # therefore described time the picture does not show: the first popup
    # after a restart plots ~200 restored samples (ten minutes of real
    # recording, from yesterday) plus a few new ones, and the label read
    # "23.2h" over what looks like one continuous trace.
    # Summing only the contiguous stretches - the same 15-minute rule
    # Get-BatterySessionSummary uses - describes what is actually drawn.
    if ($null -eq $History) { return 0 }
    $items = @($History)
    if ($items.Count -lt 2) { return 0 }
    $total = 0.0
    for ($i = 1; $i -lt $items.Count; $i++) {
        $delta = ($items[$i].Time - $items[$i - 1].Time).TotalMinutes
        if ($delta -gt 0 -and $delta -le $MaxGapMinutes) { $total += $delta }
    }
    return [int][math]::Round($total)
}

function Get-FunStatusLine {
    [OutputType([string])]
    param([hashtable]$BatteryInfo)
    # One context-aware line of personality for the popup. Deterministic per
    # state (no random churn between refreshes); togglable via config.FunLines.
    if ($BatteryInfo.NoBattery) { return "Mains-powered and unbothered." }
    if ($BatteryInfo.IsFullyCharged) { return "Topped off. Free to roam." }
    if ($BatteryInfo.IsCharging) {
        if ($BatteryInfo.Percent -ge 90) { return "Almost there." }
        if ($BatteryInfo.Percent -ge 0 -and $BatteryInfo.Percent -lt 30) { return "Inhaling electrons." }
        return "Refueling."
    }
    # Plugged in and HOLDING - no runtime anxiety applies. Keyed on StatusText
    # (see Get-BatteryStateTitle): a battery draining on an underpowered
    # charger is plugged in but must keep its low-battery lines.
    if ($BatteryInfo.StatusText -eq 'Plugged In') { return "Plugged in, holding steady." }
    $pct = $BatteryInfo.Percent
    # A low CHARGE outranks a long time estimate. An idle machine (lid shut,
    # screen off) can read 6% with ten hours remaining, and the line used to
    # say "All-day battery. Go do things." while the pill pulsed red and a
    # "Critical Battery - 6%" card sat on screen. The alarm wins.
    if ($pct -ge 0 -and $pct -le 10) { return "Critically low. Plug in." }
    if ($pct -ge 0 -and $pct -le 20) { return "Running on fumes." }
    $mins = $BatteryInfo.TimeMinutes
    if ($mins -gt 0) {
        if ($mins -le 20) { return "Find an outlet. Now-ish." }
        if ($mins -le 45) { return "Wrapping-up territory." }
        if ($mins -ge 480) { return "All-day battery. Go do things." }
        if ($mins -ge 300) { return "Hours of runway left." }
        if ($mins -ge 120) { return "Plenty in the tank." }
        return "Cruising. Keep an eye out."
    }
    return ""
}

# ============================================================
# POWER DRAW - PRESENTATION
# ============================================================

function Get-PowerText {
    [OutputType([string])]
    param([double]$Watts, [string]$Kind, [int]$Decimals = 1)
    # "14 W" / "14.2 W"; "+45 W" for power flowing INTO the battery. "" when
    # there is no reading, so each caller chooses its own fallback.
    if ($Watts -le 0 -or -not $Kind) { return "" }
    $num = if ($Decimals -le 0) {
        "{0}" -f [int][math]::Round($Watts, [System.MidpointRounding]::AwayFromZero)
    } else {
        ("{0:F" + $Decimals + "}") -f $Watts
    }
    $sign = if ($Kind -eq "charge") { "+" } else { "" }
    return "$sign$num W"
}

function Get-PowerDrawWord {
    [OutputType([string])]
    param([double]$Watts)
    # One word for how hard the machine is pulling, on a laptop scale. The
    # popup's power line wears it when FunLines is on.
    if ($Watts -le 0) { return "" }
    if ($Watts -lt 6) { return "sipping" }
    if ($Watts -lt 13) { return "cruising" }
    if ($Watts -lt 25) { return "working" }
    if ($Watts -lt 45) { return "pushing it" }
    return "full send"
}

function Get-PowerBandColor {
    [OutputType([System.Drawing.Color])]
    param([double]$Watts)
    # Meter fill by draw band - the accent ladder's colors, so green/yellow/
    # orange/red mean the same thing here as they do on the pill.
    if ($Watts -lt 13) { return [System.Drawing.Color]::FromArgb(45, 212, 100) }
    if ($Watts -lt 25) { return [System.Drawing.Color]::FromArgb(255, 200, 0) }
    if ($Watts -lt 45) { return [System.Drawing.Color]::FromArgb(255, 140, 0) }
    return [System.Drawing.Color]::FromArgb(255, 70, 70)
}

function Get-PowerSentence {
    [OutputType([string])]
    param([hashtable]$BatteryInfo, [bool]$Fun = $false)
    # The popup's power line: "Drawing 14.2 W" (from the pack) / "Using 14.2 W"
    # (platform meter, which can answer on AC too) / "Charging at 45 W". ""
    # when there is nothing to report - the line is then simply not shown, so
    # a laptop parked on AC keeps its lean popup.
    $text = Get-PowerText -Watts $BatteryInfo.PowerDrawWatts -Kind $BatteryInfo.PowerDrawKind -Decimals 1
    if (-not $text) { return "" }
    if ($BatteryInfo.PowerDrawKind -eq "charge") { return "Charging at $($text.TrimStart('+'))" }
    $verb = if ($BatteryInfo.PowerDrawSource -eq "meter") { "Using" } else { "Drawing" }
    $line = "$verb $text"
    if ($Fun) {
        $word = Get-PowerDrawWord -Watts $BatteryInfo.PowerDrawWatts
        if ($word) { $line = "$line $([char]0x2014) $word" }
    }
    return $line
}

function Get-PowerDrawStats {
    [OutputType([hashtable])]
    param(
        # any-typed: the history buffer, an ArrayList of sample hashtables.
        [AllowNull()][object]$History,
        [int]$MaxGapMinutes = 15,
        [int]$MinSamples = 3
    )
    # Average and peak draw over the CURRENT run: the samples back to the
    # last charging sample, the last change of power source, or the last time
    # gap. A gap means the app was not running (sleep, or history restored at
    # startup) - see Get-BatterySessionSummary for why that rule matters.
    # The power-source rule matters because a full (or charge-capped) pack on
    # AC never produces a charging sample: without it, an hour parked on the
    # cable at 100% was invisible and the next unplug inherited the previous
    # run's avg/peak. Samples older than the flag (pre-v1.4.1 files) count as
    # on-battery. Samples with no draw reading (Watts <= 0: the first ticks,
    # files from before v1.4.0) are skipped. Samples is 0 - "nothing to say
    # yet" - under MinSamples. (The key is Samples, not Count: a hashtable's
    # own .Count property shadows a key of that name.)
    $none = @{ Avg = -1.0; Peak = -1.0; Samples = 0 }
    if ($null -eq $History -or $History.Count -lt 1) { return $none }
    $sum = 0.0; $peak = 0.0; $n = 0
    $idx = $History.Count - 1
    $onAc = [bool]$History[$idx].IsPluggedIn
    while ($idx -ge 0) {
        $s = $History[$idx]
        if ($s.IsCharging) { break }
        if ([bool]$s.IsPluggedIn -ne $onAc) { break }
        if ($idx -lt $History.Count - 1) {
            $gap = ($History[$idx + 1].Time - $s.Time).TotalMinutes
            if ($gap -gt $MaxGapMinutes) { break }
        }
        $w = if ($null -ne $s.Watts) { [double]$s.Watts } else { -1.0 }
        if ($w -gt 0) {
            $sum += $w
            $n++
            if ($w -gt $peak) { $peak = $w }
        }
        $idx--
    }
    if ($n -lt $MinSamples) { return $none }
    return @{ Avg = [math]::Round($sum / $n, 1); Peak = [math]::Round($peak, 1); Samples = $n }
}

function New-PowerMeterPanel {
    [OutputType([System.Windows.Forms.Panel])]
    param([int]$X, [int]$Y, [int]$Width, [double]$DpiScale)
    # A slim live meter under the popup's power line: a bar filled to the
    # current watts against the session peak (never below a 20 W floor, so a
    # quiet machine reads as quiet rather than pegged), an average tick, and
    # avg/peak captions once there is a session to summarise. Colored by draw
    # band. Reads its numbers from Tag so the live refresh only has to update
    # Tag and Invalidate.
    $panel = New-Object System.Windows.Forms.Panel
    $panel.Location = New-Object System.Drawing.Point($X, $Y)
    $panel.Size = New-Object System.Drawing.Size($Width, [int](22 * $DpiScale))
    $panel.BackColor = [System.Drawing.Color]::Transparent
    $panel.Tag = @{ Watts = -1.0; Avg = -1.0; Peak = -1.0; Ds = $DpiScale }
    $panel.Add_Paint({
            param($sender, $e)
            $mg = $e.Graphics
            $mg.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $mg.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
            $t = $sender.Tag
            $ds = [double]$t.Ds
            $w = $sender.Width
            $barH = [math]::Max(4, [int](6 * $ds))
            $barY = [int](2 * $ds)
            $watts = [double]$t.Watts
            $avg = [double]$t.Avg
            $peak = [double]$t.Peak
            $scale = [math]::Max(20.0, [math]::Max($watts, $peak))
            $frac = if ($watts -gt 0) { [math]::Min(1.0, $watts / $scale) } else { 0.0 }
            $isLight = ($script:theme.PopupBg.GetBrightness() -gt 0.5)

            # Track (rounded), then the fill clipped inside it
            $trackPath = New-RoundedRectPath -X 0 -Y $barY -Right ($w - $barH - 1) -Bottom $barY -Diameter $barH
            $trackBrush = New-Object System.Drawing.SolidBrush($script:theme.SparkBg)
            $mg.FillPath($trackBrush, $trackPath)
            $trackBrush.Dispose()
            if ($frac -gt 0) {
                $fillW = [math]::Max($barH, [int]($frac * $w))
                $fc = Get-PowerBandColor -Watts $watts
                if ($isLight) { $fc = [System.Drawing.Color]::FromArgb([int]($fc.R * 0.72), [int]($fc.G * 0.72), [int]($fc.B * 0.72)) }
                $state = $mg.Save()
                $mg.SetClip($trackPath)
                $fillBrush = New-Object System.Drawing.SolidBrush($fc)
                $mg.FillRectangle($fillBrush, 0, $barY, $fillW, $barH)
                $fillBrush.Dispose()
                $mg.Restore($state)
            }
            $edgePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(110, $script:theme.Border.R, $script:theme.Border.G, $script:theme.Border.B), 1)
            $mg.DrawPath($edgePen, $trackPath)
            $edgePen.Dispose()
            $trackPath.Dispose()

            # Session average: a thin tick through the bar
            if ($avg -gt 0) {
                $ax = [int]([math]::Min(1.0, $avg / $scale) * ($w - 1))
                $tickPen = New-Object System.Drawing.Pen($script:theme.TextDim, 1)
                $mg.DrawLine($tickPen, $ax, ($barY - 1), $ax, ($barY + $barH + 1))
                $tickPen.Dispose()
            }

            # Captions
            if ($avg -gt 0 -and $peak -gt 0) {
                $capFont = New-Object System.Drawing.Font("Segoe UI", 7, [System.Drawing.FontStyle]::Regular)
                $capBrush = New-Object System.Drawing.SolidBrush($script:theme.TextDim)
                $capY = [single]($barY + $barH + 1)
                $avgText = "avg {0} W" -f [int][math]::Round($avg)
                $peakText = "peak {0} W" -f [int][math]::Round($peak)
                $mg.DrawString($avgText, $capFont, $capBrush, [single]0, $capY)
                $peakSize = $mg.MeasureString($peakText, $capFont)
                $mg.DrawString($peakText, $capFont, $capBrush, ([single]($w - $peakSize.Width)), $capY)
                $capBrush.Dispose(); $capFont.Dispose()
            }
        })
    return $panel
}

function New-BatteryPopupContent {
    [OutputType([hashtable])]
    param(
        [hashtable]$BatteryInfo,
        [System.Windows.Forms.Form]$Form,
        [int]$PopupWidth,
        [double]$DpiScale,
        [string]$CloseHintText
    )
    # Shared popup content builder — used by both hover and tray popups
    # Returns @{ TotalHeight; Fonts (array for disposal) }

    $labelFont = New-Object System.Drawing.Font("Segoe UI", 7.5, [System.Drawing.FontStyle]::Regular)
    # Hero fonts for top section (Time — the data users care about most)
    $heroValueFont = New-Object System.Drawing.Font("Segoe UI Semibold", 10, [System.Drawing.FontStyle]::Regular)

    # DPI-scaled left margin - hardcoded 20/32px constants overlapped the
    # title and separator on scaled displays (found at 200%)
    $lx = [int](20 * $DpiScale)

    # --- Title: status only (the hero percent below carries the number) ---
    $titleLabel = New-Object System.Windows.Forms.Label
    $titleLabel.Text = Get-BatteryStateTitle -BatteryInfo $BatteryInfo
    $titleLabel.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 9, [System.Drawing.FontStyle]::Bold)
    $titleLabel.ForeColor = $script:theme.TextPrimary
    $titleLabel.Location = New-Object System.Drawing.Point($lx, [int](10 * $DpiScale))
    $titleLabel.AutoSize = $true
    $titleLabel.MaximumSize = New-Object System.Drawing.Size(($PopupWidth - $lx * 2), 0)
    $Form.Controls.Add($titleLabel)

    # Separator under the title: an accent gradient that fades out to the
    # right - reads as designed, not as a default hairline
    $sepAccent = Get-AccentColor -Percent $BatteryInfo.Percent -IsCharging $BatteryInfo.IsCharging
    $sepPanel = New-Object System.Windows.Forms.Panel
    $sepPanel.Location = New-Object System.Drawing.Point($lx, [int](32 * $DpiScale))
    $sepPanel.Size = New-Object System.Drawing.Size(($PopupWidth - $lx * 2), 2)
    $sepPanel.BackColor = [System.Drawing.Color]::Transparent
    $sepPanel.Tag = @{ Accent = $sepAccent }
    $sepPanel.Add_Paint({
            param($sender, $e)
            $sac = $sender.Tag.Accent
            $sepRect = New-Object System.Drawing.Rectangle(0, 0, $sender.Width, $sender.Height)
            $sepBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                $sepRect,
                [System.Drawing.Color]::FromArgb(170, $sac.R, $sac.G, $sac.B),
                [System.Drawing.Color]::FromArgb(0, $sac.R, $sac.G, $sac.B),
                [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal)
            $e.Graphics.FillRectangle($sepBrush, $sepRect)
            $sepBrush.Dispose()
        })
    $Form.Controls.Add($sepPanel)

    # --- No-battery: a friendly empty state instead of a wall of N/A rows ---
    if ($BatteryInfo.NoBattery) {
        $emptyFonts = @()
        $ny = [int](50 * $DpiScale)

        # Big accent lightning glyph, centered
        $glyphFont = New-Object System.Drawing.Font("Segoe UI Symbol", 26, [System.Drawing.FontStyle]::Regular)
        $emptyFonts += $glyphFont
        $glyph = New-Object System.Windows.Forms.Label
        $glyph.Text = [string][char]0x26A1
        $glyph.Font = $glyphFont
        # Darker green on the light popup background for contrast
        $glyph.ForeColor = if ($script:theme.PopupBg.GetBrightness() -gt 0.5) {
            [System.Drawing.Color]::FromArgb(27, 131, 62)
        } else {
            [System.Drawing.Color]::FromArgb(45, 212, 100)
        }
        $glyph.AutoSize = $false
        $glyph.Size = New-Object System.Drawing.Size($PopupWidth, [int](44 * $DpiScale))
        $glyph.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
        $glyph.Location = New-Object System.Drawing.Point(0, $ny)
        $Form.Controls.Add($glyph)
        $ny += [int](50 * $DpiScale)

        # Headline
        $mainFont = New-Object System.Drawing.Font("Segoe UI Semibold", 11, [System.Drawing.FontStyle]::Regular)
        $emptyFonts += $mainFont
        $mainLbl = New-Object System.Windows.Forms.Label
        $mainLbl.Text = "Running on AC power"
        $mainLbl.Font = $mainFont
        $mainLbl.ForeColor = $script:theme.TextPrimary
        $mainLbl.AutoSize = $false
        $mainLbl.Size = New-Object System.Drawing.Size($PopupWidth, [int](24 * $DpiScale))
        $mainLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
        $mainLbl.Location = New-Object System.Drawing.Point(0, $ny)
        $Form.Controls.Add($mainLbl)
        $ny += [int](26 * $DpiScale)

        # Subtitle
        $subLbl = New-Object System.Windows.Forms.Label
        $subLbl.Text = "No battery to monitor on this PC."
        $subLbl.Font = $labelFont
        $subLbl.ForeColor = $script:theme.TextDim
        $subLbl.AutoSize = $false
        $subLbl.Size = New-Object System.Drawing.Size(($PopupWidth - [int](40 * $DpiScale)), [int](22 * $DpiScale))
        $subLbl.TextAlign = [System.Drawing.ContentAlignment]::TopCenter
        $subLbl.Location = New-Object System.Drawing.Point([int](20 * $DpiScale), $ny)
        $Form.Controls.Add($subLbl)
        $ny += [int](26 * $DpiScale)

        # No live rows on this layout - drop any references left over from a
        # previous popup so the refresher has nothing stale to write into
        $script:popupTitleLabel = $null
        $script:popupPctLabel = $null
        $script:popupTimeLabel = $null
        $script:popupFunLabel = $null
        $script:popupSparkPanel = $null
        $script:popupPowerLabel = $null
        $script:popupPowerPanel = $null
        return @{
            TotalHeight = $ny + [int](8 * $DpiScale)
            Fonts       = @($labelFont, $heroValueFont, $titleLabel.Font) + $emptyFonts
        }
    }

    # --- Layout (DPI-aware) ---
    $heroRh = [int](24 * $DpiScale)
    $y = [int](40 * $DpiScale)

    # --- Hero percent: the number users came for, big and status-colored ---
    # (Get-HeroPercentColor darkens the palette on the light popup surface)
    $heroPctFont = New-Object System.Drawing.Font("Segoe UI Semibold", 18, [System.Drawing.FontStyle]::Bold)
    $heroPctLabel = $null
    if ($BatteryInfo.PercentExact -ge 0) {
        $heroPctLabel = New-Object System.Windows.Forms.Label
        $heroPctLabel.Text = "$([int][math]::Round($BatteryInfo.PercentExact))%"
        $heroPctLabel.Font = $heroPctFont
        $heroPctLabel.ForeColor = Get-HeroPercentColor -Status $BatteryInfo.StatusText
        $heroPctLabel.Location = New-Object System.Drawing.Point($lx, $y)
        $heroPctLabel.AutoSize = $true
        $heroPctLabel.MaximumSize = New-Object System.Drawing.Size(($PopupWidth - $lx * 2), 0)
        $Form.Controls.Add($heroPctLabel)
        $y += [int](40 * $DpiScale)
    }

    # Time - a sentence under the hero, not a labeled form row.
    # "3h 8m left — 6:42 PM" / "1h 3m to full — 5:10 PM" / "Fully charged"
    $timeText = Get-TimeSentence -BatteryInfo $BatteryInfo
    $y += [int](4 * $DpiScale)
    $timeValLabel = New-Object System.Windows.Forms.Label
    $timeValLabel.Text = $timeText
    $timeValLabel.Font = $heroValueFont
    $timeValLabel.ForeColor = $script:theme.TextPrimary
    $timeValLabel.Location = New-Object System.Drawing.Point($lx, $y)
    $timeValLabel.AutoSize = $true
    $timeValLabel.MaximumSize = New-Object System.Drawing.Size(($PopupWidth - $lx * 2), 0)
    $Form.Controls.Add($timeValLabel)
    if ($timeText -eq "Estimating...") { $script:estimatingLabel = $timeValLabel }
    $y += $heroRh

    # Power draw: "Drawing 14.2 W - cruising", and a live meter while on
    # battery. Hidden entirely when nothing reports a number, so a laptop
    # parked on AC keeps its lean popup.
    $powerFont = $null
    $powerLabel = $null
    $meterPanel = $null
    $powerText = Get-PowerSentence -BatteryInfo $BatteryInfo -Fun ([bool]$script:config.FunLines)
    if ($powerText) {
        $powerFont = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Regular)
        $powerLabel = New-Object System.Windows.Forms.Label
        $powerLabel.Text = $powerText
        $powerLabel.Font = $powerFont
        $powerLabel.ForeColor = $script:theme.TextLight
        $powerLabel.Location = New-Object System.Drawing.Point($lx, $y)
        $powerLabel.AutoSize = $true
        $powerLabel.MaximumSize = New-Object System.Drawing.Size(($PopupWidth - $lx * 2), 0)
        $Form.Controls.Add($powerLabel)
        $y += [int](20 * $DpiScale)
        if ($BatteryInfo.PowerDrawKind -eq "draw") {
            $drawStats = Get-PowerDrawStats -History $script:batteryHistory
            $meterPanel = New-PowerMeterPanel -X $lx -Y $y -Width ($PopupWidth - $lx * 2) -DpiScale $DpiScale
            $meterPanel.Tag.Watts = [double]$BatteryInfo.PowerDrawWatts
            $meterPanel.Tag.Avg = [double]$drawStats.Avg
            $meterPanel.Tag.Peak = [double]$drawStats.Peak
            $Form.Controls.Add($meterPanel)
            $y += [int](24 * $DpiScale)
        }
    }

    # A line of personality under the facts (optional - Settings toggle)
    $funFont = $null
    $funText = if ($script:config.FunLines) { Get-FunStatusLine -BatteryInfo $BatteryInfo } else { "" }
    if ($funText) {
        $funFont = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic)
        $funLabel = New-Object System.Windows.Forms.Label
        $funLabel.Text = $funText
        $funLabel.Font = $funFont
        $funLabel.ForeColor = $script:theme.TextDim
        $funLabel.Location = New-Object System.Drawing.Point($lx, $y)
        $funLabel.AutoSize = $true
        $funLabel.MaximumSize = New-Object System.Drawing.Size(($PopupWidth - $lx * 2), 0)
        $Form.Controls.Add($funLabel)
        $y += [int](18 * $DpiScale)
    }

    # Spacer before sparkline
    $y += [int](10 * $DpiScale)

    # Battery history sparkline (40px tall)
    $sparkAccent = Get-AccentColor -Percent $BatteryInfo.Percent -IsCharging $BatteryInfo.IsCharging
    $sparkPanel = New-SparklinePanel -Y $y -AccentColor $sparkAccent
    # The sparkline was the one element the DPI pass missed: a fixed 40px box
    # whose guide labels are point-sized and therefore scale, so at 200% the
    # "50%" guide, the span label and the graph line all crowded into the same
    # band.
    $sparkH = [int](40 * $DpiScale)
    $sparkPanel.Location = New-Object System.Drawing.Point($lx, $y)
    $sparkPanel.Size = New-Object System.Drawing.Size(($PopupWidth - $lx * 2), $sparkH)
    $Form.Controls.Add($sparkPanel)
    $y += $sparkH

    # Spacer after sparkline
    $y += [int](6 * $DpiScale)

    # Close hint (skip when empty — hover popup passes "")
    if ($CloseHintText) {
        $hintLabel = New-Object System.Windows.Forms.Label
        $hintLabel.Text = $CloseHintText
        $hintLabel.Font = New-Object System.Drawing.Font("Segoe UI", 7, [System.Drawing.FontStyle]::Regular)
        $hintLabel.ForeColor = $script:theme.TextMuted
        $hintLabel.Location = New-Object System.Drawing.Point($lx, $y)
        $hintLabel.AutoSize = $true
        $hintLabel.MaximumSize = New-Object System.Drawing.Size(($PopupWidth - $lx * 2), 0)
        $Form.Controls.Add($hintLabel)
        $y += [int](14 * $DpiScale)   # account for the hint's height so it doesn't clip the bottom edge
    }

    # Live-refresh references: Update-OpenPopupContent rewrites these on every
    # battery tick while a popup is open, so the numbers never go stale
    $script:popupTitleLabel = $titleLabel
    $script:popupPctLabel = $heroPctLabel
    $script:popupTimeLabel = $timeValLabel
    $script:popupFunLabel = if ($funText) { $funLabel } else { $null }
    $script:popupSparkPanel = $sparkPanel
    $script:popupPowerLabel = $powerLabel
    $script:popupPowerPanel = $meterPanel

    $fontsToDispose = @($labelFont, $heroValueFont, $heroPctFont, $titleLabel.Font)
    if ($null -ne $funFont) { $fontsToDispose += $funFont }
    if ($null -ne $powerFont) { $fontsToDispose += $powerFont }
    if ($CloseHintText) { $fontsToDispose += $hintLabel.Font }
    return @{
        TotalHeight = $y + 8
        Fonts       = $fontsToDispose
    }
}

# Live notification cards, tracked so simultaneous cards stack upward instead
# of rendering on top of each other. Pruned of closed cards at each Show.
$script:openNotifCards = New-Object System.Collections.ArrayList
# Where the current stack of cards rests (see Resolve-NotificationStackBottom)
$script:notifStackBottom = $null

function Get-NotificationStackBottom {
    [OutputType([int])]
    param(
        [System.Drawing.Rectangle]$WorkingArea,
        [int]$CardWidth,
        [int]$CardHeight,
        # The pill's bounds; Empty when it is hidden (or not created yet)
        [System.Drawing.Rectangle]$Pill = [System.Drawing.Rectangle]::Empty,
        [int]$Gap = 8
    )
    # Where the stack of cards rests - the bottom edge of the lowest card.
    # Normally 20px above the bottom of the screen, bottom-right. That is
    # also where the pill rests by default, so a 10-second battery warning
    # sat on top of the very reading it was warning about. If the lowest
    # card would cover the pill, the stack starts just above it instead.
    $bottom = $WorkingArea.Bottom - 20
    if ($Pill.IsEmpty) { return $bottom }
    $card = New-Object System.Drawing.Rectangle(($WorkingArea.Right - $CardWidth - 10), ($bottom - $CardHeight), $CardWidth, $CardHeight)
    $padded = New-Object System.Drawing.Rectangle(($Pill.X - $Gap), ($Pill.Y - $Gap), ($Pill.Width + 2 * $Gap), ($Pill.Height + 2 * $Gap))
    if (-not $card.IntersectsWith($padded)) { return $bottom }
    $above = $Pill.Top - $Gap
    # No room above a pill near the top of the screen: keep the corner
    if (($above - $CardHeight) -lt ($WorkingArea.Top + 8)) { return $bottom }
    return $above
}

function Resolve-NotificationStackBottom {
    [OutputType([int])]
    param(
        [bool]$StackWasEmpty,
        [AllowNull()][Nullable[int]]$Held,
        [int]$Fresh
    )
    # One base per stack. A new stack takes the fresh base; a card joining a
    # live stack keeps the base the stack started with. Recomputed per card,
    # two bases mixed in one stack whenever the pill hid or moved while a
    # lifted card was up - Hide Pill shows a card of its own - and the new
    # card overlapped the older one by 41px (its title included).
    if ($StackWasEmpty -or $null -eq $Held) { return $Fresh }
    return [int]$Held
}

function Show-BatteryNotification {
    [OutputType([void])]
    param(
        [string]$Message,
        [string]$SubMessage,
        # Accent tints the left bar, border, and title. Default red suits the
        # battery warnings; pass a calmer color for informational cards.
        [System.Drawing.Color]$Accent = [System.Drawing.Color]::FromArgb(255, 70, 70),
        # Warnings deserve the long default; informational cards should pass
        # something shorter and get out of the way.
        [int]$HoldSeconds = 10,
        # Optional: a link a click on the card opens (the update card). A click
        # still dismisses the card either way.
        [string]$ClickUrl = ''
    )
    # Custom dark-themed notification card — slides in from bottom-right, auto-dismiss 10s
    $gDs = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
    $nDs = $gDs.DpiX / 96.0
    $gDs.Dispose()
    $nW = [int](320 * $nDs); $nH = [int](100 * $nDs)

    # NoActivateForm: a card must never steal focus - see the class comment
    $notif = New-Object NoActivateForm
    # Manual, or Windows ignores the Location set below and drops the card
    # at its default cascade spot: every card (low-battery warnings
    # included) appeared near the LEFT edge, not bottom-right (measured
    # X=228 vs 2390), and only Top is animated afterwards to correct it.
    $notif.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $notif.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $notif.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $notif.Size = New-Object System.Drawing.Size($nW, $nH)
    $notif.TopMost = $true
    $notif.ShowInTaskbar = $false
    $notif.BackColor = $script:theme.PopupBg
    $notif.Opacity = 0
    Enable-DoubleBuffering -Form $notif

    # NOTE: no Escape-to-dismiss. A card is a NoActivateForm - it deliberately
    # never takes keyboard focus, because taking focus closed whatever dialog
    # the user had open. No focus means no key events, so a KeyDown handler
    # here would be dead code pretending to be a feature. Dismissal is by
    # click (anywhere on the card) or by its own auto-dismiss timer.

    # Position on same screen as pill (fallback to primary)
    if ($null -ne $script:floatingBar -and -not $script:floatingBar.IsDisposed) {
        $screen = [System.Windows.Forms.Screen]::FromPoint($script:floatingBar.Location).WorkingArea
    } else {
        $screen = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    }
    # Stack above any cards already on screen (prune the closed ones first)
    for ($ni = $script:openNotifCards.Count - 1; $ni -ge 0; $ni--) {
        $oc = $script:openNotifCards[$ni]
        if ($null -eq $oc -or $oc.IsDisposed -or -not $oc.Visible) { $script:openNotifCards.RemoveAt($ni) }
    }
    # Take the lowest FREE slot, not the count. Slots are fixed positions up
    # the screen and a card holds its slot for life (its slide target is
    # frozen at creation), so deriving the slot from the count collided
    # whenever a LOWER card died before a higher one: the count collapsed and
    # the next card was drawn straight on top of a live one. Dismissing a
    # bottom card by clicking it did the same.
    $usedSlots = @{}
    foreach ($oc in $script:openNotifCards) {
        if ($null -ne $oc -and $null -ne $oc.Tag) { $usedSlots[[int]$oc.Tag] = $true }
    }
    $slot = 0
    while ($usedSlots.ContainsKey($slot)) { $slot++ }
    $notif.Tag = $slot
    $stackOffset = $slot * ($nH + 8)
    $stackWasEmpty = ($script:openNotifCards.Count -eq 0)
    $script:openNotifCards.Add($notif) | Out-Null

    $notif.Location = New-Object System.Drawing.Point(($screen.Right - $nW - 10), ($screen.Bottom - 10))

    # Native rounded corners + shadow (Region-clip fallback on Win10)
    Set-NativeRoundedCorners -Form $notif -FallbackRadius 10

    # Closure captures $Accent per-card (Add_* handlers resolve at fire time)
    $notif.Add_Paint({
            param($sender, $e)
            $ng = $e.Graphics
            $ng.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $ng.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
            # Accent bar on left
            $accentBrush = New-Object System.Drawing.SolidBrush($Accent)
            $ng.FillRectangle($accentBrush, 0, 0, 4, $sender.Height)
            $accentBrush.Dispose()
            # Border
            $br = 10; $bd = $br * 2
            $brW = $sender.Width - 2; $brH = $sender.Height - 2
            $bPath = New-RoundedRectPath -Right $brW -Bottom $brH -Diameter $bd
            $bPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(80, $Accent.R, $Accent.G, $Accent.B), 1)
            $ng.DrawPath($bPen, $bPath)
            $bPen.Dispose(); $bPath.Dispose()
        }.GetNewClosure())

    # Title
    $nPad = [int](16 * $nDs)
    $nTitle = New-Object System.Windows.Forms.Label
    $nTitle.Text = $Message
    $nTitle.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 9.5, [System.Drawing.FontStyle]::Bold)
    # Title tint: lighten the accent on the dark card, darken it on the light
    # one - either way it stays readable against the card surface
    $nTitle.ForeColor = if ($script:theme.IsDark) {
        [System.Drawing.Color]::FromArgb(
            [math]::Min(255, $Accent.R + 30), [math]::Min(255, $Accent.G + 30), [math]::Min(255, $Accent.B + 30))
    } else {
        [System.Drawing.Color]::FromArgb(
            [int]($Accent.R * 0.62), [int]($Accent.G * 0.62), [int]($Accent.B * 0.62))
    }
    $nTitle.Location = New-Object System.Drawing.Point($nPad, $nPad)
    $nTitle.AutoSize = $true
    $nTitle.MaximumSize = New-Object System.Drawing.Size(($nW - $nPad * 2), 0)
    $notif.Controls.Add($nTitle)

    # Sub-message
    $nSub = New-Object System.Windows.Forms.Label
    $nSub.Text = $SubMessage
    $nSub.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Regular)
    $nSub.ForeColor = $script:theme.TextLight  # card follows the theme since the parity pass
    $nSub.Location = New-Object System.Drawing.Point($nPad, [int](48 * $nDs))
    $nSub.AutoSize = $true
    $nSub.MaximumSize = New-Object System.Drawing.Size(($nW - $nPad * 2), 0)
    $notif.Controls.Add($nSub)

    $notif.Show()

    # Per-notification animation state, captured into every handler with
    # GetNewClosure(). CRITICAL: Add_* scriptblocks resolve variables at FIRE
    # time - after this function returns, its locals are gone, so without the
    # closures the tick handler saw $notif/$notifTimer as $null, threw every
    # 16ms, and the card stayed at Opacity 0 forever (notifications were
    # invisible). The per-card hashtable also lets two live cards animate
    # independently instead of fighting over shared script-scope state.
    # Slide in over a short rise just below the resting slot (a stacked card
    # rising from the true screen bottom would cross the cards under it).
    # Clamped so a tall stack can never push a card off the top of the screen.
    # The stack starts above the pill when it would otherwise cover it -
    # decided once per stack (see Resolve-NotificationStackBottom).
    $pillRect = [System.Drawing.Rectangle]::Empty
    if ($null -ne $script:floatingBar -and -not $script:floatingBar.IsDisposed -and $script:floatingBar.Visible) {
        $pillRect = $script:floatingBar.Bounds
    }
    $freshBottom = Get-NotificationStackBottom -WorkingArea $screen -CardWidth $nW -CardHeight $nH -Pill $pillRect
    $stackBottom = Resolve-NotificationStackBottom -StackWasEmpty $stackWasEmpty -Held $script:notifStackBottom -Fresh $freshBottom
    $script:notifStackBottom = $stackBottom
    $slideTarget = [math]::Max($screen.Top + 8, $stackBottom - $nH - $stackOffset)
    $notif.Top = $slideTarget + 18
    $nState = @{
        Phase       = "in"      # "in", "hold", "out"
        AnimStart   = Get-Date
        HoldStart   = $null
        Hold        = [math]::Max(2, $HoldSeconds)
        SlideStart  = $notif.Top
        SlideTarget = $slideTarget
        Fonts       = @($nTitle.Font, $nSub.Font)
    }

    # Dismisser: click anywhere on the card (no Escape - see above). A card
    # with a link opens it on that click, once: a double-click or a second
    # click on a fading card must not open the browser twice. .NET's
    # Process.Start rather than Open-ExternalLink: this is a closure, and a
    # closure cannot see the script's functions or $script: state (see the
    # GetNewClosure gotcha).
    $dismissClick = {
        if ($nState.Phase -eq "out") { return }
        $nState.Phase = "out"
        if ($ClickUrl) {
            try { [void][System.Diagnostics.Process]::Start($ClickUrl) } catch {}
        }
    }.GetNewClosure()
    $notif.Add_Click($dismissClick)
    $nTitle.Add_Click($dismissClick)
    $nSub.Add_Click($dismissClick)
    if ($ClickUrl) {
        foreach ($cc in @($notif, $nTitle, $nSub)) { $cc.Cursor = [System.Windows.Forms.Cursors]::Hand }
    }

    # Slide-in with cubic ease-out, hold 10s, fade out
    $notifTimer = New-Object System.Windows.Forms.Timer
    $notifTimer.Interval = 16
    $notifTimer.Add_Tick({
            if ($null -eq $notif -or $notif.IsDisposed) { $notifTimer.Stop(); $notifTimer.Dispose(); return }
            if ($nState.Phase -eq "in") {
                $elapsed = ((Get-Date) - $nState.AnimStart).TotalMilliseconds
                $t = [math]::Min(1.0, $elapsed / 300.0)
                # Cubic ease-out: 1 - (1 - t)^3
                $eased = 1.0 - [math]::Pow(1.0 - $t, 3)
                $notif.Opacity = $eased
                $notif.Top = [int]($nState.SlideStart + ($nState.SlideTarget - $nState.SlideStart) * $eased)
                if ($t -ge 1.0) {
                    $notif.Opacity = 1.0
                    $notif.Top = $nState.SlideTarget
                    $nState.Phase = "hold"
                    $nState.HoldStart = Get-Date
                }
            } elseif ($nState.Phase -eq "hold") {
                if (((Get-Date) - $nState.HoldStart).TotalSeconds -ge $nState.Hold) {
                    $nState.Phase = "out"
                }
            } elseif ($nState.Phase -eq "out") {
                $notif.Opacity -= 0.06
                if ($notif.Opacity -le 0) {
                    $notifTimer.Stop(); $notifTimer.Dispose()
                    foreach ($nf in $nState.Fonts) { if ($null -ne $nf) { $nf.Dispose() } }
                    $notif.Close(); $notif.Dispose()
                }
            }
        }.GetNewClosure())
    $notifTimer.Start()
}

function Get-PillText {
    [OutputType([hashtable])]
    param(
        [hashtable]$BatteryInfo,
        [string]$DisplayMode
    )
    # The words on the pill, for a reading and a display mode.
    # Returns @{ Primary; Secondary } - Secondary is "" for single-line modes.
    $timeStr = ""
    $pctStr = ""
    # The percent string is derived ONCE, from the actual reading, for every
    # state. It used to be hardcoded to "100%" in the fully-charged branch,
    # which is wrong on two real readings:
    #   - a laptop with a firmware charge cap (ThinkPad/Dell/ASUS 60% modes)
    #     reports WMI BatteryStatus 3 "Fully Charged" AT 60%, so the pill said
    #     100% while the tray tooltip on the same tick said "60% - Fully
    #     Charged" and the tray icon drew a 60% fill;
    #   - an unreadable percent (-1) with status 3 printed "100%" invented out
    #     of no data, bypassing the "--" guard the other branches apply.
    $pctStr = if ($BatteryInfo.Percent -ge 0) { "$($BatteryInfo.Percent)%" } else { "--" }
    if ($BatteryInfo.NoBattery) {
        # Desktop / no battery: show "AC" rather than a dead "N/A"
        $timeStr = "AC"
        $pctStr = "AC"
    } elseif ($BatteryInfo.IsFullyCharged) {
        $timeStr = "Full"
    } elseif ($BatteryInfo.TimeMinutes -gt 0) {
        $timeStr = Format-Duration -Minutes $BatteryInfo.TimeMinutes
    } else {
        # Time not computed yet — fall back to the (real) percent instead of dead dashes
        $timeStr = $pctStr
    }

    switch ($DisplayMode) {
        "percent" {
            return @{ Primary = $pctStr; Secondary = "" }
        }
        "power" {
            # Live system draw: "14 W" on battery, "+45 W" flowing into the
            # pack while charging. With nothing to measure the pill still says
            # something true - "AC" when the wall is feeding an unmetered
            # machine (plugged in and idle, or no battery at all), otherwise
            # the percent: the same fallback the time mode uses for a missing
            # estimate, so the pill never shows dead dashes.
            $powerStr = Get-PowerText -Watts $BatteryInfo.PowerDrawWatts -Kind $BatteryInfo.PowerDrawKind -Decimals 0
            if (-not $powerStr) {
                $powerStr = if ($BatteryInfo.NoBattery -or $BatteryInfo.IsPluggedIn) { "AC" } else { $pctStr }
            }
            return @{ Primary = $powerStr; Secondary = "" }
        }
        "both" {
            # No battery: both lines would read "AC"/"AC" - show it once
            return @{
                Primary   = $pctStr
                Secondary = if ($BatteryInfo.NoBattery) { "" } else { $timeStr }
            }
        }
        default {
            # "time" mode (default)
            return @{ Primary = $timeStr; Secondary = "" }
        }
    }
}

function Get-PowerWatch {
    [OutputType([hashtable])]
    param(
        # The previous tick's result; $null on the first reading
        [AllowNull()][hashtable]$Previous,
        [hashtable]$BatteryInfo,
        [datetime]$Now,
        # A longer silence than this between refreshes means the PC was asleep
        [double]$MaxGapSeconds = 30
    )
    # What one reading can't say: whether a cable change or a drain has LASTED.
    #
    # A "run" is an unbroken stretch on one side of the cable. A warning cycle
    # starts with a run that outlasts a loose cable (30s) on the other side
    # from the last one that did - so replugging mid-wiggle is still the same
    # cycle. Runs are numbered, not compared by time: a clock set back must
    # not make every card look unshown.
    #
    # Elapsed times take Abs for the same reason: a clock set back an hour
    # must not hold the warnings off for an hour.
    $plugged = [bool]$BatteryInfo.IsPluggedIn
    $pct = [int]$BatteryInfo.Percent
    if ($null -eq $Previous) {
        $watch = @{
            Plugged = $plugged; Run = 0; RunSince = $Now
            SettledPlugged = $plugged; CycleRun = 0
            DrainSince = $null; LastPercent = $pct; HighPercent = $pct
            JustWoke = $false
        }
    } else {
        $watch = $Previous.Clone()
        # Asleep, nobody was watching: a drain has to prove itself again from
        # here, in time and in charge lost. Read off the gap, not the resume
        # event, which can arrive after the first refresh. RunSince stays: a
        # night on the charger does end the warning cycle.
        # The refresh after that one starts over too: the battery is read in the
        # background, so the first answer after waking dates from before sleep.
        $slept = [math]::Abs(($Now - $watch.SeenAt).TotalSeconds) -gt $MaxGapSeconds
        if ($slept -or $watch.JustWoke) {
            $watch.DrainSince = $null
            $watch.LastPercent = -1
        }
        $watch.JustWoke = $slept
        # Before the switch below, so a long run still counts when it ends
        if ($watch.Plugged -ne $watch.SettledPlugged -and
            [math]::Abs(($Now - $watch.RunSince).TotalSeconds) -ge 30) {
            $watch.SettledPlugged = $watch.Plugged
            $watch.CycleRun = $watch.Run
        }
        if ($plugged -ne $watch.Plugged) {
            $watch.Plugged = $plugged
            $watch.Run++
            $watch.RunSince = $Now
            $watch.DrainSince = $null
            $watch.LastPercent = $pct
            $watch.HighPercent = $pct
        }
    }

    # HighPercent is the level the battery last climbed to in this run, so
    # HighPercent - Percent is how far it has fallen since. -1 = no reading.
    if ($pct -ge 0) {
        if ($watch.LastPercent -lt 0 -or $pct -gt $watch.LastPercent) { $watch.HighPercent = $pct }
        $watch.LastPercent = $pct
    }

    $draining = -not $BatteryInfo.IsCharging -and -not $BatteryInfo.IsFullyCharged -and $BatteryInfo.DischargeRate -gt 0
    if (-not $draining) {
        $watch.DrainSince = $null
    } elseif ($null -eq $watch.DrainSince) {
        $watch.DrainSince = $Now
    }
    $watch.SeenAt = $Now
    return $watch
}

function Test-BatteryRunningDown {
    [OutputType([bool])]
    param([hashtable]$BatteryInfo, [hashtable]$Watch, [datetime]$Now)
    # Should the low-battery warnings be on duty? Unplugged: yes. Plugged in:
    # only when the pack is draining anyway - "plugged in" comes from the
    # power line alone, and an underpowered charger or dock under load holds
    # it Online all the way down to 0%.
    if ($BatteryInfo.IsCharging -or $BatteryInfo.IsFullyCharged) { return $false }
    if (-not $BatteryInfo.IsPluggedIn) { return $true }
    if ($null -eq $Watch.DrainSince) { return $false }
    # One draining reading on the cable proves nothing: the rate lags the
    # plug (WMI polls behind .NET, and firmware takes a while to start
    # charging), and a healthy charge can blip. So nothing counts in the first
    # minute, and then the drain must either have lasted a minute or have cost
    # 2 points of charge - a weak charger that keeps flickering to "charging"
    # never drains for an unbroken minute, but its level still falls.
    if ([math]::Abs(($Now - $Watch.RunSince).TotalSeconds) -lt 60) { return $false }
    if ([math]::Abs(($Now - $Watch.DrainSince).TotalSeconds) -ge 60) { return $true }
    return ($BatteryInfo.Percent -ge 0 -and ($Watch.HighPercent - $BatteryInfo.Percent) -ge 2)
}

function Update-FloatingBar {
    [OutputType([void])]
    param([hashtable]$BatteryInfo, [datetime]$Now = (Get-Date))

    if ($null -eq $script:floatingBar -or $script:floatingBar.IsDisposed) { return }

    $pillText = Get-PillText -BatteryInfo $BatteryInfo -DisplayMode ([string]$script:config.DisplayMode)
    $script:barDisplayText = $pillText.Primary
    $script:barDisplayText2 = $pillText.Secondary

    # Text crossfade: a changed value fades back in (skip while the intro
    # sweep owns the pill, and skip entirely when animations are off)
    if ($script:animOK -and $script:barDisplayText -ne $script:prevDisplayText -and $script:prevDisplayText -ne "") {
        $script:textFadeAlpha = 80
    }
    $script:prevDisplayText = $script:barDisplayText

    # Update battery percent and charging state for the mini icon
    $script:barDisplayPercent = $BatteryInfo.Percent
    if (-not $script:animOK -or $null -eq $script:lastBatteryInfo) {
        # No animations, or the very first reading: the painted level tracks
        # the raw value directly (never glide up from the placeholder 50)
        $script:displayedFillPct = [double]$BatteryInfo.Percent
    }
    $script:barIsCharging = $BatteryInfo.IsCharging

    # Smooth pulse transition: reset alpha when charging starts
    if ($BatteryInfo.IsCharging -and -not $script:wasChargingLastUpdate) {
        $script:pulseAlpha = 105
    }
    $script:wasChargingLastUpdate = $BatteryInfo.IsCharging
    Update-PulseTimerState

    # Accent color — smooth lerp toward target (30% per tick ≈ 15s to converge)
    $script:targetAccentColor = Get-AccentColor -Percent $BatteryInfo.Percent -IsCharging $BatteryInfo.IsCharging
    $lerpFactor = 0.30
    $curR = $script:currentDisplayColor.R + ($script:targetAccentColor.R - $script:currentDisplayColor.R) * $lerpFactor
    $curG = $script:currentDisplayColor.G + ($script:targetAccentColor.G - $script:currentDisplayColor.G) * $lerpFactor
    $curB = $script:currentDisplayColor.B + ($script:targetAccentColor.B - $script:currentDisplayColor.B) * $lerpFactor
    $script:currentDisplayColor = [System.Drawing.Color]::FromArgb([int]$curR, [int]$curG, [int]$curB)
    $script:barAccentColor = $script:currentDisplayColor

    # Plug/unplug flash — detect AC state change
    if ($null -ne $script:lastPluggedState -and $script:lastPluggedState -ne $BatteryInfo.IsPluggedIn) {
        if ($script:animOK) { $script:flashAlpha = 180 }  # Start flash (decorative)
        if ($BatteryInfo.IsPluggedIn -and -not $BatteryInfo.NoBattery) {
            # Plug-in moment: the bolt pop + flash carry the "yes, it's
            # charging" feedback. The card is deferred (below) until the first
            # real time-to-full estimate exists - at the plug moment the EMA
            # hysteresis means there is nothing useful to say yet, and a card
            # reading just "Battery charging" is noise.
            if ($script:animOK) { $script:boltPopStart = Get-Date }
            if (-not $BatteryInfo.IsFullyCharged) { $script:plugCardPending = Get-Date }
        }
        Update-PulseTimerState
    }
    $script:lastPluggedState = $BatteryInfo.IsPluggedIn

    # Deferred plug-in card: fires once, with a real answer ("Full by 3:45 PM"),
    # or not at all if no estimate lands within 45s
    if ($null -ne $script:plugCardPending) {
        if (-not $BatteryInfo.IsPluggedIn -or $BatteryInfo.IsFullyCharged) {
            $script:plugCardPending = $null
        } elseif ($BatteryInfo.IsCharging -and $BatteryInfo.TimeMinutes -gt 0 -and $BatteryInfo.ETA) {
            $script:plugCardPending = $null
            Show-BatteryNotification -Message "Charging" -SubMessage "Full by $($BatteryInfo.ETA)" `
                -Accent ([System.Drawing.Color]::FromArgb(255, 200, 0)) -HoldSeconds 5
        } elseif (((Get-Date) - $script:plugCardPending).TotalSeconds -gt 45) {
            $script:plugCardPending = $null
        }
    }

    # Full-charge moment: one shimmer sweep + a card, once per plug session.
    # Requires a PREVIOUS reading (no celebration when the app merely launches
    # on an already-full battery).
    if ($BatteryInfo.IsFullyCharged -and $BatteryInfo.IsPluggedIn -and
        -not $script:wasFullyCharged -and $null -ne $script:lastBatteryInfo -and
        -not $script:fullChargeShown) {
        $script:fullChargeShown = $true
        if ($script:animOK) { $script:shimmerStart = Get-Date; Update-PulseTimerState }
        Show-BatteryNotification -Message "Fully charged" -SubMessage (Get-FullChargeDetail -Percent $BatteryInfo.Percent) `
            -Accent ([System.Drawing.Color]::FromArgb(45, 212, 100)) -HoldSeconds 6
    }
    $script:wasFullyCharged = $BatteryInfo.IsFullyCharged
    if (-not $BatteryInfo.IsPluggedIn) { $script:fullChargeShown = $false }

    # Low battery warning logic — show once per threshold per warning cycle.
    # A card that fired before the current cycle began is ready to fire again.
    $script:powerWatch = Get-PowerWatch -Previous $script:powerWatch -BatteryInfo $BatteryInfo -Now $Now `
        -MaxGapSeconds ([math]::Max(30, 3 * $script:config.RefreshInterval / 1000))
    if ($script:lowBatCardRun10 -lt $script:powerWatch.CycleRun) { $script:lowBatCardRun10 = -1 }
    if ($script:lowBatCardRun5 -lt $script:powerWatch.CycleRun) { $script:lowBatCardRun5 = -1 }
    # Within a cycle a card re-arms only once the charge has climbed clear
    # of its threshold: a charger near break-even flips between charging
    # and draining every few seconds, and would otherwise repeat the card
    # on every flip. On battery too: a laptop charged and unplugged while it
    # slept wakes up full without the cable ever having been seen.
    if ($BatteryInfo.Percent -gt 12) { $script:lowBatCardRun10 = -1 }
    if ($BatteryInfo.Percent -gt 7) { $script:lowBatCardRun5 = -1 }
    if (-not (Test-BatteryRunningDown -BatteryInfo $BatteryInfo -Watch $script:powerWatch -Now $Now)) {
        $script:lowBatPulseActive = $false
        $script:lowBatBorderAlpha = 0
        if ($script:lowBatOpacityPulse) {
            # Restore configured opacity - the oscillation may have left it mid-swing
            $script:lowBatOpacityPulse = $false
            $script:floatingBar.Opacity = $script:config.Opacity
        }
    } elseif ($BatteryInfo.Percent -lt 0) {
        # No source gave a percent this tick. That is not "the battery is at 0",
        # so it must not raise an alarm - and it must not silently HOLD one
        # either: every band below is a `-le`/`-gt` test that -1 falls through,
        # so a pill already pulsing red kept pulsing (and oscillating its
        # opacity) for as long as the reading stayed unavailable.
        $script:lowBatPulseActive = $false
        $script:lowBatBorderAlpha = 0
        if ($script:lowBatOpacityPulse) {
            $script:lowBatOpacityPulse = $false
            $script:floatingBar.Opacity = $script:config.Opacity
        }
    } else {
        $pct = $BatteryInfo.Percent
        if ($pct -gt 15) {
            # Recovered above the warning band (e.g. percent bounced 15<->16):
            # clear the pulse state or the red border/opacity swing sticks forever
            $script:lowBatPulseActive = $false
            $script:lowBatBorderAlpha = 0
            if ($script:lowBatOpacityPulse) {
                $script:lowBatOpacityPulse = $false
                $script:floatingBar.Opacity = $script:config.Opacity
            }
        }
        # 15% — pulsing red border
        if ($pct -le 15 -and $pct -gt 10) {
            $script:lowBatPulseActive = $true
            $script:lowBatOpacityPulse = $false
        }
        # 10% — opacity oscillation + border pulse
        if ($pct -le 10 -and $pct -gt 5) {
            $script:lowBatPulseActive = $true
            $script:lowBatOpacityPulse = $true
            if ($script:lowBatCardRun10 -lt 0) {
                $script:lowBatCardRun10 = $script:powerWatch.Run
                $advice = if ($BatteryInfo.IsPluggedIn) { "Your charger isn't keeping up" } else { "Connect charger soon" }
                Show-BatteryNotification -Message "Low Battery - $pct%" -SubMessage $advice
            }
        }
        # 5% and below — critical notification. `-ge 0`, not `-gt 0`: a battery
        # reporting a hard 0% fell through EVERY band, so the one moment the
        # user most needs the critical card was the one moment it never fired.
        # (-1 "no reading" is handled by the branch above, not here.)
        if ($pct -le 5 -and $pct -ge 0) {
            $script:lowBatPulseActive = $true
            $script:lowBatOpacityPulse = $true
            if ($script:lowBatCardRun5 -lt 0) {
                $script:lowBatCardRun5 = $script:powerWatch.Run
                $timeLeft = if ($BatteryInfo.IsPluggedIn) { "Your charger isn't keeping up" }
                elseif ($BatteryInfo.TimeMinutes -gt 0) { "$($BatteryInfo.TimeMinutes) min remaining" } else { "Very low battery" }
                Show-BatteryNotification -Message "Critical Battery - $pct%" -SubMessage $timeLeft
            }
        }
    }

    # With animations off, the low-battery warning still has to be VISIBLE -
    # it is a warning, not decoration. The pulse timer will not be running to
    # animate the border alpha, so pin it at a solid value and make sure the
    # opacity oscillation never leaves the pill part-faded.
    if (-not $script:animOK) {
        if ($null -ne $script:lowBatPulseActive -and $script:lowBatPulseActive) {
            $script:lowBatBorderAlpha = 210
        } else {
            $script:lowBatBorderAlpha = 0
        }
        if ($script:lowBatOpacityPulse) {
            $script:lowBatOpacityPulse = $false
            $script:floatingBar.Opacity = $script:config.Opacity
        }
    }

    # Trigger repaint
    $script:floatingBar.Invalidate()
}

