#Requires -Version 5.1
<#
.SYNOPSIS
Generates the package icons (icons\<id>.png) used by the nuspec <iconUrl> entries.

.DESCRIPTION
Draws three 128x128 PNG icons with System.Drawing (no external dependencies, deterministic output):
  bitdefender-maintained.png            red rounded square + white "B"
  universal-audio-volt-driver.png dark rounded square + "UA" and "VOLT"
  tinywall.png                    slate rounded square with a brick wall

The PNGs are committed; the nuspecs point at them via raw.githubusercontent.com. Re-run this script after
changing a design and commit the regenerated PNGs.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File icons\make-icons.ps1
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$outDir = $PSScriptRoot
$size = 128

function New-RoundedRectPath {
    param([single]$X, [single]$Y, [single]$Width, [single]$Height, [single]$Radius)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $Radius * 2
    $path.AddArc($X, $Y, $d, $d, 180, 90)
    $path.AddArc($X + $Width - $d, $Y, $d, $d, 270, 90)
    $path.AddArc($X + $Width - $d, $Y + $Height - $d, $d, $d, 0, 90)
    $path.AddArc($X, $Y + $Height - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function Show-Text {
    param(
        [System.Drawing.Graphics]$Graphics,
        [string]$Text,
        [single]$FontSizePx,
        [single]$CenterX,
        [single]$CenterY,
        [string]$ColorHex,
        [switch]$Bold
    )
    $style = [System.Drawing.FontStyle]::Regular
    if ($Bold) { $style = [System.Drawing.FontStyle]::Bold }
    $font = $null
    foreach ($family in @('Segoe UI', 'Arial')) {
        try {
            $font = New-Object System.Drawing.Font($family, $FontSizePx, $style, [System.Drawing.GraphicsUnit]::Pixel)
            break
        } catch { $font = $null }
    }
    if (-not $font) { throw 'No usable font family found (Segoe UI / Arial).' }
    $brush = New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml($ColorHex))
    $format = New-Object System.Drawing.StringFormat
    $format.Alignment = [System.Drawing.StringAlignment]::Center
    $format.LineAlignment = [System.Drawing.StringAlignment]::Center
    $rect = New-Object System.Drawing.RectangleF(0, ($CenterY - ($FontSizePx * 0.75)), $size, ($FontSizePx * 1.5))
    $Graphics.DrawString($Text, $font, $brush, $rect, $format)
    $format.Dispose(); $brush.Dispose(); $font.Dispose()
}

function New-IconCanvas {
    param([string]$ColorTop, [string]$ColorBottom, [single]$Radius = 26)
    $bitmap = New-Object System.Drawing.Bitmap($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bitmap)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $g.Clear([System.Drawing.Color]::Transparent)
    $path = New-RoundedRectPath -X 0 -Y 0 -Width $size -Height $size -Radius $Radius
    $rect = New-Object System.Drawing.Rectangle(0, 0, $size, $size)
    $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, [System.Drawing.ColorTranslator]::FromHtml($ColorTop), [System.Drawing.ColorTranslator]::FromHtml($ColorBottom), 55.0)
    $g.FillPath($brush, $path)
    $brush.Dispose()
    return [pscustomobject]@{ Bitmap = $bitmap; Graphics = $g; ClipPath = $path }
}

function Save-IconCanvas {
    param($Canvas, [string]$FileName)
    $target = Join-Path $outDir $FileName
    $Canvas.Graphics.Dispose()
    $Canvas.ClipPath.Dispose()
    $Canvas.Bitmap.Save($target, [System.Drawing.Imaging.ImageFormat]::Png)
    $Canvas.Bitmap.Dispose()
    Write-Host "wrote $target"
}

# --- bitdefender-maintained: red rounded square + white "B" ------------------------------------------------------
$c = New-IconCanvas -ColorTop '#F04438' -ColorBottom '#B01018'
Show-Text -Graphics $c.Graphics -Text 'B' -FontSizePx 86 -CenterX 64 -CenterY 66 -ColorHex '#FFFFFF' -Bold
Save-IconCanvas -Canvas $c -FileName 'bitdefender-maintained.png'

# --- universal-audio-volt-driver: dark rounded square + "UA" / "VOLT" ----------------------------------------
$c = New-IconCanvas -ColorTop '#2E3440' -ColorBottom '#11151C'
Show-Text -Graphics $c.Graphics -Text 'UA' -FontSizePx 50 -CenterX 64 -CenterY 50 -ColorHex '#F8FAFC' -Bold
Show-Text -Graphics $c.Graphics -Text 'VOLT' -FontSizePx 21 -CenterX 64 -CenterY 92 -ColorHex '#38BDF8' -Bold
Save-IconCanvas -Canvas $c -FileName 'universal-audio-volt-driver.png'

# --- tinywall: slate rounded square + brick wall ------------------------------------------------------------
$c = New-IconCanvas -ColorTop '#3B4A61' -ColorBottom '#141C29'
$g = $c.Graphics
$g.SetClip($c.ClipPath)
$mortar = New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml('#0F172A'))
$g.FillRectangle($mortar, 12, 18, 104, 92)
$brickLight = [System.Drawing.ColorTranslator]::FromHtml('#F97316')
$brickDark = [System.Drawing.ColorTranslator]::FromHtml('#C2410C')
$rowHeight = 26
$gap = 4
$brickWidth = 30
for ($row = 0; $row -lt 4; $row++) {
    $y = 22 + $row * ($rowHeight + $gap)
    $offset = 0
    if ($row % 2 -eq 1) { $offset = -($brickWidth + $gap) / 2 }
    for ($col = -1; $col -lt 4; $col++) {
        $x = 16 + $offset + $col * ($brickWidth + $gap)
        $brickPath = New-RoundedRectPath -X $x -Y $y -Width $brickWidth -Height $rowHeight -Radius 3
        if (($row + $col) % 2 -eq 0) {
            $b = New-Object System.Drawing.SolidBrush($brickLight)
        } else {
            $b = New-Object System.Drawing.SolidBrush($brickDark)
        }
        $g.FillPath($b, $brickPath)
        $b.Dispose(); $brickPath.Dispose()
    }
}
$mortar.Dispose()
$g.ResetClip()
Save-IconCanvas -Canvas $c -FileName 'tinywall.png'
