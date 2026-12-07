// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio

#import "STLocate.h"
#import "STKernel.h"
#import "STProbe.h"
#import "STSwapFiles.h"

#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

typedef struct {
    char name[17];
    uint64_t start;
    uint64_t size;
} STLocSegment;

static STLocSegment gSegments[40];
static int gSegmentCount;
static uint64_t gKernelBase;
static uint64_t gSlide;
static unsigned long gChunksRead;
static unsigned long gChunksFailed;

// 4 KiB per read: the bulk path was found unstable on this device at larger
// sizes, and a page keeps every read inside one kernel mapping.
static const size_t STLocChunk = 4096;

static BOOL STLocParseSegments(uint64_t kernelBase) {
    struct mach_header_64 header;
    if (!STKernelReadBuffer(kernelBase, &header, sizeof(header)) ||
        header.magic != MH_MAGIC_64) {
        printf("no Mach-O header at 0x%016llx\n", kernelBase);
        return NO;
    }
    // sizeofcmds comes from kernel memory, so every step of the walk below is
    // bounded by it: a truncated or corrupt load command ends the walk instead
    // of reading past the buffer.
    if (header.sizeofcmds < sizeof(struct load_command) || header.sizeofcmds > 0x1000000) {
        printf("the load commands are %u bytes, which is not a kernel image\n",
               header.sizeofcmds);
        return NO;
    }
    uint8_t *commands = malloc(header.sizeofcmds);
    if (!commands) {
        return NO;
    }
    if (!STKernelReadBuffer(kernelBase + sizeof(header), commands, header.sizeofcmds)) {
        free(commands);
        printf("cannot read the load commands\n");
        return NO;
    }
    gSegmentCount = 0;
    uint8_t *cursor = commands;
    uint8_t *end = commands + header.sizeofcmds;
    for (uint32_t index = 0; index < header.ncmds; index++) {
        if (cursor + sizeof(struct load_command) > end) {
            break;
        }
        struct load_command *command = (struct load_command *)cursor;
        if (command->cmdsize < sizeof(struct load_command) ||
            cursor + command->cmdsize > end) {
            break;
        }
        if (command->cmd == LC_SEGMENT_64 && gSegmentCount < 40) {
            struct segment_command_64 *segment = (struct segment_command_64 *)cursor;
            STLocSegment *record = &gSegments[gSegmentCount++];
            memcpy(record->name, segment->segname, 16);
            record->name[16] = '\0';
            record->start = segment->vmaddr;
            record->size = segment->vmsize;
        }
        cursor += command->cmdsize;
    }
    free(commands);
    return gSegmentCount > 0;
}

// The segment an address falls in, for the report. Never used to widen what
// may be read: STLocAddressAllowed() decides that on its own.
static const char *STLocSegmentNameFor(uint64_t address) {
    for (int index = 0; index < gSegmentCount; index++) {
        const STLocSegment *segment = &gSegments[index];
        if (address >= segment->start && address - segment->start < segment->size) {
            return segment->name;
        }
    }
    return "outside the kernel's segments";
}

static const STLocSegment *STLocSegmentNamed(const char *name) {
    for (int index = 0; index < gSegmentCount; index++) {
        if (strncmp(gSegments[index].name, name, 16) == 0) {
            return &gSegments[index];
        }
    }
    return NULL;
}

// Only the kernel's own segments are ever read. An address outside them — a
// device or DART mapping reached through a wrong pointer, which is what the
// 00:24 panic looked like — is refused here, before any read reaches the
// primitive. The header and load commands are read before the list exists.
static BOOL gWhitelistReady;
static unsigned long gReadsRefused;

static BOOL STLocSegmentMayBeRead(const char *name) {
    return strcmp(name, "__TEXT") == 0 || strcmp(name, "__TEXT_EXEC") == 0 ||
           strcmp(name, "__DATA") == 0 || strcmp(name, "__DATA_CONST") == 0 ||
           strcmp(name, "__PRELINK_TEXT") == 0;
}

static BOOL STLocAddressAllowed(uint64_t address, size_t size) {
    for (int index = 0; index < gSegmentCount; index++) {
        const STLocSegment *segment = &gSegments[index];
        if (!STLocSegmentMayBeRead(segment->name)) {
            continue;
        }
        if (address < segment->start) {
            continue;
        }
        if (size > segment->size || address - segment->start > segment->size - size) {
            continue;
        }
        return YES;
    }
    return NO;
}

static BOOL STLocRead(uint64_t address, void *buffer, size_t size) {
    if (gWhitelistReady && !STLocAddressAllowed(address, size)) {
        gReadsRefused++;
        return NO;
    }
    return STKernelReadBuffer(address, buffer, size);
}

static BOOL STLocRead32(uint64_t address, uint32_t *value) {
    return STLocRead(address, value, sizeof(*value));
}

static BOOL STLocRead64(uint64_t address, uint64_t *value) {
    return STLocRead(address, value, sizeof(*value));
}

static BOOL STLocLooksKernel(uint64_t address) {
    return STKernelAddressLooksKernel(address);
}

// A located address stays valid for as long as this process lives: the kernel
// base and its segment layout change only at boot, and a reboot takes this
// process with it. Finding one knob costs tens of thousands of kernel reads,
// and `apply` runs again every half hour from the daemon, so each leaf is
// located once and afterwards only checked: a cached address is used only when
// a fresh kread32 of it still equals what the sysctl reports, so a stale entry
// costs a second search, never a write to the wrong place.
typedef struct {
    char leaf[48];
    uint64_t address;
} STLocCachedKnob;

static STLocCachedKnob gCachedKnobs[16];
static int gCachedKnobCount;

static STLocCachedKnob *STLocCachedKnobFor(const char *leaf) {
    for (int index = 0; index < gCachedKnobCount; index++) {
        if (strcmp(gCachedKnobs[index].leaf, leaf) == 0) {
            return &gCachedKnobs[index];
        }
    }
    return NULL;
}

static void STLocCacheKnob(const char *leaf, uint64_t address) {
    size_t length = strlen(leaf);
    if (length == 0 || length >= sizeof(gCachedKnobs[0].leaf)) {
        return;
    }
    STLocCachedKnob *entry = STLocCachedKnobFor(leaf);
    if (!entry) {
        if (gCachedKnobCount >= (int)(sizeof(gCachedKnobs) / sizeof(gCachedKnobs[0]))) {
            return;
        }
        entry = &gCachedKnobs[gCachedKnobCount++];
        memcpy(entry->leaf, leaf, length + 1);
    }
    entry->address = address;
}

static void STLocForgetKnob(const char *leaf) {
    STLocCachedKnob *entry = STLocCachedKnobFor(leaf);
    if (!entry) {
        return;
    }
    // Move the last entry into the hole, so the list stays packed.
    *entry = gCachedKnobs[--gCachedKnobCount];
}

// Finds the needle's bytes inside one segment, in page-sized reads.
static int STLocFindBytes(const STLocSegment *segment, const char *needle,
                          uint64_t *out, int maximum) {
    size_t length = strlen(needle);
    if (!segment || length < 8) {
        return 0;
    }
    uint8_t *buffer = malloc(STLocChunk + length);
    if (!buffer) {
        return 0;
    }
    int found = 0;
    for (uint64_t address = segment->start;
         address < segment->start + segment->size && found < maximum;
         address += STLocChunk) {
        size_t wanted = (size_t)MIN((uint64_t)(STLocChunk + length - 1),
                                    segment->start + segment->size - address);
        if (wanted < length) {
            break;
        }
        if (!STLocRead(address, buffer, wanted)) {
            gChunksFailed++;
            continue;
        }
        gChunksRead++;
        for (size_t offset = 0; offset + length <= wanted; offset++) {
            if (memcmp(buffer + offset, needle, length) == 0) {
                out[found++] = address + offset;
                if (found >= maximum) {
                    break;
                }
            }
        }
    }
    free(buffer);
    return found;
}

// Finds every 8-byte aligned qword that points at target inside one segment.
// arm64e stores the name pointer with a PAC in its top bits, so only the low
// 48 bits are compared.
static int STLocFindPointer(const STLocSegment *segment, uint64_t target,
                            uint64_t *out, int maximum) {
    if (!segment) {
        return 0;
    }
    size_t chunk = STLocChunk;
    uint64_t *buffer = malloc(chunk);
    if (!buffer) {
        return 0;
    }
    const uint64_t mask = 0x0000FFFFFFFFFFFFULL;
    uint64_t wanted = target & mask;
    int found = 0;
    for (uint64_t address = segment->start & ~7ULL;
         address < segment->start + segment->size && found < maximum;
         address += chunk) {
        size_t wantedBytes = (size_t)MIN((uint64_t)chunk,
                                         segment->start + segment->size - address);
        if (wantedBytes < 8) {
            break;
        }
        if (!STLocRead(address, buffer, wantedBytes)) {
            gChunksFailed++;
            continue;
        }
        gChunksRead++;
        for (size_t offset = 0; offset + 8 <= wantedBytes; offset += 8) {
            if ((buffer[offset / 8] & mask) == wanted) {
                out[found++] = address + offset;
                if (found >= maximum) {
                    break;
                }
            }
        }
    }
    free(buffer);
    return found;
}

typedef struct {
    uint64_t variable;
    uint64_t nameField;
    uint64_t arg1;
    uint32_t kind;
    uint32_t oidNumber;
    int arg1Delta;
    BOOL verified;
} STLocResult;

static const STLocSegment *STLocSegmentContaining(uint64_t address) {
    for (int index = 0; index < gSegmentCount; index++) {
        const STLocSegment *segment = &gSegments[index];
        if (address >= segment->start && address - segment->start < segment->size) {
            return segment;
        }
    }
    return NULL;
}

// A sysctl_oid's name field is initialised where the oid is, so the qword that
// points at a name string sits in the same segment as the string, usually
// within a few KiB of it. A 128 KiB window is searched first: it answers the
// common case without walking the whole of __PRELINK_TEXT, and the caller
// falls back to the full scan when the window holds nothing that verifies.
static int STLocFindPointerNear(uint64_t stringAddress, uint64_t target, uint64_t *out,
                                int maximum) {
    const STLocSegment *segment = STLocSegmentContaining(stringAddress);
    if (!segment || !out || maximum <= 0) {
        return 0;
    }
    const uint64_t window = 0x20000;
    uint64_t start = stringAddress > window ? stringAddress - window : segment->start;
    if (start < segment->start) {
        start = segment->start;
    }
    start &= ~7ULL;
    uint64_t end = stringAddress + window;
    uint64_t segmentEnd = segment->start + segment->size;
    if (end > segmentEnd) {
        end = segmentEnd;
    }

    uint64_t buffer[512];  // 4096 bytes, the same read size the full scan uses
    int found = 0;
    const uint64_t mask = 0x0000FFFFFFFFFFFFULL;
    for (uint64_t address = start; address + 8 <= end && found < maximum;
         address += sizeof(buffer)) {
        size_t wanted = (size_t)MIN((uint64_t)sizeof(buffer), end - address);
        wanted &= ~(size_t)7;
        if (wanted < 8) {
            break;
        }
        if (!STLocRead(address, buffer, wanted)) {
            gChunksFailed++;
            continue;
        }
        gChunksRead++;
        for (size_t offset = 0; offset + 8 <= wanted; offset += 8) {
            if ((buffer[offset / 8] & mask) == (target & mask)) {
                out[found++] = address + offset;
                if (found >= maximum) {
                    break;
                }
            }
        }
    }
    return found;
}

// Reads the window around a sysctl_oid's name field and accepts a candidate
// variable only when kread32() of it matches the value the sysctl reports. The
// oid layout differs between XNU versions, so arg1 is tried at four distances
// from the name field instead of one hard-coded offset.
//
// The oid must also describe an integer node: kind sits four bytes before arg1
// and holds CTLTYPE_INT in its low nibble on this XNU. Without that check a name
// string that is not an oid at all can "verify" any qword that happens to read
// the expected 32 bits — klocate showed exactly that for the idle-delay entries,
// which are not oids and were reported as verified variables holding 0.
static STLocResult STLocAnalyseOid(uint64_t nameField, uint32_t expected) {
    STLocResult result;
    memset(&result, 0, sizeof(result));
    result.nameField = nameField;

    static const int deltas[] = { 0x10, 0x08, 0x18, 0x20 };
    for (int slot = 0; slot < 4 && !result.verified; slot++) {
        int delta = deltas[slot];
        uint64_t arg1 = 0;
        if (!STLocRead64(nameField - (uint64_t)delta, &arg1) || !STLocLooksKernel(arg1)) {
            continue;
        }
        uint32_t kind = 0;
        uint32_t oidNumber = 0;
        if (!STLocRead32(nameField - (uint64_t)delta - 4, &kind) ||
            !STLocRead32(nameField - (uint64_t)delta - 8, &oidNumber)) {
            continue;
        }
        if ((kind & CTLTYPE) != CTLTYPE_INT) {
            continue;
        }
        uint64_t first = 0;
        STLocRead64(arg1, &first);

        uint64_t candidates[4];
        candidates[0] = arg1;
        candidates[1] = first;
        candidates[2] = arg1 + 0x18;
        candidates[3] = first ? first + 0x18 : 0;
        for (int index = 0; index < 4; index++) {
            uint64_t candidate = candidates[index];
            if (!STLocLooksKernel(candidate) || (candidate & 3) != 0) {
                continue;
            }
            uint32_t value = 0;
            if (!STLocRead32(candidate, &value) || value != expected) {
                continue;
            }
            result.variable = candidate;
            result.arg1 = arg1;
            result.arg1Delta = delta;
            result.oidNumber = oidNumber;
            result.kind = kind;
            result.verified = YES;
            break;
        }
    }
    return result;
}

static uint32_t STLocSysctlValue(NSString *key, BOOL *present) {
    STItem *item = STProbeNamed(key);
    *present = item.present && item.kind == STKindInt;
    return *present ? (uint32_t)(int)item.signedValue : 0;
}

// Reads the same window twice through each primitive and prints both, so a
// primitive that returns other bytes on the second read is visible at once.
static void STLocSelfTest(uint64_t address) {
    uint64_t first[8];
    uint64_t second[8];
    uint64_t words[8];
    memset(first, 0, sizeof(first));
    memset(second, 0, sizeof(second));
    memset(words, 0, sizeof(words));
    BOOL bulk1 = STLocRead(address, first, sizeof(first));
    BOOL bulk2 = STLocRead(address, second, sizeof(second));
    for (int index = 0; index < 8; index++) {
        STLocRead64(address + (uint64_t)index * 8, &words[index]);
    }
    printf("self-test at 0x%016llx\n", address);
    printf("  bulk %s :", bulk1 ? "ok  " : "fail");
    for (int index = 0; index < 8; index++) {
        printf(" %016llx", first[index]);
    }
    printf("\n  bulk again:");
    for (int index = 0; index < 8; index++) {
        printf(" %016llx", second[index]);
    }
    printf("\n  8-byte    :");
    for (int index = 0; index < 8; index++) {
        printf(" %016llx", words[index]);
    }
    printf("\n  bulk %s, 8-byte %s\n\n",
           (bulk1 && bulk2 && memcmp(first, second, sizeof(first)) == 0)
               ? "stable" : "UNSTABLE",
           memcmp(first, words, sizeof(first)) == 0 ? "agrees" : "DISAGREES");
}

// Loads libjailbreak, reads the kernel base and parses the segments once. Every
// later read and write goes through the whitelist this sets up.
static BOOL STLocPrepare(void) {
    if (gSegmentCount > 0) {
        return YES;
    }
    NSString *error = nil;
    if (!STKernelLoad(&error)) {
        printf("libjailbreak: %s\n", error.UTF8String);
        return NO;
    }
    STKernelConstants constants;
    if (!STKernelConstantsRead(&constants, &error)) {
        printf("constants: %s\n", error.UTF8String);
        return NO;
    }
    gKernelBase = constants.kernelBase;
    gSlide = constants.kernelBase - constants.staticBase;
    if (!STLocParseSegments(gKernelBase)) {
        return NO;
    }
    gWhitelistReady = YES;
    return YES;
}

// The search itself: name string, the qword pointing at it, the oid's arg1, and
// a candidate variable that kread32() agrees with the sysctl value on.
static BOOL STLocFindKnob(const char *leaf, uint32_t want, STLocResult *out,
                          int *copiesSeen, int *pointersSeen) {
    const STLocSegment *data = STLocSegmentNamed("__DATA");
    const STLocSegment *dataConst = STLocSegmentNamed("__DATA_CONST");
    const STLocSegment *text = STLocSegmentNamed("__TEXT");
    const STLocSegment *textExec = STLocSegmentNamed("__TEXT_EXEC");
    const STLocSegment *prelink = STLocSegmentNamed("__PRELINK_TEXT");
    const STLocSegment *search[5] = { prelink, textExec, text, dataConst, data };
    const STLocSegment *pointers[3] = { dataConst, data, prelink };

    // One segment at a time, verifying as soon as a copy of the name is found in
    // it: the name strings live in __PRELINK_TEXT and the oid is next to them, so
    // the first segment usually answers and the other four are never read.
    int copiesTotal = 0;
    int pointerHits = 0;
    for (int slot = 0; slot < 5; slot++) {
        uint64_t copies[8];
        int copyCount = STLocFindBytes(search[slot], leaf, copies, 8);
        copiesTotal += copyCount;
        for (int copy = 0; copy < copyCount; copy++) {
            uint64_t near[8];
            int nearCount = STLocFindPointerNear(copies[copy], copies[copy], near, 8);
            for (int field = 0; field < nearCount; field++) {
                STLocResult result = STLocAnalyseOid(near[field], want);
                if (!result.verified) {
                    continue;
                }
                if (out) {
                    *out = result;
                }
                if (copiesSeen) {
                    *copiesSeen = copiesTotal;
                }
                if (pointersSeen) {
                    *pointersSeen = pointerHits + nearCount;
                }
                return YES;
            }

            // A layout that keeps the oid away from its name string: the full
            // scan, in the three segments that can hold a kernel data pointer.
            for (int pointerSlot = 0; pointerSlot < 3; pointerSlot++) {
                uint64_t fields[8];
                int fieldCount = STLocFindPointer(pointers[pointerSlot], copies[copy],
                                                  fields, 8);
                pointerHits += fieldCount;
                for (int field = 0; field < fieldCount; field++) {
                    STLocResult result = STLocAnalyseOid(fields[field], want);
                    if (!result.verified) {
                        continue;
                    }
                    if (out) {
                        *out = result;
                    }
                    if (copiesSeen) {
                        *copiesSeen = copiesTotal;
                    }
                    if (pointersSeen) {
                        *pointersSeen = pointerHits;
                    }
                    return YES;
                }
            }
        }
    }

    if (copiesSeen) {
        *copiesSeen = copiesTotal;
    }
    if (pointersSeen) {
        *pointersSeen = pointerHits;
    }
    return NO;
}

int STLocateFindVariable(const char *leaf, uint64_t *address, uint32_t *value) {
    if (!STLocPrepare()) {
        return 1;
    }
    NSString *key = [@"kern." stringByAppendingString:@(leaf)];
    BOOL present = NO;
    uint32_t want = STLocSysctlValue(key, &present);
    if (!present) {
        printf("%s: the sysctl cannot be read, so nothing can be verified\n", leaf);
        return 2;
    }

    STLocCachedKnob *cached = STLocCachedKnobFor(leaf);
    if (cached) {
        uint32_t current = 0;
        if (STLocRead32(cached->address, &current) && current == want) {
            if (address) {
                *address = cached->address;
            }
            if (value) {
                *value = want;
            }
            return 0;
        }
        // Another process wrote the knob, or the address no longer reads: look
        // again rather than writing on the strength of the old one.
        STLocForgetKnob(leaf);
    }

    STLocResult result;
    memset(&result, 0, sizeof(result));
    if (!STLocFindKnob(leaf, want, &result, NULL, NULL)) {
        printf("%s: not located (no verified variable)\n", leaf);
        return 3;
    }
    STLocCacheKnob(leaf, result.variable);
    if (address) {
        *address = result.variable;
    }
    if (value) {
        *value = want;
    }
    return 0;
}

BOOL STLocateRead32(uint64_t address, uint32_t *value) {
    if (!STLocPrepare()) {
        return NO;
    }
    return STLocRead32(address, value);
}

// Writes go only into the kernel's data segments: a code page or an address
// outside the kernel is refused before the primitive is reached.
BOOL STLocateWrite32(uint64_t address, uint32_t value) {
    if (!STLocPrepare()) {
        return NO;
    }
    BOOL allowed = NO;
    for (int index = 0; index < gSegmentCount; index++) {
        const STLocSegment *segment = &gSegments[index];
        if (strcmp(segment->name, "__DATA") != 0 &&
            strcmp(segment->name, "__DATA_CONST") != 0) {
            continue;
        }
        if (segment->size < sizeof(value)) {
            continue;
        }
        if (address >= segment->start && address - segment->start <= segment->size - sizeof(value)) {
            allowed = YES;
            break;
        }
    }
    if (!allowed) {
        return NO;
    }
    return STKernelWrite32(address, value);
}

// The swap triple XNU keeps in vm_compressor_backing_store.c: three consecutive
// uint64 where the first is a power of two and the other two are either 34/10
// and 26/10 of it (factory) or both UINT64_MAX (this tool has run). A candidate
// is only accepted when the (config, files) pair near it also matches, so the
// looser second shape does not widen the search.
static BOOL STLocFindSwapConfig(uint64_t triple, unsigned expectedFiles,
                                uint64_t *address, uint32_t *config, uint32_t *files);

// The shape a swap triple has: a power-of-two hiwater mark, then either the
// factory 34/10 and 26/10 of it or the two UINT64_MAX this tool itself writes.
static BOOL STLocSwapTripleLooksReal(uint64_t first, uint64_t second, uint64_t third) {
    if (first < 16 || first > 65536 || (first & (first - 1)) != 0) {
        return NO;
    }
    BOOL factory = second == first * 34 / 10 && third == first * 26 / 10;
    BOOL open = second == UINT64_MAX && third == UINT64_MAX;
    return factory || open;
}

// Located once per process and then re-checked, like the knobs: the scan below
// walks megabytes of __DATA, and one apply asks for the triple twice.
static uint64_t gCachedTriple;

static BOOL STLocFindSwapTriple(uint64_t *address, uint64_t *a, uint64_t *b, uint64_t *c,
                                unsigned expectedFiles) {
    if (gCachedTriple) {
        uint64_t words[3] = { 0, 0, 0 };
        if (STLocRead(gCachedTriple, words, sizeof(words)) &&
            STLocSwapTripleLooksReal(words[0], words[1], words[2]) &&
            STLocFindSwapConfig(gCachedTriple, expectedFiles, NULL, NULL, NULL)) {
            if (address) {
                *address = gCachedTriple;
            }
            if (a) {
                *a = words[0];
            }
            if (b) {
                *b = words[1];
            }
            if (c) {
                *c = words[2];
            }
            return YES;
        }
        gCachedTriple = 0;
    }

    const STLocSegment *segments[2] = { STLocSegmentNamed("__DATA_CONST"),
                                        STLocSegmentNamed("__DATA") };
    for (int slot = 0; slot < 2; slot++) {
        const STLocSegment *segment = segments[slot];
        if (!segment) {
            continue;
        }
        size_t chunk = 64 * 1024;
        uint64_t *buffer = malloc(chunk + 16);
        if (!buffer) {
            return NO;
        }
        for (uint64_t base = segment->start & ~7ULL;
             base < segment->start + segment->size; base += chunk) {
            size_t wanted = (size_t)MIN((uint64_t)(chunk + 16),
                                        segment->start + segment->size - base);
            if (wanted < 24) {
                break;
            }
            if (!STLocRead(base, buffer, wanted)) {
                gChunksFailed++;
                continue;
            }
            gChunksRead++;
            size_t count = wanted / 8;
            for (size_t index = 0; index + 2 < count; index++) {
                uint64_t first = buffer[index];
                if (!STLocSwapTripleLooksReal(first, buffer[index + 1], buffer[index + 2])) {
                    continue;
                }
                uint64_t candidate = base + index * 8;
                if (!STLocFindSwapConfig(candidate, expectedFiles, NULL, NULL, NULL)) {
                    continue;
                }
                gCachedTriple = candidate;
                if (address) {
                    *address = candidate;
                }
                if (a) {
                    *a = first;
                }
                if (b) {
                    *b = buffer[index + 1];
                }
                if (c) {
                    *c = buffer[index + 2];
                }
                free(buffer);
                return YES;
            }
        }
        free(buffer);
    }
    return NO;
}

// vm_num_swap_files_config and vm_num_swap_files are adjacent 32-bit ints.
// A known relative offset is not proof of identity. Scan the entire window,
// including that offset, and refuse ambiguous matches.
static BOOL STLocFindSwapConfig(uint64_t triple, unsigned expectedFiles,
                                uint64_t *address, uint32_t *config, uint32_t *files) {
    // No gate on the scan window as a whole: near the start of a data segment
    // its lower end is outside the segment while the pair itself is inside, and
    // every read below already refuses an address outside the whitelist.
    uint32_t pair[2] = { 0, 0 };
    uint64_t onlyAddress = 0;
    uint32_t onlyConfig = 0;
    uint32_t onlyFiles = 0;
    int matches = 0;
    for (int64_t delta = -0x2000; delta <= 0x2000; delta += 4) {
        uint64_t candidate = triple + (uint64_t)delta;
        if (!STLocRead(candidate, pair, sizeof(pair))) {
            continue;
        }
        if (pair[0] < 1 || pair[0] > 64 || pair[1] > pair[0]) {
            continue;
        }
        // The count is always checked, 0 included: a boot that has swapped
        // nothing yet reports 0 and the pair must agree. Accepting any pair when
        // the count could not be read is how a guessed int gets written.
        if (pair[1] != expectedFiles) {
            continue;
        }
        matches++;
        onlyAddress = candidate;
        onlyConfig = pair[0];
        onlyFiles = pair[1];
    }
    if (matches != 1) {
        return NO;
    }
    if (address) {
        *address = onlyAddress;
    }
    if (config) {
        *config = onlyConfig;
    }
    if (files) {
        *files = onlyFiles;
    }
    return YES;
}

static BOOL STLocWrite64Inside(uint64_t address, uint64_t value) {
    for (int index = 0; index < gSegmentCount; index++) {
        const STLocSegment *segment = &gSegments[index];
        if (strcmp(segment->name, "__DATA") != 0 &&
            strcmp(segment->name, "__DATA_CONST") != 0) {
            continue;
        }
        if (segment->size < sizeof(value)) {
            continue;
        }
        if (address >= segment->start &&
            address - segment->start <= segment->size - sizeof(value)) {
            return STKernelWrite64(address, value);
        }
    }
    return NO;
}

static unsigned STLocSwapDerivedFiles(void) {
    STItem *usage = STProbeNamed(@"vm.swapusage");
    uint64_t total = usage.present ? usage.swapTotalBytes : 0;
    // One swap file's size is the kernel's own, measured on disk; 128 MiB is
    // this line's size and only a fallback for a boot that has no swap file
    // yet, where the total is 0 anyway.
    uint64_t perFile = STSwapFileSizeBytes();
    if (perFile == 0) {
        perFile = 128ull << 20;
    }
    return total ? (unsigned)((total + perFile - 1) / perFile) : 0;
}

// Why the reclaim threshold and the file-count ceiling were or were not
// written, handed to the status file so the pane can name the reason instead of
// only counting a failure.
static NSString *gReclaimResult;
static NSString *gConfigResult;

NSString *STLocateSwapReclaimResult(void) {
    return gReclaimResult;
}

NSString *STLocateSwapConfigResult(void) {
    return gConfigResult;
}

// "Never reclaim a swap file": both thresholds in the triple go to UINT64_MAX,
// which is what the guide targets. Each write is read back, and the original is
// put back if the kernel did not keep it.
int STLocateSwapNoReclaim(BOOL dryRun) {
    if (!dryRun) {
        fprintf(stderr, "swaptune: swap reclaim threshold writes are disabled\n");
        gReclaimResult = @"disabled";
        return 2;
    }
    if (!STLocPrepare()) {
        return 1;
    }
    uint64_t triple = 0;
    uint64_t first = 0;
    uint64_t second = 0;
    uint64_t third = 0;
    if (!STLocFindSwapTriple(&triple, &first, &second, &third, STLocSwapDerivedFiles())) {
        printf("no swap triple found; nothing written\n");
        gReclaimResult = @"no-triple";
        return 2;
    }
    printf("triple at 0x%016llx: hiwater %llu, reclaim %llu, minimum %llu\n",
           triple, (unsigned long long)first, (unsigned long long)second,
           (unsigned long long)third);
    if (second == UINT64_MAX && third == UINT64_MAX) {
        printf("both thresholds are already UINT64_MAX\n");
        gReclaimResult = @"applied";
        return 0;
    }
    if (dryRun) {
        printf("dry run: would write UINT64_MAX over %llu at 0x%016llx and over %llu at "
               "0x%016llx\n",
               (unsigned long long)second, triple + 8,
               (unsigned long long)third, triple + 16);
        gReclaimResult = @"dry-run";
        return 0;
    }

    uint64_t targets[2] = { triple + 8, triple + 16 };
    uint64_t originals[2] = { second, third };
    for (int index = 0; index < 2; index++) {
        if (!STLocWrite64Inside(targets[index], UINT64_MAX)) {
            printf("write at 0x%016llx refused\n", targets[index]);
            gReclaimResult = @"refused";
            return 1;
        }
        uint64_t after = 0;
        if (!STLocRead64(targets[index], &after) || after != UINT64_MAX) {
            printf("write at 0x%016llx did not stick (%llu); restoring\n",
                   targets[index], (unsigned long long)after);
            STLocWrite64Inside(targets[index], originals[index]);
            gReclaimResult = @"refused";
            return 1;
        }
        printf("0x%016llx: %llu -> UINT64_MAX (verified)\n", targets[index],
               (unsigned long long)originals[index]);
    }
    gReclaimResult = @"applied";
    return 0;
}

// Puts the two thresholds back to the factory ratio of the hiwater mark, which
// is the only rollback path this tool has without a reboot.
int STLocateSwapRestoreReclaim(BOOL dryRun) {
    if (!dryRun) {
        fprintf(stderr, "swaptune: swap reclaim threshold writes are disabled\n");
        gReclaimResult = @"disabled";
        return 2;
    }
    if (!STLocPrepare()) {
        return 1;
    }
    uint64_t triple = 0;
    uint64_t first = 0;
    uint64_t second = 0;
    uint64_t third = 0;
    if (!STLocFindSwapTriple(&triple, &first, &second, &third, STLocSwapDerivedFiles())) {
        printf("no swap triple found; nothing written\n");
        gReclaimResult = @"no-triple";
        return 2;
    }
    uint64_t wantSecond = first * 34 / 10;
    uint64_t wantThird = first * 26 / 10;
    printf("triple at 0x%016llx: hiwater %llu, reclaim %llu, minimum %llu\n",
           triple, (unsigned long long)first, (unsigned long long)second,
           (unsigned long long)third);
    if (second == wantSecond && third == wantThird) {
        printf("thresholds are already the factory ratio (%llu / %llu)\n",
               (unsigned long long)wantSecond, (unsigned long long)wantThird);
        gReclaimResult = @"applied";
        return 0;
    }
    if (dryRun) {
        printf("dry run: would write %llu over %llu and %llu over %llu\n",
               (unsigned long long)wantSecond, (unsigned long long)second,
               (unsigned long long)wantThird, (unsigned long long)third);
        gReclaimResult = @"dry-run";
        return 0;
    }
    uint64_t targets[2] = { triple + 8, triple + 16 };
    uint64_t wanted[2] = { wantSecond, wantThird };
    uint64_t originals[2] = { second, third };
    for (int index = 0; index < 2; index++) {
        if (!STLocWrite64Inside(targets[index], wanted[index])) {
            printf("write at 0x%016llx refused\n", targets[index]);
            gReclaimResult = @"refused";
            return 1;
        }
        uint64_t after = 0;
        if (!STLocRead64(targets[index], &after) || after != wanted[index]) {
            printf("write at 0x%016llx did not stick (%llu); restoring\n",
                   targets[index], (unsigned long long)after);
            STLocWrite64Inside(targets[index], originals[index]);
            gReclaimResult = @"refused";
            return 1;
        }
        printf("0x%016llx: %llu -> %llu (verified)\n", targets[index],
               (unsigned long long)originals[index], (unsigned long long)after);
    }
    gReclaimResult = @"applied";
    return 0;
}

// vm_num_swap_files_config: how many swap files the kernel may create, 128 MiB
// each. The pair is only accepted when the live file count matches the capacity
// vm.swapusage reports, so this never writes the neighbour of a guess.
int STLocateSwapSetConfig(uint32_t files, BOOL dryRun) {
    // 32 files is 4 GiB, the bound the original tool uses.
    if (files < 1 || files > 32) {
        printf("a config of %u files is outside 1...32\n", files);
        gConfigResult = @"range";
        return 2;
    }
    if (!STLocPrepare()) {
        return 1;
    }
    unsigned derived = STLocSwapDerivedFiles();

    uint64_t triple = 0;
    if (!STLocFindSwapTriple(&triple, NULL, NULL, NULL, derived)) {
        printf("no swap triple found; nothing written\n");
        gConfigResult = @"no-triple";
        return 2;
    }
    uint64_t pairAddress = 0;
    uint32_t config = 0;
    uint32_t current = 0;
    if (!STLocFindSwapConfig(triple, derived, &pairAddress, &config, &current)) {
        printf("no (config, files) pair matching %u file(s); nothing written\n", derived);
        gConfigResult = @"no-pair";
        return 2;
    }
    printf("config pair at 0x%016llx: config %u, files %u (capacity says %u)\n",
           pairAddress, config, current, derived);
    if (files < current) {
        printf("the %u file(s) already in use cannot be given back; apply %u files "
               "after the next reboot\n", current, files);
        gConfigResult = @"shrink";
        return STLocateSwapSkipped;
    }
    if (config == files) {
        printf("already %u\n", files);
        gConfigResult = @"applied";
        return 0;
    }
    if (dryRun) {
        printf("dry run: would write %u over %u at 0x%016llx\n", files, config, pairAddress);
        gConfigResult = @"dry-run";
        return 0;
    }
    if (!STLocateWrite32(pairAddress, files)) {
        printf("write refused\n");
        gConfigResult = @"refused";
        return 1;
    }
    uint32_t after[2] = { 0, 0 };
    if (!STLocRead(pairAddress, after, sizeof(after)) || after[0] != files) {
        printf("write did not stick (config %u); restoring %u\n", after[0], config);
        STLocateWrite32(pairAddress, config);
        gConfigResult = @"refused";
        return 1;
    }
    printf("0x%016llx: config %u -> %u, files %u (verified)\n", pairAddress, config,
           after[0], after[1]);
    gConfigResult = @"applied";
    return 0;
}

// Prints every (config, files) candidate near the triple, so an ambiguous match
// is visible instead of silently taking the first one.
static int STLocSwapCandidates(uint64_t triple, unsigned expectedFiles,
                               unsigned *failed, unsigned *refused) {
    int matches = 0;
    for (int64_t delta = -0x2000; delta <= 0x2000; delta += 4) {
        uint64_t probe = triple + (uint64_t)delta;
        uint32_t pair[2] = { 0, 0 };
        if (!STLocAddressAllowed(probe, sizeof(pair))) {
            (*refused)++;
            continue;
        }
        if (!STLocRead(probe, pair, sizeof(pair))) {
            (*failed)++;
            continue;
        }
        if (pair[0] < 1 || pair[0] > 64 || pair[1] > pair[0] ||
            pair[1] != expectedFiles) {
            continue;
        }
        printf("  matching pair at triple%+lld: config %u, files %u\n",
               (long long)delta, pair[0], pair[1]);
        matches++;
    }
    return matches;
}

int STLocateSwapRun(void) {
    if (!STLocPrepare()) {
        return 1;
    }
    printf("kernel base 0x%016llx\n", gKernelBase);

    STItem *usage = STProbeNamed(@"vm.swapusage");
    if (!usage.present || usage.kind != STKindSwapUsage) {
        printf("vm.swapusage unavailable or unexpected format; no search performed\n");
        return 2;
    }
    uint64_t totalBytes = usage.swapTotalBytes;
    uint64_t pageSize = usage.swapPageSize;
    printf("vm.swapusage: total %llu bytes, page %llu\n",
           (unsigned long long)totalBytes, (unsigned long long)pageSize);

    uint64_t perFile = STSwapFileSizeBytes();
    if (perFile == 0) {
        printf("swap file size unavailable; no pair search performed\n");
        return 2;
    }
    unsigned derived = (unsigned)((totalBytes + perFile - 1) / perFile);
    printf("swap capacity implies %u file(s) of %llu MiB each (measured on disk)\n",
           derived, (unsigned long long)(perFile >> 20));

    const STLocSegment *segments[] = { STLocSegmentNamed("__DATA_CONST"),
                                       STLocSegmentNamed("__DATA") };
    unsigned patterns = 0, chunkFailures = 0, pairFailures = 0, pairRefused = 0;
    unsigned ambiguous = 0, noMatch = 0, unique = 0, missingSegments = 0;
    const size_t chunk = 4096;
    uint64_t *buffer = malloc(chunk + 16);
    if (!buffer) {
        printf("cannot allocate scan buffer\n");
        return 2;
    }
    for (size_t slot = 0; slot < 2; slot++) {
        const STLocSegment *segment = segments[slot];
        if (!segment) {
            missingSegments++;
            continue;
        }
        size_t carry = 0;
        for (uint64_t base = segment->start; base < segment->start + segment->size;
             base += chunk) {
            size_t wanted = (size_t)MIN((uint64_t)chunk,
                                        segment->start + segment->size - base);
            if (!STLocRead(base, (uint8_t *)buffer + carry, wanted)) {
                chunkFailures++;
                printf("unreadable scan range: 0x%016llx + 0x%zx (%s)\n",
                       base, wanted, segment->name);
                carry = 0;
                continue;
            }
            size_t count = (carry + wanted) / 8;
            for (size_t i = 0; i + 2 < count; i++) {
                if (!STLocSwapTripleLooksReal(buffer[i], buffer[i + 1], buffer[i + 2])) {
                    continue;
                }
                uint64_t candidate = base - carry + i * 8;
                patterns++;
                printf("pattern at 0x%016llx (offset +0x%llx): %llu / %llu / %llu\n",
                       candidate, candidate - gKernelBase, buffer[i], buffer[i + 1],
                       buffer[i + 2]);
                unsigned failedBefore = pairFailures, refusedBefore = pairRefused;
                int matches = STLocSwapCandidates(candidate, derived, &pairFailures,
                                                  &pairRefused);
                if (matches > 1) {
                    ambiguous++;
                } else if (matches == 1) {
                    unique++;
                } else {
                    noMatch++;
                }
                printf("  %d matching pair(s): %s; %u failed, %u outside whitelist\n",
                       matches, matches > 1 ? "ambiguous" :
                       matches == 1 ? "unique candidate, identity unproven" : "none",
                       pairFailures - failedBefore, pairRefused - refusedBefore);
            }
            size_t available = carry + wanted;
            carry = available >= 16 ? 16 : available;
            memmove(buffer, (uint8_t *)buffer + available - carry, carry);
        }
    }
    free(buffer);
    printf("summary: %u pattern(s), %u ambiguous, %u unique, %u without matches; "
           "%u chunk read(s) failed, %u pair read(s) failed, %u outside whitelist, "
           "%u segment(s) missing\n",
           patterns, ambiguous, unique, noMatch, chunkFailures, pairFailures,
           pairRefused, missingSegments);
    printf("Read-only evidence only; matching values do not establish identity.\n");
    return patterns && !chunkFailures && !pairFailures && !missingSegments ? 0 : 2;
}

int STLocateRun(void) {
    if (!STLocPrepare()) {
        return 1;
    }
    printf("kernel base 0x%016llx   slide 0x%llx\n", gKernelBase, gSlide);
    for (int index = 0; index < gSegmentCount; index++) {
        uint8_t probe[16];
        BOOL ok = STLocRead(gSegments[index].start, probe, sizeof(probe));
        printf("  %-16s 0x%016llx  0x%llx  read %s\n", gSegments[index].name,
               gSegments[index].start, gSegments[index].size, ok ? "ok" : "FAILED");
    }
    printf("\n");

    static const char *leaves[] = {
        "memorystatus_apps_idle_delay_time",
        "memorystatus_sysprocs_idle_delay_time",
        "memorystatus_swap_all_apps",
        "memorystatus_freeze_private_shared_pages_ratio",
        "memorystatus_freeze_pages_max",
        "memorystatus_freeze_pages_min",
        "memorystatus_freeze_processes_max",
        "memorystatus_max_freeze_demotions_daily",
        "memorystatus_freeze_max_candidate_band",
        "memorystatus_freeze_min_processes",
    };
    const int leafCount = (int)(sizeof(leaves) / sizeof(leaves[0]));

    const STLocSegment *dataConst = STLocSegmentNamed("__DATA_CONST");
    const STLocSegment *textExec = STLocSegmentNamed("__TEXT_EXEC");
    if (dataConst) {
        STLocSelfTest(dataConst->start + 0x4000);
    }
    if (textExec) {
        STLocSelfTest(textExec->start + 0x4000);
    }

    int verified = 0;
    for (int index = 0; index < leafCount; index++) {
        NSString *key = [@"kern." stringByAppendingString:@(leaves[index])];
        BOOL present = NO;
        uint32_t want = STLocSysctlValue(key, &present);
        printf("%s = %u%s\n", leaves[index], want, present ? "" : "  (sysctl unreadable)");
        if (!present) {
            printf("  skipped: no sysctl value to verify against\n\n");
            continue;
        }

        STLocResult result;
        memset(&result, 0, sizeof(result));
        int copyCount = 0;
        int pointerHits = 0;
        if (!STLocFindKnob(leaves[index], want, &result, &copyCount, &pointerHits)) {
            printf("  %d name copy/copies, %d pointer(s), no int oid led to a variable "
                   "holding %u\n\n", copyCount, pointerHits, want);
            continue;
        }
        printf("  name field 0x%016llx  number %u  kind 0x%03x  "
               "arg1 0x%016llx (name-0x%x)\n",
               result.nameField, result.oidNumber, result.kind,
               result.arg1, result.arg1Delta);
        printf("  variable 0x%016llx in %s  offset +0x%llx  "
               "(kread32 == %u, verified)\n",
               result.variable, STLocSegmentNameFor(result.variable),
               result.variable - gKernelBase, want);
        printf("  name copies %d, pointer hits %d\n\n", copyCount, pointerHits);
        verified++;
    }

    printf("%d of %d located and verified\n", verified, leafCount);
    printf("chunk reads: %lu ok, %lu failed, %lu refused outside the whitelist\n",
           gChunksRead, gChunksFailed, gReadsRefused);
    return verified > 0 ? 0 : 1;
}
