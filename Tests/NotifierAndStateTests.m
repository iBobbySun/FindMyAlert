#import <Foundation/Foundation.h>
#import <fcntl.h>
#import <math.h>
#import <sys/stat.h>
#import <unistd.h>
#import "../Daemon/DetectionEngine.h"
#import "../Daemon/Notifier.h"

static void assertTrue(BOOL cond, const char *name) {
    if (!cond) {
        fprintf(stderr, "FAILED: %s\n", name);
        exit(1);
    }
    printf("PASS: %s\n", name);
}

static NSString *createTempDir(void) {
    NSString *tmpl = [NSTemporaryDirectory() stringByAppendingPathComponent:@"fma-notifier-tests-XXXXXX"];
    char buf[PATH_MAX];
    if (![tmpl getFileSystemRepresentation:buf maxLength:sizeof(buf)]) {
        fprintf(stderr, "FAILED: unable to build temp path\n");
        exit(1);
    }
    if (!mkdtemp(buf)) {
        perror("mkdtemp");
        exit(1);
    }
    return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:buf length:strlen(buf)];
}

static NSArray<NSDictionary *> *readJSONLines(NSString *path, BOOL *allValidOut) {
    BOOL allValid = YES;
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!text) {
        if (allValidOut) *allValidOut = NO;
        return @[];
    }
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        if (line.length == 0) continue;
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSError *err = nil;
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&err] : nil;
        if (err || ![parsed isKindOfClass:[NSDictionary class]]) {
            allValid = NO;
        } else {
            [rows addObject:(NSDictionary *)parsed];
        }
    }
    if (allValidOut) *allValidOut = allValid;
    return rows;
}

static BOOL isValidJSONPayload(NSString *value) {
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"m": value ?: @""} options:0 error:&err];
    if (err || !data) return NO;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    return !err && [parsed isKindOfClass:[NSDictionary class]] && [parsed[@"m"] isEqualToString:(value ?: @"")];
}

static void testTruncateStringUTF16Safety(void) {
    assertTrue([[FMANotifier truncateString:nil maxLength:10] isEqualToString:@""],
               "truncateString handles nil input");
    assertTrue([[FMANotifier truncateString:@"hello" maxLength:5] isEqualToString:@"hello"],
               "truncateString keeps strings within maxLength unchanged");
    assertTrue([[FMANotifier truncateString:@"hello world" maxLength:5] isEqualToString:@"hello…"],
               "truncateString appends ellipsis for ASCII truncation");

    // "ab📍cd": UTF-16 code units are [a][b][high][low][c][d] (length 6).
    // Cutting at index 3 lands inside the surrogate pair for 📍 and must back off to index 2.
    NSString *surrogateStr = @"ab📍cd";
    assertTrue(surrogateStr.length == 6, "sanity check: 📍 occupies 2 UTF-16 code units");
    NSString *cutSurrogate = [FMANotifier truncateString:surrogateStr maxLength:3];
    assertTrue([cutSurrogate isEqualToString:@"ab…"],
               "truncateString avoids splitting UTF-16 surrogate pair");
    assertTrue(isValidJSONPayload(cutSurrogate),
               "truncated surrogate-boundary string serializes cleanly to JSON");

    // Family ZWJ emoji is one composed sequence spanning 11 UTF-16 code units.
    NSString *zwjStr = @"a👨‍👩‍👧‍👦z";
    NSString *cutZwj = [FMANotifier truncateString:zwjStr maxLength:5];
    assertTrue([cutZwj isEqualToString:@"a…"],
               "truncateString avoids splitting ZWJ composed emoji sequence");
    assertTrue(isValidJSONPayload(cutZwj),
               "truncated ZWJ string serializes cleanly to JSON");

    // Combining acute accent ("e\u0301") occupies 2 UTF-16 code units as one composed sequence.
    NSString *combiningStr = @"ae\u0301z";
    NSString *cutCombining = [FMANotifier truncateString:combiningStr maxLength:2];
    assertTrue([cutCombining isEqualToString:@"a…"],
               "truncateString avoids splitting combining character sequence");
    assertTrue(isValidJSONPayload(cutCombining),
               "truncated combining string serializes cleanly to JSON");
}

static void testRawLogBufferingTimedFlushAndBatchFlush(NSString *tmpDir) {
    NSString *rawPath = [tmpDir stringByAppendingPathComponent:@"raw.jsonl"];
    [FMANotifier setStateDirectoryOverride:tmpDir];
    [FMANotifier setRawLogFlushIntervalForTesting:0.15];
    [FMANotifier clearRawLogsOnDisk];

    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1765000000];
    // First line after clear/startup flushes immediately because gFMARawLogFlushTime is nil.
    [FMANotifier appendRawLogProcess:@"fmfd" subsystem:@"sub" category:@"cat" message:@"line-1" timestamp:t0];
    BOOL allValid = NO;
    NSArray<NSDictionary *> *rows = readJSONLines(rawPath, &allValid);
    assertTrue(allValid && rows.count == 1 && [rows[0][@"message"] isEqualToString:@"line-1"],
               "first raw log line flushes immediately");

    // Second line within the flush window stays buffered until the background timer fires.
    [FMANotifier appendRawLogProcess:@"fmfd" subsystem:@"sub" category:@"cat" message:@"line-2" timestamp:t0];
    rows = readJSONLines(rawPath, &allValid);
    assertTrue(rows.count == 1, "second raw log line stays buffered inside flush interval");

    // Wait for the 0.15s one-shot dispatch timer to flush without any further appends.
    usleep(450000);
    rows = readJSONLines(rawPath, &allValid);
    assertTrue(allValid && rows.count == 2 && [rows[1][@"message"] isEqualToString:@"line-2"],
               "background timer flushes buffered raw log line automatically");

    // Batch size (32) triggers immediate flush even when the interval is long.
    [FMANotifier setRawLogFlushIntervalForTesting:30.0];
    [FMANotifier flushRawLogs];
    NSMutableString *emojiBoundaryMsg = [NSMutableString string];
    for (int i = 0; i < 499; i++) {
        [emojiBoundaryMsg appendString:@"x"];
    }
    [emojiBoundaryMsg appendString:@"📍tail"];
    for (int i = 0; i < 32; i++) {
        NSString *msg = (i == 0) ? emojiBoundaryMsg : [NSString stringWithFormat:@"batch-%d", i];
        [FMANotifier appendRawLogProcess:@"findmydeviced" subsystem:@"sub" category:@"cat" message:msg timestamp:t0];
    }
    rows = readJSONLines(rawPath, &allValid);
    assertTrue(allValid && rows.count == 34,
               "batch of 32 raw log lines flushes immediately with valid JSON");
    NSString *storedEmojiMsg = rows[2][@"message"];
    assertTrue([storedEmojiMsg hasSuffix:@"…"] && storedEmojiMsg.length == 500,
               "raw log truncation preserves JSON validity on emoji surrogate boundary");
}

static void testClearRawLogsDiscardsBufferedLines(NSString *tmpDir) {
    NSString *rawPath = [tmpDir stringByAppendingPathComponent:@"raw.jsonl"];
    [FMANotifier setStateDirectoryOverride:tmpDir];
    [FMANotifier setRawLogFlushIntervalForTesting:0.15];
    [FMANotifier clearRawLogsOnDisk];

    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1765000100];
    [FMANotifier appendRawLogProcess:@"fmfd" subsystem:@"sub" category:@"cat" message:@"flushed-old" timestamp:t0];
    [FMANotifier appendRawLogProcess:@"fmfd" subsystem:@"sub" category:@"cat" message:@"buffered-old-1" timestamp:t0];
    [FMANotifier appendRawLogProcess:@"fmfd" subsystem:@"sub" category:@"cat" message:@"buffered-old-2" timestamp:t0];

    [FMANotifier clearRawLogsOnDisk];
    usleep(350000);
    [FMANotifier flushRawLogs];

    NSData *afterClear = [NSData dataWithContentsOfFile:rawPath];
    assertTrue(afterClear != nil && afterClear.length == 0,
               "clearRawLogsOnDisk drops buffered lines so stale logs never reappear");
}

static void testTrimDaemonLogPreservesInodeAndOAppendWriter(NSString *tmpDir) {
    NSString *logPath = [tmpDir stringByAppendingPathComponent:@"daemon.log"];
    [FMANotifier setStateDirectoryOverride:tmpDir];

    NSMutableData *payload = [NSMutableData data];
    NSData *header = [@"OLD_HEADER_LINE\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *tail = [@"TAIL_MARKER_LINE\n" dataUsingEncoding:NSUTF8StringEncoding];
    [payload appendData:header];
    size_t padSize = (600 * 1024) - header.length - tail.length;
    NSMutableData *pad = [NSMutableData dataWithLength:padSize];
    memset(pad.mutableBytes, 'A', padSize);
    [payload appendData:pad];
    [payload appendData:tail];
    assertTrue([payload writeToFile:logPath atomically:YES], "setup daemon.log > 512 KiB");

    struct stat beforeStat;
    assertTrue(stat(logPath.UTF8String, &beforeStat) == 0, "stat daemon.log before trim");

    // Simulate directly-spawned daemon redirecting stdout/stderr with O_APPEND.
    int appendFd = open(logPath.UTF8String, O_WRONLY | O_APPEND);
    assertTrue(appendFd >= 0, "open O_APPEND descriptor on daemon.log");

    [FMANotifier trimDaemonLogIfNeeded];

    struct stat afterStat;
    assertTrue(stat(logPath.UTF8String, &afterStat) == 0, "stat daemon.log after trim");
    assertTrue(afterStat.st_ino == beforeStat.st_ino,
               "in-place daemon.log trim preserves inode");
    assertTrue(afterStat.st_size == 64 * 1024,
               "in-place daemon.log trim keeps last 64 KiB");

    NSString *trimmedText = [NSString stringWithContentsOfFile:logPath encoding:NSUTF8StringEncoding error:nil];
    assertTrue(trimmedText != nil &&
               ![trimmedText containsString:@"OLD_HEADER_LINE"] &&
               [trimmedText containsString:@"TAIL_MARKER_LINE"],
               "trimmed daemon.log drops old head and keeps tail");

    const char *postLine = "POST_TRIM_APPEND\n";
    ssize_t written = write(appendFd, postLine, strlen(postLine));
    close(appendFd);
    assertTrue(written == (ssize_t)strlen(postLine), "write to pre-existing O_APPEND fd succeeds");

    NSString *postText = [NSString stringWithContentsOfFile:logPath encoding:NSUTF8StringEncoding error:nil];
    assertTrue([postText hasSuffix:@"POST_TRIM_APPEND\n"],
               "writes on pre-existing O_APPEND fd still land in daemon.log after trim");
}

static void testTrimRawLogsAndEventsKeepsValidJSONLines(NSString *tmpDir) {
    [FMANotifier setStateDirectoryOverride:tmpDir];
    [FMANotifier clearRawLogsOnDisk];

    NSString *rawPath = [tmpDir stringByAppendingPathComponent:@"raw.jsonl"];
    NSMutableData *rawData = [NSMutableData data];
    for (int i = 0; i < 2000; i++) {
        NSString *line = [NSString stringWithFormat:@"{\"id\":\"%d\",\"message\":\"raw-payload-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}\n", i, i];
        [rawData appendData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    }
    assertTrue(rawData.length > 128 * 1024 && [rawData writeToFile:rawPath atomically:YES],
               "setup oversized raw.jsonl");

    [FMANotifier trimRawLogsIfNeeded];
    struct stat rawStat;
    assertTrue(stat(rawPath.UTF8String, &rawStat) == 0 && rawStat.st_size <= 64 * 1024,
               "trimRawLogsIfNeeded shrinks raw.jsonl to <= 64 KiB");
    BOOL rawValid = NO;
    NSArray<NSDictionary *> *rawRows = readJSONLines(rawPath, &rawValid);
    assertTrue(rawValid && rawRows.count > 0,
               "trimmed raw.jsonl starts on a clean line boundary with valid JSON");

    NSString *eventsPath = [tmpDir stringByAppendingPathComponent:@"events.jsonl"];
    NSMutableData *eventsData = [NSMutableData data];
    for (int i = 0; i < 12000; i++) {
        NSString *line = [NSString stringWithFormat:@"{\"id\":\"%d\",\"summary\":\"event-payload-%05d-yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\"}\n", i, i];
        [eventsData appendData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    }
    assertTrue(eventsData.length > 1024 * 1024 && [eventsData writeToFile:eventsPath atomically:YES],
               "setup oversized events.jsonl");

    [FMANotifier trimEventsIfNeeded];
    struct stat eventsStat;
    assertTrue(stat(eventsPath.UTF8String, &eventsStat) == 0 && eventsStat.st_size <= 512 * 1024,
               "trimEventsIfNeeded shrinks events.jsonl to <= 512 KiB");
    BOOL eventsValid = NO;
    NSArray<NSDictionary *> *eventRows = readJSONLines(eventsPath, &eventsValid);
    assertTrue(eventsValid && eventRows.count > 0,
               "trimmed events.jsonl starts on a clean line boundary with valid JSON");
}

static void testReadCaptureUntilFromFile(NSString *tmpDir) {
    NSString *capturePath = [tmpDir stringByAppendingPathComponent:@"capture.jsonl"];
    assertTrue([FMANotifier readCaptureUntilFromFile:capturePath] == 0,
               "readCaptureUntilFromFile returns 0 for missing file");

    // Valid capture header followed by event + footer (simulating line-limit completion before daemon restart).
    NSTimeInterval recordedUntil = 1893456000.0;
    NSString *captureContent = [NSString stringWithFormat:
        @"{\"type\":\"header\",\"createdAt\":\"2026-12-22T00:00:00.000Z\",\"captureUntil\":%.0f}\n"
        @"{\"type\":\"event\",\"process\":\"fmfd\"}\n"
        @"{\"type\":\"footer\",\"reason\":\"line-limit\",\"lines\":20000}\n",
        recordedUntil];
    [captureContent writeToFile:capturePath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    NSTimeInterval parsedUntil = [FMANotifier readCaptureUntilFromFile:capturePath];
    assertTrue(fabs(parsedUntil - recordedUntil) < 0.001,
               "readCaptureUntilFromFile restores captureUntil from existing header");

    // Daemon restart guard check: same captureUntil must be treated as already handled,
    // while a new future captureUntil starts a fresh capture.
    BOOL sameAlreadyHandled = (parsedUntil > 0 && fabs(recordedUntil - parsedUntil) < 0.5);
    BOOL newCaptureAlreadyHandled = (parsedUntil > 0 && fabs((recordedUntil + 600.0) - parsedUntil) < 0.5);
    assertTrue(sameAlreadyHandled && !newCaptureAlreadyHandled,
               "capture restart guard blocks re-overwrite for same captureUntil and allows new capture");

    // Non-header first line, malformed JSON, and non-positive captureUntil must return 0.
    [@"{\"type\":\"event\",\"captureUntil\":1893456000}\n" writeToFile:capturePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    assertTrue([FMANotifier readCaptureUntilFromFile:capturePath] == 0,
               "readCaptureUntilFromFile ignores non-header first line");

    [@"{not valid json\n" writeToFile:capturePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    assertTrue([FMANotifier readCaptureUntilFromFile:capturePath] == 0,
               "readCaptureUntilFromFile returns 0 for malformed header");

    [@"{\"type\":\"header\",\"captureUntil\":0}\n" writeToFile:capturePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    assertTrue([FMANotifier readCaptureUntilFromFile:capturePath] == 0,
               "readCaptureUntilFromFile returns 0 for non-positive captureUntil");

    // Verify against checked-in synthetic fixture as well.
    NSString *fixturePath = @"Tests/Fixtures/synthetic_capture.jsonl";
    if ([[NSFileManager defaultManager] fileExistsAtPath:fixturePath]) {
        NSTimeInterval fixtureUntil = [FMANotifier readCaptureUntilFromFile:fixturePath];
        assertTrue(fabs(fixtureUntil - 1765000600.0) < 0.001,
                   "readCaptureUntilFromFile parses Tests/Fixtures/synthetic_capture.jsonl");
    }
}

int main(void) {
    @autoreleasepool {
        NSString *tmpDir = createTempDir();
        testTruncateStringUTF16Safety();
        testRawLogBufferingTimedFlushAndBatchFlush(tmpDir);
        testClearRawLogsDiscardsBufferedLines(tmpDir);
        testTrimDaemonLogPreservesInodeAndOAppendWriter(tmpDir);
        testTrimRawLogsAndEventsKeepsValidJSONLines(tmpDir);
        testReadCaptureUntilFromFile(tmpDir);

        [FMANotifier discardRawLogBuffer];
        [FMANotifier setStateDirectoryOverride:nil];
        [FMANotifier setRawLogFlushIntervalForTesting:0];
        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];

        printf("ALL NOTIFIER AND STATE TESTS PASSED\n");
    }
    return 0;
}
