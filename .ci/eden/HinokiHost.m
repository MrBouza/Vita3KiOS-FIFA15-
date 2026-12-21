#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "HinokiHost.h"

static const HinokiEdenHost *host;
#import <stdatomic.h>
static atomic_bool compact;
static NSDictionary *profile;
void HKLoadProfile(const char *gameID);
void HKConfigure(void *value, const char *gameID) {
    host = value;
    HKLoadProfile(gameID);
}
void HKLoadProfile(const char *gameID) {
    NSProcessInfo *process = NSProcessInfo.processInfo;
    NSInteger mode = [NSUserDefaults.standardUserDefaults integerForKey:@"switch.memory.mode"];
    atomic_store(&compact, mode == 1 || (mode != 2 &&
        (process.physicalMemory < (7ULL << 30) || process.lowPowerModeEnabled ||
         process.thermalState >= NSProcessInfoThermalStateSerious)));
    profile = gameID ? [NSUserDefaults.standardUserDefaults dictionaryForKey:
        [@"eden.game." stringByAppendingString:[NSString stringWithUTF8String:gameID]]] : nil;
}
id HKOption(NSString *key) {
    id value = profile[key] ?: [NSUserDefaults.standardUserDefaults objectForKey:key];
    if (atomic_load(&compact)) {
        if ([key isEqual:@"eden_output"] && (!value || [value integerValue] <= 0 || [value integerValue] > 720)) return @720;
        if ([key isEqual:@"eden_resolution"] && ![value isEqual:@"0.25x"]) return @"0.5x";
        if ([key isEqual:@"eden_fx"] || [key isEqual:@"eden_fg"] || [key isEqual:@"eden_use_docked"]) return @NO;
        if ([key isEqual:@"eden_speed_limit"]) return @YES;
    }
    return value;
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
        NSData *image = [NSData dataWithBytesNoCopy:(void *)bytes length:size freeWhenDone:NO];
        if (![image isEqualToData:[NSData dataWithContentsOfURL:dest options:NSDataReadingMappedIfSafe error:nil]])
            [image writeToURL:dest atomically:YES];
    }
}

// The core retains the provider's VFS files for the entire HOME session.
// Resolve bookmarks on the emulation thread and keep external URLs scoped
// until the provider has released every game, including after a failed boot.
static NSMutableArray<NSURL *> *libraryScopes;
void HKReleaseLibrary(void) {
    for (NSURL *url in libraryScopes) [url stopAccessingSecurityScopedResource];
    libraryScopes = nil;
}

void HKVisitLibrary(void (*visit)(const char *)) {
    @autoreleasepool {
        NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
        if ([prefs objectForKey:@"switch.home.library"] && ![prefs boolForKey:@"switch.home.library"]) return;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *docs = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *roms = [docs URLByAppendingPathComponent:@"Eden/roms" isDirectory:YES];
        NSArray *local = [fm contentsOfDirectoryAtURL:roms includingPropertiesForKeys:nil
                                             options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
        libraryScopes = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        void (^add)(NSURL *) = ^(NSURL *url) {
            if (!url.isFileURL) return;
            NSString *ext = url.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"nsp"] && ![ext isEqualToString:@"xci"] && ![ext isEqualToString:@"nca"]) return;
            NSString *path = url.path.stringByStandardizingPath;
            if (!path.length || [seen containsObject:path]) return;
            BOOL scoped = [url startAccessingSecurityScopedResource];
            NSNumber *regular = nil;
            if (![url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] ||
                !regular.boolValue || ![fm isReadableFileAtPath:url.path]) {
                if (scoped) [url stopAccessingSecurityScopedResource];
                return;
            }
            if (scoped) [libraryScopes addObject:url];
            [seen addObject:path];
            visit(url.fileSystemRepresentation);
        };
        for (NSURL *url in local) @autoreleasepool { add(url); }
        for (id data in [prefs arrayForKey:@"dev.edenios.Eden.romBookmarks"]) @autoreleasepool {
            if (![data isKindOfClass:NSData.class]) continue;
            BOOL stale = NO;
            NSURL *url = [NSURL URLByResolvingBookmarkData:data options:0
                                             relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
            add(url);
        }
    }
}

// Eden owns a contiguous anonymous mapping. Lend only a bounded slice
// before the first guest access, and release the lenders after unmapping.
#import <mach/mach.h>
#ifndef VM_FLAGS_OVERWRITE
#define VM_FLAGS_OVERWRITE 0x4000
#endif
#import <sys/mman.h>
#import <stdatomic.h>
extern kern_return_t mach_vm_allocate(vm_map_t, mach_vm_address_t *, mach_vm_size_t, int);
static atomic_ullong loan;

bool HKCompact(void) { return atomic_load(&compact); }
unsigned long long HKLoan(void) { return atomic_load(&loan); }
void HKFinishLoan(void) {
    if (atomic_exchange(&loan, 0) && host) host->endLoan();
}
bool HKStartLoan(void *base, size_t size) {
    if (!host || size < (1ULL << 32) || !host->helpers() || HKLoan()) return true;
    base = (unsigned char *)base + (832ULL << 20); // Within the 4 GiB model’s application pool.
    const size_t offer = 512ULL << 20;
    if (mprotect(base, offer, PROT_NONE)) return true;
    uint64_t lent = host->back(base, offer, true);
    atomic_store(&loan, lent);
    return mprotect(base, offer, PROT_READ | PROT_WRITE) == 0;
}

// Only whole, private pages can be remapped. Fixed overwrite preserves
// the address, and the VM supplies zero pages on demand after success.
bool HKFreshPages(void *base, size_t bytes) {
    mach_vm_address_t addr = (mach_vm_address_t)base;
    return mach_vm_allocate(mach_task_self(), &addr, bytes,
        VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE) == KERN_SUCCESS;
}
