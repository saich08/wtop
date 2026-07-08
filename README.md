# wtop

A `btop`-style live system telemetry dashboard for the terminal, written in PowerShell.
Shows CPU (total + per-core), memory/swap, disk capacity/throughput, and GPU utilization
in one auto-refreshing view. Runs on PowerShell 7+, on both Windows and Linux.

## Usage

```powershell
./wtop.ps1                      # default: refresh every 1.5s
./wtop.ps1 -RefreshMs 1000      # refresh every second
./wtop.ps1 -Once                # render a single frame and exit (scripting/piping)
./wtop.ps1 -NoGpu               # skip GPU polling entirely
```

Keys while running:

| Key   | Action                     |
|-------|----------------------------|
| `q`   | quit                       |
| `p`   | pause / resume             |
| `+`/`-` | adjust refresh rate      |
| `r`   | reset history graphs       |

## Requirements

- PowerShell 7.0+ (`pwsh`). Windows Terminal or another ANSI-capable terminal is
  recommended; legacy `conhost` is supported via an explicit VT-mode enable at startup.

## GPU support

GPU telemetry is gathered from whichever source is available, in this order:

1. **NVIDIA** — `nvidia-smi` (ships with every NVIDIA driver, Windows and Linux). Gives
   utilization, memory, temperature, and power draw.
2. **AMD on Linux** — reads the `amdgpu` kernel driver's sysfs nodes directly
   (`/sys/class/drm/cardN/device/{gpu_busy_percent,mem_info_vram_*}` and the adjacent
   `hwmon` node for temperature/power). No extra tooling required.
3. **Any vendor on Windows without a CLI (AMD/Intel, or NVIDIA without `nvidia-smi` on
   PATH)** — falls back to the same `GPU Engine` / `GPU Adapter Memory` performance
   counters Task Manager's Performance > GPU tab uses. Works out of the box without
   vendor software installed. Utilization is approximated the way Task Manager does it
   (max across engine types, summed per type across processes); on multi-GPU systems,
   matching a counter's LUID back to a specific adapter isn't exposed by any public API,
   so adapters are matched positionally — exact for the common single discrete-GPU case.

If no GPU or telemetry source is found, the GPU panel says so rather than showing
fabricated numbers. Fields a given source can't supply (e.g. temperature/power from the
Windows counters, or utilization on a suspended AMD sysfs node) show `N/A`.

## Layout

The screen is split left-to-right: CPU/Memory/Disk/GPU stack in the left two-thirds
(each box at its natural size), and a live top-processes-by-CPU panel fills the right
third, its row count matched to the total height of the left column. A minimum terminal
width is needed for this to stay legible - narrow columns fall back to truncating long
names/titles (with an ellipsis) rather than breaking box alignment.
Windows uses `Win32_PerfFormattedData_PerfProc_Process`; Linux computes each process's
CPU% itself from `/proc/[pid]/stat` deltas (top/htop convention: percent of one core, so
a process busy across 2 cores reads ~200%).

## Project layout

```
wtop.ps1              entry point: arg parsing, main loop, key handling
modules/
  Wtop.Common.psm1    formatting, ANSI color, progress bars, sparklines
  Wtop.Cpu.psm1       CPU identity + live per-core/total usage
  Wtop.Memory.psm1    RAM + swap/page-file usage
  Wtop.Disk.psm1      volume capacity + per-disk read/write throughput
  Wtop.Process.psm1   top processes by CPU usage
  Wtop.Gpu.psm1       GPU usage (NVIDIA/AMD, see above)
  Wtop.UI.psm1        box layout and frame rendering
```

## Known limitations

- Windows `Win32_VideoController.AdapterRAM` is a 32-bit field and can misreport total
  VRAM on cards with >4GB on some driver/OS combinations; this only affects the
  Windows-counters fallback path (NVIDIA via `nvidia-smi` and AMD-on-Linux via sysfs
  report accurate totals).
- No ROCm (`rocm-smi`/`amd-smi`) integration — AMD support relies on `amdgpu` sysfs
  (Linux) and OS-level perf counters (Windows), which cover utilization/memory/temp/power
  without requiring ROCm to be installed.
