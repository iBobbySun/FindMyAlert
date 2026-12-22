#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <errno.h>
#import <fcntl.h>
#import <poll.h>
#import <pwd.h>
#import <signal.h>
#import <spawn.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/wait.h>
#import <unistd.h>

#ifndef POSIX_SPAWN_SETSID
#define POSIX_SPAWN_SETSID 0x0400
#endif

static NSString * const kFMAStateDir = @"/var/mobile/Library/Preferences/FindMyAlert";
static NSString * const kFMADaemonPidPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.pid";
static NSString * const kFMADaemonLogPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.log";
static NSString * const kFMAEventsPath = @"/var/mobile/Library/Preferences/FindMyAlert/events.jsonl";
static NSString * const kFMARawLogsPath = @"/var/mobile/Library/Preferences/FindMyAlert/raw.jsonl";
static NSString * const kFMADaemonStatusPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.status.json";
static NSString * const kFMADaemonLabel = @"com.findmyalert.daemon";
static NSString * const kFMADaemonExecName = @"FindMyAlertDaemon";
static NSString * const kFMADarwinClearRawLogs = @"com.findmyalert.app.clearRawLogs";

static const size_t kFMAMaxDaemonLogBytes = 512 * 1024;
static const size_t kFMADaemonLogKeepBytes = 64 * 1024;
// Keep each sync tool timeout well below the App's 30 s outer timeout (TSUtil.m) so serial
// launchctl calls plus the 6 s stop grace period fit inside the outer budget.
static const NSTimeInterval kFMASyncToolTimeoutSeconds = 6.0;
static const NSTimeInterval kFMATestNotifyTimeoutSeconds = 10.0;
// A graceful stop has to outlast the daemon's stateQueue, where a notification submission can
// block up to 2.5 s and further event blocks may already be queued behind it.
static const int kFMAStopGracePolls = 60; // 60 * 100 ms = 6 s

extern char **environ;

// Keep the state directory reachable for the app (mobile) and the root daemon only. The helper
// is one of the writers of this directory, so it applies the same ownership as the daemon.
static void FMAEnsureStateDir(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFMAStateDir]) {
        [fm createDirectoryAtPath:kFMAStateDir
      withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0700}
                            error:nil];
    }
    struct passwd *mobile = getpwnam("mobile");
    uid_t owner = mobile ? mobile->pw_uid : (uid_t)501;
    gid_t group = mobile ? mobile->pw_gid : (gid_t)501;
    if (chown(kFMAStateDir.UTF8String, owner, group) == 0) {
        chmod(kFMAStateDir.UTF8String, 0700);
        return;
    }
    fprintf(stderr, "FindMyAlertRootHelper: chown(%s, %u, %u) failed: %s\n",
            kFMAStateDir.UTF8String, (unsigned)owner, (unsigned)group, strerror(errno));
    chmod(kFMAStateDir.UTF8String, 0755);
}

static void FMAPrintJSON(NSDictionary *dict) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (data) {
        NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        printf("%s\n", s.UTF8String);
    }
}

static BOOL FMAIsProcessAlive(pid_t pid) {
    if (pid <= 1) return NO;
    return (kill(pid, 0) == 0 || errno == EPERM);
}

static int FMAGetMaxArgSize(void) {
    int maxArgSize = 4096;
    size_t sz = sizeof(maxArgSize);
    if (sysctl((int[]){ CTL_KERN, KERN_ARGMAX }, 2, &maxArgSize, &sz, NULL, 0) != 0 || maxArgSize <= (int)sizeof(int)) {
        return 4096;
    }
    return maxArgSize;
}

static NSString * _Nullable FMAProcessExecNameForPidWithBuffer(pid_t pid, char *buf, size_t maxArgSize) {
    if (pid <= 1 || !buf || maxArgSize <= sizeof(int)) return nil;
    size_t argLen = maxArgSize;

    NSString *execName = nil;
    if (sysctl((int[]){ CTL_KERN, KERN_PROCARGS2, pid }, 3, buf, &argLen, NULL, 0) == 0 && argLen > sizeof(int)) {
        const char *pathPtr = buf + sizeof(int);
        size_t maxLen = argLen - sizeof(int);
        size_t pathLen = strnlen(pathPtr, maxLen);
        if (pathLen > 0) {
            NSString *path = [[NSString alloc] initWithBytes:pathPtr length:pathLen encoding:NSUTF8StringEncoding];
            execName = path.lastPathComponent;
        }
    }
    return execName;
}

static NSString * _Nullable FMAProcessExecNameForPid(pid_t pid) {
    int maxArgSize = FMAGetMaxArgSize();
    if (maxArgSize <= (int)sizeof(int)) return nil;
    char *buf = malloc((size_t)maxArgSize);
    if (!buf) return nil;
    NSString *execName = FMAProcessExecNameForPidWithBuffer(pid, buf, (size_t)maxArgSize);
    free(buf);
    return execName;
}

static BOOL FMAIsProcessMatchingName(pid_t pid, NSString *execName) {
    if (!FMAIsProcessAlive(pid)) return NO;
    NSString *actual = FMAProcessExecNameForPid(pid);
    return (actual != nil && [actual isEqualToString:execName]);
}

static pid_t FMAReadDaemonPid(void) {
    NSString *content = [NSString stringWithContentsOfFile:kFMADaemonPidPath encoding:NSUTF8StringEncoding error:nil];
    if (!content) return -1;
    NSString *trimmed = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    int val = [trimmed intValue];
    return val > 1 ? (pid_t)val : -1;
}

static void FMAEnumerateMatchingProcesses(NSString *execName, void (^block)(pid_t pid)) {
    if (execName.length == 0) return;
    int mib[3] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL };
    size_t length = 0;
    if (sysctl(mib, 3, NULL, &length, NULL, 0) < 0 || length == 0) return;
    struct kinfo_proc *info = malloc(length);
    if (!info) return;
    if (sysctl(mib, 3, info, &length, NULL, 0) < 0) {
        free(info);
        return;
    }

    int maxArgSize = FMAGetMaxArgSize();
    char *argBuf = (maxArgSize > (int)sizeof(int)) ? malloc((size_t)maxArgSize) : NULL;
    const char *targetCStr = execName.UTF8String;
    size_t targetLen = targetCStr ? strlen(targetCStr) : 0;
    // BSD p_comm is truncated to MAXCOMLEN (16 bytes); pre-filter by prefix before invoking the
    // heavier KERN_PROCARGS2 sysctl for exact full-name confirmation.
    size_t maxCommLen = sizeof(info[0].kp_proc.p_comm) - 1;
    size_t commMatchLen = targetLen < maxCommLen ? targetLen : maxCommLen;

    int count = (int)(length / sizeof(struct kinfo_proc));
    for (int i = 0; i < count; i++) {
        pid_t pid = info[i].kp_proc.p_pid;
        if (pid <= 1) continue;
        if (commMatchLen > 0 && strncmp(info[i].kp_proc.p_comm, targetCStr, commMatchLen) != 0) {
            continue;
        }
        NSString *actual = argBuf
            ? FMAProcessExecNameForPidWithBuffer(pid, argBuf, (size_t)maxArgSize)
            : FMAProcessExecNameForPid(pid);
        if (actual != nil && [actual isEqualToString:execName]) {
            block(pid);
        }
    }
    free(argBuf);
    free(info);
}

static pid_t FMAFindRunningDaemonPid(void) {
    pid_t pid = FMAReadDaemonPid();
    if (pid > 1) {
        if (FMAIsProcessMatchingName(pid, kFMADaemonExecName)) {
            return pid;
        }
        // Remove stale PID file (process exited or PID reused by another executable)
        [[NSFileManager defaultManager] removeItemAtPath:kFMADaemonPidPath error:nil];
    }
    __block pid_t found = -1;
    FMAEnumerateMatchingProcesses(kFMADaemonExecName, ^(pid_t p) {
        if (found <= 0) found = p;
    });
    return found;
}

static int FMARunSyncToolWithTimeout(NSString *execPath, NSArray<NSString *> *args, NSTimeInterval timeoutSeconds, NSString * _Nullable * _Nullable stdOut, NSString * _Nullable * _Nullable stdErr) {
    NSMutableArray<NSString *> *argvM = [NSMutableArray arrayWithObject:execPath];
    if (args) {
        [argvM addObjectsFromArray:args];
    }
    char **cArgs = malloc((argvM.count + 1) * sizeof(char *));
    if (!cArgs) return ENOMEM;
    for (NSUInteger i = 0; i < argvM.count; i++) {
        cArgs[i] = strdup(argvM[i].UTF8String);
    }
    cArgs[argvM.count] = NULL;

    int outPipe[2] = {-1, -1};
    int errPipe[2] = {-1, -1};
    if (pipe(outPipe) != 0 || pipe(errPipe) != 0) {
        if (outPipe[0] >= 0) { close(outPipe[0]); close(outPipe[1]); }
        if (errPipe[0] >= 0) { close(errPipe[0]); close(errPipe[1]); }
        for (NSUInteger i = 0; i < argvM.count; i++) free(cArgs[i]);
        free(cArgs);
        return errno;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, outPipe[0]);
    posix_spawn_file_actions_addclose(&actions, outPipe[1]);
    posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, errPipe[0]);
    posix_spawn_file_actions_addclose(&actions, errPipe[1]);

    pid_t pid = 0;
    int err = posix_spawn(&pid, execPath.UTF8String, &actions, NULL, cArgs, environ);
    posix_spawn_file_actions_destroy(&actions);
    for (NSUInteger i = 0; i < argvM.count; i++) free(cArgs[i]);
    free(cArgs);

    close(outPipe[1]);
    close(errPipe[1]);

    if (err != 0) {
        close(outPipe[0]);
        close(errPipe[0]);
        return err;
    }

    fcntl(outPipe[0], F_SETFL, fcntl(outPipe[0], F_GETFL, 0) | O_NONBLOCK);
    fcntl(errPipe[0], F_SETFL, fcntl(errPipe[0], F_GETFL, 0) | O_NONBLOCK);

    NSMutableData *outBuf = [NSMutableData data];
    NSMutableData *errBuf = [NSMutableData data];
    BOOL outOpen = YES;
    BOOL errOpen = YES;
    BOOL timedOut = NO;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeoutSeconds];
    uint8_t tmp[4096];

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
            fds[nfds].fd = outPipe[0];
            fds[nfds].events = POLLIN;
            fds[nfds].revents = 0;
            nfds++;
        }
        if (errOpen) {
            errIdx = (int)nfds;
            fds[nfds].fd = errPipe[0];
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
                ssize_t n = read(outPipe[0], tmp, sizeof(tmp));
                if (n > 0) {
                    [outBuf appendBytes:tmp length:(NSUInteger)n];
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
                ssize_t n = read(errPipe[0], tmp, sizeof(tmp));
                if (n > 0) {
                    [errBuf appendBytes:tmp length:(NSUInteger)n];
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

    close(outPipe[0]);
    close(errPipe[0]);

    int status = 0;
    if (timedOut) {
        kill(pid, SIGKILL);
        while (waitpid(pid, &status, 0) == -1 && errno == EINTR) {}
    } else {
        // Bound waitpid after pipe EOF as well: a child that closes stdio without exiting must not
        // hang the helper indefinitely.
        while (1) {
            pid_t w = waitpid(pid, &status, WNOHANG);
            if (w == pid) break;
            if (w == -1 && errno != EINTR) break;
            if ([deadline timeIntervalSinceNow] <= 0) {
                timedOut = YES;
                kill(pid, SIGKILL);
                while (waitpid(pid, &status, 0) == -1 && errno == EINTR) {}
                break;
            }
            usleep(20000);
        }
    }

    if (timedOut) {
        NSString *msg = [NSString stringWithFormat:@"\n[timeout after %ds]", (int)timeoutSeconds];
        const char *cMsg = msg.UTF8String;
        if (cMsg) [errBuf appendBytes:cMsg length:strlen(cMsg)];
    }

    if (stdOut) *stdOut = [[NSString alloc] initWithData:outBuf encoding:NSUTF8StringEncoding] ?: @"";
    if (stdErr) *stdErr = [[NSString alloc] initWithData:errBuf encoding:NSUTF8StringEncoding] ?: @"";
    if (timedOut) return -2;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static int FMARunSyncTool(NSString *execPath, NSArray<NSString *> *args, NSString * _Nullable * _Nullable stdOut, NSString * _Nullable * _Nullable stdErr) {
    return FMARunSyncToolWithTimeout(execPath, args, kFMASyncToolTimeoutSeconds, stdOut, stdErr);
}

static NSString * _Nullable FMAFindRoothideJBRoot(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *containerBase = @"/var/containers/Bundle/Application";
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:containerBase error:nil];
    for (NSString *item in items) {
        if ([item hasPrefix:@".jbroot-"]) {
            NSString *candidate = [containerBase stringByAppendingPathComponent:item];
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:candidate isDirectory:&isDir] && isDir) {
                return candidate;
            }
        }
    }
    return nil;
}

static NSString *FMALaunchDaemonPlistPath(NSString *jbroot) {
    return [[jbroot stringByAppendingPathComponent:@"Library/LaunchDaemons"]
            stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.plist", kFMADaemonLabel]];
}

// The daemon binary lives outside the app bundle: TrollStore reinstalls change the
// bundle container UUID, and a LaunchDaemon pointing at the old container can never
// start after an app update or a reboot. This path is stable across reinstalls.
static NSString *FMAPersistentDaemonPath(NSString *jbroot) {
    return [[jbroot stringByAppendingPathComponent:@"Library/FindMyAlert"]
            stringByAppendingPathComponent:kFMADaemonExecName];
}

// RootHide: copy by reading the bytes and writing them at the destination instead of
// using copyfile(), which can fail inside .jbroot-*.
static BOOL FMACopyFile(NSString *source, NSString *destination) {
    NSData *data = [NSData dataWithContentsOfFile:source];
    if (!data) return NO;
    if ([data writeToFile:destination options:NSDataWritingAtomic error:nil]) return YES;
    return [data writeToFile:destination options:0 error:nil];
}

static BOOL FMASameFileContents(NSString *pathA, NSString *pathB) {
    struct stat sa;
    struct stat sb;
    if (stat(pathA.UTF8String, &sa) != 0 || stat(pathB.UTF8String, &sb) != 0) return NO;
    if (sa.st_size <= 0 || sa.st_size != sb.st_size) return NO;
    NSData *dataA = [NSData dataWithContentsOfFile:pathA];
    NSData *dataB = [NSData dataWithContentsOfFile:pathB];
    return dataA != nil && dataB != nil && [dataA isEqualToData:dataB];
}

// Copies the app's current daemon binary to the stable persistent path when the two differ, and
// applies the ownership/permissions launchd expects. Used by install and by start so an app
// update refreshes the copy before the LaunchDaemon is (re)bootstrapped.
static BOOL FMASyncPersistentDaemon(NSString *jbroot, NSString *daemonPath) {
    if (daemonPath.length == 0) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:daemonPath]) return NO;
    NSString *persistentPath = FMAPersistentDaemonPath(jbroot);
    NSString *persistentDir = [persistentPath stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:persistentDir
  withIntermediateDirectories:YES
                   attributes:@{NSFilePosixPermissions: @0755}
                        error:nil];
    if (![daemonPath isEqualToString:persistentPath]) {
        if (![fm fileExistsAtPath:persistentPath] || !FMASameFileContents(daemonPath, persistentPath)) {
            if (!FMACopyFile(daemonPath, persistentPath)) return NO;
        }
    }
    chown(persistentDir.UTF8String, 0, 0);
    chmod(persistentDir.UTF8String, 0755);
    chown(persistentPath.UTF8String, 0, 0);
    chmod(persistentPath.UTF8String, 0755);
    return YES;
}

static NSString *FMAFindLaunchctl(NSString *jbroot) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *launchctl = [jbroot stringByAppendingPathComponent:@"usr/bin/launchctl"];
    if ([fm isExecutableFileAtPath:launchctl]) return launchctl;
    launchctl = [jbroot stringByAppendingPathComponent:@"bin/launchctl"];
    if ([fm isExecutableFileAtPath:launchctl]) return launchctl;
    return @"/bin/launchctl";
}

// RootHide's bootstrap launchctl is vrooted: it interprets path arguments relative to jbroot.
// Convert a rootfs path that lives inside jbroot (e.g. <jbroot>/Library/LaunchDaemons/x.plist)
// into the jbroot-based form (/Library/LaunchDaemons/x.plist) RootHide expects.
static NSString *FMAJBrootArgumentPath(NSString *jbroot, NSString *path) {
    if (jbroot.length == 0 || path.length == 0) return path;
    if ([path isEqualToString:jbroot]) return @"/";
    if ([path hasPrefix:jbroot]) {
        NSString *rest = [path substringFromIndex:jbroot.length];
        if (rest.length == 0) return @"/";
        if (![rest hasPrefix:@"/"]) rest = [@"/" stringByAppendingString:rest];
        return rest;
    }
    return path;
}

static NSString *FMADaemonServiceTarget(void) {
    return [NSString stringWithFormat:@"system/%@", kFMADaemonLabel];
}

static void FMATruncateDaemonLogIfNeeded(void) {
    struct stat st;
    if (stat(kFMADaemonLogPath.UTF8String, &st) != 0) return;
    if (st.st_size <= (off_t)kFMAMaxDaemonLogBytes) return;

    // Truncate in place so an already-running daemon's O_APPEND stdout/stderr fd stays valid.
    int fd = open(kFMADaemonLogPath.UTF8String, O_RDWR | O_CLOEXEC);
    if (fd < 0) return;
    if (fstat(fd, &st) == 0 && st.st_size > (off_t)kFMAMaxDaemonLogBytes && st.st_size > (off_t)kFMADaemonLogKeepBytes) {
        size_t keepBytes = (size_t)kFMADaemonLogKeepBytes;
        off_t readOffset = st.st_size - (off_t)keepBytes;
        uint8_t *buf = (uint8_t *)malloc(keepBytes);
        if (buf) {
            size_t totalRead = 0;
            while (totalRead < keepBytes) {
                ssize_t n = pread(fd, buf + totalRead, keepBytes - totalRead, readOffset + (off_t)totalRead);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                if (n == 0) break;
                totalRead += (size_t)n;
            }
            if (totalRead > 0) {
                size_t totalWritten = 0;
                BOOL writeOK = YES;
                while (totalWritten < totalRead) {
                    ssize_t n = pwrite(fd, buf + totalWritten, totalRead - totalWritten, (off_t)totalWritten);
                    if (n < 0) {
                        if (errno == EINTR) continue;
                        writeOK = NO;
                        break;
                    }
                    if (n == 0) {
                        writeOK = NO;
                        break;
                    }
                    totalWritten += (size_t)n;
                }
                if (writeOK) {
                    ftruncate(fd, (off_t)totalWritten);
                }
            }
            free(buf);
        }
        fchmod(fd, 0600);
    }
    close(fd);
}

static int FMAStopDaemonInternal(BOOL unloadLaunchd) {
    if (unloadLaunchd) {
        NSString *jbroot = FMAFindRoothideJBRoot();
        if (jbroot) {
            NSString *plistPath = FMALaunchDaemonPlistPath(jbroot);
            if ([[NSFileManager defaultManager] fileExistsAtPath:plistPath]) {
                NSString *launchctl = FMAFindLaunchctl(jbroot);
                // bootout a service target instead of a rootfs path: the bootstrap launchctl is
                // vrooted on roothide, and `unload -w` would persist the service as disabled.
                FMARunSyncTool(launchctl, @[@"bootout", FMADaemonServiceTarget()], nil, nil);
                FMARunSyncTool(launchctl, @[@"bootout", @"system", FMAJBrootArgumentPath(jbroot, plistPath)], nil, nil);
            }
        }
    }

    NSMutableArray<NSNumber *> *targets = [NSMutableArray array];
    pid_t pidFromFile = FMAReadDaemonPid();
    if (FMAIsProcessMatchingName(pidFromFile, kFMADaemonExecName)) {
        [targets addObject:@(pidFromFile)];
    }
    FMAEnumerateMatchingProcesses(kFMADaemonExecName, ^(pid_t p) {
        if (![targets containsObject:@(p)]) {
            [targets addObject:@(p)];
        }
    });

    for (NSNumber *num in targets) {
        kill((pid_t)[num intValue], SIGTERM);
    }

    for (int i = 0; i < kFMAStopGracePolls; i++) {
        BOOL anyAlive = NO;
        for (NSNumber *num in targets) {
            pid_t p = (pid_t)[num intValue];
            if (FMAIsProcessMatchingName(p, kFMADaemonExecName)) {
                anyAlive = YES;
                break;
            }
        }
        if (!anyAlive) break;
        usleep(100000);
    }

    for (NSNumber *num in targets) {
        pid_t p = (pid_t)[num intValue];
        if (FMAIsProcessMatchingName(p, kFMADaemonExecName)) {
            kill(p, SIGKILL);
        }
    }

    [[NSFileManager defaultManager] removeItemAtPath:kFMADaemonPidPath error:nil];
    return (int)targets.count;
}

static int FMAStartDaemon(NSString *daemonPath) {
    FMAEnsureStateDir();
    pid_t existing = FMAFindRunningDaemonPid();
    if (existing > 1) {
        FMAPrintJSON(@{@"ok": @YES, @"alreadyRunning": @YES, @"pid": @(existing)});
        return 0;
    }

    if (![[NSFileManager defaultManager] isExecutableFileAtPath:daemonPath]) {
        chmod(daemonPath.UTF8String, 0755);
    }
    if (![[NSFileManager defaultManager] fileExistsAtPath:daemonPath]) {
        FMAPrintJSON(@{@"ok": @NO, @"error": @"Daemon binary not found", @"path": daemonPath ?: @""});
        return 1;
    }

    FMATruncateDaemonLogIfNeeded();

    // If matching roothide LaunchDaemon plist exists, prefer launching via launchctl
    NSString *jbroot = FMAFindRoothideJBRoot();
    if (jbroot) {
        NSString *plistPath = FMALaunchDaemonPlistPath(jbroot);
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        NSArray *progArgs = [plist isKindOfClass:[NSDictionary class]] ? plist[@"ProgramArguments"] : nil;
        NSString *plistBin = ([progArgs isKindOfClass:[NSArray class]] && progArgs.count > 0 && [progArgs[0] isKindOfClass:[NSString class]])
            ? progArgs[0]
            : nil;
        // The LaunchDaemon must point at the persistent copy under the jailbreak root. Refresh
        // that copy from the app's current daemon binary before bootstrap so an app update takes
        // effect on the next start; a plist that still points elsewhere is stale and is not used.
        NSString *persistentPath = FMAPersistentDaemonPath(jbroot);
        BOOL plistUsesPersistentCopy = (plistBin.length > 0 && [plistBin isEqualToString:persistentPath]);
        if (plistUsesPersistentCopy && FMASyncPersistentDaemon(jbroot, daemonPath)) {
            NSString *launchctl = FMAFindLaunchctl(jbroot);
            NSString *plistArg = FMAJBrootArgumentPath(jbroot, plistPath);
            // Clear stale registrations first, then enable + bootstrap. Avoid the deprecated
            // load/unload -w pair: -w persists a disabled state and breaks bootstrap on failure.
            FMARunSyncTool(launchctl, @[@"bootout", FMADaemonServiceTarget()], nil, nil);
            FMARunSyncTool(launchctl, @[@"enable", FMADaemonServiceTarget()], nil, nil);
            int bootRc = FMARunSyncTool(launchctl, @[@"bootstrap", @"system", plistArg], nil, nil);

            pid_t launchedPid = -1;
            if (bootRc == 0) {
                for (int i = 0; i < 50; i++) {
                    launchedPid = FMAFindRunningDaemonPid();
                    if (launchedPid > 1) break;
                    usleep(100000);
                }
            }
            if (launchedPid > 1) {
                FMAPrintJSON(@{@"ok": @YES, @"pid": @(launchedPid), @"viaLaunchd": @YES, @"error": @""});
                return 0;
            }
            // Do not fall through to direct posix_spawn while a launchd job remains registered:
            // a throttled or slow launchd start would spawn a second daemon instance later.
            FMARunSyncTool(launchctl, @[@"bootout", FMADaemonServiceTarget()], nil, nil);
            FMARunSyncTool(launchctl, @[@"bootout", @"system", plistArg], nil, nil);
            pid_t racePid = FMAFindRunningDaemonPid();
            if (racePid > 1) {
                FMAPrintJSON(@{@"ok": @YES, @"pid": @(racePid), @"viaLaunchd": @YES, @"error": @""});
                return 0;
            }
        }
    }

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, kFMADaemonLogPath.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0666);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, kFMADaemonLogPath.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0666);

    char *argv[] = { (char *)daemonPath.UTF8String, "--daemon", NULL };
    pid_t spawnedPid = 0;
    int err = posix_spawn(&spawnedPid, daemonPath.UTF8String, &actions, &attr, argv, environ);

    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);

    if (err != 0) {
        FMAPrintJSON(@{@"ok": @NO, @"error": [NSString stringWithFormat:@"posix_spawn error %d (%s)", err, strerror(err)]});
        return 2;
    }

    chmod(kFMADaemonLogPath.UTF8String, 0600);
    usleep(350000); // wait 350ms to verify daemon did not exit immediately

    int childStatus = 0;
    pid_t reaped = waitpid(spawnedPid, &childStatus, WNOHANG);
    BOOL alive = NO;
    if (reaped == spawnedPid) {
        alive = NO;
    } else {
        alive = FMAIsProcessMatchingName(spawnedPid, kFMADaemonExecName);
    }

    FMAPrintJSON(@{
        @"ok": @(alive),
        @"pid": @(spawnedPid),
        @"error": alive ? @"" : @"守护进程启动后立即退出，请检查 daemon.log"
    });
    return alive ? 0 : 3;
}

static int FMAStopDaemon(void) {
    int count = FMAStopDaemonInternal(YES);
    FMAPrintJSON(@{@"ok": @YES, @"stoppedCount": @(count)});
    return 0;
}

static int FMAStatus(void) {
    pid_t pid = FMAFindRunningDaemonPid();
    BOOL running = (pid > 1);
    NSDictionary *snapshot = nil;
    NSData *data = [NSData dataWithContentsOfFile:kFMADaemonStatusPath];
    if (data) {
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            snapshot = parsed;
        }
    }
    FMAPrintJSON(@{
        @"running": @(running),
        @"pid": @(running ? pid : 0),
        @"snapshot": snapshot ?: [NSNull null]
    });
    return 0;
}

static int FMARoothideStatus(NSString *daemonPath) {
    NSString *jbroot = FMAFindRoothideJBRoot();
    if (!jbroot) {
        FMAPrintJSON(@{@"detected": @NO, @"jbroot": @"", @"installed": @NO, @"stale": @NO});
        return 0;
    }
    NSString *plistPath = FMALaunchDaemonPlistPath(jbroot);
    NSString *persistentPath = FMAPersistentDaemonPath(jbroot);
    BOOL installed = [[NSFileManager defaultManager] fileExistsAtPath:plistPath];
    BOOL stale = NO;
    if (installed) {
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        NSArray *progArgs = [plist isKindOfClass:[NSDictionary class]] ? plist[@"ProgramArguments"] : nil;
        NSString *plistBin = ([progArgs isKindOfClass:[NSArray class]] && progArgs.count > 0 && [progArgs[0] isKindOfClass:[NSString class]])
            ? progArgs[0]
            : nil;
        // Old installs pointed into the app bundle; reinstalling the app changes that
        // container, so treat anything other than the persistent copy as stale.
        if (!plistBin || ![plistBin isEqualToString:persistentPath] ||
            ![[NSFileManager defaultManager] fileExistsAtPath:persistentPath]) {
            stale = YES;
        } else if (daemonPath.length > 0 && !FMASameFileContents(daemonPath, persistentPath)) {
            // The persistent copy is what launchd runs; a difference from the daemon binary
            // inside the current app bundle means an app update has not been installed yet.
            stale = YES;
        }
    }
    pid_t runningPid = FMAFindRunningDaemonPid();
    FMAPrintJSON(@{@"detected": @YES, @"jbroot": jbroot, @"installed": @(installed), @"stale": @(stale),
                   @"daemonPath": persistentPath,
                   @"running": @(runningPid > 1), @"pid": @(runningPid > 1 ? runningPid : 0)});
    return 0;
}

static int FMARoothideInstall(NSString *daemonPath) {
    NSString *jbroot = FMAFindRoothideJBRoot();
    if (!jbroot) {
        FMAPrintJSON(@{@"ok": @NO, @"error": @"未检测到 Dopamine roothide (.jbroot-*) 目录"});
        return 1;
    }
    if (![[NSFileManager defaultManager] fileExistsAtPath:daemonPath]) {
        FMAPrintJSON(@{@"ok": @NO, @"error": @"找不到守护进程可执行文件"});
        return 1;
    }

    FMAEnsureStateDir();
    NSString *launchDaemonsDir = [jbroot stringByAppendingPathComponent:@"Library/LaunchDaemons"];
    [[NSFileManager defaultManager] createDirectoryAtPath:launchDaemonsDir
                              withIntermediateDirectories:YES
                                               attributes:@{NSFilePosixPermissions: @0755}
                                                    error:nil];

    // Keep the executable outside the app bundle so the job still resolves after
    // TrollStore reinstalls or updates (the bundle container UUID changes).
    NSString *persistentPath = FMAPersistentDaemonPath(jbroot);
    if (!FMASyncPersistentDaemon(jbroot, daemonPath)) {
        FMAPrintJSON(@{@"ok": @NO,
                       @"error": [NSString stringWithFormat:@"复制守护进程到 %@ 失败", persistentPath]});
        return 2;
    }

    NSString *plistPath = FMALaunchDaemonPlistPath(jbroot);
    // The daemon logs through os_log; launchd must not need to create a file in the
    // container (it fails with EX_CONFIG there), so discard stdio.
    NSString *launchdOutPath = @"/dev/null";
    NSString *launchdErrPath = @"/dev/null";
    // KeepAlive only on non-zero/crash exit so Stop (SIGTERM -> exit 0) stays stopped
    NSDictionary *plist = @{
        @"Label": kFMADaemonLabel,
        @"ProgramArguments": @[persistentPath, @"--daemon"],
        @"RunAtLoad": @YES,
        @"KeepAlive": @{@"SuccessfulExit": @NO},
        @"UserName": @"root",
        @"ProcessType": @"Background",
        @"EnvironmentVariables": @{@"DISABLE_TWEAKS": @"1"},
        @"StandardOutPath": launchdOutPath,
        @"StandardErrorPath": launchdErrPath
    };

    NSError *err = nil;
    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                   format:NSPropertyListXMLFormat_v1_0
                                                                  options:0
                                                                    error:&err];
    BOOL wrotePlist = plistData && [plistData writeToFile:plistPath options:NSDataWritingAtomic error:&err];
    if (!wrotePlist) {
        // Atomic writes create a temp file next to the destination; fall back to a
        // direct write on filesystems where that is not permitted.
        wrotePlist = plistData && [plistData writeToFile:plistPath options:0 error:&err];
    }
    if (!wrotePlist) {
        FMAPrintJSON(@{@"ok": @NO, @"error": err.localizedDescription ?: @"写入 LaunchDaemon plist 失败"});
        return 2;
    }
    chown(plistPath.UTF8String, 0, 0);
    chmod(plistPath.UTF8String, 0644);

    NSString *launchctl = FMAFindLaunchctl(jbroot);
    NSString *plistArg = FMAJBrootArgumentPath(jbroot, plistPath);

    // Remove any previously registered instance first (bootout does not persist a disabled state).
    FMARunSyncTool(launchctl, @[@"bootout", FMADaemonServiceTarget()], nil, nil);
    FMARunSyncTool(launchctl, @[@"bootout", @"system", plistArg], nil, nil);

    // Stop manually started instances cleanly (without emitting duplicate JSON).
    FMAStopDaemonInternal(NO);

    NSString *outStr = nil, *errStr = nil;
    // Make sure a previous install's `unload -w` (v1.0.1 and earlier) does not leave the
    // service disabled, then bootstrap it with a jbroot-based path.
    FMARunSyncTool(launchctl, @[@"enable", FMADaemonServiceTarget()], nil, nil);
    int rc = FMARunSyncTool(launchctl, @[@"bootstrap", @"system", plistArg], &outStr, &errStr);

    // launchctl returning 0 only means the plist was accepted. Verify the daemon is actually running.
    pid_t launchedPid = -1;
    if (rc == 0) {
        for (int i = 0; i < 30; i++) {
            launchedPid = FMAFindRunningDaemonPid();
            if (launchedPid > 1) break;
            usleep(100000);
        }
    }
    BOOL running = launchedPid > 1;

    NSString *errorMessage = @"";
    if (rc != 0) {
        errorMessage = errStr.length > 0 ? errStr : (outStr.length > 0 ? outStr : @"launchctl bootstrap 失败");
    } else if (!running) {
        errorMessage = @"服务已注册，但守护进程未启动（请检查 daemon.log 与签名/沙盒限制）";
    }

    FMAPrintJSON(@{
        @"ok": @(rc == 0 && running),
        @"running": @(running),
        @"pid": @(running ? launchedPid : 0),
        @"plistPath": plistPath,
        @"daemonPath": persistentPath,
        @"launchctl": launchctl,
        @"serviceTarget": FMADaemonServiceTarget(),
        @"rc": @(rc),
        @"output": outStr ?: @"",
        @"error": errorMessage ?: @""
    });
    return (rc == 0 && running) ? 0 : 3;
}

static int FMARoothideUninstall(void) {
    NSString *jbroot = FMAFindRoothideJBRoot();
    if (!jbroot) {
        FMAPrintJSON(@{@"ok": @NO, @"error": @"未检测到 Dopamine roothide (.jbroot-*) 目录"});
        return 1;
    }
    NSString *plistPath = FMALaunchDaemonPlistPath(jbroot);
    NSString *launchctl = FMAFindLaunchctl(jbroot);

    // Boot out while the plist is still on disk so the plist-path fallback works if service-target
    // bootout fails, then stop any lingering process and remove the installed files.
    FMARunSyncTool(launchctl, @[@"bootout", FMADaemonServiceTarget()], nil, nil);
    FMARunSyncTool(launchctl, @[@"bootout", @"system", FMAJBrootArgumentPath(jbroot, plistPath)], nil, nil);
    int count = FMAStopDaemonInternal(NO);
    [[NSFileManager defaultManager] removeItemAtPath:plistPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:FMAPersistentDaemonPath(jbroot) error:nil];
    FMAPrintJSON(@{@"ok": @YES, @"stoppedCount": @(count)});
    return 0;
}

static void FMAPostDarwinNotification(NSString *name) {
    if (name.length == 0) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    if (!center) return;
    CFNotificationCenterPostNotification(center, (__bridge CFStringRef)name, NULL, NULL, true);
}

static int FMAClearFile(NSString *path) {
    FMAEnsureStateDir();
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(path.UTF8String, 0644);
    FMAPrintJSON(@{@"ok": @YES});
    return 0;
}

static int FMAClearRawLogs(void) {
    FMAEnsureStateDir();
    [@"" writeToFile:kFMARawLogsPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(kFMARawLogsPath.UTF8String, 0644);
    // Notify any running daemon to drop its in-memory raw log buffer and re-truncate on stateQueue
    // so buffered pre-clear lines are never flushed back to disk.
    FMAPostDarwinNotification(kFMADarwinClearRawLogs);
    FMAPrintJSON(@{@"ok": @YES});
    return 0;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            FMAPrintJSON(@{@"ok": @NO, @"error": @"Missing command"});
            return 1;
        }
        NSString *cmd = [NSString stringWithUTF8String:argv[1]];
        NSString *arg1 = (argc > 2) ? [NSString stringWithUTF8String:argv[2]] : @"";

        if ([cmd isEqualToString:@"start"]) {
            return FMAStartDaemon(arg1);
        } else if ([cmd isEqualToString:@"stop"]) {
            return FMAStopDaemon();
        } else if ([cmd isEqualToString:@"status"]) {
            return FMAStatus();
        } else if ([cmd isEqualToString:@"test-notify"]) {
            NSString *outStr = nil, *errStr = nil;
            int rc = FMARunSyncToolWithTimeout(arg1, @[@"--test-notify"], kFMATestNotifyTimeoutSeconds, &outStr, &errStr);
            if (outStr.length > 0) {
                printf("%s", outStr.UTF8String);
            } else {
                FMAPrintJSON(@{@"delivery": @{@"success": @NO, @"error": errStr ?: @"执行失败"}});
            }
            return rc;
        } else if ([cmd isEqualToString:@"roothide-status"]) {
            return FMARoothideStatus(arg1);
        } else if ([cmd isEqualToString:@"roothide-install"]) {
            return FMARoothideInstall(arg1);
        } else if ([cmd isEqualToString:@"roothide-uninstall"]) {
            return FMARoothideUninstall();
        } else if ([cmd isEqualToString:@"clear-events"]) {
            return FMAClearFile(kFMAEventsPath);
        } else if ([cmd isEqualToString:@"clear-raw"]) {
            return FMAClearRawLogs();
        } else {
            FMAPrintJSON(@{@"ok": @NO, @"error": [NSString stringWithFormat:@"Unknown command: %@", cmd]});
            return 1;
        }
    }
}
