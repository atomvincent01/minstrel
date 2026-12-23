#import <AVFoundation/AVFoundation.h>

@class FlutterMethodChannel;

/// One loader per URI source, shared by its primary and looping player items.
@interface MinstrelCacheLoader : NSObject <AVAssetResourceLoaderDelegate>

- (instancetype)initWithChannel:(FlutterMethodChannel *)channel;

@end
