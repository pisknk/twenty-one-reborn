#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

void tj_matchCatalogTrack(NSString *title, NSString *artist, NSString * _Nullable album, NSTimeInterval duration,
                          void (^completion)(NSString * _Nullable songID, NSString * _Nullable albumID));

void tj_cmLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

NS_ASSUME_NONNULL_END
