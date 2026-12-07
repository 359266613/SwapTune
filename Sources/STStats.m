// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio

#import "STStats.h"
#import "STBand.h"

#include <mach/mach.h>
#include <mach/task_info.h>
#include <mach/vm_region.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <time.h>

// SWAPTUNE_STATS_TIMING=1 says where the run spends its time on stderr.
static double STStatsNow(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

extern int proc_listallpids(void *buffer, int buffersize);

typedef struct {
    pid_t pid;
    task_t task;
    char identifier[256];
    uint64_t footprint;
    uint64_t compressed;
    uint64_t swapped;
    BOOL swappedKnown;
    BOOL swappedDenied;
    BOOL swappedPartial;
} STStatsEntry;

static int STStatsCompare(const void *left, const void *right) {
    const STStatsEntry *a = left;
    const STStatsEntry *b = right;
    if (a->footprint == b->footprint) {
        return 0;
    }
    return a->footprint < b->footprint ? 1 : -1;
}

// Sums pages_swapped_out over every region of the task. `denied` is set when the
// region walk was refused before any region could be counted, and `partial` when
// it stopped early after some were, so neither is ever printed as a real number.
// KERN_INVALID_ADDRESS is not an error: it is how the walk ends.
static uint64_t STStatsSwappedPages(task_t task, BOOL *denied, BOOL *partial) {
    vm_address_t address = 0;
    natural_t depth = 0;
    uint64_t pages = 0;
    int guard = 0;
    BOOL incomplete = NO;
    for (;;) {
        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        vm_size_t size = 0;
        kern_return_t result = vm_region_recurse_64(task, &address, &size, &depth,
                                                   (vm_region_info_t)&info, &count);
        if (result != KERN_SUCCESS) {
            if (result != KERN_INVALID_ADDRESS) {
                incomplete = YES;
            }
            break;
        }
        if (info.is_submap) {
            depth++;
            continue;
        }
        pages += info.pages_swapped_out;
        address += size;
        if (++guard > 200000) {
            incomplete = YES;
            break;
        }
    }
    if (denied) {
        *denied = incomplete && pages == 0;
    }
    if (partial) {
        *partial = incomplete && pages > 0;
    }
    return pages;
}

// Footprint and compression come from task_info, which is cheap; the swap count
// needs a walk of every region of the task, which is not (about 40 ms each), so
// it is measured for the `limit` largest processes only. limit 0 means all.
int STStatsRun(int limit) {
    int capacity = 4096;
    pid_t *pids = calloc((size_t)capacity, sizeof(pid_t));
    STStatsEntry *entries = calloc((size_t)capacity, sizeof(STStatsEntry));
    if (!pids || !entries) {
        free(pids);
        free(entries);
        return 1;
    }
    int count = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    if (count <= 0) {
        free(pids);
        free(entries);
        printf("cannot list processes\n");
        return 1;
    }
    if (count > capacity) {
        count = capacity;
    }

    BOOL timing = getenv("SWAPTUNE_STATS_TIMING") != NULL;
    double tStart = STStatsNow();
    double tPort = 0, tInfo = 0, tWalk = 0;
    int found = 0;
    int denied = 0;

    for (int index = 0; index < count; index++) {
        pid_t pid = pids[index];
        if (pid <= 0) {
            continue;
        }
        NSString *identifier = STBandBundleIdentifierForPid(pid);
        if (identifier.length == 0) {
            continue;
        }
        double tBefore = STStatsNow();
        task_t task = MACH_PORT_NULL;
        if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS) {
            denied++;
            continue;
        }
        double tAfterPort = STStatsNow();
        tPort += tAfterPort - tBefore;
        task_vm_info_data_t info;
        mach_msg_type_number_t infoCount = TASK_VM_INFO_COUNT;
        kern_return_t result = task_info(task, TASK_VM_INFO, (task_info_t)&info,
                                        &infoCount);
        double tAfterInfo = STStatsNow();
        tInfo += tAfterInfo - tAfterPort;
        if (result != KERN_SUCCESS) {
            mach_port_deallocate(mach_task_self(), task);
            denied++;
            continue;
        }
        STStatsEntry *entry = &entries[found];
        memset(entry, 0, sizeof(*entry));
        entry->pid = pid;
        // The port is kept for the second phase below, which walks the regions
        // of the largest processes through the same one: a task_for_pid costs
        // more than the info read that follows it.
        entry->task = task;
        snprintf(entry->identifier, sizeof(entry->identifier), "%s",
                 identifier.UTF8String);
        entry->footprint = info.phys_footprint;
        entry->compressed = info.compressed;
        found++;
        if (found >= capacity) {
            break;
        }
    }

    qsort(entries, (size_t)found, sizeof(STStatsEntry), STStatsCompare);

    uint64_t pageSize = (uint64_t)vm_kernel_page_size;
    int walkCount = (limit <= 0 || limit > found) ? found : limit;
    for (int index = 0; index < walkCount; index++) {
        STStatsEntry *entry = &entries[index];
        task_t task = entry->task;
        if (task == MACH_PORT_NULL &&
            task_for_pid(mach_task_self(), entry->pid, &task) != KERN_SUCCESS) {
            continue;
        }
        entry->task = task;
        double tBeforeWalk = STStatsNow();
        BOOL walkDenied = NO;
        BOOL walkPartial = NO;
        uint64_t pages = STStatsSwappedPages(task, &walkDenied, &walkPartial);
        tWalk += STStatsNow() - tBeforeWalk;
        entry->swapped = pages * pageSize;
        entry->swappedKnown = !walkDenied;
        entry->swappedDenied = walkDenied;
        entry->swappedPartial = walkPartial;
    }

    // Every port the first phase kept is released here, measured or not.
    for (int index = 0; index < found; index++) {
        if (entries[index].task != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), entries[index].task);
            entries[index].task = MACH_PORT_NULL;
        }
    }

    printf("%-7s %-34s %10s %10s %10s\n", "pid", "bundle id", "footprint", "compressed",
           "swapped");
    for (int index = 0; index < found; index++) {
        STStatsEntry *entry = &entries[index];
        char swapped[32];
        if (entry->swappedDenied) {
            snprintf(swapped, sizeof(swapped), "denied");
        } else if (!entry->swappedKnown) {
            snprintf(swapped, sizeof(swapped), "-");
        } else if (entry->swappedPartial) {
            snprintf(swapped, sizeof(swapped), ">=%.1f MiB",
                     (double)entry->swapped / 1048576.0);
        } else {
            snprintf(swapped, sizeof(swapped), "%.1f MiB",
                     (double)entry->swapped / 1048576.0);
        }
        printf("%-7d %-34s %7.1f MiB %7.1f MiB %10s\n", entry->pid, entry->identifier,
               (double)entry->footprint / 1048576.0,
               (double)entry->compressed / 1048576.0, swapped);
    }
    printf("%d app process(es), %d refused a task port\n", found, denied);
    if (walkCount < found) {
        printf("swapped measured for the %d largest; stats all measures every one\n",
               walkCount);
    }
    if (timing) {
        fprintf(stderr, "timing: %.2f s total, ports %.2f s, task_info %.2f s, "
                        "region walk %.2f s\n",
                STStatsNow() - tStart, tPort, tInfo, tWalk);
    }
    free(pids);
    free(entries);
    return found > 0 ? 0 : 2;
}
