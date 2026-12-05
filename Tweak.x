// SpotifyCarPlayProbe — written against Spotify 9.2.0 (920002054), iOS 16.x rootless.
// UNTESTED: not compiled or run on a device when written.
//
// Default build: logs every iOS-version gate that FAILS inside Spotify's own code,
// plus CarPlay scene lifecycle and whether the iOS 26 CarPlay row-element classes exist.
// `make SPOOF=1`: additionally makes iOS <= 26.x checks made from Spotify's own code
// pass while a CarPlay scene is connected.
//
// Log file: <Spotify data container>/tmp/carplay_probe.log   (also NSLog, tag [CPProbe])

#import <UIKit/UIKit.h>
#import <CarPlay/CarPlay.h>
#import <dlfcn.h>
#import <string.h>
#import <os/lock.h>
#import <substrate.h>
#if __has_include(<ptrauth.h>)
#import <ptrauth.h>
#endif

#ifndef SPOOF
#define SPOOF 0
#endif

// dyld packs versions as major<<16 | minor<<8 | patch
#define IOS26_MAX        0x001AFFFFu   // 26.255.255
#define PLATFORM_IOS_VAL 2u

typedef struct { uint32_t platform; uint32_t version; } probe_build_version_t;

static volatile BOOL gCarPlayConnected = NO;
static NSString *gLogPath = nil;
static NSMutableSet<NSString *> *gSeen = nil;
static os_unfair_lock gSeenLock = OS_UNFAIR_LOCK_INIT;
static __thread BOOL tInHook = NO;   // re-entrancy guard (logging itself does availability checks)

typedef struct { BOOL inApp; char image[64]; uintptr_t offset; } CallerInfo;

static inline void *StripPtr(void *p) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(p, ptrauth_key_return_address);
#else
    return p;
#endif
}

static CallerInfo Describe(void *addr) {
    CallerInfo ci = { NO, "?", 0 };
    Dl_info info;
    if (addr && dladdr(addr, &info) && info.dli_fname) {
        // "Inside the app bundle" = any image living under *.app/ (main binary + bundled frameworks)
        ci.inApp = (strstr(info.dli_fname, ".app/") != NULL);
        const char *base = strrchr(info.dli_fname, '/');
        strlcpy(ci.image, base ? base + 1 : info.dli_fname, sizeof ci.image);
        ci.offset = (uintptr_t)addr - (uintptr_t)info.dli_fbase;
    }
    return ci;
}

static void Log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[CPProbe] %@", msg);
    NSString *line = [NSString stringWithFormat:@"%.3f %@\n", [NSDate timeIntervalSinceReferenceDate], msg];
    @synchronized (gSeen) {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
        if (!fh) { [line writeToFile:gLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil]; return; }
        @try { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; } @catch (...) {}
        [fh closeFile];
    }
}

static BOOL FirstTimeSeeing(NSString *key) {
    os_unfair_lock_lock(&gSeenLock);
    BOOL isNew = ![gSeen containsObject:key];
    if (isNew) [gSeen addObject:key];
    os_unfair_lock_unlock(&gSeenLock);
    return isNew;
}

static BOOL ShouldSpoofCaller(void *ret) {
#if SPOOF
    if (!gCarPlayConnected || tInHook) return NO;
    return Describe(ret).inApp;
#else
    return NO;
#endif
}

// ---- Compiled @available / #available checks -------------------------------------------
static bool (*orig_avc)(uint32_t, probe_build_version_t *);

static bool hook_avc(uint32_t count, probe_build_version_t *versions) {
    void *ret = StripPtr(__builtin_return_address(0));
    bool real = orig_avc(count, versions);
    if (tInHook || real) return real;       // only failing gates are interesting
    tInHook = YES;

    bool result = real;
    CallerInfo ci = Describe(ret);
    if (ci.inApp) {
        uint32_t req = 0;
        for (uint32_t i = 0; i < count; i++)
            if (versions[i].platform == PLATFORM_IOS_VAL && versions[i].version > req) req = versions[i].version;

        if (req) {
            BOOL spoof = (SPOOF && gCarPlayConnected && req <= IOS26_MAX);
            NSString *key = [NSString stringWithFormat:@"%s+%lx/%x/%d", ci.image, (unsigned long)ci.offset, req, spoof];
            if (FirstTimeSeeing(key)) {
                Log(@"avc FAIL need iOS %u.%u.%u  caller=%s+0x%lx  carplay=%d  spoofed=%d",
                    req >> 16, (req >> 8) & 0xff, req & 0xff,
                    ci.image, (unsigned long)ci.offset, (int)gCarPlayConnected, (int)spoof);
            }
            if (spoof) result = true;
        }
    }
    tInHook = NO;
    return result;
}

// ---- ObjC version getters ---------------------------------------------------------------
%hook NSProcessInfo
- (NSOperatingSystemVersion)operatingSystemVersion {
    NSOperatingSystemVersion v = %orig;
    if (ShouldSpoofCaller(StripPtr(__builtin_return_address(0)))) {
        v.majorVersion = 26; v.minorVersion = 0; v.patchVersion = 0;
    }
    return v;
}
- (BOOL)isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion)version {
    BOOL r = %orig;
    if (!r && version.majorVersion <= 26 && ShouldSpoofCaller(StripPtr(__builtin_return_address(0)))) return YES;
    return r;
}
%end

%hook UIDevice
- (NSString *)systemVersion {
    if (ShouldSpoofCaller(StripPtr(__builtin_return_address(0)))) return @"26.0";
    return %orig;
}
%end

// ---- CarPlay lifecycle + what the OS actually offers ------------------------------------
static void ReportCarPlayClasses(void) {
    const char *names[] = {
        "CPListImageRowItemRowElement", "CPListImageRowItemCondensedElement",
        "CPListImageRowItemGridElement", "CPListImageRowItemCardElement",
        "CPListImageRowItemImageGridElement"
    };
    for (size_t i = 0; i < sizeof names / sizeof *names; i++)
        Log(@"class %s present=%d", names[i], NSClassFromString(@(names[i])) != nil);
}

%ctor {
    @autoreleasepool {
        gSeen = [NSMutableSet set];
        gLogPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"carplay_probe.log"];
        %init;

        void *sym = dlsym(RTLD_DEFAULT, "_availability_version_check");
        if (sym) MSHookFunction(sym, (void *)hook_avc, (void **)&orig_avc);
        Log(@"loaded SPOOF=%d avc_hooked=%d os=%@", SPOOF, sym != NULL, UIDevice.currentDevice.systemVersion);

        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        Class cpScene = NSClassFromString(@"CPTemplateApplicationScene");
        [nc addObserverForName:UISceneWillConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            if (cpScene && [n.object isKindOfClass:cpScene]) {
                gCarPlayConnected = YES;
                Log(@"CarPlay scene WILL CONNECT");
                ReportCarPlayClasses();
            }
        }];
        [nc addObserverForName:UISceneDidDisconnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            if (cpScene && [n.object isKindOfClass:cpScene]) {
                gCarPlayConnected = NO;
                Log(@"CarPlay scene DISCONNECTED");
            }
        }];
    }
}
