#Requires -Version 7.0
<#
  Wtop.UI.psm1
  Frame layout and rendering: boxes, bars, sparklines composed into one full-screen frame.
#>

Set-StrictMode -Version Latest

$script:AnsiPattern = [regex]'\x1b\[[0-9;]*m'

function Get-WtopVisibleLength {
    <#
      String length excluding ANSI color escape sequences - needed for correct padding
      of colored content inside boxes.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    return ($script:AnsiPattern.Replace($Text, '')).Length
}

function Set-WtopPad {
    <#
      Pads a (possibly ANSI-colored) string with trailing spaces to an exact visible width.
      Assumes the input already fits within Width; content generators are responsible for
      sizing themselves correctly rather than relying on truncation here.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][int]$Width
    )
    $visible = Get-WtopVisibleLength -Text $Text
    $padLen = $Width - $visible
    if ($padLen -lt 0) { $padLen = 0 }
    return $Text + [string]::new(' ', $padLen)
}

function Get-WtopTerminalSize {
    $width = 100
    $height = 32
    try {
        if ([Console]::WindowWidth -gt 0) { $width = [Console]::WindowWidth }
        if ([Console]::WindowHeight -gt 0) { $height = [Console]::WindowHeight }
    } catch { }
    $width = [math]::Max(60, $width)
    $height = [math]::Max(20, $height)
    return [pscustomobject]@{ Width = $width; Height = $height }
}

function New-WtopBoxLines {
    <#
      Wraps ContentLines (already sized to fit) in a titled box drawn with box-drawing
      characters. Returns an array of complete lines including borders.
    #>
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][int]$Width,
        # Typed as object[] rather than string[]: PowerShell's string[] parameter binding
        # coerces a single-element array whose lone element is "" into a scalar empty
        # string, which then fails even with AllowEmptyCollection. object[] sidesteps it.
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$ContentLines
    )
    $inner = [math]::Max(1, $Width - 2)
    $lines = [System.Collections.Generic.List[string]]::new()

    $titleText = " $Title "
    if ($titleText.Length -gt $inner) {
        # Narrow columns (e.g. the 2/3-width left column) can be too tight for a long
        # CPU/GPU name; truncate rather than let the border line run past $Width. Target
        # length is $inner - 1, not $inner: the leading dash below is always drawn even
        # when there's no room left for it, so titleText must leave space for it.
        $titleText = ' ' + $Title.Substring(0, [math]::Max(0, $inner - 4)) + [char]0x2026 + ' '
    }
    $dashesTotal = $inner - $titleText.Length
    if ($dashesTotal -lt 0) { $dashesTotal = 0 }
    $leftDashes = 1
    $rightDashes = [math]::Max(0, $dashesTotal - $leftDashes)
    $lines.Add("$([char]0x250C)$([string]::new([char]0x2500, $leftDashes))$titleText$([string]::new([char]0x2500, $rightDashes))$([char]0x2510)")

    foreach ($lineObj in $ContentLines) {
        $lineStr = [string]$lineObj
        if ((Get-WtopVisibleLength -Text $lineStr) -gt $inner) {
            # Safety net: a content generator's width math should always fit $inner, but
            # if one is ever off (or a name/value is unexpectedly long), hard-truncate
            # here rather than let it push the box's right border out of alignment. This
            # strips color from the truncated line, which is an acceptable trade-off for
            # what should be a rare fallback rather than the common path.
            $clean = $script:AnsiPattern.Replace($lineStr, '')
            $lineStr = $clean.Substring(0, [math]::Max(0, $inner - 1)) + [char]0x2026
        }
        $padded = Set-WtopPad -Text $lineStr -Width $inner
        $lines.Add("$([char]0x2502)$padded$([char]0x2502)")
    }

    $lines.Add("$([char]0x2514)$([string]::new([char]0x2500, $inner))$([char]0x2518)")
    return $lines.ToArray()
}

function Format-WtopCoreCell {
    param(
        [Parameter(Mandatory)][int]$CoreIndex,
        [Parameter(Mandatory)][double]$Percent,
        [int]$BarWidth = 8
    )
    $label = "C{0:D2}" -f $CoreIndex
    $bar = New-WtopBar -Percent $Percent -Width $BarWidth
    $pct = "{0,3:N0}%" -f [math]::Min(99.9, $Percent)
    return "$label $bar $pct"
}

function Format-WtopFrame {
    <#
      Builds the complete frame as a single string (lines joined with `n).
      .PARAMETER Metrics
      A pscustomobject with: CpuStatic, Cpu, CpuHistory, Memory, MemHistory, DiskCapacity,
      DiskIO, Gpus, GpuHistories (hashtable keyed by GPU index), Processes.
      .PARAMETER Options
      A pscustomobject with: Width, Height, RefreshMs, Paused.
    #>
    param(
        [Parameter(Mandatory)]$Metrics,
        [Parameter(Mandatory)]$Options
    )
    $width = $Options.Width
    # List[object] rather than List[string]: a strongly-typed string[] returned from a
    # function crosses PowerShell's output pipeline as a plain object[], which breaks
    # List[string].AddRange (needs IEnumerable<string>); List[object].AddRange accepts it.
    $out = [System.Collections.Generic.List[object]]::new()

    # Side-by-side columns: CPU/MEM/DISK/GPU in the left two-thirds, PROCESSES filling
    # the right third at matching height. $width here is the LEFT column's width; the
    # metric boxes below are built against it instead of the full terminal width.
    $columnGap = 1
    $leftWidth = [math]::Max(60, [math]::Floor(($Options.Width - $columnGap) * 2.0 / 3.0))
    $rightWidth = $Options.Width - $columnGap - $leftWidth
    if ($rightWidth -lt 20) {
        $rightWidth = 20
        $leftWidth = $Options.Width - $columnGap - $rightWidth
    }
    $fullWidth = $Options.Width
    $width = $leftWidth
    $leftLines = [System.Collections.Generic.List[object]]::new()
    $historyHeight = 3

    # ---- Header ----
    $now = Get-Date -Format 'HH:mm:ss'
    $hostName = $env:COMPUTERNAME
    if ([string]::IsNullOrEmpty($hostName)) { $hostName = (hostname 2>$null) }
    $pauseTag = if ($Options.Paused) { ' [PAUSED]' } else { '' }
    $left = "wtop  -  $hostName$pauseTag"
    $right = $now
    $gap = $fullWidth - $left.Length - $right.Length
    if ($gap -lt 1) { $gap = 1 }
    $headerColor = Get-WtopFgColor -Color256 39
    $out.Add("$headerColor$(Get-WtopAnsiBold)$left$([string]::new(' ', $gap))$right$(Get-WtopAnsiReset)")
    $out.Add('')

    # ---- CPU box ----
    $cpuTitle = "CPU  $($Metrics.CpuStatic.Name)  [$($Metrics.CpuStatic.PhysicalCores)C/$($Metrics.CpuStatic.LogicalCores)T]"
    $cpuLines = [System.Collections.Generic.List[string]]::new()

    $totalBarWidth = [math]::Max(10, $width - 2 - 20)
    $totalBar = New-WtopBar -Percent $Metrics.Cpu.Total -Width $totalBarWidth
    $cpuLines.Add("Total $totalBar {0,5:N1}%" -f $Metrics.Cpu.Total)
    $cpuLines.Add('')

    # Two columns, each sized to fill roughly half the box's inner width (rather than a
    # fixed bar width) so the core grid uses the full box instead of leaving the right
    # half blank on wide terminals.
    $coreCellOverhead = 9   # "C00" (3) + " " + "[bar]" + " " + "100%" (4)
    $coreBarMin = 8
    $innerWidth = $width - 2
    $twoColCellWidth = [math]::Floor(($innerWidth - 1) / 2.0)
    $twoColBarWidth = $twoColCellWidth - $coreCellOverhead
    if ($twoColBarWidth -ge $coreBarMin) {
        $cols = 2
        $coreBarWidth = $twoColBarWidth
    } else {
        $cols = 1
        $coreBarWidth = [math]::Max($coreBarMin, $innerWidth - $coreCellOverhead)
    }
    $perCore = $Metrics.Cpu.PerCore
    $coreCount = $perCore.Count
    $rows = [math]::Ceiling($coreCount / [double]$cols)

    # Column-major layout (fills each column top-to-bottom before moving to the next,
    # like btop) rather than wrapping cores left-to-right - keeps related core indices
    # (e.g. a CCX/cluster) grouped visually in one column instead of scattered by row.
    for ($r = 0; $r -lt $rows; $r++) {
        $rowCells = [System.Collections.Generic.List[string]]::new()
        for ($c = 0; $c -lt $cols; $c++) {
            $idx = $c * $rows + $r
            if ($idx -lt $coreCount) {
                $rowCells.Add((Format-WtopCoreCell -CoreIndex $idx -Percent $perCore[$idx] -BarWidth $coreBarWidth))
            }
        }
        $cpuLines.Add(($rowCells -join ' '))
    }
    $cpuLines.Add('')

    $sparkWidth = [math]::Max(10, $width - 2 - 8)
    $sparkRows = New-WtopSparkline -History $Metrics.CpuHistory -Width $sparkWidth -Height $historyHeight
    for ($i = 0; $i -lt $sparkRows.Count; $i++) {
        $prefix = if ($i -eq 0) { 'History ' } else { '        ' }
        $cpuLines.Add("$prefix$($sparkRows[$i])")
    }
    $leftLines.AddRange((New-WtopBoxLines -Title $cpuTitle -Width $width -ContentLines $cpuLines.ToArray()))
    $leftLines.Add('')

    # ---- Memory box ----
    $memLines = [System.Collections.Generic.List[string]]::new()
    $mem = $Metrics.Memory
    $memBarWidth = [math]::Max(10, $width - 2 - 34)
    $memBar = New-WtopBar -Percent $mem.Percent -Width $memBarWidth
    $memLabel = "{0} / {1}" -f (Format-WtopBytes -Bytes $mem.UsedBytes), (Format-WtopBytes -Bytes $mem.TotalBytes)
    $memLines.Add(("RAM  {0} {1,18} {2,5:N1}%" -f $memBar, $memLabel, $mem.Percent))

    if ($mem.SwapTotalBytes -gt 0) {
        $swapBar = New-WtopBar -Percent $mem.SwapPercent -Width $memBarWidth
        $swapLabel = "{0} / {1}" -f (Format-WtopBytes -Bytes $mem.SwapUsedBytes), (Format-WtopBytes -Bytes $mem.SwapTotalBytes)
        $memLines.Add(("SWAP {0} {1,18} {2,5:N1}%" -f $swapBar, $swapLabel, $mem.SwapPercent))
    } else {
        $memLines.Add('SWAP  (none configured)')
    }
    $memSparkWidth = [math]::Max(10, $width - 2 - 8)
    $memSparkRows = New-WtopSparkline -History $Metrics.MemHistory -Width $memSparkWidth -Height $historyHeight
    for ($i = 0; $i -lt $memSparkRows.Count; $i++) {
        $prefix = if ($i -eq 0) { 'History ' } else { '        ' }
        $memLines.Add("$prefix$($memSparkRows[$i])")
    }
    $leftLines.AddRange((New-WtopBoxLines -Title 'MEMORY' -Width $width -ContentLines $memLines.ToArray()))
    $leftLines.Add('')

    # ---- Disk box ----
    $diskLines = [System.Collections.Generic.List[string]]::new()
    $capByName = @{}
    foreach ($c in $Metrics.DiskCapacity) { $capByName[$c.Name] = $c }

    if ($Metrics.DiskCapacity.Count -eq 0) {
        $diskLines.Add('(no volumes detected)')
    }
    foreach ($cap in $Metrics.DiskCapacity) {
        $nameWidth = 14
        $name = $cap.Name
        if ($name.Length -gt $nameWidth) { $name = $name.Substring(0, $nameWidth - 1) + [char]0x2026 }
        $name = $name.PadRight($nameWidth)
        $capBarWidth = [math]::Max(8, $width - 2 - $nameWidth - 26)
        $bar = New-WtopBar -Percent $cap.Percent -Width $capBarWidth
        $label = "{0} / {1}" -f (Format-WtopBytes -Bytes $cap.UsedBytes), (Format-WtopBytes -Bytes $cap.TotalBytes)
        $diskLines.Add(("{0} {1} {2,16} {3,5:N1}%" -f $name, $bar, $label, $cap.Percent))
    }

    if ($Metrics.DiskIO.Count -gt 0) {
        $diskLines.Add('')
        foreach ($io in $Metrics.DiskIO) {
            $ioName = $io.Name
            if ($ioName.Length -gt 14) { $ioName = $ioName.Substring(0, 13) + [char]0x2026 }
            $diskLines.Add(("{0,-14} R: {1,-10} W: {2,-10}" -f $ioName, (Format-WtopRate -BytesPerSec $io.ReadBytesPerSec), (Format-WtopRate -BytesPerSec $io.WriteBytesPerSec)))
        }
    }
    $leftLines.AddRange((New-WtopBoxLines -Title 'DISK' -Width $width -ContentLines $diskLines.ToArray()))
    $leftLines.Add('')

    # ---- GPU box(es) ----
    $gpuLines = [System.Collections.Generic.List[string]]::new()
    if ($Metrics.Gpus.Count -eq 0) {
        $gpuLines.Add('(no GPU data available - no supported GPU or telemetry source found)')
    } else {
        foreach ($g in $Metrics.Gpus) {
            $utilText = if ($null -ne $g.UtilizationPercent) { "{0,5:N1}%" -f $g.UtilizationPercent } else { '  N/A' }
            $utilBarWidth = [math]::Max(10, $width - 2 - 20)
            $utilBar = if ($null -ne $g.UtilizationPercent) { New-WtopBar -Percent $g.UtilizationPercent -Width $utilBarWidth } else { New-WtopBar -Percent 0 -Width $utilBarWidth -NoColor }
            $memText = if ($null -ne $g.MemoryUsedBytes -and $null -ne $g.MemoryTotalBytes -and $g.MemoryTotalBytes -gt 0) {
                "{0} / {1}" -f (Format-WtopBytes -Bytes $g.MemoryUsedBytes), (Format-WtopBytes -Bytes $g.MemoryTotalBytes)
            } else { 'N/A' }
            $tempText = if ($null -ne $g.TemperatureC) { "{0:N0}C" -f $g.TemperatureC } else { 'N/A' }
            $powerText = if ($null -ne $g.PowerWatts) { "{0:N0}W" -f $g.PowerWatts } else { 'N/A' }

            $headerWidth = $width - 2
            $header = "GPU{0} [{1}] {2}" -f $g.Index, $g.Vendor, $g.Name
            if ($header.Length -gt $headerWidth) { $header = $header.Substring(0, [math]::Max(0, $headerWidth - 1)) + [char]0x2026 }
            $gpuLines.Add($header)
            $gpuLines.Add(("  Util {0} {1}" -f $utilBar, $utilText))
            $gpuLines.Add(("  Mem {0}   Temp {1}   Power {2}" -f $memText, $tempText, $powerText))

            if ($Metrics.GpuHistories -and $Metrics.GpuHistories.ContainsKey($g.Index)) {
                $gSparkWidth = [math]::Max(10, $width - 2 - 10)
                $gSparkRows = New-WtopSparkline -History $Metrics.GpuHistories[$g.Index] -Width $gSparkWidth -Height $historyHeight
                for ($i = 0; $i -lt $gSparkRows.Count; $i++) {
                    $prefix = if ($i -eq 0) { '  History ' } else { '          ' }
                    $gpuLines.Add("$prefix$($gSparkRows[$i])")
                }
            }
        }
    }
    $leftLines.AddRange((New-WtopBoxLines -Title 'GPU' -Width $width -ContentLines $gpuLines.ToArray()))

    # ---- Process box (right third, height matched to the left column) ----
    $rightLines = New-WtopProcessColumn -Metrics $Metrics -Width $rightWidth -TargetHeight $leftLines.Count

    # ---- Merge the two columns line-by-line ----
    $rowCount = [math]::Max($leftLines.Count, $rightLines.Count)
    for ($i = 0; $i -lt $rowCount; $i++) {
        $l = if ($i -lt $leftLines.Count) { $leftLines[$i] } else { '' }
        $r = if ($i -lt $rightLines.Count) { $rightLines[$i] } else { '' }
        $out.Add((Set-WtopPad -Text $l -Width $leftWidth) + (' ' * $columnGap) + (Set-WtopPad -Text $r -Width $rightWidth))
    }
    $out.Add('')

    # ---- Footer ----
    $footer = "q: quit   p: pause   +/-: refresh rate ({0}ms)   r: reset graphs" -f $Options.RefreshMs
    $out.Add((Get-WtopAnsiDim) + $footer + (Get-WtopAnsiReset))

    return ($out -join "`n")
}

function New-WtopProcessColumn {
    <#
      Builds the PROCESSES box sized to exactly TargetHeight lines (padding with blank
      rows if there aren't enough processes to fill it) so it lines up with the bottom
      border of the left column it sits next to.
    #>
    param(
        [Parameter(Mandatory)]$Metrics,
        [Parameter(Mandatory)][int]$Width,
        [Parameter(Mandatory)][int]$TargetHeight
    )
    $procLines = [System.Collections.Generic.List[string]]::new()
    $pidW = 7
    $cpuW = 7
    $memW = 10
    $nameW = [math]::Max(3, ($Width - 2) - $pidW - $cpuW - $memW - 3)

    $procLines.Add(((Get-WtopAnsiBold) + ("{0,-$pidW} {1,-$nameW} {2,$cpuW} {3,$memW}" -f 'PID', 'NAME', 'CPU%', 'MEM') + (Get-WtopAnsiReset)))

    # Box overhead is border(2) + the header row above(1); whatever's left is data rows.
    $dataRowBudget = [math]::Max(1, $TargetHeight - 3)
    $processes = @($Metrics.Processes)
    if ($processes.Count -eq 0) {
        $procLines.Add('(no process data available)')
    } else {
        foreach ($p in ($processes | Select-Object -First $dataRowBudget)) {
            $name = $p.Name
            if ($name.Length -gt $nameW) { $name = $name.Substring(0, [math]::Max(0, $nameW - 1)) + [char]0x2026 }
            $cpuText = "{0:N1}%" -f [math]::Min(999.9, $p.CpuPercent)
            $memText = Format-WtopBytes -Bytes $p.MemoryBytes
            $procLines.Add(("{0,-$pidW} {1,-$nameW} {2,$cpuW} {3,$memW}" -f $p.Pid, $name, $cpuText, $memText))
        }
    }
    # Pad with blank rows so the box's bottom border lands on TargetHeight regardless of
    # how many real processes were available.
    while ($procLines.Count -lt (1 + $dataRowBudget)) { $procLines.Add('') }

    return (New-WtopBoxLines -Title 'PROCESSES' -Width $Width -ContentLines $procLines.ToArray())
}

Export-ModuleMember -Function @(
    'Get-WtopVisibleLength',
    'Set-WtopPad',
    'Get-WtopTerminalSize',
    'New-WtopBoxLines',
    'Format-WtopCoreCell',
    'Format-WtopFrame'
)
