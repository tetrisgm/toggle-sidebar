#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
@interface SidebarVirtualDisplay : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height;
@end
