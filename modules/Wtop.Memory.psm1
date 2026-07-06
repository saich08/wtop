#Requires -Version 7.0
<#
  Wtop.Memory.psm1
  Live RAM and swap/page-file usage.
#>

Set-StrictMode -Version Latest

function Get-WtopMemory {
    <#
      Returns TotalBytes/UsedBytes/AvailableBytes/Percent for RAM, plus the same for swap.
    #>
    if (Get-WtopIsWindows) {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $totalBytes = [double]$os.TotalVisibleMemorySize * 1KB
        $freeBytes = [double]$os.FreePhysicalMemory * 1KB
        $usedBytes = $totalBytes - $freeBytes
        $percent = if ($totalBytes -gt 0) { ($usedBytes / $totalBytes) * 100.0 } else { 0.0 }

        $swapTotal = 0.0
        $swapUsed = 0.0
        try {
            $pageFiles = Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction Stop
            foreach ($pf in $pageFiles) {
                $swapTotal += [double]$pf.AllocatedBaseSize * 1MB
                $swapUsed += [double]$pf.CurrentUsage * 1MB
            }
        } catch { }
        $swapPercent = if ($swapTotal -gt 0) { ($swapUsed / $swapTotal) * 100.0 } else { 0.0 }

        return [pscustomobject]@{
            TotalBytes     = $totalBytes
            UsedBytes      = $usedBytes
            AvailableBytes = $freeBytes
            Percent        = $percent
            SwapTotalBytes = $swapTotal
            SwapUsedBytes  = $swapUsed
            SwapPercent    = $swapPercent
        }
    } else {
        return Get-WtopMemoryLinux
    }
}

function Get-WtopMemoryLinux {
    $info = @{}
    foreach ($line in Get-Content /proc/meminfo -ErrorAction Stop) {
        if ($line -match '^(\w+):\s*(\d+)\s*kB') {
            $info[$Matches[1]] = [double]$Matches[2] * 1KB
        }
    }

    $total = if ($info.ContainsKey('MemTotal')) { $info['MemTotal'] } else { 0.0 }
    # MemAvailable is the kernel's own estimate of reclaimable-aware free memory; far more
    # accurate than MemFree for "how much can I actually use" (matches what `free -h` shows).
    $available = if ($info.ContainsKey('MemAvailable')) { $info['MemAvailable'] } else { $info['MemFree'] }
    $used = $total - $available
    $percent = if ($total -gt 0) { ($used / $total) * 100.0 } else { 0.0 }

    $swapTotal = if ($info.ContainsKey('SwapTotal')) { $info['SwapTotal'] } else { 0.0 }
    $swapFree = if ($info.ContainsKey('SwapFree')) { $info['SwapFree'] } else { 0.0 }
    $swapUsed = $swapTotal - $swapFree
    $swapPercent = if ($swapTotal -gt 0) { ($swapUsed / $swapTotal) * 100.0 } else { 0.0 }

    return [pscustomobject]@{
        TotalBytes     = $total
        UsedBytes      = $used
        AvailableBytes = $available
        Percent        = $percent
        SwapTotalBytes = $swapTotal
        SwapUsedBytes  = $swapUsed
        SwapPercent    = $swapPercent
    }
}

Export-ModuleMember -Function @('Get-WtopMemory')
