#import "TJCatalogAPI.h"
#import "TJPrefsStore.h"
#import <string.h>

static NSString *const kTJAMTokenDefaultsKey = @"TJAMWebToken";
static NSString *const kTJAMTokenFailedUntilKey = @"TJAMWebTokenFailedUntil.v2";
static NSString *const kTJAMUserAgent = @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Mobile/15E148 Safari/604.1";
static NSString *const kTJAMDesktopUserAgent = @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Safari/605.1.15";

static void tj_amLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void tj_amLog(NSString *fmt, ...) {
    if (!tj_debugLoggingEnabled()) return;
    static NSUInteger lines = 0;
    if (lines++ >= 150) return;
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSData *data = [[NSString stringWithFormat:@"%@ [%@] %@\n", [NSDate date], [NSProcessInfo processInfo].processName, msg]
                    dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *dir in @[@"/var/mobile/Media/TwentyOne", NSTemporaryDirectory()]) {
        @try {
            NSString *path = [dir stringByAppendingPathComponent:@"catalogapi_log.txt"];
            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                if ([data writeToFile:path atomically:YES]) return;
                continue;
            }
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!fh) continue;
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
            return;
        } @catch (__unused id e) {}
    }
}

static NSString *tj_amStorefront(void) {
    return [[[NSLocale currentLocale] countryCode] lowercaseString] ?: @"us";
}

static void tj_amGetUA(NSString *urlStr, NSString * _Nullable bearer, NSString *userAgent,
                       void (^completion)(NSData * _Nullable data, NSInteger status)) {
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { completion(nil, 0); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 8.0;
    [req setValue:userAgent forHTTPHeaderField:@"User-Agent"];
    if (bearer) {
        [req setValue:[@"Bearer " stringByAppendingString:bearer] forHTTPHeaderField:@"Authorization"];
        [req setValue:@"https://music.apple.com" forHTTPHeaderField:@"Origin"];
        [req setValue:@"https://music.apple.com/" forHTTPHeaderField:@"Referer"];
    }
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger status = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        completion(err ? nil : data, status);
    }] resume];
}

static void tj_amGet(NSString *urlStr, NSString * _Nullable bearer, void (^completion)(NSData * _Nullable data, NSInteger status)) {
    tj_amGetUA(urlStr, bearer, kTJAMUserAgent, completion);
}

#pragma mark - Token

static NSDictionary *tj_amJWTPart(NSString *part) {
    NSString *b64 = [[part stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                     stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (b64.length % 4) b64 = [b64 stringByAppendingString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [json isKindOfClass:[NSDictionary class]] ? json : nil;
}

static NSTimeInterval tj_amTokenExpiry(NSString *jwt) {
    NSArray<NSString *> *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count != 3) return 0;
    id exp = tj_amJWTPart(parts[1])[@"exp"];
    return [exp isKindOfClass:[NSNumber class]] ? [exp doubleValue] : 0;
}

static BOOL tj_amIsValidToken(NSString *jwt) {
    NSArray<NSString *> *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count != 3) return NO;
    if (!tj_amJWTPart(parts[0])[@"alg"]) return NO;
    return tj_amTokenExpiry(jwt) > [NSDate date].timeIntervalSince1970 + 300;
}

static NSString *tj_amJWTInData(NSData *data) {
    const char *bytes = data.bytes;
    NSUInteger n = data.length;
    NSUInteger from = 0;
    while (bytes && from + 3 <= n) {
        const char *hit = memmem(bytes + from, n - from, "eyJ", 3);
        if (!hit) break;
        NSUInteger start = (NSUInteger)(hit - bytes), j = start, seg = 0;
        int dots = 0;
        while (j < n) {
            char c = bytes[j];
            if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_') { seg++; j++; }
            else if (c == '.' && dots < 2 && seg >= 10) { dots++; seg = 0; j++; }
            else break;
        }
        if (dots == 2 && seg >= 10) {
            NSString *candidate = [[NSString alloc] initWithBytes:bytes + start length:j - start encoding:NSASCIIStringEncoding];
            if (candidate && tj_amIsValidToken(candidate)) return candidate;
        }
        from = start + 1;
    }
    return nil;
}

static NSArray<NSString *> *tj_amChunkNames(NSData *js) {
    NSString *text = [[NSString alloc] initWithData:js encoding:NSISOLatin1StringEncoding];
    if (!text.length) return @[];
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-z0-9_.-]+~[0-9a-f]{6,}\\.js" options:0 error:nil];
    });
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    for (NSTextCheckingResult *m in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        [names addObject:[text substringWithRange:m.range]];
        if (names.count >= 200) break;
    }
    return names.array;
}

static void tj_amSearchScripts(NSMutableArray<NSString *> *queue, NSMutableSet<NSString *> *seen, NSUInteger scanned,
                               NSString *userAgent, void (^completion)(NSString * _Nullable token)) {
    if (!queue.count || scanned >= 40) {
        tj_amLog(@"token: not found in %lu script(s)", (unsigned long)scanned);
        completion(nil);
        return;
    }
    NSString *path = queue.firstObject;
    [queue removeObjectAtIndex:0];
    tj_amGetUA([@"https://music.apple.com" stringByAppendingString:path], nil, userAgent, ^(NSData *js, NSInteger status) {
        NSString *token = js ? tj_amJWTInData(js) : nil;
        tj_amLog(@"token: %@ HTTP %ld, %lu bytes%@", path.lastPathComponent, (long)status, (unsigned long)js.length,
                 token ? @" - found" : @"");
        if (token) { completion(token); return; }
        if (js) {
            for (NSString *name in tj_amChunkNames(js)) {
                NSString *chunk = [@"/assets/" stringByAppendingString:name];
                if ([seen containsObject:chunk]) continue;
                [seen addObject:chunk];
                [queue addObject:chunk];
            }
        }
        tj_amSearchScripts(queue, seen, scanned + 1, userAgent, completion);
    });
}

static void tj_amScrapeTokenUA(NSString *userAgent, void (^completion)(NSString * _Nullable token)) {
    NSString *pageURL = [NSString stringWithFormat:@"https://music.apple.com/%@/browse", tj_amStorefront()];
    tj_amGetUA(pageURL, nil, userAgent, ^(NSData *data, NSInteger status) {
        NSString *html = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (!html) { tj_amLog(@"token: page HTTP %ld", (long)status); completion(nil); return; }

        NSString *fromPage = tj_amJWTInData(data);
        if (!fromPage) {
            NSString *decoded = html.stringByRemovingPercentEncoding;
            if (decoded) fromPage = tj_amJWTInData([decoded dataUsingEncoding:NSUTF8StringEncoding]);
        }
        if (fromPage) { tj_amLog(@"token: found in page"); completion(fromPage); return; }

        NSRegularExpression *scriptRe = [NSRegularExpression regularExpressionWithPattern:@"(?:src|href)=\"(/assets/[^\"]+\\.js)\""
                                                                                  options:0 error:nil];
        NSMutableArray<NSString *> *scripts = [NSMutableArray array];
        for (NSTextCheckingResult *m in [scriptRe matchesInString:html options:0 range:NSMakeRange(0, html.length)]) {
            NSString *path = [html substringWithRange:[m rangeAtIndex:1]];
            if ([scripts containsObject:path]) continue;
            if ([path.lastPathComponent hasPrefix:@"index"]) [scripts insertObject:path atIndex:0];
            else [scripts addObject:path];
        }
        tj_amLog(@"token: page HTTP %ld, %lu bytes, not in page; %lu script(s): %@", (long)status, (unsigned long)data.length,
                 (unsigned long)scripts.count, [scripts componentsJoinedByString:@", "]);
        tj_amSearchScripts(scripts, [NSMutableSet setWithArray:scripts], 0, userAgent, completion);
    });
}

static void tj_amScrapeToken(void (^completion)(NSString * _Nullable token)) {
    tj_amScrapeTokenUA(kTJAMUserAgent, ^(NSString *token) {
        if (token) { completion(token); return; }
        tj_amLog(@"token: trying the desktop page");
        tj_amScrapeTokenUA(kTJAMDesktopUserAgent, completion);
    });
}

static void tj_amToken(BOOL forceRefresh, void (^completion)(NSString * _Nullable token)) {
    static dispatch_queue_t q;
    static NSString *token;
    static NSMutableArray *waiters;
    static BOOL fetching;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.pisknk.twentyone.amtoken", DISPATCH_QUEUE_SERIAL);
        waiters = [NSMutableArray array];
    });
    dispatch_async(q, ^{
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (!token && !forceRefresh) {
            NSString *saved = [defaults stringForKey:kTJAMTokenDefaultsKey];
            if (saved) token = saved;
        }
        if (forceRefresh) token = nil;
        if (token && tj_amTokenExpiry(token) > now + 300) { completion(token); return; }
        if ([defaults doubleForKey:kTJAMTokenFailedUntilKey] > now) { completion(nil); return; }

        [waiters addObject:[completion copy]];
        if (fetching) return;
        fetching = YES;
        tj_amScrapeToken(^(NSString *fresh) {
            dispatch_async(q, ^{
                fetching = NO;
                token = fresh;
                if (fresh) {
                    [defaults setObject:fresh forKey:kTJAMTokenDefaultsKey];
                    [defaults removeObjectForKey:kTJAMTokenFailedUntilKey];
                } else {
                    [defaults setDouble:[NSDate date].timeIntervalSince1970 + 600 forKey:kTJAMTokenFailedUntilKey];
                }
                NSArray *pending = [waiters copy];
                [waiters removeAllObjects];
                for (void (^w)(NSString *) in pending) w(fresh);
            });
        });
    });
}

#pragma mark - Catalog

static id tj_amFirstData(NSData *data) {
    NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSArray *items = [json isKindOfClass:[NSDictionary class]] ? json[@"data"] : nil;
    return ([items isKindOfClass:[NSArray class]] && items.count) ? items.firstObject : nil;
}

static NSURL *tj_amVideoFromAlbum(NSDictionary *album) {
    NSDictionary *attrs = [album isKindOfClass:[NSDictionary class]] ? album[@"attributes"] : nil;
    NSDictionary *ev = [attrs isKindOfClass:[NSDictionary class]] ? attrs[@"editorialVideo"] : nil;
    if (![ev isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *key in @[@"motionDetailTall", @"motionTallVideo3x4", @"motionDetailSquare", @"motionSquareVideo1x1"]) {
        NSDictionary *v = ev[key];
        NSString *s = [v isKindOfClass:[NSDictionary class]] ? v[@"video"] : nil;
        if ([s isKindOfClass:[NSString class]] && [s hasPrefix:@"https://"] && [s containsString:@".m3u8"]) {
            NSURL *u = [NSURL URLWithString:s];
            if (u) return u;
        }
    }
    return nil;
}

static void tj_amCatalogGet(NSString *path, BOOL retried, void (^completion)(NSData * _Nullable data, NSInteger status)) {
    tj_amToken(retried, ^(NSString *token) {
        if (!token) { completion(nil, 0); return; }
        NSString *url = [NSString stringWithFormat:@"https://amp-api.music.apple.com/v1/catalog/%@/%@", tj_amStorefront(), path];
        tj_amGet(url, token, ^(NSData *data, NSInteger status) {
            if ((status == 401 || status == 403) && !retried) {
                tj_amLog(@"catalog HTTP %ld, refreshing token", (long)status);
                tj_amCatalogGet(path, YES, completion);
                return;
            }
            completion(data, status);
        });
    });
}

void tj_amEditorialVideo(NSString * _Nullable albumID, NSString * _Nullable songID,
                         void (^completion)(NSURL * _Nullable masterURL, NSString * _Nullable albumID)) {
    void (^fromAlbum)(NSString *) = ^(NSString *aid) {
        tj_amCatalogGet([NSString stringWithFormat:@"albums/%@?extend=editorialVideo", aid], NO, ^(NSData *data, NSInteger status) {
            NSURL *video = status == 200 ? tj_amVideoFromAlbum(tj_amFirstData(data)) : nil;
            tj_amLog(@"album %@: HTTP %ld, %@", aid, (long)status, video ? video.absoluteString : @"no editorial video");
            completion(video, aid);
        });
    };
    if (albumID.length) { fromAlbum(albumID); return; }
    if (!songID.length) { completion(nil, nil); return; }

    tj_amCatalogGet([NSString stringWithFormat:@"songs/%@?include=albums", songID], NO, ^(NSData *data, NSInteger status) {
        NSDictionary *song = status == 200 ? tj_amFirstData(data) : nil;
        NSDictionary *rels = [song isKindOfClass:[NSDictionary class]] ? song[@"relationships"] : nil;
        NSDictionary *albums = [rels isKindOfClass:[NSDictionary class]] ? rels[@"albums"] : nil;
        NSArray *list = [albums isKindOfClass:[NSDictionary class]] ? albums[@"data"] : nil;
        NSDictionary *first = ([list isKindOfClass:[NSArray class]] && list.count) ? list.firstObject : nil;
        NSString *aid = [first isKindOfClass:[NSDictionary class]] ? [first[@"id"] description] : nil;
        if (!aid.length) {
            tj_amLog(@"song %@: HTTP %ld, no album", songID, (long)status);
            completion(nil, nil);
            return;
        }
        fromAlbum(aid);
    });
}

#pragma mark - Artist info (logo, page colour)

static NSString *const kTJAMArtistInfoDefaultsKey = @"TJAMArtistInfo.v2";

static NSString *tj_amFoldName(NSString *s) {
    s = [s.precomposedStringWithCanonicalMapping stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch
                                                                     locale:nil];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSURL *tj_amLogoFromArtist(NSDictionary *artist) {
    NSDictionary *attrs = [artist isKindOfClass:[NSDictionary class]] ? artist[@"attributes"] : nil;
    NSDictionary *ea = [attrs isKindOfClass:[NSDictionary class]] ? attrs[@"editorialArtwork"] : nil;
    if (![ea isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *key in @[@"musicContentWhiteLogoTrimmed", @"musicContentColorLogoTrimmed"]) {
        NSDictionary *art = ea[key];
        NSString *tmpl = [art isKindOfClass:[NSDictionary class]] ? art[@"url"] : nil;
        if (![tmpl isKindOfClass:[NSString class]] || ![tmpl hasPrefix:@"https://"]) continue;
        double w = [art[@"width"] respondsToSelector:@selector(doubleValue)] ? [art[@"width"] doubleValue] : 0;
        double h = [art[@"height"] respondsToSelector:@selector(doubleValue)] ? [art[@"height"] doubleValue] : 0;
        long outW = 900, outH = (w > 0 && h > 0) ? lround(900.0 * h / w) : 300;
        NSString *s = [tmpl stringByReplacingOccurrencesOfString:@"{w}" withString:[NSString stringWithFormat:@"%ld", outW]];
        s = [s stringByReplacingOccurrencesOfString:@"{h}" withString:[NSString stringWithFormat:@"%ld", MAX(outH, 1L)]];
        s = [s stringByReplacingOccurrencesOfString:@"{c}" withString:@"bb"];
        s = [s stringByReplacingOccurrencesOfString:@"{f}" withString:@"png"];
        NSRange slash = [s rangeOfString:@"/" options:NSBackwardsSearch];
        NSRange dot = [s rangeOfString:@"." options:NSBackwardsSearch];
        if (slash.location != NSNotFound && dot.location != NSNotFound && dot.location > slash.location) {
            s = [[s substringToIndex:dot.location] stringByAppendingString:@".png"];
        }
        NSURL *u = [NSURL URLWithString:s];
        if (u) return u;
    }
    return nil;
}

static NSString *tj_amHeroColorFromArtist(NSDictionary *artist) {
    NSDictionary *attrs = [artist isKindOfClass:[NSDictionary class]] ? artist[@"attributes"] : nil;
    if (![attrs isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *ev = attrs[@"editorialVideo"];
    if ([ev isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in @[@"motionArtistFullscreen16x9", @"motionArtistWide16x9"]) {
            NSDictionary *v = ev[key];
            NSDictionary *frame = [v isKindOfClass:[NSDictionary class]] ? v[@"previewFrame"] : nil;
            NSString *bg = [frame isKindOfClass:[NSDictionary class]] ? frame[@"bgColor"] : nil;
            if ([bg isKindOfClass:[NSString class]] && bg.length == 6) return bg;
        }
    }
    NSDictionary *art = attrs[@"artwork"];
    NSString *bg = [art isKindOfClass:[NSDictionary class]] ? art[@"bgColor"] : nil;
    return ([bg isKindOfClass:[NSString class]] && bg.length == 6) ? bg : nil;
}

static NSString *tj_amHeroImageFromArtist(NSDictionary *artist) {
    NSDictionary *attrs = [artist isKindOfClass:[NSDictionary class]] ? artist[@"attributes"] : nil;
    if (![attrs isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *art = nil;
    NSDictionary *ev = attrs[@"editorialVideo"];
    if ([ev isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in @[@"motionArtistFullscreen16x9", @"motionArtistWide16x9"]) {
            NSDictionary *v = ev[key];
            NSDictionary *frame = [v isKindOfClass:[NSDictionary class]] ? v[@"previewFrame"] : nil;
            if ([frame isKindOfClass:[NSDictionary class]] && [frame[@"url"] isKindOfClass:[NSString class]]) { art = frame; break; }
        }
    }
    if (!art && [attrs[@"artwork"] isKindOfClass:[NSDictionary class]]) art = attrs[@"artwork"];
    NSString *tmpl = art[@"url"];
    if (![tmpl isKindOfClass:[NSString class]] || ![tmpl hasPrefix:@"https://"]) return nil;
    double w = [art[@"width"] respondsToSelector:@selector(doubleValue)] ? [art[@"width"] doubleValue] : 0;
    double h = [art[@"height"] respondsToSelector:@selector(doubleValue)] ? [art[@"height"] doubleValue] : 0;
    long outH = (w > 0 && h > 0) ? lround(600.0 * h / w) : 600;
    NSString *s = [tmpl stringByReplacingOccurrencesOfString:@"{w}" withString:@"600"];
    s = [s stringByReplacingOccurrencesOfString:@"{h}" withString:[NSString stringWithFormat:@"%ld", MAX(outH, 1L)]];
    s = [s stringByReplacingOccurrencesOfString:@"{c}" withString:@"bb"];
    return [s stringByReplacingOccurrencesOfString:@"{f}" withString:@"jpg"];
}

static void tj_amLookupArtist(NSString *name, void (^completion)(NSDictionary * _Nullable info)) {
    NSString *term = [name stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    term = [[term stringByReplacingOccurrencesOfString:@"&" withString:@"%26"] stringByReplacingOccurrencesOfString:@"+" withString:@"%2B"];
    if (!term.length) { completion(@{}); return; }
    tj_amCatalogGet([NSString stringWithFormat:@"search?term=%@&types=artists&limit=5", term], NO, ^(NSData *data, NSInteger status) {
        if (status != 200) { tj_amLog(@"artist \"%@\": search HTTP %ld", name, (long)status); completion(nil); return; }
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSArray *list = nil;
        if ([json isKindOfClass:[NSDictionary class]]) {
            NSDictionary *results = json[@"results"];
            NSDictionary *artists = [results isKindOfClass:[NSDictionary class]] ? results[@"artists"] : nil;
            list = [artists isKindOfClass:[NSDictionary class]] ? artists[@"data"] : nil;
        }
        NSString *wanted = tj_amFoldName(name), *artistID = nil;
        for (NSDictionary *a in [list isKindOfClass:[NSArray class]] ? list : @[]) {
            if (![a isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *attrs = a[@"attributes"];
            NSString *aName = [attrs isKindOfClass:[NSDictionary class]] ? attrs[@"name"] : nil;
            if ([aName isKindOfClass:[NSString class]] && [tj_amFoldName(aName) isEqualToString:wanted]) {
                artistID = [a[@"id"] description];
                break;
            }
        }
        if (!artistID.length) { tj_amLog(@"artist \"%@\": no exact match in search", name); completion(@{}); return; }

        tj_amCatalogGet([NSString stringWithFormat:@"artists/%@?extend=editorialArtwork,editorialVideo", artistID], NO, ^(NSData *aData, NSInteger aStatus) {
            if (aStatus != 200) { tj_amLog(@"artist \"%@\" (%@): HTTP %ld", name, artistID, (long)aStatus); completion(nil); return; }
            NSDictionary *artist = tj_amFirstData(aData);
            NSURL *logo = tj_amLogoFromArtist(artist);
            NSString *bg = tj_amHeroColorFromArtist(artist);
            NSString *hero = tj_amHeroImageFromArtist(artist);
            NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:artistID forKey:@"id"];
            if (logo) info[@"logo"] = logo.absoluteString;
            if (bg) info[@"bg"] = bg;
            if (hero) info[@"hero"] = hero;
            tj_amLog(@"artist \"%@\" (%@): colour %@, %@", name, artistID, bg ?: @"-", logo ? logo.absoluteString : @"no logo");
            completion(info);
        });
    });
}

void tj_amArtistInfo(NSString *artistName, void (^completion)(NSDictionary * _Nullable info)) {
    static dispatch_queue_t q;
    static NSMutableDictionary<NSString *, NSMutableArray *> *pending;
    static NSMutableDictionary<NSString *, NSDictionary *> *memory;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.pisknk.twentyone.amartist", DISPATCH_QUEUE_SERIAL);
        pending = [NSMutableDictionary dictionary];
        memory = [NSMutableDictionary dictionary];
    });
    NSString *key = tj_amFoldName(artistName ?: @"");
    if (!key.length) { completion(nil); return; }
    dispatch_async(q, ^{
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSDictionary *entry = memory[key] ?: [defaults dictionaryForKey:kTJAMArtistInfoDefaultsKey][key];
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if ([entry isKindOfClass:[NSDictionary class]]) {
            NSDictionary *info = entry[@"info"];
            BOOL isArtist = [info isKindOfClass:[NSDictionary class]] && info.count;
            if (now - [entry[@"at"] doubleValue] < (isArtist ? 7 * 86400 : 86400)) {
                memory[key] = entry;
                completion(isArtist ? info : nil);
                return;
            }
        }
        NSMutableArray *waiters = pending[key];
        if (waiters) { [waiters addObject:[completion copy]]; return; }
        pending[key] = [NSMutableArray arrayWithObject:[completion copy]];

        tj_amLookupArtist(artistName, ^(NSDictionary *info) {
            dispatch_async(q, ^{
                if (info) {
                    NSDictionary *saved = @{@"info": info, @"at": @([NSDate date].timeIntervalSince1970)};
                    memory[key] = saved;
                    NSMutableDictionary *updated = [([defaults dictionaryForKey:kTJAMArtistInfoDefaultsKey] ?: @{}) mutableCopy];
                    if (updated.count > 300) [updated removeAllObjects];
                    updated[key] = saved;
                    [defaults setObject:updated forKey:kTJAMArtistInfoDefaultsKey];
                }
                NSDictionary *result = info.count ? info : nil;
                NSArray *list = pending[key];
                [pending removeObjectForKey:key];
                for (void (^w)(NSDictionary *) in list) w(result);
            });
        });
    });
}

void tj_amArtistLogo(NSString *artistName, void (^completion)(NSURL * _Nullable logoURL)) {
    tj_amArtistInfo(artistName, ^(NSDictionary *info) {
        NSString *logo = info[@"logo"];
        completion(logo.length ? [NSURL URLWithString:logo] : nil);
    });
}
