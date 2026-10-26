#import "TJCatalogMatch.h"
#import "TJPrefsStore.h"
#import <math.h>

void tj_cmLog(NSString *fmt, ...) {
    if (!tj_debugLoggingEnabled()) return;
    static NSUInteger lines = 0;
    if (lines++ >= 150) return;
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSData *data = [[NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg] dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *dir in @[@"/var/mobile/Media/TwentyOne", NSTemporaryDirectory()]) {
        @try {
            NSString *path = [dir stringByAppendingPathComponent:@"catalogmatch_log.txt"];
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

#pragma mark - Matching

static NSString *tj_cmNormalize(NSString *s) {
    if (!s.length) return @"";
    NSString *t = [s.precomposedStringWithCanonicalMapping
                   stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch | NSWidthInsensitiveSearch
                   locale:nil].lowercaseString;
    static NSRegularExpression *brackets, *dashSuffix;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *words = @"(feat\\.?|ft\\.?|featuring|with |remaster|explicit|clean|radio edit|mono|stereo)";
        brackets = [NSRegularExpression regularExpressionWithPattern:
                    [NSString stringWithFormat:@"[\\(\\[][^\\)\\]]*%@[^\\)\\]]*[\\)\\]]", words] options:0 error:nil];
        dashSuffix = [NSRegularExpression regularExpressionWithPattern:
                      [NSString stringWithFormat:@"\\s+-\\s+.*%@.*$", words] options:0 error:nil];
    });
    t = [brackets stringByReplacingMatchesInString:t options:0 range:NSMakeRange(0, t.length) withTemplate:@""];
    t = [dashSuffix stringByReplacingMatchesInString:t options:0 range:NSMakeRange(0, t.length) withTemplate:@""];
    NSMutableString *out = [NSMutableString string];
    [t enumerateSubstringsInRange:NSMakeRange(0, t.length) options:NSStringEnumerationByComposedCharacterSequences
                       usingBlock:^(NSString *ch, NSRange r1, NSRange r2, BOOL *stop) {
        if ([ch rangeOfCharacterFromSet:[NSCharacterSet alphanumericCharacterSet]].location != NSNotFound) [out appendString:ch];
    }];
    return out;
}

static NSString *tj_cmNormalizeAlbum(NSString *s) {
    if (!s.length) return @"";
    static NSRegularExpression *edition, *suffix;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        edition = [NSRegularExpression regularExpressionWithPattern:
                   @"\\s*[\\(\\[][^\\)\\]]*(deluxe|edition|expanded|bonus)[^\\)\\]]*[\\)\\]]"
                                                            options:NSRegularExpressionCaseInsensitive error:nil];
        suffix = [NSRegularExpression regularExpressionWithPattern:@"\\s+-\\s+(single|ep)\\s*$"
                                                           options:NSRegularExpressionCaseInsensitive error:nil];
    });
    NSString *t = [edition stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    t = [suffix stringByReplacingMatchesInString:t options:0 range:NSMakeRange(0, t.length) withTemplate:@""];
    return tj_cmNormalize(t);
}

static NSString *tj_cmPrimaryArtist(NSString *artist) {
    NSString *a = artist ?: @"";
    NSRange bullet = [a rangeOfString:@" • "];
    if (bullet.location != NSNotFound && bullet.location > 0) a = [a substringToIndex:bullet.location];
    for (NSString *sep in @[@", ", @" & ", @" feat. ", @" feat ", @" ft. ", @" x ", @" with "]) {
        NSRange r = [a.lowercaseString rangeOfString:sep];
        if (r.location != NSNotFound && r.location > 0) a = [a substringToIndex:r.location];
    }
    return a;
}

static BOOL tj_cmArtistMatches(id got, NSString *want) {
    NSString *g = [got isKindOfClass:[NSString class]] ? tj_cmNormalize(got) : @"";
    return g.length && want.length && ([g containsString:want] || [want containsString:g]);
}

static void tj_cmSearch(NSString *term, NSString *entity, NSUInteger limit, void (^completion)(NSArray * _Nullable results)) {
    NSString *country = [[[NSLocale currentLocale] countryCode] lowercaseString] ?: @"us";
    NSMutableCharacterSet *allowed = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@"&+=?#"];
    NSString *urlStr = [NSString stringWithFormat:@"https://itunes.apple.com/search?term=%@&entity=%@&limit=%lu&country=%@",
                        [term stringByAddingPercentEncodingWithAllowedCharacters:allowed], entity, (unsigned long)limit, country];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.timeoutInterval = 5.0;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger status = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        if (err || status != 200 || !data) {
            tj_cmLog(@"%@ search failed for \"%@\": HTTP %ld %@", entity, term, (long)status, err.localizedDescription);
            completion(nil);
            return;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *results = [json isKindOfClass:[NSDictionary class]] ? json[@"results"] : nil;
        completion([results isKindOfClass:[NSArray class]] ? results : @[]);
    }] resume];
}

void tj_matchCatalogTrack(NSString *title, NSString *artist, NSString * _Nullable album, NSTimeInterval duration,
                          void (^completion)(NSString * _Nullable songID, NSString * _Nullable albumID)) {
    static NSMutableDictionary<NSString *, NSArray *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });

    NSString *wantTitle = tj_cmNormalize(title);
    NSString *primary = tj_cmPrimaryArtist(artist);
    NSString *wantArtist = tj_cmNormalize(primary);
    NSString *wantAlbum = tj_cmNormalizeAlbum(album);
    void (^done)(NSString *, NSString *) = ^(NSString *s, NSString *a) {
        NSString *songID = s.length ? s : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(songID, a); });
    };
    if (!wantTitle.length || !wantArtist.length) { done(nil, nil); return; }

    NSString *cacheKey = [NSString stringWithFormat:@"%@|%@|%@|%ld", wantTitle, wantArtist, wantAlbum, lround(duration)];
    NSArray *hit = cache[cacheKey];
    if (hit) {
        if (hit.count == 2) { done(hit[0], hit[1]); return; }
        if (hit.count == 1 && [hit[0] isKindOfClass:[NSDate class]] && -[hit[0] timeIntervalSinceNow] < 30 * 60) { done(nil, nil); return; }
    }
    void (^remember)(NSArray *) = ^(NSArray *v) {
        dispatch_async(dispatch_get_main_queue(), ^{ cache[cacheKey] = v; });
    };

    tj_cmSearch([NSString stringWithFormat:@"%@ %@", title, primary], @"song", 15, ^(NSArray *results) {
        if (!results) { done(nil, nil); return; }
        NSDictionary *best = nil;
        BOOL bestAlbumMatch = NO;
        for (NSDictionary *r in results) {
            if (![r isKindOfClass:[NSDictionary class]]) continue;
            if (!r[@"trackId"] || !r[@"collectionId"]) continue;
            if (![tj_cmNormalize(r[@"trackName"]) isEqualToString:wantTitle]) continue;
            if (!tj_cmArtistMatches(r[@"artistName"], wantArtist)) continue;
            if (duration > 0 && [r[@"trackTimeMillis"] isKindOfClass:[NSNumber class]] &&
                fabs([r[@"trackTimeMillis"] doubleValue] / 1000.0 - duration) > 3.0) continue;
            BOOL albumMatch = wantAlbum.length && [tj_cmNormalizeAlbum(r[@"collectionName"]) isEqualToString:wantAlbum];
            if (!best || (albumMatch && !bestAlbumMatch)) { best = r; bestAlbumMatch = albumMatch; }
            if (bestAlbumMatch) break;
        }
        if (best) {
            NSString *songID = [best[@"trackId"] description], *albumID = [best[@"collectionId"] description];
            tj_cmLog(@"matched song \"%@\" / %@ -> \"%@\" / %@ / %@ (song %@, album %@%@)", title, artist, best[@"trackName"],
                     best[@"artistName"], best[@"collectionName"], songID, albumID, bestAlbumMatch ? @", same album" : @"");
            remember(@[songID, albumID]);
            done(songID, albumID);
            return;
        }
        if (!wantAlbum.length) {
            tj_cmLog(@"no confident match for \"%@\" / %@ (%.0fs) among %lu songs, no album to try", title, artist, duration,
                     (unsigned long)results.count);
            remember(@[[NSDate date]]);
            done(nil, nil);
            return;
        }

        tj_cmSearch([NSString stringWithFormat:@"%@ %@", album, primary], @"album", 10, ^(NSArray *albums) {
            if (!albums) { done(nil, nil); return; }
            for (NSDictionary *a in albums) {
                if (![a isKindOfClass:[NSDictionary class]] || !a[@"collectionId"]) continue;
                if (![tj_cmNormalizeAlbum(a[@"collectionName"]) isEqualToString:wantAlbum]) continue;
                if (!tj_cmArtistMatches(a[@"artistName"], wantArtist)) continue;
                NSString *albumID = [a[@"collectionId"] description];
                tj_cmLog(@"matched album for \"%@\" / %@ -> %@ / %@ (album %@)", title, artist, a[@"collectionName"],
                         a[@"artistName"], albumID);
                remember(@[@"", albumID]);
                done(nil, albumID);
                return;
            }
            tj_cmLog(@"no confident match for \"%@\" / %@ / %@ (%.0fs) among %lu songs and %lu albums", title, artist, album,
                     duration, (unsigned long)results.count, (unsigned long)albums.count);
            NSUInteger shown = 0;
            for (NSDictionary *r in results) {
                if (![r isKindOfClass:[NSDictionary class]] || shown++ >= 3) break;
                tj_cmLog(@"    candidate \"%@\" / %@ / %@ (%.0fs)", r[@"trackName"], r[@"artistName"], r[@"collectionName"],
                         [r[@"trackTimeMillis"] isKindOfClass:[NSNumber class]] ? [r[@"trackTimeMillis"] doubleValue] / 1000.0 : 0.0);
            }
            remember(@[[NSDate date]]);
            done(nil, nil);
        });
    });
}
