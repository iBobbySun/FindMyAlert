#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

int fmaSpawnRoot(NSString *path, NSArray<NSString *> *args, NSString * _Nullable * _Nullable stdOut, NSString * _Nullable * _Nullable stdErr);
void fmaPostDarwinNotification(NSString *name);
void fmaRegisterDarwinNotificationObserver(void *observer,
                                           NSString *name,
                                           void (*callback)(CFNotificationCenterRef center,
                                                            void *observer,
                                                            CFNotificationName name,
                                                            const void *object,
                                                            CFDictionaryRef userInfo));

NS_ASSUME_NONNULL_END
