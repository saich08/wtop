#Requires -Version 7.0
<#
  Wtop.Common.psm1
  Shared formatting, ANSI color, and drawing primitives used by every other Wtop module.
#>

Set-StrictMode -Version Latest

$script:Esc = [char]27

function Get-WtopIsWindows {
    return $IsWindows
}

function Enable-WtopAnsiSupport {
    <#
      Legacy Windows conhost (Windows PowerShell 5.1, older cmd-hosted sessions) needs
      ENABLE_VIRTUAL_TERMINAL_PROCESSING turned on explicitly before ANSI escapes render.
      Windows Terminal / pwsh7+ generally already have it on; this is a harmless no-op there.
    #>
    if (-not $IsWindows) { return }

    try {
        # The console's output codepage defaults to a legacy OEM/ANSI codepage on many
        # Windows hosts. Bars only use U+2588/U+2591, which happen to also exist in
        # codepage 437 and so render fine, but the sparkline's eighth-block glyphs
        # (U+2581-2587) don't - they silently become "?". Force UTF-8 so all of them render.
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    } catch { }

    try {
        $sig = @'
using System;
using System.Runtime.InteropServices;
public static class WtopConsoleMode {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr GetStdHandle(int nStdHandle);
}
'@
        if (-not ('WtopConsoleMode' -as [type])) {
            Add-Type -TypeDefinition $sig -ErrorAction Stop
        }
        $STD_OUTPUT_HANDLE = -11
        $ENABLE_VIRTUAL_TERMINAL_PROCESSING = 0x0004
        $handle = [WtopConsoleMode]::GetStdHandle($STD_OUTPUT_HANDLE)
        $mode = 0
        if ([WtopConsoleMode]::GetConsoleMode($handle, [ref]$mode)) {
            [WtopConsoleMode]::SetConsoleMode($handle, $mode -bor $ENABLE_VIRTUAL_TERMINAL_PROCESSING) | Out-Null
        }
    } catch {
        # Best-effort only; if this fails we still render, just without color on very old hosts.
    }
}

function Get-WtopAnsiReset { "$script:Esc[0m" }
function Get-WtopAnsiBold  { "$script:Esc[1m" }
function Get-WtopAnsiDim   { "$script:Esc[2m" }

function Get-WtopFgColor {
    <#
      Returns an ANSI 256-color foreground escape sequence.
      .PARAMETER Color256
      A 256-color palette index (0-255).
    #>
    param([Parameter(Mandatory)][int]$Color256)
    "$script:Esc[38;5;${Color256}m"
}

function Get-WtopPercentColor {
    <#
      Maps a 0-100 percentage to a traffic-light 256-color index: green -> yellow -> red.
    #>
    param([Parameter(Mandatory)][double]$Percent)
    if ($Percent -ge 90) { return 196 }      # red
    if ($Percent -ge 75) { return 208 }      # orange
    if ($Percent -ge 50) { return 220 }      # yellow
    return 84                                 # green
}

function Format-WtopBytes {
    <#
      Formats a byte count as a short human-readable string, e.g. 12.3G, 512M, 900B.
    #>
    param(
        [Parameter(Mandatory)][double]$Bytes,
        [int]$Decimals = 1
    )
    $units = 'B', 'K', 'M', 'G', 'T', 'P'
    $value = [double]$Bytes
    $sign = ''
    if ($value -lt 0) { $sign = '-'; $value = [math]::Abs($value) }
    $i = 0
    while ($value -ge 1024 -and $i -lt ($units.Count - 1)) {
        $value /= 1024
        $i++
    }
    $fmt = if ($i -eq 0) { '{0:N0}{1}' } else { "{0:N$Decimals}{1}" }
    return "$sign$($fmt -f $value, $units[$i])"
}

function Format-WtopRate {
    <#
      Formats a bytes-per-second value, e.g. 3.2M/s
    #>
    param([Parameter(Mandatory)][double]$BytesPerSec)
    "$(Format-WtopBytes -Bytes $BytesPerSec)/s"
}

function New-WtopBar {
    <#
      Renders a colored [####------] style progress bar.
    #>
    param(
        [Parameter(Mandatory)][double]$Percent,
        [Parameter(Mandatory)][int]$Width,
        [switch]$NoColor
    )
    $p = [math]::Max(0, [math]::Min(100, $Percent))
    $innerWidth = [math]::Max(1, $Width - 2)
    $filled = [int][math]::Round(($p / 100.0) * $innerWidth)
    $empty = $innerWidth - $filled
    $fillChar = [char]0x2588  # full block
    $emptyChar = [char]0x2591 # light shade

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append('[')
    if (-not $NoColor) {
        [void]$sb.Append((Get-WtopFgColor -Color256 (Get-WtopPercentColor -Percent $p)))
    }
    [void]$sb.Append([string]::new($fillChar, $filled))
    if (-not $NoColor) {
        [void]$sb.Append((Get-WtopAnsiReset))
    }
    [void]$sb.Append([string]::new($emptyChar, $empty))
    [void]$sb.Append(']')
    return $sb.ToString()
}

# Eight levels of vertical resolution, low to high.
$script:SparkChars = [char[]](0x2581, 0x2582, 0x2583, 0x2584, 0x2585, 0x2586, 0x2587, 0x2588)

function New-WtopSparkline {
    <#
      Renders a history array (values 0-100) as a compact block-character sparkline,
      most recent sample on the right. Pads with blanks on the left if history is short.

      With -Height > 1, stacks multiple rows of eighth-block resolution on top of each
      other so a value can fill several full rows plus a partial top row, for a taller
      graph. Returns an array of strings, one per row, ordered top row first - callers
      that just want the classic single-line sparkline can ignore Height (default 1)
      and index into [0].
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][double[]]$History,
        [Parameter(Mandatory)][int]$Width,
        [int]$Height = 1
    )
    $take = $History
    if ($take.Count -gt $Width) {
        $take = $take[($take.Count - $Width)..($take.Count - 1)]
    }
    $pad = $Width - $take.Count
    $levelsPerRow = $script:SparkChars.Count
    $totalLevels = $Height * $levelsPerRow

    $fillLevels = foreach ($v in $take) {
        $clamped = [math]::Max(0, [math]::Min(100, $v))
        [int][math]::Round(($clamped / 100.0) * $totalLevels)
    }

    $rows = [System.Collections.Generic.List[string]]::new()
    for ($r = $Height - 1; $r -ge 0; $r--) {
        $sb = [System.Text.StringBuilder]::new()
        if ($pad -gt 0) { [void]$sb.Append(' ', $pad) }
        foreach ($fill in $fillLevels) {
            $rowLevel = $fill - ($r * $levelsPerRow)
            if ($rowLevel -le 0) {
                [void]$sb.Append(' ')
            } elseif ($rowLevel -ge $levelsPerRow) {
                [void]$sb.Append($script:SparkChars[$levelsPerRow - 1])
            } else {
                [void]$sb.Append($script:SparkChars[$rowLevel - 1])
            }
        }
        $rows.Add($sb.ToString())
    }
    return $rows.ToArray()
}

function Add-WtopHistorySample {
    <#
      Appends a sample to a history array (as an ArrayList wrapper for cheap trimming),
      keeping at most MaxLength entries. Returns the updated array.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][double[]]$History,
        [Parameter(Mandatory)][double]$Sample,
        [Parameter(Mandatory)][int]$MaxLength
    )
    $list = [System.Collections.Generic.List[double]]::new($History)
    $list.Add($Sample)
    while ($list.Count -gt $MaxLength) { $list.RemoveAt(0) }
    return $list.ToArray()
}

function Get-WtopVendorFromId {
    <#
      Maps a PCI vendor ID (e.g. "0x10de", "10DE") to a friendly vendor name.
    #>
    param([Parameter(Mandatory)][string]$VendorId)
    switch -Regex ($VendorId.Trim().ToLowerInvariant()) {
        '10de' { return 'NVIDIA' }
        '1002' { return 'AMD' }
        '8086' { return 'Intel' }
        default { return 'Unknown' }
    }
}

Export-ModuleMember -Function @(
    'Get-WtopIsWindows',
    'Enable-WtopAnsiSupport',
    'Get-WtopAnsiReset',
    'Get-WtopAnsiBold',
    'Get-WtopAnsiDim',
    'Get-WtopFgColor',
    'Get-WtopPercentColor',
    'Format-WtopBytes',
    'Format-WtopRate',
    'New-WtopBar',
    'New-WtopSparkline',
    'Add-WtopHistorySample',
    'Get-WtopVendorFromId'
)
