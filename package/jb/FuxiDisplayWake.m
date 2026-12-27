// SPDX-License-Identifier: MIT
// FuxiDisplayWake.m: Enables Settings UI toggles and runtime bridging on Xiaomi 13 (fuxi, iOS 27) for:
//   1. Auto-Brightness (Settings -> Accessibility -> Display & Text Size -> Auto-Brightness)
//   2. Tap to Wake (Settings -> Accessibility -> Touch -> Tap to Wake)
//   3. Raise to Wake (Settings -> Display & Brightness -> Raise to Wake)
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>

static NSString * const kFuxiWakeDomain = @"org.unixnu.fuxi.displaywake";

/* ---- Kernel sysctl bridge (works from sandboxed Preferences / SpringBoard / backboardd) ---- */
static int fuxiReadKernelWake(const char *name, int fallback) {
    int val = fallback;
    size_t len = sizeof(val);
    if (sysctlbyname(name, &val, &len, NULL, 0) == 0) {
        return val ? 1 : 0;
    }
    return fallback;
}

static void fuxiWriteKernelWake(const char *name, int val) {
    int v = val ? 1 : 0;
    (void)sysctlbyname(name, NULL, NULL, &v, sizeof(v));
}

static void fuxiSavePref(NSString *key, BOOL on) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             on ? kCFBooleanTrue : kCFBooleanFalse,
                             (__bridge CFStringRef)kFuxiWakeDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kFuxiWakeDomain);
}

static BOOL fuxiLoadPref(NSString *key, BOOL defVal) {
    Boolean exists = false;
    Boolean v = CFPreferencesGetAppBooleanValue((__bridge CFStringRef)key,
                                                (__bridge CFStringRef)kFuxiWakeDomain,
                                                &exists);
    return exists ? (v ? YES : NO) : defVal;
}

/* ---- Auto-Brightness bridge (CoreBrightness BrightnessSystemClient + backboardd BKEnableALS) ---- */
static id fuxiBrightnessClient(void) {
    static id client = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY);
        Class cls = objc_getClass("BrightnessSystemClient");
        if (cls) client = [[cls alloc] init];
    });
    return client;
}

static BOOL fuxiReadAutoBrightness(void) {
    id client = fuxiBrightnessClient();
    if (client) {
        SEL copySel = sel_registerName("copyPropertyForKey:");
        if ([client respondsToSelector:copySel]) {
            id val = ((id (*)(id, SEL, id))objc_msgSend)(client, copySel, @"DisplayAutoBrightnessEnabled");
            if (!val) val = ((id (*)(id, SEL, id))objc_msgSend)(client, copySel, @"AutoBrightnessEnabled");
            if ([val respondsToSelector:@selector(boolValue)]) return [val boolValue];
        }
    }
    Boolean exists = false;
    Boolean bk = CFPreferencesGetAppBooleanValue(CFSTR("BKEnableALS"), CFSTR("com.apple.backboardd"), &exists);
    if (exists) return bk ? YES : NO;
    return fuxiLoadPref(@"AutoBrightness", YES);
}

static void fuxiWriteAutoBrightness(BOOL on) {
    fuxiSavePref(@"AutoBrightness", on);
    CFPreferencesSetAppValue(CFSTR("BKEnableALS"),
                             on ? kCFBooleanTrue : kCFBooleanFalse,
                             CFSTR("com.apple.backboardd"));
    CFPreferencesAppSynchronize(CFSTR("com.apple.backboardd"));
    id client = fuxiBrightnessClient();
    if (client) {
        SEL setSel = sel_registerName("setProperty:forKey:");
        if ([client respondsToSelector:setSel]) {
            NSNumber *num = on ? @YES : @NO;
            ((BOOL (*)(id, SEL, id, id))objc_msgSend)(client, setSel, num, @"DisplayAutoBrightnessEnabled");
            ((BOOL (*)(id, SEL, id, id))objc_msgSend)(client, setSel, num, @"AutoBrightnessEnabled");
        }
    }
    os_log(OS_LOG_DEFAULT, "FuxiDisplayWake: Auto-Brightness set to %d", on ? 1 : 0);
}

/* ---- 1. Auto-Brightness (CBABModuleiOS addHIDServiceClient: in backboardd) ---- */
static BOOL (*gOrigAddAls)(id, SEL, void *);

static BOOL fuxiAddAls(id self, SEL cmd, void *service) {
    static CFNumberRef (*registryID)(void *);
    static Boolean (*conforms)(void *, uint32_t, uint32_t);
    static CFMutableDictionaryRef (*idMatching)(uint64_t), (*nameMatching)(const char *);
    static uint32_t (*lookup)(uint32_t, CFDictionaryRef);
    static int (*entryID)(uint32_t, uint64_t *), (*drop)(uint32_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        registryID = (CFNumberRef (*)(void *))dlsym(RTLD_DEFAULT, "IOHIDServiceClientGetRegistryID");
        conforms = (Boolean (*)(void *, uint32_t, uint32_t))dlsym(RTLD_DEFAULT, "IOHIDServiceClientConformsTo");
        idMatching = (CFMutableDictionaryRef (*)(uint64_t))dlsym(RTLD_DEFAULT, "IORegistryEntryIDMatching");
        nameMatching = (CFMutableDictionaryRef (*)(const char *))dlsym(RTLD_DEFAULT, "IOServiceMatching");
        lookup = (uint32_t (*)(uint32_t, CFDictionaryRef))dlsym(RTLD_DEFAULT, "IOServiceGetMatchingService");
        entryID = (int (*)(uint32_t, uint64_t *))dlsym(RTLD_DEFAULT, "IORegistryEntryGetRegistryEntryID");
        drop = (int (*)(uint32_t))dlsym(RTLD_DEFAULT, "IOObjectRelease");
    });
    if (!service || !registryID || !conforms || !idMatching || !nameMatching || !lookup || !entryID || !drop ||
        !conforms(service, 0xff00, 4)) {
        return gOrigAddAls(self, cmd, service);
    }
    CFNumberRef *slot = (CFNumberRef *)((uint8_t *)service + 0x10);
    CFNumberRef own = registryID(service);
    uint64_t value = 0, entry = 0;
    if (own && *slot == own) CFNumberGetValue(own, kCFNumberSInt64Type, &value);
    uint32_t real = value ? lookup(0, idMatching(value)) : 0;
    uint32_t panel = real ? 0 : lookup(0, nameMatching("AppleARMBacklight"));
    if (panel) entryID(panel, &entry);
    if (real) drop(real);
    if (panel) drop(panel);
    if (!value || !entry) return gOrigAddAls(self, cmd, service);
    CFNumberRef other = CFNumberCreate(NULL, kCFNumberSInt64Type, &entry);
    *slot = other;
    BOOL ok = gOrigAddAls(self, cmd, service);
    *slot = own;
    if (other) CFRelease(other);
    return ok;
}

/* ---- 2. Capability Hooks (CMWakeGestureManager / AXSettings / BrightnessSystemClient) ---- */
static BOOL fuxiReturnYes(id self, SEL cmd) {
    (void)self; (void)cmd;
    return YES;
}

static id (*gOrigCopyProp)(id, SEL, id);
static id fuxiCopyProp(id self, SEL cmd, id key) {
    id res = gOrigCopyProp ? gOrigCopyProp(self, cmd, key) : nil;
    if ([key isKindOfClass:[NSString class]]) {
        NSString *k = (NSString *)key;
        if ([k isEqualToString:@"AutoBrightnessSupported"] ||
            [k isEqualToString:@"DisplayAutoBrightnessSupported"]) {
            return @YES;
        }
        if ([k isEqualToString:@"Supported"] && !res) {
            return @YES;
        }
    }
    return res;
}

/* ---- 3. Settings Switch Handlers & Dynamic Specifier Injection (Preferences) ---- */
static BOOL fuxiIsZhLocale(void) {
    NSArray<NSString *> *langs = [NSLocale preferredLanguages];
    NSString *first = langs.firstObject;
    return first && [first hasPrefix:@"zh"];
}

static void fuxiHandleSpecifierWrite(id spec, id val) {
    if (!spec || ![val respondsToSelector:@selector(boolValue)]) return;
    BOOL on = [val boolValue];
    NSString *ident = [spec respondsToSelector:sel_registerName("identifier")]
        ? ((id (*)(id, SEL))objc_msgSend)(spec, sel_registerName("identifier")) : nil;
    NSString *key = [spec respondsToSelector:sel_registerName("propertyForKey:")]
        ? ((id (*)(id, SEL, id))objc_msgSend)(spec, sel_registerName("propertyForKey:"), @"key") : nil;
    NSString *name = [spec respondsToSelector:sel_registerName("name")]
        ? ((id (*)(id, SEL))objc_msgSend)(spec, sel_registerName("name")) : nil;
    NSString *all = [NSString stringWithFormat:@"%@|%@|%@", ident ?: @"", key ?: @"", name ?: @""];
    if ([all rangeOfString:@"RAISE_TO_WAKE" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [all rangeOfString:@"RaiseToWake" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [all rangeOfString:@"WakeOnRaise" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [all rangeOfString:@"抬起唤醒"].location != NSNotFound ||
        [all rangeOfString:@"Raise to Wake" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        fuxiWriteKernelWake("kern.fuxi_rtw", on ? 1 : 0);
        fuxiSavePref(@"RaiseToWake", on);
    } else if ([all rangeOfString:@"TAP_TO_WAKE" options:NSCaseInsensitiveSearch].location != NSNotFound ||
               [all rangeOfString:@"TapToWake" options:NSCaseInsensitiveSearch].location != NSNotFound ||
               [all rangeOfString:@"WakeOnTap" options:NSCaseInsensitiveSearch].location != NSNotFound ||
               [all rangeOfString:@"轻点唤醒"].location != NSNotFound ||
               [all rangeOfString:@"Tap to Wake" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        fuxiWriteKernelWake("kern.fuxi_ttw", on ? 1 : 0);
        fuxiSavePref(@"TapToWake", on);
    } else if ([all rangeOfString:@"AUTO_BRIGHTNESS" options:NSCaseInsensitiveSearch].location != NSNotFound ||
               [all rangeOfString:@"AutoBrightness" options:NSCaseInsensitiveSearch].location != NSNotFound ||
               [all rangeOfString:@"BKEnableALS" options:NSCaseInsensitiveSearch].location != NSNotFound ||
               [all rangeOfString:@"自动亮度"].location != NSNotFound ||
               [all rangeOfString:@"Auto-Brightness" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        fuxiWriteAutoBrightness(on);
    }
}

static id fuxiGetRaiseToWake(id self, SEL cmd, id spec) {
    (void)self; (void)cmd; (void)spec;
    return @(fuxiReadKernelWake("kern.fuxi_rtw", fuxiLoadPref(@"RaiseToWake", YES) ? 1 : 0) != 0);
}

static void fuxiSetRaiseToWakeMethod(id self, SEL cmd, id val, id spec) {
    (void)self; (void)cmd; (void)spec;
    if ([val respondsToSelector:@selector(boolValue)]) {
        BOOL on = [val boolValue];
        fuxiWriteKernelWake("kern.fuxi_rtw", on ? 1 : 0);
        fuxiSavePref(@"RaiseToWake", on);
    }
}

static id fuxiGetTapToWake(id self, SEL cmd, id spec) {
    (void)self; (void)cmd; (void)spec;
    return @(fuxiReadKernelWake("kern.fuxi_ttw", fuxiLoadPref(@"TapToWake", YES) ? 1 : 0) != 0);
}

static void fuxiSetTapToWakeMethod(id self, SEL cmd, id val, id spec) {
    (void)self; (void)cmd; (void)spec;
    if ([val respondsToSelector:@selector(boolValue)]) {
        BOOL on = [val boolValue];
        fuxiWriteKernelWake("kern.fuxi_ttw", on ? 1 : 0);
        fuxiSavePref(@"TapToWake", on);
    }
}

static id fuxiGetAutoBrightness(id self, SEL cmd, id spec) {
    (void)self; (void)cmd; (void)spec;
    return @(fuxiReadAutoBrightness());
}

static void fuxiSetAutoBrightnessMethod(id self, SEL cmd, id val, id spec) {
    (void)self; (void)cmd; (void)spec;
    if ([val respondsToSelector:@selector(boolValue)]) {
        fuxiWriteAutoBrightness([val boolValue]);
    }
}

static id fuxiMakeSwitchSpecifier(NSString *title, NSString *ident, id target, SEL getter, SEL setter) {
    Class psSpecCls = objc_getClass("PSSpecifier");
    if (!psSpecCls) return nil;
    SEL createSel = sel_registerName("preferenceSpecifierNamed:target:set:get:detail:cell:edit:");
    if (![psSpecCls respondsToSelector:createSel]) return nil;
    // PSSwitchCell == 6
    id spec = ((id (*)(id, SEL, id, id, SEL, SEL, Class, long long, Class))objc_msgSend)(
        psSpecCls, createSel, title, target, setter, getter, Nil, 6, Nil);
    if (spec && [spec respondsToSelector:sel_registerName("setIdentifier:")]) {
        ((void (*)(id, SEL, id))objc_msgSend)(spec, sel_registerName("setIdentifier:"), ident);
    }
    return spec;
}

static void fuxiInjectMissingSpecifiers(id controller) {
    if (!controller || ![controller respondsToSelector:sel_registerName("specifiers")]) return;
    id raw = ((id (*)(id, SEL))objc_msgSend)(controller, sel_registerName("specifiers"));
    if (![raw isKindOfClass:[NSArray class]]) return;
    NSArray *arr = (NSArray *)raw;
    if (arr.count == 0) return;

    NSString *clsName = NSStringFromClass([controller class]) ?: @"";
    BOOL isDisplayBrightness = NO, isTouch = NO, isDisplayText = NO;
    BOOL hasRaiseToWake = NO, hasTapToWake = NO, hasAutoBrightness = NO;
    id afterAutoLock = nil, afterReachability = nil;

    if ([clsName rangeOfString:@"DisplayAndBrightness" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [clsName isEqualToString:@"DBSSettingsController"]) {
        isDisplayBrightness = YES;
    }
    if ([clsName rangeOfString:@"TouchAndReachability" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [clsName rangeOfString:@"AXTouch" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        isTouch = YES;
    }
    if ([clsName rangeOfString:@"DisplayText" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [clsName rangeOfString:@"AXDisplayController" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        isDisplayText = YES;
    }

    for (id s in arr) {
        NSString *ident = [s respondsToSelector:sel_registerName("identifier")]
            ? ((id (*)(id, SEL))objc_msgSend)(s, sel_registerName("identifier")) : nil;
        NSString *name = [s respondsToSelector:sel_registerName("name")]
            ? ((id (*)(id, SEL))objc_msgSend)(s, sel_registerName("name")) : nil;
        NSString *u = ident ?: @"";
        NSString *n = name ?: @"";

        /* Detect Display & Brightness pane */
        if ([u isEqualToString:@"AUTOLOCK"] || [u isEqualToString:@"AUTO_LOCK"] ||
            [n rangeOfString:@"自动锁定"].location != NSNotFound ||
            [n rangeOfString:@"Auto-Lock" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            isDisplayBrightness = YES;
            afterAutoLock = s;
        }
        if ([u isEqualToString:@"BRIGHTNESS"] || [u isEqualToString:@"NIGHT_SHIFT"] ||
            [u isEqualToString:@"TRUE_TONE"] || [u isEqualToString:@"APPEARANCE_GROUP"]) {
            isDisplayBrightness = YES;
        }
        if ([u rangeOfString:@"RAISE_TO_WAKE" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [u rangeOfString:@"RaiseToWake" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [n rangeOfString:@"抬起唤醒"].location != NSNotFound ||
            [n rangeOfString:@"Raise to Wake" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            hasRaiseToWake = YES;
        }

        /* Detect Accessibility -> Touch pane */
        if ([u isEqualToString:@"REACHABILITY"] || [u isEqualToString:@"Reachability"] ||
            [n rangeOfString:@"便捷访问"].location != NSNotFound ||
            [n rangeOfString:@"Reachability" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            isTouch = YES;
            afterReachability = s;
        }
        if ([u isEqualToString:@"ASSISTIVE_TOUCH"] || [u isEqualToString:@"AssistiveTouch"] ||
            [u isEqualToString:@"HAPTIC_TOUCH"] || [u isEqualToString:@"TOUCH_ACCOMMODATIONS"] ||
            [u isEqualToString:@"BACK_TAP"] ||
            [n rangeOfString:@"辅助触控"].location != NSNotFound ||
            [n rangeOfString:@"触控调节"].location != NSNotFound) {
            isTouch = YES;
        }
        if ([u rangeOfString:@"TAP_TO_WAKE" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [u rangeOfString:@"TapToWake" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [n rangeOfString:@"轻点唤醒"].location != NSNotFound ||
            [n rangeOfString:@"Tap to Wake" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            hasTapToWake = YES;
        }

        /* Detect Accessibility -> Display & Text Size pane */
        if ([u isEqualToString:@"REDUCE_WHITE_POINT"] || [u isEqualToString:@"ReduceWhitePoint"] ||
            [u isEqualToString:@"WHITE_POINT"] || [u isEqualToString:@"SMART_INVERT"] ||
            [u isEqualToString:@"INVERT_COLORS"] || [u isEqualToString:@"DIFFERENTIATE_WITHOUT_COLOR"] ||
            [u isEqualToString:@"REDUCE_TRANSPARENCY"] ||
            [n rangeOfString:@"降低白点值"].location != NSNotFound ||
            [n rangeOfString:@"智能反转"].location != NSNotFound ||
            [n rangeOfString:@"Reduce White Point" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            isDisplayText = YES;
        }
        if ([u rangeOfString:@"AUTO_BRIGHTNESS" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [u rangeOfString:@"AutoBrightness" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [n rangeOfString:@"自动亮度"].location != NSNotFound ||
            [n rangeOfString:@"Auto-Brightness" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            hasAutoBrightness = YES;
        }
    }

    SEL insertAfterSel = sel_registerName("insertSpecifier:afterSpecifier:animated:");
    SEL addSel = sel_registerName("addSpecifier:animated:");

    if (isDisplayBrightness && !hasRaiseToWake) {
        NSString *title = fuxiIsZhLocale() ? @"抬起唤醒" : @"Raise to Wake";
        id spec = fuxiMakeSwitchSpecifier(title, @"FUXI_RAISE_TO_WAKE", controller,
                                          @selector(fuxiGetRaiseToWake:),
                                          @selector(fuxiSetRaiseToWake:specifier:));
        if (spec) {
            if (afterAutoLock && [controller respondsToSelector:insertAfterSel]) {
                ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(controller, insertAfterSel, spec, afterAutoLock, NO);
            } else if ([controller respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, addSel, spec, NO);
            }
            afterAutoLock = spec;
        }
    }
    if (isDisplayBrightness && !hasTapToWake) {
        NSString *title = fuxiIsZhLocale() ? @"轻点唤醒" : @"Tap to Wake";
        id spec = fuxiMakeSwitchSpecifier(title, @"FUXI_TAP_TO_WAKE_DISPLAY", controller,
                                          @selector(fuxiGetTapToWake:),
                                          @selector(fuxiSetTapToWake:specifier:));
        if (spec) {
            if (afterAutoLock && [controller respondsToSelector:insertAfterSel]) {
                ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(controller, insertAfterSel, spec, afterAutoLock, NO);
            } else if ([controller respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, addSel, spec, NO);
            }
        }
    }

    if (isTouch && !hasTapToWake) {
        NSString *title = fuxiIsZhLocale() ? @"轻点唤醒" : @"Tap to Wake";
        id spec = fuxiMakeSwitchSpecifier(title, @"FUXI_TAP_TO_WAKE", controller,
                                          @selector(fuxiGetTapToWake:),
                                          @selector(fuxiSetTapToWake:specifier:));
        if (spec) {
            if (afterReachability && [controller respondsToSelector:insertAfterSel]) {
                ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(controller, insertAfterSel, spec, afterReachability, NO);
            } else if ([controller respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, addSel, spec, NO);
            }
        }
    }

    if (isDisplayText && !hasAutoBrightness) {
        NSString *title = fuxiIsZhLocale() ? @"自动亮度调节" : @"Auto-Brightness";
        id spec = fuxiMakeSwitchSpecifier(title, @"FUXI_AUTO_BRIGHTNESS", controller,
                                          @selector(fuxiGetAutoBrightness:),
                                          @selector(fuxiSetAutoBrightness:specifier:));
        if (spec && [controller respondsToSelector:addSel]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, addSel, spec, NO);
        }
    }
}

static void (*gOrigViewWillAppear)(id, SEL, BOOL);
static void fuxiViewWillAppear(id self, SEL cmd, BOOL animated) {
    if (gOrigViewWillAppear) gOrigViewWillAppear(self, cmd, animated);
    fuxiInjectMissingSpecifiers(self);
}

static id (*gOrigPerformSetter)(id, SEL, id);
static id fuxiPerformSetter(id self, SEL cmd, id val) {
    id res = gOrigPerformSetter ? gOrigPerformSetter(self, cmd, val) : nil;
    fuxiHandleSpecifierWrite(self, val);
    return res;
}

static void (*gOrigSetPrefVal)(id, SEL, id, id);
static void fuxiSetPrefVal(id self, SEL cmd, id val, id spec) {
    if (gOrigSetPrefVal) gOrigSetPrefVal(self, cmd, val, spec);
    fuxiHandleSpecifierWrite(spec, val);
}

static void (*gOrigSetRaiseToWake)(id, SEL, id, id);
static void fuxiSetRaiseToWake(id self, SEL cmd, id val, id spec) {
    if (gOrigSetRaiseToWake) gOrigSetRaiseToWake(self, cmd, val, spec);
    if ([val respondsToSelector:@selector(boolValue)]) {
        BOOL on = [val boolValue];
        fuxiWriteKernelWake("kern.fuxi_rtw", on ? 1 : 0);
        fuxiSavePref(@"RaiseToWake", on);
    }
}

static void hookInstance(const char *clsName, const char *selName, IMP repl, IMP *origOut) {
    Class c = objc_getClass(clsName);
    if (!c) return;
    Method m = class_getInstanceMethod(c, sel_registerName(selName));
    if (!m) return;
    IMP cur = method_getImplementation(m);
    if (cur == repl) return;
    IMP prev = method_setImplementation(m, repl);
    if (origOut && !*origOut) *origOut = prev;
}

static void hookClass(const char *clsName, const char *selName, IMP repl) {
    Class c = objc_getClass(clsName);
    if (!c) return;
    Method m = class_getClassMethod(c, sel_registerName(selName));
    if (!m) return;
    method_setImplementation(m, repl);
}

static void installHooks(void) {
    const char *prog = getprogname();
    if (!prog) return;

    if (strcmp(prog, "backboardd") == 0) {
        hookInstance("CBABModuleiOS", "addHIDServiceClient:", (IMP)fuxiAddAls, (IMP *)&gOrigAddAls);
    }

    /* Raise to Wake availability in SpringBoard, Preferences, backboardd */
    dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_LAZY);
    hookClass("CMWakeGestureManager", "isWakeGestureAvailable", (IMP)fuxiReturnYes);
    hookClass("CMWakeGestureManager", "isWakeGestureOverrideEnabled", (IMP)fuxiReturnYes);

    /* Tap to Wake & Auto-Brightness capability overrides */
    dlopen("/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities", RTLD_LAZY);
    dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY);
    hookInstance("AXSettings", "tapToWakeSupported", (IMP)fuxiReturnYes, NULL);
    hookClass("AXSettings", "tapToWakeSupported", (IMP)fuxiReturnYes);
    hookInstance("BrightnessSystemClient", "isAutoBrightnessSupported", (IMP)fuxiReturnYes, NULL);
    hookInstance("BrightnessSystemClient", "copyPropertyForKey:", (IMP)fuxiCopyProp, (IMP *)&gOrigCopyProp);

    /* Preferences UI hooks: switch interception + viewWillAppear dynamic specifier injection */
    if (strcmp(prog, "Preferences") == 0 || strcmp(prog, "Settings") == 0) {
        dlopen("/System/Library/PrivateFrameworks/Preferences.framework/Preferences", RTLD_LAZY);
        Class psList = objc_getClass("PSListController");
        if (psList) {
            class_addMethod(psList, @selector(fuxiGetRaiseToWake:), (IMP)fuxiGetRaiseToWake, "@@:@");
            class_addMethod(psList, @selector(fuxiSetRaiseToWake:specifier:), (IMP)fuxiSetRaiseToWakeMethod, "v@:@@");
            class_addMethod(psList, @selector(fuxiGetTapToWake:), (IMP)fuxiGetTapToWake, "@@:@");
            class_addMethod(psList, @selector(fuxiSetTapToWake:specifier:), (IMP)fuxiSetTapToWakeMethod, "v@:@@");
            class_addMethod(psList, @selector(fuxiGetAutoBrightness:), (IMP)fuxiGetAutoBrightness, "@@:@");
            class_addMethod(psList, @selector(fuxiSetAutoBrightness:specifier:), (IMP)fuxiSetAutoBrightnessMethod, "v@:@@");
            hookInstance("PSListController", "viewWillAppear:", (IMP)fuxiViewWillAppear, (IMP *)&gOrigViewWillAppear);
            hookInstance("PSListController", "setPreferenceValue:specifier:", (IMP)fuxiSetPrefVal, (IMP *)&gOrigSetPrefVal);
        }
        hookInstance("PSSpecifier", "performSetterWithValue:", (IMP)fuxiPerformSetter, (IMP *)&gOrigPerformSetter);
        hookInstance("DBSDisplayAndBrightnessSettingsController", "setRaiseToWake:specifier:", (IMP)fuxiSetRaiseToWake, (IMP *)&gOrigSetRaiseToWake);
        hookInstance("DBSSettingsController", "setRaiseToWake:specifier:", (IMP)fuxiSetRaiseToWake, (IMP *)&gOrigSetRaiseToWake);
    }
}

/* --------------------------------------------------------------------------
 * Boot-time Shader Cache Integrity Check & Blocking Progress HUD (SpringBoard)
 * -------------------------------------------------------------------------- */

static NSString *const kFuxiShaderStatePath =
    @"/private/var/mobile/Library/Caches/com.apple.springboard/fuxi-shader-integrity.plist";
static NSString *const kFuxiShaderCacheVersion = @"air-cache-v14-fuxi-r2";

@interface FuxiShaderProgressOverlay : NSObject
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIView *shadowContainer;
@property (nonatomic, strong) UIView *badgeView;
@property (nonatomic, strong) CAGradientLayer *badgeGradient;
@property (nonatomic, strong) UIImageView *badgeIconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIView *progressTrack;
@property (nonatomic, strong) UIView *progressFill;
@property (nonatomic, strong) CAGradientLayer *progressGradient;
@property (nonatomic, strong) NSLayoutConstraint *progressWidthConstraint;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, strong) UILabel *etaLabel;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIView *lockPill;
@property (nonatomic, strong) UIButton *doneButton;
@property (nonatomic, assign) BOOL finished;
@end

@implementation FuxiShaderProgressOverlay

- (UIWindowScene *)activeWindowScene {
    if (@available(iOS 13.0, *)) {
        NSSet<UIScene *> *scenes = [UIApplication sharedApplication].connectedScenes;
        UIWindowScene *fallback = nil;
        for (UIScene *s in scenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)s;
                if (ws.activationState == UISceneActivationStateForegroundActive) {
                    return ws;
                }
                if (!fallback) fallback = ws;
            }
        }
        return fallback;
    }
    return nil;
}

- (void)showBlockingHUD {
    UIWindowScene *scene = [self activeWindowScene];
    UIWindow *win = nil;
    if (scene) {
        win = [[UIWindow alloc] initWithWindowScene:scene];
    } else {
        win = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }
    win.windowLevel = UIWindowLevelAlert + 500.0;
    win.backgroundColor = [UIColor clearColor];
    win.userInteractionEnabled = YES;

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    vc.modalInPresentation = YES;

    /* Full-screen frosted dark backdrop */
    UIVisualEffectView *backdrop = [[UIVisualEffectView alloc] initWithEffect:
                                    [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    backdrop.frame = vc.view.bounds;
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [vc.view addSubview:backdrop];

    UIView *dimOverlay = [[UIView alloc] initWithFrame:vc.view.bounds];
    dimOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    dimOverlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.25];
    [vc.view addSubview:dimOverlay];

    /* Soft elevated shadow container */
    UIView *shadowBox = [[UIView alloc] init];
    shadowBox.translatesAutoresizingMaskIntoConstraints = NO;
    shadowBox.backgroundColor = [UIColor clearColor];
    shadowBox.layer.shadowColor = [UIColor blackColor].CGColor;
    shadowBox.layer.shadowOpacity = 0.34f;
    shadowBox.layer.shadowRadius = 30.0f;
    shadowBox.layer.shadowOffset = CGSizeMake(0.0, 16.0);
    [vc.view addSubview:shadowBox];
    self.shadowContainer = shadowBox;

    /* Liquid Glass style card */
    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:
                                [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterial]];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.cornerRadius = 28.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 0.8;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    card.clipsToBounds = YES;
    [shadowBox addSubview:card];

    UIView *content = card.contentView;

    /* Top circular gradient badge (60x60) */
    UIView *badge = [[UIView alloc] init];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.layer.cornerRadius = 30.0;
    badge.clipsToBounds = YES;
    CAGradientLayer *bgGrad = [CAGradientLayer layer];
    bgGrad.frame = CGRectMake(0, 0, 60, 60);
    bgGrad.colors = @[
        (id)[UIColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.37 green:0.36 blue:0.90 alpha:1.0].CGColor
    ];
    bgGrad.startPoint = CGPointMake(0.0, 0.0);
    bgGrad.endPoint = CGPointMake(1.0, 1.0);
    [badge.layer insertSublayer:bgGrad atIndex:0];
    [content addSubview:badge];
    self.badgeView = badge;
    self.badgeGradient = bgGrad;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.tintColor = [UIColor whiteColor];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:26.0 weight:UIImageSymbolWeightSemibold];
    UIImage *gearImg = [UIImage systemImageNamed:@"cpu.fill" withConfiguration:symCfg];
    if (!gearImg) gearImg = [UIImage systemImageNamed:@"sparkles" withConfiguration:symCfg];
    iconView.image = gearImg;
    [badge addSubview:iconView];
    self.badgeIconView = iconView;

    /* Gentle breathing pulse on badge icon while compiling */
    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    pulse.fromValue = @(0.92);
    pulse.toValue = @(1.08);
    pulse.duration = 1.1;
    pulse.autoreverses = YES;
    pulse.repeatCount = HUGE_VALF;
    pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [iconView.layer addAnimation:pulse forKey:@"fuxiPulse"];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"正在优化图形着色器";
    title.textAlignment = NSTextAlignmentCenter;
    title.font = [UIFont systemFontOfSize:20.0 weight:UIFontWeightBold];
    title.textColor = [UIColor labelColor];
    [content addSubview:title];
    self.titleLabel = title;

    UILabel *sub = [[UILabel alloc] init];
    sub.translatesAutoresizingMaskIntoConstraints = NO;
    sub.text = @"检测到系统着色器缓存不完整，正在构建完整缓存以保障流畅渲染";
    sub.textAlignment = NSTextAlignmentCenter;
    sub.numberOfLines = 0;
    sub.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    sub.textColor = [UIColor secondaryLabelColor];
    [content addSubview:sub];
    self.subtitleLabel = sub;

    /* Custom gradient progress bar (8pt tall) */
    UIView *track = [[UIView alloc] init];
    track.translatesAutoresizingMaskIntoConstraints = NO;
    track.backgroundColor = [UIColor quaternarySystemFillColor];
    track.layer.cornerRadius = 4.5;
    track.clipsToBounds = YES;
    [content addSubview:track];
    self.progressTrack = track;

    UIView *fill = [[UIView alloc] init];
    fill.translatesAutoresizingMaskIntoConstraints = NO;
    fill.layer.cornerRadius = 4.5;
    fill.clipsToBounds = YES;
    CAGradientLayer *pGrad = [CAGradientLayer layer];
    pGrad.frame = CGRectMake(0, 0, 288, 9);
    pGrad.colors = @[
        (id)[UIColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.35 green:0.78 blue:0.98 alpha:1.0].CGColor
    ];
    pGrad.startPoint = CGPointMake(0.0, 0.5);
    pGrad.endPoint = CGPointMake(1.0, 0.5);
    [fill.layer insertSublayer:pGrad atIndex:0];
    [track addSubview:fill];
    self.progressFill = fill;
    self.progressGradient = pGrad;

    NSLayoutConstraint *widthC = [fill.widthAnchor constraintEqualToConstant:0.0];
    self.progressWidthConstraint = widthC;

    /* Inset stats card */
    UIView *statsCard = [[UIView alloc] init];
    statsCard.translatesAutoresizingMaskIntoConstraints = NO;
    statsCard.backgroundColor = [UIColor secondarySystemFillColor];
    statsCard.layer.cornerRadius = 16.0;
    statsCard.layer.cornerCurve = kCACornerCurveContinuous;
    [content addSubview:statsCard];

    UILabel *pct = [[UILabel alloc] init];
    pct.translatesAutoresizingMaskIntoConstraints = NO;
    pct.text = @"0%";
    pct.font = [UIFont monospacedDigitSystemFontOfSize:26.0 weight:UIFontWeightBold];
    pct.textColor = [UIColor labelColor];
    [statsCard addSubview:pct];
    self.percentLabel = pct;

    UILabel *cntLbl = [[UILabel alloc] init];
    cntLbl.translatesAutoresizingMaskIntoConstraints = NO;
    cntLbl.text = @"正在扫描着色器库...";
    cntLbl.textAlignment = NSTextAlignmentRight;
    cntLbl.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
    cntLbl.textColor = [UIColor labelColor];
    [statsCard addSubview:cntLbl];
    self.countLabel = cntLbl;

    UILabel *etaLbl = [[UILabel alloc] init];
    etaLbl.translatesAutoresizingMaskIntoConstraints = NO;
    etaLbl.text = @"准备中";
    etaLbl.textAlignment = NSTextAlignmentRight;
    etaLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    etaLbl.textColor = [UIColor secondaryLabelColor];
    [statsCard addSubview:etaLbl];
    self.etaLabel = etaLbl;

    UIView *sep = [[UIView alloc] init];
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    sep.backgroundColor = [UIColor separatorColor];
    sep.alpha = 0.45;
    [statsCard addSubview:sep];

    UIView *dot = [[UIView alloc] init];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.backgroundColor = [UIColor systemBlueColor];
    dot.layer.cornerRadius = 3.5;
    [statsCard addSubview:dot];
    self.statusDot = dot;

    UILabel *detail = [[UILabel alloc] init];
    detail.translatesAutoresizingMaskIntoConstraints = NO;
    detail.text = @"正在初始化 Metal 编译器...";
    detail.lineBreakMode = NSLineBreakByTruncatingMiddle;
    detail.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    detail.textColor = [UIColor secondaryLabelColor];
    [statsCard addSubview:detail];
    self.detailLabel = detail;

    /* Bottom locked capsule (shown while compiling, no close button) */
    UIView *lockPill = [[UIView alloc] init];
    lockPill.translatesAutoresizingMaskIntoConstraints = NO;
    lockPill.backgroundColor = [UIColor colorWithRed:1.0 green:0.58 blue:0.0 alpha:0.14];
    lockPill.layer.cornerRadius = 14.0;
    [content addSubview:lockPill];
    self.lockPill = lockPill;

    UIImageView *lockIcon = [[UIImageView alloc] init];
    lockIcon.translatesAutoresizingMaskIntoConstraints = NO;
    lockIcon.tintColor = [UIColor systemOrangeColor];
    lockIcon.contentMode = UIViewContentModeScaleAspectFit;
    lockIcon.image = [UIImage systemImageNamed:@"lock.fill"
                             withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightSemibold]];
    [lockPill addSubview:lockIcon];

    UILabel *lockLbl = [[UILabel alloc] init];
    lockLbl.translatesAutoresizingMaskIntoConstraints = NO;
    lockLbl.text = @"编译完成前无法关闭此窗口";
    lockLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    lockLbl.textColor = [UIColor systemOrangeColor];
    [lockPill addSubview:lockLbl];

    /* Done button (hidden until compilation completes) */
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn setTitle:@"完成" forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.backgroundColor = [UIColor systemBlueColor];
    btn.layer.cornerRadius = 14.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.hidden = YES;
    [btn addTarget:self action:@selector(onDoneTapped) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:btn];
    self.doneButton = btn;

    [NSLayoutConstraint activateConstraints:@[
        [shadowBox.centerXAnchor constraintEqualToAnchor:vc.view.centerXAnchor],
        [shadowBox.centerYAnchor constraintEqualToAnchor:vc.view.centerYAnchor],
        [shadowBox.widthAnchor constraintEqualToConstant:332.0],

        [card.topAnchor constraintEqualToAnchor:shadowBox.topAnchor],
        [card.bottomAnchor constraintEqualToAnchor:shadowBox.bottomAnchor],
        [card.leadingAnchor constraintEqualToAnchor:shadowBox.leadingAnchor],
        [card.trailingAnchor constraintEqualToAnchor:shadowBox.trailingAnchor],

        [badge.topAnchor constraintEqualToAnchor:content.topAnchor constant:24.0],
        [badge.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [badge.widthAnchor constraintEqualToConstant:60.0],
        [badge.heightAnchor constraintEqualToConstant:60.0],

        [iconView.centerXAnchor constraintEqualToAnchor:badge.centerXAnchor],
        [iconView.centerYAnchor constraintEqualToAnchor:badge.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:30.0],
        [iconView.heightAnchor constraintEqualToConstant:30.0],

        [title.topAnchor constraintEqualToAnchor:badge.bottomAnchor constant:16.0],
        [title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22.0],
        [title.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22.0],

        [sub.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:6.0],
        [sub.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22.0],
        [sub.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22.0],

        [track.topAnchor constraintEqualToAnchor:sub.bottomAnchor constant:20.0],
        [track.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22.0],
        [track.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22.0],
        [track.heightAnchor constraintEqualToConstant:9.0],

        [fill.topAnchor constraintEqualToAnchor:track.topAnchor],
        [fill.bottomAnchor constraintEqualToAnchor:track.bottomAnchor],
        [fill.leadingAnchor constraintEqualToAnchor:track.leadingAnchor],
        widthC,

        [statsCard.topAnchor constraintEqualToAnchor:track.bottomAnchor constant:14.0],
        [statsCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22.0],
        [statsCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22.0],

        [pct.topAnchor constraintEqualToAnchor:statsCard.topAnchor constant:12.0],
        [pct.leadingAnchor constraintEqualToAnchor:statsCard.leadingAnchor constant:14.0],

        [cntLbl.topAnchor constraintEqualToAnchor:statsCard.topAnchor constant:12.0],
        [cntLbl.trailingAnchor constraintEqualToAnchor:statsCard.trailingAnchor constant:-14.0],

        [etaLbl.topAnchor constraintEqualToAnchor:cntLbl.bottomAnchor constant:2.0],
        [etaLbl.trailingAnchor constraintEqualToAnchor:statsCard.trailingAnchor constant:-14.0],

        [sep.topAnchor constraintEqualToAnchor:pct.bottomAnchor constant:10.0],
        [sep.leadingAnchor constraintEqualToAnchor:statsCard.leadingAnchor constant:12.0],
        [sep.trailingAnchor constraintEqualToAnchor:statsCard.trailingAnchor constant:-12.0],
        [sep.heightAnchor constraintEqualToConstant:0.5],

        [dot.leadingAnchor constraintEqualToAnchor:statsCard.leadingAnchor constant:14.0],
        [dot.centerYAnchor constraintEqualToAnchor:detail.centerYAnchor],
        [dot.widthAnchor constraintEqualToConstant:7.0],
        [dot.heightAnchor constraintEqualToConstant:7.0],

        [detail.topAnchor constraintEqualToAnchor:sep.bottomAnchor constant:9.0],
        [detail.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:8.0],
        [detail.trailingAnchor constraintEqualToAnchor:statsCard.trailingAnchor constant:-14.0],
        [detail.bottomAnchor constraintEqualToAnchor:statsCard.bottomAnchor constant:-11.0],

        [lockPill.topAnchor constraintEqualToAnchor:statsCard.bottomAnchor constant:16.0],
        [lockPill.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [lockPill.heightAnchor constraintEqualToConstant:28.0],

        [lockIcon.leadingAnchor constraintEqualToAnchor:lockPill.leadingAnchor constant:12.0],
        [lockIcon.centerYAnchor constraintEqualToAnchor:lockPill.centerYAnchor],
        [lockIcon.widthAnchor constraintEqualToConstant:12.0],
        [lockIcon.heightAnchor constraintEqualToConstant:12.0],

        [lockLbl.leadingAnchor constraintEqualToAnchor:lockIcon.trailingAnchor constant:5.0],
        [lockLbl.trailingAnchor constraintEqualToAnchor:lockPill.trailingAnchor constant:-12.0],
        [lockLbl.centerYAnchor constraintEqualToAnchor:lockPill.centerYAnchor],

        [btn.topAnchor constraintEqualToAnchor:statsCard.bottomAnchor constant:16.0],
        [btn.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:22.0],
        [btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-22.0],
        [btn.heightAnchor constraintEqualToConstant:46.0],
        [btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-22.0],
    ]];

    win.rootViewController = vc;
    win.alpha = 0.0;
    shadowBox.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [win makeKeyAndVisible];
    self.window = win;

    [UIView animateWithDuration:0.35
                          delay:0.0
         usingSpringWithDamping:0.86
          initialSpringVelocity:0.4
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        win.alpha = 1.0;
        shadowBox.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)updateDone:(NSInteger)done total:(NSInteger)total compiled:(NSInteger)compiled elapsed:(double)secs currentName:(NSString *)name {
    float frac = (total > 0) ? ((float)done / (float)total) : 0.0f;
    if (frac < 0.0f) frac = 0.0f;
    if (frac > 1.0f) frac = 1.0f;

    CGFloat trackW = self.progressTrack.bounds.size.width;
    if (trackW <= 0.0) trackW = 288.0;
    self.progressWidthConstraint.constant = trackW * frac;
    [UIView animateWithDuration:0.15 animations:^{
        [self.progressTrack layoutIfNeeded];
    }];

    self.percentLabel.text = [NSString stringWithFormat:@"%d%%", (int)(frac * 100.0f + 0.5f)];
    if (total > 0) {
        self.countLabel.text = [NSString stringWithFormat:@"进度 %ld / %ld (有效 %ld)", (long)done, (long)total, (long)compiled];
        if (done > 5 && secs > 0.3) {
            double rem = (secs / (double)done) * (double)(total - done);
            if (rem < 1.0) rem = 1.0;
            self.etaLabel.text = [NSString stringWithFormat:@"已用 %.1fs · 预计剩余 %.0fs", secs, rem];
        } else {
            self.etaLabel.text = [NSString stringWithFormat:@"已用 %.1fs · 正在计算...", secs];
        }
    }
    if (name.length > 0) {
        self.detailLabel.text = name;
    }
}

- (void)showCompletedCount:(NSInteger)compiled total:(NSInteger)total elapsed:(double)secs {
    self.finished = YES;

    [self.badgeIconView.layer removeAnimationForKey:@"fuxiPulse"];
    self.badgeGradient.colors = @[
        (id)[UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.16 green:0.75 blue:0.45 alpha:1.0].CGColor
    ];
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:28.0 weight:UIImageSymbolWeightBold];
    self.badgeIconView.image = [UIImage systemImageNamed:@"checkmark" withConfiguration:symCfg];
    self.badgeIconView.transform = CGAffineTransformMakeScale(0.5, 0.5);
    [UIView animateWithDuration:0.4
                          delay:0.0
         usingSpringWithDamping:0.65
          initialSpringVelocity:0.6
                        options:0
                     animations:^{
        self.badgeIconView.transform = CGAffineTransformIdentity;
    } completion:nil];

    self.progressGradient.colors = @[
        (id)[UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.39 green:0.90 blue:0.51 alpha:1.0].CGColor
    ];
    CGFloat trackW = self.progressTrack.bounds.size.width;
    if (trackW <= 0.0) trackW = 288.0;
    self.progressWidthConstraint.constant = trackW;
    [UIView animateWithDuration:0.25 animations:^{
        [self.progressTrack layoutIfNeeded];
    }];

    self.titleLabel.text = @"着色器编译完成";
    self.subtitleLabel.text = [NSString stringWithFormat:@"系统核心着色器已全部校验并编译完成，下次开机将自动跳过"];
    self.percentLabel.text = @"100%";
    self.countLabel.text = [NSString stringWithFormat:@"有效编译 %ld / %ld", (long)compiled, (long)total];
    self.etaLabel.text = [NSString stringWithFormat:@"总耗时 %.1f 秒", secs];
    self.statusDot.backgroundColor = [UIColor systemGreenColor];
    self.detailLabel.text = @"完整性校验通过 · 缓存已持久化保存";
    self.lockPill.hidden = YES;
    self.doneButton.hidden = NO;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self onDoneTapped];
    });
}

- (void)onDoneTapped {
    if (!self.finished || !self.window) return;
    UIWindow *win = self.window;
    self.window = nil;
    [UIView animateWithDuration:0.28 animations:^{
        win.alpha = 0.0;
        self.shadowContainer.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(__unused BOOL finished) {
        win.hidden = YES;
    }];
}

@end

static FuxiShaderProgressOverlay *gShaderOverlay = nil;

static NSString *fuxiCurrentDriverSignature(void) {
    const char *paths[] = {
        "/private/var/ngpu/addons/NativeAdrenoMetal.bundle/NativeAdrenoMetal",
        "/System/Library/Extensions/NativeAdrenoMetal.bundle/NativeAdrenoMetal",
        NULL
    };
    for (int i = 0; paths[i]; ++i) {
        struct stat st;
        if (stat(paths[i], &st) == 0 && st.st_size > 0) {
            return [NSString stringWithFormat:@"%@|%lld|%ld",
                    kFuxiShaderCacheVersion, (long long)st.st_size, (long)st.st_mtime];
        }
    }
    return kFuxiShaderCacheVersion;
}

static NSInteger fuxiCountCachedAirFiles(void) {
    NSArray<NSString *> *dirs = @[
        @"/private/var/mobile/Library/Caches/com.apple.springboard/air-v3",
        @"/private/var/mobile/Library/Caches/com.apple.springboard/com.apple.metal/air-v3",
        @"/private/var/mobile/Library/Caches/com.apple.metal/air-v3",
        @"/private/var/mobile/Library/Caches/air-v3",
    ];
    NSInteger total = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *root in dirs) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:root isDirectory:&isDir] || !isDir) continue;
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
        NSString *rel = nil;
        while ((rel = [en nextObject]) != nil) {
            if ([rel hasSuffix:@".nmir3"] || [rel hasSuffix:@".data"]) {
                total++;
            }
        }
    }
    return total;
}

static BOOL fuxiIsShaderCacheComplete(void) {
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:kFuxiShaderStatePath];
    if (![state isKindOfClass:[NSDictionary class]]) return NO;
    if (![state[@"completed"] boolValue]) return NO;
    NSString *savedSig = state[@"driverSig"];
    NSString *curSig = fuxiCurrentDriverSignature();
    if (![savedSig isKindOfClass:[NSString class]] || ![savedSig isEqualToString:curSig]) return NO;
    NSInteger compiled = [state[@"compiledCount"] integerValue];
    if (compiled < 80) return NO;
    if (fuxiCountCachedAirFiles() < 60) return NO;
    return YES;
}

static void fuxiSaveShaderCacheState(NSInteger compiled, NSInteger total, NSInteger diskFiles) {
    NSString *dir = [kFuxiShaderStatePath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSDictionary *state = @{
        @"completed": @YES,
        @"driverSig": fuxiCurrentDriverSignature(),
        @"compiledCount": @(compiled),
        @"totalCount": @(total),
        @"diskAirFiles": @(diskFiles),
        @"timestamp": @((long long)[[NSDate date] timeIntervalSince1970]),
    };
    [state writeToFile:kFuxiShaderStatePath atomically:YES];
}

static void fuxiStartBootShaderIntegrityCheck(void) {
    if (fuxiIsShaderCacheComplete()) {
        os_log(OS_LOG_DEFAULT, "[FuxiShaderCheck] Shader cache complete (%{public}@), skipping boot compilation.",
               fuxiCurrentDriverSignature());
        return;
    }

    os_log(OS_LOG_DEFAULT, "[FuxiShaderCheck] Shader cache incomplete, launching blocking progress HUD & full compilation...");
    gShaderOverlay = [[FuxiShaderProgressOverlay alloc] init];
    [gShaderOverlay showBlockingHUD];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            mach_timebase_info_data_t tb = {0, 0};
            mach_timebase_info(&tb);
            uint64_t t0 = mach_absolute_time();

            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            if (!dev) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [gShaderOverlay showCompletedCount:0 total:0 elapsed:0.0];
                });
                return;
            }

            /* Helper vertex shader for compiling standalone Fragment shaders into AIR cache */
            NSString *helperSrc =
                @"#include <metal_stdlib>\n"
                @"using namespace metal;\n"
                @"struct VOut { float4 pos [[position]]; float2 uv; float4 color; };\n"
                @"vertex VOut fuxi_helper_vs(uint vid [[vertex_id]]) {\n"
                @"  VOut o; o.pos = float4(0.0, 0.0, 0.0, 1.0); o.uv = float2(0.0); o.color = float4(1.0); return o;\n"
                @"}\n"
                @"kernel void fuxi_warmup_copy(device float4 *dst [[buffer(0)]], const device float4 *src [[buffer(1)]], uint id [[thread_position_in_grid]]) { dst[id] = src[id]; }\n"
                @"kernel void fuxi_warmup_yuv(texture2d<float, access::sample> yTex [[texture(0)]], texture2d<float, access::sample> uvTex [[texture(1)]], texture2d<float, access::write> outTex [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {\n"
                @"  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);\n"
                @"  float2 uv = (float2(gid) + 0.5f) / float2(outTex.get_width(), outTex.get_height());\n"
                @"  float y = yTex.sample(s, uv).r;\n"
                @"  float2 cbcr = uvTex.sample(s, uv).rg - float2(0.5f);\n"
                @"  outTex.write(float4(y + 1.402f * cbcr.y, y - 0.344136f * cbcr.x - 0.714136f * cbcr.y, y + 1.772f * cbcr.x, 1.0f), gid);\n"
                @"}\n";
            NSError *srcErr = nil;
            id<MTLLibrary> helperLib = [dev newLibraryWithSource:helperSrc options:nil error:&srcErr];
            id<MTLFunction> helperVS = helperLib ? [helperLib newFunctionWithName:@"fuxi_helper_vs"] : nil;

            /* Full scan of core iOS 27 graphics/compositor/video/image metallibs */
            NSArray<NSDictionary *> *libSpecs = @[
                @{@"tag": @"QuartzCore",    @"path": @"/System/Library/Frameworks/QuartzCore.framework/default.metallib", @"limit": @140},
                @{@"tag": @"RenderBox",     @"path": @"/System/Library/PrivateFrameworks/RenderBox.framework/default.metallib", @"limit": @100},
                @{@"tag": @"VideoToolbox",  @"path": @"/System/Library/Frameworks/VideoToolbox.framework/default.metallib", @"limit": @80},
                @{@"tag": @"CoreImage",     @"path": @"/System/Library/Frameworks/CoreImage.framework/default.metallib", @"limit": @60},
                @{@"tag": @"CoreImageFilt", @"path": @"/System/Library/Frameworks/CoreImage.framework/ci_filters.metallib", @"limit": @60},
                @{@"tag": @"MPSImage",      @"path": @"/System/Library/Frameworks/MetalPerformanceShaders.framework/Frameworks/MPSImage.framework/default.metallib", @"limit": @60},
            ];

            NSMutableArray<NSDictionary *> *tasks = [NSMutableArray array];
            for (NSDictionary *spec in libSpecs) {
                NSString *path = spec[@"path"];
                NSString *tag = spec[@"tag"];
                NSInteger limit = [spec[@"limit"] integerValue];
                NSURL *url = [NSURL fileURLWithPath:path];
                NSError *libErr = nil;
                id<MTLLibrary> lib = [dev newLibraryWithURL:url error:&libErr];
                if (!lib) continue;

                dispatch_async(dispatch_get_main_queue(), ^{
                    [gShaderOverlay updateDone:0 total:0 compiled:0 elapsed:0.0
                                   currentName:[NSString stringWithFormat:@"正在扫描 %@ 着色器库...", tag]];
                });

                NSInteger added = 0;
                for (NSString *fnName in lib.functionNames) {
                    if (added >= limit) break;
                    id<MTLFunction> fn = [lib newFunctionWithName:fnName];
                    if (!fn) continue;
                    if (fn.functionType == MTLFunctionTypeKernel ||
                        (fn.functionType == MTLFunctionTypeFragment && helperVS != nil)) {
                        [tasks addObject:@{@"tag": tag, @"name": fnName, @"fn": fn}];
                        added++;
                    }
                }
            }

            if (helperLib) {
                for (NSString *fnName in @[@"fuxi_warmup_copy", @"fuxi_warmup_yuv"]) {
                    id<MTLFunction> fn = [helperLib newFunctionWithName:fnName];
                    if (fn) [tasks addObject:@{@"tag": @"SystemWarmup", @"name": fnName, @"fn": fn}];
                }
            }

            NSInteger total = (NSInteger)tasks.count;
            NSInteger compiled = 0;

            for (NSInteger i = 0; i < total; ++i) {
                @autoreleasepool {
                    NSDictionary *item = tasks[i];
                    NSString *displayName = [NSString stringWithFormat:@"%@ · %@", item[@"tag"], item[@"name"]];
                    id<MTLFunction> fn = item[@"fn"];

                    uint64_t tNow = mach_absolute_time();
                    double curElapsed = ((double)(tNow - t0) * (double)tb.numer / (double)tb.denom) / 1e9;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [gShaderOverlay updateDone:i total:total compiled:compiled elapsed:curElapsed currentName:displayName];
                    });

                    NSError *psoErr = nil;
                    if (fn.functionType == MTLFunctionTypeKernel) {
                        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&psoErr];
                        if (pso) compiled++;
                    } else if (fn.functionType == MTLFunctionTypeFragment && helperVS) {
                        MTLRenderPipelineDescriptor *rpd = [[MTLRenderPipelineDescriptor alloc] init];
                        rpd.vertexFunction = helperVS;
                        rpd.fragmentFunction = fn;
                        rpd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                        id<MTLRenderPipelineState> rpso = [dev newRenderPipelineStateWithDescriptor:rpd error:&psoErr];
                        if (rpso) compiled++;
                    }
                }
            }

            uint64_t t1 = mach_absolute_time();
            double elapsed = ((double)(t1 - t0) * (double)tb.numer / (double)tb.denom) / 1e9;
            NSInteger diskFiles = fuxiCountCachedAirFiles();
            fuxiSaveShaderCacheState(compiled, total, diskFiles);
            os_log(OS_LOG_DEFAULT, "[FuxiShaderCheck] Boot shader compilation finished: %ld/%ld compiled (%ld cached files) in %.2fs",
                   (long)compiled, (long)total, (long)diskFiles, elapsed);

            dispatch_async(dispatch_get_main_queue(), ^{
                [gShaderOverlay showCompletedCount:compiled total:total elapsed:elapsed];
            });
        }
    });
}

__attribute__((constructor))
static void fuxi_display_wake_init(void) {
    const char *prog = getprogname();
    if (prog && strcmp(prog, "SpringBoard") == 0) {
        /* Restore saved Tap to Wake & Raise to Wake preferences to kernel on boot (default ON) */
        fuxiWriteKernelWake("kern.fuxi_ttw", fuxiLoadPref(@"TapToWake", YES) ? 1 : 0);
        fuxiWriteKernelWake("kern.fuxi_rtw", fuxiLoadPref(@"RaiseToWake", YES) ? 1 : 0);

        /* Run boot-time shader integrity check once SpringBoard UI scene is up */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            fuxiStartBootShaderIntegrityCheck();
        });
    }
    installHooks();
    [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(__unused NSNotification *note) {
        installHooks();
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        installHooks();
    });
}
