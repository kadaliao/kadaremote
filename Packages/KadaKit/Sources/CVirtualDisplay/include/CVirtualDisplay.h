#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A software display. It disappears when the object is released.
@interface KDVirtualDisplay : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
/// `width`/`height` are the points it is first used with, which decide how large a panel it
/// claims to be. `maxWidth`/`maxHeight` are the largest pixel size later calls to
/// `applyWidth:height:refreshRate:` may ask for. nil when the OS refuses.
- (nullable instancetype)initWithName:(NSString *)name
                                width:(uint32_t)width
                               height:(uint32_t)height
                             maxWidth:(uint32_t)maxWidth
                            maxHeight:(uint32_t)maxHeight;
/// Point size of a 2x (HiDPI) mode.
- (BOOL)applyWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

NS_ASSUME_NONNULL_END
#endif
