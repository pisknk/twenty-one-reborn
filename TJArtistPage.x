#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "TJCatalogAPI.h"
#import "TJPrefsStore.h"
#import "TJEngine.h"
#import "TJInternal.h"

static const void *kTJAPSurfaceKey = &kTJAPSurfaceKey;
static const void *kTJAPNameKey = &kTJAPNameKey;
static const void *kTJAPPaintStampKey = &kTJAPPaintStampKey;
static const void *kTJAPFadeKey = &kTJAPFadeKey;
static const void *kTJAPHiddenKey = &kTJAPHiddenKey;
static const void *kTJAPPendingKey = &kTJAPPendingKey;
static const void *kTJAPFirstTintKey = &kTJAPFirstTintKey;
static const void *kTJAPScrollPageKey = &kTJAPScrollPageKey;
static const void *kTJAPDenseKey = &kTJAPDenseKey;

static CFTimeInterval tj_apT0 = 0;
static NSUInteger tj_apClearCount = 0;
static int tj_apInViewSetter = 0;

@interface TJAPWeakBox : NSObject
@property(nonatomic, weak) UIViewController *vc;
@end
@implementation TJAPWeakBox
@end

static void tj_apLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void tj_apLog(NSString *fmt, ...) {
    if (!tj_debugLoggingEnabled()) return;
    static NSUInteger lines = 0;
    if (lines++ >= 4000) return;
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    if (tj_apT0 > 0) msg = [NSString stringWithFormat:@"t=+%.2f %@", CACurrentMediaTime() - tj_apT0, msg];
    NSData *data = [[msg stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    NSString *dir = @"/var/mobile/Media/TwentyOne";
    NSString *path = [dir stringByAppendingPathComponent:@"artistpage_log.txt"];
    @try {
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        if (lines == 1) [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) { [data writeToFile:path atomically:YES]; return; }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
    } @catch (__unused id e) {}
}

@interface TJAPFadeView : UIView
@property(nonatomic, strong) UIVisualEffectView *blur;
@property(nonatomic, strong) CAGradientLayer *blurMask;
@property(nonatomic, strong) CAGradientLayer *tint;
- (void)setSurface:(UIColor *)surface dark:(BOOL)dark;
@end

@implementation TJAPFadeView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        _blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        _blurMask = [CAGradientLayer layer];
        _blurMask.colors = @[(id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0 alpha:0.75].CGColor, (id)UIColor.blackColor.CGColor];
        _blurMask.locations = @[@0.0, @0.55, @1.0];
        _blur.layer.mask = _blurMask;
        [self addSubview:_blur];
        _tint = [CAGradientLayer layer];
        [self.layer addSublayer:_tint];
    }
    return self;
}
- (void)setSurface:(UIColor *)surface dark:(BOOL)dark {
    self.blur.effect = [UIBlurEffect effectWithStyle:dark ? UIBlurEffectStyleSystemUltraThinMaterialDark
                                                          : UIBlurEffectStyleSystemUltraThinMaterialLight];
    self.tint.colors = @[(id)[surface colorWithAlphaComponent:0.0].CGColor,
                         (id)[surface colorWithAlphaComponent:0.45].CGColor,
                         (id)[surface colorWithAlphaComponent:0.85].CGColor,
                         (id)surface.CGColor];
    self.tint.locations = @[@0.0, @0.45, @0.8, @1.0];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.blur.frame = self.bounds;
    self.blurMask.frame = self.bounds;
    self.tint.frame = self.bounds;
    [CATransaction commit];
}
@end

static BOOL tj_apEnabled(void) {
    return prefBool(@"enabled", YES) && prefBool(@"artistPageColors", YES);
}

static UIViewController *tj_apNearestVC(UIView *v) {
    UIResponder *r = v.nextResponder;
    while (r && ![r isKindOfClass:[UIViewController class]]) r = r.nextResponder;
    return (UIViewController *)r;
}

static NSString *tj_apTitle(UIViewController *vc) {
    for (; vc; vc = vc.parentViewController) {
        NSString *t = vc.navigationItem.title.length ? vc.navigationItem.title : vc.title;
        if (t.length) return t;
    }
    return nil;
}

static UIView *tj_apChild(UIView *parent, NSString *classPart) {
    for (UIView *v in parent.subviews) {
        if ([NSStringFromClass(v.class) containsString:classPart]) return v;
    }
    return nil;
}

static UIColor *tj_apColorFromHex(NSString *hex) {
    unsigned int v = 0;
    if (hex.length != 6 || ![[NSScanner scannerWithString:hex] scanHexInt:&v]) return nil;
    return [UIColor colorWithRed:((v >> 16) & 0xff) / 255.0 green:((v >> 8) & 0xff) / 255.0 blue:(v & 0xff) / 255.0 alpha:1.0];
}

static BOOL tj_apSurfaceIsDark(UIColor *surface) {
    return tj_colorLuminance(surface) < 0.74 || !colorIsLight(surface);
}

#pragma mark - Colour

static void tj_apLargestImage(UIView *v, UIView *skip, int depth, UIImageView **best) {
    if (depth > 6 || v == skip || v.hidden || [v isKindOfClass:[TJAPFadeView class]]) return;
    if ([v isKindOfClass:[UIImageView class]]) {
        UIImageView *iv = (UIImageView *)v;
        CGFloat area = iv.bounds.size.width * iv.bounds.size.height;
        if (iv.image && iv.image.size.width > 100 &&
            (!*best || area > (*best).bounds.size.width * (*best).bounds.size.height)) *best = iv;
    }
    for (UIView *s in v.subviews) tj_apLargestImage(s, skip, depth + 1, best);
}

static NSCache<NSString *, UIColor *> *tj_apSurfaceCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 60; });
    return cache;
}

static NSString *const kTJAPSavedSurfacesKey = @"TJArtistPageSurfaces.v1";

static UIColor *tj_apSavedSurface(NSString *name) {
    NSDictionary *e = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kTJAPSavedSurfacesKey][name];
    if (![e isKindOfClass:[NSDictionary class]]) return nil;
    if ([NSDate date].timeIntervalSince1970 - [e[@"at"] doubleValue] > 7 * 86400) return nil;
    NSArray *c = e[@"rgb"];
    if (![c isKindOfClass:[NSArray class]] || c.count != 3) return nil;
    return [UIColor colorWithRed:[c[0] doubleValue] green:[c[1] doubleValue] blue:[c[2] doubleValue] alpha:1.0];
}

static void tj_apSaveSurface(NSString *name, UIColor *surface) {
    CGFloat r, g, b, a;
    if (![surface getRed:&r green:&g blue:&b alpha:&a]) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *all = [([d dictionaryForKey:kTJAPSavedSurfacesKey] ?: @{}) mutableCopy];
    if (all.count > 300) [all removeAllObjects];
    all[name] = @{@"rgb": @[@(r), @(g), @(b)], @"at": @([NSDate date].timeIntervalSince1970)};
    [d setObject:all forKey:kTJAPSavedSurfacesKey];
}

static UIColor *tj_apDominantOfBottom(UIImage *image) {
    CGImageRef cg = image.CGImage;
    if (!cg) return nil;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    CGImageRef strip = CGImageCreateWithImageInRect(cg, CGRectMake(0, h * 0.66, w, h * 0.34));
    if (!strip) return nil;
    UIImage *img = [UIImage imageWithCGImage:strip];
    CGImageRelease(strip);
    return dominantColorFromImage(img, prefFloat(@"albumSaturation", 1.52), prefFloat(@"albumBrightness", 0.75));
}

static UIColor *tj_apSampleHeroBottom(UIView *contentView) {
    UIImageView *best = nil;
    tj_apLargestImage(contentView, tj_apChild(contentView, @"PageHeaderContentView"), 0, &best);
    if (!best || best.bounds.size.width < contentView.bounds.size.width * 0.8) return nil;
    return tj_apDominantOfBottom(best.image);
}

#pragma mark - Page backgrounds

static NSHashTable<UIView *> *tj_apRoots(void) {
    static NSHashTable *roots;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ roots = [NSHashTable weakObjectsHashTable]; });
    return roots;
}

static BOOL tj_apIsPlainBackground(UIColor *c) {
    if (!c) return NO;
    static NSArray<UIColor *> *system;
    static UITraitCollection *lightT, *darkT, *darkElevatedT;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        system = @[UIColor.systemBackgroundColor, UIColor.secondarySystemBackgroundColor,
                   UIColor.systemGroupedBackgroundColor, UIColor.secondarySystemGroupedBackgroundColor];
        lightT = [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleLight];
        darkT = [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleDark];
        darkElevatedT = [UITraitCollection traitCollectionWithTraitsFromCollections:@[
            darkT, [UITraitCollection traitCollectionWithUserInterfaceLevel:UIUserInterfaceLevelElevated]]];
    });
    for (UIColor *s in system) if (c == s || [c isEqual:s]) return YES;

    CGFloat lr, lg, lb, la, dr, dg, db, da;
    UIColor *light = [c resolvedColorWithTraitCollection:lightT];
    UIColor *dark = [c resolvedColorWithTraitCollection:darkElevatedT];
    if (![light getRed:&lr green:&lg blue:&lb alpha:&la] || ![dark getRed:&dr green:&dg blue:&db alpha:&da]) return NO;
    if (la < 0.99 || da < 0.99) return NO;
    BOOL lightGrey = fabs(lr - lg) < 0.03 && fabs(lg - lb) < 0.04;
    BOOL darkGrey = fabs(dr - dg) < 0.03 && fabs(dg - db) < 0.04;
    if (!lightGrey || !darkGrey) return NO;
    BOOL lightIsWhite = lr > 0.93, darkIsBlackish = dr < 0.2;
    if (lightIsWhite && darkIsBlackish) return YES;
    BOOL fixed = fabs(lr - dr) < 0.01;
    return fixed && (lr > 0.99 || lr < 0.01);
}

static UIView *tj_apRootFor(UIView *v) {
    static Class imagery;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ imagery = NSClassFromString(@"_TtC16MusicApplication22PromotionalImageryView"); });
    int n = 0;
    for (UIView *p = v; p && n < 48; p = p.superview, n++) {
        if (imagery && [p isKindOfClass:imagery]) return nil;
        if ([p isKindOfClass:[UIControl class]]) return nil;
        if (objc_getAssociatedObject(p, kTJAPSurfaceKey)) return p;
    }
    return nil;
}

static BOOL tj_apIsBandColor(CGSize size, UIColor *c, UITraitCollection *traits, UIView *root) {
    if (!c || !root) return NO;
    CGFloat rootW = root.bounds.size.width;
    if (rootW < 1 || size.width < rootW * 0.98 || size.height < 60) return NO;
    CGFloat r, g, b, a;
    UIColor *resolved = traits ? [c resolvedColorWithTraitCollection:traits] : c;
    if (![resolved getRed:&r green:&g blue:&b alpha:&a] || a < 0.9) return NO;
    UIColor *surface = objc_getAssociatedObject(root, kTJAPSurfaceKey);
    return ![resolved isEqual:surface];
}

static BOOL tj_apIsBand(UIView *v, UIColor *c, UIView *root) {
    return tj_apIsBandColor(v.bounds.size, c, v.traitCollection, root);
}

static BOOL tj_apShouldClear(UIView *v, UIColor *c) {
    if (!c || !tj_apRoots().anyObject) return NO;
    BOOL plain = tj_apIsPlainBackground(c);
    if (!plain && v.bounds.size.height < 60) return NO;
    UIView *root = tj_apRootFor(v);
    if (!root || root == v || !tj_apEnabled()) return NO;
    return plain || tj_apIsBand(v, c, root);
}

static void tj_apClearExisting(UIView *v, UIView *root, TJAPWeakBox *pageBox, int depth) {
    if (depth > 30 || [v isKindOfClass:[TJAPFadeView class]]) return;
    if (pageBox && [v isKindOfClass:[UIScrollView class]] &&
        ((TJAPWeakBox *)objc_getAssociatedObject(v, kTJAPScrollPageKey)).vc != pageBox.vc) {
        objc_setAssociatedObject(v, kTJAPScrollPageKey, pageBox, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    static Class imagery;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ imagery = NSClassFromString(@"_TtC16MusicApplication22PromotionalImageryView"); });
    if (imagery && [v isKindOfClass:imagery]) return;
    if ([v isKindOfClass:[UIControl class]]) return;
    if (depth > 0) {
        UIColor *bg = v.backgroundColor;
        if (!bg && v.layer.backgroundColor) bg = [UIColor colorWithCGColor:v.layer.backgroundColor];
        if (tj_apIsPlainBackground(bg)) {
            v.backgroundColor = UIColor.clearColor;
            v.layer.backgroundColor = nil;
            tj_apClearCount++;
        } else if (tj_apIsBand(v, bg, root)) {
            tj_apLog(@"  band cleared: %@ %@ %@", NSStringFromClass(v.class), NSStringFromCGRect(v.frame), bg);
            v.backgroundColor = UIColor.clearColor;
            v.layer.backgroundColor = nil;
            tj_apClearCount++;
        }
        if (v.bounds.size.width >= root.bounds.size.width * 0.98 && v.bounds.size.height >= 60) {
            for (CALayer *l in v.layer.sublayers) {
                if (l.hidden) continue;
                if ([l isKindOfClass:[CAGradientLayer class]]) {
                    tj_apLog(@"  band gradient hidden in %@ %@", NSStringFromClass(v.class), NSStringFromCGRect(v.frame));
                    l.hidden = YES;
                    tj_apClearCount++;
                } else if (![l.delegate isKindOfClass:[UIView class]] && l.backgroundColor &&
                           tj_apIsBandColor(l.bounds.size, [UIColor colorWithCGColor:l.backgroundColor], nil, root)) {
                    tj_apLog(@"  band layer cleared: %@ in %@ %@", NSStringFromClass(l.class), NSStringFromClass(v.class),
                             NSStringFromCGRect(l.frame));
                    l.backgroundColor = NULL;
                    tj_apClearCount++;
                }
            }
        }
    }
    for (UIView *s in v.subviews) tj_apClearExisting(s, root, pageBox, depth + 1);
}

#pragma mark - Band probe (temporary)

static NSString *tj_apDescColor(UIColor *c, UITraitCollection *t) {
    if (!c) return @"nil";
    UIColor *r = t ? [c resolvedColorWithTraitCollection:t] : c;
    CGFloat R = 0, G = 0, B = 0, A = 0;
    if ([r getRed:&R green:&G blue:&B alpha:&A]) return [NSString stringWithFormat:@"rgba(%.2f,%.2f,%.2f,%.2f)", R, G, B, A];
    return [NSString stringWithFormat:@"%@", c];
}

static NSString *tj_apWhy(UIView *v) {
    static Class imagery;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ imagery = NSClassFromString(@"_TtC16MusicApplication22PromotionalImageryView"); });
    int n = 0;
    for (UIView *p = v; p && n < 48; p = p.superview, n++) {
        if (imagery && [p isKindOfClass:imagery]) return [NSString stringWithFormat:@"skip:photo-area(%@)", p == v ? @"self" : @"ancestor"];
        if ([p isKindOfClass:[UIControl class]]) return [NSString stringWithFormat:@"skip:control(%@)", NSStringFromClass(p.class)];
        if (objc_getAssociatedObject(p, kTJAPSurfaceKey)) return p == v ? @"page-root" : @"in-page";
    }
    return @"outside-page";
}

typedef struct { int r, g, b; } TJAPRGB;

static TJAPRGB tj_apPixelRGB(UIWindow *w, CGPoint p) {
    TJAPRGB out = {-1, -1, -1};
    uint8_t *px = calloc(4, 1);
    if (!px) return out;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, 1, 1, 8, 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (ctx) {
        UIGraphicsPushContext(ctx);
        CGContextTranslateCTM(ctx, 0, 1);
        CGContextScaleCTM(ctx, 1, -1);
        [w drawViewHierarchyInRect:CGRectMake(-p.x, -p.y, w.bounds.size.width, w.bounds.size.height) afterScreenUpdates:NO];
        UIGraphicsPopContext();
        CGContextRelease(ctx);
        out.r = px[0]; out.g = px[1]; out.b = px[2];
    }
    free(px);
    return out;
}

static TJAPRGB tj_apColorRGB(UIColor *c) {
    TJAPRGB out = {-1, -1, -1};
    CGFloat r, g, b, a;
    if ([c getRed:&r green:&g blue:&b alpha:&a]) {
        out.r = (int)lround(r * 255.0); out.g = (int)lround(g * 255.0); out.b = (int)lround(b * 255.0);
    }
    return out;
}

static void tj_apProbeWalk(UIView *v, UIWindow *w, CGPoint pw, int depth, int *count) {
    if (depth > 40 || *count > 160) return;
    CGPoint local = [v convertPoint:pw fromView:w];
    BOOL contains = CGRectContainsPoint(v.bounds, local);
    if (contains) {
        (*count)++;
        NSString *pad = [@"" stringByPaddingToLength:MIN(depth, 30) withString:@" " startingAtIndex:0];
        CGRect inWin = [v convertRect:v.bounds toView:w];
        UIView *root = tj_apRootFor(v);
        NSString *rules = @"";
        if (v.backgroundColor) {
            rules = [NSString stringWithFormat:@" plain=%d band=%d", tj_apIsPlainBackground(v.backgroundColor),
                     root ? tj_apIsBand(v, v.backgroundColor, root) : -1];
        }
        tj_apLog(@"%@%@ win%@ alpha=%.2f hidden=%d opaque=%d bg=%@ layerBg=%@ %@%@", pad, NSStringFromClass(v.class),
                 NSStringFromCGRect(inWin), v.alpha, v.hidden, v.opaque, tj_apDescColor(v.backgroundColor, v.traitCollection),
                 v.layer.backgroundColor ? tj_apDescColor([UIColor colorWithCGColor:v.layer.backgroundColor], nil) : @"nil",
                 tj_apWhy(v), rules);
        for (CALayer *l in v.layer.sublayers) {
            if ([l.delegate isKindOfClass:[UIView class]]) continue;
            CGPoint lp = [v.layer convertPoint:local toLayer:l];
            if (![l containsPoint:lp]) continue;
            tj_apLog(@"%@  ~layer %@ hidden=%d opacity=%.2f bg=%@", pad, NSStringFromClass(l.class), l.hidden, l.opacity,
                     l.backgroundColor ? tj_apDescColor([UIColor colorWithCGColor:l.backgroundColor], nil) : @"nil");
        }
    }
    for (UIView *sub in v.subviews) tj_apProbeWalk(sub, w, pw, depth + 1, count);
}

static UIView *tj_apFindClass(UIView *v, NSString *part, int depth) {
    if ([NSStringFromClass(v.class) containsString:part]) return v;
    if (depth > 12) return nil;
    for (UIView *s in v.subviews) {
        UIView *f = tj_apFindClass(s, part, depth + 1);
        if (f) return f;
    }
    return nil;
}

static void tj_apProbeBand(UIViewController *pageVC, NSString *when, CGFloat stackDy) {
    if (!tj_debugLoggingEnabled()) return;
    UIView *root = pageVC.view;
    UIWindow *w = root.window;
    if (!w) { tj_apLog(@"probe %@: page not on screen", when); return; }
    UIView *content = tj_apFindClass(root, @"PromotionalParallaxContentView", 0);
    CGFloat heroBottom = content ? CGRectGetMaxY([content convertRect:content.bounds toView:w]) : 414;
    CGFloat x = w.bounds.size.width - 10.0;
    tj_apLog(@"\n##### probe %@ (%@) - photo bottom at %.1f, page root %@ bg=%@", when,
             objc_getAssociatedObject(pageVC, kTJAPNameKey), heroBottom, NSStringFromClass(root.class),
             tj_apDescColor(root.backgroundColor, root.traitCollection));
    for (NSNumber *dy in @[@20, @40, @75, @100, @130, @200]) {
        CGPoint p = CGPointMake(x, heroBottom + dy.doubleValue);
        TJAPRGB px = tj_apPixelRGB(w, p);
        tj_apLog(@"y=%.0f: on screen (%d,%d,%d)", p.y, px.r, px.g, px.b);
    }
    CGPoint pw = CGPointMake(x, heroBottom + stackDy);
    tj_apLog(@"stack at %@ (back to front):", NSStringFromCGPoint(pw));
    int count = 0;
    tj_apProbeWalk(w, w, pw, 0, &count);
}

static void tj_apBasics(UIViewController *pageVC, UIColor *surface) {
    UIView *root = pageVC.view;
    UIUserInterfaceStyle style = tj_apSurfaceIsDark(surface) ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
    if (pageVC.overrideUserInterfaceStyle != style) pageVC.overrideUserInterfaceStyle = style;
    if (![root.backgroundColor isEqual:surface]) root.backgroundColor = surface;
    if (!objc_getAssociatedObject(root, kTJAPSurfaceKey)) {
        objc_setAssociatedObject(root, kTJAPSurfaceKey, surface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [tj_apRoots() addObject:root];
    }
}

static void tj_apSweepNow(UIViewController *pageVC) {
    UIColor *surface = objc_getAssociatedObject(pageVC, kTJAPSurfaceKey);
    if (!surface || !pageVC.isViewLoaded) return;
    tj_apBasics(pageVC, surface);
    TJAPWeakBox *box = [TJAPWeakBox new];
    box.vc = pageVC;
    tj_apClearExisting(pageVC.view, pageVC.view, box, 0);
}

static void tj_apStartDense(UIViewController *pageVC) {
    [(NSTimer *)objc_getAssociatedObject(pageVC, kTJAPDenseKey) invalidate];
    __weak UIViewController *weakPage = pageVC;
    CFTimeInterval start = CACurrentMediaTime();
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        UIViewController *page = weakPage;
        if (!page || CACurrentMediaTime() - start > 4.0 || !tj_apEnabled()) { [t invalidate]; return; }
        NSUInteger before = tj_apClearCount;
        tj_apSweepNow(page);
        if (tj_apClearCount != before) {
            tj_apLog(@"%@: dense sweep cleared %lu", objc_getAssociatedObject(page, kTJAPNameKey),
                     (unsigned long)(tj_apClearCount - before));
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    objc_setAssociatedObject(pageVC, kTJAPDenseKey, timer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void tj_apPaintPage(UIViewController *pageVC) {
    UIColor *surface = objc_getAssociatedObject(pageVC, kTJAPSurfaceKey);
    if (!surface || !pageVC.isViewLoaded) return;
    UIView *root = pageVC.view;
    BOOL first = !objc_getAssociatedObject(root, kTJAPSurfaceKey);
    void (^basics)(void) = ^{ tj_apBasics(pageVC, surface); };

    CFTimeInterval now = CACurrentMediaTime();
    NSNumber *last = objc_getAssociatedObject(pageVC, kTJAPPaintStampKey);
    __weak UIViewController *weakPage = pageVC;
    if (last && now - last.doubleValue < 0.75) {
        basics();
        if (![objc_getAssociatedObject(pageVC, kTJAPPendingKey) boolValue]) {
            objc_setAssociatedObject(pageVC, kTJAPPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            double wait = 0.75 - (now - last.doubleValue) + 0.02;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIViewController *page = weakPage;
                if (!page) return;
                objc_setAssociatedObject(page, kTJAPPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                tj_apPaintPage(page);
            });
        }
        return;
    }
    objc_setAssociatedObject(pageVC, kTJAPPaintStampKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!last) {
        tj_apLog(@"%@: first sweep", objc_getAssociatedObject(pageVC, kTJAPNameKey));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *page = weakPage;
            if (page) tj_apProbeBand(page, @"4s after tint", 60);
        });
        tj_apStartDense(pageVC);
    }
    if (first) objc_setAssociatedObject(pageVC, kTJAPFirstTintKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TJAPWeakBox *box = [TJAPWeakBox new];
    box.vc = pageVC;
    void (^sweep)(void) = ^{
        basics();
        tj_apClearExisting(root, root, box, 0);
    };
    if (first) tj_withTintFade(root, sweep);
    else sweep();
}

#pragma mark - Photo fade

static void tj_apRemoveFade(UIView *contentView) {
    UIView *fade = objc_getAssociatedObject(contentView, kTJAPFadeKey);
    [fade removeFromSuperview];
    objc_setAssociatedObject(contentView, kTJAPFadeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSHashTable *hidden = objc_getAssociatedObject(contentView, kTJAPHiddenKey);
    for (UIView *v in hidden) v.alpha = 1.0;
    objc_setAssociatedObject(contentView, kTJAPHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void tj_apHide(UIView *contentView, UIView *v) {
    if (!v) return;
    NSHashTable *hidden = objc_getAssociatedObject(contentView, kTJAPHiddenKey);
    if (!hidden) {
        hidden = [NSHashTable weakObjectsHashTable];
        objc_setAssociatedObject(contentView, kTJAPHiddenKey, hidden, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [hidden addObject:v];
    v.alpha = 0.0;
}

static void tj_apLayoutFade(UIView *contentView, UIColor *surface) {
    TJAPFadeView *fade = objc_getAssociatedObject(contentView, kTJAPFadeKey);
    if (!fade) {
        fade = [[TJAPFadeView alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(contentView, kTJAPFadeKey, fade, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (prefBool(@"tintFadeAnimation", YES)) {
            fade.alpha = 0.0;
            [UIView animateWithDuration:0.45 delay:0 options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{ fade.alpha = 1.0; } completion:nil];
        }
    }
    UIView *header = tj_apChild(contentView, @"PageHeaderContentView");
    NSUInteger want = header ? [contentView.subviews indexOfObject:header] : contentView.subviews.count;
    NSUInteger have = [contentView.subviews indexOfObject:fade];
    if (fade.superview != contentView || have == NSNotFound || have + 1 != want) {
        if (header) [contentView insertSubview:fade belowSubview:header];
        else [contentView addSubview:fade];
    }
    [fade setSurface:surface dark:tj_apSurfaceIsDark(surface)];
    CGRect b = contentView.bounds;
    CGFloat h = MIN(MAX(b.size.height * 0.42, 120.0), 260.0);
    fade.frame = CGRectMake(0, CGRectGetMaxY(b) - h, b.size.width, h + 1.0);

    tj_apHide(contentView, tj_apChild(header, @"Gradient"));
    for (UIView *v in contentView.subviews) {
        if (v.bounds.size.height <= 1.0 && CGRectGetMaxY(v.frame) >= CGRectGetMaxY(b) - 1.0) tj_apHide(contentView, v);
    }
}

#pragma mark - Driver

static NSMutableSet<NSString *> *tj_apRequested(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static UIViewController *tj_apPageVC(UIView *contentView) {
    UIViewController *vc = tj_apNearestVC(contentView);
    while (vc.parentViewController && ![vc.parentViewController isKindOfClass:[UINavigationController class]]) {
        vc = vc.parentViewController;
    }
    return vc;
}

static void tj_apContentViewDidLayout(UIView *contentView) {
    UIViewController *pageVC = tj_apPageVC(contentView);
    if (!tj_apEnabled() || !contentView.window || !pageVC) { tj_apRemoveFade(contentView); return; }

    NSString *name = tj_apTitle(tj_apNearestVC(contentView));
    if (!name.length) return;
    NSString *painted = objc_getAssociatedObject(pageVC, kTJAPNameKey);
    UIColor *surface = objc_getAssociatedObject(pageVC, kTJAPSurfaceKey);
    if (surface && [painted isEqualToString:name]) {
        tj_apLayoutFade(contentView, surface);
        tj_apPaintPage(pageVC);
        return;
    }

    NSString *reqKey = [NSString stringWithFormat:@"%p|%@", pageVC, name];
    if ([tj_apRequested() containsObject:reqKey]) return;
    [tj_apRequested() addObject:reqKey];
    __weak UIViewController *weakPage = pageVC;
    __weak UIView *weakContent = contentView;
    void (^apply)(UIColor *, NSString *) = ^(UIColor *dominant, NSString *source) {
        UIViewController *page = weakPage;
        if (!page || !dominant) return;
        UIColor *pageSurface = tj_listSurfaceFromDominant(dominant);
        [tj_apSurfaceCache() setObject:pageSurface forKey:name];
        tj_apSaveSurface(name, pageSurface);
        tj_apLog(@"%@: colour from %@ %@ -> surface %@", name, source, dominant, pageSurface);
        objc_setAssociatedObject(page, kTJAPSurfaceKey, pageSurface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(page, kTJAPNameKey, name, OBJC_ASSOCIATION_COPY_NONATOMIC);
        tj_apPaintPage(page);
        [weakContent setNeedsLayout];
    };

    UIColor *known = [tj_apSurfaceCache() objectForKey:name] ?: tj_apSavedSurface(name);
    if (known) {
        objc_setAssociatedObject(pageVC, kTJAPSurfaceKey, known, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(pageVC, kTJAPNameKey, name, OBJC_ASSOCIATION_COPY_NONATOMIC);
        tj_apPaintPage(pageVC);
        [contentView setNeedsLayout];
        return;
    }

    tj_amArtistInfo(name, ^(NSDictionary *info) {
        if (!info) {
            dispatch_async(dispatch_get_main_queue(), ^{ [tj_apRequested() removeObject:reqKey]; });
            return;
        }
        NSURL *heroURL = [info[@"hero"] length] ? [NSURL URLWithString:info[@"hero"]] : nil;
        void (^fallback)(void) = ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                UIColor *dominant = weakContent ? tj_apSampleHeroBottom(weakContent) : nil;
                if (dominant) apply(dominant, @"photo on screen");
                else apply(tj_apColorFromHex(info[@"bg"]), @"catalog value");
            });
        };
        if (!heroURL) { fallback(); return; }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:heroURL];
        req.timeoutInterval = 10.0;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            UIImage *image = (data && !err) ? [UIImage imageWithData:data] : nil;
            if (!image.CGImage) { fallback(); return; }
            dispatch_async(dispatch_get_main_queue(), ^{
                UIColor *dominant = tj_apDominantOfBottom(image);
                if (dominant) apply(dominant, @"hero picture");
                else fallback();
            });
        }] resume];
    });
}

static void tj_apStartSampler(UIViewController *pageVC, UIView *contentView) {
    if (!tj_debugLoggingEnabled()) return;
    __weak UIViewController *weakPage = pageVC;
    __weak UIView *weakContent = contentView;
    CFTimeInterval start = CACurrentMediaTime();
    __block BOOL dumped = NO;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *t) {
        UIViewController *page = weakPage;
        UIView *content = weakContent;
        UIWindow *w = content.window;
        if (!page || !w || CACurrentMediaTime() - start > 3.0) { [t invalidate]; return; }
        UIView *root = page.view;
        UIColor *surface = objc_getAssociatedObject(root, kTJAPSurfaceKey);
        TJAPRGB s = tj_apColorRGB(surface);
        NSNumber *firstTint = objc_getAssociatedObject(page, kTJAPFirstTintKey);
        BOOL settled = surface && firstTint && CACurrentMediaTime() - firstTint.doubleValue > 0.5;
        CGFloat heroBottom = CGRectGetMaxY([content convertRect:content.bounds toView:w]);
        CGFloat x = w.bounds.size.width - 10.0;
        NSMutableString *line = [NSMutableString stringWithString:@"px"];
        CGFloat badDy = -1;
        for (NSNumber *dy in @[@40, @100]) {
            CGFloat y = heroBottom + dy.doubleValue;
            if (y >= w.bounds.size.height - 1) continue;
            TJAPRGB px = tj_apPixelRGB(w, CGPointMake(x, y));
            [line appendFormat:@" %.0f=(%d,%d,%d)", y, px.r, px.g, px.b];
            if (surface && badDy < 0 && abs(px.r - s.r) + abs(px.g - s.g) + abs(px.b - s.b) > 40) badDy = dy.doubleValue;
        }
        [line appendFormat:@" surface=(%d,%d,%d) tinted=%d%@", s.r, s.g, s.b, surface != nil,
                           badDy >= 0 ? (settled ? @" MISMATCH" : @" (fading in)") : @""];
        tj_apLog(@"%@", line);
        if (badDy >= 0 && settled && !dumped) {
            dumped = YES;
            tj_apProbeBand(page, @"first mismatch", badDy);
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

static void tj_apPageAppeared(UIView *contentView) {
    UIViewController *pageVC = tj_apPageVC(contentView);
    if (!pageVC) return;
    tj_apT0 = CACurrentMediaTime();
    NSString *name = tj_apTitle(tj_apNearestVC(contentView));
    UIColor *surface = objc_getAssociatedObject(pageVC, kTJAPSurfaceKey);
    tj_apLog(@"\n%@: page appeared (%@)", name ?: @"?", surface ? @"already tinted" : @"no colour yet");
    if (surface) tj_apStartDense(pageVC);
    tj_apStartSampler(pageVC, contentView);
}

%hook _TtC16MusicApplication30PromotionalParallaxContentView

- (void)layoutSubviews {
    %orig;
    tj_apContentViewDidLayout((UIView *)self);
}

- (void)didMoveToWindow {
    %orig;
    UIView *view = (UIView *)self;
    if (view.window && tj_apEnabled()) tj_apPageAppeared(view);
}

%end

static void tj_apClearCell(UIView *v) {
    if (!tj_apRoots().anyObject || !tj_apEnabled()) return;
    UIView *root = tj_apRootFor(v);
    if (!root || root == v) return;
    if (tj_apIsPlainBackground(v.backgroundColor) || tj_apIsBand(v, v.backgroundColor, root)) v.backgroundColor = UIColor.clearColor;
    tj_apClearExisting(v, root, nil, 1);
}

%hook UICollectionReusableView
- (void)layoutSubviews {
    %orig;
    tj_apClearCell((UIView *)self);
}
%end

%hook _UISystemBackgroundView
- (void)layoutSubviews {
    %orig;
    tj_apClearCell((UIView *)self);
}
%end

%hook UIScrollView

- (void)layoutSubviews {
    %orig;
    TJAPWeakBox *box = objc_getAssociatedObject(self, kTJAPScrollPageKey);
    UIViewController *page = box.vc;
    if (page && tj_apEnabled()) tj_apPaintPage(page);
}

%end

%hook UIView

- (void)setBackgroundColor:(UIColor *)color {
    if (tj_apShouldClear(self, color)) {
        if (!tj_apIsPlainBackground(color)) {
            tj_apLog(@"setter band cleared: %@ %@ %@", NSStringFromClass(self.class), NSStringFromCGRect(self.frame),
                     tj_apDescColor(color, self.traitCollection));
        }
        color = UIColor.clearColor;
    } else if (color && tj_apRoots().anyObject && self.bounds.size.height >= 60) {
        static int logged = 0;
        CGFloat r, g, b, a;
        if (logged < 150 && [[color resolvedColorWithTraitCollection:self.traitCollection] getRed:&r green:&g blue:&b alpha:&a] && a > 0.5) {
            UIView *root = tj_apRootFor(self);
            if (root && root != self) {
                logged++;
                tj_apLog(@"kept colour: %@ %@ %@ (%@)", NSStringFromClass(self.class), NSStringFromCGRect(self.frame),
                         tj_apDescColor(color, self.traitCollection), tj_apWhy(self));
            }
        }
    }
    tj_apInViewSetter++;
    %orig(color);
    tj_apInViewSetter--;
}

- (void)didMoveToWindow {
    %orig;
    if (self.window && tj_apShouldClear(self, self.backgroundColor)) self.backgroundColor = UIColor.clearColor;
}

%end

%hook CALayer

- (void)setBackgroundColor:(CGColorRef)color {
    if (color && !tj_apInViewSetter && CGColorGetAlpha(color) > 0.5 && tj_apRoots().anyObject && [NSThread isMainThread]) {
        CALayer *layer = (CALayer *)self;
        id delegate = layer.delegate;
        UIColor *c = [UIColor colorWithCGColor:color];
        BOOL clear = NO;
        UIView *host = nil;
        if ([delegate isKindOfClass:[UIView class]]) {
            host = delegate;
            clear = tj_apShouldClear(host, c);
        } else if ([layer.superlayer.delegate isKindOfClass:[UIView class]] && tj_apEnabled()) {
            host = (UIView *)layer.superlayer.delegate;
            clear = tj_apIsBandColor(layer.bounds.size, c, nil, tj_apRootFor(host));
        }
        if (clear) {
            static int logged = 0;
            if (logged++ < 120) {
                tj_apLog(@"layer colour cleared: %@ (%@) %@ %@", NSStringFromClass(layer.class),
                         host ? NSStringFromClass(host.class) : @"-", NSStringFromCGRect(layer.frame), tj_apDescColor(c, nil));
            }
            color = NULL;
        }
    }
    %orig(color);
}

%end
