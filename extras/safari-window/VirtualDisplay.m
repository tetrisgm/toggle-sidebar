#import "VirtualDisplay.h"
// CoreGraphics has no public virtual-display API. These runtime declarations
// follow the interfaces used by Chromium's virtual display tests:
// https://chromium.googlesource.com/chromium/src/+/HEAD/ui/display/mac/test/virtual_display_util_mac.mm
@interface CGVirtualDisplayDescriptor : NSObject
@property unsigned int vendorID, productID, serialNum, serialNumber;
@property(copy) NSString *name;
@property CGSize sizeInMillimeters;
@property unsigned int maxPixelsWide, maxPixelsHigh;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(strong) dispatch_queue_t queue;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(copy) NSArray *modes;
@property unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
@property(readonly) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end
@implementation SidebarVirtualDisplay {
    CGVirtualDisplay *_display;
}
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height {
    if (!(self = [super init])) return nil;
    if (!NSClassFromString(@"CGVirtualDisplay")) return nil;
    CGVirtualDisplayDescriptor *d = [CGVirtualDisplayDescriptor new];
    d.name = @"Safari Window";
    d.vendorID = 0x5A1C;
    d.productID = 1;
    d.serialNum = d.serialNumber = arc4random_uniform(0x7ffffffe) + 1;
    d.maxPixelsWide = 8192;
    d.maxPixelsHigh = 8192;
    d.sizeInMillimeters = CGSizeMake(width * 25.4 / 110, height * 25.4 / 110);
    d.redPrimary = CGPointMake(0.64, 0.33);
    d.greenPrimary = CGPointMake(0.30, 0.60);
    d.bluePrimary = CGPointMake(0.15, 0.06);
    d.whitePoint = CGPointMake(0.3127, 0.3290);
    d.queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    _display = [[CGVirtualDisplay alloc] initWithDescriptor:d];
    if (!_display) return nil;
    if (![self resizeToWidth:width height:height]) return nil;
    return self;
}
- (BOOL)resizeToWidth:(unsigned int)width height:(unsigned int)height {
    if (width < 320 || height < 240 || width > 4096 || height > 4096) return NO;
    CGVirtualDisplaySettings *settings = [CGVirtualDisplaySettings new];
    settings.hiDPI = 1;
    settings.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:width height:height refreshRate:60]];
    return [_display applySettings:settings];
}
- (CGDirectDisplayID)displayID { return _display.displayID; }
@end

extern int CGSMainConnectionID(void);
extern CFArrayRef CGSCopySpacesForWindows(int connection, int mask, CFArrayRef windows);
extern CFArrayRef CGSCopyManagedDisplaySpaces(int connection);
extern int CGSManagedDisplaySetCurrentSpace(int connection, CFStringRef display, uint64_t space);

static void RevealWindowSpace(CGWindowID window, NSString *displayIdentifier) {
    int connection = CGSMainConnectionID();
    NSArray *spaces = CFBridgingRelease(CGSCopySpacesForWindows(connection, 7, (__bridge CFArrayRef)@[@(window)]));
    if (spaces.count != 1) return;
    NSNumber *target = spaces.firstObject;
    NSArray *displays = CFBridgingRelease(CGSCopyManagedDisplaySpaces(connection));
    for (NSDictionary *display in displays) {
        if (displayIdentifier && [displayIdentifier caseInsensitiveCompare:display[@"Display Identifier"]] != NSOrderedSame) continue;
        if ([[display[@"Spaces"] valueForKey:@"id64"] containsObject:target] &&
            ![display[@"Current Space"][@"id64"] isEqual:target]) {
            CGSManagedDisplaySetCurrentSpace(connection, (__bridge CFStringRef)display[@"Display Identifier"], target.unsignedLongLongValue);
            return;
        }
    }
}

void RevealSpaceForWindow(CGWindowID window) {
    RevealWindowSpace(window, nil);
}

BOOL RestorePinnedSpace(CGWindowID window, CGDirectDisplayID displayID) {
    NSArray *rows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, window));
    NSDictionary *info = rows.firstObject;
    CGRect frame;
    if (!info || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(NSString *)kCGWindowBounds], &frame)) return NO;
    CGRect screen = CGDisplayBounds(displayID);
    if ([info[(NSString *)kCGWindowIsOnscreen] boolValue]) {
        return CGRectContainsPoint(screen, CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame))) &&
               !CGRectContainsRect(CGRectInset(frame, -4, -4), screen);
    }
    if (!CGRectEqualToRect(frame, screen)) return NO;
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(displayID);
    if (!uuid) return NO;
    NSString *identifier = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
    CFRelease(uuid);
    if (identifier) RevealWindowSpace(window, identifier);
    return NO;
}

#import <dlfcn.h>
// New SDKs omit the display-stream entry points. Use them only on systems
// which still provide this video-only fallback.
@implementation SidebarDisplayCapture {
    CGDisplayStreamRef _stream;
    CGError (*_stopStream)(CGDisplayStreamRef);
}
- (instancetype)initWithDisplay:(CGDirectDisplayID)display width:(size_t)width height:(size_t)height queue:(dispatch_queue_t)queue frame:(void (^)(CVPixelBufferRef))frame {
    if (!(self = [super init])) return nil;
    CGDisplayStreamRef (*create)(CGDirectDisplayID, size_t, size_t, int32_t, CFDictionaryRef, dispatch_queue_t, CGDisplayStreamFrameAvailableHandler) = dlsym(RTLD_DEFAULT, "CGDisplayStreamCreateWithDispatchQueue");
    CGError (*start)(CGDisplayStreamRef) = dlsym(RTLD_DEFAULT, "CGDisplayStreamStart");
    _stopStream = dlsym(RTLD_DEFAULT, "CGDisplayStreamStop");
    if (!create || !start || !_stopStream) return nil;
    _stream = create(display, width, height, kCVPixelFormatType_32BGRA, NULL, queue, ^(CGDisplayStreamFrameStatus status, uint64_t time, IOSurfaceRef surface, CGDisplayStreamUpdateRef update) {
        if (status != kCGDisplayStreamFrameStatusFrameComplete || !surface) return;
        CVPixelBufferRef pixel = NULL;
        if (CVPixelBufferCreateWithIOSurface(NULL, surface, NULL, &pixel) == kCVReturnSuccess) {
            frame(pixel);
            CVPixelBufferRelease(pixel);
        }
    });
    if (!_stream || start(_stream) != kCGErrorSuccess) return nil;
    return self;
}
- (void)stop {
    if (_stream) {
        _stopStream(_stream);
        CFRelease(_stream);
        _stream = NULL;
    }
}
- (void)dealloc { [self stop]; }
@end
