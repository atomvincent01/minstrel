#import "MinstrelCacheLoader.h"
#import <limits.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#if TARGET_OS_OSX
#import <CoreServices/CoreServices.h>
#import <FlutterMacOS/FlutterMacOS.h>
#else
#import <MobileCoreServices/MobileCoreServices.h>
#import <Flutter/Flutter.h>
#endif

static NSString *audioType(NSString *mime) {
    // FLAC has multiple MIME aliases. Use the system's file type for both.
    BOOL flac = [mime isEqualToString:@"audio/flac"] || [mime isEqualToString:@"audio/x-flac"];
    if (@available(iOS 14.0, macOS 11.0, *)) {
        UTType *type = flac ? [UTType typeWithFilenameExtension:@"flac"] : [UTType typeWithMIMEType:mime];
        return type.isDeclared ? type.identifier : nil;
    }
    return CFBridgingRelease(UTTypeCreatePreferredIdentifierForTag(
        flac ? kUTTagClassFilenameExtension : kUTTagClassMIMEType,
        flac ? CFSTR("flac") : (__bridge CFStringRef)mime, NULL));
}

static void closeReader(FlutterMethodChannel *channel, NSString *reader,
                        AVAssetResourceLoadingRequest *request, NSString *message) {
    [channel invokeMethod:@"close" arguments:reader];
    if (request.isCancelled || request.isFinished) return;
    if (message) {
        [request finishLoadingWithError:[NSError errorWithDomain:NSCocoaErrorDomain
                                                          code:NSFileReadUnknownError
                                                      userInfo:@{NSLocalizedDescriptionKey: message}]];
    } else {
        [request finishLoading];
    }
}

@implementation MinstrelCacheLoader {
    FlutterMethodChannel *_channel;
    NSMutableDictionary<NSString *, AVAssetResourceLoadingRequest *> *_requests;
    NSString *_mime;
    NSNumber *_length;
}

- (instancetype)initWithChannel:(FlutterMethodChannel *)channel {
    self = [super init];
    if (self) {
        _channel = channel;
        _requests = [NSMutableDictionary new];
    }
    return self;
}

- (void)dealloc {
    // An item can go away while Dart is still opening a reader.
    FlutterMethodChannel *channel = _channel;
    NSDictionary *pending = _requests;
    if (pending.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
            for (NSString *reader in pending) {
                closeReader(channel, reader, pending[reader], @"Cache source released");
            }
        });
    }
}

- (void)finish:(NSString *)reader error:(NSString *)message {
    AVAssetResourceLoadingRequest *request = _requests[reader];
    if (!request) return;
    [_requests removeObjectForKey:reader];
    closeReader(_channel, reader, request, message);
}

- (void)resourceLoader:(AVAssetResourceLoader *)loader didCancelLoadingRequest:(AVAssetResourceLoadingRequest *)request {
    NSString *reader = [_requests allKeysForObject:request].firstObject;
    if (reader) [self finish:reader error:nil];
}

- (AVAssetResourceLoadingRequest *)activeRequest:(NSString *)reader result:(id)result {
    AVAssetResourceLoadingRequest *request = _requests[reader];
    if (request.isCancelled || request.isFinished) {
        [self finish:reader error:nil];
        return nil;
    }
    if ([result isKindOfClass:FlutterError.class]) {
        [self finish:reader error:((FlutterError *)result).message ?: @"Cache read failed"];
        return nil;
    }
    return request;
}

- (void)read:(NSString *)reader until:(long long)end exact:(BOOL)exact {
    __weak MinstrelCacheLoader *weakSelf = self;
    [_channel invokeMethod:@"read" arguments:reader result:^(id result) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MinstrelCacheLoader *loader = weakSelf;
            AVAssetResourceLoadingRequest *request = [loader activeRequest:reader result:result];
            if (!request) return;
            AVAssetResourceLoadingDataRequest *data = request.dataRequest;
            long long remaining = end - data.currentOffset;
            if (!result) {
                [loader finish:reader error:exact ? @"Incomplete cache read" : nil];
                return;
            }
            NSData *bytes = [result isKindOfClass:FlutterStandardTypedData.class] ? ((FlutterStandardTypedData *)result).data : nil;
            if (!bytes.length || remaining <= 0 || bytes.length > (uint64_t)remaining) {
                [loader finish:reader error:@"Invalid cache data"];
                return;
            }
            [data respondWithData:bytes];
            if (data.currentOffset == end || request.isCancelled) {
                [loader finish:reader error:nil];
            } else {
                [loader read:reader until:end exact:exact];
            }
        });
    }];
}

- (void)opened:(NSString *)reader result:(id)result end:(NSNumber *)end metadataOnly:(BOOL)metadataOnly {
    AVAssetResourceLoadingRequest *request = [self activeRequest:reader result:result];
    if (!request) return;
    NSDictionary *info = [result isKindOfClass:NSDictionary.class] ? result : nil;
    NSNumber *offset = info[@"offset"];
    NSNumber *length = info[@"length"] == NSNull.null ? nil : info[@"length"];
    NSNumber *count = info[@"count"] == NSNull.null ? nil : info[@"count"];
    NSString *type = info[@"type"];
    AVAssetResourceLoadingDataRequest *data = metadataOnly ? nil : request.dataRequest;
    long long start = data.currentOffset;
    if (![offset isKindOfClass:NSNumber.class] || offset.longLongValue != start ||
        (length && (![length isKindOfClass:NSNumber.class] || length.longLongValue < start)) ||
        (count && (![count isKindOfClass:NSNumber.class] || count.longLongValue < 0)) ||
        ![type isKindOfClass:NSString.class] || ![info[@"seekable"] isKindOfClass:NSNumber.class]) {
        [self finish:reader error:@"Invalid cache range"];
        return;
    }
    NSString *mime = [[type componentsSeparatedByString:@";"].firstObject.lowercaseString
                      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if ((_mime && ![_mime isEqualToString:mime]) || (_length && length && ![_length isEqualToNumber:length])) {
        [self finish:reader error:@"Audio representation changed"];
        return;
    }
    length = length ?: _length;
    long long limit = end ? end.longLongValue : LLONG_MAX;
    if (length) limit = MIN(limit, length.longLongValue);
    if (start > limit || (count && (count.longLongValue > limit - start ||
                                   (length && count.longLongValue != limit - start)))) {
        [self finish:reader error:@"Inconsistent cache length"];
        return;
    }
    _mime = mime;
    _length = length;
    if (count) limit = start + count.longLongValue;
    AVAssetResourceLoadingContentInformationRequest *content = request.contentInformationRequest;
    if (content) {
        content.contentType = audioType(mime);
        content.contentLength = _length ? _length.longLongValue : NSURLResponseUnknownLength;
        content.byteRangeAccessSupported = _length && [info[@"seekable"] boolValue];
    }
    if (!data || start == limit) {
        [self finish:reader error:nil];
    } else {
        [self read:reader until:limit exact:_length || count];
    }
}

- (BOOL)resourceLoader:(AVAssetResourceLoader *)loader shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)request {
    NSString *source = request.request.URL.lastPathComponent;
    if (!source.length) return NO;
    AVAssetResourceLoadingDataRequest *data = request.dataRequest;
    long long start = data.currentOffset;
    if (data.requestedOffset < 0 || start < data.requestedOffset) return NO;
    NSNumber *end = nil;
    if (data && !data.requestsAllDataToEndOfResource) {
        if (data.requestedLength < 0 || data.requestedLength > LLONG_MAX - data.requestedOffset) return NO;
        end = @(data.requestedOffset + data.requestedLength);
        if (start > end.longLongValue) return NO;
    }
    BOOL metadataOnly = !data || (end && start == end.longLongValue) || (_length && start >= _length.longLongValue);
    if (metadataOnly) {
        if (!request.contentInformationRequest) {
            [request finishLoading];
            return YES;
        }
        start = 0;
        end = nil;
    }
    NSString *reader = NSUUID.UUID.UUIDString;
    _requests[reader] = request;
    NSDictionary *arguments = @{@"source": source, @"reader": reader,
                                @"start": @(start), @"end": end ?: (id)NSNull.null};
    __weak MinstrelCacheLoader *weakSelf = self;
    [_channel invokeMethod:@"open" arguments:arguments result:^(id result) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf opened:reader result:result end:end metadataOnly:metadataOnly];
        });
    }];
    return YES;
}

@end
