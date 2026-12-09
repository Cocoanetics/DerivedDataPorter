#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Something with a name and an area.
@interface Shape : NSObject

@property (nonatomic, copy, readonly) NSString *name;

- (instancetype)initWithName:(NSString *)name NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (double)area;
- (BOOL)isEmpty;
- (NSString *)summary;

@end

NS_ASSUME_NONNULL_END
