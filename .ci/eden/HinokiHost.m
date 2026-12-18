#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "HinokiHost.h"

static const HinokiEdenHost *host;
static NSString *requestedGame;
void HKConfigure(void *value, const char *path) {
    host = value;
    requestedGame = path ? [NSString stringWithUTF8String:path] : nil;
}
NSString *HKPendingGame(void) {
    NSString *path = requestedGame;
    requestedGame = nil;
    return path;
}
bool HKPoolMode(void) { return host && host->usesPool(); }
bool HKReady(void) { return host && host->ready(); }
size_t HKCacheSize(void) { return host ? host->size() : 32 * 1024 * 1024; }
bool HKTake(size_t n, void **rx, void **rw) {
    return HKReady() && host->take(n, rx, rw);
}
void HKReturn(void *rx, void *rw, size_t n) { host->giveBack(rx, rw, n); }
int HKUnpack(const char *src, const char *dst) { return host ? host->unpack(src, dst) : -1; }

// Store the game's own art under the same name the host library resolves.
void HKArtwork(const char *path, const void *bytes, size_t size) {
    @autoreleasepool {
        if (!bytes || !size || size > 2097152) return;
        NSURL *root = [[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] firstObject];
        NSURL *dir = [root URLByAppendingPathComponent:@"Eden/icons" isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *name = [[NSString stringWithUTF8String:path] lastPathComponent];
        NSURL *dest = [dir URLByAppendingPathComponent:[name stringByAppendingString:@".jpg"]];
        [[NSData dataWithBytes:bytes length:size] writeToURL:dest atomically:YES];
    }
}
