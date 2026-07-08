#Requires -Version 7.0
<#
  Wtop.Disk.psm1
  Disk capacity (per volume/mount) and aggregate read/write throughput.
#>

Set-StrictMode -Version Latest

# Previous /proc/diskstats sample for Linux rate computation: @{ "<dev>" = @{ ReadBytes; WriteBytes; Time } }
$script:PrevLinuxDiskStat = @{}
$script:PrevLinuxDiskStatTime = $null

function Get-WtopDiskCapacity {
    <#
      Returns an array of @{ Name; UsedBytes; TotalBytes; Percent } for real, mounted volumes.
    #>
    if (Get-WtopIsWindows) {
        $disks = Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop
        return @($disks | ForEach-Object {
            $total = [double]$_.Size
            $free = [double]$_.FreeSpace
            $used = $total - $free
            [pscustomobject]@{
                Name       = $_.DeviceID
                UsedBytes  = $used
                TotalBytes = $total
                Percent    = if ($total -gt 0) { ($used / $total) * 100.0 } else { 0.0 }
            }
        })
    } else {
        return Get-WtopDiskCapacityLinux
    }
}

function Get-WtopDiskCapacityLinux {
    $excludedFsTypes = 'tmpfs', 'devtmpfs', 'overlay', 'squashfs', 'proc', 'sysfs', 'cgroup', 'cgroup2',
        'devpts', 'securityfs', 'pstore', 'debugfs', 'mqueue', 'tracefs', 'configfs', 'fusectl',
        'binfmt_misc', 'autofs', 'ramfs', 'efivarfs', 'bpf', 'nsfs', 'rpc_pipefs'

    $results = [System.Collections.Generic.List[object]]::new()
    try {
        $dfOutput = df -k -P 2>/dev/null | Select-Object -Skip 1
        $mountFsTypes = @{}
        foreach ($line in (Get-Content /proc/mounts -ErrorAction SilentlyContinue)) {
            $p = $line -split '\s+'
            if ($p.Count -ge 3) { $mountFsTypes[$p[1]] = $p[2] }
        }

        foreach ($line in $dfOutput) {
            $cols = ($line -split '\s+')
            if ($cols.Count -lt 6) { continue }
            $sizeKB = [double]$cols[1]
            $usedKB = [double]$cols[2]
            $mountPoint = ($cols[5..($cols.Count - 1)] -join ' ')
            if ($sizeKB -le 0) { continue }
            $fsType = $mountFsTypes[$mountPoint]
            if ($fsType -and ($excludedFsTypes -contains $fsType)) { continue }

            $results.Add([pscustomobject]@{
                Name       = $mountPoint
                UsedBytes  = $usedKB * 1KB
                TotalBytes = $sizeKB * 1KB
                Percent    = ($usedKB / $sizeKB) * 100.0
            })
        }
    } catch { }
    return $results.ToArray()
}

function Get-WtopDiskIO {
    <#
      Returns per-physical-disk read/write throughput in bytes/sec: array of
      @{ Name; ReadBytesPerSec; WriteBytesPerSec }. First call after import returns 0s
      on Linux since it establishes the baseline sample.
    #>
    if (Get-WtopIsWindows) {
        $counters = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfDisk_PhysicalDisk -ErrorAction Stop
        return @($counters | Where-Object { $_.Name -ne '_Total' } | ForEach-Object {
            [pscustomobject]@{
                Name             = $_.Name
                ReadBytesPerSec  = [double]$_.DiskReadBytesPersec
                WriteBytesPerSec = [double]$_.DiskWriteBytesPersec
            }
        })
    } else {
        return Get-WtopDiskIOLinux
    }
}

function Get-WtopDiskIOLinux {
    $now = Get-Date
    $results = [System.Collections.Generic.List[object]]::new()
    $currentSample = @{}

    try {
        foreach ($line in Get-Content /proc/diskstats -ErrorAction Stop) {
            $f = ($line -split '\s+') | Where-Object { $_ -ne '' }
            if ($f.Count -lt 14) { continue }
            $devName = $f[2]
            # Only whole physical/virtual block devices, skip partitions (sda1, nvme0n1p1) and loop/ram devices.
            if ($devName -match '^(loop|ram|dm-)') { continue }
            if ($devName -match '^(sd[a-z]+|vd[a-z]+|xvd[a-z]+)\d+$') { continue }
            if ($devName -match '^nvme\d+n\d+p\d+$') { continue }

            $sectorsRead = [uint64]$f[5]
            $sectorsWritten = [uint64]$f[9]
            $readBytes = $sectorsRead * 512
            $writeBytes = $sectorsWritten * 512
            $currentSample[$devName] = @{ ReadBytes = $readBytes; WriteBytes = $writeBytes }
        }
    } catch { }

    $elapsed = 1.0
    if ($script:PrevLinuxDiskStatTime) {
        $elapsed = [math]::Max(0.001, ($now - $script:PrevLinuxDiskStatTime).TotalSeconds)
    }

    foreach ($dev in $currentSample.Keys) {
        $cur = $currentSample[$dev]
        $prev = $script:PrevLinuxDiskStat[$dev]
        $readRate = 0.0
        $writeRate = 0.0
        if ($prev) {
            $readRate = [math]::Max(0.0, ($cur.ReadBytes - $prev.ReadBytes) / $elapsed)
            $writeRate = [math]::Max(0.0, ($cur.WriteBytes - $prev.WriteBytes) / $elapsed)
        }
        $results.Add([pscustomobject]@{
            Name             = $dev
            ReadBytesPerSec  = $readRate
            WriteBytesPerSec = $writeRate
        })
    }

    $script:PrevLinuxDiskStat = $currentSample
    $script:PrevLinuxDiskStatTime = $now
    return $results.ToArray()
}

Export-ModuleMember -Function @(
    'Get-WtopDiskCapacity',
    'Get-WtopDiskIO'
)
