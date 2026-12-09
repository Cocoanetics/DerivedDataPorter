#import "Circle.h"

@implementation Circle

- (instancetype)initWithRadius:(double)radius {
    self = [super initWithName:@"circle"];
    if (self) {
        _radius = radius;
    }
    return self;
}

// M_PI comes from math.h, which only the prefix header includes.
- (double)area {
    return M_PI * self.radius * self.radius;
}

@end
