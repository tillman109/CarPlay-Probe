// Compact, local diagnostic state transported via Apple's Darwin Notify API.
// No application data, arbitrary UI text or artwork is transmitted.
// Each channel uses a sequence word (odd while writing, even when complete).
#pragma once
#import <Foundation/Foundation.h>
#import <notify.h>
#import <stdint.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>
#import "RendererSignals.h"

#define CPR_SAMPLE_READY CFSTR("com.example.spotifycarplayprobe.renderer.sample.ready")
#define CPR_SAMPLE_FAILED CFSTR("com.example.spotifycarplayprobe.renderer.sample.failed")
#define CPR_PATH_READY CFSTR("com.example.spotifycarplayprobe.renderer.path.ready")
#define CPR_PATH_FAILED CFSTR("com.example.spotifycarplayprobe.renderer.path.failed")
#define CPR_STATE_PREFIX "com.example.spotifycarplayprobe.v7."

enum { CPR_SEQ, CPR_META, CPR_WINDOW, CPR_SIGNATURE, CPR_STRUCTURE, CPR_SAMPLE_FIELDS };
enum { CPR_PATH_SEQ, CPR_PATH_LENGTH, CPR_PATH_FIRST_WORD };
#define CPR_PATH_WORDS 32
#define CPR_PATH_FIELDS (CPR_PATH_FIRST_WORD + CPR_PATH_WORDS)

typedef struct {
    BOOL attempted, ready;
    uint32_t status;
    int tokens[CPR_PATH_FIELDS];
} CPRStateChannel;

static inline BOOL CPRPrepare(CPRStateChannel *c, BOOL path) {
    if (c->attempted) return c->ready;
    c->attempted = YES;
    size_t count = path ? CPR_PATH_FIELDS : CPR_SAMPLE_FIELDS;
    for (size_t i=0; i<count; ++i) {
        char name[160];
        snprintf(name,sizeof name,CPR_STATE_PREFIX "%s.%lu",path ? "path" : "sample",(unsigned long)i);
        c->status = notify_register_check(name,&c->tokens[i]);
        if (c->status != NOTIFY_STATUS_OK) {
            for (size_t j=0; j<i; ++j) notify_cancel(c->tokens[j]);
            return NO;
        }
    }
    c->ready = YES;
    return YES;
}

static inline BOOL CPRSet(CPRStateChannel *c, size_t field, uint64_t value) {
    c->status = notify_set_state(c->tokens[field], value);
    return c->status == NOTIFY_STATUS_OK;
}
static inline BOOL CPRGet(CPRStateChannel *c, size_t field, uint64_t *value) {
    c->status = notify_get_state(c->tokens[field], value);
    return c->status == NOTIFY_STATUS_OK;
}
static inline uint64_t CPRPublicationID(uint32_t counter) {
    return ((uint64_t)(uint32_t)getpid() << 32) | ((uint64_t)counter << 1);
}
static inline uint64_t CPRClip(uint64_t value, uint64_t max) {
    return value < max ? value : max;
}
static inline uint64_t CPRPackMeta(uint64_t windows,uint64_t visible,uint64_t nodes,
                                   uint64_t hidden,uint64_t centiMS,uint64_t style,
                                   BOOL forced,BOOL truncated,BOOL treeChanged,
                                   BOOL styleChanged,BOOL layoutChanged,BOOL saved) {
    return CPRClip(windows,63)
        | (CPRClip(visible,15)<<6) | (CPRClip(nodes,255)<<10)
        | (CPRClip(hidden,255)<<18) | (CPRClip(centiMS,4095)<<26)
        | (CPRClip(style,3)<<38) | ((uint64_t)!!forced<<40)
        | ((uint64_t)!!truncated<<41) | ((uint64_t)!!treeChanged<<42)
        | ((uint64_t)!!styleChanged<<43) | ((uint64_t)!!layoutChanged<<44)
        | ((uint64_t)!!saved<<45);
}
static inline uint64_t CPRPackWindow(uint64_t width,uint64_t height) {
    return CPRClip(width,65535) | (CPRClip(height,65535)<<16);
}
static inline NSString *CPRStyleName(uint64_t style) {
    switch(style) {
        case 1:return @"light"; case 2:return @"dark"; case 3:return @"mixed";
        default:return @"unspecified";
    }
}
