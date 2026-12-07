// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
//
// swaptune: read-only view of the memorystatus / swap knobs on iOS, plus writes
// through sysctlbyname() alone for the integer knobs this tool whitelists.
// AxsSwapTuneVersion.h carries the version, build id and package id.
// Exit codes follow sysexits(3).

#import <Foundation/Foundation.h>
#import "STProbe.h"
#import "STKernel.h"
#import "STLocate.h"
#import "STBand.h"
#import "STStats.h"
#import "STSwapFiles.h"
#import "AxsSwapTuneBootstrap.h"
#import "AxsSwapTuneVersion.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include <sysexits.h>

static NSString *const STToolName = @"swaptune";

// Where `backup save`, `set` and `restore` keep the snapshot.
static NSString *const STBackupPath =
    @"/var/mobile/Library/Preferences/com.axs.swaptune.backup.json";

// The preferences domain an earlier build stored the two choices in. It is only
// a fallback now: the pane writes STSettingsJSONPath() itself.
static NSString *STPreferencesPath(void) {
    return [@"/var/mobile/Library/Preferences"
        stringByAppendingPathComponent:
            [@(AXS_SWAPTUNE_PACKAGE_ID) stringByAppendingString:@".plist"]];
}

// The daemon's own account of its last apply, read by the Settings pane.
static NSString *const STStatusPath =
    @"/var/mobile/Library/Preferences/com.axs.swaptune.status.json";

static NSString *STVersionString(void) {
    return [NSString stringWithUTF8String:AXS_SWAPTUNE_VERSION];
}

static NSString *STBuildString(void) {
    return [NSString stringWithUTF8String:AXS_SWAPTUNE_BUILD_ID];
}

// SWAPTUNE_APPLY_TIMING=1 makes apply say how long it took: the second pass in
// one process is the one that shows the located addresses being reused.
static double STMonotonicNow(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

#pragma mark - usage

static void STPrintUsage(FILE *stream) {
    // One array of synopsis lines, so a new command is one string and the tool
    // name is never counted against the format string.
    static const char *const synopsis[] = {
        "[info] [--json]",
        "check",
        "status [--json]",
        "set <key> <value> [--dry-run]",
        "set <key> --info",
        "backup save|show|restore [--dry-run]",
        "restore [--dry-run]",
        "klocate",
        "kset <key> <value> [--dry-run]",
        "apply [--dry-run]",
        "swapfind",
        "swapset config <n> | reclaim-max | reclaim-default [--dry-run]",
        "clean [--dry-run]",
        "band <pid> <value> [--dry-run]",
        "protect [list] | add <id> | remove <id> | apply",
        "watch [seconds]",
        "stats [all]",
        "settings",
        "report",
        "kwrite <hex address> <value> [--dry-run]",
        "--version",
        "--help",
    };
    const char *tool = STToolName.UTF8String;
    fprintf(stream, "usage: %s %s\n", tool, synopsis[0]);
    for (size_t index = 1; index < sizeof(synopsis) / sizeof(synopsis[0]); index++) {
        fprintf(stream, "       %s %s\n", tool, synopsis[index]);
    }

    fprintf(stream,
            "\n"
            "Commands:\n"
            "  info            (default) every probed sysctl: state, type, value, meaning\n"
            "  check           only which knobs exist on this device, plus one conclusion\n"
            "  status          which target values the kernel holds right now, one line\n"
            "                  each; reads sysctls only, so it needs no root, and exits\n"
            "                  non-zero while any of them is still pending\n"
            "  set             write one whitelisted int knob through sysctlbyname, then\n"
            "                  read it back; a backup is saved first. Needs root.\n"
            "  backup save     write every tunable's current value to the backup file\n"
            "  backup show     print the backup file\n"
            "  backup restore  write every value in the backup file back, verifying each\n"
            "  restore         the same as backup restore\n"
            "  klocate         (root, read-only) find each memorystatus knob's kernel\n"
            "                  variable and verify it against the sysctl value; writes\n"
            "                  nothing\n"
            "  kset <key> <v>  (root) write one knob's kernel variable directly, after\n"
            "                  locating and confirming it; reads back twice\n"
            "  apply           (root) locate and apply every target value; this is what\n"
            "                  the launch daemon runs at boot\n"
            "  swapfind        (root, read-only) find the swap triple and the\n"
            "                  (config, files) pair, checked against the capacity\n"
            "  swapset         (root) write those: config <n> sets how many swap\n"
            "                  files (128 MiB each on this line of iOS, measured\n"
            "                  on disk) may exist (1...32) and is overridden by the\n"
            "                  pane's capacity at the next apply; reclaim-max stops\n"
            "                  the kernel reclaiming them, reclaim-default puts the\n"
            "                  factory ratio back\n"
            "  clean           (root) delete the swap files earlier boots left behind:\n"
            "                  the kernel never removes one, so they sit in\n"
            "                  /private/var/vm; only files older than this boot's\n"
            "                  kern.boottime and above the files in use go\n"
            "  band            (root) set one process's memorystatus band\n"
            "  protect         (root) keep a list of apps at band 95 so the freezer leaves\n"
            "                  them alone; apply sets it on the running ones now\n"
            "  stats           (root, read-only) per app: footprint, compressed, swapped\n"
            "                  the swapped column is measured for the 40 largest;\n"
            "                  stats all measures every app (slower)\n"
            "  watch           (root) apply once, then keep raising the band of protected\n"
            "                  apps that start later; this is what the daemon runs\n"
            "  settings        what the Settings pane stores: capacity, swap-all, list,\n"
            "                  and whether the kernel already holds them\n"
            "  report          one transcript for adapting this build to another device:\n"
            "                  device facts, check, klocate, swapfind, status, settings,\n"
            "                  apply --dry-run, clean --dry-run and the daemon's log tail;\n"
            "                  the kernel parts need root, the rest runs anywhere\n"
            "  kwrite          (root) write 32 bits at a hex address inside the kernel's\n"
            "                  __DATA or __DATA_CONST, as klocate prints it; reads back\n"
            "\n"
            "Options:\n"
            "  -j, --json      machine-readable output (info, status, backup show)\n"
            "  -n, --dry-run   for any command that writes: say what would be written and\n"
            "                  write nothing; with apply, kset and swapset the kernel is\n"
            "                  still searched, so a dry run needs root just as the write\n"
            "      --info      with set: describe one key instead of writing it\n"
            "  -h, --help      show this help\n"
            "      --version   show the version and build id\n"
            "\n"
            "Backup file: %s\n"
            "Writes go through sysctlbyname(name, NULL, NULL, &value, sizeof(value)) on\n"
            "white-listed int knobs only. kset, apply and kwrite write the kernel\n"
            "variable itself, and only inside the kernel's own __DATA/__DATA_CONST,\n"
            "after checking the address against the live sysctl value.\n"
            "Exit codes follow sysexits(3): 0 success, 64 usage error, 70 check failed.\n",
            STBackupPath.UTF8String);
}

#pragma mark - json

static void STJSONString(FILE *out, NSString *value) {
    const char *text = value.UTF8String ?: "";
    fputc('"', out);
    for (const unsigned char *cursor = (const unsigned char *)text; *cursor; cursor++) {
        switch (*cursor) {
            case '"':  fputs("\\\"", out); break;
            case '\\': fputs("\\\\", out); break;
            case '\n': fputs("\\n", out); break;
            case '\r': fputs("\\r", out); break;
            case '\t': fputs("\\t", out); break;
            default:
                if (*cursor < 0x20) {
                    fprintf(out, "\\u%04x", *cursor);
                } else {
                    fputc(*cursor, out);
                }
                break;
        }
    }
    fputc('"', out);
}

static void STJSONValue(FILE *out, STItem *item) {
    switch (item.kind) {
        case STKindInt:
            fprintf(out, "%d", (int)item.signedValue);
            break;
        case STKindUInt64:
        case STKindBytes:
            fprintf(out, "%llu", item.unsignedValue);
            break;
        case STKindString:
            STJSONString(out, item.textValue ?: @"");
            break;
        case STKindSwapUsage:
            fprintf(out,
                    "{\"total\":%llu,\"available\":%llu,\"used\":%llu,"
                    "\"pageSize\":%u,\"encrypted\":%s}",
                    item.swapTotalBytes, item.swapAvailableBytes, item.swapUsedBytes,
                    item.swapPageSize, item.swapEncrypted ? "true" : "false");
            break;
        case STKindDisk:
            fprintf(out, "{\"freeBytes\":%llu,\"totalBytes\":%llu,\"blockSize\":%llu}",
                    item.diskFreeBytes, item.diskTotalBytes, item.diskBlockSize);
            break;
        case STKindRaw:
            fprintf(out, "{\"hex\":\"%s\"}", item.rawHex.UTF8String ?: "");
            break;
    }
}

static void STJSONItem(FILE *out, STItem *item, BOOL isLast) {
    fprintf(out, "  {\n");
    fprintf(out, "    \"name\": ");
    STJSONString(out, item.name);
    fprintf(out, ",\n    \"category\": ");
    STJSONString(out, item.category);
    fprintf(out, ",\n    \"present\": %s", item.present ? "true" : "false");
    fprintf(out, ",\n    \"state\": ");
    STJSONString(out, item.stateLabel);

    if (item.present) {
        fprintf(out, ",\n    \"type\": ");
        STJSONString(out, item.typeLabel);
        if (item.kind != STKindDisk) {
            fprintf(out, ",\n    \"size\": %lu", (unsigned long)item.rawSize);
        }
        fprintf(out, ",\n    \"value\": ");
        STJSONValue(out, item);
    } else {
        fprintf(out, ",\n    \"type\": null");
        fprintf(out, ",\n    \"errno\": %d", item.errorNumber);
        fprintf(out, ",\n    \"error\": ");
        STJSONString(out, item.errorLabel);
        fprintf(out, ",\n    \"value\": null");
    }

    fprintf(out, ",\n    \"display\": ");
    STJSONString(out, item.present ? item.valueSummary : item.errorLabel);
    fprintf(out, ",\n    \"description\": ");
    STJSONString(out, item.note);
    fprintf(out, "\n  }%s\n", isLast ? "" : ",");
}

#pragma mark - info / check

static NSString *STGroupTitle(NSString *category) {
    if ([category isEqualToString:STCategoryDevice]) {
        return @"device";
    }
    if ([category isEqualToString:STCategorySwap]) {
        return @"swap";
    }
    if ([category isEqualToString:STCategoryMemoryStatus]) {
        return @"memorystatus (freezer / jetsam swap)";
    }
    if ([category isEqualToString:STCategoryVM]) {
        return @"vm (paging targets)";
    }
    if ([category isEqualToString:STCategoryDisk]) {
        return @"flash";
    }
    return category;
}

static NSUInteger STNameWidth(NSArray<STItem *> *items) {
    NSUInteger width = 0;
    for (STItem *item in items) {
        width = MAX(width, item.name.length);
    }
    return width;
}

static int STRunInfo(BOOL asJSON) {
    NSArray<STItem *> *items = STProbeAll();

    if (asJSON) {
        fprintf(stdout, "[\n");
        for (NSUInteger index = 0; index < items.count; index++) {
            STJSONItem(stdout, items[index], index + 1 == items.count);
        }
        fprintf(stdout, "]\n");
        return EX_OK;
    }

    NSUInteger width = STNameWidth(items);
    NSUInteger present = 0;
    for (STItem *item in items) {
        if (item.present) {
            present++;
        }
    }

    printf("%s %s (%s)\n",
           STToolName.UTF8String, AXS_SWAPTUNE_VERSION, AXS_SWAPTUNE_BUILD_ID);
    printf("read-only probe: %lu sysctls and statfs, nothing is written\n\n",
           (unsigned long)items.count);

    NSString *currentGroup = nil;
    for (STItem *item in items) {
        if (currentGroup == nil || ![item.category isEqualToString:currentGroup]) {
            if (currentGroup != nil) {
                printf("\n");
            }
            currentGroup = item.category;
            printf("%s\n", STGroupTitle(currentGroup).UTF8String);
        }
        printf("  %-*s  %-8s  %s\n",
               (int)width, item.name.UTF8String,
               item.stateLabel.UTF8String,
               (item.present ? item.valueSummary : item.errorLabel).UTF8String);
        printf("  %-*s             %s\n",
               (int)width, "", item.note.UTF8String);
    }

    printf("\n%lu of %lu entries read on this device.\n",
           (unsigned long)present, (unsigned long)items.count);
    return EX_OK;
}

static int STRunCheck(void) {
    NSArray<STItem *> *all = STProbeAll();
    NSMutableArray<STItem *> *tunables = [NSMutableArray array];
    for (STItem *item in all) {
        if ([item.category isEqualToString:STCategoryDevice] ||
            [item.category isEqualToString:STCategoryDisk]) {
            continue;
        }
        [tunables addObject:item];
    }

    NSString *machine = @"?";
    NSString *osversion = @"?";
    for (STItem *item in all) {
        if ([item.name isEqualToString:@"hw.machine"] && item.present && item.textValue) {
            machine = item.textValue;
        }
        if ([item.name isEqualToString:@"kern.osversion"] && item.present && item.textValue) {
            osversion = item.textValue;
        }
    }
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;

    NSUInteger width = STNameWidth(tunables);
    NSMutableArray<STItem *> *readable = [NSMutableArray array];
    NSMutableArray<STItem *> *unreadable = [NSMutableArray array];
    NSUInteger memoryStatusReadable = 0;
    NSUInteger memoryStatusTotal = 0;

    for (STItem *item in tunables) {
        BOOL isMemoryStatus = [item.category isEqualToString:STCategoryMemoryStatus];
        if (isMemoryStatus) {
            memoryStatusTotal++;
        }
        if (item.present) {
            [readable addObject:item];
            if (isMemoryStatus) {
                memoryStatusReadable++;
            }
        } else {
            [unreadable addObject:item];
        }
    }

    printf("%s check: %s, iOS %ld.%ld.%ld (%s)\n",
           STToolName.UTF8String, machine.UTF8String,
           (long)os.majorVersion, (long)os.minorVersion, (long)os.patchVersion,
           osversion.UTF8String);
    printf("%lu tunables probed, read-only via sysctlbyname\n\n",
           (unsigned long)tunables.count);

    printf("readable (%lu/%lu):\n", (unsigned long)readable.count,
           (unsigned long)tunables.count);
    if (readable.count == 0) {
        printf("  (none)\n");
    }
    for (STItem *item in readable) {
        printf("  %-*s  %s\n",
               (int)width, item.name.UTF8String, item.valueSummary.UTF8String);
    }

    printf("\nnot readable (%lu/%lu):\n", (unsigned long)unreadable.count,
           (unsigned long)tunables.count);
    if (unreadable.count == 0) {
        printf("  (none)\n");
    }
    for (STItem *item in unreadable) {
        printf("  %-*s  %s\n",
               (int)width, item.name.UTF8String, item.errorLabel.UTF8String);
    }

    printf("\nconclusion: %lu of %lu tunables are readable with a plain sysctl read "
           "(memorystatus %lu/%lu); ",
           (unsigned long)readable.count, (unsigned long)tunables.count,
           (unsigned long)memoryStatusReadable, (unsigned long)memoryStatusTotal);
    if (readable.count == tunables.count) {
        printf("every knob this tool targets can be read without a kernel read path.\n");
    } else {
        printf("%lu need a kernel read path, are gated, or do not exist on this build, "
               "so sysctl-only tuning can cover only the readable ones.\n",
               (unsigned long)unreadable.count);
    }
    return EX_OK;
}

#pragma mark - backup

static BOOL STWriteBackup(NSString **error) {
    NSMutableArray *values = [NSMutableArray array];
    for (STItem *item in STTunableKnobs()) {
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"name"] = item.name;
        entry[@"present"] = @(item.present);
        entry[@"readOnly"] = @(!STKnobIsWritable(item.name, NULL));
        if (item.present) {
            entry[@"type"] = item.typeLabel;
            if (item.kind == STKindInt) {
                entry[@"value"] = @((int)item.signedValue);
            } else if (item.kind == STKindUInt64) {
                entry[@"value"] = @(item.unsignedValue);
            } else {
                entry[@"value"] = item.valueSummary;
            }
        } else {
            entry[@"error"] = item.errorLabel;
        }
        [values addObject:entry];
    }

    NSMutableDictionary *device = [NSMutableDictionary dictionary];
    STItem *machine = STProbeNamed(@"hw.machine");
    STItem *osversion = STProbeNamed(@"kern.osversion");
    if (machine.present && machine.textValue) {
        device[@"hw.machine"] = machine.textValue;
    }
    if (osversion.present && osversion.textValue) {
        device[@"kern.osversion"] = osversion.textValue;
    }

    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    NSDictionary *backup = @{
        @"tool": STToolName,
        @"version": STVersionString(),
        @"build": STBuildString(),
        @"takenAt": [formatter stringFromDate:[NSDate date]],
        @"device": device,
        @"values": values,
    };

    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:backup
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&jsonError];
    if (!data) {
        if (error) {
            *error = [NSString stringWithFormat:@"cannot encode the backup: %@",
                      jsonError.localizedDescription];
        }
        return NO;
    }

    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *directory = [STBackupPath stringByDeletingLastPathComponent];
    if (![manager fileExistsAtPath:directory]) {
        NSError *createError = nil;
        if (![manager createDirectoryAtPath:directory
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:&createError]) {
            if (error) {
                *error = [NSString stringWithFormat:@"cannot create %@: %@",
                          directory, createError.localizedDescription];
            }
            return NO;
        }
    }
    if (![data writeToFile:STBackupPath atomically:YES]) {
        if (error) {
            *error = [NSString stringWithFormat:@"cannot write %@", STBackupPath];
        }
        return NO;
    }
    // Root made the file during an experiment; hand it to mobile so the user can
    // save over it later from a normal shell.
    chmod(STBackupPath.fileSystemRepresentation, 0644);
    if (geteuid() == 0) {
        chown(STBackupPath.fileSystemRepresentation, 501, 501);
    }
    return YES;
}

static NSDictionary *STLoadBackup(NSString **error) {
    NSData *data = [NSData dataWithContentsOfFile:STBackupPath];
    if (!data) {
        if (error) {
            *error = [NSString stringWithFormat:@"no backup at %@ (run `swaptune backup save`)",
                      STBackupPath];
        }
        return nil;
    }
    NSError *jsonError = nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (![object isKindOfClass:NSDictionary.class]) {
        if (error) {
            *error = [NSString stringWithFormat:@"%@ is not a swaptune backup: %@",
                      STBackupPath, jsonError.localizedDescription ?: @"not a JSON object"];
        }
        return nil;
    }
    return object;
}

static int STRunBackupSave(void) {
    NSString *error = nil;
    if (!STWriteBackup(&error)) {
        fprintf(stderr, "%s: %s\n", STToolName.UTF8String, error.UTF8String);
        return EX_CANTCREAT;
    }
    printf("backup: %s\n", STBackupPath.UTF8String);
    return EX_OK;
}

static int STRunBackupShow(BOOL asJSON) {
    if (asJSON) {
        NSData *data = [NSData dataWithContentsOfFile:STBackupPath];
        if (!data) {
            fprintf(stderr, "%s: no backup at %s\n",
                    STToolName.UTF8String, STBackupPath.UTF8String);
            return EX_NOINPUT;
        }
        fwrite(data.bytes, 1, data.length, stdout);
        if (data.length == 0 || ((const char *)data.bytes)[data.length - 1] != '\n') {
            fputc('\n', stdout);
        }
        return EX_OK;
    }

    NSString *error = nil;
    NSDictionary *backup = STLoadBackup(&error);
    if (!backup) {
        fprintf(stderr, "%s: %s\n", STToolName.UTF8String, error.UTF8String);
        return EX_NOINPUT;
    }

    NSDictionary *device = [backup[@"device"] isKindOfClass:NSDictionary.class]
        ? backup[@"device"] : @{};
    NSArray *values = [backup[@"values"] isKindOfClass:NSArray.class]
        ? backup[@"values"] : @[];
    NSUInteger width = 0;
    for (NSDictionary *entry in values) {
        NSString *name = entry[@"name"];
        if ([name isKindOfClass:NSString.class]) {
            width = MAX(width, name.length);
        }
    }

    printf("backup: %s\n", STBackupPath.UTF8String);
    printf("taken:  %s by %s %s (%s)\n",
           [(backup[@"takenAt"] ?: @"?") description].UTF8String, STToolName.UTF8String,
           [(backup[@"version"] ?: @"?") description].UTF8String,
           [(backup[@"build"] ?: @"?") description].UTF8String);
    printf("device: %s, build %s\n\n",
           [(device[@"hw.machine"] ?: @"?") description].UTF8String,
           [(device[@"kern.osversion"] ?: @"?") description].UTF8String);

    for (NSDictionary *entry in values) {
        NSString *name = entry[@"name"];
        if (![name isKindOfClass:NSString.class]) {
            continue;
        }
        id value = entry[@"value"];
        NSString *text = [value isKindOfClass:NSNumber.class]
            ? [NSString stringWithFormat:@"%@", value]
            : ([value isKindOfClass:NSString.class] ? value : (entry[@"error"] ?: @"absent"));
        printf("  %-*s  %-10s  %s\n",
               (int)width, name.UTF8String,
               [entry[@"readOnly"] boolValue] ? "read-only" : "allowed",
               text.UTF8String);
    }
    return EX_OK;
}

static int STRunBackupRestore(BOOL dryRun) {
    if (!dryRun && geteuid() != 0) {
        fprintf(stderr,
                "%s: restore writes sysctls and needs root (geteuid is %d); "
                "run it as root\n",
                STToolName.UTF8String, (int)geteuid());
        return EX_NOPERM;
    }

    NSString *error = nil;
    NSDictionary *backup = STLoadBackup(&error);
    if (!backup) {
        fprintf(stderr, "%s: %s\n", STToolName.UTF8String, error.UTF8String);
        return EX_NOINPUT;
    }
    NSArray *values = [backup[@"values"] isKindOfClass:NSArray.class]
        ? backup[@"values"] : @[];
    if (values.count == 0) {
        fprintf(stderr, "%s: the backup holds no values\n", STToolName.UTF8String);
        return EX_DATAERR;
    }

    printf("%s %s restore from %s\n",
           STToolName.UTF8String, dryRun ? "dry run:" : "backup", STBackupPath.UTF8String);
    printf("taken: %s\n\n", [(backup[@"takenAt"] ?: @"?") description].UTF8String);

    NSUInteger restored = 0;
    NSUInteger unchanged = 0;
    NSUInteger skipped = 0;
    NSUInteger failed = 0;

    for (NSDictionary *entry in values) {
        if (![entry isKindOfClass:NSDictionary.class]) {
            continue;
        }
        NSString *name = entry[@"name"];
        if (![name isKindOfClass:NSString.class]) {
            continue;
        }
        id value = entry[@"value"];
        BOOL readOnly = [entry[@"readOnly"] boolValue] || ![value isKindOfClass:NSNumber.class];
        if (readOnly) {
            printf("  skipped   %s: read-only in this build\n", name.UTF8String);
            skipped++;
            continue;
        }
        long long target = [value longLongValue];

        long long current = 0;
        NSString *currentError = nil;
        BOOL haveCurrent = STKnobIntegerValue(name, &current, &currentError);

        if (dryRun) {
            printf("  would set %s = %lld (current %s)\n", name.UTF8String, target,
                   haveCurrent ? [[NSString stringWithFormat:@"%lld", current] UTF8String]
                               : "unreadable");
            continue;
        }
        if (haveCurrent && current == target) {
            printf("  already   %s = %lld\n", name.UTF8String, target);
            unchanged++;
            continue;
        }

        NSString *writeError = nil;
        int result = STWriteKnob(name, target, &writeError);
        if (result != 0) {
            printf("  FAILED    %s = %lld: %s\n", name.UTF8String, target,
                   writeError.UTF8String);
            failed++;
            continue;
        }
        long long back = 0;
        NSString *readError = nil;
        if (!STKnobIntegerValue(name, &back, &readError) || back != target) {
            printf("  MISMATCH  %s: wrote %lld, read back %s\n", name.UTF8String, target,
                   [NSString stringWithFormat:@"%lld", back].UTF8String);
            failed++;
            continue;
        }
        printf("  restored  %s: %lld -> %lld (verified)\n",
               name.UTF8String, haveCurrent ? current : 0, back);
        restored++;
    }

    printf("\n%lu restored, %lu already equal, %lu read-only skipped, %lu failed\n",
           (unsigned long)restored, (unsigned long)unchanged,
           (unsigned long)skipped, (unsigned long)failed);
    return failed == 0 ? EX_OK : EX_SOFTWARE;
}

#pragma mark - set

static BOOL STParseInteger(NSString *text, long long *value) {
    const char *cursor = text.UTF8String;
    if (!cursor || cursor[0] == '\0') {
        return NO;
    }
    errno = 0;
    char *end = NULL;
    long long parsed = strtoll(cursor, &end, 10);
    if (errno != 0 || end == cursor || (end && end[0] != '\0')) {
        return NO;
    }
    *value = parsed;
    return YES;
}

static BOOL STParseHexAddress(NSString *text, uint64_t *value) {
    const char *cursor = text.UTF8String;
    if (!cursor || cursor[0] == '\0') {
        return NO;
    }
    errno = 0;
    char *end = NULL;
    unsigned long long parsed = strtoull(cursor, &end, 16);
    if (errno != 0 || end == cursor || (end && end[0] != '\0')) {
        return NO;
    }
    *value = parsed;
    return YES;
}

static void STPrintKnobInfo(NSString *name) {
    NSString *canonical = STKnobCanonicalName(name);
    if (canonical) {
        name = canonical;
    }
    STItem *item = STProbeNamed(name);
    if (!item) {
        printf("unknown key %s\n", name.UTF8String);
        printf("keys are listed by `swaptune info`; kern.memorystatus_* may be written\n"
               "as memorystatus_* or without that prefix too\n");
        return;
    }
    NSString *reason = nil;
    BOOL writable = STKnobIsWritable(name, &reason);
    long long minimum = 0;
    long long maximum = 0;
    if (writable) {
        STKnobRange(name, &minimum, &maximum, NULL);
    }
    printf("key:         %s\n", name.UTF8String);
    printf("description: %s\n", item.note.UTF8String);
    printf("now:         %s\n",
           (item.present ? item.valueSummary : item.errorLabel).UTF8String);
    printf("writable:    %s\n", writable ? "yes (this tool's white-list; the kernel can still refuse)" : "no");
    if (writable) {
        printf("range:       %lld...%lld\n", minimum, maximum);
        printf("written as:  4-byte int via sysctlbyname\n");
        printf("if refused:  `swaptune kset %s <value>` writes the kernel variable the\n"
               "             sysctl reports instead (root; needs libjailbreak)\n",
               name.UTF8String);
    } else {
        printf("why not:     %s\n", reason.UTF8String);
    }
}

static int STRunSet(NSString *name, NSString *valueText, BOOL dryRun, BOOL showInfo) {
    NSString *canonical = STKnobCanonicalName(name);
    if (canonical) {
        name = canonical;
    }
    if (showInfo) {
        STPrintKnobInfo(name);
        return STProbeNamed(name) ? EX_OK : EX_USAGE;
    }

    NSString *reason = nil;
    if (!STKnobIsWritable(name, &reason)) {
        fprintf(stderr, "%s: %s is not writable: %s\n",
                STToolName.UTF8String, name.UTF8String, reason.UTF8String);
        return EX_USAGE;
    }
    if (!valueText) {
        fprintf(stderr, "%s: set needs a value\n", STToolName.UTF8String);
        return EX_USAGE;
    }

    long long minimum = 0;
    long long maximum = 0;
    STKnobRange(name, &minimum, &maximum, NULL);

    long long target = 0;
    if (!STParseInteger(valueText, &target)) {
        fprintf(stderr, "%s: %s is not an integer\n",
                STToolName.UTF8String, valueText.UTF8String);
        return EX_USAGE;
    }
    if (target < minimum || target > maximum) {
        fprintf(stderr, "%s: %lld is outside the accepted range %lld...%lld for %s\n",
                STToolName.UTF8String, target, minimum, maximum, name.UTF8String);
        return EX_USAGE;
    }

    long long current = 0;
    NSString *currentError = nil;
    BOOL haveCurrent = STKnobIntegerValue(name, &current, &currentError);
    if (!haveCurrent) {
        fprintf(stderr, "%s: %s\n", STToolName.UTF8String, currentError.UTF8String);
        return EX_UNAVAILABLE;
    }

    if (dryRun) {
        printf("dry run: would write %s = %lld (current %lld, accepted %lld...%lld)\n",
               name.UTF8String, target, current, minimum, maximum);
        printf("dry run: a backup of every tunable would be saved to %s first\n",
               STBackupPath.UTF8String);
        return EX_OK;
    }

    if (geteuid() != 0) {
        fprintf(stderr,
                "%s: set writes a sysctl and needs root (geteuid is %d); "
                "run it as root\n",
                STToolName.UTF8String, (int)geteuid());
        return EX_NOPERM;
    }

    NSString *error = nil;
    if (!STWriteBackup(&error)) {
        fprintf(stderr, "%s: no backup, no write: %s\n",
                STToolName.UTF8String, error.UTF8String);
        return EX_CANTCREAT;
    }
    printf("backup: %s\n", STBackupPath.UTF8String);

    int result = STWriteKnob(name, target, &error);
    if (result != 0) {
        fprintf(stderr, "%s: write refused: %s\n",
                STToolName.UTF8String, error.UTF8String);
        return (result == EPERM || result == EACCES) ? EX_NOPERM : EX_OSERR;
    }

    long long after = 0;
    NSString *readError = nil;
    if (!STKnobIntegerValue(name, &after, &readError)) {
        fprintf(stderr, "%s: wrote %lld but cannot read it back: %s\n",
                STToolName.UTF8String, target, readError.UTF8String);
        return EX_SOFTWARE;
    }
    if (after != target) {
        fprintf(stderr, "%s: wrote %lld, read back %lld: the kernel did not keep it\n",
                STToolName.UTF8String, target, after);
        return EX_SOFTWARE;
    }
    printf("%s: %lld -> %lld (verified)\n", name.UTF8String, current, after);
    return EX_OK;
}

#pragma mark - kset (kernel write)

// Locates one knob, confirms the address against the live sysctl value, writes
// it and reads it back. 0 when applied or already equal.
//
// The width comes from the sysctl too: only a 4-byte integer is located and
// written. An 8-byte knob is named as such and left alone — a 4-byte write
// would leave the high half of the old value in place while the read-back this
// tool does would still agree.
static int STKernelApplyOne(NSString *leaf, uint32_t want, BOOL dryRun) {
    NSString *key = [@"kern." stringByAppendingString:leaf];
    STItem *item = STProbeNamed(key);
    if (!item || !item.present) {
        fprintf(stderr, "%s: %s: %s\n", STToolName.UTF8String, leaf.UTF8String,
                item ? item.errorLabel.UTF8String : "not in the probe set");
        return 1;
    }
    // The locator verifies a variable with a 32-bit read, so an 8-byte knob
    // cannot be confirmed at all: say that here instead of letting the locator
    // report it as "not confirmed", and never write half of it.
    if (item.kind == STKindUInt64) {
        if (item.unsignedValue == (uint64_t)want) {
            printf("%s: already %u (an 8-byte knob)\n", leaf.UTF8String, want);
            return 0;
        }
        fprintf(stderr,
                "%s: %s: an 8-byte knob holding %llu; this build locates and writes "
                "4-byte knobs only, left alone\n",
                STToolName.UTF8String, leaf.UTF8String,
                (unsigned long long)item.unsignedValue);
        return 1;
    }
    if (item.kind != STKindInt) {
        fprintf(stderr, "%s: %s: holds a %s, not an integer; left alone\n",
                STToolName.UTF8String, leaf.UTF8String, item.typeLabel.UTF8String);
        return 1;
    }

    uint64_t address = 0;
    uint32_t sysctlValue = 0;
    int located = STLocateFindVariable(leaf.UTF8String, &address, &sysctlValue);
    if (located != 0) {
        fprintf(stderr, "%s: %s: not confirmed in the kernel, left alone\n",
                STToolName.UTF8String, leaf.UTF8String);
        return 1;
    }

    uint32_t current = 0;
    if (!STLocateRead32(address, &current)) {
        fprintf(stderr, "%s: %s: cannot read 0x%llx, left alone\n",
                STToolName.UTF8String, leaf.UTF8String, address);
        return 1;
    }
    if (current != sysctlValue) {
        fprintf(stderr,
                "%s: %s: 0x%llx holds %u but the sysctl reports %u, left alone\n",
                STToolName.UTF8String, leaf.UTF8String, address, current, sysctlValue);
        return 1;
    }
    if (current == want) {
        printf("%s: already %u (0x%llx)\n", leaf.UTF8String, want, address);
        return 0;
    }
    if (dryRun) {
        printf("%s: would write %u over %u at 0x%llx\n", leaf.UTF8String, want, current,
               address);
        return 0;
    }

    if (!STLocateWrite32(address, want)) {
        fprintf(stderr, "%s: %s: the write was refused\n",
                STToolName.UTF8String, leaf.UTF8String);
        return 1;
    }
    uint32_t after = 0;
    if (!STLocateRead32(address, &after) || after != want) {
        fprintf(stderr, "%s: %s: wrote %u, read back %u; restoring %u\n",
                STToolName.UTF8String, leaf.UTF8String, want, after, current);
        STLocateWrite32(address, current);
        return 1;
    }
    NSString *afterKey = [@"kern." stringByAppendingString:leaf];
    STItem *afterItem = STProbeNamed(afterKey);
    if (afterItem.present && afterItem.kind == STKindInt &&
        (uint32_t)(int)afterItem.signedValue != want) {
        fprintf(stderr, "%s: %s: kread32 holds %u but the sysctl reports %d; restoring %u\n",
                STToolName.UTF8String, leaf.UTF8String, after, (int)afterItem.signedValue,
                current);
        STLocateWrite32(address, current);
        return 1;
    }
    printf("%s: %u -> %u (kread32 agrees, sysctl agrees)\n",
           leaf.UTF8String, current, after);
    return 0;
}

typedef struct {
    const char *leaf;
    uint32_t value;
    /// The pane's switch that overrides value, or NULL for a fixed target.
    const char *setting;
} STApplyTarget;

// The values the porting guide targets on this device.
static const STApplyTarget STApplyTargets[] = {
    { "memorystatus_swap_all_apps", 1, "swap_all_apps" },
    { "memorystatus_freeze_private_shared_pages_ratio", 0, NULL },
    { "memorystatus_freeze_pages_max", 2147483647u, NULL },
    { "memorystatus_freeze_pages_min", 64, NULL },
    { "memorystatus_freeze_processes_max", 32, NULL },
    { "memorystatus_max_freeze_demotions_daily", 4, NULL },
    { "memorystatus_freeze_max_candidate_band", 40, NULL },
    { "memorystatus_freeze_min_processes", 0, NULL },
};

static const char *const STApplySysctlKeys[] = {
    "kern.memorystatus_apps_idle_delay_time",
    "kern.memorystatus_sysprocs_idle_delay_time",
};

// What the Settings pane stores: a JSON file the pane writes itself. A
// preferences domain is not enough — cfprefsd keeps a pane's write in its own
// memory and only writes the domain's plist out much later, so a daemon running
// as root, which reads the file, never saw a change made in Settings.
static NSString *STSettingsJSONPath(void) {
    return [@"/var/mobile/Library/Preferences"
        stringByAppendingPathComponent:
            [@(AXS_SWAPTUNE_PACKAGE_ID) stringByAppendingString:@".settings.json"]];
}

// The same read, also saying where the value came from: the pane's own file,
// the preferences plist a build before it wrote, the preferences domain, or
// nowhere (the caller's fallback). The pane shows this so a default cannot pass
// for a value the user chose.
static id STSettingObjectFrom(NSString *key, NSString **source) {
    NSData *json = [NSData dataWithContentsOfFile:STSettingsJSONPath()];
    if (json) {
        id object = [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL];
        if ([object isKindOfClass:NSDictionary.class]) {
            id value = ((NSDictionary *)object)[key];
            if (value) {
                if (source) {
                    *source = @"json";
                }
                return value;
            }
        }
    }
    // A build before this file kept the same two values in the preferences
    // domain: read that plist, and let CFPreferences answer when even it is gone.
    NSDictionary *stored = [NSDictionary dictionaryWithContentsOfFile:STPreferencesPath()];
    id value = stored[key];
    if (value) {
        if (source) {
            *source = @"plist";
        }
        return value;
    }
    CFPropertyListRef copied = CFPreferencesCopyValue(
        (__bridge CFStringRef)key, CFSTR(AXS_SWAPTUNE_PACKAGE_ID), CFSTR("mobile"),
        kCFPreferencesAnyHost);
    if (copied) {
        if (source) {
            *source = @"cfprefs";
        }
        return CFBridgingRelease(copied);
    }
    if (source) {
        *source = @"default";
    }
    return nil;
}

static id STSettingObject(NSString *key) {
    return STSettingObjectFrom(key, NULL);
}

static int STSettingInt(NSString *key, int fallback) {
    id value = STSettingObject(key);
    if ([value isKindOfClass:NSNumber.class]) {
        return [(NSNumber *)value intValue];
    }
    return fallback;
}

// The same, but saying whether the key was there at all: a read that fails must
// never look like the user having changed the setting back to the default.
static BOOL STSettingIntRead(NSString *key, int *value) {
    id object = STSettingObject(key);
    if (![object isKindOfClass:NSNumber.class]) {
        return NO;
    }
    if (value) {
        *value = [(NSNumber *)object intValue];
    }
    return YES;
}

// The value apply writes for one target: the pane's switch where the target has
// one, the fixed value otherwise. Comparing and applying both come through here,
// so a target cannot drift between `status` and `apply`.
static uint32_t STApplyTargetValue(const STApplyTarget *target) {
    if (target->setting == NULL) {
        return target->value;
    }
    NSString *key = [NSString stringWithUTF8String:target->setting];
    return STSettingInt(key, (int)target->value) ? 1u : 0u;
}

static int STApplyTargetCount(void) {
    return (int)(sizeof(STApplyTargets) / sizeof(STApplyTargets[0]));
}

// One swap file's size, measured on disk. 128 MiB is what this line of iOS
// uses and is the fallback for a boot where no swap file exists yet — the total
// is 0 then, so the fallback never changes a count.
static uint64_t STSwapFileBytes(void) {
    uint64_t size = STSwapFileSizeBytes();
    return size ? size : (128ull << 20);
}

// The kernel's swap files in use right now, from the total vm.swapusage reports.
static unsigned STKernelSwapFiles(uint64_t *totalBytes) {
    STItem *usage = STProbeNamed(@"vm.swapusage");
    uint64_t total = usage.present ? usage.swapTotalBytes : 0;
    if (totalBytes) {
        *totalBytes = total;
    }
    uint64_t perFile = STSwapFileBytes();
    return total ? (unsigned)((total + perFile - 1) / perFile) : 0;
}

#pragma mark - status

typedef struct {
    int applied;
    int pending;
    int unknown;
} STStatusCounts;

// One target against the sysctl the kernel answers right now. This reads only
// the sysctl, so status works without root even though apply cannot.
static void STStatusCheck(NSString *key, long long want, NSMutableArray *rows,
                          STStatusCounts *counts) {
    STItem *item = STProbeNamed(key);
    NSMutableDictionary *row = [NSMutableDictionary dictionary];
    row[@"key"] = key;
    row[@"target"] = @(want);

    if (!item || !item.present) {
        row[@"state"] = @"unknown";
        row[@"current"] = [NSNull null];
        row[@"error"] = item ? item.errorLabel : @"not in the probe set";
        counts->unknown++;
    } else if (item.kind != STKindInt && item.kind != STKindUInt64) {
        row[@"state"] = @"unknown";
        row[@"current"] = [NSNull null];
        row[@"error"] = [NSString stringWithFormat:@"holds a %@", item.typeLabel];
        counts->unknown++;
    } else if (item.signedValue == want) {
        row[@"state"] = @"applied";
        row[@"current"] = @(item.signedValue);
        counts->applied++;
    } else {
        row[@"state"] = @"pending";
        row[@"current"] = @(item.signedValue);
        counts->pending++;
    }
    if (rows) {
        [rows addObject:row];
    }
}

// Every target apply writes, in the same order, with the pane's switch folded
// in where apply folds it in.
static void STStatusCollect(NSMutableArray *rows, STStatusCounts *counts) {
    memset(counts, 0, sizeof(*counts));
    for (int index = 0; index < STApplyTargetCount(); index++) {
        uint32_t want = STApplyTargetValue(&STApplyTargets[index]);
        STStatusCheck([@"kern." stringByAppendingString:@(STApplyTargets[index].leaf)],
                      (long long)want, rows, counts);
    }
    for (size_t index = 0;
         index < sizeof(STApplySysctlKeys) / sizeof(STApplySysctlKeys[0]); index++) {
        STStatusCheck(@(STApplySysctlKeys[index]), 0, rows, counts);
    }
}

// The capacity the pane asks for, in files, clamped the way apply clamps it.
// Rounded up: a capacity that is not a whole number of files still needs the
// file it partly fills.
static int STCapacityFilesSetting(void) {
    uint64_t perFileMB = STSwapFileBytes() >> 20;
    if (perFileMB == 0) {
        perFileMB = 128;
    }
    int capacity = STSettingInt(@"capacity_mb", 1024);
    if (capacity < 1) {
        return 1;
    }
    long long config = ((long long)capacity + (long long)perFileMB - 1) /
                       (long long)perFileMB;
    if (config < 1) {
        return 1;
    }
    return config > 32 ? 32 : (int)config;
}

// What the daemon's last apply did, left where the Settings pane can read it:
// the failures it saw, the counts its own comparison found, why each swap item
// was or was not written, where the capacity setting came from, and the swap
// capacity both sides believe in. Written after every apply, never on a dry run.
static void STWriteApplyStatus(int failures, int memoryStatusFailures, int swapFailures,
                               NSString *reclaimResult, NSString *configResult,
                               NSString *settingsSource) {
    NSMutableArray *rows = [NSMutableArray array];
    STStatusCounts counts;
    STStatusCollect(rows, &counts);
    uint64_t swapTotal = 0;
    unsigned kernelFiles = STKernelSwapFiles(&swapTotal);

    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    NSDictionary *status = @{
        @"tool": STToolName,
        @"version": STVersionString(),
        @"build": STBuildString(),
        @"takenAt": [formatter stringFromDate:[NSDate date]],
        @"failures": @(failures),
        @"memorystatusFailures": @(memoryStatusFailures),
        @"swapFailures": @(swapFailures),
        // One tag per swap item, so the pane can name the reason instead of only
        // repeating a count: "disabled", "no-triple", "no-pair", "refused",
        // "shrink", "range", "dry-run" or "applied".
        @"swapReclaim": reclaimResult ?: @"unknown",
        @"swapConfig": @{
            @"result": configResult ?: @"unknown",
            @"wanted": @(STCapacityFilesSetting()),
            @"kernelFiles": @(kernelFiles),
        },
        @"settingsSource": settingsSource ?: @"unknown",
        @"applied": @(counts.applied),
        @"pending": @(counts.pending),
        @"unknown": @(counts.unknown),
        @"capacityMB": @(STSettingInt(@"capacity_mb", 1024)),
        @"capacityFiles": @(STCapacityFilesSetting()),
        @"swapFileMB": @((int)(STSwapFileBytes() >> 20)),
        @"kernelFiles": @(kernelFiles),
        @"protected": @(STBandProtectedIdentifiers().count),
    };
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:status
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    if (!data || ![data writeToFile:STStatusPath atomically:YES]) {
        // The pane shows "no status file" then; say why in the daemon's log.
        fprintf(stderr, "%s: cannot write %s\n", STToolName.UTF8String,
                STStatusPath.UTF8String);
        return;
    }
    // The pane runs as mobile and has to be able to read it.
    chmod(STStatusPath.fileSystemRepresentation, 0644);
    if (geteuid() == 0) {
        chown(STStatusPath.fileSystemRepresentation, 501, 501);
    }
}

static int STRunStatus(BOOL asJSON) {
    NSMutableArray *rows = [NSMutableArray array];
    STStatusCounts counts;
    STStatusCollect(rows, &counts);
    int capacity = STSettingInt(@"capacity_mb", 1024);
    int files = STCapacityFilesSetting();
    unsigned kernelFiles = STKernelSwapFiles(NULL);

    if (asJSON) {
        uint64_t perFile = STSwapFileBytes();
        NSDictionary *summary = @{
            @"items": rows,
            @"applied": @(counts.applied),
            @"pending": @(counts.pending),
            @"unknown": @(counts.unknown),
            @"capacity": @{
                @"mb": @(capacity),
                @"files": @(files),
                @"fileSizeMB": @((int)(perFile >> 20)),
                @"kernelFiles": @(kernelFiles),
                @"kernelMB": @(kernelFiles * (unsigned)(perFile >> 20)),
            },
        };
        NSError *error = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:summary
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:&error];
        if (!data) {
            fprintf(stderr, "%s: cannot encode the status: %s\n", STToolName.UTF8String,
                    error.localizedDescription.UTF8String);
            return EX_SOFTWARE;
        }
        fwrite(data.bytes, 1, data.length, stdout);
        fputc('\n', stdout);
        return counts.pending ? EX_SOFTWARE : EX_OK;
    }

    NSUInteger width = 0;
    for (NSDictionary *row in rows) {
        width = MAX(width, [row[@"key"] length]);
    }
    printf("%s %s status\n\n", STToolName.UTF8String, AXS_SWAPTUNE_VERSION);
    for (NSDictionary *row in rows) {
        NSString *key = row[@"key"];
        NSString *state = row[@"state"];
        if ([state isEqualToString:@"applied"]) {
            printf("  %-*s  applied  %lld\n", (int)width, key.UTF8String,
                   [row[@"target"] longLongValue]);
        } else if ([state isEqualToString:@"pending"]) {
            printf("  %-*s  pending  %lld now, want %lld\n", (int)width, key.UTF8String,
                   [row[@"current"] longLongValue], [row[@"target"] longLongValue]);
        } else {
            NSString *reason = [row[@"error"] isKindOfClass:NSString.class]
                ? row[@"error"] : @"not readable";
            printf("  %-*s  unknown  %s\n", (int)width, key.UTF8String,
                   reason.UTF8String);
        }
    }
    uint64_t perFileMB = STSwapFileBytes() >> 20;
    printf("\nthe pane asks for %d MB: %d swap file(s) of %llu MiB; the kernel holds "
           "%u (%u MB) right now\n", capacity, files,
           (unsigned long long)perFileMB, kernelFiles,
           (unsigned)(kernelFiles * (unsigned)perFileMB));
    if (kernelFiles > 0 && kernelFiles < (unsigned)files) {
        printf("the kernel grows towards the ceiling as apps need it\n");
    } else if (kernelFiles > (unsigned)files) {
        printf("more files than the ceiling are in use: the extra ones go away at the "
               "next reboot\n");
    }
    printf("the kernel's own ceiling and the reclaim thresholds are readable only as "
           "root (`swaptune swapfind`)\n");
    printf("%d applied, %d pending, %d unknown\n", counts.applied, counts.pending,
           counts.unknown);
    return counts.pending ? EX_SOFTWARE : EX_OK;
}

// Re-applies every target. Runs at boot from the launch daemon, so it says what
// it did line by line and exits non-zero if anything could not be confirmed.
static int STApplyRun(BOOL dryRun) {
    // A dry run locates the same kernel variables the real pass writes, so it
    // needs the same access: without root libjailbreak refuses and every target
    // would be reported as unconfirmed.
    if (geteuid() != 0) {
        fprintf(stderr,
                "%s: apply locates kernel variables and needs root (geteuid is %d)%s\n",
                STToolName.UTF8String, (int)geteuid(),
                dryRun ? "; a dry run needs it too" : "");
        return EX_NOPERM;
    }
    printf("%s %s: apply%s\n", STToolName.UTF8String, AXS_SWAPTUNE_VERSION,
           dryRun ? " (dry run)" : "");
    BOOL timing = getenv("SWAPTUNE_APPLY_TIMING") != NULL;
    double started = STMonotonicNow();

    // Started from the boot daemon this can run before libjailbreak answers;
    // wait for it here rather than failing and leaving the job to be respawned.
    if (!dryRun) {
        for (int attempt = 0; attempt < 20; attempt++) {
            if (STKernelLoad(NULL)) {
                break;
            }
            sleep(3);
        }
    }

    int failures = 0;
    for (int index = 0; index < STApplyTargetCount(); index++) {
        failures += STKernelApplyOne(@(STApplyTargets[index].leaf),
                                     STApplyTargetValue(&STApplyTargets[index]), dryRun);
    }

    for (int index = 0; index < (int)(sizeof(STApplySysctlKeys) / sizeof(STApplySysctlKeys[0]));
         index++) {
        NSString *key = @(STApplySysctlKeys[index]);
        long long current = 0;
        NSString *error = nil;
        if (!STKnobIntegerValue(key, &current, &error)) {
            fprintf(stderr, "%s: %s: %s\n", STToolName.UTF8String, key.UTF8String,
                    error.UTF8String);
            failures++;
            continue;
        }
        if (current == 0) {
            printf("%s: already 0\n", key.UTF8String);
            continue;
        }
        if (dryRun) {
            printf("%s: would write 0 over %lld\n", key.UTF8String, current);
            continue;
        }
        if (STWriteKnob(key, 0, &error) != 0) {
            fprintf(stderr, "%s: %s: %s\n", STToolName.UTF8String, key.UTF8String,
                    error.UTF8String);
            failures++;
            continue;
        }
        printf("%s: %lld -> 0\n", key.UTF8String, current);
    }

    printf("%s: memorystatus pass done\n", STToolName.UTF8String);

    // The swap file thresholds and the file-count ceiling reset at boot too; the
    // ceiling follows the pane's capacity choice (one file is 128 MiB).
    int memoryStatusFailures = failures;
    if (STLocateSwapNoReclaim(dryRun) != 0) {
        failures++;
    }
    // The original's own bound: 4 GB, 32 files of 128 MiB.
    int config = STCapacityFilesSetting();
    int configured = STLocateSwapSetConfig((uint32_t)config, dryRun);
    if (configured != 0 && configured != STLocateSwapSkipped) {
        failures++;
    }

    // Protected apps keep band 95 so the freezer leaves them alone. A process
    // that refuses is reported, not counted: a refusal that never clears would
    // otherwise keep every later apply looking failed.
    if (!dryRun) {
        int refused = 0;
        int changed = STBandEnforceProtected(95, &refused);
        if (changed || refused) {
            printf("protected apps: %d process(es) at band 95, %d refused\n",
                   changed, refused);
        }
    }

    printf("%s: %d failure(s) (%d memorystatus, %d swap)\n", STToolName.UTF8String,
           failures, memoryStatusFailures, failures - memoryStatusFailures);
    if (timing) {
        printf("%s: apply took %.2f s\n", STToolName.UTF8String,
               STMonotonicNow() - started);
    }
    if (!dryRun) {
        // The pane shows this instead of guessing from the settings it stored.
        NSString *settingsSource = nil;
        STSettingObjectFrom(@"capacity_mb", &settingsSource);
        STWriteApplyStatus(failures, memoryStatusFailures,
                           failures - memoryStatusFailures,
                           STLocateSwapReclaimResult(), STLocateSwapConfigResult(),
                           settingsSource);
    }
    return failures == 0 ? EX_OK : EX_SOFTWARE;
}

static int STRunKSet(NSString *keyText, NSString *valueText, BOOL dryRun) {
    // The kernel variable is named by the oid's leaf: "memorystatus_freeze_pages_min".
    // Accept the table's full spelling and the shortest form alike, so the guide's
    // examples and a script written against `swaptune info` both work.
    NSString *canonical = STKnobCanonicalName(keyText);
    NSString *leaf = canonical ?: keyText;
    if ([leaf hasPrefix:@"kern."]) {
        leaf = [leaf substringFromIndex:5];
    }
    if (leaf.length == 0 || !valueText) {
        fprintf(stderr, "%s: usage: swaptune kset <key> <value> [--dry-run]\n",
                STToolName.UTF8String);
        return EX_USAGE;
    }
    long long target = 0;
    if (!STParseInteger(valueText, &target) || target < 0 || target > 0xFFFFFFFFLL) {
        fprintf(stderr, "%s: %s is not a 32-bit unsigned integer\n",
                STToolName.UTF8String, valueText.UTF8String);
        return EX_USAGE;
    }
    if (geteuid() != 0) {
        fprintf(stderr,
                "%s: kset locates a kernel variable and needs root (geteuid is %d)%s\n",
                STToolName.UTF8String, (int)geteuid(),
                dryRun ? "; a dry run needs it too" : "");
        return EX_NOPERM;
    }
    return STKernelApplyOne(leaf, (uint32_t)target, dryRun) == 0 ? EX_OK : EX_SOFTWARE;
}

#pragma mark - band / protect

static int STRunBand(NSArray<NSString *> *words, BOOL dryRun) {
    if (words.count != 2) {
        fprintf(stderr, "%s: usage: swaptune band <pid> <value> [--dry-run]\n",
                STToolName.UTF8String);
        return EX_USAGE;
    }
    long long pid = 0;
    long long band = 0;
    if (!STParseInteger(words[0], &pid) || pid <= 0 ||
        !STParseInteger(words[1], &band) || band < 0 || band > 100) {
        fprintf(stderr, "%s: band takes a pid and a value 0...100\n",
                STToolName.UTF8String);
        return EX_USAGE;
    }
    if (!STBandSupported()) {
        fprintf(stderr,
                "%s: the memorystatus band call is verified on iOS 16 and later only; "
                "refusing on iOS %d (SWAPTUNE_ALLOW_BAND=1 overrides)\n",
                STToolName.UTF8String,
                (int)NSProcessInfo.processInfo.operatingSystemVersion.majorVersion);
        return EX_UNAVAILABLE;
    }
    NSString *bundleIdentifier = STBandBundleIdentifierForPid((pid_t)pid);
    if (dryRun) {
        if (bundleIdentifier) {
            printf("pid %lld (%s): would set band %lld\n", pid, bundleIdentifier.UTF8String,
                   band);
        } else {
            printf("pid %lld: would set band %lld\n", pid, band);
        }
        printf("dry run: nothing written\n");
        return EX_OK;
    }
    if (geteuid() != 0) {
        fprintf(stderr, "%s: band needs root\n", STToolName.UTF8String);
        return EX_NOPERM;
    }
    int result = STBandSet((pid_t)pid, (uint32_t)band);
    if (result != 0) {
        fprintf(stderr, "%s: pid %lld: memorystatus_control answered %d (%s)\n",
                STToolName.UTF8String, pid, result, strerror(result));
        return EX_SOFTWARE;
    }
    if (bundleIdentifier) {
        printf("pid %lld (%s): band %lld\n", pid, bundleIdentifier.UTF8String, band);
    } else {
        printf("pid %lld: band %lld\n", pid, band);
    }
    printf("band set\n");
    return EX_OK;
}

static int STRunProtect(NSArray<NSString *> *words, BOOL dryRun) {
    if (words.count == 0 || [words[0] isEqualToString:@"list"]) {
        NSArray<NSString *> *identifiers = STBandProtectedIdentifiers();
        if (identifiers.count == 0) {
            printf("no protected apps\n");
            return EX_OK;
        }
        for (NSString *identifier in identifiers) {
            printf("%s\n", identifier.UTF8String);
        }
        return EX_OK;
    }
    NSString *subcommand = words[0];
    if ([subcommand isEqualToString:@"add"] || [subcommand isEqualToString:@"remove"]) {
        if (words.count != 2) {
            fprintf(stderr, "%s: usage: swaptune protect %s <bundle id>\n",
                    STToolName.UTF8String, subcommand.UTF8String);
            return EX_USAGE;
        }
        if (dryRun) {
            printf("dry run: would %s %s\n", subcommand.UTF8String,
                   words[1].UTF8String);
            return EX_OK;
        }
        NSString *error = nil;
        BOOL ok = [subcommand isEqualToString:@"add"]
            ? STBandAddProtected(words[1], &error)
            : STBandRemoveProtected(words[1], &error);
        if (!ok) {
            fprintf(stderr, "%s: %s\n", STToolName.UTF8String, error.UTF8String);
            return EX_SOFTWARE;
        }
        printf("%s %s\n", subcommand.UTF8String, words[1].UTF8String);
        return EX_OK;
    }
    if ([subcommand isEqualToString:@"apply"]) {
        if (words.count != 1) {
            fprintf(stderr, "%s: usage: swaptune protect apply\n", STToolName.UTF8String);
            return EX_USAGE;
        }
        if (dryRun) {
            printf("dry run: would set band 95 on every protected app that is running\n");
            return EX_OK;
        }
        if (geteuid() != 0) {
            fprintf(stderr, "%s: protect apply needs root\n", STToolName.UTF8String);
            return EX_NOPERM;
        }
        if (!STBandSupported()) {
            fprintf(stderr,
                    "%s: the memorystatus band call is verified on iOS 16 and later only; "
                    "nothing set (SWAPTUNE_ALLOW_BAND=1 overrides)\n",
                    STToolName.UTF8String);
            return EX_UNAVAILABLE;
        }
        int failed = 0;
        int changed = STBandEnforceProtected(95, &failed);
        printf("%d process(es) moved to band 95, %d refused\n", changed, failed);
        return failed == 0 ? EX_OK : EX_SOFTWARE;
    }
    fprintf(stderr, "%s: usage: swaptune protect [list] | add <id> | remove <id> | apply\n",
            STToolName.UTF8String);
    return EX_USAGE;
}

// What the Settings pane stores, as the tool sees it.
static int STRunSettings(NSArray<NSString *> *words) {
    if (words.count != 0) {
        fprintf(stderr, "%s: usage: swaptune settings\n", STToolName.UTF8String);
        return EX_USAGE;
    }
    int capacity = STSettingInt(@"capacity_mb", 1024);
    int swapAll = STSettingInt(@"swap_all_apps", 1);
    uint64_t perFileMB = STSwapFileBytes() >> 20;
    printf("capacity_mb    %d (%d swap file(s) of %llu MiB at most, applied as %d; "
           "the kernel holds %u)\n", capacity,
           perFileMB ? (int)((uint64_t)MAX(capacity, 0) / perFileMB) : 0,
           (unsigned long long)perFileMB, STCapacityFilesSetting(),
           STKernelSwapFiles(NULL));
    printf("swap_all_apps  %d (%s)\n", swapAll, swapAll ? "on" : "off");
    NSArray<NSString *> *identifiers = STBandProtectedIdentifiers();
    printf("protected      %lu app(s)\n", (unsigned long)identifiers.count);
    for (NSString *identifier in identifiers) {
        printf("  %s\n", identifier.UTF8String);
    }
    NSMutableArray *rows = [NSMutableArray array];
    STStatusCounts counts;
    STStatusCollect(rows, &counts);
    printf("kernel         %d applied, %d pending, %d unreadable (`swaptune status`)\n",
           counts.applied, counts.pending, counts.unknown);

    // The daemon's own account of its last pass: the only place a failure that
    // did not clear shows up outside the log.
    NSData *statusData = [NSData dataWithContentsOfFile:STStatusPath];
    id statusObject = statusData
        ? [NSJSONSerialization JSONObjectWithData:statusData options:0 error:NULL]
        : nil;
    if ([statusObject isKindOfClass:NSDictionary.class]) {
        NSDictionary *status = statusObject;
        printf("last apply     %s · %d applied, %d pending, %d failure(s)\n",
               [(status[@"takenAt"] ?: @"?") description].UTF8String,
               [status[@"applied"] intValue], [status[@"pending"] intValue],
               [status[@"failures"] intValue]);
    } else {
        printf("last apply     no status file; the daemon has not applied yet\n");
    }
    return EX_OK;
}

#pragma mark - report

// One transcript for adapting this build to somebody else's device: the device
// facts, the read-only commands, the dry runs and the daemon's log tail, in the
// order the porting guide asks for them. The kernel parts keep their own root
// requirement; without root the report says what it skipped and still finishes,
// so a recipient who is not root yet gets a useful file.

static void STReportSection(const char *title) {
    printf("\n=== %s ===\n", title);
    fflush(stdout);
}

static void STReportSysctl(const char *name) {
    char value[256];
    size_t size = sizeof(value);
    if (sysctlbyname(name, value, &size, NULL, 0) == 0 && size > 0) {
        printf("%s: %.*s\n", name, (int)strnlen(value, sizeof(value)), value);
    } else {
        printf("%s: unreadable (%s)\n", name, strerror(errno));
    }
}

// The last 4 KiB of the daemon's log: enough for the boot pass and whatever the
// watcher said after it, and small enough to paste.
static void STReportLogTail(void) {
    NSString *path = @"/var/log/swaptune-apply.log";
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (handle == nil) {
        printf("no %s (the daemon has not started yet)\n", path.UTF8String);
        return;
    }
    unsigned long long size = [handle seekToEndOfFile];
    const unsigned long long window = 4096;
    if (size > window) {
        [handle seekToFileOffset:size - window];
    }
    NSData *data = [handle readDataToEndOfFile];
    [handle closeFile];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text == nil) {
        printf("%llu bytes, not UTF-8 text\n", size);
        return;
    }
    printf("%llu bytes, last %llu:\n%s", size, (unsigned long long)data.length,
           text.UTF8String);
    if (text.length == 0 || [text hasSuffix:@"\n"] == NO) {
        printf("\n");
    }
}

static int STRunReport(void) {
    BOOL root = geteuid() == 0;

    printf("swaptune report\n");
    printf("version: %s build %s\n", AXS_SWAPTUNE_VERSION, AXS_SWAPTUNE_BUILD_ID);
    char when[64] = "?";
    time_t now = time(NULL);
    struct tm broken;
    if (localtime_r(&now, &broken) != NULL) {
        strftime(when, sizeof(when), "%Y-%m-%d %H:%M:%S %Z", &broken);
    }
    printf("taken: %s\n", when);
    printf("uid: %d (%s)\n", (int)geteuid(),
           root ? "root: kernel parts below are included"
                : "not root: the kernel parts below are skipped; run as root and "
                  "repeat for a complete report");
    STReportSysctl("hw.machine");
    STReportSysctl("hw.model");
    STReportSysctl("kern.osversion");
    STReportSysctl("kern.osproductversion");
    STReportSysctl("kern.osrelease");

    NSString *bootstrap = AxsSwapTuneBootstrapRoot();
    printf("jbroot (from this binary's path): %s\n",
           bootstrap ? bootstrap.UTF8String : "unknown");
    printf("binary: %s\n",
           NSProcessInfo.processInfo.arguments.firstObject.UTF8String ?: "unknown");
    if (root) {
        printf("libjailbreak: %s\n",
               STKernelLoad(NULL)
                   ? (STKernelLibraryPath().UTF8String ?: "loaded, path unknown")
                   : "did not load; the kernel parts below cannot work");
    } else {
        printf("libjailbreak: not checked without root\n");
    }
    fflush(stdout);

    STReportSection("check");
    printf("exit %d\n", STRunCheck());

    if (root) {
        STReportSection("klocate (read-only)");
        printf("exit %d\n", STLocateRun());
        STReportSection("swapfind (read-only)");
        printf("exit %d\n", STLocateSwapRun());
    } else {
        STReportSection("klocate / swapfind");
        printf("skipped: needs root\n");
    }

    STReportSection("status");
    printf("exit %d\n", STRunStatus(NO));

    STReportSection("settings");
    printf("exit %d\n", STRunSettings(@[]));

    if (root) {
        STReportSection("apply --dry-run (writes nothing)");
        printf("exit %d\n", STApplyRun(YES));
        STReportSection("clean --dry-run (writes nothing)");
        printf("exit %d\n", STSwapFilesCleanRun(YES));
    } else {
        STReportSection("apply --dry-run / clean --dry-run");
        printf("skipped: needs root\n");
    }

    STReportSection("daemon log tail");
    STReportLogTail();
    printf("\nend of report\n");
    return EX_OK;
}

// The daemon writes its log through stdout, opened append; truncating the file
// under it keeps that descriptor valid and the next line lands at the start.
static void STTrimOwnLog(void) {
    const char *path = "/var/log/swaptune-apply.log";
    struct stat info;
    if (stat(path, &info) != 0 || info.st_size < 2 * 1024 * 1024) {
        return;
    }
    fflush(stdout);
    if (truncate(path, 0) == 0) {
        printf("swaptune: log rotated at 2 MiB\n");
        fflush(stdout);
    }
}

#pragma mark - watch (resident)

// Waits up to `seconds` for the settings file to change, and says whether it
// did. kqueue watches the file the pane writes, so a row touched in Settings is
// applied at once instead of at the next pass; the pane replaces the file on
// every save, which closes the watch, and the next call opens the new one.
static BOOL STWaitForSettingsChange(long long seconds) {
    static int queue = -1;
    static int watch = -1;
    if (queue < 0) {
        queue = kqueue();
        if (queue < 0) {
            sleep((unsigned)seconds);
            return NO;
        }
    }
    if (watch < 0) {
        watch = open(STSettingsJSONPath().fileSystemRepresentation, O_EVTONLY);
        if (watch >= 0) {
            struct kevent change;
            EV_SET(&change, (uintptr_t)watch, EVFILT_VNODE, EV_ADD | EV_CLEAR,
                   NOTE_WRITE | NOTE_EXTEND | NOTE_RENAME | NOTE_DELETE | NOTE_ATTRIB,
                   0, NULL);
            if (kevent(queue, &change, 1, NULL, 0, NULL) != 0) {
                close(watch);
                watch = -1;
            }
        }
        if (watch < 0) {
            // No settings file yet, so there is nothing to watch: wait the pass out.
            sleep((unsigned)seconds);
            return NO;
        }
    }

    struct timespec timeout = { (time_t)seconds, 0 };
    struct kevent event;
    int count = kevent(queue, NULL, 0, &event, 1, &timeout);
    if (count > 0) {
        close(watch);
        watch = -1;
        // The write that raised the event may still be finishing.
        usleep(200000);
        return YES;
    }
    if (count < 0) {
        // A queue that fails would otherwise turn this into a busy loop.
        close(watch);
        watch = -1;
        sleep((unsigned)seconds);
    }
    return NO;
}

// The author's daemon keeps a loop that re-raises the band of protected apps, so
// an app started after boot still gets it. watch does the same: one apply, then
// the band pass every interval.
static int STRunWatch(NSArray<NSString *> *words, BOOL dryRun) {
    long long interval = 15;
    if (words.count > 1 || (words.count == 1 && (!STParseInteger(words[0], &interval) ||
                                                 interval < 5 || interval > 3600))) {
        fprintf(stderr, "%s: usage: swaptune watch [seconds 5...3600]\n",
                STToolName.UTF8String);
        return EX_USAGE;
    }
    if (dryRun) {
        printf("dry run: would apply once, then raise the band of protected apps every "
               "%llds\n", interval);
        return EX_OK;
    }
    if (geteuid() != 0) {
        fprintf(stderr, "%s: watch needs root\n", STToolName.UTF8String);
        return EX_NOPERM;
    }

    int applied = STApplyRun(NO);
    if (applied != EX_OK) {
        printf("%s: apply reported a failure at start; still watching bands\n",
               STToolName.UTF8String);
    }
    // One clean-up per boot: the swap files the boots before this one left in
    // /private/var/vm are dead storage each and nothing else ever removes them.
    // A refusal is reported and retried at the next periodic re-check instead of
    // waiting for the next boot.
    BOOL swapFilesCleaned = STSwapFilesCleanRun(NO) == 0;
    if (!swapFilesCleaned) {
        printf("%s: the swap files earlier boots left behind were not removed; "
               "trying again at the next periodic re-check\n", STToolName.UTF8String);
        fflush(stdout);
    }
    int lastSwapAll = STSettingInt(@"swap_all_apps", 1) ? 1 : 0;
    int lastCapacity = STSettingInt(@"capacity_mb", 1024);
    // A boot that comes before libjailbreak answers leaves the first apply
    // unconfirmed. It is retried on a doubling interval instead of waiting for
    // the half-hourly re-check, and it settles down again once it goes through.
    long long retryPasses = 1;
    long long passesUntilRetry = applied == EX_OK ? -1 : 1;
    // Every this many passes (15 s each, so 30 minutes by default) the whole
    // target set is checked again: another tool, or a path the kernel resets,
    // is repaired without waiting for the next boot. apply writes only what
    // differs, so an unchanged pass costs a few reads.
    long long recheckPasses = 120;
    const char *recheckEnv = getenv("SWAPTUNE_RECHECK_PASSES");
    if (recheckEnv) {
        long long parsed = 0;
        if (STParseInteger(@(recheckEnv), &parsed) && parsed >= 1 && parsed <= 100000) {
            recheckPasses = parsed;
        }
    }
    long long passes = 0;
    for (;;) {
        // One pool per pass: launchd gives this daemon a 6 MB jetsam limit, and
        // every pass builds sets, arrays and path strings. Without a pool of its
        // own the loop would hold all of them until the process exits.
        @autoreleasepool {
        // The pane writes these; pick a change up here instead of waiting for boot.
        // A failed read is not a change, so the last values stay until one lands.
        BOOL appliedThisPass = NO;
        int swapAll = 0;
        int capacity = 0;
        BOOL readSwapAll = STSettingIntRead(@"swap_all_apps", &swapAll);
        BOOL readCapacity = STSettingIntRead(@"capacity_mb", &capacity);
        if (readSwapAll && readCapacity &&
            (swapAll != lastSwapAll || capacity != lastCapacity)) {
            printf("%s: settings changed: capacity %d MB, swap all apps %s; "
                   "re-applying\n", STToolName.UTF8String,
                   capacity, swapAll ? "on" : "off");
            fflush(stdout);
            // Only remember the new settings once they are in place: a failed
            // pass (libjailbreak not up yet after a re-jailbreak, say) is retried.
            if (STApplyRun(NO) == EX_OK) {
                lastSwapAll = swapAll;
                lastCapacity = capacity;
                passesUntilRetry = -1;
                retryPasses = 1;
                appliedThisPass = YES;
            } else {
                printf("swaptune: re-apply did not confirm; retrying next pass\n");
                fflush(stdout);
                // Two, not one: the retry branch below counts down once in this
                // same pass, and one would make it apply a second time here.
                passesUntilRetry = 2;
                retryPasses = 1;
            }
        }

        int refused = 0;
        int changed = STBandEnforceProtected(95, &refused);
        if (changed || refused) {
            printf("protected: %d process(es) raised to band 95, %d refused\n",
                   changed, refused);
            fflush(stdout);
        }
        if (!appliedThisPass && passesUntilRetry > 0 && --passesUntilRetry == 0) {
            if (STApplyRun(NO) == EX_OK) {
                passesUntilRetry = -1;
                retryPasses = 1;
                int swapAllNow = 0;
                int capacityNow = 0;
                if (STSettingIntRead(@"swap_all_apps", &swapAllNow) &&
                    STSettingIntRead(@"capacity_mb", &capacityNow)) {
                    lastSwapAll = swapAllNow;
                    lastCapacity = capacityNow;
                }
                printf("the target values are in place again\n");
            } else {
                retryPasses = MIN(retryPasses * 2, recheckPasses);
                passesUntilRetry = retryPasses;
                printf("still not confirmed; next retry in %lld pass(es)\n", retryPasses);
            }
            fflush(stdout);
        }
        // Sleeps until the interval is up or the pane rewrites the settings file.
        STWaitForSettingsChange(interval);

        passes++;
        if (passes % recheckPasses == 0) {
            printf("periodic re-check of the target values\n");
            fflush(stdout);
            if (STApplyRun(NO) != EX_OK) {
                printf("swaptune: periodic re-check did not confirm; retrying next one\n");
                fflush(stdout);
            }
            // A clean-up that failed at boot had nothing to do with the knobs:
            // it is retried here until it goes through.
            if (!swapFilesCleaned && STSwapFilesCleanRun(NO) == 0) {
                swapFilesCleaned = YES;
                printf("the swap files earlier boots left behind are gone\n");
                fflush(stdout);
            }
        }
        // The daemon's own log grows forever otherwise; keep the last few MB.
        if (passes % 20 == 0) {
            STTrimOwnLog();
        }
        } // @autoreleasepool: everything this pass built goes here
    }
}

#pragma mark - main

int main(int argc, char *argv[]) {
    (void)argc;
    (void)argv;
    // The launch daemon's stdout is a file, which stdio would buffer in 4 KiB
    // blocks: the boot pass would only reach the log much later, if at all.
    setvbuf(stdout, NULL, _IOLBF, 0);
    @autoreleasepool {
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        NSString *command = nil;
        NSMutableArray<NSString *> *words = [NSMutableArray array];
        BOOL asJSON = NO;
        BOOL dryRun = NO;
        BOOL showInfo = NO;

        for (NSUInteger index = 1; index < arguments.count; index++) {
            NSString *argument = arguments[index];
            if ([argument isEqualToString:@"--version"]) {
                printf("%s %s (%s)\n", STToolName.UTF8String, AXS_SWAPTUNE_VERSION, AXS_SWAPTUNE_BUILD_ID);
                return EX_OK;
            }
            if ([argument isEqualToString:@"--help"] || [argument isEqualToString:@"-h"]) {
                STPrintUsage(stdout);
                return EX_OK;
            }
            if ([argument isEqualToString:@"--json"] || [argument isEqualToString:@"-j"]) {
                asJSON = YES;
                continue;
            }
            if ([argument isEqualToString:@"--dry-run"] || [argument isEqualToString:@"-n"]) {
                dryRun = YES;
                continue;
            }
            if ([argument isEqualToString:@"--info"]) {
                showInfo = YES;
                continue;
            }
            if ([argument hasPrefix:@"-"]) {
                fprintf(stderr, "%s: unknown option %s\n",
                        STToolName.UTF8String, argument.UTF8String);
                STPrintUsage(stderr);
                return EX_USAGE;
            }
            if (command == nil) {
                command = argument;
            } else {
                [words addObject:argument];
            }
        }

        if (command == nil || [command isEqualToString:@"info"]) {
            if (words.count != 0) {
                fprintf(stderr, "%s: info takes no arguments (see `swaptune --help`)\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            if (dryRun || showInfo) {
                fprintf(stderr, "%s: --dry-run and --info belong to set and the commands "
                        "that write\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunInfo(asJSON);
        }

        if ([command isEqualToString:@"check"]) {
            if (asJSON) {
                fprintf(stderr, "%s: check has no --json form, use info --json\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunCheck();
        }

        if ([command isEqualToString:@"status"]) {
            if (words.count != 0 || showInfo || dryRun) {
                fprintf(stderr, "%s: usage: swaptune status [--json]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunStatus(asJSON);
        }

        if ([command isEqualToString:@"set"]) {
            if (asJSON) {
                fprintf(stderr, "%s: set has no --json form\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            if (words.count == 0 || words.count > 2) {
                fprintf(stderr,
                        "%s: usage: swaptune set <key> <value> [--dry-run] "
                        "| swaptune set <key> --info\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            NSString *valueText = words.count == 2 ? words[1] : nil;
            return STRunSet(words[0], valueText, dryRun, showInfo);
        }

        if ([command isEqualToString:@"restore"]) {
            if (words.count != 0 || showInfo) {
                fprintf(stderr, "%s: usage: swaptune restore [--dry-run]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunBackupRestore(dryRun);
        }

        if ([command isEqualToString:@"kset"]) {
            if (words.count != 2 || asJSON || showInfo) {
                fprintf(stderr, "%s: usage: swaptune kset <key> <value> [--dry-run]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunKSet(words[0], words[1], dryRun);
        }

        if ([command isEqualToString:@"apply"]) {
            if (words.count != 0 || asJSON || showInfo) {
                fprintf(stderr, "%s: usage: swaptune apply [--dry-run]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            return STApplyRun(dryRun);
        }

        if ([command isEqualToString:@"swapset"]) {
            if (asJSON || showInfo || words.count == 0) {
                fprintf(stderr, "%s: usage: swaptune swapset config <n> | reclaim-max "
                        "[--dry-run]\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            if (geteuid() != 0) {
                fprintf(stderr,
                        "%s: swapset locates kernel variables and needs root (geteuid is %d)%s\n",
                        STToolName.UTF8String, (int)geteuid(),
                        dryRun ? "; a dry run needs it too" : "");
                return EX_NOPERM;
            }
            if ([words[0] isEqualToString:@"reclaim-max"] && words.count == 1) {
                return STLocateSwapNoReclaim(dryRun) == 0 ? EX_OK : EX_SOFTWARE;
            }
            if ([words[0] isEqualToString:@"reclaim-default"] && words.count == 1) {
                return STLocateSwapRestoreReclaim(dryRun) == 0 ? EX_OK : EX_SOFTWARE;
            }
            if ([words[0] isEqualToString:@"config"] && words.count == 2) {
                long long files = 0;
                if (!STParseInteger(words[1], &files)) {
                    fprintf(stderr, "%s: %s is not an integer\n",
                            STToolName.UTF8String, words[1].UTF8String);
                    return EX_USAGE;
                }
                return STLocateSwapSetConfig((uint32_t)files, dryRun) == 0
                    ? EX_OK : EX_SOFTWARE;
            }
            fprintf(stderr, "%s: usage: swaptune swapset config <n> | reclaim-max "
                    "[--dry-run]\n", STToolName.UTF8String);
            return EX_USAGE;
        }

        if ([command isEqualToString:@"swapfind"]) {
            if (words.count != 0 || asJSON || dryRun || showInfo) {
                fprintf(stderr, "%s: usage: swaptune swapfind\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            if (geteuid() != 0) {
                fprintf(stderr, "%s: swapfind reads kernel memory and needs root\n",
                        STToolName.UTF8String);
                return EX_NOPERM;
            }
            return STLocateSwapRun() == 0 ? EX_OK : EX_SOFTWARE;
        }

        if ([command isEqualToString:@"clean"]) {
            if (words.count != 0 || asJSON || showInfo) {
                fprintf(stderr, "%s: usage: swaptune clean [--dry-run]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            if (!dryRun && geteuid() != 0) {
                fprintf(stderr, "%s: clean removes files in /private/var/vm and needs "
                        "root (geteuid is %d)\n", STToolName.UTF8String, (int)geteuid());
                return EX_NOPERM;
            }
            return STSwapFilesCleanRun(dryRun) == 0 ? EX_OK : EX_SOFTWARE;
        }

        if ([command isEqualToString:@"kwrite"]) {
            if (words.count != 2 || asJSON || showInfo) {
                fprintf(stderr, "%s: usage: swaptune kwrite <hex address> <value> "
                        "[--dry-run]\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            uint64_t address = 0;
            long long value = 0;
            if (!STParseHexAddress(words[0], &address) ||
                !STParseInteger(words[1], &value) || value < 0 || value > 0xFFFFFFFFLL) {
                fprintf(stderr, "%s: kwrite takes a hex address and a 32-bit value\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            if (geteuid() != 0) {
                fprintf(stderr,
                        "%s: kwrite reads and writes kernel memory and needs root "
                        "(geteuid is %d)%s\n", STToolName.UTF8String, (int)geteuid(),
                        dryRun ? "; a dry run needs it too" : "");
                return EX_NOPERM;
            }
            uint32_t current = 0;
            if (!STLocateRead32(address, &current)) {
                fprintf(stderr, "%s: 0x%llx is not readable inside the kernel's data\n",
                        STToolName.UTF8String, address);
                return EX_SOFTWARE;
            }
            printf("0x%llx: %u -> %llu\n", address, current, value);
            if (dryRun) {
                printf("dry run: nothing written\n");
                return EX_OK;
            }
            if (!STLocateWrite32(address, (uint32_t)value)) {
                fprintf(stderr, "%s: write refused\n", STToolName.UTF8String);
                return EX_SOFTWARE;
            }
            uint32_t after = 0;
            if (!STLocateRead32(address, &after) || after != (uint32_t)value) {
                fprintf(stderr, "%s: wrote %lld, read back %u\n", STToolName.UTF8String,
                        value, after);
                return EX_SOFTWARE;
            }
            printf("verified\n");
            return EX_OK;
        }

        if ([command isEqualToString:@"stats"]) {
            BOOL all = words.count == 1 && [words[0] isEqualToString:@"all"];
            if ((words.count != 0 && !all) || asJSON || dryRun || showInfo) {
                fprintf(stderr, "%s: usage: swaptune stats [all]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            if (geteuid() != 0) {
                fprintf(stderr, "%s: stats needs root for the task ports\n",
                        STToolName.UTF8String);
                return EX_NOPERM;
            }
            return STStatsRun(all ? 0 : 40) == 0 ? EX_OK : EX_SOFTWARE;
        }

        if ([command isEqualToString:@"band"]) {
            if (asJSON || showInfo) {
                fprintf(stderr, "%s: usage: swaptune band <pid> <value> [--dry-run]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunBand(words, dryRun);
        }

        if ([command isEqualToString:@"settings"]) {
            if (asJSON || showInfo) {
                fprintf(stderr, "%s: usage: swaptune settings\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunSettings(words);
        }

        if ([command isEqualToString:@"report"]) {
            if (words.count != 0 || asJSON || dryRun || showInfo) {
                fprintf(stderr, "%s: usage: swaptune report\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunReport();
        }

        if ([command isEqualToString:@"watch"]) {
            if (asJSON || showInfo) {
                fprintf(stderr, "%s: usage: swaptune watch [seconds 5...3600]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunWatch(words, dryRun);
        }

        if ([command isEqualToString:@"protect"]) {
            if (asJSON || showInfo) {
                fprintf(stderr, "%s: usage: swaptune protect [list] | add <id> | "
                        "remove <id> | apply\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            return STRunProtect(words, dryRun);
        }

        if ([command isEqualToString:@"klocate"]) {
            if (words.count != 0 || asJSON || dryRun || showInfo) {
                fprintf(stderr, "%s: usage: swaptune klocate\n", STToolName.UTF8String);
                return EX_USAGE;
            }
            if (geteuid() != 0) {
                fprintf(stderr,
                        "%s: klocate reads kernel memory and needs root (geteuid is %d)\n",
                        STToolName.UTF8String, (int)geteuid());
                return EX_NOPERM;
            }
            return STLocateRun() == 0 ? EX_OK : EX_SOFTWARE;
        }

        if ([command isEqualToString:@"backup"]) {
            if (words.count == 0) {
                fprintf(stderr, "%s: usage: swaptune backup save|show|restore [--dry-run]\n",
                        STToolName.UTF8String);
                return EX_USAGE;
            }
            NSString *subcommand = words[0];
            if ([subcommand isEqualToString:@"save"]) {
                if (words.count != 1) {
                    fprintf(stderr, "%s: usage: swaptune backup save\n",
                            STToolName.UTF8String);
                    return EX_USAGE;
                }
                return STRunBackupSave();
            }
            if ([subcommand isEqualToString:@"show"]) {
                if (words.count != 1) {
                    fprintf(stderr, "%s: usage: swaptune backup show [--json]\n",
                            STToolName.UTF8String);
                    return EX_USAGE;
                }
                return STRunBackupShow(asJSON);
            }
            if ([subcommand isEqualToString:@"restore"]) {
                if (words.count != 1) {
                    fprintf(stderr, "%s: usage: swaptune backup restore [--dry-run]\n",
                            STToolName.UTF8String);
                    return EX_USAGE;
                }
                return STRunBackupRestore(dryRun);
            }
            fprintf(stderr, "%s: unknown backup command %s\n",
                    STToolName.UTF8String, subcommand.UTF8String);
            STPrintUsage(stderr);
            return EX_USAGE;
        }

        fprintf(stderr, "%s: unknown command %s\n",
                STToolName.UTF8String, command.UTF8String);
        STPrintUsage(stderr);
        return EX_USAGE;
    }
}
