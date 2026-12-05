// SpotifyCarPlayProbe 0.0.7 — diagnostic-only, iOS 16+.
// All original availability answers, template arguments and completion handlers
// are preserved. No feature flags, layouts, vehicle limits or OS versions change.
// New log: <Spotify data container>/tmp/carplay_probe_v7.log
#import <UIKit/UIKit.h>
#import <CarPlay/CarPlay.h>
#import <dlfcn.h>
#import <string.h>
#import <execinfo.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <substrate.h>
#import <unistd.h>
#import <pthread.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "RendererTelemetry.h"
#if __has_include(<ptrauth.h>)
#import <ptrauth.h>
#endif

// Logos emits forward declarations for all hooks before their implementations.
// Define the block type up front so it is in scope for those declarations.
typedef void (^ProbeCompletion)(BOOL, NSError *);

#define IOS_PLATFORM 2u
#define PROBE_VERSION @"0.0.7"
#define MAX_UNIQUE_GATES 1500u
#define MAX_LOG_EVENTS 2500u

typedef struct { uint32_t platform; uint32_t version; } probe_build_version_t;
typedef struct { BOOL inApp; char image[96]; uintptr_t offset; } CallerInfo;

// State packs the session number in high bits and phase in the low two bits:
// 0 = before first connection, 1 = connected, 2 = disconnected.
static atomic_uint gState = 0;
static atomic_uint gLogEvents = 0;
static NSString *gLogPath;
static NSObject *gLogLock;
static NSMutableSet<NSString *> *gSeen;
static os_unfair_lock gSeenLock = OS_UNFAIR_LOCK_INIT;
static BOOL gGateLimitReported = NO;
static __thread BOOL tDiagnostic = NO;
static NSMapTable<CPTemplate *, NSNumber *> *gTemplateIDs;
static NSUInteger gNextTemplateID = 0;

// Only accessed on the main thread. A weak controller reference does not extend
// the lifetime of a CarPlay session.
static __weak CPInterfaceController *gController;
static NSTimer *gSnapshotTimer;
static NSString *gLastVisible;

static inline uint32_t State(void) {
    return atomic_load_explicit(&gState, memory_order_relaxed);
}

static const char *Phase(uint32_t state) {
    switch (state & 3u) {
        case 1: return "connected";
        case 2: return "disconnected";
        default: return "before";
    }
}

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
        ci.inApp = (strstr(info.dli_fname, ".app/") != NULL);
        const char *base = strrchr(info.dli_fname, '/');
        strlcpy(ci.image, base ? base + 1 : info.dli_fname, sizeof ci.image);
        ci.offset = (uintptr_t)addr - (uintptr_t)info.dli_fbase;
    }
    return ci;
}

// Skip this helper and the hook frame; retain callers above the hook.
// We retain image-relative offsets, not raw process addresses.
__attribute__((noinline)) static NSString *BacktraceChain(void) {
    void *frames[12];
    int n = backtrace(frames, 12);
    NSMutableString *chain = [NSMutableString string];
    for (int i = 2; i < n && i < 9; i++) {
        CallerInfo f = Describe(StripPtr(frames[i]));
        [chain appendFormat:@" <- %s+0x%lx", f.image, (unsigned long)f.offset];
    }
    return chain;
}

// Capture a slightly deeper stack for actual template requests and mutations.
// The first explicit caller is independently captured by the hook itself.
__attribute__((noinline)) static NSString *TemplateBacktrace(void) {
    void *frames[18];
    int n = backtrace(frames, 18);
    NSMutableString *chain = [NSMutableString string];
    for (int i = 2; i < n && i < 15; i++) {
        CallerInfo f = Describe(StripPtr(frames[i]));
        [chain appendFormat:@" <- %s+0x%lx", f.image, (unsigned long)f.offset];
    }
    return chain;
}

static void LogAt(uint32_t state, NSString *fmt, ...) NS_FORMAT_FUNCTION(2,3);
static void LogAt(uint32_t state, NSString *fmt, ...) {
    unsigned event = atomic_fetch_add_explicit(&gLogEvents, 1, memory_order_relaxed);
    if (event > MAX_LOG_EVENTS) return;
    BOOL wasDiagnostic = tDiagnostic;
    tDiagnostic = YES;
    @try {
        NSString *msg;
        if (event == MAX_LOG_EVENTS) {
            msg = @"LIMIT reached: further records suppressed for this process";
        } else {
            va_list ap; va_start(ap, fmt);
            msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
            va_end(ap);
        }
        uint64_t tid = 0;
        pthread_threadid_np(NULL, &tid);
        NSString *line = [NSString stringWithFormat:
            @"%.3f pid=%d seq=%u session=%u phase=%s carplay=%d tid=%llu %@\n",
            [NSDate timeIntervalSinceReferenceDate], getpid(), event + 1u,
            state >> 2, Phase(state), (state & 3u) == 1u,
            (unsigned long long)tid, msg];
        // Do not allow diagnostic file errors to disrupt Spotify.
        @synchronized (gLogLock) {
            NSLog(@"[CPProbeV7] %@", line);
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
            if (!fh) {
                [line writeToFile:gLogPath atomically:NO encoding:NSUTF8StringEncoding error:NULL];
            } else {
                @try {
                    [fh seekToEndOfFile];
                    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                } @finally {
                    [fh closeFile];
                }
            }
        }
    } @catch (NSException *exception) {
        // Intentionally do not log exception messages: they can contain app data.
    } @finally {
        tDiagnostic = wasDiagnostic;
    }
}

static BOOL FirstGate(NSString *key, uint32_t state) {
    BOOL fresh = NO, reportLimit = NO;
    os_unfair_lock_lock(&gSeenLock);
    @try {
        if ([gSeen count] < MAX_UNIQUE_GATES) {
            fresh = ![gSeen containsObject:key];
            if (fresh) [gSeen addObject:key];
        } else if (!gGateLimitReported) {
            gGateLimitReported = YES;
            reportLimit = YES;
        }
    } @finally {
        os_unfair_lock_unlock(&gSeenLock);
    }
    if (reportLimit) LogAt(state, @"GATE_LIMIT reached");
    return fresh;
}

static void ReportGate(NSString *kind, uint32_t state, uint32_t req,
                       CallerInfo caller, NSString *chain) {
    // Including session AND phase fixes the old cross-connection deduplication.
    NSString *key = [NSString stringWithFormat:@"%u/%@/%x/%s/%lx/%@",
        state, kind, req, caller.image, (unsigned long)caller.offset, chain];
    if (!FirstGate(key, state)) return;
    LogAt(state, @"GATE %@ need=%u.%u.%u caller=%s+0x%lx site%@",
        kind, req >> 16, (req >> 8) & 0xff, req & 0xff,
        caller.image, (unsigned long)caller.offset, chain);
}

static bool (*orig_avc)(uint32_t, probe_build_version_t *);
static bool hook_avc(uint32_t count, probe_build_version_t *versions) {
    void *ret = StripPtr(__builtin_return_address(0));
    bool real = orig_avc(count, versions);
    if (tDiagnostic || real || !versions || count > 64) return real;
    tDiagnostic = YES;
    @try {
        CallerInfo caller = Describe(ret);
        if (caller.inApp) {
            uint32_t req = 0;
            for (uint32_t i = 0; i < count; i++) {
                if (versions[i].platform == IOS_PLATFORM && versions[i].version > req)
                    req = versions[i].version;
            }
            if (req) ReportGate(@"compiled", State(), req, caller, BacktraceChain());
        }
    } @catch (NSException *exception) {
    } @finally {
        tDiagnostic = NO;
    }
    return real;
}

// Direct version reads are not necessarily availability checks. Record them
// separately, preserving the actual return value.
static void ReportVersionRead(NSString *kind, void *ret) {
    if (tDiagnostic) return;
    tDiagnostic = YES;
    @try {
        CallerInfo caller = Describe(ret);
        if (caller.inApp) {
            uint32_t state = State();
            NSString *chain = BacktraceChain();
            NSString *key = [NSString stringWithFormat:@"%u/read/%@/%s/%lx/%@",
                state, kind, caller.image, (unsigned long)caller.offset, chain];
            if (FirstGate(key, state))
                LogAt(state, @"VERSION_READ %@ caller=%s+0x%lx site%@",
                    kind, caller.image, (unsigned long)caller.offset, chain);
        }
    } @catch (NSException *exception) {
    } @finally {
        tDiagnostic = NO;
    }
}

// Log Objective-C availability checks as well; all return values remain original.
%hook NSProcessInfo
- (NSOperatingSystemVersion)operatingSystemVersion {
    void *ret = StripPtr(__builtin_return_address(0));
    NSOperatingSystemVersion real = %orig;
    ReportVersionRead(@"NSProcessInfo.operatingSystemVersion", ret);
    return real;
}
- (BOOL)isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion)version {
    void *ret = StripPtr(__builtin_return_address(0));
    BOOL real = %orig;
    if (!real && !tDiagnostic &&
        version.majorVersion >= 0 && version.majorVersion <= 255 &&
        version.minorVersion >= 0 && version.minorVersion <= 255 &&
        version.patchVersion >= 0 && version.patchVersion <= 255) {
        tDiagnostic = YES;
        @try {
            CallerInfo caller = Describe(ret);
            if (caller.inApp) {
                uint32_t req = ((uint32_t)version.majorVersion << 16) |
                    ((uint32_t)version.minorVersion << 8) | (uint32_t)version.patchVersion;
                ReportGate(@"objc", State(), req, caller, BacktraceChain());
            }
        } @catch (NSException *exception) {
        } @finally {
            tDiagnostic = NO;
        }
    }
    return real;
}
%end

%hook UIDevice
- (NSString *)systemVersion {
    void *ret = StripPtr(__builtin_return_address(0));
    NSString *real = %orig;
    ReportVersionRead(@"UIDevice.systemVersion", ret);
    return real;
}
%end

// Only emit known generic navigation names. Never log playlist, artist,
// track, search query, account or other arbitrary title strings.
static NSString *SafeRole(CPTemplate *tpl) {
    if (!tpl) return @"none";
    NSString *candidate = tpl.tabTitle;
    if (!candidate.length && [tpl isKindOfClass:[CPListTemplate class]])
        candidate = ((CPListTemplate *)tpl).title;
    NSArray<NSString *> *known = @[@"home", @"search", @"library", @"your library",
        @"browse", @"now playing", @"recently played", @"playlists", @"albums",
        @"artists", @"podcasts", @"queue", @"jam", @"made for you"];
    NSString *normalized = [candidate lowercaseString];
    for (NSString *name in known) if ([normalized isEqualToString:name]) return name;
    if ([tpl isKindOfClass:[CPNowPlayingTemplate class]]) return @"now playing";
    return @"other";
}

static NSUInteger TemplateID(CPTemplate *tpl) {
    if (!tpl) return 0;
    @synchronized (gTemplateIDs) {
        NSNumber *existing = [gTemplateIDs objectForKey:tpl];
        if (existing) return existing.unsignedIntegerValue;
        NSNumber *newID = @(++gNextTemplateID);
        [gTemplateIDs setObject:newID forKey:tpl];
        return newID.unsignedIntegerValue;
    }
}

static NSString *TemplateBrief(CPTemplate *tpl) {
    if (!tpl) return @"none";
    return [NSString stringWithFormat:@"T%lu:%@:%@",
        (unsigned long)TemplateID(tpl), NSStringFromClass([tpl class]), SafeRole(tpl)];
}

static NSString *ClassCounts(NSDictionary<NSString *, NSNumber *> *counts) {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *name in [[counts allKeys] sortedArrayUsingSelector:@selector(compare:)])
        [parts addObject:[NSString stringWithFormat:@"%@=%@", name, counts[name]]];
    return parts.count ? [parts componentsJoinedByString:@","] : @"none";
}

// Public legacy row APIs are read only if the runtime implements the selector.
// Only counts are retained: never log image titles, contents, or image bytes.
static NSInteger ArrayCountForSelector(id item, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (![item respondsToSelector:sel]) return -1;
    id value = ((id (*)(id, SEL))objc_msgSend)(item, sel);
    if (!value) return 0;
    return [value isKindOfClass:[NSArray class]] ? (NSInteger)[value count] : -1;
}

// Record the actual shape of the template after CarPlay has accepted it.
// Only structural metadata is inspected; no item descriptions or artwork bytes are logged.
static NSString *ListShape(CPListTemplate *tpl) {
    NSArray<CPListSection *> *sections = tpl.sections;
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *sectionShapes = [NSMutableArray array];
    NSMutableArray<NSString *> *rowShapes = [NSMutableArray array];
    NSUInteger scanned = 0, allItems = 0, idx = 0;
    for (CPListSection *section in sections) {
        NSArray *items = section.items;
        allItems += items.count;
        NSMutableDictionary<NSString *, NSNumber *> *local = [NSMutableDictionary dictionary];
        NSUInteger itemIndex = 0;
        for (id item in items) {
            if (scanned >= 160) break;
            NSString *name = NSStringFromClass([item class]);
            counts[name] = @([counts[name] unsignedIntegerValue] + 1);
            local[name] = @([local[name] unsignedIntegerValue] + 1);
            if ([item isKindOfClass:[CPListImageRowItem class]] && rowShapes.count < 12) {
                NSInteger images = ArrayCountForSelector(item, @"gridImages");
                NSInteger titles = ArrayCountForSelector(item, @"imageTitles");
                [rowShapes addObject:[NSString stringWithFormat:@"%lu.%lu:images=%ld,titles=%ld",
                    (unsigned long)idx, (unsigned long)itemIndex, (long)images, (long)titles]];
            }
            itemIndex++;
            scanned++;
        }
        if (idx < 12) {
            [sectionShapes addObject:[NSString stringWithFormat:@"%lu:%lu{%@}",
                (unsigned long)idx, (unsigned long)items.count, ClassCounts(local)]];
        }
        idx++;
    }
    return [NSString stringWithFormat:
        @"sections=%lu items=%lu scanned=%lu classes={%@} section_shape=[%@] legacy_rows=[%@]%@",
        (unsigned long)sections.count, (unsigned long)allItems,
        (unsigned long)scanned, ClassCounts(counts),
        [sectionShapes componentsJoinedByString:@";"],
        [rowShapes componentsJoinedByString:@";"],
        sections.count > 12 || allItems > scanned ? @" truncated" : @""];
}

static void DescribeTemplate(uint32_t state, NSString *event, CPTemplate *tpl, BOOL children) {
    if (!tpl) {
        LogAt(state, @"TEMPLATE %@ none", event);
        return;
    }
    if ([tpl isKindOfClass:[CPListTemplate class]]) {
        LogAt(state, @"TEMPLATE %@ %@ %@", event, TemplateBrief(tpl),
            ListShape((CPListTemplate *)tpl));
    } else if ([tpl isKindOfClass:[CPTabBarTemplate class]]) {
        CPTabBarTemplate *tab = (CPTabBarTemplate *)tpl;
        NSArray<CPTemplate *> *templates = tab.templates;
        NSMutableArray *parts = [NSMutableArray array];
        for (CPTemplate *child in templates) {
            if (parts.count >= 12) break;
            [parts addObject:TemplateBrief(child)];
        }
        LogAt(state, @"TEMPLATE %@ %@ tabs=%lu selected=%@ children=[%@]",
            event, TemplateBrief(tpl), (unsigned long)templates.count,
            TemplateBrief(tab.selectedTemplate), [parts componentsJoinedByString:@";"]);
        if (children) {
            NSUInteger n = 0;
            for (CPTemplate *child in templates) {
                if (n++ >= 12) break;
                DescribeTemplate(state, @"tab-child", child, NO);
            }
        }
    } else {
        LogAt(state, @"TEMPLATE %@ %@", event, TemplateBrief(tpl));
    }
}

// CarPlay APIs are main-thread UI APIs. Skip any unexpected off-main event
// rather than reading live UI objects from an arbitrary queue.
__attribute__((noinline)) static void TraceTemplate(NSString *event, CPTemplate *tpl,
                                                   BOOL children, void *ret) {
    if (tDiagnostic || ![NSThread isMainThread]) return;
    tDiagnostic = YES;
    @try {
        uint32_t state = State();
        CallerInfo caller = Describe(ret);
        LogAt(state, @"TEMPLATE_SITE %@ T%lu caller=%s+0x%lx site%@",
            event, (unsigned long)TemplateID(tpl),
            caller.image, (unsigned long)caller.offset, TemplateBacktrace());
        DescribeTemplate(state, event, tpl, children);
    } @catch (NSException *exception) {
        LogAt(State(), @"TEMPLATE %@ snapshot unavailable", event);
    } @finally {
        tDiagnostic = NO;
    }
}

static void RememberController(CPInterfaceController *controller) {
    if ([NSThread isMainThread]) gController = controller;
}

// Monitor only identity changes, twice per second WHILE connected. This captures
// user-driven tab selections and pop/dismiss events without intercepting delegates.
static void SnapshotVisible(void) {
    uint32_t state = State();
    if ((state & 3u) != 1u || tDiagnostic || ![NSThread isMainThread]) return;
    CPInterfaceController *controller = gController;
    if (!controller) return;
    tDiagnostic = YES;
    @try {
        CPTemplate *root = controller.rootTemplate;
        CPTemplate *top = controller.topTemplate;
        CPTemplate *presented = controller.presentedTemplate;
        CPTemplate *selected = nil;
        if ([root isKindOfClass:[CPTabBarTemplate class]])
            selected = ((CPTabBarTemplate *)root).selectedTemplate;
        NSString *identity = [NSString stringWithFormat:@"%lu/%lu/%lu/%lu",
            (unsigned long)TemplateID(root), (unsigned long)TemplateID(top),
            (unsigned long)TemplateID(selected), (unsigned long)TemplateID(presented)];
        if (![gLastVisible isEqualToString:identity]) {
            gLastVisible = identity;
            LogAt(state, @"VISIBLE root=%@ top=%@ selected=%@ modal=%@",
                TemplateBrief(root), TemplateBrief(top), TemplateBrief(selected),
                TemplateBrief(presented));
            CPTemplate *visible = presented ?: (top == root && selected ? selected : (top ?: selected ?: root));
            if (visible) DescribeTemplate(state, @"visible", visible, NO);
        }
    } @catch (NSException *exception) {
        // A transient scene or controller may not be ready; try at the next tick.
    } @finally {
        tDiagnostic = NO;
    }
}

%hook CPInterfaceController
- (void)setRootTemplate:(CPTemplate *)rootTemplate animated:(BOOL)animated
             completion:(ProbeCompletion)completion {
    void *ret = StripPtr(__builtin_return_address(0));
    RememberController(self);
    TraceTemplate(@"set-root-request", rootTemplate, YES, ret);
    %orig;
}
- (void)pushTemplate:(CPTemplate *)template animated:(BOOL)animated
          completion:(ProbeCompletion)completion {
    void *ret = StripPtr(__builtin_return_address(0));
    RememberController(self);
    TraceTemplate(@"push-request", template, YES, ret);
    %orig;
}
- (void)presentTemplate:(CPTemplate *)template animated:(BOOL)animated
             completion:(ProbeCompletion)completion {
    void *ret = StripPtr(__builtin_return_address(0));
    RememberController(self);
    TraceTemplate(@"present-request", template, YES, ret);
    %orig;
}
- (void)setRootTemplate:(CPTemplate *)rootTemplate animated:(BOOL)animated {
    void *ret = StripPtr(__builtin_return_address(0));
    RememberController(self);
    TraceTemplate(@"set-root-legacy-request", rootTemplate, YES, ret);
    %orig;
}
- (void)pushTemplate:(CPTemplate *)template animated:(BOOL)animated {
    void *ret = StripPtr(__builtin_return_address(0));
    RememberController(self);
    TraceTemplate(@"push-legacy-request", template, YES, ret);
    %orig;
}
%end

%hook CPListTemplate
- (void)updateSections:(NSArray<CPListSection *> *)sections {
    void *ret = StripPtr(__builtin_return_address(0));
    %orig;
    TraceTemplate(@"sections-updated", self, NO, ret);
}
%end

%hook CPTabBarTemplate
- (void)updateTemplates:(NSArray<CPTemplate *> *)templates {
    void *ret = StripPtr(__builtin_return_address(0));
    %orig;
    TraceTemplate(@"tabs-updated", self, YES, ret);
}
%end

static void ReportCarPlayClasses(uint32_t state) {
    const char *names[] = {
        "CPListImageRowItemRowElement", "CPListImageRowItemCondensedElement",
        "CPListImageRowItemGridElement", "CPListImageRowItemCardElement",
        "CPListImageRowItemImageGridElement"
    };
    for (size_t i = 0; i < sizeof names / sizeof *names; i++)
        LogAt(state, @"CLASS %s present=%d", names[i], NSClassFromString(@(names[i])) != nil);

    Class rowClass = NSClassFromString(@"CPListImageRowItem");
    const char *selectors[] = {
        "initWithText:images:", "initWithText:images:imageTitles:",
        "gridImages", "imageTitles", "updateImages:",
        "initWithText:elements:allowsMultipleLines:", "elements",
        "allowsMultipleLines", "updateElements:"
    };
    for (size_t i = 0; i < sizeof selectors / sizeof *selectors; i++) {
        SEL sel = NSSelectorFromString(@(selectors[i]));
        BOOL present = rowClass && class_getInstanceMethod(rowClass, sel) != NULL;
        LogAt(state, @"API CPListImageRowItem %s present=%d", selectors[i], present);
    }
}

// Read the compact diagnostic sample without touching the renderer's files.
static CPRStateChannel gReadSampleChannel,gReadPathChannel;
static uint64_t gLastSampleSequence,gLastPathSequence;
static BOOL gSampleReadFailureLogged,gPathReadFailureLogged;

static void ReadRendererSample(void) {
    @synchronized (gLogLock) {
        uint64_t first=0,last=0,meta=0,window=0,signature=0,tree=0;
        BOOL ok=CPRPrepare(&gReadSampleChannel,NO)
            && CPRGet(&gReadSampleChannel,CPR_SEQ,&first)
            && CPRGet(&gReadSampleChannel,CPR_META,&meta)
            && CPRGet(&gReadSampleChannel,CPR_WINDOW,&window)
            && CPRGet(&gReadSampleChannel,CPR_SIGNATURE,&signature)
            && CPRGet(&gReadSampleChannel,CPR_STRUCTURE,&tree)
            && CPRGet(&gReadSampleChannel,CPR_SEQ,&last);
        if (!ok) {
            if (!gSampleReadFailureLogged) {
                gSampleReadFailureLogged=YES;
                LogAt(State(),@"RENDERER_TELEMETRY read-failed status=%u",gReadSampleChannel.status);
            }
            return;
        }
        if (!first || (first&1u) || first!=last || first==gLastSampleSequence) return;
        gLastSampleSequence=first;
        LogAt(State(),@"RENDERER_SAMPLE host_pid=%u sample=%u windows=%u visible=%u views=%u hidden=%u walk_ms=%.2f style=%@ forced=%u truncated=%u tree_changed=%u style_changed=%u layout_changed=%u saved=%u window=%ux%u signature=%016llx tree=%016llx",
            (unsigned)(first>>32),(unsigned)((first&UINT32_MAX)>>1),
            (unsigned)(meta&63u),(unsigned)((meta>>6)&15u),
            (unsigned)((meta>>10)&255u),(unsigned)((meta>>18)&255u),
            (double)((meta>>26)&4095u)/100.0,CPRStyleName((meta>>38)&3u),
            (unsigned)((meta>>40)&1u),(unsigned)((meta>>41)&1u),
            (unsigned)((meta>>42)&1u),(unsigned)((meta>>43)&1u),
            (unsigned)((meta>>44)&1u),(unsigned)((meta>>45)&1u),
            (unsigned)(window&65535u),(unsigned)((window>>16)&65535u),
            (unsigned long long)signature,(unsigned long long)tree);
    }
}

static void ReadRendererPath(void) {
    @synchronized (gLogLock) {
        uint64_t first=0,last=0,length=0;
        BOOL ok=CPRPrepare(&gReadPathChannel,YES)
            && CPRGet(&gReadPathChannel,CPR_PATH_SEQ,&first)
            && CPRGet(&gReadPathChannel,CPR_PATH_LENGTH,&length);
        if (ok && (!first || (first&1u) || first==gLastPathSequence)) return;
        uint8_t buffer[CPR_PATH_WORDS*8]={0};
        if (ok && length>0 && length<=sizeof buffer) {
            for (size_t i=0; ok && i*8<length; ++i) {
                uint64_t word=0;
                ok=CPRGet(&gReadPathChannel,CPR_PATH_FIRST_WORD+i,&word);
                for (size_t j=0; ok && j<8 && i*8+j<length; ++j)
                    buffer[i*8+j]=(uint8_t)(word>>(j*8));
            }
            ok=ok && CPRGet(&gReadPathChannel,CPR_PATH_SEQ,&last);
        } else ok=NO;
        if (!ok) {
            if (!gPathReadFailureLogged) {
                gPathReadFailureLogged=YES;
                LogAt(State(),@"RENDERER_PATH read-failed status=%u",gReadPathChannel.status);
            }
            return;
        }
        if (first!=last || (last&1u)) return;
        NSString *path=[[NSString alloc] initWithBytes:buffer length:(NSUInteger)length
                                             encoding:NSUTF8StringEncoding];
        if (path.length && [path hasPrefix:@"/"] &&
            [path.lastPathComponent isEqualToString:@"carplay_renderer_probe_v7.log"] &&
            [path rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location==NSNotFound) {
            gLastPathSequence=first;
            LogAt(State(),@"RENDERER_PATH %@",path);
        }
    }
}

// Receive only fixed, non-content status notifications from the renderer.
// This is a fallback channel if its own cache file cannot be read by NewTerm.
static void RendererSignal(CFNotificationCenterRef center, void *observer,
                           CFStringRef name, const void *object, CFDictionaryRef info) {
    if (!name) return;
    if (CFEqual(name,CPR_SAMPLE_READY)) { ReadRendererSample(); return; }
    if (CFEqual(name,CPR_PATH_READY)) { ReadRendererPath(); return; }
    NSString *kind = nil;
    if (CFEqual(name,CPR_SAMPLE_FAILED)) kind=@"renderer-sample-publish-failed";
    else if (CFEqual(name,CPR_PATH_FAILED)) kind=@"renderer-path-publish-failed";
    else if (CFEqual(name,CPR_LOADED)) kind=@"renderer-loaded";
    else if (CFEqual(name,CPR_REQUEST)) kind=@"renderer-request-received";
    else if (CFEqual(name,CPR_SAVED)) kind=@"renderer-report-saved";
    else if (CFEqual(name,CPR_FAILED)) kind=@"renderer-report-failed";
    else if (CFEqual(name,CPR_CHANGED)) kind=@"renderer-layout-changed";
    else if (CFEqual(name,CP26_CAPTURE) || CFEqual(name,CP26_CAPTURE_RETRY)) kind=@"carplay26-capture-requested";
    else if (CFEqual(name,CP26_SAVED)) kind=@"carplay26-capture-saved";
    if (kind) LogAt(State(), @"RENDERER_SIGNAL %@",kind);
}

static void RegisterRendererSignals(void) {
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFStringRef names[] = {CPR_LOADED, CPR_REQUEST, CPR_SAVED, CPR_FAILED,
                            CPR_CHANGED, CP26_CAPTURE, CP26_CAPTURE_RETRY, CP26_SAVED,
                            CPR_SAMPLE_READY, CPR_SAMPLE_FAILED, CPR_PATH_READY, CPR_PATH_FAILED};
    for (size_t i=0; i<sizeof names/sizeof *names; ++i)
        CFNotificationCenterAddObserver(center,NULL,RendererSignal,names[i],NULL,
                                         CFNotificationSuspensionBehaviorDeliverImmediately);
}

%ctor {
    @autoreleasepool {
        gSeen = [NSMutableSet set];
        gLogLock = [NSObject new];
        gTemplateIDs = [[NSMapTable alloc]
            initWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
            valueOptions:NSPointerFunctionsStrongMemory capacity:32];
        gLogPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"carplay_probe_v7.log"];
        %init;
        RegisterRendererSignals();
        void *sym = dlsym(RTLD_DEFAULT, "_availability_version_check");
        if (sym) MSHookFunction(sym, (void *)hook_avc, (void **)&orig_avc);
        tDiagnostic = YES;
        LogAt(State(), @"LOADED version=%@ diagnostic-only=1 SPOOF=0 avc_hooked=%d os=%@ spotify=%@ build=%@",
            PROBE_VERSION, orig_avc != NULL, UIDevice.currentDevice.systemVersion,
            [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
            [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"]);
        tDiagnostic = NO;
        CPRPost(CPR_QUERY);

        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        Class cpScene = NSClassFromString(@"CPTemplateApplicationScene");
        [nc addObserverForName:UISceneWillConnectNotification object:nil
                         queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            if (!cpScene || ![n.object isKindOfClass:cpScene]) return;
            uint32_t next = (((State() >> 2) + 1u) << 2) | 1u;
            atomic_store_explicit(&gState, next, memory_order_relaxed);
            BOOL wasDiagnostic = tDiagnostic;
            tDiagnostic = YES;
            @try {
                LogAt(next, @"SCENE WILL CONNECT");
                ReportCarPlayClasses(next);
                CPRPost(CPR_QUERY);
                CPInterfaceController *controller = ((CPTemplateApplicationScene *)n.object).interfaceController;
                if (controller) gController = controller;
                gLastVisible = nil;
                [gSnapshotTimer invalidate];
                gSnapshotTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
                    SnapshotVisible();
                }];
                [[NSRunLoop mainRunLoop] addTimer:gSnapshotTimer forMode:NSRunLoopCommonModes];
            } @catch (NSException *exception) {
                LogAt(next, @"SCENE snapshot setup unavailable");
            } @finally {
                tDiagnostic = wasDiagnostic;
            }
        }];
        [nc addObserverForName:UISceneDidDisconnectNotification object:nil
                         queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            if (!cpScene || ![n.object isKindOfClass:cpScene]) return;
            uint32_t next = (State() & ~3u) | 2u;
            atomic_store_explicit(&gState, next, memory_order_relaxed);
            [gSnapshotTimer invalidate];
            gSnapshotTimer = nil;
            gController = nil;
            gLastVisible = nil;
            LogAt(next, @"SCENE DISCONNECTED");
        }];
    }
}
