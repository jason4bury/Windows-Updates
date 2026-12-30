<#
.SYNOPSIS
    Draws Windows Updates' icon: the four-colour Windows flag on a solid dark tile, with a small
    "update" arrow badge at the larger sizes.

.DESCRIPTION
    Writes assets\Windows-Updates.ico (16, 20, 24, 32, 40, 48, 64 and 256 pixels, each drawn at its own
    size so small ones stay sharp) and assets\Windows-Updates.png (256 pixels, for the README and About
    box). The tile fills the whole square and is opaque, so the taskbar icon is full size and solid on a
    light or a dark taskbar. Sizes up to 64 px are stored as plain 32-bit bitmaps, not PNG (Windows'
    taskbar can show small PNG entries blank or faint); 256 px is PNG.
    The four colours are read from src\Windows-Updates.ps1 ($script:FlagRed, FlagGreen, FlagBlue, FlagYellow).

.EXAMPLE
    .\tools\Make-Icon.ps1

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>

#Requires -Version 5.1
[CmdletBinding()]
param([string]$OutDir)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $OutDir) { $OutDir = Join-Path $root 'assets' }
$text = [IO.File]::ReadAllText((Join-Path $root 'src\Windows-Updates.ps1'))
$col = @{ Red = '#F25022'; Green = '#7FBA00'; Blue = '#00A4EF'; Yellow = '#FFB900' }
foreach ($k in @($col.Keys)) { if ($text -match "Flag$k\s*=\s*'(#[0-9A-Fa-f]{6})'") { $col[$k] = $Matches[1] } }
Add-Type -AssemblyName System.Drawing

function New-RoundRect([single]$X, [single]$Y, [single]$W, [single]$H, [single]$R) {
    $p = New-Object Drawing.Drawing2D.GraphicsPath
    if ($R -le 0.5) { $p.AddRectangle((New-Object Drawing.RectangleF $X, $Y, $W, $H)); return $p }
    $d = 2 * $R
    $p.AddArc($X, $Y, $d, $d, 180, 90); $p.AddArc($X + $W - $d, $Y, $d, $d, 270, 90)
    $p.AddArc($X + $W - $d, $Y + $H - $d, $d, $d, 0, 90); $p.AddArc($X, $Y + $H - $d, $d, $d, 90, 90); $p.CloseFigure()
    return $p
}

function New-IconImage([int]$Size) {
    $bmp = New-Object Drawing.Bitmap $Size, $Size, ([Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'; $g.InterpolationMode = 'HighQualityBicubic'; $g.PixelOffsetMode = 'HighQuality'
    $g.Clear([Drawing.Color]::Transparent)
    $s = [single]$Size
    $small = $Size -le 24

    # The tile: the whole square, a deep slate, so the four colours stand out on any taskbar.
    $r = if ($small) { $s * 0.16 } else { $s * 0.2 }
    $top = [Drawing.ColorTranslator]::FromHtml('#25303F'); $deep = [Drawing.ColorTranslator]::FromHtml('#121821')
    $brush = New-Object Drawing.Drawing2D.LinearGradientBrush (New-Object Drawing.RectangleF 0, 0, $s, $s), $top, $deep, 90.0
    $g.FillPath($brush, (New-RoundRect 0 0 $s $s $r))

    # The flag: four squares with a small gap. Snapped to whole pixels when small, so the edges stay crisp.
    $pad = if ($small) { [Math]::Max(2, [Math]::Round($s * 0.14)) } else { $s * 0.17 }
    $gap = if ($small) { [Math]::Max(1, [Math]::Round($s * 0.07)) } else { $s * 0.05 }
    $cell = ($s - 2 * $pad - $gap) / 2
    if ($small) { $cell = [Math]::Floor($cell); $pad = [Math]::Floor(($s - 2 * $cell - $gap) / 2) }
    $rr = if ($small) { 0 } else { $s * 0.025 }
    $cells = @(@(0, 0, $col.Red), @(1, 0, $col.Green), @(0, 1, $col.Blue), @(1, 1, $col.Yellow))
    foreach ($c in $cells) {
        $x = $pad + $c[0] * ($cell + $gap); $y = $pad + $c[1] * ($cell + $gap)
        $b = New-Object Drawing.SolidBrush ([Drawing.ColorTranslator]::FromHtml($c[2]))
        $g.FillPath($b, (New-RoundRect ([single]$x) ([single]$y) ([single]$cell) ([single]$cell) ([single]$rr)))
        $b.Dispose()
    }

    # From 40 px: a white round badge with a circular "update" arrow, bottom right.
    if ($Size -ge 40) {
        $bd = $s * 0.33; $bx = $s - $bd - $s * 0.02; $by = $s - $bd - $s * 0.02
        $ring = New-Object Drawing.SolidBrush ([Drawing.ColorTranslator]::FromHtml('#121821'))
        $g.FillEllipse($ring, [single]($bx - $s * 0.03), [single]($by - $s * 0.03), [single]($bd + $s * 0.06), [single]($bd + $s * 0.06))
        $g.FillEllipse((New-Object Drawing.SolidBrush ([Drawing.Color]::White)), [single]$bx, [single]$by, [single]$bd, [single]$bd)
        $pen = New-Object Drawing.Pen ([Drawing.ColorTranslator]::FromHtml('#0078D4')), ([single]($bd * 0.13))
        $pen.StartCap = 'Round'; $pen.EndCap = 'Flat'
        $m = $bd * 0.24
        $g.DrawArc($pen, [single]($bx + $m), [single]($by + $m), [single]($bd - 2 * $m), [single]($bd - 2 * $m), 200, 250)
        # The arrow head at the end of the arc (450 degrees = 90: straight down on the right... drawn at 90).
        $cx = $bx + $bd / 2; $cy = $by + $bd / 2; $rad = ($bd - 2 * $m) / 2
        $a = [Math]::PI * 90 / 180
        $ex = $cx + $rad * [Math]::Cos($a); $ey = $cy + $rad * [Math]::Sin($a)
        $h = $bd * 0.22
        $pts = [Drawing.PointF[]]@(
            (New-Object Drawing.PointF ([single]($ex + $h * 0.15)), ([single]($ey - $h))),
            (New-Object Drawing.PointF ([single]($ex + $h * 0.15)), ([single]($ey + $h))),
            (New-Object Drawing.PointF ([single]($ex - $h * 1.05)), ([single]$ey)))
        $g.FillPolygon((New-Object Drawing.SolidBrush ([Drawing.ColorTranslator]::FromHtml('#0078D4'))), $pts)
        $pen.Dispose()
    }
    $g.Dispose()
    return $bmp
}

function ConvertTo-IconDib([Drawing.Bitmap]$Bmp) {
    <# A plain 32-bit bitmap entry (BITMAPINFOHEADER, rows bottom-up, then an empty AND mask). #>
    $size = $Bmp.Width
    $rect = New-Object Drawing.Rectangle 0, 0, $size, $size
    $data = $Bmp.LockBits($rect, 'ReadOnly', ([Drawing.Imaging.PixelFormat]::Format32bppArgb))
    $stride = $size * 4
    $px = New-Object byte[] ($stride * $size)
    for ($y = 0; $y -lt $size; $y++) { [Runtime.InteropServices.Marshal]::Copy([IntPtr]($data.Scan0.ToInt64() + $y * $data.Stride), $px, $y * $stride, $stride) }
    $Bmp.UnlockBits($data)
    $mask = [int]([Math]::Ceiling($size / 32.0) * 4) * $size
    $ms = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter $ms
    $w.Write([uint32]40); $w.Write([int32]$size); $w.Write([int32]($size * 2)); $w.Write([uint16]1); $w.Write([uint16]32)
    $w.Write([uint32]0); $w.Write([uint32]($px.Length + $mask)); $w.Write([int32]0); $w.Write([int32]0); $w.Write([uint32]0); $w.Write([uint32]0)
    for ($y = $size - 1; $y -ge 0; $y--) { $w.Write($px, $y * $stride, $stride) }
    $w.Write((New-Object byte[] $mask))
    $w.Flush()
    return , $ms.ToArray()
}

$sizes = 16, 20, 24, 32, 40, 48, 64, 256
$entries = foreach ($sz in $sizes) {
    $img = New-IconImage $sz
    if ($sz -eq 256) {
        $img.Save((Join-Path $OutDir 'Windows-Updates.png'), [Drawing.Imaging.ImageFormat]::Png)
        $ms = New-Object IO.MemoryStream
        $img.Save($ms, [Drawing.Imaging.ImageFormat]::Png)
        $bytes = $ms.ToArray()
    } else { $bytes = ConvertTo-IconDib $img }
    $img.Dispose()
    , $bytes
}
$out = New-Object IO.MemoryStream
$bw = New-Object IO.BinaryWriter $out
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $sz = $sizes[$i]; $len = $entries[$i].Length
    $bw.Write([byte]($sz % 256)); $bw.Write([byte]($sz % 256)); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]$len); $bw.Write([uint32]$offset)
    $offset += $len
}
foreach ($e in $entries) { $bw.Write($e) }
$bw.Flush()
[IO.File]::WriteAllBytes((Join-Path $OutDir 'Windows-Updates.ico'), $out.ToArray())
Write-Output "Windows-Updates.ico ($($sizes -join ', ') px) and Windows-Updates.png in $OutDir"
