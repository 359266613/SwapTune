// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio

#import "STBand.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

// This bootstrap ships neither libproc.h nor kern_memorystatus.h, so the few
// calls needed are declared here rather than guessed from a header that is not
// on the device. All of them live in libSystem.
extern int proc_listallpids(void *buffer, int buffersize);
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags,
                                void *buffer, size_t buffersize);

// The command SwapFix's daemon passes, with a 16-byte buffer whose first word
// is the band.
static const uint32_t STMemoryStatusSetBand = 2;

static NSString *const STProtectPath =
    @"/var/mobile/Library/Preferences/com.axs.swaptune.protect.json";

BOOL STBandSupported(void) {
    static int supported = -1;
    if (supported < 0) {
        if (getenv("SWAPTUNE_ALLOW_BAND") != NULL) {
            supported = 1;
        } else {
            supported =
                NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 16 ? 1 : 0;
        }
    }
    return supported == 1;
}

int STBandSet(pid_t pid, uint32_t band) {
    // Below iOS 16 the command number is not confirmed to mean "set band"; a
    // command that means something else would change a process in a way this
    // tool cannot predict, so it is refused instead of guessed.
    if (!STBandSupported()) {
        return ENOTSUP;
    }
    uint32_t buffer[4] = { band, 0, 0, 0 };
    int result = memorystatus_control(STMemoryStatusSetBand, (int32_t)pid, 0, buffer,
                                      sizeof(buffer));
    if (result != 0) {
        return errno ? errno : EIO;
    }
    return 0;
}

NSString *STBandBundleIdentifierForPid(pid_t pid) {
    char path[4096];
    memset(path, 0, sizeof(path));
    if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
        return nil;
    }
    return STBandBundleIdentifierForExecutable(@(path));
}

// Read from the bundle's Info.plist rather than NSBundle: the watcher asks for
// every process on every pass, and NSBundle would keep one object (and its
// parsed plist) alive per app it ever saw.
NSString *STBandBundleIdentifierForExecutable(NSString *executable) {
    NSString *bundlePath = executable.stringByDeletingLastPathComponent;
    if (bundlePath.length == 0) {
        return nil;
    }
    NSString *plistPath = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
    NSString *identifier = info[@"CFBundleIdentifier"];
    return [identifier isKindOfClass:NSString.class] && identifier.length
        ? identifier
        : nil;
}

// The watcher asks for this list on every 15-second pass, apply asks again
// while it writes its status, and every switch row of the pane asks once: the
// parse itself is cheap, but the read is not free either. An inode + size +
// mtime key tells a rewritten list from an unchanged one, and both writers
// replace the file atomically, so a change always shows up as a new inode.
typedef struct {
    dev_t device;
    ino_t inode;
    off_t size;
    struct timespec modified;
} STProtectStamp;

static NSArray<NSString *> *gProtectedIdentifiers;
static STProtectStamp gProtectedStamp;
static BOOL gProtectedStampValid;

static void STBandForgetProtected(void) {
    gProtectedStampValid = NO;
    gProtectedIdentifiers = nil;
}

NSArray<NSString *> *STBandProtectedIdentifiers(void) {
    struct stat info;
    if (stat(STProtectPath.fileSystemRepresentation, &info) != 0) {
        STBandForgetProtected();
        return @[];
    }
    if (gProtectedStampValid && gProtectedIdentifiers != nil &&
        gProtectedStamp.device == info.st_dev && gProtectedStamp.inode == info.st_ino &&
        gProtectedStamp.size == info.st_size &&
        gProtectedStamp.modified.tv_sec == info.st_mtimespec.tv_sec &&
        gProtectedStamp.modified.tv_nsec == info.st_mtimespec.tv_nsec) {
        return gProtectedIdentifiers;
    }

    NSData *data = [NSData dataWithContentsOfFile:STProtectPath];
    if (!data) {
        STBandForgetProtected();
        return @[];
    }
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![object isKindOfClass:NSArray.class]) {
        STBandForgetProtected();
        return @[];
    }
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (id entry in (NSArray *)object) {
        if ([entry isKindOfClass:NSString.class]) {
            [identifiers addObject:entry];
        }
    }
    gProtectedIdentifiers = [identifiers copy];
    gProtectedStamp.device = info.st_dev;
    gProtectedStamp.inode = info.st_ino;
    gProtectedStamp.size = info.st_size;
    gProtectedStamp.modified = info.st_mtimespec;
    gProtectedStampValid = YES;
    return gProtectedIdentifiers;
}

static BOOL STBandSave(NSArray<NSString *> *identifiers, NSString **error) {
    // Sorted, so the file the tool writes and the file the pane writes are the
    // same bytes for the same set, and a diff means a real change.
    NSArray<NSString *> *sorted =
        [identifiers sortedArrayUsingSelector:@selector(compare:)];
    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:sorted
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&jsonError];
    if (!data) {
        if (error) {
            *error = jsonError.localizedDescription ?: @"cannot encode the list";
        }
        return NO;
    }
    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *directory = STProtectPath.stringByDeletingLastPathComponent;
    if (![manager fileExistsAtPath:directory]) {
        [manager createDirectoryAtPath:directory withIntermediateDirectories:YES
                            attributes:nil error:NULL];
    }
    if (![data writeToFile:STProtectPath atomically:YES]) {
        if (error) {
            *error = [NSString stringWithFormat:@"cannot write %@", STProtectPath];
        }
        return NO;
    }
    // Root writes this file from `protect add` too, and the Settings pane runs
    // as mobile: hand it back to mobile, or the pane could no longer save.
    chmod(STProtectPath.fileSystemRepresentation, 0644);
    if (geteuid() == 0) {
        chown(STProtectPath.fileSystemRepresentation, 501, 501);
    }
    // The next read in this process must see what was just written, whatever
    // the new file's stamp turned out to be.
    STBandForgetProtected();
    return YES;
}

// A bundle identifier is one token: no whitespace, no slash, and short enough
// for every place that stores it. A path typed by mistake is refused instead of
// being written into a list the daemon then compares against real ids.
static NSString *STBandCleanIdentifier(NSString *text) {
    NSString *identifier = [text
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (identifier.length == 0 || identifier.length > 255) {
        return nil;
    }
    static NSCharacterSet *forbidden;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        forbidden = [NSCharacterSet characterSetWithCharactersInString:@"/\\ \t\r\n"];
    });
    if ([identifier rangeOfCharacterFromSet:forbidden].location != NSNotFound) {
        return nil;
    }
    return identifier;
}

BOOL STBandAddProtected(NSString *bundleIdentifier, NSString **error) {
    NSString *identifier = STBandCleanIdentifier(bundleIdentifier);
    if (!identifier) {
        if (error) {
            *error = @"a bundle identifier is required (no spaces or slashes)";
        }
        return NO;
    }
    NSMutableArray<NSString *> *identifiers =
        [STBandProtectedIdentifiers() mutableCopy];
    if ([identifiers containsObject:identifier]) {
        // Adding twice is not a failure: a script that adds its list on every
        // boot would otherwise stop at the second one.
        return YES;
    }
    [identifiers addObject:identifier];
    return STBandSave(identifiers, error);
}

BOOL STBandRemoveProtected(NSString *bundleIdentifier, NSString **error) {
    // Removal accepts what is in the file even when it is not a clean
    // identifier, so an entry written by an earlier build can still be deleted.
    NSString *identifier = STBandCleanIdentifier(bundleIdentifier);
    if (!identifier) {
        identifier = [bundleIdentifier
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if (identifier.length == 0) {
        if (error) {
            *error = @"a bundle identifier is required";
        }
        return NO;
    }
    NSMutableArray<NSString *> *identifiers =
        [STBandProtectedIdentifiers() mutableCopy];
    if (![identifiers containsObject:identifier]) {
        return YES;
    }
    [identifiers removeObject:identifier];
    return STBandSave(identifiers, error);
}

int STBandEnforceProtected(uint32_t band, int *failed) {
    if (!STBandSupported()) {
        return 0;
    }
    NSArray<NSString *> *protectedIdentifiers = STBandProtectedIdentifiers();
    if (protectedIdentifiers.count == 0) {
        return 0;
    }
    // A set, not an array: this runs against every process on the device on
    // every pass.
    NSSet<NSString *> *protectedSet = [NSSet setWithArray:protectedIdentifiers];
    int capacity = 4096;
    pid_t *pids = calloc((size_t)capacity, sizeof(pid_t));
    if (!pids) {
        return 0;
    }
    int count = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    if (count <= 0) {
        free(pids);
        return 0;
    }
    if (count > capacity) {
        count = capacity;
    }

    // The watcher runs this every 15 seconds forever. It keeps a bundle id per
    // executable path (an app's never changes), and per pid the band it has
    // already reported, so a pass over unchanged processes stays quiet.
    static NSMutableDictionary<NSString *, NSString *> *identifiersByExecutable;
    static NSMutableDictionary<NSNumber *, NSNumber *> *reportedBandPerPid;
    if (!identifiersByExecutable) {
        identifiersByExecutable = [NSMutableDictionary dictionary];
    }
    if (!reportedBandPerPid) {
        reportedBandPerPid = [NSMutableDictionary dictionary];
    }

    NSMutableIndexSet *livePids = [NSMutableIndexSet indexSet];
    int changed = 0;
    for (int index = 0; index < count; index++) {
        pid_t pid = pids[index];
        if (pid <= 0) {
            continue;
        }
        [livePids addIndex:(NSUInteger)pid];

        char path[4096];
        memset(path, 0, sizeof(path));
        if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
            continue;
        }
        NSString *executable = @(path);
        NSString *bundleIdentifier = identifiersByExecutable[executable];
        if (!bundleIdentifier) {
            bundleIdentifier = STBandBundleIdentifierForExecutable(executable) ?: @"";
            if (identifiersByExecutable.count < 2048) {
                identifiersByExecutable[executable] = bundleIdentifier;
            }
        }
        if (bundleIdentifier.length == 0 ||
            ![protectedSet containsObject:bundleIdentifier]) {
            continue;
        }

        // The band is set on every pass, not only when the pid is new to this
        // loop: one memorystatus_control call is cheap, while a cached entry
        // keyed by the pid alone would let a reused pid (or a process whose
        // start time could not be read) go unprotected. The dictionary only
        // decides whether this pass counts as a change worth logging.
        NSNumber *key = @(pid);
        BOOL alreadyReported = [reportedBandPerPid[key] isEqualToNumber:@(band)];
        int result = STBandSet(pid, band);
        if (result == 0) {
            if (!alreadyReported) {
                reportedBandPerPid[key] = @(band);
                changed++;
            }
        } else if (result != ESRCH && failed) {
            // A process that exited between the listing and the call is not a
            // refusal: its band no longer matters.
            (*failed)++;
        }
    }
    free(pids);

    // Forget the processes that are gone, so neither cache grows without bound.
    for (NSNumber *key in reportedBandPerPid.allKeys) {
        if (![livePids containsIndex:key.unsignedIntegerValue]) {
            [reportedBandPerPid removeObjectForKey:key];
        }
    }
    if (identifiersByExecutable.count >= 2048) {
        [identifiersByExecutable removeAllObjects];
    }
    return changed;
}
