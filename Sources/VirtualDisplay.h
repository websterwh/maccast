#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
@interface MCDisplay : NSObject
@property(readonly) CGDirectDisplayID displayID;
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height;
@end
