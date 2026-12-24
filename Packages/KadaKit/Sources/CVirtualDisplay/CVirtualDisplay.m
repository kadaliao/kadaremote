#import "CVirtualDisplay.h"
#if TARGET_OS_OSX

// CoreGraphics' virtual display classes are private; looked up by name so a
// future macOS without them degrades to "not available" instead of a crash.
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(CGFloat)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) unsigned int hiDPI;
@property(nonatomic, strong) NSArray *modes;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) NSString *name;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) CGPoint redPrimary;
@property(nonatomic) CGPoint greenPrimary;
@property(nonatomic) CGPoint bluePrimary;
@property(nonatomic) CGPoint whitePoint;
@end

@interface CGVirtualDisplay : NSObject
@property(nonatomic, readonly) unsigned int displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation KDVirtualDisplay {
    CGVirtualDisplay *_display;
}

- (nullable instancetype)initWithName:(NSString *)name maxWidth:(uint32_t)maxWidth maxHeight:(uint32_t)maxHeight {
    if (!(self = [super init])) return nil;
    Class descClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    if (!descClass || !displayClass) return nil;
    CGVirtualDisplayDescriptor *d = [descClass new];
    d.queue = dispatch_queue_create("kada.virtual-display", DISPATCH_QUEUE_SERIAL);
    d.name = name;
    d.maxPixelsWide = maxWidth;
    d.maxPixelsHigh = maxHeight;
    // ~220 ppi, so macOS treats it as a Retina panel.
    d.sizeInMillimeters = CGSizeMake(maxWidth / 220.0 * 25.4, maxHeight / 220.0 * 25.4);
    d.vendorID = 0x4b44;
    d.productID = 0x5231;
    d.serialNum = 1;
    d.redPrimary = CGPointMake(0.640, 0.330);
    d.greenPrimary = CGPointMake(0.300, 0.600);
    d.bluePrimary = CGPointMake(0.150, 0.060);
    d.whitePoint = CGPointMake(0.3127, 0.3290);
    _display = [[displayClass alloc] initWithDescriptor:d];
    return _display ? self : nil;
}

- (CGDirectDisplayID)displayID { return _display.displayID; }

- (BOOL)applyWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate {
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    if (!settingsClass || !modeClass) return NO;
    CGVirtualDisplaySettings *s = [settingsClass new];
    s.hiDPI = 1;
    s.modes = @[ [[modeClass alloc] initWithWidth:width height:height refreshRate:refreshRate] ];
    return [_display applySettings:s];
}

@end
#endif
