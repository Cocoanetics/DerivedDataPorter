#import <Foundation/Foundation.h>

@class Shape;

NS_ASSUME_NONNULL_BEGIN

/// Adds up areas. Its implementation is Objective-C++.
@interface Tally : NSObject

@property (nonatomic, readonly) NSUInteger count;

- (void)add:(Shape *)shape;
- (double)total;

@end

NS_ASSUME_NONNULL_END
