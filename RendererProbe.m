// Independent read-only renderer diagnostics for CarPlayTemplateUIHost.
// No UIKit hooks, overlay, styling changes, input interception or OS spoofing.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <stdint.h>
#import <unistd.h>
#import "RendererTelemetry.h"

#define MAX_NODES 240u
#define MAX_DEPTH 14u
#define MAX_EVENTS 600u
#define MAX_TICKS 1200u
#define FILE_NAME @"carplay_renderer_probe_v7.log"

static NSString *gPath;
static NSTimer *gTimer;
static NSString *gPreviousSignature;
static uint64_t gPreviousTree;
static NSUInteger gPreviousStyle;
static BOOL gHavePrevious;
static CPRStateChannel gSampleChannel, gPathChannel;
static uint32_t gSampleSequence, gPathSequence;
static BOOL gSampleFailureReported, gPathFailureReported;
static NSUInteger gEvents, gTicks;
static BOOL gWriting, gReportedLimit;
static double gLastChanged;

static NSString *CPRendererDescribeRect(CGRect r) {
    if (CGRectIsNull(r) || CGRectIsInfinite(r)) return @"invalid";
    return [NSString stringWithFormat:@"%.0f,%.0f,%.0f,%.0f",
            r.origin.x,r.origin.y,r.size.width,r.size.height];
}

static NSString *CPRendererDescribeStyle(UIUserInterfaceStyle s) {
    switch (s) {
        case UIUserInterfaceStyleDark: return @"dark";
        case UIUserInterfaceStyleLight: return @"light";
        default: return @"unspecified";
    }
}

// Append to a normal user-owned cache/temp file, subject to the host's existing
// sandbox permissions. Do not change permissions or attempt to escape sandbox.
static BOOL Append(NSString *path, NSData *data) {
    if (!path.length) return NO;
    @try {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            // If an existing file cannot be opened, don't overwrite it.
            if ([[NSFileManager defaultManager] fileExistsAtPath:path]) return NO;
            return [data writeToFile:path options:NSDataWritingAtomic error:NULL];
        }
        @try {
            [fh seekToEndOfFile];
            [fh writeData:data];
        } @finally {
            [fh closeFile];
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

static BOOL Write(NSString *event, NSString *detail) {
    if (gWriting) return NO;
    if (gEvents >= MAX_EVENTS) {
        if (!gReportedLimit) {
            gReportedLimit = YES;
            NSLog(@"[CPRendererProbe] event limit reached");
        }
        return NO;
    }
    gWriting = YES;
    BOOL ok = NO;
    @try {
        NSString *line = [NSString stringWithFormat:@"%.3f pid=%d seq=%lu %@ %@\n",
            [NSDate timeIntervalSinceReferenceDate], getpid(),
            (unsigned long)++gEvents, event, detail ?: @""];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (gPath) ok = Append(gPath, data);
        if (!ok) {
            NSString *home = NSHomeDirectory();
            NSMutableArray<NSString *> *dirs = [NSMutableArray array];
            if (home.length) [dirs addObject:[home stringByAppendingPathComponent:@"Library/Caches"]];
            NSString *tmp = NSTemporaryDirectory();
            if (tmp.length) [dirs addObject:tmp];
            if (home.length) [dirs addObject:[home stringByAppendingPathComponent:@"tmp"]];
            for (NSString *dir in dirs) {
                if (![[NSFileManager defaultManager] fileExistsAtPath:dir]) {
                    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                        withIntermediateDirectories:YES attributes:nil error:NULL]) continue;
                }
                NSString *path = [dir stringByAppendingPathComponent:FILE_NAME];
                if (Append(path, data)) {
                    gPath = path;
                    ok = YES;
                    NSLog(@"[CPRendererProbe] report path %@", gPath);
                    break;
                }
            }
        }
        NSLog(@"[CPRendererProbe] %@", line);
    } @catch (NSException *exception) {
        ok = NO;
    } @finally {
        gWriting = NO;
    }
    return ok;
}

static void WriteStatus(BOOL ok) {
    CPRPost(ok ? CPR_SAVED : CPR_FAILED);
}

// Stable within/between process launches for identical serialized geometry.
static uint64_t SignatureHash(NSString *s) {
    const unsigned char *p = (const unsigned char *)s.UTF8String;
    uint64_t h = UINT64_C(14695981039346656037);
    if (p) for (; *p; ++p) { h ^= *p; h *= UINT64_C(1099511628211); }
    return h;
}

static BOOL Interesting(NSString *name) {
    for (NSString *part in @[@"List",@"Table",@"Collection",@"Scroll",@"Navigation",
                              @"NowPlaying",@"TabBar",@"Button",@"ImageRow"]) {
        if ([name rangeOfString:part options:NSCaseInsensitiveSearch].location != NSNotFound)
            return YES;
    }
    return NO;
}

static void Walk(UIView *v, NSUInteger depth, NSUInteger *nodes, NSUInteger *hidden,
                 NSMutableString *shape, NSMutableString *tree,
                 NSMutableDictionary<NSString *,NSNumber *> *counts,
                 NSMutableArray<NSString *> *geometry) {
    if (!v || *nodes >= MAX_NODES || depth > MAX_DEPTH) return;
    (*nodes)++;
    if (v.hidden) (*hidden)++;
    NSString *name = NSStringFromClass(v.class);
    counts[name] = @([counts[name] unsignedIntegerValue] + 1);
    // Never read labels, artwork, accessibility text, userInfo or input.
    NSString *rect = CPRendererDescribeRect(v.frame);
    NSString *meta = [NSString stringWithFormat:@"%@:%@,h=%d,a=%.1f,r=%.0f",
        name, rect, v.hidden, v.alpha, v.layer.cornerRadius];
    [shape appendFormat:@"%lu/%@;", (unsigned long)depth, meta];
    [tree appendFormat:@"%lu/%@;", (unsigned long)depth, name];
    if (!v.hidden && geometry.count < 20 && Interesting(name))
        [geometry addObject:meta];
    // Avoid invisible subtrees; the hidden root is still counted and identified.
    if (v.hidden) return;
    for (UIView *child in v.subviews) {
        if (*nodes >= MAX_NODES) break;
        Walk(child,depth+1,nodes,hidden,shape,tree,counts,geometry);
    }
}

static NSArray<UIWindow *> *HostWindows(void) {
    UIApplication *a = UIApplication.sharedApplication;
    NSMutableArray *windows = [NSMutableArray array];
    for (UIScene *scene in a.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (![windows containsObject:w]) [windows addObject:w];
        }
    }
    if (!windows.count) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [windows addObjectsFromArray:a.windows ?: @[]];
#pragma clang diagnostic pop
    }
    return windows;
}

// Publish only numeric structural metadata, once per sampled change.
static void CPRPublishSample(uint64_t meta,uint64_t window,uint64_t signature,uint64_t tree) {
    if (gSampleFailureReported) return;
    uint64_t seq = CPRPublicationID(++gSampleSequence);
    BOOL ok = CPRPrepare(&gSampleChannel,NO)
        && CPRSet(&gSampleChannel,CPR_SEQ,seq|1u)
        && CPRSet(&gSampleChannel,CPR_META,meta)
        && CPRSet(&gSampleChannel,CPR_WINDOW,window)
        && CPRSet(&gSampleChannel,CPR_SIGNATURE,signature)
        && CPRSet(&gSampleChannel,CPR_STRUCTURE,tree)
        && CPRSet(&gSampleChannel,CPR_SEQ,seq);
    if (ok) CPRPost(CPR_SAMPLE_READY);
    else {
        gSampleFailureReported = YES;
        Write(@"TELEMETRY_ERROR",[NSString stringWithFormat:@"sample status=%u",gSampleChannel.status]);
        CPRPost(CPR_SAMPLE_FAILED);
    }
}

// Publish the observer's own log filename only after a successful save.
// Path transfer is bounded, occurs only on query/launch, and never writes
// outside the host's normal sandbox.
static void CPRPublishPath(void) {
    if (!gPath.length || gPathFailureReported) return;
    NSData *data = [gPath dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length || data.length > CPR_PATH_WORDS*sizeof(uint64_t)) {
        gPathFailureReported = YES;
        CPRPost(CPR_PATH_FAILED);
        return;
    }
    uint64_t seq=CPRPublicationID(++gPathSequence);
    BOOL ok = CPRPrepare(&gPathChannel,YES)
           && CPRSet(&gPathChannel,CPR_PATH_SEQ,seq|1u)
           && CPRSet(&gPathChannel,CPR_PATH_LENGTH,data.length);
    const uint8_t *bytes=(const uint8_t *)data.bytes;
    for (size_t i=0; ok && i*8<data.length; ++i) {
        uint64_t word=0;
        size_t n=MIN((size_t)8,data.length-i*8);
        for (size_t j=0; j<n; ++j) word|=((uint64_t)bytes[i*8+j]<<(j*8));
        ok=CPRSet(&gPathChannel,CPR_PATH_FIRST_WORD+i,word);
    }
    if (ok) ok=CPRSet(&gPathChannel,CPR_PATH_SEQ,seq);
    if (ok) CPRPost(CPR_PATH_READY);
    else {
        gPathFailureReported=YES;
        Write(@"TELEMETRY_ERROR",[NSString stringWithFormat:@"path status=%u",gPathChannel.status]);
        CPRPost(CPR_PATH_FAILED);
    }
}

static void Snapshot(NSString *reason, BOOL force) {
    if (![NSThread isMainThread] || gWriting || gEvents >= MAX_EVENTS) return;
    @try {
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSArray<UIWindow *> *windows = HostWindows();
        NSMutableString *shape = [NSMutableString string];
        NSMutableString *tree = [NSMutableString string];
        NSMutableDictionary<NSString *,NSNumber *> *counts = [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *geometry = [NSMutableArray array];
        NSMutableArray<NSString *> *roots = [NSMutableArray array];
        NSUInteger nodes = 0, hidden = 0, visible = 0, styleCode = 0;
        uint64_t firstWidth=0, firstHeight=0;
        for (UIWindow *w in windows) {
            if (w.hidden || w.alpha < 0.01 || visible >= 8) continue;
            visible++;
            UIViewController *vc = w.rootViewController;
            NSString *root = vc ? NSStringFromClass(vc.class) : @"none";
            UIUserInterfaceStyle uiStyle=w.traitCollection.userInterfaceStyle;
            NSUInteger currentStyle=uiStyle==UIUserInterfaceStyleLight ? 1 :
                                    uiStyle==UIUserInterfaceStyleDark ? 2 : 0;
            if (visible==1) {
                styleCode=currentStyle;
                firstWidth=(uint64_t)MAX(0,MIN(65535,w.bounds.size.width));
                firstHeight=(uint64_t)MAX(0,MIN(65535,w.bounds.size.height));
            } else if (styleCode!=currentStyle) styleCode=3;
            NSString *style = CPRendererDescribeStyle(uiStyle);
            [roots addObject:[NSString stringWithFormat:@"%@:%@:%@",
                root, CPRendererDescribeRect(w.bounds), style]];
            [shape appendFormat:@"window=%@/%@/%@;",root,CPRendererDescribeRect(w.bounds),style];
            [tree appendFormat:@"window=%@;",root];
            Walk(w,0,&nodes,&hidden,shape,tree,counts,geometry);
        }
        uint64_t hash = SignatureHash(shape);
        uint64_t treeHash=SignatureHash(tree);
        NSString *signature = [NSString stringWithFormat:@"%016llx",(unsigned long long)hash];
        BOOL changed = ![gPreviousSignature isEqualToString:signature];
        if (!changed && !force) return;
        BOOL treeChanged=!gHavePrevious || gPreviousTree!=treeHash;
        BOOL styleChanged=!gHavePrevious || gPreviousStyle!=styleCode;
        gPreviousSignature = signature;
        gPreviousTree=treeHash;
        gPreviousStyle=styleCode;
        gHavePrevious=YES;
        NSArray<NSString *> *names = [[counts allKeys] sortedArrayUsingComparator:
            ^NSComparisonResult(NSString *a, NSString *b) {
                NSComparisonResult cmp = [counts[b] compare:counts[a]];
                return cmp == NSOrderedSame ? [a compare:b] : cmp;
            }];
        NSMutableArray<NSString *> *top = [NSMutableArray array];
        for (NSString *name in names) {
            if (top.count >= 15) break;
            [top addObject:[NSString stringWithFormat:@"%@=%@",name,counts[name]]];
        }
        double elapsed = (CFAbsoluteTimeGetCurrent()-started)*1000.0;
        NSString *detail = [NSString stringWithFormat:
            @"reason=%@ changed=%d signature=%@ windows=%lu visible=%lu views=%lu hidden=%lu truncated=%d walk_ms=%.2f roots=[%@] classes={%@} geometry=[%@]",
            reason,changed,signature,(unsigned long)windows.count,(unsigned long)visible,
            (unsigned long)nodes,(unsigned long)hidden,nodes>=MAX_NODES,elapsed,
            [roots componentsJoinedByString:@";"],[top componentsJoinedByString:@","],
            [geometry componentsJoinedByString:@";"]];
        BOOL ok = Write(@"RENDER",detail);
        uint64_t meta=CPRPackMeta(windows.count,visible,nodes,hidden,
            (uint64_t)MAX(0,MIN(4095,elapsed*100.0)),styleCode,force,
            nodes>=MAX_NODES,treeChanged,styleChanged,changed,ok);
        CPRPublishSample(meta,CPRPackWindow(firstWidth,firstHeight),hash,treeHash);
        if (force || !ok) WriteStatus(ok);
        if (changed) {
            double now = [NSDate timeIntervalSinceReferenceDate];
            if (now-gLastChanged >= 0.5) {
                gLastChanged = now;
                CPRPost(CPR_CHANGED);
            }
        }
    } @catch (NSException *exception) {
        WriteStatus(Write(@"RENDER_ERROR",@"snapshot unavailable"));
    }
}

static void StartTimer(void) {
    if (gTimer || gEvents >= MAX_EVENTS) return;
    gTicks = 0;
    gTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        if (++gTicks > MAX_TICKS || gEvents >= MAX_EVENTS) {
            [timer invalidate];
            gTimer = nil;
            return;
        }
        Snapshot(@"timer",NO);
    }];
    [[NSRunLoop mainRunLoop] addTimer:gTimer forMode:NSRunLoopCommonModes];
}

static void Requested(CFNotificationCenterRef center, void *observer, CFStringRef name,
                      const void *object, CFDictionaryRef info) {
    BOOL legacy = name && (CFEqual(name,CP26_CAPTURE) || CFEqual(name,CP26_CAPTURE_RETRY));
    dispatch_async(dispatch_get_main_queue(), ^{
        CPRPost(CPR_REQUEST);
        WriteStatus(Write(@"REQUEST",legacy ? @"source=CarPlay26-capture" : @"source=Spotify-probe"));
        StartTimer();
        Snapshot(@"request",YES);
        CPRPublishPath();
    });
}

__attribute__((constructor)) static void RendererStart(void) {
    @autoreleasepool {
        if (![NSProcessInfo.processInfo.processName isEqualToString:@"CarPlayTemplateUIHost"]) return;
        CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
        CFNotificationCenterAddObserver(center,NULL,Requested,CPR_QUERY,NULL,
                                         CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center,NULL,Requested,CP26_CAPTURE,NULL,
                                         CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center,NULL,Requested,CP26_CAPTURE_RETRY,NULL,
                                         CFNotificationSuspensionBehaviorDeliverImmediately);
        dispatch_async(dispatch_get_main_queue(), ^{
            CPRPost(CPR_LOADED);
            WriteStatus(Write(@"LOADED",@"version=0.0.7 diagnostic-only=1 process=CarPlayTemplateUIHost"));
            StartTimer();
            Snapshot(@"launch",YES);
            CPRPublishPath();
        });
    }
}
