#ifndef AXS_SWAPTUNE_SYSTEM_INFO_H
#define AXS_SWAPTUNE_SYSTEM_INFO_H

#include <stdbool.h>
#include <stdint.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>

static inline bool axs_swaptune_read_uname(struct utsname *info) {
    return uname(info) == 0;
}

static inline bool axs_swaptune_read_build(char *value, size_t capacity) {
    if (capacity == 0) {
        return false;
    }
    size_t size = capacity - 1;
    value[capacity - 1] = '\0';
    return sysctlbyname("kern.osversion", value, &size, NULL, 0) == 0;
}

static inline bool axs_swaptune_read_memory(uint64_t *value) {
    size_t size = sizeof(*value);
    return sysctlbyname("hw.memsize", value, &size, NULL, 0) == 0 &&
        size == sizeof(*value);
}

static inline bool axs_swaptune_read_swap(struct xsw_usage *usage) {
    size_t size = sizeof(*usage);
    return sysctlbyname("vm.swapusage", usage, &size, NULL, 0) == 0 &&
        size == sizeof(*usage);
}

static inline bool axs_swaptune_read_swap_all_apps(int32_t *value) {
    size_t size = sizeof(*value);
    return sysctlbyname("kern.memorystatus_swap_all_apps", value, &size, NULL, 0) == 0 &&
        size == sizeof(*value);
}

#endif
