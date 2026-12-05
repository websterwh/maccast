#import "VirtualDisplay.h"
@interface CGVirtualDisplayDescriptor : NSObject
@property NSUInteger maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@property(copy) NSString *name;
@property(strong) dispatch_queue_t queue;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(copy) NSArray *modes;
@property NSUInteger hiDPI;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(readonly) CGDirectDisplayID displayID;
@end
@implementation MCDisplay {
    CGVirtualDisplay *_display;
}
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height {
    if (!(self = [super init])) return nil;
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!descriptorClass || !displayClass || !modeClass || !settingsClass) return nil;
    CGVirtualDisplayDescriptor *d = [descriptorClass new];
    d.name = @"MacCast";
    d.maxPixelsWide = width; d.maxPixelsHigh = height;
    d.sizeInMillimeters = CGSizeMake(480,270);
    d.vendorID = 0x4d43; d.productID = 1; d.serialNum = 1;
    d.queue = dispatch_get_main_queue();
    _display = [[displayClass alloc] initWithDescriptor:d];
    CGVirtualDisplaySettings *s = [settingsClass new];
    s.hiDPI = 0;
    s.modes = @[[[modeClass alloc] initWithWidth:width height:height refreshRate:60]];
    if (!_display || ![_display applySettings:s]) return nil;
    return self;
}
- (CGDirectDisplayID)displayID { return _display.displayID; }
@end
