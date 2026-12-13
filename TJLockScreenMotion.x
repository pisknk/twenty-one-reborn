#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <notify.h>
#import <CommonCrypto/CommonDigest.h>
#import "TJPrefsStore.h"
#import "TJModelUtils.h"
#import "TJMotionArtworkResolver.h"
#import "TJCatalogMatch.h"

@interface MRUArtworkView : UIControl
@end

@interface TJLMBackgroundView : UIView
@end
@interface TJLMBackgroundVC : UIViewController
@end

static void *kTJLMMotionViewKey = &kTJLMMotionViewKey;
static NSString *const kTJLMBackgroundViewClassName = @"MediaRemoteUI.CoverSheetBackgroundView";

static BOOL sTJLMMusicPlaying = YES;
static BOOL sTJLMScreenBlanked = NO;
static NSHashTable *sTJLMMotionViews = nil;

static BOOL tj_lmEnabled(void) {
    return tj_supportsLockScreenCover() && prefBool(@"enabled", YES) && prefBool(@"lockScreenMotionArtwork", YES);
}

static id tj_lmKVC(id obj, NSString *key) {
    if (!obj) return nil;
    @try { return [obj valueForKeyPath:key]; } @catch (__unused id e) { return nil; }
}

static NSString *tj_lmString(id v) {
    if ([v isKindOfClass:[NSString class]] && [v length] > 0) return v;
    if ([v isKindOfClass:[NSNumber class]] && [v longLongValue] > 0) return [v stringValue];
    return nil;
}

#pragma mark - Telling SpringBoard (clock layout)

static NSString *const kTJLMFullscreenNotification = @"com.pisknk.twentyone.lockmotion.fullscreen";

static void tj_lmPublishFullscreen(BOOL on) {
    static int token = -1;
    static int last = -1;
    if (token == -1 && notify_register_check(kTJLMFullscreenNotification.UTF8String, &token) != NOTIFY_STATUS_OK) {
        token = -1;
        return;
    }
    if (last == (int)on) return;
    last = on;
    notify_set_state(token, on ? 1 : 0);
    notify_post(kTJLMFullscreenNotification.UTF8String);
}

static void tj_lmRecomputeFullscreen(void);

#pragma mark - Local video cache

static NSString *tj_lmCacheDir(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    return [base stringByAppendingPathComponent:@"TwentyOneMotion"];
}

static NSString *tj_lmCachePathForURL(NSURL *url) {
    NSData *d = [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(d.bytes, (CC_LONG)d.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return [tj_lmCacheDir() stringByAppendingPathComponent:[hex stringByAppendingPathExtension:@"mp4"]];
}

static void tj_lmTrimCache(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:[NSURL fileURLWithPath:tj_lmCacheDir()]
                                includingPropertiesForKeys:@[NSURLContentModificationDateKey] options:0 error:nil];
    if (files.count <= 12) return;
    files = [files sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *da = nil, *db = nil;
        [a getResourceValue:&da forKey:NSURLContentModificationDateKey error:nil];
        [b getResourceValue:&db forKey:NSURLContentModificationDateKey error:nil];
        return [db compare:da];
    }];
    for (NSUInteger i = 12; i < files.count; i++) [fm removeItemAtURL:files[i] error:nil];
}

static NSData *tj_lmFetchSync(NSURL *url, NSError **outErr) {
    __block NSData *result = nil;
    __block NSError *err = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 15.0;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger st = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (!e && st == 200) result = d;
        else err = e ?: [NSError errorWithDomain:@"TJLockMotion" code:st userInfo:nil];
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)));
    if (outErr) *outErr = err;
    return result;
}

static NSString *tj_lmAttr(NSString *line, NSString *name) {
    NSRange r = [line rangeOfString:[name stringByAppendingString:@"=\""]];
    if (r.location == NSNotFound) return nil;
    NSUInteger start = NSMaxRange(r);
    NSRange end = [line rangeOfString:@"\"" options:0 range:NSMakeRange(start, line.length - start)];
    return end.location == NSNotFound ? nil : [line substringWithRange:NSMakeRange(start, end.location - start)];
}

static NSURL *tj_lmDownloadVariantSync(NSURL *playlistURL) {
    NSError *err = nil;
    NSData *pd = tj_lmFetchSync(playlistURL, &err);
    NSString *playlist = pd ? [[NSString alloc] initWithData:pd encoding:NSUTF8StringEncoding] : nil;
    if (!playlist) return nil;
    if ([playlist containsString:@"#EXT-X-STREAM-INF"]) return nil;
    if ([playlist containsString:@"#EXT-X-KEY"] && ![playlist containsString:@"METHOD=NONE"]) return nil;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    BOOL byteRanges = [playlist containsString:@"#EXT-X-BYTERANGE"] || [playlist containsString:@"BYTERANGE="];
    for (NSString *raw in [playlist componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (line.length == 0) continue;
        if ([line hasPrefix:@"#EXT-X-MAP"]) {
            NSString *uri = tj_lmAttr(line, @"URI");
            if (uri) [parts addObject:uri];
        } else if (![line hasPrefix:@"#"]) {
            [parts addObject:line];
        }
    }
    if (parts.count == 0) return nil;
    for (NSString *part in parts) {
        if ([part.lowercaseString hasSuffix:@".ts"]) return nil;
    }
    if (byteRanges) {
        NSSet *unique = [NSSet setWithArray:parts];
        if (unique.count != 1) return nil;
        parts = [NSMutableArray arrayWithObject:parts.firstObject];
    }

    NSString *finalPath = tj_lmCachePathForURL(playlistURL);
    NSString *tmpPath = [finalPath stringByAppendingString:@".part"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:tj_lmCacheDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:tmpPath error:nil];
    if (![fm createFileAtPath:tmpPath contents:nil attributes:nil]) return nil;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:tmpPath];
    unsigned long long total = 0;
    for (NSString *part in parts) {
        NSURL *u = [NSURL URLWithString:part relativeToURL:playlistURL].absoluteURL;
        NSData *d = u ? tj_lmFetchSync(u, &err) : nil;
        if (!d) { [fh closeFile]; [fm removeItemAtPath:tmpPath error:nil]; return nil; }
        [fh writeData:d];
        total += d.length;
        if (total > 80ull * 1024 * 1024) { [fh closeFile]; [fm removeItemAtPath:tmpPath error:nil]; return nil; }
    }
    [fh closeFile];
    [fm removeItemAtPath:finalPath error:nil];
    if (![fm moveItemAtPath:tmpPath toPath:finalPath error:&err]) return nil;
    tj_lmTrimCache();
    return [NSURL fileURLWithPath:finalPath];
}

static dispatch_queue_t tj_lmCacheQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("com.pisknk.twentyone.lockmotion.cache", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static void tj_lmLocalVideo(NSURL *remoteURL, void (^completion)(NSURL *localURL)) {
    NSString *path = tj_lmCachePathForURL(remoteURL);
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]} ofItemAtPath:path error:nil];
        completion([NSURL fileURLWithPath:path]);
        return;
    }
    dispatch_async(tj_lmCacheQueue(), ^{
        NSURL *local = [[NSFileManager defaultManager] fileExistsAtPath:path] ? [NSURL fileURLWithPath:path] : nil;
        if (!local) {
            @try { local = tj_lmDownloadVariantSync(remoteURL); } @catch (__unused id e) { local = nil; }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(local); });
    });
}

#pragma mark - Motion view

static void tj_lmConfigureAudioSessionOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryAmbient
                                         withOptions:AVAudioSessionCategoryOptionMixWithOthers
                                               error:nil];
    });
}

@interface TJLockMotionView : UIView
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) NSURL *videoURL;
@property (nonatomic, copy) NSString *trackKey;
@property (nonatomic, assign) BOOL appeared;
@property (nonatomic, assign) BOOL observing;
@property (nonatomic, assign) CFTimeInterval lastInfoQuery;
@property (nonatomic, assign) CFTimeInterval retryAfter;
@property (nonatomic, weak) UIView *coverView;
@property (nonatomic, assign) BOOL showingVideo;
@property (nonatomic, assign) BOOL coverHidden;
@property (nonatomic, strong) CAGradientLayer *fadeMask;
@property (nonatomic, assign) BOOL artworkVisible;
@property (nonatomic, assign) BOOL handledReady;
@property (nonatomic, strong) AVPlayerLayer *reflectionLayer;
@property (nonatomic, strong) UIVisualEffectView *reflectionBlur;
@property (nonatomic, strong) CAGradientLayer *reflectionBlurMask;
@property (nonatomic, assign) CGSize videoSize;
- (void)layoutVideoLayers;
- (void)applyCoverVisibilityAnimated:(BOOL)animated;
- (void)loadVideoURL:(NSURL *)url;
- (void)startPlayerWithURL:(NSURL *)playURL remote:(NSURL *)url;
- (void)teardown;
- (void)updatePlayback;
@end

@implementation TJLockMotionView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = YES;
        self.appeared = YES;
        self.artworkVisible = YES;
        self.alpha = 0.0f;
        CAGradientLayer *mask = [CAGradientLayer layer];
        mask.colors = @[(id)[UIColor whiteColor].CGColor, (id)[UIColor whiteColor].CGColor,
                        (id)[[UIColor whiteColor] colorWithAlphaComponent:0.5f].CGColor, (id)[UIColor clearColor].CGColor];
        mask.locations = @[@0.0f, @0.72f, @0.90f, @1.0f];
        mask.startPoint = CGPointMake(0.5f, 0.0f);
        mask.endPoint = CGPointMake(0.5f, 1.0f);
        mask.frame = self.bounds;
        self.layer.mask = mask;
        self.fadeMask = mask;

        // Square covers are drawn lower with a blurred mirror above them (like the stock
        // iOS 26 still-artwork reflection), so the clock doesn't sit on top of the art.
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
        blur.userInteractionEnabled = NO;
        blur.hidden = YES;
        CAGradientLayer *blurMask = [CAGradientLayer layer];
        blurMask.colors = @[(id)[UIColor whiteColor].CGColor, (id)[UIColor whiteColor].CGColor,
                            (id)[[UIColor whiteColor] colorWithAlphaComponent:0.0f].CGColor];
        blurMask.locations = @[@0.0f, @0.75f, @1.0f];
        blurMask.startPoint = CGPointMake(0.5f, 0.0f);
        blurMask.endPoint = CGPointMake(0.5f, 1.0f);
        blur.layer.mask = blurMask;
        [self addSubview:blur];
        self.reflectionBlur = blur;
        self.reflectionBlurMask = blurMask;
    }
    return self;
}

- (void)loadVideoURL:(NSURL *)url {
    if (!url) { [self teardown]; return; }
    if ([self.videoURL isEqual:url]) { [self updatePlayback]; return; }
    [self teardown];
    self.videoURL = url;
    tj_lmConfigureAudioSessionOnce();

    __weak TJLockMotionView *weakSelf = self;
    tj_lmLocalVideo(url, ^(NSURL *localURL) {
        TJLockMotionView *s = weakSelf;
        if (!s || ![s.videoURL isEqual:url] || s.player) return;
        [s startPlayerWithURL:localURL ?: url remote:url];
    });
}

- (void)startPlayerWithURL:(NSURL *)playURL remote:(NSURL *)url {
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:playURL];
    if ([item respondsToSelector:@selector(setPreferredMaximumResolution:)])
        item.preferredMaximumResolution = CGSizeMake(1080.0f, 1080.0f);
    AVQueuePlayer *player = [AVQueuePlayer queuePlayerWithItems:@[]];
    AVPlayerLooper *looper = nil;
    @try { looper = [AVPlayerLooper playerLooperWithPlayer:player templateItem:item]; } @catch (__unused id e) {}
    if (!looper) [player insertItem:item afterItem:nil];
    player.muted = YES;
    player.volume = 0.0f;
    player.preventsDisplaySleepDuringVideoPlayback = NO;
    player.automaticallyWaitsToMinimizeStalling = NO;

    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
    layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    layer.frame = self.bounds;
    layer.opacity = 0.0f;

    AVPlayerLayer *reflection = [AVPlayerLayer playerLayerWithPlayer:player];
    reflection.videoGravity = AVLayerVideoGravityResizeAspectFill;
    reflection.opacity = 0.0f;
    reflection.hidden = YES;

    [self.layer insertSublayer:reflection below:self.reflectionBlur.layer];
    [self.layer insertSublayer:layer below:self.reflectionBlur.layer];

    self.player = player;
    self.looper = looper;
    self.playerLayer = layer;
    self.reflectionLayer = reflection;
    self.videoSize = CGSizeZero;
    [self layoutVideoLayers];

    @try {
        [layer addObserver:self forKeyPath:@"readyForDisplay" options:NSKeyValueObservingOptionNew context:NULL];
        self.observing = YES;
    } @catch (__unused id e) {}

    self.handledReady = NO;
    [self updatePlayback];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (object == self.playerLayer && [keyPath isEqualToString:@"readyForDisplay"] && self.playerLayer.isReadyForDisplay) {
            if (self.handledReady) return;
            self.handledReady = YES;
            CGSize size = self.player.currentItem.presentationSize;
            if (size.width <= 0 || size.height <= 0) {
                CGRect r = self.playerLayer.videoRect;
                size = r.size;
            }
            self.videoSize = size;
            [self layoutVideoLayers];
            self.playerLayer.opacity = 1.0f;
            self.reflectionLayer.opacity = 1.0f;
            self.showingVideo = YES;
            [self applyCoverVisibilityAnimated:YES];
            [self updatePlayback];
        }
    });
}

- (void)teardown {
    if (self.observing) {
        @try { [self.playerLayer removeObserver:self forKeyPath:@"readyForDisplay"]; } @catch (__unused id e) {}
        self.observing = NO;
    }
    [self.looper disableLooping];
    [self.player pause];
    [self.player removeAllItems];
    [self.playerLayer removeFromSuperlayer];
    [self.reflectionLayer removeFromSuperlayer];
    self.looper = nil;
    self.player = nil;
    self.playerLayer = nil;
    self.reflectionLayer = nil;
    self.videoSize = CGSizeZero;
    self.videoURL = nil;
    [self layoutVideoLayers];
    if (self.showingVideo) {
        self.showingVideo = NO;
        [self applyCoverVisibilityAnimated:YES];
    }
}

- (void)applyCoverVisibilityAnimated:(BOOL)animated {
    UIView *cover = self.coverView;
    UIView *image = tj_lmKVC(cover, @"artworkImageView");
    UIView *shadow = tj_lmKVC(cover, @"artworkShadowView");
    BOOL hideCover = self.showingVideo;
    BOOL wasHidden = self.coverHidden;
    BOOL showVideo = self.showingVideo && self.artworkVisible;
    void (^apply)(void) = ^{
        self.alpha = showVideo ? 1.0f : 0.0f;
        if (hideCover) {
            if ([image isKindOfClass:[UIView class]]) image.alpha = 0.0f;
            if ([shadow isKindOfClass:[UIView class]]) shadow.alpha = 0.0f;
        } else if (wasHidden) {
            if ([image isKindOfClass:[UIView class]]) image.alpha = 1.0f;
            if ([shadow isKindOfClass:[UIView class]]) shadow.alpha = 1.0f;
        }
    };
    self.coverHidden = hideCover;
    if (animated) [UIView animateWithDuration:(self.artworkVisible ? 0.35 : 0.2) animations:apply];
    else apply();
    tj_lmRecomputeFullscreen();
}

- (void)dealloc {
    _showingVideo = NO;
    [self teardown];
    dispatch_async(dispatch_get_main_queue(), ^{ tj_lmRecomputeFullscreen(); });
}

- (BOOL)shouldPlay {
    if (!tj_lmEnabled()) return NO;
    if (!self.appeared || !self.artworkVisible || !self.window || self.hidden || self.superview.hidden) return NO;
    if (sTJLMScreenBlanked || !sTJLMMusicPlaying) return NO;
    if ([NSProcessInfo processInfo].isLowPowerModeEnabled && !prefBool(@"motionArtworkLowPower", NO)) return NO;
    return YES;
}

- (void)updatePlayback {
    if (!self.player) return;
    if ([self shouldPlay]) {
        if (self.player.rate == 0.0f) [self.player play];
    } else if (self.player.rate != 0.0f) {
        [self.player pause];
    }
}

- (void)layoutVideoLayers {
    CGRect b = self.bounds;
    CGFloat w = b.size.width, h = b.size.height;
    CGSize vs = self.videoSize;
    // Square-ish video (motionDetailSquare / 1x1) in a portrait area with room above it.
    BOOL square = self.playerLayer && vs.width > 0 && vs.height > 0 &&
                  (vs.width / vs.height) >= 0.9 && w > 0 && (h - w) >= 40.0f;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.fadeMask.frame = b;
    if (square) {
        CGFloat side = w;
        CGFloat top = floor(h - side);
        self.playerLayer.transform = CATransform3DIdentity;
        self.playerLayer.frame = CGRectMake(0, top, side, side);

        self.reflectionLayer.hidden = NO;
        self.reflectionLayer.transform = CATransform3DIdentity;
        self.reflectionLayer.bounds = CGRectMake(0, 0, side, side);
        self.reflectionLayer.position = CGPointMake(side / 2.0f, top - side / 2.0f);
        self.reflectionLayer.transform = CATransform3DMakeScale(1.0f, -1.0f, 1.0f);

        self.reflectionBlur.frame = CGRectMake(0, 0, w, top);
        self.reflectionBlurMask.frame = self.reflectionBlur.bounds;
        self.reflectionBlur.hidden = NO;

        // Fade only the bottom of the square itself instead of a third of it.
        self.fadeMask.locations = @[@0.0f, @((top + side * 0.82f) / h), @((top + side * 0.94f) / h), @1.0f];
    } else {
        if (self.playerLayer) {
            self.playerLayer.transform = CATransform3DIdentity;
            self.playerLayer.frame = b;
        }
        self.reflectionLayer.hidden = YES;
        self.reflectionBlur.hidden = YES;
        self.fadeMask.locations = @[@0.0f, @0.72f, @0.90f, @1.0f];
    }
    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutVideoLayers];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updatePlayback];
    tj_lmRecomputeFullscreen();
}

@end

static void tj_lmForEachMotionView(void (^block)(TJLockMotionView *v)) {
    for (TJLockMotionView *v in [sTJLMMotionViews allObjects]) block(v);
}

static void tj_lmRecomputeFullscreen(void) {
    BOOL on = NO;
    for (TJLockMotionView *v in [sTJLMMotionViews allObjects]) {
        if (v.showingVideo && v.artworkVisible && v.appeared && v.window && !v.hidden) { on = YES; break; }
    }
    tj_lmPublishFullscreen(on);
}

#pragma mark - Song identity and lookup

typedef void (*TJLMGetInfoFunc)(dispatch_queue_t, void (^)(CFDictionaryRef));

static NSURL *tj_lmModelVideoURL(id item, id artwork) {
    NSMutableArray *targets = [NSMutableArray array];
    id song = item ? tj_unwrapSongFromPlayingItem(item) : nil;
    id album = item ? tj_unwrapAlbumFromPlayingItem(item) : nil;
    for (id t in @[album ?: [NSNull null], song ?: [NSNull null], tj_lmKVC(item, @"metadataObject") ?: [NSNull null],
                   item ?: [NSNull null], tj_lmKVC(artwork, @"catalog") ?: [NSNull null],
                   tj_lmKVC(album, @"artworkCatalog") ?: [NSNull null], tj_lmKVC(song, @"artworkCatalog") ?: [NSNull null]]) {
        if (t != [NSNull null]) [targets addObject:t];
    }
    for (id target in targets) {
        for (NSString *prop in @[@"tallVideoArtwork", @"videoBackgroundArtworkCatalog", @"_internalVideoCatalog",
                                 @"videoArtwork", @"editorialVideo", @"videoCatalog"]) {
            id cat = tj_lmKVC(target, prop);
            NSURL *u = cat ? tj_extractVideoURLFromObject(cat) : nil;
            if (u) {
                return u;
            }
        }
    }
    return nil;
}

static void tj_lmLoadResolved(TJLockMotionView *mv, NSString *key, NSURL *url) {
    __weak TJLockMotionView *weakMV = mv;
    NSString *s = url.absoluteString;
    if ([s containsString:@"_default.m3u8"] || [s containsString:@"master.m3u8"]) {
        tj_resolveOptimalVariantURL(url, ^(NSURL *variant) {
            TJLockMotionView *m2 = weakMV;
            if (m2 && [m2.trackKey isEqualToString:key]) [m2 loadVideoURL:variant ?: url];
        });
    } else {
        [mv loadVideoURL:url];
    }
}

static NSString *sTJLMCatalogTrackKey = nil;

static void tj_lmResolveAndLoad(TJLockMotionView *mv, NSString *key, NSString *songID, NSString *albumID,
                                NSString *albumTitle, NSString *artist, NSString *title, NSURL *modelURL) {
    if (modelURL) {
        if (albumID.length) tj_recordAlbumMotionVideoURL(albumID, modelURL);
        if (songID.length) tj_recordAlbumMotionVideoURL(songID, modelURL);
        tj_lmLoadResolved(mv, key, modelURL);
        return;
    }
    if (!songID.length && !albumID.length) {
        [mv teardown];
        mv.trackKey = nil;
        mv.retryAfter = CACurrentMediaTime() + 20.0;
        return;
    }
    __weak TJLockMotionView *weakMV = mv;
    tj_fetchMotionVideoForSongAndAlbum(songID, albumID, albumTitle, artist, title, ^(NSURL *url) {
        if ([key isEqualToString:sTJLMCatalogTrackKey]) {
            tj_cmLog(url ? @"  -> video found for album %@" : @"  -> album %@ has no video on its web page", albumID ?: songID);
        }
        TJLockMotionView *m = weakMV;
        if (!m || ![m.trackKey isEqualToString:key]) return;
        if (!url) {
            [m teardown];
            m.trackKey = nil;
            m.retryAfter = CACurrentMediaTime() + 20.0;
            return;
        }
        tj_lmLoadResolved(m, key, url);
    });
}

static void tj_lmRefreshTrack(MRUArtworkView *artworkView, TJLockMotionView *mv) {
    if (!tj_lmEnabled()) { [mv teardown]; mv.trackKey = nil; return; }

    id response = tj_lmKVC(artworkView, @"artwork.response");
    id item = tj_lmKVC(response, @"tracklist.playingItem");
    NSString *key = item ? tj_itemTrackKey(item) : nil;
    if (key.length > 0 && !tj_extractAdamID(item).length && !tj_extractAlbumAdamID(item).length &&
        !tj_lmModelVideoURL(item, tj_lmKVC(artworkView, @"artwork"))) {
        key = nil;
    }
    if (key.length > 0) {
        if ([key isEqualToString:mv.trackKey]) { [mv updatePlayback]; return; }
        if (!mv.trackKey && CACurrentMediaTime() < mv.retryAfter) return;
        mv.trackKey = key;
        [mv teardown];
        NSString *title = nil, *artist = nil;
        for (NSString *kp in @[@"title", @"metadataObject.song.title", @"metadataObject.title"]) {
            title = tj_lmString(tj_lmKVC(item, kp)); if (title) break;
        }
        for (NSString *kp in @[@"artistName", @"metadataObject.song.artistName", @"metadataObject.song.artist.name", @"metadataObject.artistName"]) {
            artist = tj_lmString(tj_lmKVC(item, kp)); if (artist) break;
        }
        tj_lmResolveAndLoad(mv, key, tj_extractAdamID(item), tj_extractAlbumAdamID(item),
                            tj_extractAlbumTitle(item), artist, title,
                            tj_lmModelVideoURL(item, tj_lmKVC(artworkView, @"artwork")));
        return;
    }

    TJLMGetInfoFunc getInfo = (TJLMGetInfoFunc)dlsym(RTLD_DEFAULT, "MRMediaRemoteGetNowPlayingInfo");
    if (!getInfo) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - mv.lastInfoQuery < 2.0) { [mv updatePlayback]; return; }
    mv.lastInfoQuery = now;
    __weak TJLockMotionView *weakMV = mv;
    getInfo(dispatch_get_main_queue(), ^(CFDictionaryRef cfInfo) {
        TJLockMotionView *m = weakMV;
        NSDictionary *info = (__bridge NSDictionary *)cfInfo;
        if (!m || ![info isKindOfClass:[NSDictionary class]]) return;
        NSString *title = tj_lmString(info[@"kMRMediaRemoteNowPlayingInfoTitle"]);
        NSString *artist = tj_lmString(info[@"kMRMediaRemoteNowPlayingInfoArtist"]);
        NSString *album = tj_lmString(info[@"kMRMediaRemoteNowPlayingInfoAlbum"]);
        NSString *songID = tj_lmString(info[@"kMRMediaRemoteNowPlayingInfoiTunesStoreIdentifier"]);
        NSString *albumID = tj_lmString(info[@"kMRMediaRemoteNowPlayingInfoAlbumiTunesStoreAdamIdentifier"]);
        NSString *k = songID ?: (title ? [NSString stringWithFormat:@"%@ - %@", title, artist ?: @""] : nil);
        if (!k || [k isEqualToString:m.trackKey]) { [m updatePlayback]; return; }
        if (!m.trackKey && CACurrentMediaTime() < m.retryAfter) return;
        m.trackKey = k;
        [m teardown];
        NSNumber *duration = info[@"kMRMediaRemoteNowPlayingInfoDuration"];
        if (!songID.length && !albumID.length)
            tj_cmLog(@"no Apple Music IDs: \"%@\" / %@ / %@ / %@s", title, artist, album, duration);
        if (!songID.length && !albumID.length && title.length && artist.length &&
            [duration isKindOfClass:[NSNumber class]] && duration.doubleValue > 0) {
            tj_matchCatalogTrack(title, artist, album, duration.doubleValue, ^(NSString *sID, NSString *aID) {
                TJLockMotionView *m2 = weakMV;
                if (!m2 || ![m2.trackKey isEqualToString:k]) return;
                sTJLMCatalogTrackKey = k;
                tj_lmResolveAndLoad(m2, k, sID, aID, album, artist, title, nil);
            });
            return;
        }
        tj_lmResolveAndLoad(m, k, songID, albumID, album, artist, title, nil);
    });
}

#pragma mark - Attaching to the big cover

static BOOL tj_lmIsBigCover(UIView *artworkView) {
    UIView *sup = artworkView.superview;
    return sup && [NSStringFromClass(sup.class) isEqualToString:kTJLMBackgroundViewClassName];
}

static void tj_lmAttach(MRUArtworkView *artworkView) {
    if (!tj_lmIsBigCover(artworkView)) return;
    TJLockMotionView *mv = objc_getAssociatedObject(artworkView, kTJLMMotionViewKey);
    if (!tj_lmEnabled()) {
        if (mv) { [mv teardown]; mv.hidden = YES; }
        return;
    }
    UIView *background = artworkView.superview;

    CGRect bounds = background.bounds;
    CGRect target = CGRectMake(0, 0, bounds.size.width, ceil(bounds.size.height * 0.68));

    if (!mv) {
        mv = [[TJLockMotionView alloc] initWithFrame:target];
        mv.coverView = artworkView;
        objc_setAssociatedObject(artworkView, kTJLMMotionViewKey, mv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!sTJLMMotionViews) sTJLMMotionViews = [NSHashTable weakObjectsHashTable];
        [sTJLMMotionViews addObject:mv];
    }
    mv.hidden = NO;
    NSArray *subs = background.subviews;
    NSUInteger coverIdx = [subs indexOfObject:artworkView];
    if (mv.superview != background || [subs indexOfObject:mv] + 1 != coverIdx) {
        [background insertSubview:mv belowSubview:artworkView];
    }
    if (!CGRectEqualToRect(mv.frame, target)) mv.frame = target;

    if (mv.coverHidden) [mv applyCoverVisibilityAnimated:NO];

    tj_lmRefreshTrack(artworkView, mv);
}

static TJLockMotionView *tj_lmMotionViewForVC(UIViewController *vc) {
    if (!vc.isViewLoaded) return nil;
    UIView *artworkView = tj_lmKVC(vc, @"artworkView");
    return artworkView ? objc_getAssociatedObject(artworkView, kTJLMMotionViewKey) : nil;
}

static void tj_lmSetAppeared(UIViewController *vc, BOOL appeared) {
    TJLockMotionView *mv = tj_lmMotionViewForVC(vc);
    if (mv) {
        mv.appeared = appeared;
        [mv updatePlayback];
    }
    tj_lmRecomputeFullscreen();
}

static void tj_lmSetArtworkVisible(UIViewController *vc, BOOL visible) {
    TJLockMotionView *mv = tj_lmMotionViewForVC(vc);
    if (!mv || mv.artworkVisible == visible) return;
    mv.artworkVisible = visible;
    [mv applyCoverVisibilityAnimated:YES];
    [mv updatePlayback];
}

%group LockMotion

%hook MRUArtworkView

- (void)layoutSubviews {
    %orig;
    @try { tj_lmAttach(self); } @catch (__unused id e) {}
}

%end

%hook TJLMBackgroundView

- (void)artworkView:(id)artworkView didChangeArtworkImage:(id)image {
    %orig;
    @try { if (artworkView) tj_lmAttach(artworkView); } @catch (__unused id e) {}
}

%end

%hook TJLMBackgroundVC

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    @try { tj_lmSetAppeared(self, YES); } @catch (__unused id e) {}
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    @try { tj_lmSetAppeared(self, NO); } @catch (__unused id e) {}
}

- (void)setArtworkVisible:(BOOL)visible {
    %orig;
    @try { tj_lmSetArtworkVisible(self, visible); } @catch (__unused id e) {}
}

%end

%end

#pragma mark - Global state (music playing, screen blanked, Low Power Mode)

typedef void (*TJLMRegisterFunc)(dispatch_queue_t);
typedef void (*TJLMGetIsPlayingFunc)(dispatch_queue_t, void (^)(Boolean));

static void tj_lmUpdateAll(void) {
    tj_lmForEachMotionView(^(TJLockMotionView *v) { [v updatePlayback]; });
}

static void tj_lmObserveState(void) {
    TJLMRegisterFunc reg = (TJLMRegisterFunc)dlsym(RTLD_DEFAULT, "MRMediaRemoteRegisterForNowPlayingNotifications");
    if (reg) reg(dispatch_get_main_queue());

    TJLMGetIsPlayingFunc getIsPlaying = (TJLMGetIsPlayingFunc)dlsym(RTLD_DEFAULT, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    if (getIsPlaying) {
        getIsPlaying(dispatch_get_main_queue(), ^(Boolean playing) {
            sTJLMMusicPlaying = playing;
            tj_lmUpdateAll();
        });
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:@"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification" object:nil
                     queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        NSNumber *val = note.userInfo[@"kMRMediaRemoteNowPlayingApplicationIsPlayingUserInfoKey"];
        if (val) sTJLMMusicPlaying = val.boolValue;
        tj_lmUpdateAll();
    }];
    [nc addObserverForName:@"kMRMediaRemoteNowPlayingInfoDidChangeNotification" object:nil
                     queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
        tj_lmForEachMotionView(^(TJLockMotionView *v) { v.lastInfoQuery = 0; v.retryAfter = 0; [v.superview setNeedsLayout]; });
    }];
    [nc addObserverForName:NSProcessInfoPowerStateDidChangeNotification object:nil
                     queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
        tj_lmUpdateAll();
    }];
    [nc addObserverForName:TJPrefsStoreChangedNotification object:nil
                     queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
        tj_lmForEachMotionView(^(TJLockMotionView *v) { [v.superview setNeedsLayout]; });
        tj_lmUpdateAll();
    }];

    static int blankToken = 0;
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &blankToken, dispatch_get_main_queue(), ^(int token) {
        uint64_t state = 0;
        notify_get_state(token, &state);
        sTJLMScreenBlanked = (state != 0);
        tj_lmUpdateAll();
    });
}

%ctor {
    @autoreleasepool {
        if (![[NSProcessInfo processInfo].processName isEqualToString:@"MediaRemoteUI"]) return;
        if (!tj_supportsLockScreenCover()) return;
        Class bgView = NSClassFromString(kTJLMBackgroundViewClassName);
        Class bgVC = NSClassFromString(@"MediaRemoteUI.CoverSheetBackgroundViewController");
        if (!bgView || !bgVC || !objc_getClass("MRUArtworkView")) {
            return;
        }
        %init(LockMotion, TJLMBackgroundView = bgView, TJLMBackgroundVC = bgVC);
        tj_lmPublishFullscreen(NO);
        tj_lmObserveState();
    }
}
