// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// The kernel layer: libjailbreak's read and write primitives and the system
// constants it publishes. A write reaches kwrite32 only through
// STLocateWrite32()'s segment check; this file still holds no kernel address of
// its own — every address comes from the caller or from gSystemInfo at run time.

#import <Foundation/Foundation.h>

/// The kernel constants libjailbreak keeps in its gSystemInfo, as it fills
/// them from the jailbreak server's kernelConstant.* values.
typedef struct {
    uint64_t slide;
    uint64_t staticBase;   // kernel text base before the slide
    uint64_t kernelBase;   // kernel text base with the slide applied
    uint64_t virtualBase;  // start of the kernel's virtual mapping
    uint64_t virtualSize;  // size of that mapping
    uint64_t physBase;
    uint64_t physSize;
    uint64_t staticSptmBase;
    uint64_t staticTxmBase;
    uint64_t sptmBase;
    uint64_t sptmSlide;
    /// YES when the library reported no kernel base and it was derived as
    /// staticBase + slide.
    BOOL kernelBaseDerived;
} STKernelConstants;

/// Loads the bootstrap's libjailbreak, calls jbclient_initialize_primitives()
/// and resolves the read functions. NO and *error when no candidate answered;
/// no second technique is tried.
BOOL STKernelLoad(NSString **error);

/// The path the library was loaded from, once STKernelLoad() succeeded.
NSString *STKernelLibraryPath(void);

/// Reads the kernel constants from gSystemInfo, after checking that slide,
/// staticBase and kernelBase agree with each other.
BOOL STKernelConstantsRead(STKernelConstants *constants, NSString **error);

/// One read through libjailbreak's kreadbuf. NO when the primitive refuses.
BOOL STKernelReadBuffer(uint64_t address, void *buffer, size_t size);
BOOL STKernelRead32(uint64_t address, uint32_t *value);
BOOL STKernelRead64(uint64_t address, uint64_t *value);

/// One write through libjailbreak's kwrite32 / kwrite64. Used by kset, apply,
/// swapset and kwrite, each after its own segment check: this function only
/// reports what the primitive answered.
BOOL STKernelWrite32(uint64_t address, uint32_t value);
BOOL STKernelWrite64(uint64_t address, uint64_t value);

/// YES for an address in the kernel's own virtual range (top 32 bits
/// 0xfffffff0...0xfffffffe), which is the shape of every address this tool
/// prints. A hint for the report, never a substitute for a read.
BOOL STKernelAddressLooksKernel(uint64_t address);
