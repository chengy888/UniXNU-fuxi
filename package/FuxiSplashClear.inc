// SPDX-License-Identifier: MIT
// 12-14 Claude, fuxi: move SpringBoard's SplashBoard picture cache aside once, so the pictures are made again.
//
// Why: every app open here spends ~200 ms on SpringBoard's main thread in ImageIO PNGReadPlugin::copyImageBlockSetStandard,
// decoding a full-screen launch picture that SplashBoard cached as PNG before SnapshotFormat.inc chose JPEG for opaque ones
// (XBLaunchInterface initWithCoder: reads the cached file; a cached picture is never written again). Moving the cache
// aside makes SplashBoard draw and save each picture again, now in the format SnapshotFormat.inc picks.
//
// Switch: boot argument fuxi-splash-clear=1. Nothing is deleted: /var/mobile/Library/SplashBoard/Snapshots is renamed to
// Snapshots.fuxi-<seconds>, and only once per boot (kern.bootsessionuuid marker), so a SpringBoard restart keeps the new cache.
// To undo: rename the old directory back. Logs "fuxi splash: ..." to iOS's log (SpringBoard).
#include <dirent.h>
#include <errno.h>
#include <os/log.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

__attribute__((constructor)) static void fuxiSplashClear() {
    if (strcmp(getprogname(), "SpringBoard")) return;
    char args[1024] = {};
    size_t size = sizeof(args) - 1;
    if (sysctlbyname("kern.bootargs", args, &size, nullptr, 0)) return;
    const bool restore = strstr(args, "fuxi-splash-restore=1") != nullptr;
    if (!restore && !strstr(args, "fuxi-splash-clear=1")) return;
    char uuid[64] = {};
    size = sizeof(uuid) - 1;
    if (sysctlbyname("kern.bootsessionuuid", uuid, &size, nullptr, 0)) uuid[0] = 0;
    const char *base = "/var/mobile/Library/SplashBoard";
    char marker[256];
    snprintf(marker, sizeof marker, "%s/.fuxi-cleared-%s", base, uuid);
    struct stat st;
    if (!stat(marker, &st)) {os_log(OS_LOG_DEFAULT, "fuxi splash: already moved aside this boot"); return;}
    char from[256], to[256];
    if (restore) {
        // 12-14: fuxi-splash-restore=1 puts back the newest Snapshots.fuxi-<seconds> the clear switch moved aside
        // (m26-m29 ran 70-73 fps after the clear, against 81-86 before); the cache it replaces goes to Snapshots.after-<seconds>.
        DIR *d = opendir(base);
        char best[128] = {};
        if (d) {
            for (struct dirent *e; (e = readdir(d));)
                if (!strncmp(e->d_name, "Snapshots.fuxi-", 15) && strcmp(e->d_name, best) > 0) strlcpy(best, e->d_name, sizeof best);
            closedir(d);
        }
        if (!best[0]) {os_log(OS_LOG_DEFAULT, "fuxi splash: nothing to restore"); FILE *m = fopen(marker, "w"); if (m) fclose(m); return;}
        snprintf(from, sizeof from, "%s/Snapshots", base);
        snprintf(to, sizeof to, "%s/Snapshots.after-%ld", base, (long)time(nullptr));
        const int rc1 = rename(from, to);
        const int e1 = rc1 ? errno : 0;
        char old[256];
        snprintf(old, sizeof old, "%s/%s", base, best);
        const int rc2 = rename(old, from);
        const int e2 = rc2 ? errno : 0;
        FILE *m = fopen(marker, "w");
        if (m) fclose(m);
        os_log(OS_LOG_DEFAULT, "fuxi splash: restore %{public}s: aside rc %d errno %d, back rc %d errno %d", best, rc1, e1, rc2, e2);
        return;
    }
    snprintf(from, sizeof from, "%s/Snapshots", base);
    snprintf(to, sizeof to, "%s/Snapshots.fuxi-%ld", base, (long)time(nullptr));
    const int rc = rename(from, to);
    const int err = rc ? errno : 0;
    FILE *m = fopen(marker, "w");
    if (m) fclose(m);
    os_log(OS_LOG_DEFAULT, "fuxi splash: Snapshots -> %{public}s rc %d errno %d", to, rc, err);
}
