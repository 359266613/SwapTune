#ifndef AXS_SWAPTUNE_BOOTSTRAP_H
#define AXS_SWAPTUNE_BOOTSTRAP_H

#import <Foundation/Foundation.h>
#import <dlfcn.h>

// The bootstrap root as the kernel spells it: <jbroot> on roothide, /var/jb on
// rootless, nil on a rootful jailbreak (where bootstrap paths are already real).
static inline NSString *_Nullable AxsSwapTuneBootstrapRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static const char anchor = 0;
        Dl_info info;
        if (dladdr((const void *)&anchor, &info) && info.dli_fname) {
            NSArray<NSString *> *parts =
                [@(info.dli_fname) componentsSeparatedByString:@"/"];
            for (NSUInteger index = 0; index < parts.count; index++) {
                if ([parts[index] hasPrefix:@".jbroot-"]) {
                    root = [[parts subarrayWithRange:NSMakeRange(0, index + 1)]
                        componentsJoinedByString:@"/"];
                    return;
                }
            }
        }
        if ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) {
            root = @"/var/jb";
        }
    });
    return root;
}

// A bootstrap path (/Library/..., /usr/bin/x) as this binary must open it.
static inline NSString *_Nonnull AxsSwapTuneBootstrapPath(NSString *_Nonnull path) {
    NSString *_Nullable root = AxsSwapTuneBootstrapRoot();
    return root.length > 0 ? [root stringByAppendingString:path] : path;
}

#endif
