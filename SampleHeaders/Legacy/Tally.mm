#import "Tally.h"
#import "Shape.h"

#include <numeric>
#include <vector>

@implementation Tally {
    std::vector<double> _areas;
}

- (void)add:(Shape *)shape {
    _areas.push_back([shape area]);
}

- (double)total {
    return std::accumulate(_areas.begin(), _areas.end(), 0.0);
}

- (NSUInteger)count {
    return _areas.size();
}

@end
