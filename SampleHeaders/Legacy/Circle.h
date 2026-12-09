#import "Shape.h"

NS_ASSUME_NONNULL_BEGIN

@interface Circle : Shape

@property (nonatomic, readonly) double radius;

- (instancetype)initWithRadius:(double)radius;

@end

NS_ASSUME_NONNULL_END
