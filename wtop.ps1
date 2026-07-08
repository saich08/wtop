#Requires -Version 7.0
<#
.SYNOPSIS
    wtop - a btop-style live system telemetry viewer for the terminal.

.DESCRIPTION
    Shows live CPU (total + per-core), memory/swap, disk capacity/throughput, and GPU
    (NVIDIA + AMD) telemetry in a single auto-refreshing terminal dashboard.

.PARAMETER RefreshMs
    Milliseconds between samples. Default 1500.

.PARAMETER Once
    Render a single frame and exit, instead of looping. Useful for scripting/piping.

.PARAMETER Iterations
    Stop automatically after this many frames (0 = run until 'q' or Ctrl+C). Mainly for
    automated testing without an interactive terminal.

.PARAMETER NoGpu
    Skip GPU polling entirely (faster refresh on machines with no GPU tooling of interest).

.EXAMPLE
    ./wtop.ps1
.EXAMPLE
    ./wtop.ps1 -RefreshMs 2000
.EXAMPLE
    ./wtop.ps1 -Once
#>
[CmdletBinding()]
param(
    [int]$RefreshMs = 1000,
    [switch]$Once,
    [int]$Iterations = 0,
    [switch]$NoGpu
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$modulesPath = Join-Path $PSScriptRoot 'modules'
Import-Module (Join-Path $modulesPath 'Wtop.Common.psm1') -Force
Import-Module (Join-Path $modulesPath 'Wtop.Cpu.psm1') -Force
Import-Module (Join-Path $modulesPath 'Wtop.Memory.psm1') -Force
Import-Module (Join-Path $modulesPath 'Wtop.Disk.psm1') -Force
Import-Module (Join-Path $modulesPath 'Wtop.Gpu.psm1') -Force
Import-Module (Join-Path $modulesPath 'Wtop.Process.psm1') -Force
Import-Module (Join-Path $modulesPath 'Wtop.UI.psm1') -Force

Enable-WtopAnsiSupport

$script:cpuStatic = Get-WtopCpuStatic
$script:cpuHistory = [double[]]@()
$script:memHistory = [double[]]@()
$script:gpuHistories = @{}
$script:paused = $false
$script:refreshMs = [math]::Max(200, $RefreshMs)
$script:HistoryMax = 300
$script:lastFrameSize = $null

# First sample establishes deltas for rate-based counters (CPU/disk IO/per-process CPU on
# Linux); throw it away.
Get-WtopCpuUsage | Out-Null
Get-WtopDiskIO | Out-Null
Get-WtopTopProcesses | Out-Null

function Read-Metrics {
    $cpu = Get-WtopCpuUsage
    $mem = Get-WtopMemory
    $diskCap = @(Get-WtopDiskCapacity)
    $diskIo = @(Get-WtopDiskIO)
    $gpus = @(if ($NoGpu) { @() } else { Get-WtopGpuUsage })
    $processes = @(Get-WtopTopProcesses -Count 40)

    $script:cpuHistory = Add-WtopHistorySample -History $script:cpuHistory -Sample $cpu.Total -MaxLength $script:HistoryMax
    $script:memHistory = Add-WtopHistorySample -History $script:memHistory -Sample $mem.Percent -MaxLength $script:HistoryMax
    foreach ($g in $gpus) {
        $existing = [double[]]@(if ($script:gpuHistories.ContainsKey($g.Index)) { $script:gpuHistories[$g.Index] } else { @() })
        $sample = if ($null -ne $g.UtilizationPercent) { $g.UtilizationPercent } else { 0.0 }
        $script:gpuHistories[$g.Index] = Add-WtopHistorySample -History $existing -Sample $sample -MaxLength $script:HistoryMax
    }

    return [pscustomobject]@{
        CpuStatic     = $script:cpuStatic
        Cpu           = $cpu
        CpuHistory    = $script:cpuHistory
        Memory        = $mem
        MemHistory    = $script:memHistory
        DiskCapacity  = $diskCap
        DiskIO        = $diskIo
        Gpus          = $gpus
        GpuHistories  = $script:gpuHistories
        Processes     = $processes
    }
}

function Show-Frame {
    param($Metrics)
    $size = Get-WtopTerminalSize
    $options = [pscustomobject]@{
        Width     = $size.Width
        Height    = $size.Height
        RefreshMs = $script:refreshMs
        Paused    = $script:paused
    }
    $frame = Format-WtopFrame -Metrics $Metrics -Options $options

    # Clearing the whole screen before every redraw (`e[H`e[J) blanks it for a moment
    # before the new frame lands, which reads as a visible flicker/dark-blip on slower
    # terminals (esp. Windows conhost). Instead, home the cursor and overwrite in place,
    # then erase only what's left over past the new frame's extent (e.g. one frame had
    # more processes/GPUs than the next). Only do a full clear on resize, since stale
    # content at old column offsets could otherwise survive an overwrite.
    $sizeChanged = (-not $script:lastFrameSize) -or
        ($script:lastFrameSize.Width -ne $size.Width) -or
        ($script:lastFrameSize.Height -ne $size.Height)
    $script:lastFrameSize = $size

    $clearPrefix = if ($sizeChanged) { "`e[2J`e[H" } else { "`e[H" }
    [Console]::Out.Write($clearPrefix + $frame + "`e[0J")
}

function Read-PendingKeys {
    # Non-blocking: drains any keys typed since the last frame. Silently no-ops when
    # input isn't available (e.g. redirected/non-interactive stdin during testing).
    try {
        while ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            switch ($key.KeyChar) {
                'q' { return 'quit' }
                'Q' { return 'quit' }
                'p' { $script:paused = -not $script:paused }
                'P' { $script:paused = -not $script:paused }
                'r' { $script:cpuHistory = [double[]]@(); $script:memHistory = [double[]]@(); $script:gpuHistories = @{} }
                'R' { $script:cpuHistory = [double[]]@(); $script:memHistory = [double[]]@(); $script:gpuHistories = @{} }
                '+' { $script:refreshMs = [math]::Min(10000, $script:refreshMs + 250) }
                '=' { $script:refreshMs = [math]::Min(10000, $script:refreshMs + 250) }
                '-' { $script:refreshMs = [math]::Max(200, $script:refreshMs - 250) }
                '_' { $script:refreshMs = [math]::Max(200, $script:refreshMs - 250) }
            }
        }
    } catch { }
    return $null
}

$cursorHidden = $false
try {
    try { [Console]::CursorVisible = $false; $cursorHidden = $true } catch { }

    if ($Once) {
        $metrics = Read-Metrics
        Show-Frame -Metrics $metrics
        [Console]::Out.Write("`n")
    } else {
        $frameCount = 0
        while ($true) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()

            if (-not $script:paused) {
                $metrics = Read-Metrics
            } elseif (-not (Get-Variable -Name metrics -Scope Script -ErrorAction SilentlyContinue)) {
                $metrics = Read-Metrics
            }
            Show-Frame -Metrics $metrics

            $frameCount++
            if ($Iterations -gt 0 -and $frameCount -ge $Iterations) { break }

            $action = Read-PendingKeys
            if ($action -eq 'quit') { break }

            $elapsedMs = $sw.Elapsed.TotalMilliseconds
            $sleepMs = $script:refreshMs - $elapsedMs
            if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }

            $action = Read-PendingKeys
            if ($action -eq 'quit') { break }
        }
    }
} finally {
    if ($cursorHidden) { try { [Console]::CursorVisible = $true } catch { } }
    [Console]::Out.Write((Get-WtopAnsiReset) + "`n")
}
