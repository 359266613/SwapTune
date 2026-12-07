// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio

#import "STProbe.h"

#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/sysctl.h>

NSString *const STCategoryDevice = @"device";
NSString *const STCategorySwap = @"swap";
NSString *const STCategoryMemoryStatus = @"memorystatus";
NSString *const STCategoryVM = @"vm";
NSString *const STCategoryDisk = @"disk";

typedef NS_ENUM(NSInteger, STReadMode) {
    STReadAuto = 0,     // 4 bytes -> int, 8 bytes -> uint64, else raw
    STReadString,       // NUL-terminated C string
    STReadBytes,        // 8-byte byte count, shown with a human size
    STReadSwapUsage,    // struct xsw_usage
};

// One row of the probe set. A writable row is an int knob: it is written as a
// 32-bit integer with sysctlbyname() and must still be 4 bytes wide when the
// write happens. minimum/maximum are this tool's own, deliberately conservative
// bounds, not values taken from anyone else's package.
typedef struct {
    const char *name;
    const char *category;
    const char *note;
    STReadMode mode;
    long long minimum;
    long long maximum;
    BOOL writable;
} STKnobSpec;

static const STKnobSpec kSpecs[] = {
    // Device identity: read for the report, never written.
    { "hw.machine", "device",
      "device model identifier (product type)", STReadString, 0, 0, NO },
    { "kern.osversion", "device",
      "system build string", STReadString, 0, 0, NO },
    { "hw.memsize", "device",
      "physical memory", STReadBytes, 0, 0, NO },

    // Swap usage: a struct of counters, not a knob.
    { "vm.swapusage", "swap",
      "swap totals, available and used, in bytes", STReadSwapUsage, 0, 0, NO },

    // memorystatus: the freezer / jetsam swap knobs.
    { "kern.memorystatus_swap_all_apps", "memorystatus",
      "let every app take part in swap (0/1)", STReadAuto, 0, 1, YES },
    { "kern.memorystatus_freeze_private_shared_pages_ratio", "memorystatus",
      "private/shared page ratio used when scoring freeze candidates",
      STReadAuto, 0, 100, YES },
    { "kern.memorystatus_freeze_pages_max", "memorystatus",
      "upper bound of pages frozen per pass; apply writes INT32_MAX (no page bound)",
      STReadAuto, 1, 2147483647, YES },
    { "kern.memorystatus_freeze_pages_min", "memorystatus",
      "lower bound of pages frozen per pass", STReadAuto, 0, 65536, YES },
    { "kern.memorystatus_freeze_processes_max", "memorystatus",
      "most processes frozen at once", STReadAuto, 1, 64, YES },
    { "kern.memorystatus_max_freeze_demotions_daily", "memorystatus",
      "daily cap of freeze demotions", STReadAuto, 0, 64, YES },
    { "kern.memorystatus_freeze_max_candidate_band", "memorystatus",
      "highest band a freeze candidate may sit in", STReadAuto, 0, 100, YES },
    { "kern.memorystatus_freeze_min_processes", "memorystatus",
      "fewest processes needed before freezing starts", STReadAuto, 0, 64, YES },
    { "kern.memorystatus_apps_idle_delay_time", "memorystatus",
      "seconds an app waits before it counts as idle", STReadAuto, 0, 3600, YES },
    { "kern.memorystatus_sysprocs_idle_delay_time", "memorystatus",
      "seconds a system process waits before it counts as idle",
      STReadAuto, 0, 3600, YES },
    { "kern.memorystatus_freeze_budget_pages_remaining", "memorystatus",
      "pages left in the current freeze budget", STReadAuto, 0, 0, NO },

    // Paging targets.
    { "vm.vm_page_free_target", "vm",
      "free page target the pager aims for", STReadAuto, 0, 1048576, YES },
    { "vm.vm_ripe_target_age_in_secs", "vm",
      "age in seconds at which a page is ripe for reclaim",
      STReadAuto, 0, 2592000, YES },
};

static const size_t kSpecCount = sizeof(kSpecs) / sizeof(kSpecs[0]);

static const STKnobSpec *STFindSpec(NSString *name) {
    const char *wanted = name.UTF8String;
    if (!wanted) {
        return NULL;
    }
    for (size_t index = 0; index < kSpecCount; index++) {
        if (strcmp(kSpecs[index].name, wanted) == 0) {
            return &kSpecs[index];
        }
    }
    return NULL;
}

// A knob is often typed the way the documentation talks about it, without the
// "kern." or even the "memorystatus_" prefix. Resolving it to the table's own
// spelling here means every command accepts the same short form, and no script
// written against the guide fails on a prefix.
NSString *STKnobCanonicalName(NSString *name) {
    if (name.length == 0) {
        return nil;
    }
    static NSString *const prefixes[] = { @"kern.", @"kern.memorystatus_", @"vm." };
    if (STFindSpec(name)) {
        return name;
    }
    for (size_t index = 0; index < sizeof(prefixes) / sizeof(prefixes[0]); index++) {
        NSString *candidate = [prefixes[index] stringByAppendingString:name];
        if (STFindSpec(candidate)) {
            return candidate;
        }
    }
    return nil;
}

// Layout of struct xsw_usage (sysctl vm.swapusage) on 64-bit Darwin.
struct st_swap_usage {
    uint64_t su_total;
    uint64_t su_avail;
    uint64_t su_used;
    uint32_t su_pagesize;
    int32_t su_encrypted;
};

#pragma mark - helpers

static NSString *STBytesLabel(unsigned long long bytes) {
    static const char *units[] = { "B", "KiB", "MiB", "GiB", "TiB", "PiB" };
    double value = (double)bytes;
    int unit = 0;
    while (value >= 1024.0 && unit < 5) {
        value /= 1024.0;
        unit++;
    }
    if (unit == 0) {
        return [NSString stringWithFormat:@"%llu B", bytes];
    }
    return [NSString stringWithFormat:@"%.2f %s", value, units[unit]];
}

static const char *STErrnoName(int error) {
    switch (error) {
        case 0:            return "OK";
        case ENOENT:       return "ENOENT";
        case ENOTDIR:      return "ENOTDIR";
        case EPERM:        return "EPERM";
        case EACCES:       return "EACCES";
        case EINVAL:       return "EINVAL";
        case ERANGE:       return "ERANGE";
        case ENOMEM:       return "ENOMEM";
        case EIO:          return "EIO";
        case ENOTSUP:      return "ENOTSUP";
        case ENAMETOOLONG: return "ENAMETOOLONG";
        default:           return "errno";
    }
}

static STState STStateForErrno(int error) {
    switch (error) {
        case ENOENT:
        case ENOTDIR:
            return STStateMissing;
        case EPERM:
        case EACCES:
            return STStateDenied;
        default:
            return STStateFailed;
    }
}

// One read of sysctlbyname: size query, then the value. Returns nil and sets
// *outError on failure. The new value is always NULL, so nothing is written.
static NSData *STReadSysctl(NSString *name, int *outError, size_t *outSize) {
    const char *cName = name.UTF8String;
    size_t size = 0;
    if (sysctlbyname(cName, NULL, &size, NULL, 0) != 0) {
        *outError = errno;
        return nil;
    }
    if (size == 0) {
        *outError = EIO;
        return nil;
    }
    if (size > 65536) {
        *outError = ENAMETOOLONG;
        return nil;
    }
    void *buffer = calloc(1, size);
    if (!buffer) {
        *outError = ENOMEM;
        return nil;
    }
    for (int attempt = 0; attempt < 3; attempt++) {
        size_t actual = size;
        if (sysctlbyname(cName, buffer, &actual, NULL, 0) == 0) {
            NSData *data = [NSData dataWithBytes:buffer length:actual];
            free(buffer);
            *outError = 0;
            *outSize = actual;
            return data;
        }
        int error = errno;
        if (error == ENOMEM && actual > size && actual <= 65536) {
            void *grown = realloc(buffer, actual);
            if (!grown) {
                free(buffer);
                *outError = ENOMEM;
                return nil;
            }
            buffer = grown;
            size = actual;
            continue;
        }
        free(buffer);
        *outError = error;
        return nil;
    }
    free(buffer);
    *outError = ENOMEM;
    return nil;
}

#pragma mark - item

@implementation STItem

- (instancetype)initWithName:(NSString *)name
                    category:(NSString *)category
                        note:(NSString *)note {
    self = [super init];
    if (self) {
        _name = [name copy];
        _category = [category copy];
        _note = [note copy];
        _state = STStateMissing;
        _errorNumber = 0;
        _kind = STKindRaw;
    }
    return self;
}

- (BOOL)present {
    return self.state == STStatePresent;
}

- (NSString *)stateLabel {
    switch (self.state) {
        case STStatePresent: return @"present";
        case STStateMissing: return @"absent";
        case STStateDenied:  return @"denied";
        case STStateFailed:  return @"error";
    }
    return @"error";
}

- (NSString *)typeLabel {
    switch (self.kind) {
        case STKindInt:       return @"int";
        case STKindUInt64:    return @"uint64";
        case STKindBytes:     return @"uint64";
        case STKindString:    return @"string";
        case STKindSwapUsage: return @"struct";
        case STKindDisk:      return @"struct";
        case STKindRaw:       return @"raw";
    }
    return @"raw";
}

- (NSString *)errorLabel {
    if (self.present) {
        return @"";
    }
    const char *message = strerror(self.errorNumber);
    NSString *reason = message ? [NSString stringWithUTF8String:message] : @"unknown";
    return [NSString stringWithFormat:@"%s (%d): %@",
            STErrnoName(self.errorNumber), self.errorNumber, reason];
}

- (NSString *)rawHex {
    if (!self.rawData || self.rawData.length == 0) {
        return @"";
    }
    const unsigned char *bytes = (const unsigned char *)self.rawData.bytes;
    NSUInteger limit = MIN(self.rawData.length, (NSUInteger)16);
    NSMutableString *hex = [NSMutableString string];
    for (NSUInteger index = 0; index < limit; index++) {
        [hex appendFormat:@"%02x", bytes[index]];
    }
    if (self.rawData.length > limit) {
        [hex appendString:@"..."];
    }
    return hex;
}

- (NSString *)valueSummary {
    switch (self.kind) {
        case STKindInt:
            return [NSString stringWithFormat:@"int %d", (int)self.signedValue];
        case STKindUInt64:
            return [NSString stringWithFormat:@"uint64 %llu", self.unsignedValue];
        case STKindBytes:
            return [NSString stringWithFormat:@"uint64 %llu bytes (%@)",
                    self.unsignedValue, STBytesLabel(self.unsignedValue)];
        case STKindString:
            return [NSString stringWithFormat:@"string \"%@\"", self.textValue ?: @""];
        case STKindSwapUsage:
            return [NSString stringWithFormat:
                    @"struct total %@, avail %@, used %@ (page %u, encrypted %@)",
                    STBytesLabel(self.swapTotalBytes),
                    STBytesLabel(self.swapAvailableBytes),
                    STBytesLabel(self.swapUsedBytes),
                    self.swapPageSize,
                    self.swapEncrypted ? @"yes" : @"no"];
        case STKindDisk:
            return [NSString stringWithFormat:@"struct %@ free of %@",
                    STBytesLabel(self.diskFreeBytes), STBytesLabel(self.diskTotalBytes)];
        case STKindRaw:
            return [NSString stringWithFormat:@"raw %lu bytes: 0x%@",
                    (unsigned long)self.rawData.length, self.rawHex];
    }
    return @"";
}

@end

#pragma mark - reads

static STItem *STProbeSpec(const STKnobSpec *spec) {
    NSString *name = [NSString stringWithUTF8String:spec->name];
    STItem *item = [[STItem alloc] initWithName:name
                                       category:[NSString stringWithUTF8String:spec->category]
                                           note:[NSString stringWithUTF8String:spec->note]];
    int error = 0;
    size_t size = 0;
    NSData *data = STReadSysctl(name, &error, &size);
    if (!data) {
        item.state = STStateForErrno(error);
        item.errorNumber = error;
        return item;
    }
    item.state = STStatePresent;
    item.rawSize = size;

    switch (spec->mode) {
        case STReadString: {
            const char *bytes = (const char *)data.bytes;
            NSUInteger length = 0;
            while (length < data.length && bytes[length] != '\0') {
                length++;
            }
            NSString *text = [[NSString alloc] initWithBytes:bytes
                                                      length:length
                                                    encoding:NSUTF8StringEncoding];
            if (text.length > 0) {
                item.kind = STKindString;
                item.textValue = text;
            } else {
                item.kind = STKindRaw;
                item.rawData = data;
            }
            break;
        }
        case STReadBytes: {
            if (size == sizeof(uint64_t)) {
                uint64_t value = 0;
                memcpy(&value, data.bytes, sizeof(value));
                item.kind = STKindBytes;
                item.unsignedValue = value;
                item.signedValue = (long long)value;
            } else {
                item.kind = STKindRaw;
                item.rawData = data;
            }
            break;
        }
        case STReadSwapUsage: {
            struct st_swap_usage usage;
            memset(&usage, 0, sizeof(usage));
            if (size == sizeof(usage)) {
                memcpy(&usage, data.bytes, sizeof(usage));
                item.kind = STKindSwapUsage;
                item.swapTotalBytes = usage.su_total;
                item.swapAvailableBytes = usage.su_avail;
                item.swapUsedBytes = usage.su_used;
                item.swapPageSize = usage.su_pagesize;
                item.swapEncrypted = usage.su_encrypted != 0;
            } else {
                item.kind = STKindRaw;
                item.rawData = data;
            }
            break;
        }
        case STReadAuto:
        default: {
            // The observed size decides the type, so a knob that is 8 bytes on
            // one build is not read as a 4-byte one.
            if (size == 4) {
                int32_t value = 0;
                memcpy(&value, data.bytes, sizeof(value));
                item.kind = STKindInt;
                item.signedValue = value;
                item.unsignedValue = (unsigned long long)(uint32_t)value;
            } else if (size == 8) {
                uint64_t value = 0;
                memcpy(&value, data.bytes, sizeof(value));
                item.kind = STKindUInt64;
                item.unsignedValue = value;
                item.signedValue = (long long)value;
            } else {
                item.kind = STKindRaw;
                item.rawData = data;
            }
            break;
        }
    }
    return item;
}

static STItem *STMakeDisk(NSString *path, NSString *note) {
    NSString *name = [NSString stringWithFormat:@"statfs(%@)", path];
    STItem *item = [[STItem alloc] initWithName:name category:STCategoryDisk note:note];
    struct statfs info;
    memset(&info, 0, sizeof(info));
    if (statfs(path.fileSystemRepresentation, &info) != 0) {
        int error = errno;
        item.state = STStateForErrno(error);
        item.errorNumber = error;
        return item;
    }
    item.state = STStatePresent;
    item.kind = STKindDisk;
    item.rawSize = sizeof(info);
    item.diskBlockSize = (unsigned long long)info.f_bsize;
    item.diskTotalBytes = (unsigned long long)info.f_blocks * item.diskBlockSize;
    item.diskFreeBytes = (unsigned long long)info.f_bavail * item.diskBlockSize;
    return item;
}

NSArray<STItem *> *STProbeAll(void) {
    NSMutableArray<STItem *> *items = [NSMutableArray arrayWithCapacity:kSpecCount + 2];
    for (size_t index = 0; index < kSpecCount; index++) {
        if (strcmp(kSpecs[index].category, STCategoryDevice.UTF8String) == 0) {
            [items addObject:STProbeSpec(&kSpecs[index])];
        }
    }
    [items addObject:STMakeDisk(@"/", @"root volume: free blocks x block size")];
    [items addObject:STMakeDisk(@"/private/var",
                                @"data volume (the space apps and tweaks use)")];
    for (size_t index = 0; index < kSpecCount; index++) {
        if (strcmp(kSpecs[index].category, STCategoryDevice.UTF8String) != 0) {
            [items addObject:STProbeSpec(&kSpecs[index])];
        }
    }
    return items;
}

NSArray<STItem *> *STTunableKnobs(void) {
    NSMutableArray<STItem *> *items = [NSMutableArray arrayWithCapacity:kSpecCount];
    for (size_t index = 0; index < kSpecCount; index++) {
        const char *category = kSpecs[index].category;
        if (strcmp(category, STCategoryDevice.UTF8String) == 0) {
            continue;
        }
        [items addObject:STProbeSpec(&kSpecs[index])];
    }
    return items;
}

STItem *STProbeNamed(NSString *name) {
    const STKnobSpec *spec = STFindSpec(name);
    return spec ? STProbeSpec(spec) : nil;
}

#pragma mark - write side

BOOL STKnobIsWritable(NSString *name, NSString **reason) {
    const STKnobSpec *spec = STFindSpec(name);
    if (!spec) {
        if (reason) {
            *reason = @"not in the probe set; run `swaptune info` for the names";
        }
        return NO;
    }
    if (!spec->writable) {
        if (reason) {
            if (strcmp(spec->name, "vm.swapusage") == 0) {
                *reason = @"a struct of swap counters, not a knob; never writable";
            } else if (strcmp(spec->name, "kern.memorystatus_freeze_budget_pages_remaining") == 0) {
                *reason = @"64-bit knob whose meaning is unverified; this tool never writes it";
            } else {
                *reason = @"read-only entry (identity or statfs), not a tuning knob";
            }
        }
        return NO;
    }
    return YES;
}

BOOL STKnobRange(NSString *name, long long *minimum, long long *maximum, NSString **error) {
    const STKnobSpec *spec = STFindSpec(name);
    if (!spec || !spec->writable) {
        if (error) {
            *error = @"not a writable knob";
        }
        return NO;
    }
    if (minimum) {
        *minimum = spec->minimum;
    }
    if (maximum) {
        *maximum = spec->maximum;
    }
    return YES;
}

BOOL STKnobIntegerValue(NSString *name, long long *value, NSString **error) {
    STItem *item = STProbeNamed(name);
    if (!item) {
        if (error) {
            *error = @"not in the probe set";
        }
        return NO;
    }
    if (!item.present) {
        if (error) {
            *error = [NSString stringWithFormat:@"%@ is not readable here (%@)",
                      name, item.errorLabel];
        }
        return NO;
    }
    if (item.kind == STKindInt) {
        *value = item.signedValue;
        return YES;
    }
    if (item.kind == STKindUInt64) {
        *value = item.signedValue;
        return YES;
    }
    if (error) {
        *error = [NSString stringWithFormat:@"%@ holds a %@, not an integer",
                  name, item.typeLabel];
    }
    return NO;
}

int STWriteKnob(NSString *name, long long value, NSString **error) {
    const STKnobSpec *spec = STFindSpec(name);
    if (!spec) {
        if (error) {
            *error = @"not in the probe set";
        }
        return ENOENT;
    }
    if (!spec->writable) {
        if (error) {
            *error = @"not a writable knob";
        }
        return EPERM;
    }
    if (value < spec->minimum || value > spec->maximum) {
        if (error) {
            *error = [NSString stringWithFormat:@"outside %lld...%lld",
                      spec->minimum, spec->maximum];
        }
        return ERANGE;
    }

    // The width is re-read every time: a write is only made when the knob is
    // the 4-byte integer this tool knows how to write.
    size_t size = 0;
    if (sysctlbyname(spec->name, NULL, &size, NULL, 0) != 0) {
        int failure = errno;
        if (error) {
            *error = [NSString stringWithFormat:@"size query failed: %s (%d)",
                      STErrnoName(failure), failure];
        }
        return failure;
    }
    if (size != sizeof(int32_t)) {
        if (error) {
            *error = [NSString stringWithFormat:
                      @"%s is %lu bytes wide, not a 4-byte int; refusing to write",
                      spec->name, (unsigned long)size];
        }
        return EINVAL;
    }
    if (value < INT32_MIN || value > INT32_MAX) {
        if (error) {
            *error = @"does not fit a 32-bit integer";
        }
        return ERANGE;
    }

    int32_t payload = (int32_t)value;
    if (sysctlbyname(spec->name, NULL, NULL, &payload, sizeof(payload)) != 0) {
        int failure = errno;
        if (error) {
            *error = [NSString stringWithFormat:@"write failed: %s (%d)",
                      STErrnoName(failure), failure];
        }
        return failure;
    }
    return 0;
}
