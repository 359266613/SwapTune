#import "AxsSwapTuneRootListController.h"
#import "AxsSwapTuneSystemInfo.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

@implementation AxsSwapTuneRootListController

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *items = [[self loadSpecifiersFromPlistName:@"AxsSwapTuneRoot"
                                                           target:self] mutableCopy];
        [items addObject:[PSSpecifier preferenceSpecifierNamed:@"操作" target:self
                     set:nil get:nil detail:nil cell:PSGroupCell edit:nil]];
        [self axsSwapTuneAddButton:@"刷新" action:@selector(axsSwapTuneRefresh:) to:items];
        [items addObject:[PSSpecifier preferenceSpecifierNamed:@"关于我们" target:self
                     set:nil get:nil detail:nil cell:PSGroupCell edit:nil]];
        [self axsSwapTuneAddButton:@"Sileo 越狱源" action:@selector(axsSwapTuneOpenRepository:) to:items];
        [self axsSwapTuneAddButton:@"TG分享频道" action:@selector(axsSwapTuneOpenTelegram:) to:items];
        [self axsSwapTuneAddButton:@"QQ交流群组" action:@selector(axsSwapTuneOpenQQ:) to:items];
        _specifiers = items;
    }
    return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}

- (id)axsSwapTuneValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if ([key isEqualToString:@"model"] || [key isEqualToString:@"darwin"]) {
        struct utsname info;
        if (axs_swaptune_read_uname(&info)) {
            return [key isEqualToString:@"model"] ? @(info.machine) : @(info.release);
        }
    } else if ([key isEqualToString:@"build"]) {
        char build[128];
        if (axs_swaptune_read_build(build, sizeof(build))) {
            return @(build);
        }
    } else if ([key isEqualToString:@"memory"]) {
        uint64_t bytes;
        if (axs_swaptune_read_memory(&bytes)) {
            return [NSString stringWithFormat:@"%.2f GiB", (double)bytes / 1073741824.0];
        }
    } else if ([key isEqualToString:@"swapTotal"] || [key isEqualToString:@"swapUsed"] ||
               [key isEqualToString:@"swapAvailable"]) {
        struct xsw_usage swap;
        if (axs_swaptune_read_swap(&swap)) {
            uint64_t bytes = [key isEqualToString:@"swapTotal"] ? swap.xsu_total :
                [key isEqualToString:@"swapUsed"] ? swap.xsu_used : swap.xsu_avail;
            return [NSString stringWithFormat:@"%.2f MiB", (double)bytes / 1048576.0];
        }
    } else if ([key isEqualToString:@"swapAllApps"]) {
        int32_t value;
        if (axs_swaptune_read_swap_all_apps(&value)) {
            return [NSString stringWithFormat:@"%d（%@）", value, value ? @"已开启" : @"已关闭"];
        }
    }
    return @"不可用";
}

- (void)axsSwapTuneAddButton:(NSString *)title action:(SEL)action to:(NSMutableArray *)items {
    PSSpecifier *item = [PSSpecifier preferenceSpecifierNamed:title target:self
                          set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    item.buttonAction = action;
    [items addObject:item];
}

- (void)axsSwapTuneRefresh:(id)sender {
    [self reloadSpecifiers];
}

- (void)axsSwapTuneOpenURL:(NSURL *)url fallback:(NSURL *)fallback {
    if (!url) return;
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        if (fallback) {
            [self axsSwapTuneOpenURL:fallback fallback:nil];
        } else {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法打开链接"
                message:@"请确认已安装对应应用。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        }
    }];
}

- (void)axsSwapTuneOpenRepository:(id)sender {
    NSString *source = @"https://axs66.github.io/pro";
    NSString *encoded = [source stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    NSURL *primary = [NSURL URLWithString:[@"sileo://source/" stringByAppendingString:encoded ?: source]];
    [self axsSwapTuneOpenURL:primary fallback:[NSURL URLWithString:source]];
}

- (void)axsSwapTuneOpenTelegram:(id)sender {
    [self axsSwapTuneOpenURL:[NSURL URLWithString:@"tg://resolve?domain=wxfx8"]
                   fallback:[NSURL URLWithString:@"https://t.me/wxfx8"]];
}

- (void)axsSwapTuneOpenQQ:(id)sender {
    [self axsSwapTuneOpenURL:[NSURL URLWithString:@"mqqapi://card/show_pslcard?src_type=internal&version=1&uin=678055716&card_type=group&source=qrcode"]
                   fallback:nil];
}

@end
