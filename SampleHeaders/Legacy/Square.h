#import "Shape.h"

NS_ASSUME_NONNULL_BEGIN

@interface Square : Shape

@property (nonatomic, readonly) double side;

- (instancetype)initWithSide:(double)side;

@end

NS_ASSUME_NONNULL_END
