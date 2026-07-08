#Requires -Version 7.0
<#
  Wtop.Gpu.psm1
  Live GPU utilization/memory/temp/power for NVIDIA and AMD, on Windows and Linux.

  Strategy, in priority order per adapter:
    1. nvidia-smi        - NVIDIA, both OSes. Ships with every NVIDIA driver; stable CSV output.
    2. amdgpu sysfs       - AMD, Linux only. Kernel-exposed counters, no extra tooling required.
    3. GPU perf counters  - Windows only, any vendor without a CLI (AMD/Intel, or NVIDIA without
                            nvidia-smi on PATH). This is the same OS mechanism Task Manager's GPU
                            tab uses, so it works out of the box without vendor software installed.
#>

Set-StrictMode -Version Latest

function Get-WtopGpuUsage {
    <#
      Returns an array of unified GPU usage objects:
      Index, Name, Vendor, UtilizationPercent, MemoryUsedBytes, MemoryTotalBytes,
      TemperatureC, PowerWatts, Source. Numeric fields are $null when a value isn't
      available from the active data source (rendered as "N/A" by the UI).
    #>
    $results = [System.Collections.Generic.List[object]]::new()
    $nvidiaNames = [System.Collections.Generic.List[string]]::new()

    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        foreach ($g in (Get-WtopNvidiaGpus)) {
            $results.Add($g)
            $nvidiaNames.Add($g.Name)
        }
    }

    if (-not (Get-WtopIsWindows)) {
        foreach ($g in (Get-WtopAmdGpusLinux)) { $results.Add($g) }
    } else {
        foreach ($g in (Get-WtopWindowsGenericGpus -ExcludeNameSubstrings $nvidiaNames.ToArray())) {
            $results.Add($g)
        }
    }

    for ($i = 0; $i -lt $results.Count; $i++) { $results[$i].Index = $i }
    return $results.ToArray()
}

function Get-WtopNvidiaGpus {
    $results = [System.Collections.Generic.List[object]]::new()
    try {
        $fields = 'index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw'
        $csv = & nvidia-smi "--query-gpu=$fields" --format=csv,noheader,nounits 2>$null
        foreach ($line in $csv) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $f = @($line -split ',\s*')
            if ($f.Count -lt 7) { continue }
            $power = $null
            if ($f[6] -match '^[\d.]+$') { $power = [double]$f[6] }
            $results.Add([pscustomobject]@{
                Index              = [int]$f[0]
                Name               = $f[1].Trim()
                Vendor             = 'NVIDIA'
                UtilizationPercent = [double]$f[2]
                MemoryUsedBytes    = [double]$f[3] * 1MB
                MemoryTotalBytes   = [double]$f[4] * 1MB
                TemperatureC       = [double]$f[5]
                PowerWatts         = $power
                Source             = 'nvidia-smi'
            })
        }
    } catch { }
    return $results.ToArray()
}

function Read-WtopSysfsValue {
    <#
      Reads a single-line numeric sysfs file. amdgpu returns EBUSY on some nodes
      (e.g. gpu_busy_percent, hwmon temp/power) while the GPU is runtime-suspended;
      that surfaces as a read error here and is treated as "value unavailable".
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    try {
        $raw = (Get-Content $Path -ErrorAction Stop | Select-Object -First 1)
        if ($null -eq $raw) { return $null }
        $raw = $raw.Trim()
        if ($raw -match '^-?\d+$') { return [int64]$raw }
        return $null
    } catch {
        return $null
    }
}

function Get-WtopLinuxGpuName {
    param(
        [Parameter(Mandatory)][string]$DevicePath,
        [Parameter(Mandatory)][string]$FallbackVendor
    )
    try {
        $ueventPath = Join-Path $DevicePath 'uevent'
        if ((Test-Path $ueventPath) -and (Get-Command lspci -ErrorAction SilentlyContinue)) {
            $slotLine = Get-Content $ueventPath -ErrorAction Stop | Where-Object { $_ -match '^PCI_SLOT_NAME=' }
            if ($slotLine -match '^PCI_SLOT_NAME=(?:0000:)?(.+)$') {
                $slot = $Matches[1]
                $lspciOut = & lspci -mm -s $slot 2>$null
                if ($lspciOut) {
                    $quoted = [regex]::Matches(($lspciOut -join ' '), '"([^"]*)"') | ForEach-Object { $_.Groups[1].Value }
                    # lspci -mm field order: Slot Class Vendor Device [SVendor SDevice]; index 2 is the device/model name.
                    if ($quoted.Count -ge 3) { return $quoted[2] }
                }
            }
        }
    } catch { }
    return "$FallbackVendor GPU"
}

function Get-WtopAmdGpusLinux {
    $results = [System.Collections.Generic.List[object]]::new()
    $cardDirs = @(Get-ChildItem /sys/class/drm -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^card\d+$' })

    foreach ($card in $cardDirs) {
        $devPath = Join-Path $card.FullName 'device'
        $vendorFile = Join-Path $devPath 'vendor'
        if (-not (Test-Path $vendorFile)) { continue }
        $vendorId = (Get-Content $vendorFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if (-not $vendorId -or $vendorId.Trim() -ne '0x1002') { continue }

        $index = 0
        [void][int]::TryParse(($card.Name -replace 'card', ''), [ref]$index)

        $busy = Read-WtopSysfsValue (Join-Path $devPath 'gpu_busy_percent')
        $vramUsed = Read-WtopSysfsValue (Join-Path $devPath 'mem_info_vram_used')
        $vramTotal = Read-WtopSysfsValue (Join-Path $devPath 'mem_info_vram_total')

        $temp = $null
        $power = $null
        $hwmonRoot = Join-Path $devPath 'hwmon'
        $hwmon = Get-ChildItem $hwmonRoot -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hwmon) {
            $tempRaw = Read-WtopSysfsValue (Join-Path $hwmon.FullName 'temp1_input')
            if ($null -ne $tempRaw) { $temp = $tempRaw / 1000.0 }
            $powerRaw = Read-WtopSysfsValue (Join-Path $hwmon.FullName 'power1_average')
            if ($null -ne $powerRaw) { $power = $powerRaw / 1000000.0 }
        }

        $results.Add([pscustomobject]@{
            Index              = $index
            Name               = Get-WtopLinuxGpuName -DevicePath $devPath -FallbackVendor 'AMD'
            Vendor             = 'AMD'
            UtilizationPercent = if ($null -ne $busy) { [double]$busy } else { $null }
            MemoryUsedBytes    = if ($null -ne $vramUsed) { [double]$vramUsed } else { $null }
            MemoryTotalBytes   = if ($null -ne $vramTotal) { [double]$vramTotal } else { $null }
            TemperatureC       = $temp
            PowerWatts         = $power
            Source             = 'amdgpu-sysfs'
        })
    }
    return $results.ToArray()
}

function Get-WtopWindowsGenericGpus {
    <#
      Fallback for any adapter not already covered by a vendor CLI: reads the Windows
      "GPU Engine" / "GPU Adapter Memory" performance counters (the same data source
      Task Manager's Performance > GPU tab uses), so AMD/Intel/NVIDIA-without-nvidia-smi
      all get live utilization + memory without requiring vendor tools to be installed.
    #>
    param([string[]]$ExcludeNameSubstrings = @())

    $results = [System.Collections.Generic.List[object]]::new()
    try {
        $videoControllers = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
    } catch {
        $videoControllers = @()
    }

    $candidates = @($videoControllers | Where-Object {
        $name = $_.Name
        -not ($ExcludeNameSubstrings | Where-Object { $name -like "*$_*" })
    })
    if ($candidates.Count -eq 0) { return $results.ToArray() }

    $engineSamples = @()
    $memSamples = @()
    try { $engineSamples = (Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction Stop).CounterSamples } catch { }
    try { $memSamples = (Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples } catch { }

    # Task Manager approximates per-adapter "GPU" % as the max, across engine *types*
    # (3D, Copy, VideoDecode, ...), of the per-type totals summed over processes - not a
    # flat sum of every engine instance, which would double-count concurrent 3D+Copy work.
    $utilByLuidAndType = @{}
    foreach ($s in $engineSamples) {
        if ($s.InstanceName -match 'luid_(0x[0-9A-Fa-f]+_0x[0-9A-Fa-f]+).*engtype_(\w+)') {
            $key = "$($Matches[1])|$($Matches[2])"
            if (-not $utilByLuidAndType.ContainsKey($key)) { $utilByLuidAndType[$key] = 0.0 }
            $utilByLuidAndType[$key] += $s.CookedValue
        }
    }
    $utilByLuid = @{}
    foreach ($key in $utilByLuidAndType.Keys) {
        $luid = ($key -split '\|')[0]
        $val = [math]::Min(100.0, $utilByLuidAndType[$key])
        if (-not $utilByLuid.ContainsKey($luid) -or $val -gt $utilByLuid[$luid]) { $utilByLuid[$luid] = $val }
    }

    $memByLuid = @{}
    foreach ($s in $memSamples) {
        if ($s.InstanceName -match 'luid_(0x[0-9A-Fa-f]+_0x[0-9A-Fa-f]+)') {
            $luid = $Matches[1]
            if (-not $memByLuid.ContainsKey($luid)) { $memByLuid[$luid] = 0.0 }
            $memByLuid[$luid] += $s.CookedValue
        }
    }

    # Perf-counter luids can't be reliably mapped back to a specific Win32_VideoController
    # instance via any public API, so multi-adapter systems are matched positionally
    # (enumeration order). Exact for the common single discrete-GPU case.
    $luids = @($utilByLuid.Keys | Sort-Object)
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $vc = $candidates[$i]
        $vendor = 'Unknown'
        if ($vc.PNPDeviceID -match 'VEN_(\w{4})') { $vendor = Get-WtopVendorFromId -VendorId $Matches[1] }

        $util = $null
        $mem = $null
        if ($i -lt $luids.Count) {
            $luid = $luids[$i]
            $util = $utilByLuid[$luid]
            if ($memByLuid.ContainsKey($luid)) { $mem = $memByLuid[$luid] }
        }

        $results.Add([pscustomobject]@{
            Index              = $i
            Name               = $vc.Name
            Vendor             = $vendor
            UtilizationPercent = $util
            MemoryUsedBytes    = $mem
            MemoryTotalBytes   = if ($vc.AdapterRAM) { [double]$vc.AdapterRAM } else { $null }
            TemperatureC       = $null
            PowerWatts         = $null
            Source             = 'windows-counters'
        })
    }
    return $results.ToArray()
}

Export-ModuleMember -Function @('Get-WtopGpuUsage')
