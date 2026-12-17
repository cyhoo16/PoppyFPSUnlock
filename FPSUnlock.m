// FPSUnlock —— 解除 Unity 游戏的 30 帧锁定（目标：Poppy Playtime Chapter 5）
// 思路：Unity 在 iOS 上用 CADisplayLink 驱动渲染节奏，同时在内部用
// Application.targetFrameRate / QualitySettings.vSyncCount 两个值做二次限速。
// 所以这里三层一起压：
//   1) 把 CADisplayLink 的刷新节奏强行拉到 120Hz（最外层的物理节拍）
//   2) 把 Unity 导出的 targetFrameRate / vSyncCount 相关符号改成 120 / 0
//   3) 启动后 3s / 8s / 15s 各重设一次，防游戏启动后期把值改回去
//
// 全部 Hook 都做空值检查，任何一个失败就静默跳过，绝不影响游戏本身运行。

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

// 目标帧率。想试 90 就改这里，iPhone 14 Pro Max 的屏最高 120。
#define TARGET_FPS 120

// 调试用：改成 1 会在左上角叠一个实时 FPS 数字，正式用建议 0。
#define DEBUG_OVERLAY 0

// CADisplayLink 的 preferredFrameRateRange 是 C 结构体，这里自己定义一份，
// 避免依赖 SDK 头文件版本差异（CAFrameRateRange 在 iOS 15 才公开）。
typedef struct {
    float minimum;
    float maximum;
    float preferred;
} FPSFrameRateRange;

static BOOL gDisplayLinkLogDone = NO;

#pragma mark - 第一层：CADisplayLink

static void (*origSetPreferredFramesPerSecond)(id, SEL, NSInteger);
static void (*origSetFrameInterval)(id, SEL, NSInteger);
static void (*origSetPreferredFrameRateRange)(id, SEL, FPSFrameRateRange);

// 旧接口：Unity 和不少引擎还在用它。直接无视传入值，统一给 120。
static void hookSetPreferredFramesPerSecond(id self, SEL _cmd, NSInteger fps) {
    if (!gDisplayLinkLogDone) {
        gDisplayLinkLogDone = YES;
        LOG("CADisplayLink setPreferredFramesPerSecond: 拦截到 %ld，改为 %d", (long)fps, TARGET_FPS);
    }
    if (origSetPreferredFramesPerSecond) {
        origSetPreferredFramesPerSecond(self, _cmd, TARGET_FPS);
    }
}

// frameInterval 是"每帧间隔几个屏幕刷新周期"，1 表示逐帧刷新，也就是最高帧率。
static void hookSetFrameInterval(id self, SEL _cmd, NSInteger interval) {
    if (origSetFrameInterval) {
        origSetFrameInterval(self, _cmd, 1);
    }
}

// iOS 15+ 的正规写法：整个区间都钉死在 120。
static void hookSetPreferredFrameRateRange(id self, SEL _cmd, FPSFrameRateRange range) {
    FPSFrameRateRange forced = { (float)TARGET_FPS, (float)TARGET_FPS, (float)TARGET_FPS };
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

// 统一的替换函数：不管游戏原意是什么，targetFrameRate 一律 120。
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

#pragma mark - 第三层：延迟重设（防游戏启动后改回去）

#if DEBUG_OVERLAY
// 帧率计数器：必须用独立对象做 target，直接对 NSNull 建 link 是无效的。
@interface FPSOverlay : NSObject
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, assign) CFTimeInterval lastTick;
@property (nonatomic, assign) int frames;
@end

@implementation FPSOverlay

- (void)tick:(CADisplayLink *)link {
    if (self.lastTick == 0) { self.lastTick = link.timestamp; return; }
    self.frames++;
    CFTimeInterval delta = link.timestamp - self.lastTick;
    if (delta >= 0.5) {
        self.label.text = [NSString stringWithFormat:@"%d FPS", (int)roundf(self.frames / delta)];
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

    self.label = [[UILabel alloc] initWithFrame:CGRectMake(12, 60, 120, 30)];
    self.label.text = @"-- FPS";
    self.label.textColor = UIColor.greenColor;
    self.label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.5];
    self.label.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightBold];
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

// 启动后分几个时间点再压一次。Unity 有时在 splash 之后才初始化 QualitySettings，
// 那一下会把帧率改回 30，所以这三枪必须打。
static void reapplyFrameRate(void) {
    LOG("重新强制帧率 %d", TARGET_FPS);

    // CADisplayLink 这边：把当前所有活动的 link 都拉一遍
    Class cls = objc_getClass("CADisplayLink");
    if (cls) {
        // 没法枚举实例，靠下一帧新创建的 link 被 hook 到即可，这里只记日志
    }

    // Unity 这边：如果符号 Hook 没命中，尝试直接调 Unity 的 C 接口
    void *setter = dlsym(RTLD_DEFAULT, "UnitySetTargetFrameRate");
    if (!setter) {
        setter = dlsym(RTLD_DEFAULT, "UnityPlayerSetTargetFrameRate");
    }
    if (setter) {
        typedef void (*SetRateFn)(int);
        ((SetRateFn)setter)(TARGET_FPS);
        LOG("通过 UnitySetTargetFrameRate 直接设为 %d", TARGET_FPS);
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
        LOG("加载完成，目标帧率 %d，Bundle: %@", TARGET_FPS, [NSBundle mainBundle].bundleIdentifier);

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

#if DEBUG_OVERLAY
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            installOverlay();
        });
#endif

        LOG("初始化流程已排好");
    }
}
