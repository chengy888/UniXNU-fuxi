// SPDX-License-Identifier: BSD-2-Clause-Patent
// fuxi-selfcheck.m: Boot-time hardware, shader cache, RAM/UFS speed self-check for Xiaomi 13 (fuxi, iOS 27).
// Runs once automatically at boot (via org.unixnu.fuxi-selfcheck LaunchDaemon) and can be invoked manually via SSH.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <IOKit/IOKitLib.h>
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <mach/mach_time.h>
#include <net/if.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

static FILE *gLog1 = NULL;
static FILE *gLog2 = NULL;
static int gPass = 0, gWarn = 0, gFail = 0;

static void logLine(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fputs(buf, stdout);
    fputc('\n', stdout);
    fflush(stdout);
    if (gLog1) { fputs(buf, gLog1); fputc('\n', gLog1); fflush(gLog1); }
    if (gLog2) { fputs(buf, gLog2); fputc('\n', gLog2); fflush(gLog2); }
}

static double nowSec(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);
    uint64_t t = mach_absolute_time();
    return ((double)t * (double)tb.numer / (double)tb.denom) / 1e9;
}

static int countIOClass(const char *clsName) {
    CFMutableDictionaryRef matching = IOServiceMatching(clsName);
    if (!matching) return 0;
    io_iterator_t iter = 0;
    kern_return_t kr = IOServiceGetMatchingServices(0, matching, &iter);
    if (kr != KERN_SUCCESS || !iter) return 0;
    int count = 0;
    io_object_t obj;
    while ((obj = IOIteratorNext(iter)) != 0) {
        count++;
        IOObjectRelease(obj);
    }
    IOObjectRelease(iter);
    return count;
}

static int countIOName(const char *name) {
    CFMutableDictionaryRef matching = IOServiceNameMatching(name);
    if (!matching) return 0;
    io_iterator_t iter = 0;
    kern_return_t kr = IOServiceGetMatchingServices(0, matching, &iter);
    if (kr != KERN_SUCCESS || !iter) return 0;
    int count = 0;
    io_object_t obj;
    while ((obj = IOIteratorNext(iter)) != 0) {
        count++;
        IOObjectRelease(obj);
    }
    IOObjectRelease(iter);
    return count;
}

static int hasProcessNamed(const char *target) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t sz = 0;
    if (sysctl(mib, 4, NULL, &sz, NULL, 0) != 0 || sz == 0) return 0;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(sz);
    if (!procs) return 0;
    int found = 0;
    if (sysctl(mib, 4, procs, &sz, NULL, 0) == 0) {
        size_t n = sz / sizeof(struct kinfo_proc);
        for (size_t i = 0; i < n; ++i) {
            if (strcmp(procs[i].kp_proc.p_comm, target) == 0) {
                found = procs[i].kp_proc.p_pid;
                break;
            }
        }
    }
    free(procs);
    return found;
}

static int hasInterfaceUp(const char *ifname, char *ipOut, size_t ipCap) {
    if (ipOut && ipCap) ipOut[0] = '\0';
    struct ifaddrs *ifas = NULL;
    if (getifaddrs(&ifas) != 0 || !ifas) return 0;
    int up = 0;
    for (struct ifaddrs *p = ifas; p; p = p->ifa_next) {
        if (!p->ifa_name || strcmp(p->ifa_name, ifname) != 0) continue;
        if (p->ifa_flags & IFF_UP) up = 1;
        if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET && ipOut && ipCap) {
            struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
            inet_ntop(AF_INET, &sin->sin_addr, ipOut, (socklen_t)ipCap);
        }
    }
    freeifaddrs(ifas);
    return up;
}

/* 1. Shader Cache completeness check + conditional warmup compile */
static void checkShaders(void) {
    const char *packPaths[] = {
        "/private/var/ngpu/addons/NativeAdrenoMetal.bundle/air-cache.nmpack",
        "/System/Library/Extensions/NativeAdrenoMetal.bundle/air-cache.nmpack",
        "/private/var/ngpu/NativeAdrenoMetal.bundle/air-cache.nmpack",
        NULL
    };
    BOOL packValid = NO;
    size_t packBytes = 0;
    const char *foundPath = NULL;
    for (int i = 0; packPaths[i]; ++i) {
        int fd = open(packPaths[i], O_RDONLY);
        if (fd >= 0) {
            struct stat st;
            char magic[8] = {0};
            if (fstat(fd, &st) == 0 && st.st_size > 4096 && read(fd, magic, 8) == 8 &&
                memcmp(magic, "NMAIRPK1", 8) == 0) {
                packValid = YES;
                packBytes = (size_t)st.st_size;
                foundPath = packPaths[i];
            }
            close(fd);
            if (packValid) break;
        }
    }

    int runtimeFiles = 0;
    DIR *d = opendir("/private/var/tmp/NativeAdrenoMetalV2-air-cache");
    if (d) {
        struct dirent *ent;
        while ((ent = readdir(d)) != NULL) {
            if (ent->d_name[0] != '.') runtimeFiles++;
        }
        closedir(d);
    }

    if (packValid) {
        gPass++;
        logLine("[PASS] 1. 着色器缓存 (ShaderCache): 完整 (%s, %.2f MB, runtime_cache=%d) -> 跳过编译",
                foundPath, (double)packBytes / (1024.0 * 1024.0), runtimeFiles);
        return;
    }

    // Incomplete or missing: trigger Metal shader compilation warmup
    logLine("[INFO] 1. 着色器缓存 (ShaderCache): 未检测到完整预编译包 (runtime_cache=%d)，启动着色器编译校验...",
            runtimeFiles);
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            gFail++;
            logLine("[FAIL] 1. 着色器编译 (ShaderCompile): MTLCreateSystemDefaultDevice 返回 nil");
            return;
        }
        NSString *src =
            @"#include <metal_stdlib>\n"
            @"using namespace metal;\n"
            @"kernel void fuxi_sc_check(device float *a [[buffer(0)]], uint id [[thread_position_in_grid]]) {\n"
            @"    a[id] = a[id] * 2.0f + 1.0f;\n"
            @"}\n";
        NSError *err = nil;
        double t0 = nowSec();
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"fuxi_sc_check"] : nil;
        id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        double dtMs = (nowSec() - t0) * 1000.0;
        if (pso) {
            gPass++;
            logLine("[PASS] 1. 着色器编译 (ShaderCompile): 预热编译成功 (%.1f ms, device=%s)",
                    dtMs, dev.name.UTF8String);
        } else {
            gFail++;
            logLine("[FAIL] 1. 着色器编译 (ShaderCompile): 编译失败 (%s)",
                    err ? err.localizedDescription.UTF8String : "unknown");
        }
    }
}

/* 2. CPU check */
static void checkCpu(void) {
    int ncpu = 0, active = 0;
    size_t sz = sizeof(ncpu);
    sysctlbyname("hw.ncpu", &ncpu, &sz, NULL, 0);
    sz = sizeof(active);
    sysctlbyname("hw.activecpu", &active, &sz, NULL, 0);
    volatile uint64_t acc = 0;
    double t0 = nowSec();
    for (uint64_t i = 0; i < 4000000ULL; ++i) acc += (i * 2654435761ULL) >> 7;
    double dtMs = (nowSec() - t0) * 1000.0;
    if (ncpu > 0 && active > 0) {
        gPass++;
        logLine("[PASS] 2. CPU: %d/%d 核在线, 4M ALU 校验 %.1f ms (chk=%llx)",
                active, ncpu, dtMs, (unsigned long long)(acc & 0xffffULL));
    } else {
        gFail++;
        logLine("[FAIL] 2. CPU: 无法读取核心数");
    }
}

/* 3. GPU check */
static void checkGpu(void) {
    int accelCnt = countIOClass("IOAccelerator");
    int adrenoCnt = countIOClass("NativeAdreno");
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (dev) {
            gPass++;
            logLine("[PASS] 3. GPU: %s (IOAccelerator=%d, NativeAdreno=%d)",
                    dev.name.UTF8String, accelCnt, adrenoCnt);
        } else {
            gFail++;
            logLine("[FAIL] 3. GPU: Metal 设备不可用 (IOAccelerator=%d, NativeAdreno=%d)",
                    accelCnt, adrenoCnt);
        }
    }
}

/* 4. RAM capacity + memory bandwidth speed */
static void checkRam(void) {
    uint64_t mem = 0;
    size_t sz = sizeof(mem);
    sysctlbyname("hw.memsize", &mem, &sz, NULL, 0);
    const size_t bytes = 32u * 1024u * 1024u;
    void *src = malloc(bytes);
    void *dst = malloc(bytes);
    if (!src || !dst) {
        free(src); free(dst);
        gFail++;
        logLine("[FAIL] 4. 内存 (RAM): 32 MB 测速缓冲区分配失败");
        return;
    }
    memset(src, 0x5A, bytes);
    memset(dst, 0x00, bytes);
    // Warmup
    memcpy(dst, src, bytes);
    const int iters = 8;
    double t0 = nowSec();
    for (int i = 0; i < iters; ++i) {
        memcpy(dst, src, bytes);
        ((volatile uint8_t *)dst)[i] ^= 1;
    }
    double dt = nowSec() - t0;
    double mbps = dt > 0 ? ((double)bytes * iters / (1024.0 * 1024.0)) / dt : 0.0;
    free(src);
    free(dst);
    if (mem > 0 && mbps > 500.0) {
        gPass++;
        logLine("[PASS] 4. 内存 (RAM): %.2f GiB, 顺序拷贝带宽 %.1f MB/s (32MB x %d)",
                (double)mem / (1024.0 * 1024.0 * 1024.0), mbps, iters);
    } else {
        gWarn++;
        logLine("[WARN] 4. 内存 (RAM): %.2f GiB, 带宽偏低 %.1f MB/s",
                (double)mem / (1024.0 * 1024.0 * 1024.0), mbps);
    }
}

/* 5. UFS capacity + sequential write/read speed */
static void checkUfs(void) {
    struct statfs sf;
    double totalGb = 0.0, freeGb = 0.0;
    if (statfs("/private/var", &sf) == 0) {
        totalGb = ((double)sf.f_blocks * (double)sf.f_bsize) / (1024.0 * 1024.0 * 1024.0);
        freeGb = ((double)sf.f_bavail * (double)sf.f_bsize) / (1024.0 * 1024.0 * 1024.0);
    }
    const char *tmpPath = "/private/var/tmp/.fuxi_ufs_bench.bin";
    const size_t chunk = 1024u * 1024u;
    const int chunks = 16; // 16 MiB
    uint8_t *buf = (uint8_t *)malloc(chunk);
    if (!buf) {
        gFail++;
        logLine("[FAIL] 5. UFS: 测速缓冲分配失败");
        return;
    }
    for (size_t i = 0; i < chunk; ++i) buf[i] = (uint8_t)(i ^ 0xA5);

    double wMbps = 0.0, rMbps = 0.0;
    int fd = open(tmpPath, O_CREAT | O_TRUNC | O_WRONLY, 0600);
    if (fd >= 0) {
        fcntl(fd, F_NOCACHE, 1);
        double t0 = nowSec();
        int ok = 1;
        for (int i = 0; i < chunks; ++i) {
            if (write(fd, buf, chunk) != (ssize_t)chunk) { ok = 0; break; }
        }
        fsync(fd);
        double dt = nowSec() - t0;
        close(fd);
        if (ok && dt > 0) wMbps = (double)chunks / dt;
    }
    fd = open(tmpPath, O_RDONLY);
    if (fd >= 0) {
        fcntl(fd, F_NOCACHE, 1);
        double t0 = nowSec();
        int ok = 1;
        for (int i = 0; i < chunks; ++i) {
            if (read(fd, buf, chunk) != (ssize_t)chunk) { ok = 0; break; }
        }
        double dt = nowSec() - t0;
        close(fd);
        if (ok && dt > 0) rMbps = (double)chunks / dt;
    }
    unlink(tmpPath);
    free(buf);

    if (wMbps > 10.0 && rMbps > 10.0) {
        gPass++;
        logLine("[PASS] 5. UFS 存储: 总计 %.1f GiB (可用 %.1f GiB), 顺序写 %.1f MB/s, 顺序读 %.1f MB/s",
                totalGb, freeGb, wMbps, rMbps);
    } else {
        gWarn++;
        logLine("[WARN] 5. UFS 存储: 总计 %.1f GiB (可用 %.1f GiB), 写 %.1f MB/s, 读 %.1f MB/s",
                totalGb, freeGb, wMbps, rMbps);
    }
}

/* 6. GPS / GNSS */
static void checkGps(void) {
    int locPid = hasProcessNamed("locationd");
    int gnssSvc = countIOName("QcomGnss") + countIOName("FuxiGnss");
    if (locPid > 0) {
        gPass++;
        logLine("[PASS] 6. GPS 定位: locationd 运行中 (pid=%d, gnss_io=%d)", locPid, gnssSvc);
    } else {
        gWarn++;
        logLine("[WARN] 6. GPS 定位: locationd 未运行 (gnss_io=%d)", gnssSvc);
    }
}

/* 7. Baseband */
static void checkBaseband(void) {
    int ccPid = hasProcessNamed("CommCenter");
    char ip[64] = {0};
    int pdpUp = hasInterfaceUp("pdp_ip0", ip, sizeof(ip));
    if (ccPid > 0 && pdpUp) {
        gPass++;
        logLine("[PASS] 7. 基带 (Baseband): CommCenter 在线 (pid=%d), pdp_ip0 UP (ip=%s)",
                ccPid, ip[0] ? ip : "none");
    } else if (ccPid > 0 || pdpUp) {
        gWarn++;
        logLine("[WARN] 7. 基带 (Baseband): CommCenter pid=%d, pdp_ip0=%d", ccPid, pdpUp);
    } else {
        gFail++;
        logLine("[FAIL] 7. 基带 (Baseband): CommCenter 与 pdp_ip0 均未就绪");
    }
}

/* 8. Touch */
static void checkTouch(void) {
    int hidCnt = countIOClass("IOHIDDevice");
    int touchSvc = countIOClass("FuxiTouchHidDevice") + countIOName("FuxiTouch");
    if (hidCnt > 0) {
        gPass++;
        logLine("[PASS] 8. 触摸 (Touch): IOHIDDevice=%d (touch_node=%d)", hidCnt, touchSvc);
    } else {
        gFail++;
        logLine("[FAIL] 8. 触摸 (Touch): 未检测到触摸 HID 设备");
    }
}

/* 9. Buttons */
static void checkButtons(void) {
    int btnCnt = countIOClass("FuxiHidButtons") + countIOClass("FuxiButtonDevice") + countIOClass("IOHIDEventDriver");
    if (btnCnt > 0) {
        gPass++;
        logLine("[PASS] 9. 按键 (Buttons): HID 事件驱动就绪 (nodes=%d)", btnCnt);
    } else {
        gWarn++;
        logLine("[WARN] 9. 按键 (Buttons): 未匹配到按键驱动节点");
    }
}

/* 10. Audio & Mic */
static void checkAudio(void) {
    int audPid = hasProcessNamed("audiomxd");
    int ioa2 = countIOClass("IOAudio2Device") + countIOClass("NativeIOA2Device");
    if (audPid > 0 && ioa2 > 0) {
        gPass++;
        logLine("[PASS] 10. 声音与麦克风 (Audio/Mic): audiomxd 在线 (pid=%d), IOAudio2Device=%d", audPid, ioa2);
    } else if (audPid > 0 || ioa2 > 0) {
        gWarn++;
        logLine("[WARN] 10. 声音与麦克风 (Audio/Mic): audiomxd pid=%d, IOAudio2Device=%d", audPid, ioa2);
    } else {
        gFail++;
        logLine("[FAIL] 10. 声音与麦克风 (Audio/Mic): 音频服务未就绪");
    }
}

/* 11. Sensors */
static void checkSensors(void) {
    int devCnt = countIOClass("QcomQshSensorDevice");
    int alsCnt = countIOClass("QcomQshAlsHidService");
    int cmpCnt = countIOClass("QcomQshCompassHidService");
    if (devCnt >= 4 && alsCnt >= 1 && cmpCnt >= 1) {
        gPass++;
        logLine("[PASS] 11. 传感器 (Sensors): QSH=%d, ALS=%d, Compass=%d", devCnt, alsCnt, cmpCnt);
    } else if (devCnt > 0) {
        gWarn++;
        logLine("[WARN] 11. 传感器 (Sensors): 部分就绪 QSH=%d, ALS=%d, Compass=%d", devCnt, alsCnt, cmpCnt);
    } else {
        gFail++;
        logLine("[FAIL] 11. 传感器 (Sensors): 未检测到 QcomQshSensors 服务");
    }
}

/* 12. Display */
static void checkDisplay(void) {
    int dispCnt = countIOClass("NativeLegacyDisplay") + countIOName("gop-display");
    if (dispCnt > 0) {
        gPass++;
        logLine("[PASS] 12. 显示 (Display): NativeLegacyDisplay/gop-display 就绪 (nodes=%d)", dispCnt);
    } else {
        gFail++;
        logLine("[FAIL] 12. 显示 (Display): 未检测到显示服务");
    }
}

/* 13. Backlight */
static void checkBacklight(void) {
    int blCnt = countIOName("AppleARMBacklight") + countIOClass("QcomDsiBacklight");
    if (blCnt > 0) {
        gPass++;
        logLine("[PASS] 13. 亮度控制 (Backlight): AppleARMBacklight/QcomDsiBacklight 就绪 (nodes=%d)", blCnt);
    } else {
        gFail++;
        logLine("[FAIL] 13. 亮度控制 (Backlight): 未检测到背光驱动");
    }
}

static void restoreSysctlInt(const char *name, int val) {
    (void)sysctlbyname(name, NULL, NULL, &val, sizeof(val));
}

static void restorePersistedPerfSettings(int logResult) {
    @autoreleasepool {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
            @"/var/mobile/Library/Preferences/org.unixnu.fuxi.displaywake.plist"];
        if (![prefs isKindOfClass:[NSDictionary class]]) return;

        NSNumber *pm = prefs[@"PowerMode"];
        NSNumber *et = prefs[@"ExtremeThermal"];
        NSNumber *ep = prefs[@"ExtremePerf"];
        NSNumber *ttw = prefs[@"TapToWake"];
        NSNumber *rtw = prefs[@"RaiseToWake"];

        int mode = pm ? [pm intValue] : 0;
        if (mode < 0 || mode > 2) mode = 0;
        int extTherm = (et && [et boolValue]) ? 1 : 0;
        int extPerf = (ep && [ep boolValue]) ? 1 : 0;

        if (pm) restoreSysctlInt("kern.fuxi_power_mode", mode);
        if (et) restoreSysctlInt("kern.fuxi_extreme_thermal", extTherm);
        if (ep) restoreSysctlInt("kern.fuxi_extreme_perf", extPerf);
        if (ttw) restoreSysctlInt("kern.fuxi_ttw", [ttw boolValue] ? 1 : 0);
        if (rtw) restoreSysctlInt("kern.fuxi_rtw", [rtw boolValue] ? 1 : 0);

        if (logResult) {
            logLine("[PASS] 0. 性能与唤醒配置恢复: mode=%d, extreme_thermal=%d, extreme_perf=%d",
                    mode, extTherm, extPerf);
        }
    }
}

int main(int argc, char **argv) {
    int isBoot = (argc > 1 && strcmp(argv[1], "--boot") == 0);
    /* Restore saved Performance Settings immediately at early boot, then again after SpringBoard settles */
    restorePersistedPerfSettings(0);
    if (isBoot) sleep(12); // Wait for SpringBoard/daemons to settle without delaying boot

    mkdir("/private/var/log", 0755);
    gLog1 = fopen("/private/var/log/fuxi-selfcheck.log", "w");
    gLog2 = fopen("/private/var/tmp/fuxi-selfcheck.log", "w");

    logLine("================ Xiaomi 13 (fuxi) iOS 27 开机自检 ================");
    double tAll = nowSec();
    restorePersistedPerfSettings(1);
    checkShaders();
    checkCpu();
    checkGpu();
    checkRam();
    checkUfs();
    checkGps();
    checkBaseband();
    checkTouch();
    checkButtons();
    checkAudio();
    checkSensors();
    checkDisplay();
    checkBacklight();
    logLine("================ 自检完成: PASS=%d WARN=%d FAIL=%d (%.2fs) ================",
            gPass, gWarn, gFail, nowSec() - tAll);

    if (gLog1) fclose(gLog1);
    if (gLog2) fclose(gLog2);
    return gFail > 0 ? 1 : 0;
}
