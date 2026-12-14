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
    if (sysctlbyname("kern.bootargs", args, &size, nullptr, 0) || !strstr(args, "fuxi-splash-clear=1")) return;
    char uuid[64] = {};
    size = sizeof(uuid) - 1;
    if (sysctlbyname("kern.bootsessionuuid", uuid, &size, nullptr, 0)) uuid[0] = 0;
    const char *base = "/var/mobile/Library/SplashBoard";
    char marker[256];
    snprintf(marker, sizeof marker, "%s/.fuxi-cleared-%s", base, uuid);
    struct stat st;
    if (!stat(marker, &st)) {os_log(OS_LOG_DEFAULT, "fuxi splash: already moved aside this boot"); return;}
    char from[256], to[256];
    snprintf(from, sizeof from, "%s/Snapshots", base);
    snprintf(to, sizeof to, "%s/Snapshots.fuxi-%ld", base, (long)time(nullptr));
    const int rc = rename(from, to);
    const int err = rc ? errno : 0;
    FILE *m = fopen(marker, "w");
    if (m) fclose(m);
    os_log(OS_LOG_DEFAULT, "fuxi splash: Snapshots -> %{public}s rc %d errno %d", to, rc, err);
}
