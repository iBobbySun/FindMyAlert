#import <Foundation/Foundation.h>
#import "DetectionEngine.h"

NS_ASSUME_NONNULL_BEGIN

@interface FMANotifier : NSObject

+ (NSDictionary *)deliverNotificationWithTitle:(NSString *)title
                                      subtitle:(NSString *)subtitle
                                          body:(NSString *)body
                                        config:(FMAConfig *)config;

+ (void)postDarwinNotification:(NSString *)name;

+ (void)appendEventRecord:(FMADetectionResult *)result
           deliveredTitle:(NSString *)title
        deliveredSubtitle:(NSString *)subtitle
            deliveredBody:(NSString *)body
           deliveryResult:(NSDictionary *)deliveryResult;

+ (void)appendRawLogProcess:(NSString *)process
                  subsystem:(nullable NSString *)subsystem
                   category:(nullable NSString *)category
                    message:(nullable NSString *)message
                  timestamp:(nullable NSDate *)timestamp;

/// Writes buffered raw log lines to disk. Called by the periodic maintenance, before trimming,
/// and on shutdown.
+ (void)flushRawLogs;

+ (void)trimRawLogsIfNeeded;
+ (void)trimEventsIfNeeded;
+ (void)trimDaemonLogIfNeeded;

@end

NS_ASSUME_NONNULL_END
