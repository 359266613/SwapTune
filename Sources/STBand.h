// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// Per-process memorystatus band and the protected-app list. The band call and
// its command number are taken from SwapFix's own daemon (swapfixd.native,
// _set_band), which issues memorystatus_control(2, pid, 0, &{band, 0}, 16) and
// is signed with com.apple.private.memorystatus and
// com.apple.private.jetsam.modify-priority.

#import <Foundation/Foundation.h>

/// Whether the band call above may be used on this system. The command number
/// and buffer layout are verified on iOS 16 only; below that the call is
/// refused, because an unknown command number means an unknown side effect.
/// SWAPTUNE_ALLOW_BAND=1 lifts the refusal for someone who wants to try it.
BOOL STBandSupported(void);

/// Sets the memorystatus band of one process. 0 on success, errno otherwise.
int STBandSet(pid_t pid, uint32_t band);

/// The bundle identifier a process belongs to, or nil when it has none.
NSString *STBandBundleIdentifierForPid(pid_t pid);

/// The same for an executable path, without touching the process list.
NSString *STBandBundleIdentifierForExecutable(NSString *executable);

/// Bundle identifiers the user marked as protected, in the order stored.
NSArray<NSString *> *STBandProtectedIdentifiers(void);
BOOL STBandAddProtected(NSString *bundleIdentifier, NSString **error);
BOOL STBandRemoveProtected(NSString *bundleIdentifier, NSString **error);

/// Sets the protected band on every running process of a protected app, on
/// every call: the band is cheap to set and a process must never stay banded
/// from an earlier pass only. Returns how many processes were not at that band
/// before; *failed counts refusals (a process that exited is not one). Returns
/// 0 without a pass when the band call is not supported here.
int STBandEnforceProtected(uint32_t band, int *failed);
