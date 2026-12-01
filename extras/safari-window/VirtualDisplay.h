#import <ApplicationServices/ApplicationServices.h>
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *window);
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
// CoreGraphics window-relative coordinates for process-targeted events.
extern void CGEventSetWindowLocation(CGEventRef event, CGPoint point);
@interface SidebarVirtualDisplay : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
- (BOOL)resizeToWidth:(unsigned int)width height:(unsigned int)height;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height;
@end
// Reveal an existing window when Accessibility omits windows on inactive Spaces.
extern void RevealSpaceForWindow(CGWindowID window);
// Returns YES for a visible, undersized pinned window on its own virtual display.
extern BOOL RestorePinnedSpace(CGWindowID window, CGDirectDisplayID displayID);

#import <CoreVideo/CoreVideo.h>
@interface SidebarDisplayCapture : NSObject
- (instancetype)initWithDisplay:(CGDirectDisplayID)display width:(size_t)width height:(size_t)height queue:(dispatch_queue_t)queue frame:(void (^)(CVPixelBufferRef))frame;
- (void)stop;
@end
