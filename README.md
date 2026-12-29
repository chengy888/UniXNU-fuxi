# UniXNU fuxi

Part of [UniXNU](https://github.com/UniXNU/UniXNU). Xiaomi 13 (`fuxi`, SM8550), built on [UniXNU-sm8550-common](https://github.com/UniXNU/UniXNU-sm8550-common) and [uefi-fuxi](https://github.com/UniXNU/uefi-fuxi).

Target: **iOS 27.0.1 (`24A446`, V57AP)** — 16 KiB CPU / 4 KiB GPU hybrid, `NativeMetal`, locked 120 Hz DPU 9.0 UBWC 4.0 scanout, pure-kernel audio/haptics/camera/sensors/baseband, and `AppleAuthStore`.

## Build & Boot

1. Run `.github/workflows/package.yml` (`macos-26`, `ram=12gb`; optional `root_image=true` for first-time `userdata-root-sparse.img` generation). Official HyperOS firmware inputs are extracted automatically.
2. First install (12+256 GB LUN 0 `userdata`):
   ```sh
   fastboot flash userdata userdata-root-sparse.img
   fastboot reboot bootloader
   ```
3. Boot:
   ```sh
   fastboot boot boot.img
   ```

Subsystem status and hardware verification records are maintained in [porting.toml](porting.toml).

## Changelog

### 2026-12-28
- **Ultimate Benchmark / CPU / GPU / DPU Scheduling, `GpuPowerProbe` Wake-Clock Fix & 3-Mode Performance Settings Sync (`ThermalPolicy.h`, `CpuFreqProbe.cpp`, `GpuDcvsPolicy.h`, `GpuPowerProbe.cpp`, `NativeMetal` `fuxi/perf-ultimate`, `QcomDpu9FuxiScanout.cpp`)**:
  - Rebased `NativeMetal` onto `UniXNU/NativeMetal` `origin/main` (including `fuxi/ycbcr-csc-turnip`, PR #138 A740 VSC GMEM, PR #140, PR #144 direct GPU ring IB1 / O(1) `batch_builder` / RO GlobalAddr `ACCESS_CAN_REORDER` / fast static-init prologue, and PR #145 `_hasIosurfaceBacking` fastpath) with all fuxi perf/WebGPU fixes, ported `metal-plan` O(1) pass-hoist first-slot indexing & narrowed Clean-state cache maintenance (50/50 Rust tests passing), fixed Fragment `ir3_nosalu` routing, prioritized prebuilt `/System/Library/Extensions/msl-modules`, added bounded in-memory `NMV2AirMemCache` (512 entries / 16 MiB) + `NMV2MslMemCache` parsed `NMV2Library` shallow-copy reuse, and raised client `_pipelineCache` from 128 to 256.
  - Fixed a hidden `GpuPowerProbe.cpp` screen-off/wake desync bug where `fuxi_gpu_display_power(false)` → `sheng_gpu_sleep_quiesce()` voted GMU to L1 (220 MHz) without updating `gpuDcvsLoop()`'s local `cur`, leaving `extreme_perf=1` stuck at 220 MHz after wake; also gated `extreme_perf` L8 floor off while `panelOff` is true to eliminate screen-off power draw.
  - Synced 3-mode Performance Settings (`Power Save` / `Balanced` / `Performance`) with mode-aware LPDDR5X `MemBCM` tiering (`sheng_cpufreq_mem_tier_ex` fixing 1T Gold memory starvation while preserving Tier-0 idle), 3-mode `fastRampBusy` / `boostBusyMin` / Prime X3 3.187 GHz burst ceiling under Xiaomi official skin-temp protection, and 3-mode GPU DCVS active/idle floors.
  - Preserved bootloader `VIG_0` LLCC `kSsppSysCache` configuration across all active DPU 9.0 SSPP pipes in `QcomDpu9FuxiScanout.cpp` (14/14 DPU host suites passing).
  - Hardware verified on Xiaomi 13 (`fuxi`, SM8550, Safari `UniXNU-Bench`): Overall **`6,861 → 10,229` (+49.1%)**, CPU 1T/NT **`2,391/7,122 → 2,429/7,738`** (99% sustained), Memory **`3,986 (170.8 ns) → 4,536 (138.7 ns)`**, GPU **`18,672 → 60,828` (+226%)**, `16-Shader PSO Compile` **`1,173 (81.0 ms/PSO) → 12,773 (7.44 ms/PSO)` (10.9×)**.
- **APNs `apsd` P12 Push Restoration (`upstream-patches/AppleAuthStore-fuxi-prefs.patch`)**:
  - Merged `backup/pre-upstream-4k` APNs fixes into `AppleAuthStoreCompat.mm`: added metaclass (`+`) fallback hooks for all 4 `APSIdentityUtilities` methods (`baaPushIdentityEnabled`, `useMultiIdentityProvider`, `deviceIdentitySupported`, `albertIdentitySupported`), restored all 5 P12/pass search paths (`/private/var/db/unixnu-auth`, `/usr/lib`, `/private/var/ngpu/fp-engines`, `/private/var/hakios_sapd`, `/private/var/mobile/Library/ApplePushService`), and relaxed `0644`/`0640` stat checks so imported P12 identities load cleanly in `apsd`.
- **Xiaomi Official Battery Health in Settings → Battery → Battery Health & Charging (`package/jb/FuxiDisplayWake.m`)**:
  - Wired Xiaomi 13 HyperOS 3 (`com.miui.securitycenter.apk`) official battery health logic into **Settings → Battery → Battery Health & Charging (`设置 → 电池 → 电池健康与充电`)** via `libfuxi-display-wake.dylib` using live `IOKit` `AppleSmartBattery` BMS telemetry (`FullChargeCapacity / DesignCapacity`, 4-tier health/temperature status, and `SpringBoard` per-day `IsCharging` rising-edge counter), displaying in exact top-to-bottom order (auto-refreshing every 3 s): **电池健康度**, **电池温度**, **今日充电次数**, **出厂设计容量**, and **实际电池容量**.
- **iOS Settings → General → Performance Settings UI & Extreme Thermal / Extreme Performance Switches (`package/jb/FuxiDisplayWake.m`, `package/{BootDiagExport.c,CpuFreqProbe.cpp,GpuPowerProbe.cpp}`)**:
  - Injected **Performance Settings (`性能设置`)** into **Settings → General (`设置 → 通用`)** via `libfuxi-display-wake.dylib` (same architecture as Tap-to-Wake), featuring a CoreGraphics dual-layer flame icon that smoothly transitions color (**Blue** = Power Save, **Green** = Balanced, **Red** = Performance), a 3-stop pill slider (`FuxiPillSlider`) bound to `kern.fuxi_power_mode` (`1 / 0 / 2`), and two toggle switches for **Extreme Thermal (`极限温控`, `kern.fuxi_extreme_thermal`)** and **Extreme Performance (`极限性能`, `kern.fuxi_extreme_perf`)** with automatic boot restoration in `SpringBoard`.
  - Hardware verified on Xiaomi 13 (`fuxi`, `fuxi-selfcheck` 13/13 PASS + `fuxi-bench --gpu --quick`): CPU `4M ALU` scales monotonically **`22.2 ms` (Power Save) → `18.2 ms` (Balanced) → `15.5 ms` (Performance) → `13.4 ms` (Extreme)**; GPU FP32/FP16 scales **`734.4 / 1,503.4 GFLOPS` (Power Save 475 MHz) → `1,056.9 / 2,143.9 GFLOPS` (Balanced 680 MHz) → `1,057.9 / 2,156.1 GFLOPS` (Performance 680 MHz + +5 °C)**.
- **Official Xiaomi 13 3-Mode Thermal Policy (±5 °C Steps) & 3-Mode CPU/GPU Scheduler (`package/{ThermalPolicy.h,GpuDcvsPolicy.h,CpuFreqSnapshot.h,CpuFreqProbe.cpp,ShengBattery.cpp,BootDiagExport.c}`)**:
  - Replaced CPU/skin thermal throttling with the official decrypted Xiaomi 13 HyperOS 3 (`OS3.0.309.0`) `thermal-normal.conf` virtual-skin curve (`CPU0: 45/48 °C`, `CPU3: 39..50 °C` 9-step, `CPU7: 39..48 °C` 7-step with hysteresis, fed by `ShengBattery.cpp` `fuxi_virtual_skin_mc`) as **Balanced (`mode=0`)**, shifted **`-5 °C`** for **Power Save (`mode=1`)** and **`+5 °C`** for **Performance (`mode=2`)** (matching GPU `max_mc = 90 / 95 / 100 °C` and CPU turbo thresholds).
  - Kept the `v11` scheduler as **Balanced (`mode=0`)**, stepped CPU & GPU down 1 tier for **Power Save (`mode=1`)** (no turbo, `HID_GENTLE`, `L3_MIN`, GPU `1/1/5 = 220/220/475 MHz`), and stepped CPU & GPU up 1 tier for **Performance (`mode=2`)** (`fastRamp=550`, `boostBusyMin=600/750`, `frame_pct >= 80/90/100%`, `L3_MAX`, `MemBCM max_tier=2`, `gameKnee`/`antiLmh` bypassed, `downHold=200/96/64 ms`, GPU `3/5/8 = 348/475/680 MHz`).
  - Exported live runtime switching via `sysctl -w kern.fuxi_power_mode=0|1|2` (`0=Balanced`, `1=Power Save`, `2=Performance`; rejects invalid values with `EINVAL`), verified by host unit tests and live `fastboot boot` on Xiaomi 13 (`fuxi`).
- **Zero-Performance-Loss Power Optimization (`package/BootWatchdogPolicy.c`, `package/CpuFreqProbe.cpp`)**:
  - Added ANE-absent `com.apple.intelligenceflow.intelligenceflowd` to `always_disabled_jobs[]` and gated `com.apple.cameracaptured` off when `cam=0` (matching `modem=0` → `CommCenter`, keeping `cam=1` 100% enabled; both overridable via `enable-jobs=`).
  - Tuned UFS 4.0 Auto-Hibern8 from `15 ms` to `5 ms` (`native-ufs-ah8=5`, 3× faster M-PHY sleep, zero throughput loss).
  - Tightened non-framing idle step-down holds in `CpuFreqProbe.cpp` (`downHoldNs` / `l3DownNs` `64 → 32 ms`, bright-save `memDownHoldNs` `240 → 120 ms`, `brightQuiet` poll `32 → 50 ms` with 0 ms HID wake, non-quiet `eMinMHz` `768 → 595 MHz`) while preserving full gaming/framing/benchmark holds.
  - Hardware verified on Xiaomi 13 (`fuxi`): settled bright-screen idle net battery draw dropped from **`-1,985 mA / -8,416 mW` (`44.9 °C`)** to **`-24 mA / -102.6 mW` (`32.9 °C`)** with all domains resting at minimum hardware OPP (`d0=307.2 MHz`, `d1=499.2 MHz`, `d2=595.2 MHz`, `L3=307.2 MHz`, `MemBCM=Tier 0`, `GPU=220 MHz L1`, `UFS AH8=5 ms`, `Wi-Fi ASPM=L1`, `PSCI err=0`), and zero benchmark regression (`LPDDR5X Write 59.22 GB/s / Triad 41.00 GB/s`, `UFS 4.0 Seq Read 3,650.7 MB/s / Write 2,759.4 MB/s`).
