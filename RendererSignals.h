#import <CoreFoundation/CoreFoundation.h>

// Local Darwin notifications carry only fixed status names, never user content.
#define CPR_QUERY CFSTR("com.example.spotifycarplayprobe.renderer.query")
#define CPR_LOADED CFSTR("com.example.spotifycarplayprobe.renderer.loaded")
#define CPR_REQUEST CFSTR("com.example.spotifycarplayprobe.renderer.request.received")
#define CPR_SAVED CFSTR("com.example.spotifycarplayprobe.renderer.report.saved")
#define CPR_FAILED CFSTR("com.example.spotifycarplayprobe.renderer.report.failed")
#define CPR_CHANGED CFSTR("com.example.spotifycarplayprobe.renderer.layout.changed")
#define CP26_CAPTURE CFSTR("com.tillman109.carplay26.spotify.capture")
#define CP26_CAPTURE_RETRY CFSTR("com.tillman109.carplay26.spotify.capture.retry")
#define CP26_SAVED CFSTR("com.tillman109.carplay26.spotify.capture.saved")
static inline void CPRPost(CFStringRef name) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                        name, NULL, NULL, TRUE);
}
