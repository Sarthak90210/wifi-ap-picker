# Generates app.ico (Wi-Fi) and locked.ico (Wi-Fi + green padlock) plus icon-preview.png.
# Run from this folder:  powershell -ExecutionPolicy Bypass -File make-icons.ps1
Add-Type -AssemblyName System.Drawing
$ErrorActionPreference = 'Stop'
$sizes = 16, 20, 24, 32, 40, 48, 64, 256

function New-IconBitmap([int]$s, [bool]$locked) {
    $bmp = New-Object System.Drawing.Bitmap $s, $s, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'; $g.PixelOffsetMode = 'HighQuality'; $g.Clear([System.Drawing.Color]::Transparent)

    # Rounded-square blue tile
    $m = [Math]::Max(0.5, $s * 0.03); $w = $s - 2 * $m; $r = $s * 0.24
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc($m, $m, 2 * $r, 2 * $r, 180, 90)
    $path.AddArc($m + $w - 2 * $r, $m, 2 * $r, 2 * $r, 270, 90)
    $path.AddArc($m + $w - 2 * $r, $m + $w - 2 * $r, 2 * $r, 2 * $r, 0, 90)
    $path.AddArc($m, $m + $w - 2 * $r, 2 * $r, 2 * $r, 90, 90)
    $path.CloseFigure()
    $grad = New-Object System.Drawing.Drawing2D.LinearGradientBrush ([System.Drawing.PointF]::new(0, 0)), ([System.Drawing.PointF]::new(0, $s)), ([System.Drawing.Color]::FromArgb(255, 56, 146, 255)), ([System.Drawing.Color]::FromArgb(255, 18, 78, 196))
    $g.FillPath($grad, $path)

    # Wi-Fi arcs + dot (fewer, thicker arcs at tiny sizes so they stay readable)
    $white = [System.Drawing.Color]::White
    if ($s -le 24) { $cy = $s * 0.76; $radii = 0.25, 0.47; $pw = $s * 0.14; $dot = $s * 0.10 }
    else           { $cy = $s * 0.74; $radii = 0.17, 0.31, 0.45; $pw = $s * 0.085; $dot = $s * 0.075 }
    $cx = $s * 0.5
    $pen = New-Object System.Drawing.Pen $white, $pw
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'
    foreach ($k in $radii) { $rr = $s * $k; $g.DrawArc($pen, [float]($cx - $rr), [float]($cy - $rr), [float](2 * $rr), [float](2 * $rr), 225, 90) }
    $g.FillEllipse((New-Object System.Drawing.SolidBrush $white), [float]($cx - $dot), [float]($cy - $dot), [float](2 * $dot), [float](2 * $dot))

    if ($locked) {
        # Green round badge with a white padlock, bottom-right, ringed in white so it separates from the tile
        $green = [System.Drawing.Color]::FromArgb(255, 22, 163, 74)
        $ring = [Math]::Max(1.0, $s * 0.05)
        $cr = $s * 0.27; $ccx = $s - $cr - $ring; $ccy = $s - $cr - $ring
        $g.FillEllipse((New-Object System.Drawing.SolidBrush $white), [float]($ccx - $cr - $ring), [float]($ccy - $cr - $ring), [float](2 * ($cr + $ring)), [float](2 * ($cr + $ring)))
        $g.FillEllipse((New-Object System.Drawing.SolidBrush $green), [float]($ccx - $cr), [float]($ccy - $cr), [float](2 * $cr), [float](2 * $cr))
        $bw = $cr * 0.95; $bh = $cr * 0.72; $bx = $ccx - $bw / 2; $by = $ccy - $bh * 0.25
        $sw = [Math]::Max(1.0, $s * 0.045)
        $shW = $bw * 0.62; $shH = $bh * 1.15
        $shackle = New-Object System.Drawing.Pen $white, $sw
        $g.DrawArc($shackle, [float]($ccx - $shW / 2), [float]($by - $shH / 2), [float]$shW, [float]$shH, 180, 180)
        $g.FillRectangle((New-Object System.Drawing.SolidBrush $white), [float]$bx, [float]$by, [float]$bw, [float]$bh)
    }
    $g.Dispose()
    return $bmp
}

# Classic DIB entry (BITMAPINFOHEADER + BGRA bottom-up + AND mask): loads everywhere, incl. .NET Framework's Icon class.
function Get-DibBytes($bmp) {
    $s = $bmp.Width
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter $ms
    $bw.Write([int]40); $bw.Write([int]$s); $bw.Write([int]($s * 2)); $bw.Write([int16]1); $bw.Write([int16]32)
    $bw.Write([int]0); $bw.Write([int]0); $bw.Write([int]0); $bw.Write([int]0); $bw.Write([int]0); $bw.Write([int]0)
    for ($y = $s - 1; $y -ge 0; $y--) { for ($x = 0; $x -lt $s; $x++) { $c = $bmp.GetPixel($x, $y); $bw.Write([byte]$c.B); $bw.Write([byte]$c.G); $bw.Write([byte]$c.R); $bw.Write([byte]$c.A) } }
    $rowBytes = [int]([Math]::Ceiling($s / 32.0) * 4)
    for ($y = $s - 1; $y -ge 0; $y--) {
        $row = New-Object byte[] $rowBytes
        for ($x = 0; $x -lt $s; $x++) { if ($bmp.GetPixel($x, $y).A -eq 0) { $row[[int][Math]::Floor($x / 8)] = $row[[int][Math]::Floor($x / 8)] -bor (0x80 -shr ($x % 8)) } }
        $bw.Write($row)
    }
    $bw.Flush(); return ,($ms.ToArray())
}

function Save-Ico([string]$file, [bool]$locked) {
    $images = foreach ($s in $sizes) {
        $bmp = New-IconBitmap $s $locked
        if ($s -ge 256) { $ms = New-Object System.IO.MemoryStream; $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $data = $ms.ToArray() }
        else { [byte[]]$data = Get-DibBytes $bmp }
        $bmp.Dispose()
        [pscustomobject]@{ Size = $s; Data = $data }
    }
    $fs = [System.IO.File]::Create((Join-Path $PSScriptRoot $file))
    $bw = New-Object System.IO.BinaryWriter $fs
    $bw.Write([int16]0); $bw.Write([int16]1); $bw.Write([int16]$images.Count)
    $offset = 6 + 16 * $images.Count
    foreach ($im in $images) {
        $d = if ($im.Size -ge 256) { 0 } else { $im.Size }
        $bw.Write([byte]$d); $bw.Write([byte]$d); $bw.Write([byte]0); $bw.Write([byte]0)
        $bw.Write([int16]1); $bw.Write([int16]32); $bw.Write([int]$im.Data.Length); $bw.Write([int]$offset)
        $offset += $im.Data.Length
    }
    foreach ($im in $images) { $bw.Write([byte[]]$im.Data) }
    $bw.Close()
}

Save-Ico 'app.ico' $false
Save-Ico 'locked.ico' $true

# Preview sheet: each size at 1:1 and the small ones blown up 4x, on light and dark strips
$prevSizes = 16, 24, 32, 48, 256
$sheet = New-Object System.Drawing.Bitmap 1400, 640
$g = [System.Drawing.Graphics]::FromImage($sheet); $g.InterpolationMode = 'NearestNeighbor'
foreach ($band in 0, 1) {
    $bg = if ($band -eq 0) { [System.Drawing.Color]::FromArgb(243, 243, 243) } else { [System.Drawing.Color]::FromArgb(32, 32, 32) }
    $g.FillRectangle((New-Object System.Drawing.SolidBrush $bg), 0, $band * 320, 1400, 320)
    $x = 10
    foreach ($lk in $false, $true) {
        foreach ($s in $prevSizes) {
            $b = New-IconBitmap $s $lk
            $show = if ($s -le 48) { $s * 4 } else { 128 }
            $g.DrawImage($b, $x, $band * 320 + 20, $show, $show)
            $g.DrawImage($b, $x, $band * 320 + 230, [Math]::Min($s, 64), [Math]::Min($s, 64))
            $x += [Math]::Max($show, 64) - 0 + 8
            $b.Dispose()
        }
        $x += 30
    }
}
$iconsDir = Join-Path $PSScriptRoot '..\icons'
New-Item -ItemType Directory -Force $iconsDir | Out-Null
$g.Dispose(); $sheet.Save((Join-Path $iconsDir 'preview.png')); $sheet.Dispose()

# PNGs for the macOS (.icns is built from app-1024.png in CI) and Linux builds
foreach ($spec in @(@('app-1024.png', 1024, $false), @('app-256.png', 256, $false), @('locked-256.png', 256, $true), @('app-64.png', 64, $false), @('locked-64.png', 64, $true))) {
    $b = New-IconBitmap $spec[1] $spec[2]; $b.Save((Join-Path $iconsDir $spec[0]), [System.Drawing.Imaging.ImageFormat]::Png); $b.Dispose()
}
"Wrote app.ico, locked.ico and PNGs in icons\"
