#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^FMALogEventCallback)(NSString *process,
                                    NSString * _Nullable subsystem,
                                    NSString * _Nullable category,
                                    NSString * _Nullable message,
                                    NSDate * _Nullable timestamp);

typedef void (^FMAStreamStatusCallback)(BOOL active, NSString * _Nullable errorMessage);

/// Called for every event delivered for a watched process, before the relevance filter, with
/// whether the filter will pass it. Used by the calibration capture. Not called for the daemon's
/// own process lines.
typedef void (^FMARawLogEventCallback)(NSString *process,
                                       NSString * _Nullable subsystem,
                                       NSString * _Nullable category,
                                       NSString * _Nullable message,
                                       NSDate * _Nullable timestamp,
                                       BOOL relevant);

@interface FMALiveLogStream : NSObject

/// Optional: receives every delivered event of a watched process (see FMARawLogEventCallback).
@property (nonatomic, copy, nullable) FMARawLogEventCallback rawEventCallback;

/// YES once the current stream has delivered at least one event. A stream that activated but
/// never delivers anything is not considered active.
@property (nonatomic, assign, readonly) BOOL isActive;
/// Number of events received through the live stream since it was (re)started.
@property (nonatomic, assign, readonly) uint64_t receivedEventCount;
/// Number of events the system reported as dropped since it was (re)started.
@property (nonatomic, assign, readonly) uint64_t droppedEventCount;

- (instancetype)initWithIncludeDebugLogs:(BOOL)includeDebugLogs
                           eventCallback:(FMALogEventCallback)eventCallback
                          statusCallback:(nullable FMAStreamStatusCallback)statusCallback;

- (void)start;
- (void)stop;
- (void)restartWithIncludeDebugLogs:(BOOL)includeDebugLogs;

/// Processes the live stream subscribes to. apsd, locationd, the Find My app and runningboardd
/// are deliberately absent: real-device measurements showed apsd/locationd delivered thousands
/// of lines with no relevant content, the Find My app lifecycle is covered by SpringBoard, and
/// runningboardd's Find My lines are assertion/socket bookkeeping. SpringBoard itself is further
/// narrowed to its com.apple.FrontBoard subsystem (see +streamPredicateForProcessName:).
/// Exposed for unit tests.
+ (NSArray<NSString *> *)watchedProcessNames;

/// Builds the server-side stream predicate for the watched processes plus the daemon itself.
/// SpringBoard is restricted to the com.apple.FrontBoard subsystem server-side; every other
/// watched process is process-only. Exposed for unit tests (evaluate against an NSDictionary
/// with "process" and "subsystem" keys).
+ (NSPredicate *)streamPredicateForProcessName:(NSString *)selfName;

/// Stream-level relevance filter: whether an event from `process` whose composed message is
/// `message` should reach the daemon. The per-process message conditions live here instead of
/// in the stream predicate, because diagnosticd's server-side filter cannot match message text.
/// Exposed for unit tests.
+ (BOOL)isRelevantEventProcess:(NSString *)process message:(nullable NSString *)message;

@end

NS_ASSUME_NONNULL_END
