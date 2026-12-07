// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// Per-app memory numbers, read-only: what each running app occupies, how much of
// it the compressor holds, and how many pages of it are out in swap. The swap
// figure comes from summing pages_swapped_out over the process's regions, which
// is the only per-process source iOS has; it counts compressor pages too.

#import <Foundation/Foundation.h>

/// Prints one line per running app, largest footprint first. 0 on success.
/// `limit` caps how many get their swapped pages measured (0 for every one).
int STStatsRun(int limit);
