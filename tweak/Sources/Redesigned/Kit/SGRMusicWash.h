#import <UIKit/UIKit.h>
@interface SGRMusicWash : NSObject
@property(nonatomic) BOOL moving;
@property(nonatomic) BOOL hidden;
+ (void)prewarm;
- (instancetype)initWithLayer:(CALayer *)host;
- (void)update:(NSArray<UIColor *> *)colors animated:(BOOL)animated;
- (void)resize:(CGRect)bounds;
- (void)draw;
@end
