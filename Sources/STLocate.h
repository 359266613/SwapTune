// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// Locates the kernel globals this tool tunes, and writes only the ones it can
// confirm. The route is the one SwapFix's porting guide documents: find the
// oid's name string, find the qword that points at it, read the oid's arg1, and
// accept a candidate variable only when kread32() of it equals what the sysctl
// reports right now. A write is made at a located address only after that
// check, only inside the kernel's own __DATA/__DATA_CONST, and is read back
// afterwards. klocate and swapfind only look.

#import <Foundation/Foundation.h>

/// One line per target, plus a verified offset table. 0 on success.
int STLocateRun(void);

/// Read-only: finds the swap triple and the (config, files) pair and prints
/// them with the capacity check. Writes nothing.
int STLocateSwapRun(void);

/// Sets both swap-file reclaim thresholds to UINT64_MAX (no reclaim). 0 when
/// applied or already equal; 2 when the triple could not be located.
int STLocateSwapNoReclaim(BOOL dryRun);

/// Sets how many swap files the kernel may create (128 MiB each on this line of
/// iOS, measured on disk rather than assumed). 0 when applied, 1 when a write
/// did not stick, 2 when the triple or pair could not be located, and
/// STLocateSwapSkipped when the ceiling is below the files already in use: the
/// kernel never gives a swap file back, so only a reboot can lower it.
#define STLocateSwapSkipped 3
int STLocateSwapSetConfig(uint32_t files, BOOL dryRun);

/// Puts the two thresholds back to the factory ratio of the hiwater mark.
int STLocateSwapRestoreReclaim(BOOL dryRun);

/// What the last swap write decided, for the status file the pane reads:
/// "applied", "disabled", "no-triple", "no-pair", "refused", "shrink",
/// "range" or "dry-run". Nil before the first call.
NSString *STLocateSwapReclaimResult(void);
NSString *STLocateSwapConfigResult(void);

/// Resolves one knob's kernel variable and verifies it against the live sysctl
/// value. 0 on success, 1 when the kernel layer is unavailable, 2 when the
/// sysctl cannot be read, 3 when no variable could be verified.
int STLocateFindVariable(const char *leaf, uint64_t *address, uint32_t *value);

/// Reads through the same whitelist the locator uses.
BOOL STLocateRead32(uint64_t address, uint32_t *value);

/// Writes 4 bytes, only inside __DATA or __DATA_CONST; NO when refused.
BOOL STLocateWrite32(uint64_t address, uint32_t value);
