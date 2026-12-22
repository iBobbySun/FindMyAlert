#import <Foundation/Foundation.h>
#import "DetectionEngine.h"

NS_ASSUME_NONNULL_BEGIN

@interface FMANotifier : NSObject

+ (NSDictionary *)deliverNotificationWithTitle:(NSString *)title
                                      subtitle:(NSString *)subtitle
                                          body:(NSString *)body
                                        config:(FMAConfig *)config;

+ (NSDictionary *)deliverNotificationWithTitle:(NSString *)title
                                      subtitle:(NSString *)subtitle
                                          body:(NSString *)body
                                        config:(FMAConfig *)config
                           suppressSystemAlert:(BOOL)suppressSystemAlert;

/// Presents the CFUserNotification fallback alert synchronously until dismissed or timed out.
+ (void)showSystemAlertFallbackSyncTitle:(NSString *)title body:(NSString *)body;

/// Truncates a string to at most `maxLength` UTF-16 code units without splitting surrogate pairs
/// or composed character sequences, appending "…" when truncated.
+ (NSString *)truncateString:(nullable NSString *)message maxLength:(NSUInteger)maxLength;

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

/// Drops any buffered raw log lines without writing them to disk.
+ (void)discardRawLogBuffer;

/// Discards buffered raw log lines and truncates raw.jsonl on disk.
+ (void)clearRawLogsOnDisk;

+ (void)trimRawLogsIfNeeded;
+ (void)trimEventsIfNeeded;
+ (void)trimDaemonLogIfNeeded;

/// Reads the captureUntil timestamp from the header line of a capture.jsonl file (0 if unavailable).
+ (NSTimeInterval)readCaptureUntilFromFile:(NSString *)path;

/// Testing hooks: redirect file I/O away from the production state directory and shorten the
/// raw-log flush timer interval. Pass nil / <= 0 to restore production defaults.
+ (void)setStateDirectoryOverride:(nullable NSString *)directory;
+ (void)setRawLogFlushIntervalForTesting:(NSTimeInterval)interval;

@end

NS_ASSUME_NONNULL_END
