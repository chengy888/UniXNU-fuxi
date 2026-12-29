// SPDX-License-Identifier: BSD-2-Clause-Patent
// Xiaomi 13 (fuxi) diagnostic and UBWC scanout sysctl exports (aligned with UniXNU-sheng).
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/kauth.h>
#include <sys/sysctl.h>
#include <kern/clock.h>
#include <mach/mach_time.h>
#include <pexpert/pexpert.h>

#define BDE_DC __attribute__((section("__DATA_CONST,__const")))

SYSCTL_DECL(_hw);
SYSCTL_DECL(_kern);

extern volatile int32_t native_dpu9_ubwc_mode __attribute__((weak_import));
extern bool native_dpu_ubwc_ready(void) __attribute__((weak_import));
extern bool fuxi_board_clock_monotonic_active(void) __attribute__((weak_import));
extern int fuxi_board_clock_monotonic_usecs(uint64_t sample[2]) __attribute__((weak_import));
extern int boot_reset_bootloader(char *text, unsigned cap) __attribute__((weak_import));
extern int boot_reset_mark_bootloader(char *text, unsigned cap) __attribute__((weak_import));
extern volatile uint32_t fuxi_panic_fastboot_armed __attribute__((weak_import));
extern int boot_reset_wdt_active(void) __attribute__((weak_import));
extern int32_t qcom_dsi_backlight_set_lhbm(uint32_t mode) __attribute__((weak_import));
extern uint32_t qcom_dsi_backlight_get_lhbm(void) __attribute__((weak_import));
/* TMP_CAMDBG */
extern int qcom_camera_dbg_cmd(const char *cmd, char *out, uint32_t cap) __attribute__((weak_import));

static int unixnu_require_root(const struct sysctl_req *req) {
    if (!req->newptr) return 0;
    return kauth_cred_getuid(kauth_cred_get()) == 0 ? 0 : EPERM;
}

static int unixnu_dpu_ubwc_scanout SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    const bool ready = &native_dpu_ubwc_ready && native_dpu_ubwc_ready();
    int value = (ready && &native_dpu9_ubwc_mode)
        ? (int)__atomic_load_n(&native_dpu9_ubwc_mode, __ATOMIC_ACQUIRE)
        : 0;
    const int error = sysctl_handle_int(oidp, &value, 0, req);
    if (error || !req->newptr) return error;
    const int auth = unixnu_require_root(req);
    if (auth) return auth;
    if (value < 0 || value > 2) return EINVAL;
    if (value && !ready) return ENOTSUP;
    if (!&native_dpu9_ubwc_mode) return ENOTSUP;
    __atomic_store_n(&native_dpu9_ubwc_mode, (int32_t)value, __ATOMIC_RELEASE);
    return 0;
}

static const char d_dpu_ubwc_scanout[] BDE_DC =
    "Enable DPU UBWC 4.0 direct scanout (0=off, 1=apps, 2=all)";
SYSCTL_PROC(_hw, OID_AUTO, unixnu_dpu_ubwc_scanout,
            CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, NULL, 0,
            unixnu_dpu_ubwc_scanout, "I", d_dpu_ubwc_scanout);

static int unixnu_console_log SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    if (!req->newptr) return 0;
    const int auth = unixnu_require_root(req);
    if (auth) return auth;
    char buf[768];
    size_t len = req->newlen;
    if (len == 0) return 0;
    if (len >= sizeof(buf)) len = sizeof(buf) - 1;
    const int error = SYSCTL_IN(req, buf, len);
    if (error) return error;
    buf[len] = '\0';
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) {
        buf[--len] = '\0';
    }
    if (len > 0) printf("%s\n", buf);
    return 0;
}

static const char d_console_log[] BDE_DC =
    "Append root diagnostic line to kernel msgbuf";
SYSCTL_PROC(_hw, OID_AUTO, unixnu_console_log,
            CTLTYPE_STRING | CTLFLAG_WR | CTLFLAG_LOCKED, NULL, 0,
            unixnu_console_log, "A", d_console_log);

// Monotonic clock sysctls expected by XNU clock_initialize_calendar, PerfPowerServices, locationd, and timed.
// Matches stock AppleDialogSPMIPMURTC OIDs (0x4914140..0x4914238): CTLFLAG_KERN on all 4 OIDs,
// 4-byte IU kern.monotonicclock, 8B/16B kern.monotonicclock_usecs, and RW+ANYBODY kern.monotoniclock_offset_usecs.
// Uses PMK8550 hardware RTC when board-clock!=0 is active, otherwise 1-us mach_continuous_time().
static int fuxi_read_monotonic_clock(uint64_t sample[2]) {
    if (&fuxi_board_clock_monotonic_active && fuxi_board_clock_monotonic_active() &&
        &fuxi_board_clock_monotonic_usecs) {
        return fuxi_board_clock_monotonic_usecs(sample);
    }
    const uint64_t cont = mach_continuous_time();
    const uint64_t abs_ticks = mach_absolute_time();
    uint64_t ns = 0;
    absolutetime_to_nanoseconds(cont, &ns);
    sample[0] = ns / 1000ULL;
    sample[1] = abs_ticks;
    return 0;
}

static int fuxi_sysctl_monotonicclock SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    uint32_t secs = 0;
    if (req->oldptr != USER_ADDR_NULL) {
        uint64_t sample[2] = {0, 0};
        const int error = fuxi_read_monotonic_clock(sample);
        if (error) return error;
        secs = (uint32_t)(sample[0] / 1000000ULL);
    }
    return SYSCTL_OUT(req, &secs, sizeof(secs));
}

static int fuxi_sysctl_monotonicclock_usecs SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    uint64_t sample[2] = {0, 0};
    const size_t size = req->oldlen > sizeof(sample[0]) ? sizeof(sample) : sizeof(sample[0]);
    if (req->oldptr != USER_ADDR_NULL) {
        const int error = fuxi_read_monotonic_clock(sample);
        if (error) return error;
    }
    return SYSCTL_OUT(req, sample, size);
}

static int fuxi_sysctl_monotonicclock_rate_usecs SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    const uint64_t rate = (&fuxi_board_clock_monotonic_active && fuxi_board_clock_monotonic_active())
        ? 1000000ULL
        : 1ULL;
    return SYSCTL_OUT(req, &rate, sizeof(rate));
}

static int64_t fuxi_monotoniclock_offset_us;
static uint32_t fuxi_monotoniclock_offset_set;

static int fuxi_sysctl_monotoniclock_offset_usecs SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    int64_t offset = 0;
    if (req->oldptr != USER_ADDR_NULL) {
        if (__atomic_load_n(&fuxi_monotoniclock_offset_set, __ATOMIC_ACQUIRE)) {
            offset = __atomic_load_n(&fuxi_monotoniclock_offset_us, __ATOMIC_ACQUIRE);
        } else {
            uint64_t sample[2] = {0, 0};
            const int error = fuxi_read_monotonic_clock(sample);
            if (error) return error;
            clock_sec_t secs = 0;
            clock_usec_t usecs = 0;
            clock_get_calendar_microtime(&secs, &usecs);
            const int64_t cal_us = (int64_t)secs * 1000000LL + (int64_t)usecs;
            offset = cal_us - (int64_t)sample[0];
        }
    }
    int error = SYSCTL_OUT(req, &offset, sizeof(offset));
    if (error || req->newptr == USER_ADDR_NULL) return error;
    if (req->newlen != sizeof(offset)) return EINVAL;
    int64_t next_offset = 0;
    error = SYSCTL_IN(req, &next_offset, sizeof(next_offset));
    if (error) return error;
    __atomic_store_n(&fuxi_monotoniclock_offset_us, next_offset, __ATOMIC_RELEASE);
    __atomic_store_n(&fuxi_monotoniclock_offset_set, 1u, __ATOMIC_RELEASE);
    return 0;
}

static const char d_monotonicclock[] BDE_DC =
    "Monotonic clock seconds";
static const char d_monotonicclock_usecs[] BDE_DC =
    "Monotonic clock microseconds with optional Mach absolute time sample";
static const char d_monotonicclock_rate_usecs[] BDE_DC =
    "Monotonic clock resolution in microseconds";
static const char d_monotoniclock_offset_usecs[] BDE_DC =
    "Calendar minus monotonic clock offset in microseconds";

SYSCTL_PROC(_kern, OID_AUTO, monotonicclock,
            CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_KERN | CTLFLAG_LOCKED, NULL, 0,
            fuxi_sysctl_monotonicclock, "IU", d_monotonicclock);
SYSCTL_PROC(_kern, OID_AUTO, monotonicclock_usecs,
            CTLTYPE_QUAD | CTLFLAG_RD | CTLFLAG_KERN | CTLFLAG_LOCKED, NULL, 0,
            fuxi_sysctl_monotonicclock_usecs, "Q", d_monotonicclock_usecs);
SYSCTL_PROC(_kern, OID_AUTO, monotonicclock_rate_usecs,
            CTLTYPE_QUAD | CTLFLAG_RD | CTLFLAG_KERN | CTLFLAG_LOCKED, NULL, 0,
            fuxi_sysctl_monotonicclock_rate_usecs, "Q", d_monotonicclock_rate_usecs);
SYSCTL_PROC(_kern, OID_AUTO, monotoniclock_offset_usecs,
            CTLTYPE_QUAD | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_KERN | CTLFLAG_LOCKED,
            NULL, 0, fuxi_sysctl_monotoniclock_offset_usecs, "Q",
            d_monotoniclock_offset_usecs);

// Root-only bootloader reset control backed by BootReset.c (SM8550 PMK8550 SDAM48=0x02 + PSCI SYSTEM_RESET).
// Write 1 to mark SDAM48 and immediately reset into fastboot; write 2 to mark SDAM48 only.
static int unixnu_reboot_bootloader SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    int value = 0;
    const int error = sysctl_handle_int(oidp, &value, 0, req);
    if (error || !req->newptr) return error;
    const int auth = unixnu_require_root(req);
    if (auth) return auth;
    char msg[128];
    msg[0] = '\0';
    if (value == 2) {
        if (!&boot_reset_mark_bootloader) return ENOTSUP;
        const int rc = boot_reset_mark_bootloader(msg, sizeof(msg));
        printf("[fuxi-reset] sysctl mark: %s (rc=%d)\n", msg, rc);
        return rc ? EIO : 0;
    }
    if (value != 1) return EINVAL;
    if (!&boot_reset_bootloader) return ENOTSUP;
    const int rc = boot_reset_bootloader(msg, sizeof(msg));
    printf("[fuxi-reset] sysctl bootloader: %s (rc=%d)\n", msg, rc);
    return rc ? EIO : 0;
}

static const char d_reboot_bootloader[] BDE_DC =
    "Reboot into fastboot via PMK8550 SDAM48 (1=mark+reset, 2=mark only)";
SYSCTL_PROC(_hw, OID_AUTO, unixnu_reboot_bootloader,
            CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, NULL, 0,
            unixnu_reboot_bootloader, "I", d_reboot_bootloader);

static int unixnu_panic_fastboot SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    int val = 0;
    if (&fuxi_panic_fastboot_armed &&
        __atomic_load_n(&fuxi_panic_fastboot_armed, __ATOMIC_ACQUIRE) != 0u) {
        val |= 1;
    }
    if (&boot_reset_wdt_active && boot_reset_wdt_active()) {
        val |= 2;
    }
    return SYSCTL_OUT(req, &val, sizeof(val));
}

static const char d_panic_fastboot[] BDE_DC =
    "Auto-fastboot on panic/hang status bitmask (bit0=SDAM+panic-hook armed, bit1=Gunyah 30s WDT active)";
SYSCTL_PROC(_hw, OID_AUTO, unixnu_panic_fastboot,
            CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED, NULL, 0,
            unixnu_panic_fastboot, "I", d_panic_fastboot);

static int unixnu_fod_lhbm SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    int val = (&qcom_dsi_backlight_get_lhbm) ? (int)qcom_dsi_backlight_get_lhbm() : 0;
    const int error = sysctl_handle_int(oidp, &val, 0, req);
    if (error || !req->newptr) return error;
    const int auth = unixnu_require_root(req);
    if (auth) return auth;
    if (val < 0 || val > 3) return EINVAL;
    if (!&qcom_dsi_backlight_set_lhbm) return ENOTSUP;
    const int32_t rc = qcom_dsi_backlight_set_lhbm((uint32_t)val);
    return rc == 0 ? 0 : EIO;
}

static const char d_fod_lhbm[] BDE_DC =
    "Samsung E6 optical FOD LHBM spotlight (0=off, 1=white-1000nit, 2=green-500nit, 3=hbm-fod)";
SYSCTL_PROC(_hw, OID_AUTO, unixnu_fod_lhbm,
            CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, NULL, 0,
            unixnu_fod_lhbm, "I", d_fod_lhbm);

/* TMP_CAMDBG: temporary live camera MMIO/bisect debug sysctl (removed after bring-up) */
static int unixnu_fuxi_cam_dbg SYSCTL_HANDLER_ARGS {
#pragma unused(oidp, arg1, arg2)
    const int auth = unixnu_require_root(req);
    if (auth) return auth;
    if (!&qcom_camera_dbg_cmd) return ENOTSUP;
    char in[160];
    in[0] = '\0';
    if (req->newptr && req->newlen > 0) {
        size_t n = req->newlen;
        if (n >= sizeof(in)) n = sizeof(in) - 1;
        const int err = SYSCTL_IN(req, in, n);
        if (err) return err;
        in[n] = '\0';
    }
    char out[1536];
    out[0] = '\0';
    (void)qcom_camera_dbg_cmd(in, out, (uint32_t)sizeof(out));
    const size_t olen = strlen(out) + 1;
    if (!req->oldptr) {
        req->oldidx = olen;
        return 0;
    }
    const size_t copy = olen < req->oldlen ? olen : req->oldlen;
    return SYSCTL_OUT(req, out, copy);
}

static const char d_fuxi_cam_dbg[] BDE_DC =
    "TMP_CAMDBG live camera MMIO/PERF/bisect debug command";
SYSCTL_PROC(_hw, OID_AUTO, fuxi_cam_dbg,
            CTLTYPE_STRING | CTLFLAG_RW | CTLFLAG_LOCKED, NULL, 0,
            unixnu_fuxi_cam_dbg, "A", d_fuxi_cam_dbg);

/* Tap to Wake & Raise to Wake runtime toggles accessible from sandboxed Settings/SpringBoard. */
extern volatile uint32_t fuxi_ttw_enabled __attribute__((weak_import));
extern volatile uint32_t fuxi_rtw_enabled __attribute__((weak_import));

static int
fuxi_sysctl_ttw SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
    int val = (&fuxi_ttw_enabled) ? (int)__atomic_load_n(&fuxi_ttw_enabled, __ATOMIC_ACQUIRE) : 0;
    const int err = sysctl_handle_int(oidp, &val, 0, req);
    if (err || !req->newptr) return err;
    if (&fuxi_ttw_enabled) {
        const uint32_t next = val ? 1u : 0u;
        __atomic_store_n(&fuxi_ttw_enabled, next, __ATOMIC_RELEASE);
        printf("[fuxi-wake] sysctl kern.fuxi_ttw=%u\n", next);
    }
    return 0;
}

static int
fuxi_sysctl_rtw SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
    int val = (&fuxi_rtw_enabled) ? (int)__atomic_load_n(&fuxi_rtw_enabled, __ATOMIC_ACQUIRE) : 0;
    const int err = sysctl_handle_int(oidp, &val, 0, req);
    if (err || !req->newptr) return err;
    if (&fuxi_rtw_enabled) {
        const uint32_t next = val ? 1u : 0u;
        __atomic_store_n(&fuxi_rtw_enabled, next, __ATOMIC_RELEASE);
        printf("[fuxi-wake] sysctl kern.fuxi_rtw=%u\n", next);
    }
    return 0;
}

static const char d_fuxi_ttw[] BDE_DC = "Enable Xiaomi 13 Tap to Wake (0=off, 1=on)";
static const char d_fuxi_rtw[] BDE_DC = "Enable Xiaomi 13 Raise to Wake (0=off, 1=on)";
SYSCTL_PROC(_kern, OID_AUTO, fuxi_ttw,
            CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED, NULL, 0,
            fuxi_sysctl_ttw, "I", d_fuxi_ttw);
SYSCTL_PROC(_kern, OID_AUTO, fuxi_rtw,
            CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED, NULL, 0,
            fuxi_sysctl_rtw, "I", d_fuxi_rtw);

/* 3-mode thermal & CPU/GPU performance profile selector: 0=均衡(Balanced), 1=省电(PowerSave), 2=性能(Performance). */
extern volatile uint32_t sheng_power_mode __attribute__((weak_import));
extern void sheng_power_policy_set_mode(uint32_t mode, int from_userspace) __attribute__((weak_import));

static int
fuxi_sysctl_power_mode SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
    int val = (&sheng_power_mode) ? (int)__atomic_load_n(&sheng_power_mode, __ATOMIC_ACQUIRE) : 0;
    const int err = sysctl_handle_int(oidp, &val, 0, req);
    if (err || !req->newptr) return err;
    if (val < 0 || val > 2) return EINVAL;
    if (&sheng_power_policy_set_mode) {
        sheng_power_policy_set_mode((uint32_t)val, 1);
    } else if (&sheng_power_mode) {
        __atomic_store_n(&sheng_power_mode, (uint32_t)val, __ATOMIC_RELEASE);
    }
    printf("[fuxi-pm] sysctl kern.fuxi_power_mode=%d (0=Balanced,1=PowerSave,2=Performance)\n", val);
    return 0;
}

static const char d_fuxi_power_mode[] BDE_DC =
    "Xiaomi 13 thermal & CPU/GPU mode (0=Balanced, 1=PowerSave, 2=Performance)";
SYSCTL_PROC(_kern, OID_AUTO, fuxi_power_mode,
            CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED, NULL, 0,
            fuxi_sysctl_power_mode, "I", d_fuxi_power_mode);

/* Extreme thermal bypass (0=normal, 1=remove all software thermal caps) & extreme perf lock (0=normal, 1=lock CPU/L3/Mem/GPU to max). */
volatile uint32_t fuxi_extreme_thermal = 0u;
volatile uint32_t fuxi_extreme_perf = 0u;

static int
fuxi_sysctl_extreme_thermal SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
    int val = (int)__atomic_load_n(&fuxi_extreme_thermal, __ATOMIC_ACQUIRE);
    const int err = sysctl_handle_int(oidp, &val, 0, req);
    if (err || !req->newptr) return err;
    const uint32_t next = val ? 1u : 0u;
    __atomic_store_n(&fuxi_extreme_thermal, next, __ATOMIC_RELEASE);
    printf("[fuxi-pm] sysctl kern.fuxi_extreme_thermal=%u\n", next);
    return 0;
}

static int
fuxi_sysctl_extreme_perf SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
    int val = (int)__atomic_load_n(&fuxi_extreme_perf, __ATOMIC_ACQUIRE);
    const int err = sysctl_handle_int(oidp, &val, 0, req);
    if (err || !req->newptr) return err;
    const uint32_t next = val ? 1u : 0u;
    __atomic_store_n(&fuxi_extreme_perf, next, __ATOMIC_RELEASE);
    printf("[fuxi-pm] sysctl kern.fuxi_extreme_perf=%u\n", next);
    return 0;
}

static const char d_fuxi_extreme_thermal[] BDE_DC =
    "Xiaomi 13 extreme thermal bypass (0=off, 1=disable software thermal throttling)";
SYSCTL_PROC(_kern, OID_AUTO, fuxi_extreme_thermal,
            CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED, NULL, 0,
            fuxi_sysctl_extreme_thermal, "I", d_fuxi_extreme_thermal);

static const char d_fuxi_extreme_perf[] BDE_DC =
    "Xiaomi 13 extreme performance mode (0=off, 1=lock CPU/L3/DDR/GPU to maximum)";
SYSCTL_PROC(_kern, OID_AUTO, fuxi_extreme_perf,
            CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED, NULL, 0,
            fuxi_sysctl_extreme_perf, "I", d_fuxi_extreme_perf);
