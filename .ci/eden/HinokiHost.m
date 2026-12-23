#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "HinokiHost.h"
#import <pthread.h>

static const HinokiEdenHost *host;
const HinokiEdenHost *HKHost(void) { return host; }
#import <stdatomic.h>
static atomic_bool compact;
static NSDictionary *profile;
void HKLoadProfile(const char *gameID);
void HKNowPlaying(const char *gameID);
void HKConfigure(void *value, const char *gameID) {
    host = value;
    HKLoadProfile(gameID);
}
static BOOL safeStart;
void HKLoadProfile(const char *gameID) {
    const char *safe = getenv("HINOKI_SWITCH_SAFE");
    safeStart = gameID && safe && safe[0] == '1';
    HKNowPlaying(gameID);
    NSProcessInfo *process = NSProcessInfo.processInfo;
    NSInteger mode = [NSUserDefaults.standardUserDefaults integerForKey:@"switch.memory.mode"];
    atomic_store(&compact, mode == 1 || (mode != 2 &&
        (process.physicalMemory < (7ULL << 30) || process.lowPowerModeEnabled ||
         process.thermalState >= NSProcessInfoThermalStateSerious)));
    profile = gameID ? [NSUserDefaults.standardUserDefaults dictionaryForKey:
        [@"eden.game." stringByAppendingString:[NSString stringWithUTF8String:gameID]]] : nil;
}
id HKOption(NSString *key) {
    if (safeStart) { // (the game crashed last time, and the player chose to be careful)
        if ([key isEqual:@"eden_compat"]) return @YES;
        if ([key isEqual:@"eden_fg"] || [key isEqual:@"eden_fx"]) return @NO;
    }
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

// Crash reports name the game, also when it happens while the game closes
static atomic_uint sessions;
void HKPlaying(const char *path) {
    const unsigned mine = atomic_fetch_add(&sessions, 1) + 1;
    if (!host) return;
    if (path) {
        @autoreleasepool { host->playing([NSString stringWithUTF8String:path].lastPathComponent.UTF8String); }
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (atomic_load(&sessions) == mine) host->playing(NULL);
    });
}

// The library tells the player (LibraryModel)
void HKProblem(const char *text) {
    @autoreleasepool {
        NSString *message = [NSString stringWithUTF8String:text];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"HinokiSwitchProblem" object:message];
        });
    }
}

// A game was picked in the HOME Menu: the app closes the menu and starts it (DirectPlayer)
void HKLaunchFile(const char *path) {
    @autoreleasepool {
        NSString *file = [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"HinokiSwitchPicked" object:file];
        });
    }
}

// From "about to leave the screen" to "on screen again"
static atomic_bool inBackground;
__attribute__((constructor)) static void HKWatchBackground(void) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    void (^watch)(NSNotificationName, bool) = ^(NSNotificationName name, bool hidden) {
        [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
            atomic_store(&inBackground, hidden);
        }];
    };
    watch(UIApplicationDidEnterBackgroundNotification, true);
    watch(UIApplicationWillEnterForegroundNotification, false);
    watch(UIApplicationDidBecomeActiveNotification, false);
}
// 0 to 3, asked twice a second at most
int HKHeat(void) {
    static atomic_ullong checked;
    static atomic_int heat;
    const unsigned long long now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now - atomic_load(&checked) > 500000000ULL) {
        atomic_store(&checked, now);
        atomic_store(&heat, (int)NSProcessInfo.processInfo.thermalState);
    }
    return atomic_load(&heat);
}
bool HKInBackground(void) { return atomic_load(&inBackground); }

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
#import <os/proc.h>
#import <time.h>
#import <QuartzCore/CABase.h>
#import <stdatomic.h>
extern kern_return_t mach_vm_allocate(vm_map_t, mach_vm_address_t *, mach_vm_size_t, int);
static atomic_ullong loan;
static atomic_bool askedHelpers;
static atomic_bool knowsUntouched;
static atomic_ullong guestBase; // the console's memory, for the report

bool HKCompact(void) { return atomic_load(&compact); }

// Asynchronous shaders used to leave holes in the picture, so the presets of earlier builds stored
// "off". They wait for short builds now and are the default: that stored choice is dropped, once.
__attribute__((constructor)) static void HKForgetOldShaderChoice(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"eden_async_shaders_v2"]) return;
    [defaults removeObjectForKey:@"eden_async_shaders"];
    [defaults setBool:YES forKey:@"eden_async_shaders_v2"];
}
unsigned long long HKLoan(void) { return atomic_load(&loan); }
void HKFinishLoan(void) {
    // Also when they had nothing to lend: they are told that this was a Switch game either way
    atomic_store(&loan, 0);
    if (atomic_exchange(&askedHelpers, false) && host) host->endLoan();
}
bool HKStartLoan(void *base, size_t size) {
    atomic_store(&guestBase, (unsigned long long)base);
    if (!host || size < (1ULL << 32) || HKLoan() || !host->helpers()) return true;
    atomic_store(&askedHelpers, true);
    // The application pool of the 4 GiB model, which games fill from its start: all of it is
    // offered, and the helpers back as much from the front as they can hold.
    const size_t start = 832ULL << 20;
    base = (unsigned char *)base + start;
    const size_t offer = ((size_t)4 << 30) - start;
    if (mprotect(base, offer, PROT_NONE)) return true;
    uint64_t lent = host->back(base, offer, true);
    atomic_store(&loan, lent);
    if (mprotect(base, offer, PROT_READ | PROT_WRITE)) return false;
    // Can the system tell a page nobody has used from one in use? Tried on the lent memory itself:
    // one page is used, its neighbour is not (the helper's own check uses the first page only).
    atomic_store(&knowsUntouched, false);
    if (lent) {
        const size_t page = (size_t)getpagesize();
        volatile unsigned char *used = (volatile unsigned char *)base + 8 * page;
        char state[2] = {0, 0};
        *used = 1;
        const bool told = mincore((void *)used, 2 * page, state) == 0 &&
            (state[0] & (MINCORE_INCORE | MINCORE_PAGED_OUT)) &&
            !(state[1] & (MINCORE_INCORE | MINCORE_PAGED_OUT));
        *used = 0;
        atomic_store(&knowsUntouched, told);
    }
    return true;
}

// Zeroes lent memory. A page nobody has used yet is zero already: writing zeros to it would only
// make it real, and a game clears its whole heap (3 GB) before it uses a fraction of it.
void HKClearLent(void *start, size_t bytes) {
    unsigned char *at = start, *end = at + bytes;
    const size_t page = (size_t)getpagesize();
    enum { Batch = 1024 };
    while (at < end) {
        unsigned char *aligned = (unsigned char *)(((uintptr_t)at + page - 1) / page * page);
        if (aligned != at || (size_t)(end - at) < page || !atomic_load(&knowsUntouched)) {
            size_t n = aligned != at ? (size_t)(aligned - at) : (size_t)(end - at);
            if (n > (size_t)(end - at)) n = (size_t)(end - at);
            memset(at, 0, n);
            at += n;
            continue;
        }
        size_t pages = (size_t)(end - at) / page;
        if (pages > Batch) pages = Batch;
        char state[Batch];
        if (mincore(at, pages * page, state)) {
            memset(at, 0, pages * page);
        } else {
            for (size_t i = 0; i < pages; ++i)
                if (state[i] & (MINCORE_INCORE | MINCORE_PAGED_OUT)) memset(at + i * page, 0, page);
        }
        at += pages * page;
    }
}

// How close iOS is to closing the app: 0 fine, 1 getting low, 2 nearly there. The renderer asks every
// frame and keeps smaller caches then. Read four times a second at most.
int HKPressure(void) {
    static atomic_ullong checked;
    static atomic_int level;
    const unsigned long long now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now - atomic_load(&checked) > 250000000ULL) {
        atomic_store(&checked, now);
        const size_t left = os_proc_available_memory();
        // 0 means that there is no limit to know
        atomic_store(&level, left == 0 || left > (900ULL << 20) ? 0 : left > (450ULL << 20) ? 1 : 2);
    }
    return atomic_load(&level);
}
// A line for the log every so many frames: the frame rate, how hot the phone is, which threads the
// time went to and what the memory is. Put together in the background; what comes back is the last
// one, so the frame that asks doesn't wait.
static char report[1400] = "not measured yet";
static void Measure(double fps) {
    static NSMutableDictionary<NSNumber *, NSNumber *> *before;
    static double measured;
    const double now = CACurrentMediaTime();
    NSMutableDictionary<NSNumber *, NSNumber *> *times = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *busy = [NSMutableDictionary dictionary];
    uint64_t mainThread = 0; // (it has no name either)
    static pthread_t first;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dispatch_async(dispatch_get_main_queue(), ^{ first = pthread_self(); }); });
    if (first) pthread_threadid_np(first, &mainThread);
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) == KERN_SUCCESS) {
        for (mach_msg_type_number_t i = 0; i < count; ++i) {
            thread_extended_info_data_t info;
            thread_identifier_info_data_t identity;
            mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT, m = THREAD_IDENTIFIER_INFO_COUNT;
            if (thread_info(threads[i], THREAD_EXTENDED_INFO, (thread_info_t)&info, &n) == KERN_SUCCESS &&
                thread_info(threads[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&identity, &m) == KERN_SUCCESS) {
                NSNumber *key = @(identity.thread_id);
                const double used = (info.pth_user_time + info.pth_system_time) / 1e9;
                times[key] = @(used);
                if (before[key]) {
                    NSString *name = info.pth_name[0] ? [NSString stringWithFormat:@"%.32s", info.pth_name]
                        : identity.thread_id == mainThread ? @"app" : @"system and MoltenVK";
                    busy[name] = @(busy[name].doubleValue + used - before[key].doubleValue);
                }
            }
            mach_port_deallocate(mach_task_self(), threads[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(thread_act_t));
    }
    NSMutableString *line = [NSMutableString stringWithFormat:@"%.1f FPS, thermal state %ld of 3; CPU", fps,
        (long)NSProcessInfo.processInfo.thermalState];
    if (before && now > measured) {
        double all = 0;
        for (NSNumber *value in busy.allValues) all += value.doubleValue;
        [line appendFormat:@" %.0f%% in all:", 100 * all / (now - measured)];
        NSArray *names = [busy keysSortedByValueUsingComparator:^(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
        for (NSUInteger i = 0; i < names.count && i < 12; ++i)
            [line appendFormat:@" %@ %.0f%%", names[i], 100 * busy[names[i]].doubleValue / (now - measured)];
    }
    before = times;
    measured = now;

    task_vm_info_data_t vm = {0};
    mach_msg_type_number_t size = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &size) == KERN_SUCCESS)
        [line appendFormat:@"; memory: internal %llu MiB, compressed %llu, purgeable %lld, graphics %lld",
            vm.internal >> 20, vm.compressed >> 20, (long long)vm.ledger_purgeable_nonvolatile >> 20,
            (long long)vm.ledger_tag_graphics_footprint >> 20];
    // (Not the memory map: counting the pages of 4 GiB holds up every page fault of the app meanwhile)
    char display[256] = "";
    if (host) host->displayReport(display, sizeof(display));
    if (display[0]) [line appendFormat:@"; display: %s", display];
    @synchronized(NSProcessInfo.class) { strlcpy(report, line.UTF8String, sizeof(report)); }
}
const char *HKReport(unsigned long long frame) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("hinoki.switch.report",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    static double asked;
    static unsigned long long last;
    const unsigned long long frames = frame > last ? frame - last : 0;
    last = frame;
    const double now = CACurrentMediaTime(), fps = asked > 0 && now > asked ? frames / (now - asked) : 0;
    asked = now;
    static _Thread_local char copy[sizeof(report)];
    @synchronized(NSProcessInfo.class) { memcpy(copy, report, sizeof(copy)); }
    dispatch_async(queue, ^{ @autoreleasepool { Measure(fps); } });
    return copy;
}
unsigned long long HKLeft(void) { return os_proc_available_memory(); }

// Only whole, private pages can be remapped. Fixed overwrite preserves
// the address, and the VM supplies zero pages on demand after success.
bool HKFreshPages(void *base, size_t bytes) {
    mach_vm_address_t addr = (mach_vm_address_t)base;
    return mach_vm_allocate(mach_task_self(), &addr, bytes,
        VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE) == KERN_SUCCESS;
}

// The mods of the game being played: Eden/mods/<library id>/<mod>/ with romfs, exefs or cheats inside.
// Hinoki's library knows a game by its file, long before the core has read its title ID.
static char modFolder[1024];
void HKUseMods(const char *gameID) {
    modFolder[0] = 0;
    const char *skip = getenv("HINOKI_SWITCH_SKIP_MODS");
    if (!gameID || !*gameID || strchr(gameID, '/') || (skip && *skip == '1')) return;
    NSURL *root = [[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] firstObject];
    NSString *path = [root.path stringByAppendingFormat:@"/Eden/mods/%s", gameID];
    BOOL folder = NO;
    if ([NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&folder] && folder)
        strlcpy(modFolder, path.fileSystemRepresentation, sizeof modFolder);
}
const char *HKModFolder(void) { return modFolder[0] ? modFolder : NULL; }

// What the core found out: the mod library matches games by it
static NSString *playing;
void HKRememberProgram(unsigned long long program) {
    @autoreleasepool {
        if (playing.length && program)
            [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithFormat:@"%016llX", program]
                                                    forKey:[@"eden.program." stringByAppendingString:playing]];
    }
}
void HKNowPlaying(const char *gameID) {
    playing = gameID ? [NSString stringWithUTF8String:gameID] : nil;
    HKUseMods(gameID);
}
