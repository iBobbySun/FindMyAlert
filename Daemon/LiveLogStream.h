#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^FMALogEventCallback)(NSString *process,
                                    NSString * _Nullable subsystem,
                                    NSString * _Nullable category,
                                    NSString * _Nullable message,
                                    NSDate * _Nullable timestamp);

typedef void (^FMAStreamStatusCallback)(BOOL active, NSString * _Nullable errorMessage);

@interface FMALiveLogStream : NSObject

@property (nonatomic, assign, readonly) BOOL isActive;

- (instancetype)initWithIncludeDebugLogs:(BOOL)includeDebugLogs
                           eventCallback:(FMALogEventCallback)eventCallback
                          statusCallback:(nullable FMAStreamStatusCallback)statusCallback;

- (void)start;
- (void)stop;
- (void)restartWithIncludeDebugLogs:(BOOL)includeDebugLogs;

@end

NS_ASSUME_NONNULL_END
