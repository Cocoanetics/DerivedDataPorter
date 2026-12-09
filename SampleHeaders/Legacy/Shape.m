#import "Shape.h"

@implementation Shape

- (instancetype)initWithName:(NSString *)name {
    self = [super init];
    if (self) {
        _name = [name copy];
    }
    return self;
}

- (double)area {
    return 0;
}

// LEGACY_EPSILON comes from the prefix header.
- (BOOL)isEmpty {
    return [self area] < LEGACY_EPSILON;
}

- (NSString *)summary {
    return [NSString stringWithFormat:@"%@ %.2f", self.name, [self area]];
}

@end
