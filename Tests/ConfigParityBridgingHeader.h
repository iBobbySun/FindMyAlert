#import <Foundation/Foundation.h>
#import "../Shared/FMAConstants.h"
#import "../Daemon/DetectionEngine.h"

// Test stub for AlertConfig.save(notifyDaemon:) referenced by SharedConfig.swift.
static inline void fmaPostDarwinNotification(NSString *name) {
    (void)name;
}
