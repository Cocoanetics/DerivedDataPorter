#import "Square.h"

@implementation Square

- (instancetype)initWithSide:(double)side {
    self = [super initWithName:@"square"];
    if (self) {
        _side = side;
    }
    return self;
}

- (double)area {
    return self.side * self.side;
}

@end
