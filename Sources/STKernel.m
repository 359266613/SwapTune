// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio

#import "STKernel.h"
#import "AxsSwapTuneBootstrap.h"

#include <dlfcn.h>
#include <string.h>

// Field offsets inside libjailbreak's own gSystemInfo. Its
// jbclient_initialize_primitives() fills them, in this order, from the
// jailbreak server's kernelConstant.* keys: slide, staticBase,
// staticSptmBase, staticTxmBase, base, virtBase, virtSize, physBase,
// physSize, sptmBase, sptmSlide. These are library structure offsets, not
// kernel offsets, and STKernelConstantsRead() checks them against each other
// before any address is used.
enum {
    STInfoSlide            = 0x00,
    STInfoStaticBase       = 0x08,
    STInfoStaticSptmBase   = 0x10,
    STInfoStaticTxmBase    = 0x18,
    STInfoKernelBase       = 0x20,
    STInfoVirtualBase      = 0x28,
    STInfoVirtualSize      = 0x30,
    STInfoPhysBase         = 0x38,
    STInfoPhysSize         = 0x40,
    STInfoSptmBase         = 0x48,
    STInfoSptmSlide        = 0x50,
};

// The read primitives, only ever the read side.
typedef int (*STReadBufferFunction)(uint64_t address, void *buffer, size_t size);
typedef uint32_t (*STRead32Function)(uint64_t address);
typedef uint64_t (*STRead64Function)(uint64_t address);

// The write primitives answer nothing useful; every caller reads the address
// back and restores the old value when the kernel did not keep the new one.
typedef int (*STWriteBufferFunction)(uint64_t address, const void *buffer, size_t size);
typedef void (*STWrite32Function)(uint64_t address, uint32_t value);
typedef void (*STWrite64Function)(uint64_t address, uint64_t value);

static void *gLibrary;
static NSString *gLibraryPath;
static const uint8_t *gSystemInfo;
static int (*gInitialize)(void);
static STReadBufferFunction gReadBuffer;
static STRead32Function gRead32;
static STRead64Function gRead64;
static STWriteBufferFunction gWriteBuffer;
static STWrite32Function gWrite32;
static STWrite64Function gWrite64;

static uint64_t STWordAt(NSUInteger offset) {
    uint64_t word = 0;
    if (gSystemInfo) {
        memcpy(&word, gSystemInfo + offset, sizeof(word));
    }
    return word;
}

static void STAppendCandidate(NSMutableArray<NSString *> *candidates, NSString *path) {
    if (path.length > 0 && ![candidates containsObject:path]) {
        [candidates addObject:path];
    }
}

static NSArray<NSString *> *STLibraryCandidates(void) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    // Dopamine keeps the library in basebin; older bootstraps use usr/lib and
    // some put it at the root. Every spelling is only a candidate.
    STAppendCandidate(candidates, @"/var/jb/usr/lib/libjailbreak.dylib");
    STAppendCandidate(candidates, @"/var/jb/basebin/libjailbreak.dylib");
    STAppendCandidate(candidates, @"/usr/lib/libjailbreak.dylib");
    STAppendCandidate(candidates, @"/basebin/libjailbreak.dylib");
    // The bootstrap the image came from: right for an installed tool, which
    // lives under <jbroot>/usr/bin.
    STAppendCandidate(candidates, AxsSwapTuneBootstrapPath(@"/usr/lib/libjailbreak.dylib"));
    STAppendCandidate(candidates, AxsSwapTuneBootstrapPath(@"/basebin/libjailbreak.dylib"));
    // Not every image sits in the bootstrap: a tool run from a build folder is
    // inside another .jbroot- folder, so its own path names a directory that
    // is not the bootstrap root. The bootstrap is the .jbroot- folder under
    // this parent that actually carries basebin.
    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *parent = @"/private/var/containers/Bundle/Application";
    for (NSString *entry in [manager contentsOfDirectoryAtPath:parent error:NULL]) {
        if (![entry hasPrefix:@".jbroot-"]) {
            continue;
        }
        NSString *path = [[parent stringByAppendingPathComponent:entry]
            stringByAppendingPathComponent:@"basebin/libjailbreak.dylib"];
        if ([manager fileExistsAtPath:path]) {
            STAppendCandidate(candidates, path);
        }
    }
    return candidates;
}

BOOL STKernelLoad(NSString **error) {
    if (gLibrary) {
        return YES;
    }

    NSString *lastError = nil;
    for (NSString *path in STLibraryCandidates()) {
        const char *file = path.fileSystemRepresentation;
        if (!file) {
            continue;
        }
        void *handle = dlopen(file, RTLD_NOW | RTLD_LOCAL);
        if (!handle) {
            const char *reason = dlerror();
            lastError = [NSString stringWithFormat:@"%s: %s", file,
                         reason ? reason : "dlopen failed"];
            continue;
        }

        void *initializeSymbol = dlsym(handle, "jbclient_initialize_primitives");
        void *systemInfoSymbol = dlsym(handle, "gSystemInfo");
        void *readBufferSymbol = dlsym(handle, "kreadbuf");
        void *read32Symbol = dlsym(handle, "kread32");
        void *read64Symbol = dlsym(handle, "kread64");
        void *write32Symbol = dlsym(handle, "kwrite32");
        void *write64Symbol = dlsym(handle, "kwrite64");
        void *writeBufferSymbol = dlsym(handle, "kwritebuf");
        if (!initializeSymbol || !systemInfoSymbol || !readBufferSymbol) {
            dlclose(handle);
            lastError = [NSString stringWithFormat:
                         @"%s: jbclient_initialize_primitives/gSystemInfo/kreadbuf missing", file];
            continue;
        }

        gInitialize = (int (*)(void))initializeSymbol;
        gSystemInfo = (const uint8_t *)systemInfoSymbol;
        gReadBuffer = (STReadBufferFunction)readBufferSymbol;
        gRead32 = read32Symbol ? (STRead32Function)read32Symbol : NULL;
        gRead64 = read64Symbol ? (STRead64Function)read64Symbol : NULL;
        gWrite32 = write32Symbol ? (STWrite32Function)write32Symbol : NULL;
        gWrite64 = write64Symbol ? (STWrite64Function)write64Symbol : NULL;
        gWriteBuffer = writeBufferSymbol ? (STWriteBufferFunction)writeBufferSymbol : NULL;
        gLibraryPath = [path copy];

        int result = gInitialize();
        if (result != 0) {
            // A failed initialization is reported as it is: no second
            // technique, no guessed address. The next candidate is the same
            // library seen from another path, so it is tried before giving up.
            lastError = [NSString stringWithFormat:
                         @"%s: jbclient_initialize_primitives() answered %d (%s)",
                         file, result, strerror(result)];
            gInitialize = NULL;
            gSystemInfo = NULL;
            gReadBuffer = NULL;
            gRead32 = NULL;
            gRead64 = NULL;
            gWrite32 = NULL;
            gWrite64 = NULL;
            gWriteBuffer = NULL;
            gLibraryPath = nil;
            dlclose(handle);
            continue;
        }
        gLibrary = handle;
        return YES;
    }

    if (error) {
        *error = lastError ?: @"libjailbreak.dylib not found";
    }
    return NO;
}

NSString *STKernelLibraryPath(void) {
    return gLibraryPath;
}

// Whether a set of gSystemInfo words can be believed: kernel-shaped bases and a
// slide that matches kernelBase - staticBase.
static BOOL STKernelConstantsConsistent(const STKernelConstants *values) {
    if (!STKernelAddressLooksKernel(values->staticBase) ||
        !STKernelAddressLooksKernel(values->kernelBase) ||
        !STKernelAddressLooksKernel(values->virtualBase)) {
        return NO;
    }
    return values->kernelBase - values->staticBase == values->slide;
}

BOOL STKernelConstantsRead(STKernelConstants *constants, NSString **error) {
    if (!gSystemInfo) {
        if (error) {
            *error = @"libjailbreak is not loaded";
        }
        return NO;
    }
    STKernelConstants values;
    memset(&values, 0, sizeof(values));
    values.slide = STWordAt(STInfoSlide);
    values.staticBase = STWordAt(STInfoStaticBase);
    values.staticSptmBase = STWordAt(STInfoStaticSptmBase);
    values.staticTxmBase = STWordAt(STInfoStaticTxmBase);
    values.kernelBase = STWordAt(STInfoKernelBase);
    values.virtualBase = STWordAt(STInfoVirtualBase);
    values.virtualSize = STWordAt(STInfoVirtualSize);
    values.physBase = STWordAt(STInfoPhysBase);
    values.physSize = STWordAt(STInfoPhysSize);
    values.sptmBase = STWordAt(STInfoSptmBase);
    values.sptmSlide = STWordAt(STInfoSptmSlide);

    // Dopamine 2.x publishes a shorter gSystemInfo: base and virtBase sit right
    // after staticBase, with no SPTM/TXM words in between. The older layout is
    // tried only when the current one does not agree with itself.
    if (!STKernelConstantsConsistent(&values)) {
        STKernelConstants legacy;
        memset(&legacy, 0, sizeof(legacy));
        legacy.slide = values.slide;
        legacy.staticBase = values.staticBase;
        legacy.kernelBase = STWordAt(0x10);
        legacy.virtualBase = STWordAt(0x18);
        legacy.virtualSize = STWordAt(0x20);
        legacy.physBase = STWordAt(0x28);
        legacy.physSize = STWordAt(0x30);
        if (STKernelConstantsConsistent(&legacy)) {
            values = legacy;
        }
    }

    if (values.kernelBase == 0 && values.staticBase != 0) {
        values.kernelBase = values.staticBase + values.slide;
        values.kernelBaseDerived = YES;
    }

    if (values.staticBase == 0 || values.kernelBase == 0) {
        if (error) {
            *error = @"gSystemInfo holds no kernel base; the layout is not what this build expects";
        }
        return NO;
    }
    if (!STKernelAddressLooksKernel(values.staticBase) ||
        !STKernelAddressLooksKernel(values.kernelBase) ||
        !STKernelAddressLooksKernel(values.virtualBase)) {
        if (error) {
            *error = [NSString stringWithFormat:
                      @"gSystemInfo bases are not kernel addresses (static 0x%llx, kernel 0x%llx, virtual 0x%llx, slide 0x%llx)",
                      values.staticBase, values.kernelBase, values.virtualBase, values.slide];
        }
        return NO;
    }
    if (values.kernelBase - values.staticBase != values.slide) {
        if (error) {
            *error = [NSString stringWithFormat:
                      @"slide 0x%llx does not match kernelBase - staticBase (0x%llx)",
                      values.slide, values.kernelBase - values.staticBase];
        }
        return NO;
    }
    if (constants) {
        *constants = values;
    }
    return YES;
}

BOOL STKernelReadBuffer(uint64_t address, void *buffer, size_t size) {
    if (!gReadBuffer || !buffer || size == 0) {
        return NO;
    }
    return gReadBuffer(address, buffer, size) == 0;
}

BOOL STKernelRead32(uint64_t address, uint32_t *value) {
    uint32_t buffer = 0;
    if (gReadBuffer) {
        if (gReadBuffer(address, &buffer, sizeof(buffer)) != 0) {
            return NO;
        }
    } else if (gRead32) {
        buffer = gRead32(address);
    } else {
        return NO;
    }
    if (value) {
        *value = buffer;
    }
    return YES;
}

BOOL STKernelRead64(uint64_t address, uint64_t *value) {
    uint64_t buffer = 0;
    if (gReadBuffer) {
        if (gReadBuffer(address, &buffer, sizeof(buffer)) != 0) {
            return NO;
        }
    } else if (gRead64) {
        buffer = gRead64(address);
    } else {
        return NO;
    }
    if (value) {
        *value = buffer;
    }
    return YES;
}

BOOL STKernelAddressLooksKernel(uint64_t address) {
    uint64_t high = address >> 32;
    return high >= 0xFFFFFF00ULL && high <= 0xFFFFFFFFULL;
}

BOOL STKernelWrite32(uint64_t address, uint32_t value) {
    if (gWriteBuffer && gWriteBuffer(address, &value, sizeof(value)) == 0) {
        return YES;
    }
    if (gWrite32) {
        gWrite32(address, value);
        return YES;
    }
    return NO;
}

BOOL STKernelWrite64(uint64_t address, uint64_t value) {
    if (gWriteBuffer && gWriteBuffer(address, &value, sizeof(value)) == 0) {
        return YES;
    }
    if (gWrite64) {
        gWrite64(address, value);
        return YES;
    }
    return NO;
}
