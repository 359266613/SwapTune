// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// The probe set: every value this tool can show, and the write side for the
// integer knobs among them. This side never touches kernel memory: reads are
// sysctlbyname() with a NULL new value and statfs(), writes are
// sysctlbyname() with a new value on a whitelisted int knob, immediately read
// back. The kernel-memory path (kset, apply, swapset) lives in STKernel and
// STLocate, and reaches a variable only after checking it against the sysctl.

#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, STState) {
    STStatePresent = 0,
    STStateMissing,
    STStateDenied,
    STStateFailed,
};

typedef NS_ENUM(NSInteger, STKind) {
    STKindInt = 0,
    STKindUInt64,
    STKindBytes,
    STKindString,
    STKindSwapUsage,
    STKindDisk,
    STKindRaw,
};

@interface STItem : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *category;
@property (nonatomic, copy) NSString *note;
@property (nonatomic, assign) STState state;
@property (nonatomic, assign) int errorNumber;
@property (nonatomic, assign) STKind kind;
@property (nonatomic, assign) NSUInteger rawSize;
@property (nonatomic, assign) long long signedValue;
@property (nonatomic, assign) unsigned long long unsignedValue;
@property (nonatomic, copy) NSString *textValue;
@property (nonatomic, copy) NSData *rawData;

// vm.swapusage
@property (nonatomic, assign) unsigned long long swapTotalBytes;
@property (nonatomic, assign) unsigned long long swapAvailableBytes;
@property (nonatomic, assign) unsigned long long swapUsedBytes;
@property (nonatomic, assign) unsigned int swapPageSize;
@property (nonatomic, assign) BOOL swapEncrypted;

// statfs
@property (nonatomic, assign) unsigned long long diskTotalBytes;
@property (nonatomic, assign) unsigned long long diskFreeBytes;
@property (nonatomic, assign) unsigned long long diskBlockSize;

- (instancetype)initWithName:(NSString *)name
                    category:(NSString *)category
                        note:(NSString *)note;

- (BOOL)present;
- (NSString *)stateLabel;    // present / absent / denied / error
- (NSString *)typeLabel;     // int / uint64 / string / struct / raw
- (NSString *)errorLabel;    // "ENOENT (2): No such file or directory"
- (NSString *)valueSummary;  // one-line value for the human output
- (NSString *)rawHex;

@end

FOUNDATION_EXPORT NSString *const STCategoryDevice;
FOUNDATION_EXPORT NSString *const STCategorySwap;
FOUNDATION_EXPORT NSString *const STCategoryMemoryStatus;
FOUNDATION_EXPORT NSString *const STCategoryVM;
FOUNDATION_EXPORT NSString *const STCategoryDisk;

/// Every entry in output order: device identity, flash, swap, memorystatus, vm.
FOUNDATION_EXPORT NSArray<STItem *> *STProbeAll(void);

/// The 14 tunables (vm.swapusage and the 13 integer knobs). Read-only ones are
/// included so a backup records them.
FOUNDATION_EXPORT NSArray<STItem *> *STTunableKnobs(void);

/// One entry by sysctl name, or nil when the name is not in the probe set.
FOUNDATION_EXPORT STItem *STProbeNamed(NSString *name);

/// The table's spelling of a knob the user wrote with or without its prefixes:
/// "kern.memorystatus_freeze_pages_min", "memorystatus_freeze_pages_min" and
/// "freeze_pages_min" all resolve to the same entry. Nil when none matches.
FOUNDATION_EXPORT NSString *STKnobCanonicalName(NSString *name);

#pragma mark - write side

/// NO with a reason for anything this tool will not write: identity values,
/// statfs entries, vm.swapusage, and the 64-bit knob whose meaning is unknown.
FOUNDATION_EXPORT BOOL STKnobIsWritable(NSString *name, NSString **reason);

/// The accepted range of a writable knob, in the integer it is written as.
FOUNDATION_EXPORT BOOL STKnobRange(NSString *name,
                                   long long *minimum,
                                   long long *maximum,
                                   NSString **error);

/// The knob's current value as an integer. NO and *error when it is absent or
/// is not an int/uint64.
FOUNDATION_EXPORT BOOL STKnobIntegerValue(NSString *name,
                                          long long *value,
                                          NSString **error);

/// One sysctlbyname() write, after checking the knob is whitelisted, the value
/// is in range and the knob is still 4 bytes wide. Returns 0, or an errno.
FOUNDATION_EXPORT int STWriteKnob(NSString *name, long long value, NSString **error);
