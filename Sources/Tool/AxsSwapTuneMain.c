#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <sysexits.h>

#include "AxsSwapTuneSystemInfo.h"

static void axs_swaptune_print_usage(const char *name) {
    printf("Usage: %s [--help]\n"
           "Print read-only device, memory and swap information.\n",
           name);
}

int main(int argc, char *argv[]) {
    if (argc > 1) {
        if ((argc == 2) && (!strcmp(argv[1], "--help") || !strcmp(argv[1], "-h"))) {
            axs_swaptune_print_usage(argv[0]);
            return 0;
        }
        axs_swaptune_print_usage(argv[0]);
        return EX_USAGE;
    }

    struct utsname info;
    if (axs_swaptune_read_uname(&info)) {
        printf("Model: %s\nDarwin: %s\n", info.machine, info.release);
    } else {
        puts("Model: Unavailable");
    }

    char build[128];
    if (axs_swaptune_read_build(build, sizeof(build))) {
        printf("Build: %s\n", build);
    } else {
        puts("Build: Unavailable");
    }

    uint64_t memory;
    if (axs_swaptune_read_memory(&memory)) {
        printf("Physical memory: %" PRIu64 " bytes\n", memory);
    } else {
        puts("Physical memory: Unavailable");
    }

    struct xsw_usage swap;
    if (axs_swaptune_read_swap(&swap)) {
        printf("Swap total: %" PRIu64 " bytes\nSwap used: %" PRIu64
               " bytes\nSwap available: %" PRIu64 " bytes\n",
               (uint64_t)swap.xsu_total, (uint64_t)swap.xsu_used,
               (uint64_t)swap.xsu_avail);
    } else {
        puts("Swap usage: Unavailable");
    }

    int32_t swapAllApps;
    if (axs_swaptune_read_swap_all_apps(&swapAllApps)) {
        printf("Swap all apps (readback only): %" PRId32 "\n", swapAllApps);
    } else {
        puts("Swap all apps (readback only): Unavailable");
    }
    return 0;
}
