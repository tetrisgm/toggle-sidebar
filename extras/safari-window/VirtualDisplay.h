#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
@interface SidebarVirtualDisplay : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
- (BOOL)resizeToWidth:(unsigned int)width height:(unsigned int)height;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height;
@end
