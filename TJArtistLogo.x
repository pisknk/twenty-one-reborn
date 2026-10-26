#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "TJCatalogAPI.h"
#import "TJPrefsStore.h"

static const void *kTJALImageViewKey = &kTJALImageViewKey;
static const void *kTJALHidKey = &kTJALHidKey;
static const void *kTJALInkKey = &kTJALInkKey;

static NSCache<NSString *, UIImage *> *tj_alImages(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 40; });
    return cache;
}

static NSMutableSet<NSString *> *tj_alRequested(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static BOOL tj_alEnabled(void) {
    return prefBool(@"enabled", YES) && prefBool(@"artistLogos", YES);
}

static NSString *tj_alPageTitle(UIView *header) {
    UIResponder *r = header.nextResponder;
    while (r && ![r isKindOfClass:[UIViewController class]]) r = r.nextResponder;
    for (UIViewController *vc = (UIViewController *)r; vc; vc = vc.parentViewController) {
        NSString *t = vc.navigationItem.title.length ? vc.navigationItem.title : vc.title;
        if (t.length) return t;
    }
    return nil;
}

static UIView *tj_alChild(UIView *parent, NSString *classPart) {
    for (UIView *v in parent.subviews) {
        if ([NSStringFromClass(v.class) containsString:classPart]) return v;
    }
    return nil;
}

static void tj_alSetNameHidden(UIView *textStack, BOOL hidden) {
    for (UIView *v in textStack.subviews) {
        if ([NSStringFromClass(v.class) containsString:@"TextDrawing"]) v.alpha = hidden ? 0.0 : 1.0;
    }
}

static void tj_alRestore(UIView *header) {
    UIImageView *iv = objc_getAssociatedObject(header, kTJALImageViewKey);
    if (iv) {
        [iv removeFromSuperview];
        objc_setAssociatedObject(header, kTJALImageViewKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if ([objc_getAssociatedObject(header, kTJALHidKey) boolValue]) {
        tj_alSetNameHidden(tj_alChild(header, @"TextStackView"), NO);
        UIView *play = tj_alChild(header, @"PlayButton");
        play.alpha = 1.0;
        play.userInteractionEnabled = YES;
        objc_setAssociatedObject(header, kTJALHidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static CGFloat tj_alInkCoverage(UIImage *image) {
    CGImageRef cg = image.CGImage;
    if (!cg) return 0.3;
    size_t w = 64, h = MAX((size_t)1, (size_t)lround(64.0 * image.size.height / image.size.width));
    if (h > 256) h = 256;
    uint8_t *buf = calloc(w * h, 1);
    if (!buf) return 0.3;
    CGContextRef ctx = CGBitmapContextCreate(buf, w, h, 8, w, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
    double sum = 0;
    if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
        for (size_t i = 0; i < w * h; i++) sum += buf[i];
        CGContextRelease(ctx);
    }
    free(buf);
    CGFloat cov = ctx ? (CGFloat)(sum / 255.0 / (double)(w * h)) : 0.3;
    return MIN(MAX(cov, 0.05), 1.0);
}

static void tj_alFetch(NSString *name, UIView *header) {
    NSMutableSet *requested = tj_alRequested();
    if ([requested containsObject:name]) return;
    [requested addObject:name];
    __weak UIView *weakHeader = header;
    tj_amArtistLogo(name, ^(NSURL *logoURL) {
        if (!logoURL) return;
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:logoURL];
        req.timeoutInterval = 15.0;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            UIImage *image = (data && !err) ? [UIImage imageWithData:data scale:3.0] : nil;
            if (image) objc_setAssociatedObject(image, kTJALInkKey, @(tj_alInkCoverage(image)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!image || image.size.width < 1 || image.size.height < 1) {
                    [tj_alRequested() removeObject:name];
                    return;
                }
                [tj_alImages() setObject:image forKey:name];
                [weakHeader setNeedsLayout];
            });
        }] resume];
    });
}

static void tj_alApply(UIView *header) {
    if (!tj_alEnabled() || !header.window ||
        ![NSStringFromClass(header.superview.class) containsString:@"PromotionalParallaxContentView"]) {
        tj_alRestore(header);
        return;
    }
    NSString *name = tj_alPageTitle(header);
    UIView *textStack = tj_alChild(header, @"TextStackView");
    UIView *drawing = tj_alChild(textStack, @"TextDrawing");
    if (!name.length || !textStack || !drawing) { tj_alRestore(header); return; }

    UIImage *logo = [tj_alImages() objectForKey:name];
    if (!logo) {
        tj_alRestore(header);
        tj_alFetch(name, header);
        return;
    }

    UIImageView *iv = objc_getAssociatedObject(header, kTJALImageViewKey);
    if (!iv) {
        iv = [[UIImageView alloc] initWithFrame:CGRectZero];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        iv.isAccessibilityElement = YES;
        iv.accessibilityTraits = UIAccessibilityTraitHeader;
        objc_setAssociatedObject(header, kTJALImageViewKey, iv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (iv.superview != header) [header addSubview:iv];
    else [header bringSubviewToFront:iv];
    iv.image = logo;
    iv.accessibilityLabel = name;

    CGRect nameFrame = [drawing convertRect:drawing.bounds toView:header];
    CGFloat headerW = CGRectGetWidth(header.bounds);
    CGFloat aspect = logo.size.width / logo.size.height;
    CGFloat ink = [objc_getAssociatedObject(logo, kTJALInkKey) doubleValue];
    if (ink <= 0) ink = 0.3;
    CGFloat scale = headerW / 414.0;
    CGFloat area = 7200.0 * scale * scale * pow(ink, -0.6);
    CGFloat h = sqrt(area / aspect);
    CGFloat maxW = headerW - 48.0, maxH = 110.0 * scale;
    h = MIN(h, maxH);
    if (h * aspect > maxW) h = maxW / aspect;
    CGFloat w = h * aspect;
    CGFloat bottom = CGRectGetMaxY(nameFrame) - 4.0;
    iv.frame = CGRectIntegral(CGRectMake((headerW - w) / 2.0, bottom - h, w, h));

    UIView *play = tj_alChild(header, @"PlayButton");
    play.alpha = 0.0;
    play.userInteractionEnabled = NO;

    tj_alSetNameHidden(textStack, YES);
    objc_setAssociatedObject(header, kTJALHidKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Loading pages

static const void *kTJALLoadingMaskKey = &kTJALLoadingMaskKey;
static const void *kTJALLoadingCheckKey = &kTJALLoadingCheckKey;

static BOOL tj_alHasVisibleLoadingView(UIView *v, Class loadingClass, int depth) {
    if (depth > 14 || v.hidden || v.alpha < 0.01) return NO;
    if ([v isKindOfClass:loadingClass]) return YES;
    for (UIView *s in v.subviews) {
        if (tj_alHasVisibleLoadingView(s, loadingClass, depth + 1)) return YES;
    }
    return NO;
}

static BOOL tj_alIsLoadingHeader(UIView *header) {
    if (!header.window) return NO;
    if ([NSStringFromClass(header.superview.class) containsString:@"PromotionalParallaxContentView"]) return NO;
    static Class loadingVCClass, loadingViewClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        loadingVCClass = NSClassFromString(@"_TtC16MusicApplication23JSLoadingViewController");
        loadingViewClass = NSClassFromString(@"_TtC16MusicApplication11LoadingView");
    });
    UIResponder *r = header.nextResponder;
    while (r && ![r isKindOfClass:[UIViewController class]]) r = r.nextResponder;
    UIViewController *page = (UIViewController *)r;
    for (UIViewController *vc = page; vc; vc = vc.parentViewController) {
        if (loadingVCClass && [vc isKindOfClass:loadingVCClass]) return YES;
        if (vc.parentViewController && [vc.parentViewController isKindOfClass:[UINavigationController class]]) { page = vc; break; }
        page = vc;
    }
    return loadingViewClass && page.isViewLoaded && tj_alHasVisibleLoadingView(page.view, loadingViewClass, 0);
}

static void tj_alUpdateLoadingMask(UIView *header) {
    BOOL hide = prefBool(@"enabled", YES) && tj_alIsLoadingHeader(header);
    CALayer *mask = objc_getAssociatedObject(header, kTJALLoadingMaskKey);
    if (hide) {
        if (!mask) {
            mask = [CALayer layer];
            objc_setAssociatedObject(header, kTJALLoadingMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (header.layer.mask != mask) header.layer.mask = mask;
        if (![objc_getAssociatedObject(header, kTJALLoadingCheckKey) boolValue]) {
            objc_setAssociatedObject(header, kTJALLoadingCheckKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak UIView *weakHeader = header;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIView *h = weakHeader;
                if (!h) return;
                objc_setAssociatedObject(h, kTJALLoadingCheckKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (h.window) tj_alUpdateLoadingMask(h);
            });
        }
    } else if (mask) {
        if (header.layer.mask == mask) header.layer.mask = nil;
        objc_setAssociatedObject(header, kTJALLoadingMaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

%hook _TtC16MusicApplication21PageHeaderContentView

- (void)layoutSubviews {
    %orig;
    tj_alApply((UIView *)self);
    @try { tj_alUpdateLoadingMask((UIView *)self); } @catch (__unused NSException *e) {}
}

- (void)didMoveToWindow {
    %orig;
    UIView *view = (UIView *)self;
    if (view.window) {
        [view setNeedsLayout];
        @try { tj_alUpdateLoadingMask(view); } @catch (__unused NSException *e) {}
    }
}

%end

%hook _TtC16MusicApplication13TextStackView

- (void)layoutSubviews {
    %orig;
    UIView *stack = (UIView *)self;
    if ([objc_getAssociatedObject(stack.superview, kTJALHidKey) boolValue]) tj_alSetNameHidden(stack, YES);
}

%end
