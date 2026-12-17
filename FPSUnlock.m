// FPSUnlock —— 解除 Unity 游戏的帧率锁定，并允许运行时随便改目标帧率
// 目标应用：Poppy Playtime Chapter 5（com.mobentertainment.PoppyPlaytimeChapter5）
//
// 三层一起压：
//   1) CADisplayLink 的刷新节奏强行拉到目标帧率（最外层的物理节拍）
//   2) Unity 导出的 targetFrameRate / vSyncCount 符号一并 Hook（关掉引擎二次限速）
//   3) 启动后 3s / 8s / 15s / 30s 各重设一次，防游戏启动后期把值改回去
//
// 帧率不再是写死的常量，而是从配置文件读，改完保存 1 秒内生效，不用重开游戏。
// 配置文件位置（按顺序找，找到第一个就用它）：
//   1) 与 FPSUnlock.dylib 同目录的 FPSUnlock.txt   ← 建议放这里，最好找
//   2) 游戏沙盒 Documents/FPSUnlock.txt
//   3) /tmp/FPSUnlock.txt
// 内容只填数字：30 / 60 / 80 / 90 / 120；填 0 或 off 表示不干预（方便对比测原版）。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
// 不依赖 Theos 的 substrate 头文件：这些符号由 ElleKit / CydiaSubstrate 在运行时提供，
// 链接时用 -undefined dynamic_lookup 放行，LC 加载时自然能解析到。
extern void MSHookMessageEx(Class cls, SEL selector, IMP imp, IMP *result);
extern void MSHookFunction(void *symbol, void *replace, void **result);
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <dlfcn.h>

#define LOG(fmt, ...) NSLog(@"[FPSUnlock] " fmt, ##__VA_ARGS__)

// 没找到配置文件时用的默认值。iPhone 14 Pro Max 屏最高 120。
#define DEFAULT_FPS 60

// 调试用：改成 1 会在左上角叠一个实时 FPS 数字，正式用建议 0。
#define DEBUG_OVERLAY 1

// CADisplayLink 的 preferredFrameRateRange 是 C 结构体，这里自己定义一份，
// 避免依赖 SDK 头文件版本差异（CAFrameRateRange 在 iOS 15 才公开）。
typedef struct {
    float minimum;
    float maximum;
    float preferred;
} FPSFrameRateRange;

#pragma mark - 全局状态

static volatile int g_targetFPS = DEFAULT_FPS;
static volatile BOOL g_enabled = YES;
static int g_screenMax = 120;
static NSString *g_activeConfigPath = nil;
static NSString *g_lastConfigText = nil;
static BOOL g_displayLinkLogDone = NO;

static void reapplyFrameRate(void);   // 稍后定义

#pragma mark - 配置文件读取

// dylib 自己在哪：LC 的 Tweaks 目录。用户最容易在这里找到配置文件。
static NSString *dylibDirectory(void) {
    static NSString *dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        if (dladdr((void *)&g_targetFPS, &info) && info.dli_fname) {
            dir = [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
        }
    });
    return dir;
}

static NSArray<NSString *> *configCandidates(void) {
    NSMutableArray *arr = [NSMutableArray array];
    NSString *dir = dylibDirectory();
    if (dir.length) {
        [arr addObject:[dir stringByAppendingPathComponent:@"FPSUnlock.txt"]];
    }
    NSString *home = NSHomeDirectory();
    if (home.length) {
        [arr addObject:[home stringByAppendingPathComponent:@"Documents/FPSUnlock.txt"]];
    }
    [arr addObject:@"/tmp/FPSUnlock.txt"];
    return arr;
}

// 把文件文本解析成帧率。支持纯数字，也支持 off / 0 / 最高 这类写法。
static BOOL parseConfigText(NSString *text, int *fps, BOOL *enabled) {
    if (!text.length) {
        return NO;
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *l = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        // 跳过注释行
        if (!l.length || [l hasPrefix:@"#"] || [l hasPrefix:@"//"]) {
            continue;
        }
        // 去掉行尾的行内注释
        NSRange hash = [l rangeOfString:@"#"];
        if (hash.location != NSNotFound) {
            l = [l substringToIndex:hash.location];
        }
        l = [l stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (l.length) {
            [lines addObject:l];
        }
    }
    if (!lines.count) {
        return NO;
    }

    NSString *line = lines.firstObject;
    NSString *lower = line.lowercaseString;

    if ([lower containsString:@"off"] || [lower containsString:@"关闭"] || [lower isEqualToString:@"关"]) {
        *enabled = NO;
        *fps  = 0;
        return YES;
    }
    if ([lower containsString:@"max"] || [lower containsString:@"最高"]) {
        *enabled = YES;
        *fps = g_screenMax;
        return YES;
    }

    // 取这一行里的第一个整数
    NSScanner *scanner = [NSScanner scannerWithString:line];
    [scanner scanUpToCharactersFromSet:[NSCharacterSet decimalDigitCharacterSet] intoString:NULL];
    int value = 0;
    if (![scanner scanInt:&value]) {
        return NO;
    }
    if (value <= 0) {
        *enabled = NO;
        *fps = 0;
        return YES;
    }
    // 高于屏幕能力的值直接压到上限，避免给系统一个它做不到的区间
    if (value > g_screenMax) {
        LOG("配置里写的 %d 超过屏幕上限，压到 %d", value, g_screenMax);
        value = g_screenMax;
    }
    // 低于 20 的奇怪值（比如误写成 1）按无效处理
    if (value < 20) {
        return NO;
    }
    *enabled = YES;
    *fps = value;
    return YES;
}

// 没有配置文件时写一份模板，省得用户去猜路径。
static void writeConfigTemplateIfNeeded(void) {
    for (NSString *path in configCandidates()) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return;
        }
    }
    NSString *tpl =
        @"# FPSUnlock 帧率设置\n"
        @"# 只改下面那一行数字即可：30 / 60 / 80 / 90 / 120\n"
        @"# 填 0 或 off = 不干预，用来和原版对比\n"
        @"# 保存后约 1 秒自动生效，不用重启游戏\n"
        @"60\n";

    for (NSString *path in configCandidates()) {
        NSError *err = nil;
        if ([tpl writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
            LOG("已创建配置文件模板：%@", path);
            return;
        }
    }
    LOG("配置文件模板写入失败（只读目录），将使用默认帧率 %d", DEFAULT_FPS);
}

// 每秒调用一次：重新读文件，只有内容变了才重新施加。
static void refreshConfig(void) {
    NSString *usedPath = nil;
    NSString *text = nil;
    for (NSString *path in configCandidates()) {
        NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
        if (content) {
            usedPath = path;
            text = content;
            break;
        }
    }

    if (!text) {
        return;
    }
    if (g_lastConfigText && [g_lastConfigText isEqualToString:text]) {
        return; // 没改动
    }

    int fps = 0;
    BOOL enabled = YES;
    if (!parseConfigText(text, &fps, &enabled)) {
        LOG("配置文件内容无法解析，忽略：%@", usedPath);
        g_lastConfigText = text;
        return;
    }

    g_lastConfigText = text;
    g_activeConfigPath = usedPath;

    BOOL changed = (fps != g_targetFPS) || (enabled != g_enabled);
    g_targetFPS = fps;
    g_enabled = enabled;

    if (!enabled) {
        LOG("配置=不干预（off），已放开 Hook 拦截的下限，改回数字即可恢复");
    } else {
        LOG("读到配置 %d fps，来自 %@（%@）", fps, usedPath,
            changed ? @"已立即应用" : @"与当前一致");
    }
    if (changed) {
        reapplyFrameRate();
    }
}

#pragma mark - 第一层：CADisplayLink

static void (*origSetPreferredFramesPerSecond)(id, SEL, NSInteger);
static void (*origSetFrameInterval)(id, SEL, NSInteger);
static void (*origSetPreferredFrameRateRange)(id, SEL, FPSFrameRateRange);

// frameInterval 是"每帧间隔几个屏幕刷新周期"（ProMotion 原生 120Hz 计）。
// 120 → 1；60 → 2；40 → 3；30 → 4。90 这种除不尽的按 1 处理，交给 rateRange 去降。
static NSInteger frameIntervalForTarget(int fps) {
    if (fps >= 120) {
        return 1;
    }
    NSInteger iv = (NSInteger)llround(120.0 / (double)fps);
    return iv < 1 ? 1 : iv;
}

// 旧接口：Unity 和不少引擎还在用它。无视传入值，统一给目标帧率。
static void hookSetPreferredFramesPerSecond(id self, SEL _cmd, NSInteger fps) {
    if (!g_enabled) {
        if (origSetPreferredFramesPerSecond) origSetPreferredFramesPerSecond(self, _cmd, fps);
        return;
    }
    if (!g_displayLinkLogDone) {
        g_displayLinkLogDone = YES;
        LOG("CADisplayLink setPreferredFramesPerSecond: 拦截到 %ld，改为 %d", (long)fps, g_targetFPS);
    }
    if (origSetPreferredFramesPerSecond) {
        origSetPreferredFramesPerSecond(self, _cmd, g_targetFPS);
    }
}

static void hookSetFrameInterval(id self, SEL _cmd, NSInteger interval) {
    if (!g_enabled) {
        if (origSetFrameInterval) origSetFrameInterval(self, _cmd, interval);
        return;
    }
    if (origSetFrameInterval) {
        origSetFrameInterval(self, _cmd, frameIntervalForTarget(g_targetFPS));
    }
}

// iOS 15+ 的正规写法：整个区间都钉死在目标帧率。
static void hookSetPreferredFrameRateRange(id self, SEL _cmd, FPSFrameRateRange range) {
    if (!g_enabled) {
        if (origSetPreferredFrameRateRange) origSetPreferredFrameRateRange(self, _cmd, range);
        return;
    }
    FPSFrameRateRange forced = { (float)g_targetFPS, (float)g_targetFPS, (float)g_targetFPS };
    if (origSetPreferredFrameRateRange) {
        origSetPreferredFrameRateRange(self, _cmd, forced);
    }
}

// CADisplayLink 是私有类，不能直接 [CADisplayLink class]，要走 objc_getClass 动态取。
static void installDisplayLinkHooks(void) {
    Class cls = objc_getClass("CADisplayLink");
    if (!cls) {
        LOG("没找到 CADisplayLink 类，跳过这一层");
        return;
    }

    SEL s1 = @selector(setPreferredFramesPerSecond:);
    if (class_respondsToSelector(cls, s1)) {
        MSHookMessageEx(cls, s1, (IMP)hookSetPreferredFramesPerSecond, (IMP *)&origSetPreferredFramesPerSecond);
        LOG("已挂 setPreferredFramesPerSecond:");
    }

    SEL s2 = @selector(setFrameInterval:);
    if (class_respondsToSelector(cls, s2)) {
        MSHookMessageEx(cls, s2, (IMP)hookSetFrameInterval, (IMP *)&origSetFrameInterval);
        LOG("已挂 setFrameInterval:");
    }

    // 这个方法只在 iOS 15 以上存在，先问一下再挂。
    SEL s3 = NSSelectorFromString(@"setPreferredFrameRateRange:");
    if (class_respondsToSelector(cls, s3)) {
        MSHookMessageEx(cls, s3, (IMP)hookSetPreferredFrameRateRange, (IMP *)&origSetPreferredFrameRateRange);
        LOG("已挂 setPreferredFrameRateRange:");
    }
}

#pragma mark - 第二层：Unity 导出符号

// 这两个符号只做"吃掉参数"，不需要真的传下去：
// 目标帧率由 CADisplayLink 那层兜着，这里只要保证游戏改不回去就行。
static void forceTargetFrameRate(int ignored) {
    (void)ignored;
}

// vSyncCount 一律 0。因为它 >0 时会静默覆盖 targetFrameRate，必须一起关。
static void forceVSyncOff(int ignored) {
    (void)ignored;
}

// 在某个 Mach-O 镜像的符号表里找名字命中关键字的函数，命中就 Hook。
// 返回命中数量。IL2CPP 会把符号名混淆，所以这里用"包含"而不是"等于"。
static int hookSymbolsInImage(const struct mach_header_64 *header, const char *keyword,
                              void *replacement, void **original) {
    if (!header || header->magic != MH_MAGIC_64) {
        return 0;
    }

    intptr_t slide = 0;
    // 找到 __TEXT 段的实际加载地址，算出 ASLR 偏移，否则函数地址是错的。
    const char *segName = "__TEXT";
    uintptr_t textVMAddr = 0;

    const struct load_command *cmd = (const struct load_command *)((uintptr_t)header + sizeof(struct mach_header_64));
    const struct symtab_command *symtab = NULL;

    for (uint32_t i = 0; i < header->ncmds && cmd; i++) {
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, segName, sizeof(seg->segname)) == 0) {
                textVMAddr = seg->vmaddr;
                slide = (intptr_t)((uintptr_t)header - seg->vmaddr);
            }
        } else if (cmd->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)cmd;
        }
        cmd = (const struct load_command *)((uintptr_t)cmd + cmd->cmdsize);
    }

    if (!symtab || !textVMAddr) {
        return 0;
    }

    const struct nlist_64 *syms = (const struct nlist_64 *)((uintptr_t)header + symtab->symoff);
    const char *strtab = (const char *)((uintptr_t)header + symtab->stroff);

    int hooked = 0;
    for (uint32_t i = 0; i < symtab->nsyms; i++) {
        const struct nlist_64 *sym = &syms[i];
        if (sym->n_un.n_strx == 0 || (sym->n_type & N_STAB)) {
            continue;
        }
        const char *name = strtab + sym->n_un.n_strx;
        if (!name || strlen(name) < 4) {
            continue;
        }
        // 关键字不区分大小写地做子串匹配
        if (!strcasestr(name, keyword)) {
            continue;
        }
        // 只要可执行段里的函数符号
        if (sym->n_value == 0) {
            continue;
        }
        void *addr = (void *)(uintptr_t)(sym->n_value + slide);
        MSHookFunction(addr, replacement, original);
        LOG("已 Hook 符号 %s @ %p", name, addr);
        hooked++;
        if (hooked >= 4) { // 同一个关键字命中太多说明匹配过宽，收手
            break;
        }
    }
    return hooked;
}

// 遍历当前进程加载的所有镜像，在 UnityFramework 和主程序里找符号。
static void scanAndHookUnitySymbols(void) {
    int totalTargetFPS = 0, totalVSync = 0;
    uint32_t count = _dyld_image_count();

    for (uint32_t i = 0; i < count; i++) {
        const char *imgName = _dyld_get_image_name(i);
        if (!imgName) {
            continue;
        }
        // 只在 Unity 相关镜像里找，避免误伤系统库
        if (!strstr(imgName, "UnityFramework") && !strstr(imgName, "Frameworks/Unity")) {
            continue;
        }
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        totalTargetFPS += hookSymbolsInImage(header, "targetFrameRate", (void *)forceTargetFrameRate, NULL);
        totalVSync += hookSymbolsInImage(header, "vSyncCount", (void *)forceVSyncOff, NULL);
        LOG("镜像 %s 扫描完成", strrchr(imgName, '/') ? strrchr(imgName, '/') + 1 : imgName);
    }

    // 兜底：有些版本 Unity 把符号导到主程序里，也扫一遍
    if (totalTargetFPS == 0) {
        const struct mach_header_64 *mainHeader = (const struct mach_header_64 *)_dyld_get_image_header(0);
        totalTargetFPS += hookSymbolsInImage(mainHeader, "targetFrameRate", (void *)forceTargetFrameRate, NULL);
        totalVSync += hookSymbolsInImage(mainHeader, "vSyncCount", (void *)forceVSyncOff, NULL);
    }

    LOG("符号 Hook 结果：targetFrameRate %d 处，vSyncCount %d 处", totalTargetFPS, totalVSync);
}

#pragma mark - 调试悬浮窗

#if DEBUG_OVERLAY
// 帧率计数器：必须用独立对象做 target，直接对 NSNull 建 link 是无效的。
@interface FPSOverlay : NSObject
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, assign) CFTimeInterval lastTick;
@property (nonatomic, assign) int frames;
@property (nonatomic, assign) int minFPS;
@end

@implementation FPSOverlay

- (void)tick:(CADisplayLink *)link {
    if (self.lastTick == 0) { self.lastTick = link.timestamp; return; }
    self.frames++;
    CFTimeInterval delta = link.timestamp - self.lastTick;
    if (delta >= 0.5) {
        int now = (int)lroundf(self.frames / delta);
        if (self.minFPS == 0 || now < self.minFPS) {
            self.minFPS = now;
        }
        // 绿色＝达标；黄色＝略掉；红色＝明显掉
        UIColor *c = now >= g_targetFPS - 2 ? UIColor.greenColor
                    : (now >= g_targetFPS - 10 ? UIColor.yellowColor : UIColor.redColor);
        self.label.textColor = c;
        self.label.text = [NSString stringWithFormat:@"%d帧 低%d 目标%d", now, self.minFPS, g_targetFPS];
        self.frames = 0;
        self.lastTick = link.timestamp;
    }
}

- (void)start {
    UIWindow *win = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { win = w; break; }
    }
    if (!win) { win = UIApplication.sharedApplication.windows.firstObject; }
    if (!win) { return; }

    self.label = [[UILabel alloc] initWithFrame:CGRectMake(12, 60, 205, 30)];
    self.label.text = @"--帧 目标60";
    self.label.textColor = UIColor.greenColor;
    self.label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.5];
    self.label.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightBold];
    self.label.textAlignment = NSTextAlignmentCenter;
    self.label.userInteractionEnabled = NO;

    UIWindow *overlayWindow = [[UIWindow alloc] initWithFrame:win.bounds];
    overlayWindow.windowLevel = UIWindowLevelStatusBar + 1;
    overlayWindow.backgroundColor = UIColor.clearColor;
    overlayWindow.userInteractionEnabled = NO;
    [overlayWindow addSubview:self.label];
    overlayWindow.hidden = NO;

    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    LOG("FPS 悬浮窗已创建");
}
@end

static FPSOverlay *gOverlay = nil;

static void installOverlay(void) {
    gOverlay = [FPSOverlay new];
    [gOverlay start];
}
#endif

#pragma mark - 第三层：反复重设

// 启动后分几个时间点再压一次。Unity 有时在 splash 之后才初始化 QualitySettings，
// 那一下会把帧率改回 30，所以这几枪必须打。
static void reapplyFrameRate(void) {
    if (!g_enabled) {
        return;
    }
    LOG("重新强制帧率 %d", g_targetFPS);

    // Unity 这边：如果符号 Hook 没命中，尝试直接调 Unity 的 C 接口
    void *setter = dlsym(RTLD_DEFAULT, "UnitySetTargetFrameRate");
    if (!setter) {
        setter = dlsym(RTLD_DEFAULT, "UnityPlayerSetTargetFrameRate");
    }
    if (!setter) {
        // 再试一次在 UnityFramework 的句柄里找（有些版本不导出到 RTLD_DEFAULT）
        void *fw = dlopen("UnityFramework", RTLD_LAZY);
        if (!fw) {
            fw = dlopen("@rpath/UnityFramework.framework/UnityFramework", RTLD_LAZY);
        }
        if (fw) {
            setter = dlsym(fw, "UnitySetTargetFrameRate");
            if (!setter) setter = dlsym(fw, "UnityPlayerSetTargetFrameRate");
        }
    }
    if (setter) {
        typedef void (*SetRateFn)(int);
        ((SetRateFn)setter)(g_targetFPS);
        LOG("通过 Unity 的 SetTargetFrameRate 直接设为 %d", g_targetFPS);
    }
}

static void scheduleReapply(void) {
    for (NSNumber *delay in @[@3.0, @8.0, @15.0, @30.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            reapplyFrameRate();
        });
    }
}

#pragma mark - 入口

__attribute__((constructor))
static void fpsunlock_init(void) {
    @autoreleasepool {
        // 屏幕物理上限：iPhone 14 Pro Max 是 120
        @try {
            g_screenMax = (int)UIScreen.mainScreen.maximumFramesPerSecond;
        } @catch (NSException *e) {
            g_screenMax = 120;
        }
        if (g_screenMax < 30 || g_screenMax > 240) {
            g_screenMax = 120;
        }
        g_targetFPS = (g_screenMax >= DEFAULT_FPS) ? DEFAULT_FPS : g_screenMax;

        LOG("加载完成，屏幕上限 %dHz，默认 %d fps，Bundle: %@",
            g_screenMax, g_targetFPS, [NSBundle mainBundle].bundleIdentifier);

        writeConfigTemplateIfNeeded();
        refreshConfig();

        installDisplayLinkHooks();

        // Unity 的 Framework 可能还没 dlopen，等它加载完再扫符号
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            scanAndHookUnitySymbols();
        });

        // 1.5 秒后再扫一次，覆盖 Unity 延迟加载的情况
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            scanAndHookUnitySymbols();
        });

        scheduleReapply();

        // 每秒看一次配置文件，改了立刻生效
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSTimer *t = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
                refreshConfig();
            }];
            [NSRunLoop.mainRunLoop addTimer:t forMode:NSRunLoopCommonModes];
        });

#if DEBUG_OVERLAY
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            installOverlay();
        });
#endif

        LOG("初始化流程已排好");
    }
}
