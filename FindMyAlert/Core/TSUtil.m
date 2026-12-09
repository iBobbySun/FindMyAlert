#import "TSUtil.h"
#import <CoreFoundation/CoreFoundation.h>
#import <spawn.h>
#import <sys/wait.h>

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, uid_t);

int fmaSpawnRoot(NSString *path, NSArray<NSString *> *args, NSString * _Nullable * _Nullable stdOut, NSString * _Nullable * _Nullable stdErr) {
    NSMutableArray<NSString *> *argsM = args ? [args mutableCopy] : [NSMutableArray array];
    [argsM insertObject:path.lastPathComponent atIndex:0];

    NSUInteger argCount = argsM.count;
    char **argsC = (char **)malloc((argCount + 1) * sizeof(char *));
    for (NSUInteger i = 0; i < argCount; i++) {
        argsC[i] = strdup([argsM[i] UTF8String]);
    }
    argsC[argCount] = NULL;

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);

    posix_spawn_file_actions_t action;
    posix_spawn_file_actions_init(&action);

    int outErr[2] = {-1, -1};
    if (stdErr) {
        pipe(outErr);
        posix_spawn_file_actions_adddup2(&action, outErr[1], STDERR_FILENO);
        posix_spawn_file_actions_addclose(&action, outErr[0]);
        posix_spawn_file_actions_addclose(&action, outErr[1]);
    }

    int out[2] = {-1, -1};
    if (stdOut) {
        pipe(out);
        posix_spawn_file_actions_adddup2(&action, out[1], STDOUT_FILENO);
        posix_spawn_file_actions_addclose(&action, out[0]);
        posix_spawn_file_actions_addclose(&action, out[1]);
    }

    pid_t task_pid = 0;
    int spawnError = posix_spawn(&task_pid, path.UTF8String, &action, &attr, (char * const *)argsC, NULL);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&action);
    for (NSUInteger i = 0; i < argCount; i++) {
        free(argsC[i]);
    }
    free(argsC);

    if (spawnError != 0) {
        if (stdOut) close(out[0]), close(out[1]);
        if (stdErr) close(outErr[0]), close(outErr[1]);
        return spawnError;
    }

    if (stdOut) close(out[1]);
    if (stdErr) close(outErr[1]);

    NSData *outData = nil;
    NSData *errData = nil;
    if (stdOut) {
        NSFileHandle *fh = [[NSFileHandle alloc] initWithFileDescriptor:out[0] closeOnDealloc:YES];
        outData = [fh readDataToEndOfFile];
    }
    if (stdErr) {
        NSFileHandle *fh = [[NSFileHandle alloc] initWithFileDescriptor:outErr[0] closeOnDealloc:YES];
        errData = [fh readDataToEndOfFile];
    }

    int status = 0;
    while (waitpid(task_pid, &status, 0) == -1 && errno == EINTR) {}

    if (stdOut) {
        *stdOut = [[NSString alloc] initWithData:(outData ?: [NSData data]) encoding:NSUTF8StringEncoding] ?: @"";
    }
    if (stdErr) {
        *stdErr = [[NSString alloc] initWithData:(errData ?: [NSData data]) encoding:NSUTF8StringEncoding] ?: @"";
    }

    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

void fmaPostDarwinNotification(NSString *name) {
    if (name.length == 0) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    if (!center) return;
    CFNotificationCenterPostNotification(center, (__bridge CFStringRef)name, NULL, NULL, true);
}

void fmaRegisterDarwinNotificationObserver(void *observer,
                                           NSString *name,
                                           void (*callback)(CFNotificationCenterRef center,
                                                            void *observer,
                                                            CFNotificationName name,
                                                            const void *object,
                                                            CFDictionaryRef userInfo)) {
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    if (!center || name.length == 0 || !callback) return;
    CFNotificationCenterAddObserver(center,
                                    observer,
                                    callback,
                                    (__bridge CFStringRef)name,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
