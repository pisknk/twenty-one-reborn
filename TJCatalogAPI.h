#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

void tj_amEditorialVideo(NSString * _Nullable albumID, NSString * _Nullable songID,
                         void (^completion)(NSURL * _Nullable masterURL, NSString * _Nullable albumID));

void tj_amArtistLogo(NSString *artistName, void (^completion)(NSURL * _Nullable logoURL));

void tj_amArtistInfo(NSString *artistName, void (^completion)(NSDictionary * _Nullable info));

NS_ASSUME_NONNULL_END
