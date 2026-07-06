#Requires -Version 7.0
<#
  Wtop.Cpu.psm1
  CPU identification and live per-core / total utilization.
#>

Set-StrictMode -Version Latest

# Cache of previous /proc/stat samples for Linux delta computation, keyed by core index
# ("_total" for the aggregate line). Each entry is @{ Idle = <ulong>; Total = <ulong> }.
$script:PrevLinuxCpuSample = @{}

function Get-WtopCpuStatic {
    <#
      Returns static CPU identity info: Name, PhysicalCores, LogicalCores, MaxClockMHz.
      Queried once at startup; does not change during a session.
    #>
    if (Get-WtopIsWindows) {
        $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
        return [pscustomobject]@{
            Name          = ($cpu.Name -replace '\s+', ' ').Trim()
            PhysicalCores = [int]$cpu.NumberOfCores
            LogicalCores  = [int]$cpu.NumberOfLogicalProcessors
            MaxClockMHz   = [int]$cpu.MaxClockSpeed
        }
    } else {
        $name = 'Unknown CPU'
        $physical = 0
        try {
            $cpuinfo = Get-Content /proc/cpuinfo -ErrorAction Stop
            $modelLine = $cpuinfo | Where-Object { $_ -match '^model name\s*:\s*(.+)$' } | Select-Object -First 1
            if ($modelLine -and $modelLine -match '^model name\s*:\s*(.+)$') { $name = $Matches[1].Trim() }
            $physicalIds = $cpuinfo | Where-Object { $_ -match '^core id\s*:\s*(\d+)' } | ForEach-Object {
                if ($_ -match '^core id\s*:\s*(\d+)') { $Matches[1] }
            } | Select-Object -Unique
            $physical = if ($physicalIds) { $physicalIds.Count } else { [Environment]::ProcessorCount }
        } catch {
            $physical = [Environment]::ProcessorCount
        }
        $maxClock = 0
        try {
            $maxFreqPath = '/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq'
            if (Test-Path $maxFreqPath) {
                $maxClock = [int]([int64](Get-Content $maxFreqPath) / 1000)
            }
        } catch { }
        return [pscustomobject]@{
            Name          = $name
            PhysicalCores = $physical
            LogicalCores  = [Environment]::ProcessorCount
            MaxClockMHz   = $maxClock
        }
    }
}

function Get-WtopCpuUsage {
    <#
      Returns live CPU usage: Total (0-100), PerCore (double[] 0-100).
      Windows uses the WMI "formatted data" perf class, which already returns a computed
      percentage (no manual delta math needed). Linux computes deltas against the previous
      /proc/stat sample cached in module scope, so the first call after import returns 0s.
    #>
    if (Get-WtopIsWindows) {
        $counters = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Processor -ErrorAction Stop
        $totalRow = $counters | Where-Object { $_.Name -eq '_Total' }
        $coreRows = $counters | Where-Object { $_.Name -ne '_Total' } | Sort-Object { [int]$_.Name }
        return [pscustomobject]@{
            Total   = [double]$totalRow.PercentProcessorTime
            PerCore = @($coreRows | ForEach-Object { [double]$_.PercentProcessorTime })
        }
    } else {
        return Get-WtopCpuUsageLinux
    }
}

function Get-WtopCpuUsageLinux {
    $lines = Get-Content /proc/stat -ErrorAction Stop | Where-Object { $_ -match '^cpu' }
    $perCore = [System.Collections.Generic.List[double]]::new()
    $total = 0.0

    foreach ($line in $lines) {
        $parts = ($line -split '\s+') | Where-Object { $_ -ne '' }
        $label = $parts[0]
        $fields = $parts[1..($parts.Count - 1)] | ForEach-Object { [uint64]$_ }
        # user, nice, system, idle, iowait, irq, softirq, steal, guest, guest_nice
        $idleTime = $fields[3] + $(if ($fields.Count -gt 4) { $fields[4] } else { 0 })
        $totalTime = ($fields | Measure-Object -Sum).Sum

        $key = $label
        $prev = $script:PrevLinuxCpuSample[$key]
        $pct = 0.0
        if ($prev) {
            $totalDelta = $totalTime - $prev.Total
            $idleDelta = $idleTime - $prev.Idle
            if ($totalDelta -gt 0) {
                $pct = [math]::Max(0.0, [math]::Min(100.0, (1.0 - ($idleDelta / $totalDelta)) * 100.0))
            }
        }
        $script:PrevLinuxCpuSample[$key] = @{ Idle = $idleTime; Total = $totalTime }

        if ($label -eq 'cpu') {
            $total = $pct
        } else {
            $perCore.Add($pct)
        }
    }

    return [pscustomobject]@{
        Total   = $total
        PerCore = $perCore.ToArray()
    }
}

Export-ModuleMember -Function @(
    'Get-WtopCpuStatic',
    'Get-WtopCpuUsage'
)
