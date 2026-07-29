param(
    [int]$MaxPages = 80,
    [int]$StartDelaySec = 3,
    [int]$ClickDelayMs = 150,
    [int]$PageSettleMs = 500,
    [double]$ScrollAmount = -1.8,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

Add-Type @"
using System;
using System.Runtime.InteropServices;

public static class MouseNative {
    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int X, int Y);

    [DllImport("user32.dll")]
    public static extern void mouse_event(uint dwFlags, uint dx, uint dy, int dwData, UIntPtr dwExtraInfo);

    [DllImport("user32.dll")]
    public static extern short GetAsyncKeyState(int vKey);
}
"@

$MOUSEEVENTF_LEFTDOWN = 0x0002
$MOUSEEVENTF_LEFTUP = 0x0004
$MOUSEEVENTF_WHEEL = 0x0800
$VK_RETURN = 0x0D

# Layout ratios are based on the 1920x1080 CS2 armory selection screenshot.
# First pass clicks all 5 visible rows. After each scroll only row 5 is clicked.
$Layout = @{
    TileLeftRatio = 72.0 / 1920.0
    TileTopRatio = 124.0 / 1080.0
    ColStepRatio = 192.0 / 1920.0
    RowStepRatio = 190.0 / 1080.0
    TileWidthRatio = 167.0 / 1920.0
    TileHeightRatio = 126.0 / 1080.0
    Columns = 9
    Rows = 5
}

function New-ScreenShot {
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
    $graphics.Dispose()
    return $bitmap
}

function Get-GridSlots {
    param([int]$Width, [int]$Height)

    $slots = @()
    for ($row = 0; $row -lt $Layout.Rows; $row++) {
        for ($col = 0; $col -lt $Layout.Columns; $col++) {
            $left = [int][Math]::Round(($Layout.TileLeftRatio + $Layout.ColStepRatio * $col) * $Width)
            $top = [int][Math]::Round(($Layout.TileTopRatio + $Layout.RowStepRatio * $row) * $Height)
            $tileWidth = [int][Math]::Round($Layout.TileWidthRatio * $Width)
            $tileHeight = [int][Math]::Round($Layout.TileHeightRatio * $Height)

            $slots += [pscustomobject]@{
                Col = $col
                Row = $row
                CenterX = $left + [int]($tileWidth * 0.50)
                CenterY = $top + [int]($tileHeight * 0.55)
                CheckLeft = $left
                CheckTop = $top
                CheckSize = [Math]::Max(24, [int]($tileWidth * 0.26))
            }
        }
    }
    return $slots
}

function Test-SelectedCheck {
    param(
        [System.Drawing.Bitmap]$Bitmap,
        [pscustomobject]$Slot
    )

    $greenPixels = 0
    $sampled = 0
    $maxX = [Math]::Min($Bitmap.Width - 1, $Slot.CheckLeft + $Slot.CheckSize)
    $maxY = [Math]::Min($Bitmap.Height - 1, $Slot.CheckTop + $Slot.CheckSize)

    for ($y = $Slot.CheckTop; $y -le $maxY; $y += 2) {
        for ($x = $Slot.CheckLeft; $x -le $maxX; $x += 2) {
            $color = $Bitmap.GetPixel($x, $y)
            $sampled++
            if ($color.G -gt 120 -and $color.R -lt 90 -and $color.B -lt 170 -and ($color.G - $color.R) -gt 60) {
                $greenPixels++
            }
        }
    }

    return ($sampled -gt 0 -and ($greenPixels / $sampled) -gt 0.035)
}

function Get-PageFingerprint {
    param([System.Drawing.Bitmap]$Bitmap)

    $parts = New-Object System.Collections.Generic.List[string]
    $width = $Bitmap.Width
    $height = $Bitmap.Height

    foreach ($ratio in @(0.28, 0.45, 0.62, 0.79, 0.92)) {
        $y = [int]($height * $ratio)
        foreach ($xRatio in @(0.12, 0.30, 0.48, 0.66, 0.84, 0.965)) {
            $x = [int]($width * $xRatio)
            $c = $Bitmap.GetPixel($x, $y)
            $parts.Add("$($c.R),$($c.G),$($c.B)")
        }
    }

    return ($parts -join "|")
}

function Invoke-Click {
    param([int]$X, [int]$Y)

    [MouseNative]::SetCursorPos($X, $Y) | Out-Null
    Start-Sleep -Milliseconds 35
    if (-not $DryRun) {
        [MouseNative]::mouse_event($MOUSEEVENTF_LEFTDOWN, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 35
        [MouseNative]::mouse_event($MOUSEEVENTF_LEFTUP, 0, 0, 0, [UIntPtr]::Zero)
    }
}

function Invoke-Scroll {
    param([double]$Amount)

    if (-not $DryRun) {
        [MouseNative]::mouse_event($MOUSEEVENTF_WHEEL, 0, 0, [int][Math]::Round($Amount * 120), [UIntPtr]::Zero)
    }
}

function Test-StopRequested {
    return (([MouseNative]::GetAsyncKeyState($VK_RETURN) -band 0x8000) -ne 0)
}

function Read-ConfigValue {
    param(
        [string]$Path,
        [string]$Key,
        [string]$DefaultValue
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return $DefaultValue
    }

    foreach ($line in Get-Content -LiteralPath $Path) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -eq 0 -or $trimmed.StartsWith("#") -or $trimmed.StartsWith(";")) {
            continue
        }

        $parts = $trimmed.Split("=", 2)
        if ($parts.Count -eq 2 -and $parts[0].Trim() -eq $Key) {
            return $parts[1].Trim()
        }
    }

    return $DefaultValue
}

function Read-DoubleConfig {
    param(
        [string]$Path,
        [string]$Key,
        [double]$DefaultValue
    )

    $rawValue = Read-ConfigValue -Path $Path -Key $Key -DefaultValue ([string]$DefaultValue)
    $parsed = 0.0
    if ([double]::TryParse($rawValue, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
        return $parsed
    }

    Write-Host "Invalid config value for ${Key}: $rawValue. Using default: $DefaultValue"
    return $DefaultValue
}
$ConfigPath = Join-Path $PSScriptRoot "config.ini"
$ScrollAmount = Read-DoubleConfig -Path $ConfigPath -Key "ScrollAmount" -DefaultValue $ScrollAmount
Write-Host "CS2 armory scroll-bottom auto select. DryRun=$DryRun"
Write-Host "ScrollAmount=$ScrollAmount"
Write-Host "Starting in $StartDelaySec seconds. Switch to the CS2 item selection screen. Press Enter to stop."
Start-Sleep -Seconds $StartDelaySec

$clicked = 0
$samePageCount = 0
$lastFingerprint = $null

for ($page = 1; $page -le $MaxPages; $page++) {
    if (Test-StopRequested) {
        Write-Host "Stopped by Enter before page $page. New selections: $clicked"
        break
    }

    $bitmap = New-ScreenShot
    try {
        $fingerprint = Get-PageFingerprint -Bitmap $bitmap
        if ($lastFingerprint -ne $null -and $fingerprint -eq $lastFingerprint) {
            $samePageCount++
        } else {
            $samePageCount = 0
        }

        if ($samePageCount -ge 2) {
            Write-Host "Page did not change after scrolling. Treating as bottom reached. New selections: $clicked"
            break
        }

        $lastFingerprint = $fingerprint
        $slots = Get-GridSlots -Width $bitmap.Width -Height $bitmap.Height
        if ($page -gt 1) {
            $bottomRow = $Layout.Rows - 1
            $slots = @($slots | Where-Object { $_.Row -eq $bottomRow })
        }
        $pageClicks = 0

        foreach ($slot in $slots) {
            if (Test-StopRequested) {
                Write-Host "Stopped by Enter. New selections: $clicked"
                break
            }

            if (Test-SelectedCheck -Bitmap $bitmap -Slot $slot) {
                continue
            }

            Write-Host ("Page {0}: click row={1} col={2} x={3} y={4}" -f $page, ($slot.Row + 1), ($slot.Col + 1), $slot.CenterX, $slot.CenterY)
            Invoke-Click -X $slot.CenterX -Y $slot.CenterY
            $clicked++
            $pageClicks++
            Start-Sleep -Milliseconds $ClickDelayMs
        }

        if (Test-StopRequested) {
            break
        }

        Write-Host "Page $page done. New selections on page: $pageClicks. Scrolling down one step."
        Invoke-Scroll -Amount $ScrollAmount
        Start-Sleep -Milliseconds $PageSettleMs
    }
    finally {
        $bitmap.Dispose()
    }
}

Write-Host "Done. The script did not click Continue. Check the count manually before confirming. New selections: $clicked"



