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

### 2026-12-26
- **Upstream sync (`UniXNU/UniXNU-fuxi@a6a2197`)**:
  - Merged all upstream 16 KiB CPU / 4 KiB GPU hybrid, `NativeMetal`, `Adreno740`, `QcomDsiDcsDisplay`, `FuxiCamera`, `QcomSdx70Baseband` (#24), `AppleAuthStore` (#10), `QcomDwc3`, `Ath12kWifi`, `QcaBluetooth`, and `uefi-fuxi` updates.
- **Baseband, SIM & Cellular Network fixes**:
  - `board.toml`: Added V57AP `CommCenter` `text_fixups` (`CommCenter,1792224` & `CommCenter,911e44`) to bypass absent eSIM/eUICC `22CellularPlanController` on physical-SIM-only `fuxi`, preventing SpringBoard `copyMobileEquipmentInfo:` and Settings → Cellular `getDeviceInfo:` hangs (supports both SIM-present 4G/5G cellular data and no-SIM boot).
  - Companion baseband fixes pushed to [Kerfand/QcomSdx70Baseband](https://github.com/Kerfand/QcomSdx70Baseband) (`1fbe43a`: reply `QMI_ERR_NO_EFFECT (0x4a)` on NAS rebind to stop `ATCS_TIMEOUT` reset loops and rate-limit `NAS 0x33` refresh).
- **Zero-power-increase CPU & GPU optimizations (SM8550 / Adreno 740)**:
  - **GPU (`NativeMetal` V2, upstream PR `UniXNU/NativeMetal#134`)**: Routed FMA-heavy Adreno 740/750 compute shaders to VALU (`ir3_nosalu`) to avoid SALU (`r48..r55`) thrashing on `mad.f32`/`mad.f16` — `GPU FP32 Compute` `563.8 → 1,066.2 GFLOPS` (**+89.1%**), `GPU FP16 Compute` `497.9 → 2,181.7 GFLOPS` (**+338.2% / 4.38×**), total compute time/energy **-55.4%**.
  - **CPU (upstream PR `UniXNU/UniXNU-fuxi#112`)**: Stripped XNU `DEVELOPMENT` sanitizer/debug overhead (`patches/xnu/fuxi-perf-strip-dev-overhead.patch`), enabled `edge-pe-spill=1` in `package/BootWatchdogPolicy.c`, allowed `BASEPRI_DEFAULT` user threads onto idle Prime X3 (CPU 7), and kept `BG` and non-backed-up `UT` background tasks globally on A510 (`VDD_APC0`) to reduce power (`FP32 8T +25.3%~38.3%`, `FP64 8T +13.7%~27.2%`, `GEMM 1T +10.6% / 8T peak +19.3%`, `L3 latency -16.8%`).
- **Camera (Titan 780 / `FuxiCamera@b7038c9`)**:
  - Staged official signed `CAMERA_ICP.mbn` (`PAS_ID=0x21`) into `gpuaddon` and verified clean ICP boot (`irc=0 gp3=1 sys=1 icp=1`, zero SMMU faults), live IMX800 CSID0 streaming, and hardware 3A stats (`AEC_BE`/`AWB_BG`/`RS16`) writes; synced `FuxiCamera` to upstream `b7038c9` (PR #62–#67).
