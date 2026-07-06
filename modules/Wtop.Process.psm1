#Requires -Version 7.0
<#
  Wtop.Process.psm1
  Live top-processes list (by CPU usage), for the process panel at the bottom of the frame.
#>

Set-StrictMode -Version Latest

# Linux: previous /proc/[pid]/stat sample for per-process CPU delta computation.
# Keyed by PID: @{ Ticks = <uint64>; Time = <DateTime> }. Replaced wholesale each poll
# (rather than merged) so entries for exited processes are dropped automatically.
$script:PrevLinuxProcSample = @{}
$script:LinuxClockTicksPerSec = 0

function Get-WtopLinuxClockTicks {
    if ($script:LinuxClockTicksPerSec -le 0) {
        $ticks = 0
        try { $ticks = [int](getconf CLK_TCK 2>$null) } catch { }
        if ($ticks -le 0) { $ticks = 100 }  # 100Hz is the near-universal Linux default
        $script:LinuxClockTicksPerSec = $ticks
    }
    return $script:LinuxClockTicksPerSec
}

function Get-WtopTopProcesses {
    <#
      Returns the top -Count processes by CPU usage: array of
      @{ Pid; Name; CpuPercent; MemoryBytes }, sorted descending by CpuPercent.
      CPU% follows top/htop convention: percentage of a single core (so a process
      busy across 2 cores reads ~200%), not normalized by core count.
    #>
    param([int]$Count = 30)

    if (Get-WtopIsWindows) {
        return Get-WtopTopProcessesWindows -Count $Count
    } else {
        return Get-WtopTopProcessesLinux -Count $Count
    }
}

function Get-WtopTopProcessesWindows {
    param([int]$Count)
    $results = [System.Collections.Generic.List[object]]::new()
    try {
        $procs = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop |
            Where-Object { $_.Name -ne '_Total' -and $_.Name -ne 'Idle' }
        foreach ($p in $procs) {
            $results.Add([pscustomobject]@{
                Pid         = [int]$p.IDProcess
                Name        = $p.Name
                CpuPercent  = [double]$p.PercentProcessorTime
                MemoryBytes = [double]$p.WorkingSetPrivate
            })
        }
    } catch { }
    return @($results | Sort-Object CpuPercent -Descending | Select-Object -First $Count)
}

function Get-WtopTopProcessesLinux {
    param([int]$Count)
    $now = Get-Date
    $hz = Get-WtopLinuxClockTicks
    $currentSample = @{}
    $results = [System.Collections.Generic.List[object]]::new()

    $pidDirs = Get-ChildItem /proc -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' }
    foreach ($pd in $pidDirs) {
        $procId = $pd.Name
        try {
            $statRaw = Get-Content "/proc/$procId/stat" -Raw -ErrorAction Stop
            # comm (field 2) is parenthesized and may itself contain spaces/parens, so split
            # on the LAST ')' rather than whitespace to find where the fixed fields resume.
            $openParen = $statRaw.IndexOf('(')
            $closeParen = $statRaw.LastIndexOf(')')
            if ($openParen -lt 0 -or $closeParen -lt $openParen) { continue }
            $name = $statRaw.Substring($openParen + 1, $closeParen - $openParen - 1)
            $rest = ($statRaw.Substring($closeParen + 2).Trim()) -split '\s+'
            if ($rest.Count -lt 14) { continue }
            # Fields after comm: state(0) ppid(1) ... utime(11) stime(12) - 0-indexed from state.
            $ticks = [uint64]$rest[11] + [uint64]$rest[12]
            $currentSample[$procId] = @{ Ticks = $ticks; Time = $now }

            $memKB = 0.0
            $rssLine = Get-Content "/proc/$procId/status" -ErrorAction SilentlyContinue |
                Where-Object { $_ -match '^VmRSS:\s*(\d+)\s*kB' } | Select-Object -First 1
            if ($rssLine -match '^VmRSS:\s*(\d+)\s*kB') { $memKB = [double]$Matches[1] }

            $cpuPercent = 0.0
            $prev = $script:PrevLinuxProcSample[$procId]
            if ($prev) {
                $tickDelta = $ticks - $prev.Ticks
                $timeDelta = ($now - $prev.Time).TotalSeconds
                if ($timeDelta -gt 0) {
                    $cpuPercent = [math]::Max(0.0, ($tickDelta / $hz) / $timeDelta * 100.0)
                }
            }

            $results.Add([pscustomobject]@{
                Pid         = [int]$procId
                Name        = $name
                CpuPercent  = $cpuPercent
                MemoryBytes = $memKB * 1KB
            })
        } catch {
            # Process exited between enumeration and read, or /proc/[pid] needs privileges
            # we don't have - either way, just skip it for this sample.
            continue
        }
    }

    $script:PrevLinuxProcSample = $currentSample
    return @($results | Sort-Object CpuPercent -Descending | Select-Object -First $Count)
}

Export-ModuleMember -Function @('Get-WtopTopProcesses')
