#import "TSUtil.h"
#import <CoreFoundation/CoreFoundation.h>
#import <errno.h>
#import <fcntl.h>
#import <poll.h>
#import <signal.h>
#import <spawn.h>
#import <string.h>
#import <sys/wait.h>
#import <unistd.h>

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, uid_t);

// Must exceed the worst-case RootHelper workflow (serial launchctl calls + 6 s stop grace +
// launchd start poll) so the App does not SIGKILL the helper mid-operation.
static const NSTimeInterval kFMASpawnTimeoutSeconds = 30.0;

int fmaSpawnRoot(NSString *path, NSArray<NSString *> *args, NSString * _Nullable * _Nullable stdOut, NSString * _Nullable * _Nullable stdErr) {
    NSMutableArray<NSString *> *argsM = args ? [args mutableCopy] : [NSMutableArray array];
    [argsM insertObject:path.lastPathComponent atIndex:0];

    NSUInteger argCount = argsM.count;
    char **argsC = (char **)malloc((argCount + 1) * sizeof(char *));
    if (!argsC) return ENOMEM;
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
        if (pipe(outErr) == 0) {
            posix_spawn_file_actions_adddup2(&action, outErr[1], STDERR_FILENO);
            posix_spawn_file_actions_addclose(&action, outErr[0]);
            posix_spawn_file_actions_addclose(&action, outErr[1]);
        }
    }

    int out[2] = {-1, -1};
    if (stdOut) {
        if (pipe(out) == 0) {
            posix_spawn_file_actions_adddup2(&action, out[1], STDOUT_FILENO);
            posix_spawn_file_actions_addclose(&action, out[0]);
            posix_spawn_file_actions_addclose(&action, out[1]);
        }
    }

    pid_t task_pid = 0;
    int spawnError = posix_spawn(&task_pid, path.UTF8String, &action, &attr, (char * const *)argsC, NULL);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&action);
    for (NSUInteger i = 0; i < argCount; i++) {
        free(argsC[i]);
    }
    free(argsC);

    if (out[1] >= 0) close(out[1]);
    if (outErr[1] >= 0) close(outErr[1]);

    if (spawnError != 0) {
        if (out[0] >= 0) close(out[0]);
        if (outErr[0] >= 0) close(outErr[0]);
        return spawnError;
    }

    if (out[0] >= 0) {
        fcntl(out[0], F_SETFL, fcntl(out[0], F_GETFL, 0) | O_NONBLOCK);
    }
    if (outErr[0] >= 0) {
        fcntl(outErr[0], F_SETFL, fcntl(outErr[0], F_GETFL, 0) | O_NONBLOCK);
    }

    NSMutableData *outData = [NSMutableData data];
    NSMutableData *errData = [NSMutableData data];
    BOOL outOpen = (out[0] >= 0);
    BOOL errOpen = (outErr[0] >= 0);
    BOOL timedOut = NO;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:kFMASpawnTimeoutSeconds];
    uint8_t tmp[4096];

    if (outOpen || errOpen) {
        while (outOpen || errOpen) {
            NSTimeInterval remaining = [deadline timeIntervalSinceNow];
            if (remaining <= 0) {
                timedOut = YES;
                break;
            }
            struct pollfd fds[2];
            nfds_t nfds = 0;
            int outIdx = -1;
            int errIdx = -1;
            if (outOpen) {
                outIdx = (int)nfds;
                fds[nfds].fd = out[0];
                fds[nfds].events = POLLIN;
                fds[nfds].revents = 0;
                nfds++;
            }
            if (errOpen) {
                errIdx = (int)nfds;
                fds[nfds].fd = outErr[0];
                fds[nfds].events = POLLIN;
                fds[nfds].revents = 0;
                nfds++;
            }
            int timeoutMs = (int)MIN(200.0, remaining * 1000.0);
            if (timeoutMs < 1) timeoutMs = 1;
            int pr = poll(fds, nfds, timeoutMs);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (pr == 0) continue;

            if (outIdx >= 0 && (fds[outIdx].revents & (POLLIN | POLLHUP | POLLERR))) {
                while (1) {
                    ssize_t n = read(out[0], tmp, sizeof(tmp));
                    if (n > 0) {
                        [outData appendBytes:tmp length:(NSUInteger)n];
                    } else if (n == 0) {
                        outOpen = NO;
                        break;
                    } else {
                        if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                        if (errno == EINTR) continue;
                        outOpen = NO;
                        break;
                    }
                }
            }
            if (errIdx >= 0 && (fds[errIdx].revents & (POLLIN | POLLHUP | POLLERR))) {
                while (1) {
                    ssize_t n = read(outErr[0], tmp, sizeof(tmp));
                    if (n > 0) {
                        [errData appendBytes:tmp length:(NSUInteger)n];
                    } else if (n == 0) {
                        errOpen = NO;
                        break;
                    } else {
                        if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                        if (errno == EINTR) continue;
                        errOpen = NO;
                        break;
                    }
                }
            }
        }
    }

    if (out[0] >= 0) close(out[0]);
    if (outErr[0] >= 0) close(outErr[0]);

    int status = 0;
    if (timedOut) {
        kill(task_pid, SIGKILL);
        while (waitpid(task_pid, &status, 0) == -1 && errno == EINTR) {}
    } else {
        while (1) {
            pid_t w = waitpid(task_pid, &status, WNOHANG);
            if (w == task_pid) break;
            if (w == -1 && errno != EINTR) break;
            if ([deadline timeIntervalSinceNow] <= 0) {
                timedOut = YES;
                kill(task_pid, SIGKILL);
                while (waitpid(task_pid, &status, 0) == -1 && errno == EINTR) {}
                break;
            }
            usleep(20000);
        }
    }

    if (timedOut) {
        NSString *msg = [NSString stringWithFormat:@"\n[timeout after %ds]", (int)kFMASpawnTimeoutSeconds];
        const char *cMsg = msg.UTF8String;
        if (cMsg) [errData appendBytes:cMsg length:strlen(cMsg)];
    }

    if (stdOut) {
        *stdOut = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding] ?: @"";
    }
    if (stdErr) {
        *stdErr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] ?: @"";
    }

    if (timedOut) return -2;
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
