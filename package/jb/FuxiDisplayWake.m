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

static int fuxiReadKernelInt(const char *name, int fallback) {
    int val = fallback;
    size_t len = sizeof(val);
    if (sysctlbyname(name, &val, &len, NULL, 0) == 0) {
        return val;
    }
    return fallback;
}

static void fuxiWriteKernelInt(const char *name, int val) {
    int v = val;
    (void)sysctlbyname(name, NULL, NULL, &v, sizeof(v));
}

static void fuxiSaveIntPref(NSString *key, int val) {
    CFNumberRef num = CFNumberCreate(NULL, kCFNumberIntType, &val);
    if (num) {
        CFPreferencesSetAppValue((__bridge CFStringRef)key, num, (__bridge CFStringRef)kFuxiWakeDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kFuxiWakeDomain);
        CFRelease(num);
    }
}

static int fuxiLoadIntPref(NSString *key, int defVal) {
    Boolean exists = false;
    CFIndex v = CFPreferencesGetAppIntegerValue((__bridge CFStringRef)key,
                                                (__bridge CFStringRef)kFuxiWakeDomain,
                                                &exists);
    return exists ? (int)v : defVal;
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

/* ---- 3b. Performance Settings UI (Settings -> General -> 性能设置) ---- */
/* Kernel mode mapping: 1 = PowerSave (slider 0, Blue), 0 = Balanced (slider 1, Green), 2 = Performance (slider 2, Red) */
static NSInteger fuxiKernelModeToSliderIndex(int kmode) {
    if (kmode == 1) return 0;
    if (kmode == 2) return 2;
    return 1;
}

static int fuxiSliderIndexToKernelMode(NSInteger idx) {
    if (idx <= 0) return 1;
    if (idx >= 2) return 2;
    return 0;
}

static NSString *fuxiPerfModeDisplayName(int kmode) {
    BOOL zh = fuxiIsZhLocale();
    if (kmode == 1) return zh ? @"省电" : @"Power Save";
    if (kmode == 2) return zh ? @"性能" : @"Performance";
    return zh ? @"均衡" : @"Balanced";
}

static UIColor *fuxiPerfAccentColor(NSInteger sliderIndex) {
    if (sliderIndex <= 0) return [UIColor colorWithRed:0.184 green:0.486 blue:0.965 alpha:1.0]; // #2F7CF6 Blue
    if (sliderIndex >= 2) return [UIColor colorWithRed:0.941 green:0.267 blue:0.220 alpha:1.0]; // #F04438 Red
    return [UIColor colorWithRed:0.133 green:0.773 blue:0.369 alpha:1.0];                       // #22C55E Green
}

static UIImage *fuxiRenderFlameImage(NSInteger sliderIndex, CGSize size) {
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = [UIScreen mainScreen].scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGFloat sx = size.width / 100.0;
        CGFloat sy = size.height / 100.0;
        CGContextScaleCTM(c, sx, sy);

        // Outer flame silhouette matching reference flame artwork (left lick, curved top tip, right lick, round base)
        UIBezierPath *outer = [UIBezierPath bezierPath];
        [outer moveToPoint:CGPointMake(50.0, 95.0)];
        [outer addCurveToPoint:CGPointMake(14.0, 58.0)
                 controlPoint1:CGPointMake(27.0, 95.0)
                 controlPoint2:CGPointMake(14.0, 78.5)];
        [outer addCurveToPoint:CGPointMake(23.5, 34.5)
                 controlPoint1:CGPointMake(14.0, 47.0)
                 controlPoint2:CGPointMake(18.0, 39.0)];
        [outer addCurveToPoint:CGPointMake(29.8, 43.5)
                 controlPoint1:CGPointMake(26.5, 33.0)
                 controlPoint2:CGPointMake(27.5, 40.5)];
        [outer addCurveToPoint:CGPointMake(55.5, 6.0)
                 controlPoint1:CGPointMake(28.5, 25.0)
                 controlPoint2:CGPointMake(40.0, 10.5)];
        [outer addCurveToPoint:CGPointMake(65.5, 39.5)
                 controlPoint1:CGPointMake(58.5, 16.0)
                 controlPoint2:CGPointMake(58.0, 27.5)];
        [outer addCurveToPoint:CGPointMake(71.2, 31.5)
                 controlPoint1:CGPointMake(68.2, 40.5)
                 controlPoint2:CGPointMake(69.5, 34.5)];
        [outer addCurveToPoint:CGPointMake(84.5, 58.0)
                 controlPoint1:CGPointMake(78.5, 37.5)
                 controlPoint2:CGPointMake(84.5, 47.0)];
        [outer addCurveToPoint:CGPointMake(50.0, 95.0)
                 controlPoint1:CGPointMake(84.5, 78.5)
                 controlPoint2:CGPointMake(71.5, 95.0)];
        [outer closePath];

        // Inner glowing flame core
        UIBezierPath *inner = [UIBezierPath bezierPath];
        [inner moveToPoint:CGPointMake(50.0, 90.0)];
        [inner addCurveToPoint:CGPointMake(29.5, 67.5)
                 controlPoint1:CGPointMake(37.5, 90.0)
                 controlPoint2:CGPointMake(29.5, 80.5)];
        [inner addCurveToPoint:CGPointMake(36.0, 52.0)
                 controlPoint1:CGPointMake(29.5, 60.5)
                 controlPoint2:CGPointMake(32.5, 55.0)];
        [inner addCurveToPoint:CGPointMake(39.8, 57.5)
                 controlPoint1:CGPointMake(37.8, 53.5)
                 controlPoint2:CGPointMake(38.5, 56.5)];
        [inner addCurveToPoint:CGPointMake(46.2, 40.2)
                 controlPoint1:CGPointMake(43.2, 53.0)
                 controlPoint2:CGPointMake(46.0, 46.5)];
        [inner addCurveToPoint:CGPointMake(61.5, 60.8)
                 controlPoint1:CGPointMake(54.5, 43.0)
                 controlPoint2:CGPointMake(59.8, 51.5)];
        [inner addCurveToPoint:CGPointMake(64.8, 57.2)
                 controlPoint1:CGPointMake(62.8, 60.2)
                 controlPoint2:CGPointMake(63.8, 58.5)];
        [inner addCurveToPoint:CGPointMake(68.8, 68.5)
                 controlPoint1:CGPointMake(67.2, 60.5)
                 controlPoint2:CGPointMake(68.8, 64.5)];
        [inner addCurveToPoint:CGPointMake(50.0, 90.0)
                 controlPoint1:CGPointMake(68.8, 80.5)
                 controlPoint2:CGPointMake(61.0, 90.0)];
        [inner closePath];

        NSArray *outerColors = nil;
        NSArray *innerColors = nil;
        if (sliderIndex <= 0) {
            // Blue (省电)
            outerColors = @[
                (id)[UIColor colorWithRed:0.220 green:0.741 blue:0.973 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.145 green:0.388 blue:0.922 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.114 green:0.306 blue:0.847 alpha:1.0].CGColor
            ];
            innerColors = @[
                (id)[UIColor colorWithRed:0.878 green:0.949 blue:0.996 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.576 green:0.773 blue:0.992 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.376 green:0.647 blue:0.980 alpha:1.0].CGColor
            ];
        } else if (sliderIndex >= 2) {
            // Red / Orange-Red (性能, matching reference flame)
            outerColors = @[
                (id)[UIColor colorWithRed:1.000 green:0.624 blue:0.180 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:1.000 green:0.329 blue:0.086 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.902 green:0.133 blue:0.000 alpha:1.0].CGColor
            ];
            innerColors = @[
                (id)[UIColor colorWithRed:1.000 green:0.965 blue:0.800 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:1.000 green:0.816 blue:0.608 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:1.000 green:0.494 blue:0.322 alpha:1.0].CGColor
            ];
        } else {
            // Green (均衡)
            outerColors = @[
                (id)[UIColor colorWithRed:0.290 green:0.871 blue:0.502 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.133 green:0.773 blue:0.369 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.082 green:0.502 blue:0.239 alpha:1.0].CGColor
            ];
            innerColors = @[
                (id)[UIColor colorWithRed:0.863 green:0.988 blue:0.906 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.525 green:0.937 blue:0.675 alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.290 green:0.871 blue:0.502 alpha:1.0].CGColor
            ];
        }

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat locs[3] = {0.0, 0.55, 1.0};

        CGContextSaveGState(c);
        [outer addClip];
        CGGradientRef gOuter = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)outerColors, locs);
        CGContextDrawLinearGradient(c, gOuter, CGPointMake(46.0, 6.0), CGPointMake(54.0, 95.0), 0);
        CGGradientRelease(gOuter);
        CGContextRestoreGState(c);

        CGContextSaveGState(c);
        [inner addClip];
        CGGradientRef gInner = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)innerColors, locs);
        CGContextDrawLinearGradient(c, gInner, CGPointMake(48.0, 40.0), CGPointMake(50.0, 90.0), 0);
        CGGradientRelease(gInner);
        CGContextRestoreGState(c);

        CGColorSpaceRelease(cs);
    }];
}

/* Thick pill 3-step slider matching reference UI (rounded capsule track, colored left fill, white thumb with inner dot) */
@interface FuxiPillSlider : UIControl
@property (nonatomic, assign) NSInteger selectedIndex; // 0=省电, 1=均衡, 2=性能
@property (nonatomic, strong) UIColor *fillColor;
@property (nonatomic, assign) CGFloat dragProgress;    // 0.0..1.0 during active drag
@property (nonatomic, assign) BOOL dragging;
@property (nonatomic, strong) UIView *trackView;
@property (nonatomic, strong) UIView *fillView;
@property (nonatomic, strong) UIView *thumbView;
@property (nonatomic, strong) UIView *thumbDot;
@property (nonatomic, strong) UISelectionFeedbackGenerator *haptics;
- (void)setSelectedIndex:(NSInteger)index animated:(BOOL)animated;
@end

@implementation FuxiPillSlider

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _selectedIndex = 1;
        _dragProgress = 0.5;
        _fillColor = fuxiPerfAccentColor(1);
        _haptics = [[UISelectionFeedbackGenerator alloc] init];

        _trackView = [[UIView alloc] init];
        _trackView.userInteractionEnabled = NO;
        _trackView.backgroundColor = [UIColor tertiarySystemFillColor];
        _trackView.clipsToBounds = YES;
        [self addSubview:_trackView];

        _fillView = [[UIView alloc] init];
        _fillView.userInteractionEnabled = NO;
        _fillView.backgroundColor = _fillColor;
        [_trackView addSubview:_fillView];

        _thumbView = [[UIView alloc] init];
        _thumbView.userInteractionEnabled = NO;
        _thumbView.backgroundColor = [UIColor whiteColor];
        _thumbView.layer.shadowColor = [UIColor blackColor].CGColor;
        _thumbView.layer.shadowOpacity = 0.12f;
        _thumbView.layer.shadowRadius = 2.5f;
        _thumbView.layer.shadowOffset = CGSizeMake(0, 1.0);
        [_trackView addSubview:_thumbView];

        _thumbDot = [[UIView alloc] init];
        _thumbDot.userInteractionEnabled = NO;
        _thumbDot.backgroundColor = [UIColor colorWithRed:0.86 green:0.87 blue:0.90 alpha:1.0];
        [_thumbView addSubview:_thumbDot];
    }
    return self;
}

- (void)setFillColor:(UIColor *)fillColor {
    _fillColor = fillColor;
    _fillView.backgroundColor = fillColor;
}

- (void)setSelectedIndex:(NSInteger)index {
    [self setSelectedIndex:index animated:NO];
}

- (void)setSelectedIndex:(NSInteger)index animated:(BOOL)animated {
    if (index < 0) index = 0;
    if (index > 2) index = 2;
    _selectedIndex = index;
    _dragProgress = (CGFloat)index / 2.0;
    UIColor *targetColor = fuxiPerfAccentColor(index);
    void (^apply)(void) = ^{
        self.fillColor = targetColor;
        [self layoutThumbAndFill];
    };
    if (animated) {
        [UIView animateWithDuration:0.24
                              delay:0
             usingSpringWithDamping:0.82
              initialSpringVelocity:0.4
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:apply
                         completion:nil];
    } else {
        apply();
    }
}

- (void)layoutThumbAndFill {
    CGFloat w = self.bounds.size.width;
    CGFloat h = 42.0;
    if (w <= h) return;
    CGFloat ty = (self.bounds.size.height - h) * 0.5;
    _trackView.frame = CGRectMake(0, ty, w, h);
    _trackView.layer.cornerRadius = h * 0.5;

    CGFloat pad = 5.0;
    CGFloat thumbD = h - pad * 2.0; // 32 pt
    CGFloat minX = pad;
    CGFloat maxX = w - pad - thumbD;
    CGFloat p = _dragging ? _dragProgress : ((CGFloat)_selectedIndex / 2.0);
    if (p < 0.0) p = 0.0;
    if (p > 1.0) p = 1.0;

    CGFloat thumbX = minX + (maxX - minX) * p;
    CGFloat fillW = thumbX + thumbD + pad;
    if (fillW < h) fillW = h;
    if (fillW > w) fillW = w;

    _fillView.frame = CGRectMake(0, 0, fillW, h);
    _fillView.layer.cornerRadius = h * 0.5;

    _thumbView.frame = CGRectMake(thumbX, pad, thumbD, thumbD);
    _thumbView.layer.cornerRadius = thumbD * 0.5;

    CGFloat dotD = 10.0;
    _thumbDot.frame = CGRectMake((thumbD - dotD) * 0.5, (thumbD - dotD) * 0.5, dotD, dotD);
    _thumbDot.layer.cornerRadius = dotD * 0.5;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutThumbAndFill];
}

- (CGFloat)progressForTouchX:(CGFloat)x {
    CGFloat w = self.bounds.size.width;
    CGFloat h = 42.0;
    CGFloat minC = h * 0.5;
    CGFloat maxC = w - h * 0.5;
    if (maxC <= minC) return 0.5;
    CGFloat p = (x - minC) / (maxC - minC);
    if (p < 0.0) p = 0.0;
    if (p > 1.0) p = 1.0;
    return p;
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    [_haptics prepare];
    _dragging = YES;
    CGPoint pt = [touch locationInView:self];
    _dragProgress = [self progressForTouchX:pt.x];
    NSInteger previewIdx = (NSInteger)llround(_dragProgress * 2.0);
    self.fillColor = fuxiPerfAccentColor(previewIdx);
    [self layoutThumbAndFill];
    return YES;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    CGPoint pt = [touch locationInView:self];
    _dragProgress = [self progressForTouchX:pt.x];
    NSInteger previewIdx = (NSInteger)llround(_dragProgress * 2.0);
    if (previewIdx != _selectedIndex) {
        _selectedIndex = previewIdx;
        [_haptics selectionChanged];
        [UIView animateWithDuration:0.15 animations:^{
            self.fillColor = fuxiPerfAccentColor(previewIdx);
        }];
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
    [self layoutThumbAndFill];
    return YES;
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    _dragging = NO;
    if (touch) {
        CGPoint pt = [touch locationInView:self];
        _dragProgress = [self progressForTouchX:pt.x];
    }
    NSInteger finalIdx = (NSInteger)llround(_dragProgress * 2.0);
    BOOL changed = (finalIdx != _selectedIndex);
    [self setSelectedIndex:finalIdx animated:YES];
    if (changed) {
        [_haptics selectionChanged];
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    (void)event;
    _dragging = NO;
    [self setSelectedIndex:_selectedIndex animated:YES];
}

@end

@interface FuxiPerfSettingsViewController : UIViewController
@property (nonatomic, weak) id parentController;
@property (nonatomic, weak) id rootController;
@property (nonatomic, strong) id specifier;
@property (nonatomic, strong) UIImageView *flameImageView;
@property (nonatomic, strong) UILabel *modeTitleLabel;
@property (nonatomic, strong) UILabel *modeDescLabel;
@property (nonatomic, strong) FuxiPillSlider *pillSlider;
@property (nonatomic, strong) NSArray<UIButton *> *modeButtons;
@property (nonatomic, strong) UISwitch *extremeThermalSwitch;
@property (nonatomic, strong) UISwitch *extremePerfSwitch;
@end

@implementation FuxiPerfSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    BOOL zh = fuxiIsZhLocale();
    self.title = zh ? @"性能设置" : @"Performance Settings";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];

    UIView *content = [[UIView alloc] init];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [content.topAnchor constraintEqualToAnchor:scroll.topAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.widthAnchor],
    ]];

    /* 1. Top Flame Hero */
    _flameImageView = [[UIImageView alloc] init];
    _flameImageView.translatesAutoresizingMaskIntoConstraints = NO;
    _flameImageView.contentMode = UIViewContentModeScaleAspectFit;
    [content addSubview:_flameImageView];

    _modeTitleLabel = [[UILabel alloc] init];
    _modeTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _modeTitleLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    _modeTitleLabel.textAlignment = NSTextAlignmentCenter;
    _modeTitleLabel.textColor = [UIColor labelColor];
    [content addSubview:_modeTitleLabel];

    _modeDescLabel = [[UILabel alloc] init];
    _modeDescLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _modeDescLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    _modeDescLabel.textAlignment = NSTextAlignmentCenter;
    _modeDescLabel.textColor = [UIColor secondaryLabelColor];
    _modeDescLabel.numberOfLines = 0;
    [content addSubview:_modeDescLabel];

    /* 2. Pill Slider Card */
    UIView *sliderCard = [[UIView alloc] init];
    sliderCard.translatesAutoresizingMaskIntoConstraints = NO;
    sliderCard.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    sliderCard.layer.cornerRadius = 18.0;
    [content addSubview:sliderCard];

    _pillSlider = [[FuxiPillSlider alloc] init];
    _pillSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [_pillSlider addTarget:self action:@selector(onSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [sliderCard addSubview:_pillSlider];

    NSArray<NSString *> *titles = zh ? @[@"省电", @"均衡", @"性能"] : @[@"Power Save", @"Balanced", @"Performance"];
    UIStackView *labelsRow = [[UIStackView alloc] init];
    labelsRow.translatesAutoresizingMaskIntoConstraints = NO;
    labelsRow.axis = UILayoutConstraintAxisHorizontal;
    labelsRow.distribution = UIStackViewDistributionFillEqually;
    [sliderCard addSubview:labelsRow];

    NSMutableArray<UIButton *> *btns = [NSMutableArray arrayWithCapacity:3];
    for (NSInteger i = 0; i < 3; ++i) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = i;
        [b setTitle:titles[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        b.contentHorizontalAlignment = (i == 0) ? UIControlContentHorizontalAlignmentLeft
                                     : (i == 2) ? UIControlContentHorizontalAlignmentRight
                                                : UIControlContentHorizontalAlignmentCenter;
        [b addTarget:self action:@selector(onModeLabelTapped:) forControlEvents:UIControlEventTouchUpInside];
        [labelsRow addArrangedSubview:b];
        [btns addObject:b];
    }
    _modeButtons = [btns copy];

    /* 3. Two Extreme Switches Card */
    UIView *switchCard = [[UIView alloc] init];
    switchCard.translatesAutoresizingMaskIntoConstraints = NO;
    switchCard.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    switchCard.layer.cornerRadius = 18.0;
    [content addSubview:switchCard];

    UIView *row1 = [self makeSwitchRowWithTitle:(zh ? @"极限温控" : @"Extreme Thermal")
                                       subtitle:(zh ? @"完全去除软件温控限制" : @"Disable all software thermal throttling")
                                      switchOut:&_extremeThermalSwitch
                                         action:@selector(onExtremeThermalChanged:)];
    UIView *sep = [[UIView alloc] init];
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    sep.backgroundColor = [UIColor separatorColor];
    UIView *row2 = [self makeSwitchRowWithTitle:(zh ? @"极限性能" : @"Extreme Performance")
                                       subtitle:(zh ? @"CPU / GPU / L3 / 内存直接拉满" : @"Lock CPU, GPU, L3 & RAM to max OPP")
                                      switchOut:&_extremePerfSwitch
                                         action:@selector(onExtremePerfChanged:)];

    [switchCard addSubview:row1];
    [switchCard addSubview:sep];
    [switchCard addSubview:row2];

    [NSLayoutConstraint activateConstraints:@[
        [_flameImageView.topAnchor constraintEqualToAnchor:content.topAnchor constant:24.0],
        [_flameImageView.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [_flameImageView.widthAnchor constraintEqualToConstant:148.0],
        [_flameImageView.heightAnchor constraintEqualToConstant:148.0],

        [_modeTitleLabel.topAnchor constraintEqualToAnchor:_flameImageView.bottomAnchor constant:12.0],
        [_modeTitleLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24.0],
        [_modeTitleLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24.0],

        [_modeDescLabel.topAnchor constraintEqualToAnchor:_modeTitleLabel.bottomAnchor constant:4.0],
        [_modeDescLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24.0],
        [_modeDescLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24.0],

        [sliderCard.topAnchor constraintEqualToAnchor:_modeDescLabel.bottomAnchor constant:22.0],
        [sliderCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [sliderCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],

        [_pillSlider.topAnchor constraintEqualToAnchor:sliderCard.topAnchor constant:18.0],
        [_pillSlider.leadingAnchor constraintEqualToAnchor:sliderCard.leadingAnchor constant:16.0],
        [_pillSlider.trailingAnchor constraintEqualToAnchor:sliderCard.trailingAnchor constant:-16.0],
        [_pillSlider.heightAnchor constraintEqualToConstant:46.0],

        [labelsRow.topAnchor constraintEqualToAnchor:_pillSlider.bottomAnchor constant:10.0],
        [labelsRow.leadingAnchor constraintEqualToAnchor:sliderCard.leadingAnchor constant:22.0],
        [labelsRow.trailingAnchor constraintEqualToAnchor:sliderCard.trailingAnchor constant:-22.0],
        [labelsRow.bottomAnchor constraintEqualToAnchor:sliderCard.bottomAnchor constant:-16.0],

        [switchCard.topAnchor constraintEqualToAnchor:sliderCard.bottomAnchor constant:18.0],
        [switchCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [switchCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],
        [switchCard.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-32.0],

        [row1.topAnchor constraintEqualToAnchor:switchCard.topAnchor],
        [row1.leadingAnchor constraintEqualToAnchor:switchCard.leadingAnchor],
        [row1.trailingAnchor constraintEqualToAnchor:switchCard.trailingAnchor],

        [sep.topAnchor constraintEqualToAnchor:row1.bottomAnchor],
        [sep.leadingAnchor constraintEqualToAnchor:switchCard.leadingAnchor constant:16.0],
        [sep.trailingAnchor constraintEqualToAnchor:switchCard.trailingAnchor],
        [sep.heightAnchor constraintEqualToConstant:0.5],

        [row2.topAnchor constraintEqualToAnchor:sep.bottomAnchor],
        [row2.leadingAnchor constraintEqualToAnchor:switchCard.leadingAnchor],
        [row2.trailingAnchor constraintEqualToAnchor:switchCard.trailingAnchor],
        [row2.bottomAnchor constraintEqualToAnchor:switchCard.bottomAnchor],
    ]];

    [self syncFromKernelAnimated:NO];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self syncFromKernelAnimated:NO];
}

- (UIView *)makeSwitchRowWithTitle:(NSString *)title
                          subtitle:(NSString *)subtitle
                         switchOut:(UISwitch * __strong *)outSwitch
                            action:(SEL)action {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *tLab = [[UILabel alloc] init];
    tLab.translatesAutoresizingMaskIntoConstraints = NO;
    tLab.text = title;
    tLab.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    tLab.textColor = [UIColor labelColor];

    UILabel *sLab = [[UILabel alloc] init];
    sLab.translatesAutoresizingMaskIntoConstraints = NO;
    sLab.text = subtitle;
    sLab.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    sLab.textColor = [UIColor secondaryLabelColor];

    UISwitch *sw = [[UISwitch alloc] init];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    [sw addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    if (outSwitch) *outSwitch = sw;

    [row addSubview:tLab];
    [row addSubview:sLab];
    [row addSubview:sw];

    [NSLayoutConstraint activateConstraints:@[
        [tLab.topAnchor constraintEqualToAnchor:row.topAnchor constant:13.0],
        [tLab.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16.0],
        [tLab.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-12.0],

        [sLab.topAnchor constraintEqualToAnchor:tLab.bottomAnchor constant:2.0],
        [sLab.leadingAnchor constraintEqualToAnchor:tLab.leadingAnchor],
        [sLab.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-12.0],
        [sLab.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-13.0],

        [sw.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16.0],
    ]];
    return row;
}

- (void)syncFromKernelAnimated:(BOOL)animated {
    int kmode = fuxiReadKernelInt("kern.fuxi_power_mode", fuxiLoadIntPref(@"PowerMode", 0));
    NSInteger idx = fuxiKernelModeToSliderIndex(kmode);
    [_pillSlider setSelectedIndex:idx animated:animated];
    [self updateVisualsForIndex:idx animated:animated];

    BOOL extTherm = fuxiReadKernelWake("kern.fuxi_extreme_thermal", fuxiLoadPref(@"ExtremeThermal", NO) ? 1 : 0) != 0;
    BOOL extPerf = fuxiReadKernelWake("kern.fuxi_extreme_perf", fuxiLoadPref(@"ExtremePerf", NO) ? 1 : 0) != 0;
    [_extremeThermalSwitch setOn:extTherm animated:animated];
    [_extremePerfSwitch setOn:extPerf animated:animated];
}

- (void)updateVisualsForIndex:(NSInteger)idx animated:(BOOL)animated {
    BOOL zh = fuxiIsZhLocale();
    UIImage *img = fuxiRenderFlameImage(idx, CGSizeMake(148.0, 148.0));
    if (animated) {
        [UIView transitionWithView:_flameImageView
                          duration:0.25
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:^{ self.flameImageView.image = img; }
                        completion:nil];
    } else {
        _flameImageView.image = img;
    }

    UIColor *accent = fuxiPerfAccentColor(idx);
    if (idx <= 0) {
        _modeTitleLabel.text = zh ? @"省电模式" : @"Power Save Mode";
        _modeDescLabel.text = zh ? @"官方温控 -5°C · CPU / GPU 降一档调度" : @"Stock thermal -5°C · 1 tier lower CPU/GPU";
    } else if (idx >= 2) {
        _modeTitleLabel.text = zh ? @"性能模式" : @"Performance Mode";
        _modeDescLabel.text = zh ? @"官方温控 +5°C · CPU / GPU 升一档调度" : @"Stock thermal +5°C · 1 tier higher CPU/GPU";
    } else {
        _modeTitleLabel.text = zh ? @"均衡模式" : @"Balanced Mode";
        _modeDescLabel.text = zh ? @"小米 13 官方温控 · 均衡零增耗调度" : @"Official Xiaomi 13 thermal · Balanced scheduler";
    }

    for (NSInteger i = 0; i < (NSInteger)_modeButtons.count; ++i) {
        UIButton *b = _modeButtons[i];
        BOOL active = (i == idx);
        [b setTitleColor:(active ? accent : [UIColor secondaryLabelColor]) forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14 weight:(active ? UIFontWeightSemibold : UIFontWeightRegular)];
    }
}

- (void)applySliderIndex:(NSInteger)idx {
    int kmode = fuxiSliderIndexToKernelMode(idx);
    fuxiWriteKernelInt("kern.fuxi_power_mode", kmode);
    fuxiSaveIntPref(@"PowerMode", kmode);
    [self updateVisualsForIndex:idx animated:YES];
    os_log(OS_LOG_DEFAULT, "FuxiPerfSettings: mode=%d (slider=%ld)", kmode, (long)idx);
}

- (void)onSliderChanged:(FuxiPillSlider *)sender {
    [self applySliderIndex:sender.selectedIndex];
}

- (void)onModeLabelTapped:(UIButton *)sender {
    [_pillSlider setSelectedIndex:sender.tag animated:YES];
    [self applySliderIndex:sender.tag];
}

- (void)onExtremeThermalChanged:(UISwitch *)sender {
    BOOL on = sender.isOn;
    fuxiWriteKernelWake("kern.fuxi_extreme_thermal", on ? 1 : 0);
    fuxiSavePref(@"ExtremeThermal", on);
    os_log(OS_LOG_DEFAULT, "FuxiPerfSettings: extreme_thermal=%d", on ? 1 : 0);
}

- (void)onExtremePerfChanged:(UISwitch *)sender {
    BOOL on = sender.isOn;
    fuxiWriteKernelWake("kern.fuxi_extreme_perf", on ? 1 : 0);
    fuxiSavePref(@"ExtremePerf", on);
    os_log(OS_LOG_DEFAULT, "FuxiPerfSettings: extreme_perf=%d", on ? 1 : 0);
}

/* PSController protocol compatibility for native Preferences.framework pushing */
- (id)readPreferenceValue:(id)spec { (void)spec; return nil; }
- (void)setPreferenceValue:(id)val specifier:(id)spec { (void)val; (void)spec; }
- (void)showController:(id)vc {
    if ([vc isKindOfClass:[UIViewController class]] && self.navigationController) {
        [self.navigationController pushViewController:vc animated:YES];
    }
}
- (void)showController:(id)vc animate:(BOOL)animate {
    if ([vc isKindOfClass:[UIViewController class]] && self.navigationController) {
        [self.navigationController pushViewController:vc animated:animate];
    }
}
- (void)handleURL:(NSDictionary *)dict withCompletion:(void (^)(void))completion {
    (void)dict;
    if (completion) completion();
}

@end

static id fuxiGetPerfModeLabel(id self, SEL cmd, id spec) {
    (void)self; (void)cmd; (void)spec;
    int kmode = fuxiReadKernelInt("kern.fuxi_power_mode", fuxiLoadIntPref(@"PowerMode", 0));
    return fuxiPerfModeDisplayName(kmode);
}

static void fuxiOpenPerfSettings(id self, SEL cmd, id spec) {
    (void)cmd; (void)spec;
    if (![self isKindOfClass:[UIViewController class]]) return;
    UIViewController *vc = (UIViewController *)self;
    FuxiPerfSettingsViewController *perfVC = [[FuxiPerfSettingsViewController alloc] init];
    if (vc.navigationController) {
        [vc.navigationController pushViewController:perfVC animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:perfVC];
        [vc presentViewController:nav animated:YES completion:nil];
    }
}

static id fuxiMakePerfLinkSpecifier(id target) {
    Class psSpecCls = objc_getClass("PSSpecifier");
    if (!psSpecCls) return nil;
    SEL createSel = sel_registerName("preferenceSpecifierNamed:target:set:get:detail:cell:edit:");
    if (![psSpecCls respondsToSelector:createSel]) return nil;
    NSString *title = fuxiIsZhLocale() ? @"性能设置" : @"Performance Settings";
    // PSLinkCell == 2 with native detailControllerClass
    id spec = ((id (*)(id, SEL, id, id, SEL, SEL, Class, long long, Class))objc_msgSend)(
        psSpecCls, createSel, title, target, NULL, @selector(fuxiGetPerfModeLabel:),
        [FuxiPerfSettingsViewController class], 2, Nil);
    if (spec) {
        if ([spec respondsToSelector:sel_registerName("setIdentifier:")]) {
            ((void (*)(id, SEL, id))objc_msgSend)(spec, sel_registerName("setIdentifier:"), @"FUXI_PERF_SETTINGS");
        }
        if ([spec respondsToSelector:sel_registerName("setProperty:forKey:")]) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(spec, sel_registerName("setProperty:forKey:"), @YES, @"enabled");
        }
    }
    return spec;
}

/* ---- 3c. iOS 27 SwiftUI GeneralSettingsUI Entry Card Injection ---- */
/* On iOS 27, Settings -> General uses GeneralSettingsUI.GeneralSettings (SwiftUI UIHostingController
 * backed by UICollectionView) rather than legacy PSListController. Inject a native iOS 27 grouped
 * rounded card right below Section 0 (关于本机 / 软件更新) with a gray Settings-style icon. */
static const NSInteger kFuxiPerfEntryTag = 92442013;
static const NSInteger kFuxiGeneralCVTag = 92442014;
static const CGFloat kFuxiPerfEntryHeight = 56.0;
static const CGFloat kFuxiPerfSlotHeight = 76.0; // card (56) + top/bottom spacing (20)

static UIImage *fuxiRenderGrayEntryIcon(CGSize size) {
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = [UIScreen mainScreen].scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGRect rect = CGRectMake(0, 0, size.width, size.height);
        UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:size.width * 0.24];
        [[UIColor colorWithRed:0.557 green:0.557 blue:0.576 alpha:1.0] setFill]; // Apple Settings Gray #8E8E93
        [bg fill];

        // Crisp white flame silhouette centered inside the gray rounded-square icon
        CGContextSaveGState(c);
        CGFloat pad = size.width * 0.16;
        CGFloat innerW = size.width - pad * 2.0;
        CGFloat innerH = size.height - pad * 2.0;
        CGContextTranslateCTM(c, pad, pad);
        CGContextScaleCTM(c, innerW / 100.0, innerH / 100.0);

        UIBezierPath *flame = [UIBezierPath bezierPath];
        [flame moveToPoint:CGPointMake(50.0, 95.0)];
        [flame addCurveToPoint:CGPointMake(16.0, 58.0)
                 controlPoint1:CGPointMake(28.0, 95.0)
                 controlPoint2:CGPointMake(16.0, 78.5)];
        [flame addCurveToPoint:CGPointMake(25.0, 35.0)
                 controlPoint1:CGPointMake(16.0, 47.0)
                 controlPoint2:CGPointMake(20.0, 39.5)];
        [flame addCurveToPoint:CGPointMake(30.8, 43.5)
                 controlPoint1:CGPointMake(27.8, 33.8)
                 controlPoint2:CGPointMake(28.6, 40.5)];
        [flame addCurveToPoint:CGPointMake(55.5, 7.0)
                 controlPoint1:CGPointMake(29.5, 25.5)
                 controlPoint2:CGPointMake(40.5, 11.5)];
        [flame addCurveToPoint:CGPointMake(65.0, 39.5)
                 controlPoint1:CGPointMake(58.5, 16.5)
                 controlPoint2:CGPointMake(58.0, 27.5)];
        [flame addCurveToPoint:CGPointMake(70.8, 32.0)
                 controlPoint1:CGPointMake(67.8, 40.5)
                 controlPoint2:CGPointMake(69.2, 34.8)];
        [flame addCurveToPoint:CGPointMake(83.5, 58.0)
                 controlPoint1:CGPointMake(77.8, 37.8)
                 controlPoint2:CGPointMake(83.5, 47.0)];
        [flame addCurveToPoint:CGPointMake(50.0, 95.0)
                 controlPoint1:CGPointMake(83.5, 78.5)
                 controlPoint2:CGPointMake(71.0, 95.0)];
        [flame closePath];
        [[UIColor whiteColor] setFill];
        [flame fill];
        CGContextRestoreGState(c);
    }];
}

@interface FuxiPerfEntryCard : UIControl
@property (nonatomic, weak) UIViewController *hostVC;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UIImageView *chevronView;
- (void)refreshMode;
@end

@implementation FuxiPerfEntryCard

- (instancetype)initWithHostVC:(UIViewController *)vc {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _hostVC = vc;
        self.tag = kFuxiPerfEntryTag;
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        self.layer.cornerRadius = 22.0;
        self.layer.masksToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.userInteractionEnabled = NO;
        [self addSubview:_iconView];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _titleLabel.text = fuxiIsZhLocale() ? @"性能设置" : @"Performance Settings";
        _titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
        _titleLabel.textColor = [UIColor labelColor];
        _titleLabel.userInteractionEnabled = NO;
        [self addSubview:_titleLabel];

        _valueLabel = [[UILabel alloc] init];
        _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _valueLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
        _valueLabel.textColor = [UIColor secondaryLabelColor];
        _valueLabel.textAlignment = NSTextAlignmentRight;
        _valueLabel.userInteractionEnabled = NO;
        [self addSubview:_valueLabel];

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightSemibold];
        _chevronView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right" withConfiguration:cfg]];
        _chevronView.translatesAutoresizingMaskIntoConstraints = NO;
        _chevronView.tintColor = [UIColor tertiaryLabelColor];
        _chevronView.contentMode = UIViewContentModeScaleAspectFit;
        _chevronView.userInteractionEnabled = NO;
        [self addSubview:_chevronView];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14.0],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:28.0],
            [_iconView.heightAnchor constraintEqualToConstant:28.0],

            [_titleLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12.0],
            [_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            [_chevronView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16.0],
            [_chevronView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_chevronView.widthAnchor constraintEqualToConstant:10.0],

            [_valueLabel.trailingAnchor constraintEqualToAnchor:_chevronView.leadingAnchor constant:-8.0],
            [_valueLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_titleLabel.trailingAnchor constant:8.0],
        ]];

        [self addTarget:self action:@selector(onTapped) forControlEvents:UIControlEventTouchUpInside];
        [self refreshMode];
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.65 : 1.0;
}

- (void)refreshMode {
    int kmode = fuxiReadKernelInt("kern.fuxi_power_mode", fuxiLoadIntPref(@"PowerMode", 0));
    _iconView.image = fuxiRenderGrayEntryIcon(CGSizeMake(28.0, 28.0));
    _valueLabel.text = fuxiPerfModeDisplayName(kmode);
}

- (void)onTapped {
    UIViewController *vc = _hostVC;
    if (!vc) return;
    FuxiPerfSettingsViewController *perfVC = [[FuxiPerfSettingsViewController alloc] init];
    if (vc.navigationController) {
        [vc.navigationController pushViewController:perfVC animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:perfVC];
        [vc presentViewController:nav animated:YES completion:nil];
    }
}

@end

static UIScrollView *fuxiFindMainScrollView(UIView *root, int depth) {
    if (!root || depth > 8) return nil;
    if ([root isKindOfClass:[UICollectionView class]] || [root isKindOfClass:[UITableView class]]) {
        if (root.bounds.size.width >= 200.0 && root.bounds.size.height >= 200.0) {
            return (UIScrollView *)root;
        }
    }
    for (UIView *sub in root.subviews) {
        UIScrollView *found = fuxiFindMainScrollView(sub, depth + 1);
        if (found) return found;
    }
    return nil;
}

static BOOL fuxiIsGeneralViewController(UIViewController *vc) {
    if (!vc || [vc isKindOfClass:[UINavigationController class]] ||
        [vc isKindOfClass:[UITabBarController class]] ||
        [vc isKindOfClass:[FuxiPerfSettingsViewController class]]) {
        return NO;
    }
    NSString *navTitle = vc.navigationItem.title ?: @"";
    NSString *vcTitle = vc.title ?: @"";
    NSString *clsName = NSStringFromClass([vc class]) ?: @"";
    BOOL titleIsGeneral = [navTitle isEqualToString:@"通用"] || [navTitle isEqualToString:@"General"] ||
                          [vcTitle isEqualToString:@"通用"] || [vcTitle isEqualToString:@"General"];
    BOOL clsIsGeneral = ([clsName rangeOfString:@"GeneralSettings" options:NSCaseInsensitiveSearch].location != NSNotFound);
    if (!titleIsGeneral && !clsIsGeneral) return NO;
    /* Only match pushed General pane (not root Settings list) */
    if (vc.navigationController && vc.navigationController.viewControllers.count < 2 && !clsIsGeneral) {
        return NO;
    }
    return YES;
}

static CGFloat fuxiGeneralAnchorSectionMaxY(UICollectionView *cv, NSInteger anchorSec) {
    if (!cv || [cv numberOfSections] <= anchorSec + 1) return 0.0;
    NSInteger items = [cv numberOfItemsInSection:anchorSec];
    if (items <= 0) return 0.0;
    NSIndexPath *last = [NSIndexPath indexPathForItem:items - 1 inSection:anchorSec];
    UICollectionViewLayoutAttributes *attr = [cv.collectionViewLayout layoutAttributesForItemAtIndexPath:last];
    return attr ? CGRectGetMaxY(attr.frame) : 0.0;
}

static NSInteger fuxiGeneralAnchorSection(UICollectionView *cv) {
    /* On iOS 27 General: Section 0 is the "通用" intro card, Section 1 is 关于本机/软件更新/iPhone储存空间. */
    return ([cv numberOfSections] >= 3) ? 1 : 0;
}

static void fuxiAttachPerfEntryToGeneralVC(UIViewController *vc, BOOL resetOffsetIfNew) {
    (void)resetOffsetIfNew;
    if (!fuxiIsGeneralViewController(vc)) return;
    UIScrollView *sv = fuxiFindMainScrollView(vc.view, 0);
    if (!sv) return;

    CGFloat w = sv.bounds.size.width;
    if (w < 200.0) return;

    FuxiPerfEntryCard *card = (FuxiPerfEntryCard *)[sv viewWithTag:kFuxiPerfEntryTag];
    BOOL isNew = NO;
    if (!card || ![card isKindOfClass:[FuxiPerfEntryCard class]]) {
        card = [[FuxiPerfEntryCard alloc] initWithHostVC:vc];
        [sv addSubview:card];
        isNew = YES;
    } else {
        card.hostVC = vc;
        [card refreshMode];
    }

    if ([sv isKindOfClass:[UICollectionView class]]) {
        UICollectionView *cv = (UICollectionView *)sv;
        BOOL tagChanged = (cv.tag != kFuxiGeneralCVTag);
        cv.tag = kFuxiGeneralCVTag;
        if (tagChanged || isNew) {
            [cv.collectionViewLayout invalidateLayout];
        }
        NSInteger anchorSec = fuxiGeneralAnchorSection(cv);
        CGFloat anchorMaxY = fuxiGeneralAnchorSectionMaxY(cv, anchorSec);
        if (anchorMaxY > 10.0) {
            /* Place cleanly right below Section 1 (关于本机 / 软件更新 / iPhone储存空间) */
            card.frame = CGRectMake(16.0, anchorMaxY + 12.0, w - 32.0, kFuxiPerfEntryHeight);
            [sv bringSubviewToFront:card];
            return;
        }
    }

    /* Fallback if section geometry is not yet ready */
    card.frame = CGRectMake(16.0, 320.0, w - 32.0, kFuxiPerfEntryHeight);
    [sv bringSubviewToFront:card];
}

static void fuxiAttachPerfEntryToGeneralVC(UIViewController *vc, BOOL resetOffsetIfNew);

/* ---- 3d. Xiaomi Official Battery Health UI (设置 -> 电池 -> 电池健康与充电) ---- */
/* Matches Xiaomi 13 HyperOS 3 (OS3.0.309.0 com.miui.securitycenter.apk) battery health logic:
 *   - SOH % = round(FullChargeCapacity * 100 / DesignCapacity) clamped 1..100 (fallback MaximumCapacityPercent)
 *   - Health tiers: >=90 极佳, >=80 良好, >=60 一般, <60 较差
 *   - Temp tiers: <10 偏低, 10..38 正常, 38..43 偏高, >=43 过热
 *   - Today's charge count: persisted per local YYYY-MM-DD, incremented on IsCharging 0->1
 * Exact display order (top to bottom):
 *   1. 电池健康度  2. 电池温度  3. 今日充电次数  4. 出厂设计容量  5. 实际电池容量 */
typedef struct {
    int healthPct;
    double tempC;
    int todayCharges;
    int designMah;
    int fullMah;
    int cycleCount;
    BOOL isCharging;
    BOOL valid;
} FuxiBatteryHealthSnapshot;

static NSString *fuxiTodayDateString(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyy-MM-dd";
    return [df stringFromDate:[NSDate date]] ?: @"1970-01-01";
}

static NSString *fuxiLoadStringPref(NSString *key) {
    CFPropertyListRef val = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                      (__bridge CFStringRef)kFuxiWakeDomain);
    if (!val) return nil;
    NSString *res = nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        res = [(__bridge NSString *)val copy];
    }
    CFRelease(val);
    return res;
}

static void fuxiSaveStringPref(NSString *key, NSString *val) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFStringRef)val,
                             (__bridge CFStringRef)kFuxiWakeDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kFuxiWakeDomain);
}

static int fuxiUpdateAndGetTodayChargeCount(BOOL isCharging, BOOL allowIncrement) {
    NSString *today = fuxiTodayDateString();
    NSString *savedDate = fuxiLoadStringPref(@"ChargeCountDate");
    int count = fuxiLoadIntPref(@"ChargeCountToday", 0);
    if (!savedDate || ![savedDate isEqualToString:today]) {
        count = isCharging ? 1 : 0;
        if (allowIncrement) {
            fuxiSaveStringPref(@"ChargeCountDate", today);
            fuxiSaveIntPref(@"ChargeCountToday", count);
        }
        return count;
    }
    if (isCharging && count <= 0) {
        count = 1;
        if (allowIncrement) {
            fuxiSaveIntPref(@"ChargeCountToday", count);
        }
    }
    return count;
}

static FuxiBatteryHealthSnapshot fuxiReadSmartBatteryInfo(BOOL allowUpdateCount) {
    FuxiBatteryHealthSnapshot out;
    memset(&out, 0, sizeof(out));

    static CFMutableDictionaryRef (*fnMatching)(const char *);
    static uint32_t (*fnGetService)(uint32_t, CFDictionaryRef);
    static int (*fnCreateProps)(uint32_t, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t);
    static int (*fnRelease)(uint32_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fnMatching = (CFMutableDictionaryRef (*)(const char *))dlsym(RTLD_DEFAULT, "IOServiceMatching");
        fnGetService = (uint32_t (*)(uint32_t, CFDictionaryRef))dlsym(RTLD_DEFAULT, "IOServiceGetMatchingService");
        fnCreateProps = (int (*)(uint32_t, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t))dlsym(RTLD_DEFAULT, "IORegistryEntryCreateCFProperties");
        fnRelease = (int (*)(uint32_t))dlsym(RTLD_DEFAULT, "IOObjectRelease");
    });

    if (fnMatching && fnGetService && fnCreateProps && fnRelease) {
        uint32_t svc = fnGetService(0, fnMatching("AppleSmartBattery"));
        if (!svc) svc = fnGetService(0, fnMatching("IOPMPowerSource"));
        if (svc) {
            CFMutableDictionaryRef propsRef = NULL;
            if (fnCreateProps(svc, &propsRef, kCFAllocatorDefault, 0) == 0 && propsRef) {
                NSDictionary *props = (__bridge NSDictionary *)propsRef;
                NSDictionary *bdata = [props[@"BatteryData"] isKindOfClass:[NSDictionary class]] ? props[@"BatteryData"] : nil;

                NSNumber *designNum = props[@"DesignCapacity"] ?: bdata[@"DesignCapacity"];
                NSNumber *fullNum = bdata[@"FullChargeCapacity"] ?: props[@"AppleRawMaxCapacity"] ?: props[@"NominalChargeCapacity"];
                NSNumber *pctNum = props[@"MaximumCapacityPercent"] ?: bdata[@"MaximumCapacityPercent"];
                NSNumber *tempNum = props[@"Temperature"] ?: props[@"VirtualTemperature"];
                NSNumber *cycNum = props[@"CycleCount"] ?: bdata[@"CycleCount"];
                NSNumber *chgNum = props[@"IsCharging"];

                out.designMah = designNum ? [designNum intValue] : 0;
                out.fullMah = fullNum ? [fullNum intValue] : 0;
                out.tempC = tempNum ? ([tempNum doubleValue] / 100.0) : 0.0;
                out.cycleCount = cycNum ? [cycNum intValue] : 0;
                out.isCharging = chgNum ? ([chgNum intValue] != 0) : NO;

                if (out.designMah > 0 && out.fullMah > 0) {
                    int calc = (int)llround((double)out.fullMah * 100.0 / (double)out.designMah);
                    if (calc < 1) calc = 1;
                    if (calc > 100) calc = 100;
                    out.healthPct = calc;
                } else if (pctNum && [pctNum intValue] > 0) {
                    int p = [pctNum intValue];
                    out.healthPct = (p > 100) ? 100 : p;
                }
                out.valid = (out.designMah > 0 || out.fullMah > 0 || out.healthPct > 0);
                CFRelease(propsRef);
            }
            fnRelease(svc);
        }
    }
    out.todayCharges = fuxiUpdateAndGetTodayChargeCount(out.isCharging, allowUpdateCount);
    return out;
}

static void fuxiStartSpringBoardChargeMonitor(void) {
    static BOOL gLastCharging = NO;
    static BOOL gHaveInitial = NO;
    static dispatch_source_t gTimer = nil;

    FuxiBatteryHealthSnapshot initSnap = fuxiReadSmartBatteryInfo(YES);
    gLastCharging = initSnap.isCharging;
    gHaveInitial = YES;

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(gTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC),
                              10 * NSEC_PER_SEC,
                              2 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(gTimer, ^{
        @autoreleasepool {
            FuxiBatteryHealthSnapshot snap = fuxiReadSmartBatteryInfo(YES);
            NSString *today = fuxiTodayDateString();
            NSString *savedDate = fuxiLoadStringPref(@"ChargeCountDate");
            if (!savedDate || ![savedDate isEqualToString:today]) {
                int c = snap.isCharging ? 1 : 0;
                fuxiSaveStringPref(@"ChargeCountDate", today);
                fuxiSaveIntPref(@"ChargeCountToday", c);
            } else if (gHaveInitial && !gLastCharging && snap.isCharging) {
                int c = fuxiLoadIntPref(@"ChargeCountToday", 0) + 1;
                fuxiSaveIntPref(@"ChargeCountToday", c);
            }
            gLastCharging = snap.isCharging;
            gHaveInitial = YES;
        }
    });
    dispatch_resume(gTimer);
}

static NSString *fuxiBatteryHealthTierLabel(int pct, UIColor * __autoreleasing *colorOut) {
    BOOL zh = fuxiIsZhLocale();
    if (pct >= 90) {
        if (colorOut) *colorOut = [UIColor colorWithRed:0.133 green:0.773 blue:0.369 alpha:1.0];
        return zh ? @"极佳" : @"Excellent";
    }
    if (pct >= 80) {
        if (colorOut) *colorOut = [UIColor colorWithRed:0.204 green:0.780 blue:0.349 alpha:1.0];
        return zh ? @"良好" : @"Good";
    }
    if (pct >= 60) {
        if (colorOut) *colorOut = [UIColor systemOrangeColor];
        return zh ? @"一般" : @"Fair";
    }
    if (colorOut) *colorOut = [UIColor systemRedColor];
    return zh ? @"较差" : @"Poor";
}

static NSString *fuxiBatteryTempTierLabel(double tempC, UIColor * __autoreleasing *colorOut) {
    BOOL zh = fuxiIsZhLocale();
    if (tempC < 10.0) {
        if (colorOut) *colorOut = [UIColor systemBlueColor];
        return zh ? @"偏低" : @"Low";
    }
    if (tempC < 38.0) {
        if (colorOut) *colorOut = [UIColor colorWithRed:0.133 green:0.773 blue:0.369 alpha:1.0];
        return zh ? @"正常" : @"Normal";
    }
    if (tempC < 43.0) {
        if (colorOut) *colorOut = [UIColor systemOrangeColor];
        return zh ? @"偏高" : @"Warm";
    }
    if (colorOut) *colorOut = [UIColor systemRedColor];
    return zh ? @"过热" : @"Hot";
}

/* Native 5-row grouped card in exact order:
 * 1. 电池健康度  2. 电池温度  3. 今日充电次数  4. 出厂设计容量  5. 实际电池容量 */
static const NSInteger kFuxiBattHealthCardTag = 92442021;
static const NSInteger kFuxiBattEntryTag = 92442022;
static const NSInteger kFuxiBattCVTag = 92442023;
static const CGFloat kFuxiBattCardHeight = 274.0;
static const CGFloat kFuxiBattEntryHeight = 56.0;
static const CGFloat kFuxiBattEntrySlotHeight = 76.0;

@interface FuxiBatteryHealthCard : UIView
@property (nonatomic, strong) UILabel *healthValLabel;
@property (nonatomic, strong) UILabel *tempValLabel;
@property (nonatomic, strong) UILabel *chargesValLabel;
@property (nonatomic, strong) UILabel *designValLabel;
@property (nonatomic, strong) UILabel *actualValLabel;
@property (nonatomic, strong) NSTimer *refreshTimer;
- (void)refreshData;
@end

@implementation FuxiBatteryHealthCard

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.tag = kFuxiBattHealthCardTag;
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        self.layer.cornerRadius = 22.0;
        self.layer.masksToBounds = YES;

        BOOL zh = fuxiIsZhLocale();
        NSArray<NSString *> *titles = zh
            ? @[@"电池健康度", @"电池温度", @"今日充电次数", @"出厂设计容量", @"实际电池容量"]
            : @[@"Battery Health", @"Battery Temperature", @"Charges Today", @"Design Capacity", @"Actual Capacity"];

        UIStackView *stack = [[UIStackView alloc] init];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 0.0;
        [self addSubview:stack];

        [NSLayoutConstraint activateConstraints:@[
            [stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:2.0],
            [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-2.0],
        ]];

        NSMutableArray<UILabel *> *vals = [NSMutableArray arrayWithCapacity:5];
        for (NSInteger i = 0; i < 5; ++i) {
            UIView *row = [[UIView alloc] init];
            row.translatesAutoresizingMaskIntoConstraints = NO;
            [row.heightAnchor constraintEqualToConstant:54.0].active = YES;

            UILabel *tLab = [[UILabel alloc] init];
            tLab.translatesAutoresizingMaskIntoConstraints = NO;
            tLab.text = titles[i];
            tLab.font = [UIFont systemFontOfSize:16.5 weight:UIFontWeightRegular];
            tLab.textColor = [UIColor labelColor];
            [row addSubview:tLab];

            UILabel *vLab = [[UILabel alloc] init];
            vLab.translatesAutoresizingMaskIntoConstraints = NO;
            vLab.font = [UIFont systemFontOfSize:16.5 weight:UIFontWeightMedium];
            vLab.textColor = [UIColor secondaryLabelColor];
            vLab.textAlignment = NSTextAlignmentRight;
            [row addSubview:vLab];

            [NSLayoutConstraint activateConstraints:@[
                [tLab.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16.0],
                [tLab.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vLab.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16.0],
                [vLab.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vLab.leadingAnchor constraintGreaterThanOrEqualToAnchor:tLab.trailingAnchor constant:12.0],
            ]];

            if (i < 4) {
                UIView *sep = [[UIView alloc] init];
                sep.translatesAutoresizingMaskIntoConstraints = NO;
                sep.backgroundColor = [UIColor separatorColor];
                [row addSubview:sep];
                [NSLayoutConstraint activateConstraints:@[
                    [sep.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16.0],
                    [sep.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
                    [sep.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
                    [sep.heightAnchor constraintEqualToConstant:0.5],
                ]];
            }
            [stack addArrangedSubview:row];
            [vals addObject:vLab];
        }

        _healthValLabel = vals[0];
        _tempValLabel = vals[1];
        _chargesValLabel = vals[2];
        _designValLabel = vals[3];
        _actualValLabel = vals[4];

        [self refreshData];
    }
    return self;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [_refreshTimer invalidate];
    _refreshTimer = nil;
    if (self.window) {
        [self refreshData];
        __weak typeof(self) weakSelf = self;
        _refreshTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:YES block:^(__unused NSTimer *t) {
            [weakSelf refreshData];
        }];
    }
}

- (void)dealloc {
    [_refreshTimer invalidate];
}

- (void)refreshData {
    BOOL zh = fuxiIsZhLocale();
    FuxiBatteryHealthSnapshot s = fuxiReadSmartBatteryInfo(NO);

    UIColor *hColor = [UIColor secondaryLabelColor];
    if (s.healthPct > 0) {
        NSString *tier = fuxiBatteryHealthTierLabel(s.healthPct, &hColor);
        _healthValLabel.text = [NSString stringWithFormat:@"%d%% · %@", s.healthPct, tier];
        _healthValLabel.textColor = hColor;
    } else {
        _healthValLabel.text = @"--";
        _healthValLabel.textColor = [UIColor secondaryLabelColor];
    }

    UIColor *tColor = [UIColor secondaryLabelColor];
    if (s.tempC > 0.1) {
        NSString *tTier = fuxiBatteryTempTierLabel(s.tempC, &tColor);
        _tempValLabel.text = [NSString stringWithFormat:@"%.1f °C · %@", s.tempC, tTier];
        _tempValLabel.textColor = tColor;
    } else {
        _tempValLabel.text = @"--";
        _tempValLabel.textColor = [UIColor secondaryLabelColor];
    }

    _chargesValLabel.text = zh
        ? [NSString stringWithFormat:@"%d 次", s.todayCharges]
        : [NSString stringWithFormat:@"%d", s.todayCharges];
    _chargesValLabel.textColor = [UIColor labelColor];

    _designValLabel.text = (s.designMah > 0)
        ? [NSString stringWithFormat:@"%d mAh", s.designMah] : @"--";
    _designValLabel.textColor = [UIColor secondaryLabelColor];

    _actualValLabel.text = (s.fullMah > 0)
        ? [NSString stringWithFormat:@"%d mAh", s.fullMah] : @"--";
    _actualValLabel.textColor = [UIColor labelColor];
}

@end

@interface FuxiBatteryHealthViewController : UIViewController
@property (nonatomic, weak) id parentController;
@property (nonatomic, weak) id rootController;
@property (nonatomic, strong) id specifier;
@property (nonatomic, strong) FuxiBatteryHealthCard *card;
@property (nonatomic, strong) UILabel *footerLabel;
@end

@implementation FuxiBatteryHealthViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    BOOL zh = fuxiIsZhLocale();
    self.title = zh ? @"电池健康与充电" : @"Battery Health & Charging";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];

    UIView *content = [[UIView alloc] init];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];

    _card = [[FuxiBatteryHealthCard alloc] init];
    _card.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_card];

    _footerLabel = [[UILabel alloc] init];
    _footerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _footerLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    _footerLabel.textColor = [UIColor secondaryLabelColor];
    _footerLabel.numberOfLines = 0;
    _footerLabel.text = zh
        ? @"数据基于小米官方电池健康算法与电池管理芯片（BMS）实时读数计算，每 3 秒自动刷新。"
        : @"Computed from Xiaomi official battery health logic and live BMS readings, auto-refreshing every 3s.";
    [content addSubview:_footerLabel];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [content.topAnchor constraintEqualToAnchor:scroll.topAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.widthAnchor],

        [_card.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.0],
        [_card.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [_card.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],

        [_footerLabel.topAnchor constraintEqualToAnchor:_card.bottomAnchor constant:12.0],
        [_footerLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24.0],
        [_footerLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24.0],
        [_footerLabel.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-28.0],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [_card refreshData];
}

- (id)readPreferenceValue:(id)spec { (void)spec; return nil; }
- (void)setPreferenceValue:(id)val specifier:(id)spec { (void)val; (void)spec; }

@end

@interface FuxiBatteryHealthEntryCard : UIControl
@property (nonatomic, weak) UIViewController *hostVC;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UIImageView *chevronView;
- (void)refreshSummary;
@end

@implementation FuxiBatteryHealthEntryCard

- (instancetype)initWithHostVC:(UIViewController *)vc {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _hostVC = vc;
        self.tag = kFuxiBattEntryTag;
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        self.layer.cornerRadius = 22.0;
        self.layer.masksToBounds = YES;

        UIImageSymbolConfiguration *iconCfg = [UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold];
        UIImage *sym = [UIImage systemImageNamed:@"battery.100percent" withConfiguration:iconCfg]
                    ?: [UIImage systemImageNamed:@"heart.fill" withConfiguration:iconCfg];
        _iconView = [[UIImageView alloc] initWithImage:sym];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;
        _iconView.backgroundColor = [UIColor colorWithRed:0.204 green:0.780 blue:0.349 alpha:1.0];
        _iconView.tintColor = [UIColor whiteColor];
        _iconView.contentMode = UIViewContentModeCenter;
        _iconView.layer.cornerRadius = 7.0;
        _iconView.layer.masksToBounds = YES;
        _iconView.userInteractionEnabled = NO;
        [self addSubview:_iconView];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _titleLabel.text = fuxiIsZhLocale() ? @"电池健康与充电" : @"Battery Health & Charging";
        _titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
        _titleLabel.textColor = [UIColor labelColor];
        _titleLabel.userInteractionEnabled = NO;
        [self addSubview:_titleLabel];

        _valueLabel = [[UILabel alloc] init];
        _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _valueLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
        _valueLabel.textColor = [UIColor secondaryLabelColor];
        _valueLabel.textAlignment = NSTextAlignmentRight;
        _valueLabel.userInteractionEnabled = NO;
        [self addSubview:_valueLabel];

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightSemibold];
        _chevronView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right" withConfiguration:cfg]];
        _chevronView.translatesAutoresizingMaskIntoConstraints = NO;
        _chevronView.tintColor = [UIColor tertiaryLabelColor];
        _chevronView.contentMode = UIViewContentModeScaleAspectFit;
        _chevronView.userInteractionEnabled = NO;
        [self addSubview:_chevronView];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14.0],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:28.0],
            [_iconView.heightAnchor constraintEqualToConstant:28.0],

            [_titleLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12.0],
            [_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            [_chevronView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16.0],
            [_chevronView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_chevronView.widthAnchor constraintEqualToConstant:10.0],

            [_valueLabel.trailingAnchor constraintEqualToAnchor:_chevronView.leadingAnchor constant:-8.0],
            [_valueLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_titleLabel.trailingAnchor constant:8.0],
        ]];

        [self addTarget:self action:@selector(onTapped) forControlEvents:UIControlEventTouchUpInside];
        [self refreshSummary];
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.65 : 1.0;
}

- (void)refreshSummary {
    FuxiBatteryHealthSnapshot s = fuxiReadSmartBatteryInfo(NO);
    _valueLabel.text = (s.healthPct > 0) ? [NSString stringWithFormat:@"%d%%", s.healthPct] : @"";
}

- (void)onTapped {
    UIViewController *vc = _hostVC;
    if (!vc) return;
    FuxiBatteryHealthViewController *bhVC = [[FuxiBatteryHealthViewController alloc] init];
    if (vc.navigationController) {
        [vc.navigationController pushViewController:bhVC animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:bhVC];
        [vc presentViewController:nav animated:YES completion:nil];
    }
}

@end

static BOOL fuxiIsBatteryMainVC(UIViewController *vc) {
    if (!vc || [vc isKindOfClass:[UINavigationController class]] ||
        [vc isKindOfClass:[UITabBarController class]] ||
        [vc isKindOfClass:[FuxiPerfSettingsViewController class]] ||
        [vc isKindOfClass:[FuxiBatteryHealthViewController class]]) {
        return NO;
    }
    NSString *navTitle = vc.navigationItem.title ?: @"";
    NSString *vcTitle = vc.title ?: @"";
    NSString *clsName = NSStringFromClass([vc class]) ?: @"";
    BOOL titleIsBatt = [navTitle isEqualToString:@"电池"] || [navTitle isEqualToString:@"Battery"] ||
                       [vcTitle isEqualToString:@"电池"] || [vcTitle isEqualToString:@"Battery"];
    BOOL clsIsBatt = ([clsName rangeOfString:@"BatterySettings" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                     ([clsName rangeOfString:@"BatteryUIController" options:NSCaseInsensitiveSearch].location != NSNotFound);
    if (!titleIsBatt && !clsIsBatt) return NO;
    if (vc.navigationController && vc.navigationController.viewControllers.count < 2 && !clsIsBatt) {
        return NO;
    }
    return YES;
}

static BOOL fuxiIsBatteryHealthDetailVC(UIViewController *vc) {
    if (!vc || [vc isKindOfClass:[UINavigationController class]] ||
        [vc isKindOfClass:[FuxiBatteryHealthViewController class]]) {
        return NO;
    }
    NSString *navTitle = vc.navigationItem.title ?: @"";
    NSString *vcTitle = vc.title ?: @"";
    NSString *clsName = NSStringFromClass([vc class]) ?: @"";
    return [navTitle rangeOfString:@"电池健康"].location != NSNotFound ||
           [vcTitle rangeOfString:@"电池健康"].location != NSNotFound ||
           [navTitle rangeOfString:@"Battery Health" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [vcTitle rangeOfString:@"Battery Health" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [clsName rangeOfString:@"BatteryHealth" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static void fuxiAttachBatteryHealthUI(UIViewController *vc) {
    if (fuxiIsBatteryHealthDetailVC(vc)) {
        UIScrollView *sv = fuxiFindMainScrollView(vc.view, 0);
        if (!sv) return;
        CGFloat w = sv.bounds.size.width;
        if (w < 200.0) return;

        FuxiBatteryHealthCard *card = (FuxiBatteryHealthCard *)[sv viewWithTag:kFuxiBattHealthCardTag];
        BOOL isNew = NO;
        if (!card || ![card isKindOfClass:[FuxiBatteryHealthCard class]]) {
            card = [[FuxiBatteryHealthCard alloc] init];
            [sv addSubview:card];
            isNew = YES;
        } else {
            [card refreshData];
        }
        CGFloat topInset = kFuxiBattCardHeight + 24.0;
        UIEdgeInsets inset = sv.contentInset;
        if (inset.top < topInset - 1.0) {
            inset.top = topInset;
            sv.contentInset = inset;
            if (isNew) {
                [sv setContentOffset:CGPointMake(sv.contentOffset.x, -sv.adjustedContentInset.top) animated:NO];
            }
        }
        card.frame = CGRectMake(16.0, -(kFuxiBattCardHeight + 12.0), w - 32.0, kFuxiBattCardHeight);
        [sv bringSubviewToFront:card];
        return;
    }

    if (fuxiIsBatteryMainVC(vc)) {
        UIScrollView *sv = fuxiFindMainScrollView(vc.view, 0);
        if (!sv) return;
        CGFloat w = sv.bounds.size.width;
        if (w < 200.0) return;

        FuxiBatteryHealthEntryCard *entry = (FuxiBatteryHealthEntryCard *)[sv viewWithTag:kFuxiBattEntryTag];
        BOOL isNew = NO;
        if (!entry || ![entry isKindOfClass:[FuxiBatteryHealthEntryCard class]]) {
            entry = [[FuxiBatteryHealthEntryCard alloc] initWithHostVC:vc];
            [sv addSubview:entry];
            isNew = YES;
        } else {
            entry.hostVC = vc;
            [entry refreshSummary];
        }

        if ([sv isKindOfClass:[UICollectionView class]]) {
            UICollectionView *cv = (UICollectionView *)sv;
            BOOL tagChanged = (cv.tag != kFuxiBattCVTag);
            cv.tag = kFuxiBattCVTag;
            if (tagChanged || isNew) {
                [cv.collectionViewLayout invalidateLayout];
            }
            CGFloat sec0MaxY = fuxiGeneralAnchorSectionMaxY(cv, 0);
            if (sec0MaxY > 10.0) {
                entry.frame = CGRectMake(16.0, sec0MaxY + 12.0, w - 32.0, kFuxiBattEntryHeight);
                [sv bringSubviewToFront:entry];
                return;
            }
        }
        UIEdgeInsets inset = sv.contentInset;
        if (inset.top < kFuxiBattEntrySlotHeight - 1.0) {
            inset.top = kFuxiBattEntrySlotHeight;
            sv.contentInset = inset;
        }
        entry.frame = CGRectMake(16.0, -(kFuxiBattEntryHeight + 12.0), w - 32.0, kFuxiBattEntryHeight);
        [sv bringSubviewToFront:entry];
    }
}

static CGSize (*gOrigCVLContentSize)(id, SEL);
static CGSize fuxiCVLContentSize(id self, SEL cmd) {
    CGSize sz = gOrigCVLContentSize ? gOrigCVLContentSize(self, cmd) : CGSizeZero;
    UICollectionView *cv = [self respondsToSelector:@selector(collectionView)]
        ? ((UICollectionView *(*)(id, SEL))objc_msgSend)(self, @selector(collectionView)) : nil;
    if (cv && (cv.tag == kFuxiGeneralCVTag || cv.tag == kFuxiBattCVTag) && [cv numberOfSections] >= 2) {
        sz.height += (cv.tag == kFuxiGeneralCVTag) ? kFuxiPerfSlotHeight : kFuxiBattEntrySlotHeight;
    }
    return sz;
}

static NSArray *(*gOrigCVLElementsInRect)(id, SEL, CGRect);
static NSArray *fuxiCVLElementsInRect(id self, SEL cmd, CGRect rect) {
    UICollectionView *cv = [self respondsToSelector:@selector(collectionView)]
        ? ((UICollectionView *(*)(id, SEL))objc_msgSend)(self, @selector(collectionView)) : nil;
    if (!cv || (cv.tag != kFuxiGeneralCVTag && cv.tag != kFuxiBattCVTag) || [cv numberOfSections] < 2) {
        return gOrigCVLElementsInRect ? gOrigCVLElementsInRect(self, cmd, rect) : nil;
    }
    const BOOL isGeneral = (cv.tag == kFuxiGeneralCVTag);
    const NSInteger anchorSec = isGeneral ? fuxiGeneralAnchorSection(cv) : 0;
    const CGFloat slotH = isGeneral ? kFuxiPerfSlotHeight : kFuxiBattEntrySlotHeight;
    const NSInteger cardTag = isGeneral ? kFuxiPerfEntryTag : kFuxiBattEntryTag;
    const CGFloat cardH = isGeneral ? kFuxiPerfEntryHeight : kFuxiBattEntryHeight;

    CGRect query = CGRectMake(rect.origin.x, rect.origin.y - slotH,
                              rect.size.width, rect.size.height + slotH);
    NSArray *orig = gOrigCVLElementsInRect ? gOrigCVLElementsInRect(self, cmd, query) : nil;
    if (!orig) return nil;
    NSMutableArray *shifted = [NSMutableArray arrayWithCapacity:orig.count];
    CGFloat anchorMaxY = 0.0;
    for (UICollectionViewLayoutAttributes *a in orig) {
        UICollectionViewLayoutAttributes *copy = [a copy];
        if (copy.indexPath.section == anchorSec && copy.representedElementCategory == UICollectionElementCategoryCell) {
            CGFloat m = CGRectGetMaxY(copy.frame);
            if (m > anchorMaxY) anchorMaxY = m;
        }
        if (copy.indexPath.section > anchorSec) {
            CGRect f = copy.frame;
            f.origin.y += slotH;
            copy.frame = f;
        }
        [shifted addObject:copy];
    }
    if (anchorMaxY > 10.0) {
        UIView *card = [cv viewWithTag:cardTag];
        if (card) {
            card.frame = CGRectMake(16.0, anchorMaxY + 12.0, cv.bounds.size.width - 32.0, cardH);
            [cv bringSubviewToFront:card];
        }
    }
    return shifted;
}

static UICollectionViewLayoutAttributes *(*gOrigCVLItemAt)(id, SEL, NSIndexPath *);
static UICollectionViewLayoutAttributes *fuxiCVLItemAt(id self, SEL cmd, NSIndexPath *ip) {
    UICollectionViewLayoutAttributes *a = gOrigCVLItemAt ? gOrigCVLItemAt(self, cmd, ip) : nil;
    if (!a) return nil;
    UICollectionView *cv = [self respondsToSelector:@selector(collectionView)]
        ? ((UICollectionView *(*)(id, SEL))objc_msgSend)(self, @selector(collectionView)) : nil;
    if (cv && (cv.tag == kFuxiGeneralCVTag || cv.tag == kFuxiBattCVTag) && [cv numberOfSections] >= 2) {
        const BOOL isGeneral = (cv.tag == kFuxiGeneralCVTag);
        const NSInteger anchorSec = isGeneral ? fuxiGeneralAnchorSection(cv) : 0;
        const CGFloat slotH = isGeneral ? kFuxiPerfSlotHeight : kFuxiBattEntrySlotHeight;
        if (ip.section > anchorSec) {
            UICollectionViewLayoutAttributes *copy = [a copy];
            CGRect f = copy.frame;
            f.origin.y += slotH;
            copy.frame = f;
            return copy;
        }
    }
    return a;
}

static void (*gOrigUIVCViewDidAppear)(id, SEL, BOOL);
static void fuxiUIVCViewDidAppear(id self, SEL cmd, BOOL animated) {
    if (gOrigUIVCViewDidAppear) gOrigUIVCViewDidAppear(self, cmd, animated);
    if ([self isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)self;
        fuxiAttachPerfEntryToGeneralVC(vc, YES);
        fuxiAttachBatteryHealthUI(vc);
        if (fuxiIsGeneralViewController(vc) || fuxiIsBatteryMainVC(vc) || fuxiIsBatteryHealthDetailVC(vc)) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                fuxiAttachPerfEntryToGeneralVC(vc, YES);
                fuxiAttachBatteryHealthUI(vc);
            });
        }
    }
}

static void (*gOrigUIVCViewDidLayout)(id, SEL);
static void fuxiUIVCViewDidLayout(id self, SEL cmd) {
    if (gOrigUIVCViewDidLayout) gOrigUIVCViewDidLayout(self, cmd);
    if ([self isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)self;
        fuxiAttachPerfEntryToGeneralVC(vc, NO);
        fuxiAttachBatteryHealthUI(vc);
    }
}

static void fuxiInjectMissingSpecifiers(id controller) {
    if (!controller || ![controller respondsToSelector:sel_registerName("specifiers")]) return;
    id raw = ((id (*)(id, SEL))objc_msgSend)(controller, sel_registerName("specifiers"));
    if (![raw isKindOfClass:[NSArray class]]) return;
    NSArray *arr = (NSArray *)raw;
    if (arr.count == 0) return;

    NSString *clsName = NSStringFromClass([controller class]) ?: @"";
    BOOL isDisplayBrightness = NO, isTouch = NO, isDisplayText = NO, isGeneral = NO;
    BOOL hasRaiseToWake = NO, hasTapToWake = NO, hasAutoBrightness = NO, hasPerfSettings = NO;
    id afterAutoLock = nil, afterReachability = nil, afterAbout = nil, existingPerfSpec = nil;

    if ([clsName rangeOfString:@"GeneralController" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [clsName isEqualToString:@"PSGGeneralController"]) {
        isGeneral = YES;
    }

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

        /* Detect Settings -> General pane */
        if ([u isEqualToString:@"About"] || [u isEqualToString:@"ABOUT"] ||
            [n isEqualToString:@"关于本机"] || [n isEqualToString:@"About"]) {
            isGeneral = YES;
            if (!afterAbout) afterAbout = s;
        }
        if ([u isEqualToString:@"SOFTWARE_UPDATE_LINK"] || [u isEqualToString:@"SOFTWARE_UPDATE"] ||
            [n isEqualToString:@"软件更新"] || [n isEqualToString:@"Software Update"]) {
            isGeneral = YES;
            afterAbout = s;
        }
        if ([u isEqualToString:@"FUXI_PERF_SETTINGS"]) {
            hasPerfSettings = YES;
            existingPerfSpec = s;
        }
    }

    SEL insertAfterSel = sel_registerName("insertSpecifier:afterSpecifier:animated:");
    SEL addSel = sel_registerName("addSpecifier:animated:");

    if (isGeneral) {
        if (!hasPerfSettings) {
            id spec = fuxiMakePerfLinkSpecifier(controller);
            if (spec) {
                if (afterAbout && [controller respondsToSelector:insertAfterSel]) {
                    ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(controller, insertAfterSel, spec, afterAbout, NO);
                } else if ([controller respondsToSelector:addSel]) {
                    ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, addSel, spec, NO);
                }
            }
        } else if (existingPerfSpec && [controller respondsToSelector:sel_registerName("reloadSpecifier:animated:")]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, sel_registerName("reloadSpecifier:animated:"), existingPerfSpec, NO);
        }
    }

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
            class_addMethod(psList, @selector(fuxiGetPerfModeLabel:), (IMP)fuxiGetPerfModeLabel, "@@:@");
            class_addMethod(psList, @selector(fuxiOpenPerfSettings:), (IMP)fuxiOpenPerfSettings, "v@:@");
            hookInstance("PSListController", "viewWillAppear:", (IMP)fuxiViewWillAppear, (IMP *)&gOrigViewWillAppear);
            hookInstance("PSListController", "setPreferenceValue:specifier:", (IMP)fuxiSetPrefVal, (IMP *)&gOrigSetPrefVal);
        }
        hookInstance("PSSpecifier", "performSetterWithValue:", (IMP)fuxiPerformSetter, (IMP *)&gOrigPerformSetter);
        hookInstance("DBSDisplayAndBrightnessSettingsController", "setRaiseToWake:specifier:", (IMP)fuxiSetRaiseToWake, (IMP *)&gOrigSetRaiseToWake);
        hookInstance("DBSSettingsController", "setRaiseToWake:specifier:", (IMP)fuxiSetRaiseToWake, (IMP *)&gOrigSetRaiseToWake);
        /* Hook UIViewController (viewDidAppear/viewDidLayout only — never clobber PSListController viewWillAppear) + UICollectionViewCompositionalLayout for iOS 27 SwiftUI GeneralSettingsUI pane */
        hookInstance("UIViewController", "viewDidAppear:", (IMP)fuxiUIVCViewDidAppear, (IMP *)&gOrigUIVCViewDidAppear);
        hookInstance("UIViewController", "viewDidLayoutSubviews", (IMP)fuxiUIVCViewDidLayout, (IMP *)&gOrigUIVCViewDidLayout);
        hookInstance("UICollectionViewCompositionalLayout", "collectionViewContentSize", (IMP)fuxiCVLContentSize, (IMP *)&gOrigCVLContentSize);
        hookInstance("UICollectionViewCompositionalLayout", "layoutAttributesForElementsInRect:", (IMP)fuxiCVLElementsInRect, (IMP *)&gOrigCVLElementsInRect);
        hookInstance("UICollectionViewCompositionalLayout", "layoutAttributesForItemAtIndexPath:", (IMP)fuxiCVLItemAt, (IMP *)&gOrigCVLItemAt);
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
        /* Restore saved Tap to Wake, Raise to Wake & Performance Settings to kernel on boot */
        fuxiWriteKernelWake("kern.fuxi_ttw", fuxiLoadPref(@"TapToWake", YES) ? 1 : 0);
        fuxiWriteKernelWake("kern.fuxi_rtw", fuxiLoadPref(@"RaiseToWake", YES) ? 1 : 0);
        fuxiWriteKernelInt("kern.fuxi_power_mode", fuxiLoadIntPref(@"PowerMode", 0));
        fuxiWriteKernelWake("kern.fuxi_extreme_thermal", fuxiLoadPref(@"ExtremeThermal", NO) ? 1 : 0);
        fuxiWriteKernelWake("kern.fuxi_extreme_perf", fuxiLoadPref(@"ExtremePerf", NO) ? 1 : 0);
        fuxiStartSpringBoardChargeMonitor();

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
