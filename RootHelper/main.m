#import <Foundation/Foundation.h>
#import <fcntl.h>
#import <signal.h>
#import <spawn.h>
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

extern char **environ;

static void FMAEnsureStateDir(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFMAStateDir]) {
        [fm createDirectoryAtPath:kFMAStateDir
      withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0777}
                            error:nil];
    }
    chmod(kFMAStateDir.UTF8String, 0777);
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

static pid_t FMAReadDaemonPid(void) {
    NSString *content = [NSString stringWithContentsOfFile:kFMADaemonPidPath encoding:NSUTF8StringEncoding error:nil];
    if (!content) return -1;
    NSString *trimmed = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    int val = [trimmed intValue];
    return val > 1 ? (pid_t)val : -1;
}

static void FMAEnumerateMatchingProcesses(NSString *execName, void (^block)(pid_t pid)) {
    int mib[3] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL };
    size_t length = 0;
    if (sysctl(mib, 3, NULL, &length, NULL, 0) < 0 || length == 0) return;
    struct kinfo_proc *info = malloc(length);
    if (!info) return;
    if (sysctl(mib, 3, info, &length, NULL, 0) < 0) {
        free(info);
        return;
    }

    int maxArgSize = 4096;
    size_t sz = sizeof(maxArgSize);
    sysctl((int[]){ CTL_KERN, KERN_ARGMAX }, 2, &maxArgSize, &sz, NULL, 0);

    int count = (int)(length / sizeof(struct kinfo_proc));
    for (int i = 0; i < count; i++) {
        pid_t pid = info[i].kp_proc.p_pid;
        if (pid <= 1) continue;
        size_t argLen = (size_t)maxArgSize;
        char *buf = malloc(argLen);
        if (!buf) continue;
        if (sysctl((int[]){ CTL_KERN, KERN_PROCARGS2, pid }, 3, buf, &argLen, NULL, 0) == 0) {
            if (argLen > sizeof(int)) {
                NSString *path = [NSString stringWithUTF8String:(buf + sizeof(int))];
                if ([path.lastPathComponent isEqualToString:execName]) {
                    block(pid);
                }
            }
        }
        free(buf);
    }
    free(info);
}

static pid_t FMAFindRunningDaemonPid(void) {
    pid_t pid = FMAReadDaemonPid();
    if (FMAIsProcessAlive(pid)) {
        return pid;
    }
    __block pid_t found = -1;
    FMAEnumerateMatchingProcesses(@"FindMyAlertDaemon", ^(pid_t p) {
        if (found <= 0) found = p;
    });
    return found;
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

    chmod(kFMADaemonLogPath.UTF8String, 0666);
    usleep(350000); // wait 350ms to verify daemon did not exit immediately
    BOOL alive = FMAIsProcessAlive(spawnedPid);
    FMAPrintJSON(@{
        @"ok": @(alive),
        @"pid": @(spawnedPid),
        @"error": alive ? @"" : @"守护进程启动后立即退出，请检查 daemon.log"
    });
    return alive ? 0 : 3;
}

static int FMAStopDaemon(void) {
    NSMutableArray<NSNumber *> *targets = [NSMutableArray array];
    pid_t pidFromFile = FMAReadDaemonPid();
    if (FMAIsProcessAlive(pidFromFile)) {
        [targets addObject:@(pidFromFile)];
    }
    FMAEnumerateMatchingProcesses(@"FindMyAlertDaemon", ^(pid_t p) {
        if (![targets containsObject:@(p)]) {
            [targets addObject:@(p)];
        }
    });

    for (NSNumber *num in targets) {
        pid_t p = (pid_t)[num intValue];
        kill(p, SIGTERM);
    }

    // Wait up to 2s
    for (int i = 0; i < 20; i++) {
        BOOL anyAlive = NO;
        for (NSNumber *num in targets) {
            if (FMAIsProcessAlive((pid_t)[num intValue])) {
                anyAlive = YES;
                break;
            }
        }
        if (!anyAlive) break;
        usleep(100000);
    }

    for (NSNumber *num in targets) {
        pid_t p = (pid_t)[num intValue];
        if (FMAIsProcessAlive(p)) {
            kill(p, SIGKILL);
        }
    }

    [[NSFileManager defaultManager] removeItemAtPath:kFMADaemonPidPath error:nil];
    FMAPrintJSON(@{@"ok": @YES, @"stoppedCount": @(targets.count)});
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

static int FMARunSyncTool(NSString *execPath, NSArray<NSString *> *args, NSString **stdOut, NSString **stdErr) {
    NSMutableArray<NSString *> *argvM = [NSMutableArray arrayWithObject:execPath];
    [argvM addObjectsFromArray:args];
    char **cArgs = malloc((argvM.count + 1) * sizeof(char *));
    for (NSUInteger i = 0; i < argvM.count; i++) {
        cArgs[i] = strdup(argvM[i].UTF8String);
    }
    cArgs[argvM.count] = NULL;

    int outPipe[2], errPipe[2];
    pipe(outPipe);
    pipe(errPipe);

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

    NSFileHandle *outHandle = [[NSFileHandle alloc] initWithFileDescriptor:outPipe[0] closeOnDealloc:YES];
    NSFileHandle *errHandle = [[NSFileHandle alloc] initWithFileDescriptor:errPipe[0] closeOnDealloc:YES];
    NSData *outData = [outHandle readDataToEndOfFile];
    NSData *errData = [errHandle readDataToEndOfFile];

    int status = 0;
    waitpid(pid, &status, 0);

    if (stdOut) *stdOut = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding] ?: @"";
    if (stdErr) *stdErr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] ?: @"";
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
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

static int FMARoothideStatus(void) {
    NSString *jbroot = FMAFindRoothideJBRoot();
    if (!jbroot) {
        FMAPrintJSON(@{@"detected": @NO, @"jbroot": @"", @"installed": @NO});
        return 0;
    }
    NSString *plistPath = FMALaunchDaemonPlistPath(jbroot);
    BOOL installed = [[NSFileManager defaultManager] fileExistsAtPath:plistPath];
    FMAPrintJSON(@{@"detected": @YES, @"jbroot": jbroot, @"installed": @(installed)});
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

    NSString *plistPath = FMALaunchDaemonPlistPath(jbroot);
    NSDictionary *plist = @{
        @"Label": kFMADaemonLabel,
        @"ProgramArguments": @[daemonPath, @"--daemon"],
        @"RunAtLoad": @YES,
        @"KeepAlive": @YES,
        @"UserName": @"root",
        @"ProcessType": @"Background",
        @"StandardOutPath": kFMADaemonLogPath,
        @"StandardErrorPath": kFMADaemonLogPath
    };

    NSError *err = nil;
    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                   format:NSPropertyListXMLFormat_v1_0
                                                                  options:0
                                                                    error:&err];
    if (!plistData || ![plistData writeToFile:plistPath atomically:YES]) {
        FMAPrintJSON(@{@"ok": @NO, @"error": err.localizedDescription ?: @"写入 LaunchDaemon plist 失败"});
        return 2;
    }
    chown(plistPath.UTF8String, 0, 0);
    chmod(plistPath.UTF8String, 0644);

    // Stop manual instance first to let launchctl manage it cleanly
    FMAStopDaemon();

    NSString *launchctl = [jbroot stringByAppendingPathComponent:@"usr/bin/launchctl"];
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:launchctl]) {
        launchctl = [jbroot stringByAppendingPathComponent:@"bin/launchctl"];
    }
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:launchctl]) {
        launchctl = @"/bin/launchctl";
    }

    NSString *outStr = nil, *errStr = nil;
    FMARunSyncTool(launchctl, @[@"unload", @"-w", plistPath], nil, nil);
    int rc = FMARunSyncTool(launchctl, @[@"load", @"-w", plistPath], &outStr, &errStr);
    if (rc != 0) {
        rc = FMARunSyncTool(launchctl, @[@"bootstrap", @"system", plistPath], &outStr, &errStr);
    }

    FMAPrintJSON(@{
        @"ok": @(rc == 0),
        @"plistPath": plistPath,
        @"launchctl": launchctl,
        @"rc": @(rc),
        @"output": outStr ?: @"",
        @"error": errStr ?: @""
    });
    return rc == 0 ? 0 : 3;
}

static int FMARoothideUninstall(void) {
    NSString *jbroot = FMAFindRoothideJBRoot();
    if (!jbroot) {
        FMAPrintJSON(@{@"ok": @NO, @"error": @"未检测到 Dopamine roothide (.jbroot-*) 目录"});
        return 1;
    }
    NSString *plistPath = FMALaunchDaemonPlistPath(jbroot);
    NSString *launchctl = [jbroot stringByAppendingPathComponent:@"usr/bin/launchctl"];
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:launchctl]) {
        launchctl = [jbroot stringByAppendingPathComponent:@"bin/launchctl"];
    }
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:launchctl]) {
        launchctl = @"/bin/launchctl";
    }

    FMARunSyncTool(launchctl, @[@"unload", @"-w", plistPath], nil, nil);
    FMARunSyncTool(launchctl, @[@"bootout", @"system", plistPath], nil, nil);
    [[NSFileManager defaultManager] removeItemAtPath:plistPath error:nil];
    FMAStopDaemon();
    return 0;
}

static int FMAClearFile(NSString *path) {
    FMAEnsureStateDir();
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(path.UTF8String, 0666);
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
            int rc = FMARunSyncTool(arg1, @[@"--test-notify"], &outStr, &errStr);
            if (outStr.length > 0) {
                printf("%s", outStr.UTF8String);
            } else {
                FMAPrintJSON(@{@"delivery": @{@"success": @NO, @"error": errStr ?: @"执行失败"}});
            }
            return rc;
        } else if ([cmd isEqualToString:@"roothide-status"]) {
            return FMARoothideStatus();
        } else if ([cmd isEqualToString:@"roothide-install"]) {
            return FMARoothideInstall(arg1);
        } else if ([cmd isEqualToString:@"roothide-uninstall"]) {
            return FMARoothideUninstall();
        } else if ([cmd isEqualToString:@"clear-events"]) {
            return FMAClearFile(kFMAEventsPath);
        } else if ([cmd isEqualToString:@"clear-raw"]) {
            return FMAClearFile(kFMARawLogsPath);
        } else {
            FMAPrintJSON(@{@"ok": @NO, @"error": [NSString stringWithFormat:@"Unknown command: %@", cmd]});
            return 1;
        }
    }
}
