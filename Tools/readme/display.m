// display <width> <height>: a virtual 2x display of that many points, for pictures and clips at the density
// readers' screens have. It lasts as long as this process and is the main display while it does, so new
// windows open on it; the displays and their windows are back as they were when it ends.
// It is covered by a plain backdrop above the wallpaper, light until SIGUSR1 and dark until SIGUSR2: a
// window's glass is tinted by what is behind it, and a wallpaper that moves tints every clip differently.
//   clang -fobjc-arc -framework AppKit display.m -o display
// CGVirtualDisplay is in CoreGraphics but in no header: a tool for this machine, never in the app.
#import <AppKit/AppKit.h>
@interface CGVirtualDisplayDescriptor : NSObject
@property(strong) dispatch_queue_t queue; @property(copy) NSString *name;
@property uint32_t maxPixelsWide, maxPixelsHigh, productID, vendorID, serialNum;
@property CGSize sizeInMillimeters; @property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(copy) void (^terminationHandler)(id, id);
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)w height:(uint32_t)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property uint32_t hiDPI; @property(copy) NSArray *modes;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property(readonly) uint32_t displayID;
@end
int main(int c, char **v) { @autoreleasepool {
  uint32_t w = atoi(v[1]), h = atoi(v[2]);
  CGVirtualDisplayDescriptor *d = [CGVirtualDisplayDescriptor new];
  d.queue = dispatch_get_main_queue(); d.name = @"Recording"; d.maxPixelsWide = w*2; d.maxPixelsHigh = h*2;
  d.sizeInMillimeters = CGSizeMake(w*2*25.4/220, h*2*25.4/220); d.productID = 0x1234; d.vendorID = 0x3456; d.serialNum = 1;
  d.redPrimary = CGPointMake(0.64,0.33); d.greenPrimary = CGPointMake(0.30,0.60); d.bluePrimary = CGPointMake(0.15,0.06); d.whitePoint = CGPointMake(0.3127,0.3290);
  CGVirtualDisplay *vd = [[CGVirtualDisplay alloc] initWithDescriptor:d];
  CGVirtualDisplaySettings *s = [CGVirtualDisplaySettings new]; s.hiDPI = 1;
  s.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:w height:h refreshRate:60]];
  BOOL ok = [vd applySettings:s];
  sleep(1);
  CGRect b = CGDisplayBounds(vd.displayID); CGDisplayModeRef m = CGDisplayCopyDisplayMode(vd.displayID);
  printf("ok=%d id=%u bounds=%.0f,%.0f %.0fx%.0f pixels=%zux%zu main=%d\n", ok, vd.displayID, b.origin.x,b.origin.y,b.size.width,b.size.height, m?CGDisplayModeGetPixelWidth(m):0, m?CGDisplayModeGetPixelHeight(m):0, CGDisplayIsMain(vd.displayID)); fflush(stdout);
  [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  NSWindow *back = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
  back.level = CGWindowLevelForKey(kCGDesktopWindowLevelKey) + 1; back.ignoresMouseEvents = YES;
  back.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary;
  back.backgroundColor = [NSColor colorWithSRGBRed:0.90 green:0.92 blue:0.94 alpha:1];
  [back orderFrontRegardless];
  NSMutableArray *sources = [NSMutableArray array];
  for (NSNumber *n in @[@SIGUSR1, @SIGUSR2]) {
    signal(n.intValue, SIG_IGN);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, n.intValue, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(src, ^{
      back.backgroundColor = n.intValue == SIGUSR1 ? [NSColor colorWithSRGBRed:0.90 green:0.92 blue:0.94 alpha:1] : [NSColor colorWithSRGBRed:0.16 green:0.17 blue:0.19 alpha:1];
    });
    dispatch_resume(src); [sources addObject:src];
  }
  signal(SIGTERM, exit); [NSApp run];
} }
