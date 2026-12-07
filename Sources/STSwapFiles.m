// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// Cleaning up after the kernel's swap files.
//
// memorystatus creates /private/var/vm/swapfileN on demand and never unlinks
// one — not when the ceiling the pane sets is lowered, and not at shutdown. A
// reboot only starts the numbering over at swapfile0, so every boot leaves the
// higher-numbered files of the boots before it on disk, a full 128 MiB each.
//
// Two things are true of a file the running kernel uses, and a stale one fails
// both: it was created or written after this boot (so its mtime is newer than
// kern.boottime), and its number is below the file count vm.swapusage reports.
// Only a file that fails both is removed.

#import "STSwapFiles.h"
#import "STProbe.h"

#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

// The system's folder, spelled the two ways a process on this device may reach
// it: our own code opens the real kernel path, while a roothide vroot-linked
// process calls the system /rootfs. The one holding swap files wins.
static const char *const STSwapFileDirs[] = {
    "/private/var/vm",
    "/rootfs/private/var/vm",
};

static const char *const STSwapFileNamePrefix = "swapfile";
static const int STSwapFileMax = 512;

typedef struct {
    char name[64];
    unsigned index;
    time_t modified;
    off_t size;
} STSwapFileEntry;

// swapfile17 → 17. Anything else in the folder is not ours to touch.
static BOOL STSwapFileIndex(const char *name, unsigned *index) {
    size_t prefix = strlen(STSwapFileNamePrefix);
    if (strncmp(name, STSwapFileNamePrefix, prefix) != 0) {
        return NO;
    }
    const char *digits = name + prefix;
    size_t length = strlen(digits);
    if (length == 0 || length > 6) {
        return NO;
    }
    for (const char *cursor = digits; *cursor; cursor++) {
        if (*cursor < '0' || *cursor > '9') {
            return NO;
        }
    }
    unsigned long parsed = strtoul(digits, NULL, 10);
    if (parsed > UINT_MAX) {
        return NO;
    }
    *index = (unsigned)parsed;
    return YES;
}

// Reads one folder. Returns how many swap files it holds, and says through
// opened whether the folder could be listed at all.
static int STSwapFileScan(const char *dir, STSwapFileEntry *entries, int capacity,
                          BOOL *opened) {
    *opened = NO;
    DIR *stream = opendir(dir);
    if (stream == NULL) {
        return -1;
    }
    *opened = YES;

    int count = 0;
    struct dirent *entry = NULL;
    while ((entry = readdir(stream)) != NULL) {
        unsigned index = 0;
        if (!STSwapFileIndex(entry->d_name, &index)) {
            continue;
        }
        if (count == capacity) {
            break;
        }
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "%s/%s", dir, entry->d_name);
        struct stat info;
        if (stat(path, &info) != 0) {
            continue;
        }
        STSwapFileEntry *slot = &entries[count++];
        snprintf(slot->name, sizeof(slot->name), "%s", entry->d_name);
        slot->index = index;
        slot->modified = info.st_mtime;
        slot->size = info.st_size;
    }
    closedir(stream);
    return count;
}

uint64_t STSwapFileSizeBytes(void) {
    STSwapFileEntry entries[STSwapFileMax];
    for (size_t index = 0;
         index < sizeof(STSwapFileDirs) / sizeof(STSwapFileDirs[0]); index++) {
        BOOL opened = NO;
        int count = STSwapFileScan(STSwapFileDirs[index], entries, STSwapFileMax, &opened);
        if (count <= 0) {
            continue;
        }
        // The lowest-numbered file is the one this boot's kernel has open, so
        // its size is the kernel's own file size; a stale file of another boot
        // has the same size and would do, but this one is never a partial write.
        uint64_t size = 0;
        unsigned lowest = UINT_MAX;
        for (int slot = 0; slot < count; slot++) {
            if (entries[slot].size <= 0 || entries[slot].index >= lowest) {
                continue;
            }
            lowest = entries[slot].index;
            size = (uint64_t)entries[slot].size;
        }
        if (size > 0) {
            return size;
        }
    }
    return 0;
}

static NSString *STSwapFileTime(time_t when) {
    struct tm broken;
    if (localtime_r(&when, &broken) == NULL) {
        return @"?";
    }
    char text[32];
    if (strftime(text, sizeof(text), "%m-%d %H:%M", &broken) == 0) {
        return @"?";
    }
    return @(text);
}

int STSwapFilesCleanRun(BOOL dryRun) {
    if (!dryRun) {
        fprintf(stderr, "swaptune: swap file deletion disabled: file age and index "
                        "cannot prove the kernel is not using a file\n");
        return 2;
    }
    struct timeval boot;
    size_t bootSize = sizeof(boot);
    if (sysctlbyname("kern.boottime", &boot, &bootSize, NULL, 0) != 0 ||
        bootSize != sizeof(boot)) {
        fprintf(stderr, "swaptune: cannot read kern.boottime (%s); nothing removed\n",
                strerror(errno));
        return 2;
    }

    // The files in use, from the swap total the kernel reports: rounding up can
    // only keep one file too many, never remove one that is in use.
    STItem *usage = STProbeNamed(@"vm.swapusage");
    if (usage == NULL || !usage.present) {
        fprintf(stderr, "swaptune: cannot read vm.swapusage (%s); nothing removed\n",
                usage ? usage.errorLabel.UTF8String : "not probed");
        return 2;
    }

    STSwapFileEntry entries[STSwapFileMax];
    const char *dir = NULL;
    int count = 0;
    for (size_t index = 0;
         index < sizeof(STSwapFileDirs) / sizeof(STSwapFileDirs[0]); index++) {
        BOOL opened = NO;
        int found = STSwapFileScan(STSwapFileDirs[index], entries, STSwapFileMax, &opened);
        if (found > 0) {
            dir = STSwapFileDirs[index];
            count = found;
            break;
        }
        // An empty swap folder is a normal state, so remember it; a folder that
        // cannot be listed is not, and is only used if nothing else answers.
        if (opened && dir == NULL) {
            dir = STSwapFileDirs[index];
            count = 0;
        }
    }
    if (dir == NULL) {
        fprintf(stderr, "swaptune: no swap file folder (%s or %s) can be read\n",
                STSwapFileDirs[0], STSwapFileDirs[1]);
        return 2;
    }

    // One swap file's size is the kernel's own: the lowest-numbered file found.
    uint64_t perFile = 128ull << 20;
    unsigned lowest = UINT_MAX;
    for (int index = 0; index < count; index++) {
        if (entries[index].index <= lowest) {
            lowest = entries[index].index;
            if (entries[index].size > 0) {
                perFile = (uint64_t)entries[index].size;
            }
        }
    }
    uint64_t inUse = perFile != 0 ? (usage.swapTotalBytes + perFile - 1) / perFile : 0;

    printf("%s: %s\n", dryRun ? "swaptune clean (dry run)" : "swaptune clean", dir);
    printf("boot: %s, swap total %llu MiB of which %llu MiB is used: %llu file(s) of "
           "%llu MiB in use\n\n",
           STSwapFileTime(boot.tv_sec).UTF8String,
           (unsigned long long)(usage.swapTotalBytes >> 20),
           (unsigned long long)(usage.swapUsedBytes >> 20),
           (unsigned long long)inUse, (unsigned long long)(perFile >> 20));

    unsigned removed = 0;
    unsigned kept = 0;
    unsigned failed = 0;
    uint64_t reclaimed = 0;
    // The numbering starts over at swapfile0 and the kernel opens that file
    // first, so it is kept even on a boot where vm.swapusage reports no swap
    // yet: a clean that runs before the first swap write must not take it, or
    // the kernel's open descriptor would point at an unlinked file.
    uint64_t keep = inUse ? inUse : 1;
    for (int index = 0; index < count; index++) {
        STSwapFileEntry *entry = &entries[index];
        if (entry->modified >= boot.tv_sec) {
            kept++;
            continue;
        }
        if (entry->index < keep) {
            kept++;
            continue;
        }
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "%s/%s", dir, entry->name);

        if (dryRun) {
            printf("  would remove %-14s %5llu MiB, untouched since %s\n", entry->name,
                   (unsigned long long)((uint64_t)entry->size >> 20),
                   STSwapFileTime(entry->modified).UTF8String);
            removed++;
            reclaimed += (uint64_t)entry->size;
            continue;
        }
        if (unlink(path) != 0) {
            fprintf(stderr, "swaptune: %s: %s\n", path, strerror(errno));
            failed++;
            continue;
        }
        printf("  removed %-14s %5llu MiB, untouched since %s\n", entry->name,
               (unsigned long long)((uint64_t)entry->size >> 20),
               STSwapFileTime(entry->modified).UTF8String);
        removed++;
        reclaimed += (uint64_t)entry->size;
    }

    printf("\n%u file(s) %s, %llu MiB; %u kept as in use or written this boot\n", removed,
           dryRun ? "would be removed" : "removed",
           (unsigned long long)(reclaimed >> 20), kept);
    if (failed != 0) {
        printf("%u could not be removed\n", failed);
        return 2;
    }
    return 0;
}
