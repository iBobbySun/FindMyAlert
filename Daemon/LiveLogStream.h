#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^FMALogEventCallback)(NSString *process,
                                    NSString * _Nullable subsystem,
                                    NSString * _Nullable category,
                                    NSString * _Nullable message,
                                    NSDate * _Nullable timestamp);

typedef void (^FMAStreamStatusCallback)(BOOL active, NSString * _Nullable errorMessage);

@interface FMALiveLogStream : NSObject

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

/// Stream-level relevance filter: whether an event from `process` whose composed message is
/// `message` should reach the daemon. The per-process message conditions live here instead of
/// in the stream predicate, because diagnosticd's server-side filter cannot match message text.
/// Exposed for unit tests.
+ (BOOL)isRelevantEventProcess:(NSString *)process message:(nullable NSString *)message;

@end

NS_ASSUME_NONNULL_END
