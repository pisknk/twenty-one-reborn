#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "TJInternal.h"

static CFTimeInterval sTJABT0 = 0;
static NSUInteger sTJABSession = 0;

void tj_abLog(NSString *fmt, ...) {
    if (!tj_debugLoggingEnabled()) return;
    static NSUInteger lines = 0;
    if (lines++ >= 5000) return;
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    if (sTJABT0 > 0) msg = [NSString stringWithFormat:@"t=+%.2f %@", CACurrentMediaTime() - sTJABT0, msg];
    NSData *data = [[msg stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    NSString *dir = @"/var/mobile/Media/TwentyOne";
    NSString *path = [dir stringByAppendingPathComponent:@"albumtint_log.txt"];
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

NSString *tj_abColor(UIColor *c, UITraitCollection *traits) {
    if (!c) return @"nil";
    UIColor *r = traits ? [c resolvedColorWithTraitCollection:traits] : c;
    CGFloat R = 0, G = 0, B = 0, A = 0;
    if ([r getRed:&R green:&G blue:&B alpha:&A])
        return [NSString stringWithFormat:@"(%d,%d,%d,%.2f)", (int)lround(R * 255), (int)lround(G * 255), (int)lround(B * 255), A];
    return @"?";
}

static NSString *tj_abStyle(UIUserInterfaceStyle s) {
    return s == UIUserInterfaceStyleDark ? @"dark" : s == UIUserInterfaceStyleLight ? @"light" : @"unspecified";
}

NSString *tj_abDescribeVC(UIViewController *vc) {
    if (!vc) return @"(no vc)";
    UIView *v = vc.isViewLoaded ? vc.view : nil;
    return [NSString stringWithFormat:@"%@ override=%@ traits=%@ viewBg=%@ inWindow=%d", NSStringFromClass(vc.class),
            tj_abStyle(vc.overrideUserInterfaceStyle), tj_abStyle(vc.traitCollection.userInterfaceStyle),
            v ? tj_abColor(v.backgroundColor, v.traitCollection) : @"(not loaded)", v.window != nil];
}

typedef struct { int r, g, b; } TJABRGB;

static TJABRGB tj_abPixel(UIWindow *w, CGPoint p) {
    TJABRGB out = {-1, -1, -1};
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

static void tj_abWalk(UIView *v, UIWindow *w, CGPoint pw, int depth, int *count) {
    if (depth > 45 || *count > 220) return;
    CALayer *pres = v.layer.presentationLayer ?: v.layer;
    CGRect onScreen = [w.layer convertRect:pres.bounds fromLayer:pres];
    if (CGRectContainsPoint(onScreen, pw) || depth < 2) {
        (*count)++;
        NSString *pad = [@"" stringByPaddingToLength:MIN(depth, 40) withString:@" " startingAtIndex:0];
        UIResponder *next = v.nextResponder;
        NSString *vcName = [next isKindOfClass:[UIViewController class]]
            ? [NSString stringWithFormat:@" [vc %@ override=%@]", NSStringFromClass(next.class), tj_abStyle(((UIViewController *)next).overrideUserInterfaceStyle)] : @"";
        tj_abLog(@"%@%@ %@ alpha=%.2f(pres %.2f) hidden=%d bg=%@ layerBg=%@ style=%@%@", pad, NSStringFromClass(v.class),
                 NSStringFromCGRect(onScreen), v.alpha, pres.opacity, v.hidden, tj_abColor(v.backgroundColor, v.traitCollection),
                 pres.backgroundColor ? tj_abColor([UIColor colorWithCGColor:pres.backgroundColor], nil) : @"nil",
                 tj_abStyle(v.traitCollection.userInterfaceStyle), vcName);
    }
    for (UIView *s in v.subviews) tj_abWalk(s, w, pw, depth + 1, count);
}

static void tj_abDump(UIWindow *w, CGPoint p, NSString *why) {
    tj_abLog(@"##### %@ - stack at %@ (back to front):", why, NSStringFromCGPoint(p));
    int count = 0;
    tj_abWalk(w, w, p, 0, &count);
}

static BOOL tj_abIsDark(TJABRGB c) {
    return c.r >= 0 && (0.299 * c.r + 0.587 * c.g + 0.114 * c.b) < 45.0;
}

static void tj_abStartSampler(UIViewController *vc, NSUInteger session) {
    __weak UIViewController *weakVC = vc;
    CFTimeInterval start = CACurrentMediaTime();
    __block BOOL dumped = NO;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.08 repeats:YES block:^(NSTimer *t) {
        UIViewController *page = weakVC;
        if (!page || session != sTJABSession || CACurrentMediaTime() - start > 2.5) { [t invalidate]; return; }
        UIWindow *w = page.isViewLoaded ? page.view.window : nil;
        if (!w) w = UIApplication.sharedApplication.keyWindow;
        if (!w) return;
        CGSize size = w.bounds.size;
        CGPoint a = CGPointMake(size.width - 24.0, size.height * 0.45);
        CGPoint b = CGPointMake(size.width * 0.5, size.height * 0.62);
        TJABRGB pa = tj_abPixel(w, a), pb = tj_abPixel(w, b);
        UIColor *surface = _albumDetailListSurfaceColor;
        BOOL surfaceIsLight = surface && tj_colorLuminance(surface) >= 0.35;
        BOOL appLight = w.traitCollection.userInterfaceStyle != UIUserInterfaceStyleDark;
        BOOL expectLight = surface ? surfaceIsLight : appLight;
        BOOL bad = expectLight && (tj_abIsDark(pa) || tj_abIsDark(pb));
        CALayer *pres = page.isViewLoaded ? (page.view.layer.presentationLayer ?: page.view.layer) : nil;
        CGRect pageOnScreen = pres ? [w.layer convertRect:pres.bounds fromLayer:pres] : CGRectZero;
        tj_abLog(@"px right=(%d,%d,%d) mid=(%d,%d,%d) surface=%@ pageOnScreen=%@ pageBg=%@ override=%@ transition=%d%@",
                 pa.r, pa.g, pa.b, pb.r, pb.g, pb.b, tj_abColor(surface, nil), NSStringFromCGRect(pageOnScreen),
                 page.isViewLoaded ? tj_abColor(page.view.backgroundColor, page.view.traitCollection) : @"-",
                 tj_abStyle(page.overrideUserInterfaceStyle), page.navigationController.transitionCoordinator != nil,
                 bad ? @" DARK" : @"");
        if (bad && !dumped) {
            dumped = YES;
            tj_abDump(w, tj_abIsDark(pa) ? a : b, @"first dark sample");
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

void tj_abPageOpening(UIViewController *vc, UINavigationController *nav, NSString *how) {
    if (!tj_debugLoggingEnabled()) return;
    static __weak UIViewController *lastVC;
    if (vc == lastVC && CACurrentMediaTime() - sTJABT0 < 3.0) {
        tj_abLog(@"%@ (same page)", how);
        return;
    }
    lastVC = vc;
    sTJABT0 = CACurrentMediaTime();
    sTJABSession++;
    UIWindow *w = nav.view.window ?: UIApplication.sharedApplication.keyWindow;
    tj_abLog(@"\n=========== album page opening via %@: %@", how, tj_abDescribeVC(vc));
    tj_abLog(@"app style=%@ window bg=%@ nav view bg=%@ nav override=%@", tj_abStyle(w.traitCollection.userInterfaceStyle),
             tj_abColor(w.backgroundColor, w.traitCollection), tj_abColor(nav.view.backgroundColor, nav.view.traitCollection),
             tj_abStyle(nav.overrideUserInterfaceStyle));
    tj_abStartSampler(vc, sTJABSession);
}
