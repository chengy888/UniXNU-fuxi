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
- **Ultimate Benchmark / CPU / GPU / DPU Scheduling & 3-Mode Performance Settings Sync (`ThermalPolicy.h`, `CpuFreqProbe.cpp`, `GpuDcvsPolicy.h`, `NativeMetal` `fuxi/perf-ultimate`, `QcomDpu9FuxiScanout.cpp`)**:
  - Rebased `NativeMetal` onto `UniXNU/NativeMetal` `origin/main` (including `fuxi/ycbcr-csc-turnip`, PR #138 A740 VSC GMEM, PR #140, PR #144 direct GPU ring IB1 / O(1) `batch_builder` / RO GlobalAddr `ACCESS_CAN_REORDER` / fast static-init prologue, and PR #145 `_hasIosurfaceBacking` fastpath) with all fuxi perf/WebGPU fixes plus ported `metal-plan` O(1) pass-hoist first-slot indexing and narrowed Clean-state cache maintenance (50/50 Rust tests passing).
  - Synced 3-mode Performance Settings (`Power Save` / `Balanced` / `Performance`) with mode-aware LPDDR5X `MemBCM` tiering (`sheng_cpufreq_mem_tier_ex` fixing 1T Gold memory starvation while preserving Tier-0 idle), 3-mode `fastRampBusy` / `boostBusyMin` / Prime X3 3.187 GHz burst ceiling under Xiaomi official skin-temp protection, and 3-mode GPU DCVS active/idle floors.
  - Preserved bootloader `VIG_0` LLCC `kSsppSysCache` configuration across all active DPU 9.0 SSPP pipes in `QcomDpu9FuxiScanout.cpp` (14/14 DPU host suites passing).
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

### 2026-12-27
- **UFS 4.0 8-Deep Pipelined `readv`/`writev` & Native LPDDR5X-8533 Verification (`UniXNU/ShengUfs#27`, `UniXNU/RamBlock#10`, Zero-Extra-RAM, Zero-Power-Increase)**:
  - `drivers/ShengUfs` (`RootCommands.h`, `NativeUfs.cpp`): Added 8-deep pipelined `hostWriteRuns()` / `native_ufs_store_writev[_cached]()` and raised `kReadPipe` from 4 to 8 (verified with ASan+UBSan `tests/RootCommands.cpp`).
  - `UniXNU/RamBlock` (`DirectDisk.h`, `NativeRamBlock.cpp`, `Test/direct.cpp`): Added `DirectWriteRun` / `StoreOps::writev()` and widened `kReadExtra` from 3 to 7 so both direct reads and writes pipeline up to `8 × 256 KiB` (2 MiB, QD=8) with zero extra stage-pool RAM (verified with ASan+UBSan `Test/{direct,writeback,concurrent}.cpp`).
  - Hardware verified on Xiaomi 13 (`fuxi`, SM8550 UFS 4.0 HS-Gear5 ×2, WriteBooster active, coherent DMA, LPDDR5X-8533): **UFS 4.0 Seq Read `3,649.2 MB/s` / Seq Write `2,817.2 MB/s`** (`F_NOCACHE`), **LPDDR5X-8533 Write `55.42 GB/s` / Copy `45.17 GB/s` / Read `41.36 GB/s` / Triad `39.32 GB/s`**.
- **Adreno 740 `TILE6_3` Mipmaps, Shared ShaderRead Tiling & iOS Shared-RT UBWC 4.0 (`UniXNU/NativeMetal#147`, Zero-Power-Increase)**:
  - `drivers/NativeMetal` (`objc/NativeAdrenoMetalV2/NativeAdrenoMetalV2.mm`): Unlocked three Adreno 750-gated texture layout fast paths on Adreno 740 (`nm_v2_tiled63_mips_enabled`, `isSharedSrTiled` for `>= 128 KiB` PoT 2D `ShaderRead` textures, and `nm_v2_shared_rt_ubwc_allowed` on iOS `TARGET_OS_IOS` while keeping macOS A740 default OFF). Reduces LPDDR5X DRAM bandwidth/power while delivering `UXB TexFill 16L` `8.45 → 14.40 GPix/s` (**+70.4%**), `UXB Ext VRAM 48L` `3.95 → 6.18 GPix/s` (**+56.5%**), `UXB 150K Tri Mesh` `133.7 → 197.4–211.3 MTris/s` (**+47.6%–+58.0%**), `UXB IOSurface Blit` `28.65 → 34.45–37.30 GB/s` (**+20.2%–+30.2%**), `UXB 3D Raymarch` `2,829 → 4,004.6–4,126.3 FPS eq` (**+41.6%–+45.8%**), `1080P/1440P Offscreen` up to `2,900.9 / 2,098.2 FPS`, and `11/11` `UniXNU-Bench` pixel-readback PASS.
- **Zero-Power-Increase Prime X3 Scheduling Gate & Adreno 740 On-Chip GMEM UBWC Clear**:
  - `patches/xnu/fuxi-edge-prime-cpu.patch`: Gated `sheng_prime_reserved_for_render()` on genuine 3D GPU load (`sheng_gpu_busy_pm >= 250`) so lightweight 1–2% iOS SpringBoard/wallpaper flips no longer lock single-core foreground/compute threads off Prime Cortex-X3 (CPU 7); 100% stock DVFS/thermal policy preserved (`INT32 ALU 1T`: `6.36 → 10.75 GOPS`, **+69.0%**; `L3/DRAM latency`: `-4.1%/-3.1%`).
  - `drivers/NativeMetal` (`cpp/pm4-a740/src/emitter.cpp`): Enabled `a740_gmem_clear_ubwc_enabled()` by default (env-overridable via `NATIVE_METAL_ENABLE_A740_GMEM_CLEAR_UBWC=0`) to keep `LOAD_ACTION_CLEAR` tiled/UBWC render passes on on-chip SRAM GMEM, reducing LPDDR5X DRAM traffic and power (`Pixel Fillrate`: `21.05 → 26.90 GPixels/s`, **+27.8%**; `1080P/1440P Offscreen`: **+78.9% / +66.8%**; `UXB Metal FP32`: **+40.4%**; `11/11` `UniXNU-Bench` effects PASS).
- **Zero-Power-Increase CPU / GPU Benchmark Optimization (>30% CPU & >35% GPU) & `UniXNU-Bench` Full GPU Effects Compatibility**:
  - **Strictly Zero-Power-Increase Policy**: Kept 100% stock CPU/DDR/GPU DVFS thresholds (`CpuFreqProbe.cpp`, `ThermalPolicy.h`, `GpuDcvsPolicy.h` untouched) — verified `BatteryTemp 39.20 °C → 39.20 °C` (+0.00 °C) across the full CPU + GPU + 11-effect `UniXNU-Bench` run on Xiaomi 13 (`fuxi`).
  - **CPU & Memory (via `UniXNU/UniXNU-fuxi#112` dev-overhead strip + AMP E/P scheduling)**: `INT32 1T +83.4% (7.63 GOPS)`, `INT64 1T/8T +51.4%/+33.3%`, `FP32 1T/8T +50.4%/+53.5%`, `FP64 1T/8T +50.9%/+57.4%`, `zlib Decompress 1T/8T +52.2%/+51.7%`, `Memory Triad BW 1T/8T +61.4%/+37.8% (22.84 / 32.86 GB/s)`, `L1/L2/L3/DRAM latency -34.1%/-35.1%/-38.9%/-54.8%`.
  - **GPU (`NativeMetal` V2, `UniXNU/NativeMetal#134`, `#138`, `#139`)**: Extended Adreno 740/750 VALU (`ir3_nosalu`) routing to loop-based FMA compute kernels and ALU-heavy fragment shaders (**-55.4% compute energy**), enabled Adreno 740 on-chip GMEM promotion for multi-draw (`>= 12`) non-linear tiled/UBWC render passes (**eliminates DRAM RMW traffic**), exposed `MTLGPUFamilyApple4..7` + `MTLGPUFamilyMetal3` strictly to `WebKit.GPU` / `WebKit.WebContent` / `libANGLE-shared.dylib` / `WebGPU.framework` on iOS, registered in-memory `WebKitAllowWebGPUOnVMs=@YES` default so WebKit's `WebGPU::Metal::isSupportedEnvironment()` succeeds under UniXNU (`kern.hv_vmm_present=1`, **36/36** Metal/WebGL2/WebGPU checks PASS on Safari), and added a 256-entry/16 MiB in-memory MSL→MTLB LRU cache + read-only shared `msl-modules` (`monolithic_metal.pcm`) fallback with miss retry + `QOS_CLASS_USER_INITIATED` live compile QoS floor (live Safari WebGL2/WebGPU → Metal probe latency reduced from **`59,120 ms` → `164 ms`** — **`360.5×` faster**, strictly zero power/thermal increase): `GPU FP32 +88.9% (1,064.0 GFLOPS)`, `GPU FP16 +335.1% (2,165.8 GFLOPS)`, `UniXNU-Bench 150K Tri Mesh +59.2% (244.6 MTris/s)`, `IOSurface Blit +66.1% (21.01 GB/s)`, and **11 / 11** `UniXNU-Bench` GPU effects verified PASS.
- **MiPPS 67W Fast Charging (Mac/PC USB-safe)**:
  - Updated `package/ShengChargeAuth.c` to allow `SET_UOR(DFP)` on both PPS APDO and `>5V` Fixed PDOs, and updated `package/ShengBattery.cpp` (`observeCable()`) to exclude USB hosts (`SDP=1` / `CDP=3`) so Mac/PC USB-C & SSH connections never drop.
- **Compass (`IOHIDEventService`) & Wake Sysctls**:
  - Added `IOHIDEvent::vendorDefinedEvent` binding (`0xfffffe000a0e61dc`) in `scripts/hid-event-service-24A446-v57ap.json` and wired `package/HidInputProbe.cpp` + `QcomQshCompassHidService` (`0xff0c/8` & `0xff0c/4`), verified live on Xiaomi 13.
  - Exported `kern.fuxi_ttw` and `kern.fuxi_rtw` (`CTLFLAG_ANYBODY`) in `package/BootDiagExport.c`.
- **Status Bar & `1125×2436` Virtual Canvas DPI (DPU 9.0 QSEED4)**:
  - Restored `"artwork-device-subtype" = 2436` in `board.toml` and `os-profiles/ios-27.0.1-24A446-v57ap/profile.toml`, enabled `fuxi-canvas=1125` (`dot-pitch=431 ppi`, DPU 9.0 QSEED4 hardware scaling to physical `1080×2400`), and relaxed virtual-canvas checks in `package/LegacyDisplayProbe.cpp`.
- **Boot Self-Check Tool (`fuxi-selfcheck`)**:
  - Added `package/fuxi-selfcheck.m` and `package/org.unixnu.fuxi-selfcheck.plist` to verify shader cache integrity (auto-skipping warmup when intact) plus CPU, GPU, RAM bandwidth (`16.6 GB/s`), UFS sequential read/write (`1.17 / 1.23 GB/s`), GPS, baseband, touch, buttons, audio/mic, sensors, display, and backlight (verified 13/13 PASS in `0.14 s` on hardware).
- **Apple ID (`AppleAuthStore`)**:
  - Aligned `drivers/AppleAuthStore` to clean upstream `UniXNU/AppleAuthStore@6721554`.

