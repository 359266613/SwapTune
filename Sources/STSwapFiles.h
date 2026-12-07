// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// The kernel's swap files. It creates them on demand (128 MiB each) and never
// removes one, not even across a reboot: the next boot rebuilds swapfile0,
// swapfile1, … from the start and leaves every higher-numbered file of earlier
// boots on disk, still 128 MiB of real storage each. This removes exactly those.
#pragma once

#import <Foundation/Foundation.h>

/// One swap file's size in bytes, measured from the lowest-numbered swapfileN
/// in the folder the running kernel writes to, or 0 when no swap file exists
/// yet. Every swap file the kernel opens is the same size, so this is what the
/// capacity arithmetic has to divide by: 128 MiB on this line of iOS, but not
/// on every device, and a caller that assumed so would mis-count files.
uint64_t STSwapFileSizeBytes(void);

/// Deletes every swap file this boot's kernel never touched: the number is at
/// or above the files vm.swapusage counts as in use, and the modification time
/// is older than kern.boottime, so the running kernel cannot have opened it.
/// With dryRun it only prints what it would remove. 0 when nothing failed, 2
/// when the folder, kern.boottime or vm.swapusage could not be read (nothing is
/// removed then).
int STSwapFilesCleanRun(BOOL dryRun);
