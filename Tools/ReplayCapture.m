// Replays a calibration capture (capture.jsonl written by the daemon) through the detection
// engine with the rules as they are now, so rule changes can be compared against real device
// logs without repeating the device test. See README.md ("实机日志捕获与回放").
#import <Foundation/Foundation.h>
#import "../Daemon/DetectionEngine.h"
#import "../Daemon/LiveLogStream.h"

static void PrintUsage(void) {
    fprintf(stderr, "usage: ReplayCapture <capture.jsonl> [--sensitivity strict|balanced|sensitive] [--extra-keyword <kw>]... [--diff-only] [--quiet]\n");
}

static NSDate *ParseTimestamp(NSString *value) {
    if (value.length == 0) return nil;
    static NSISO8601DateFormatter *fractional = nil;
    static NSISO8601DateFormatter *plain = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fractional = [[NSISO8601DateFormatter alloc] init];
        fractional.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        plain = [[NSISO8601DateFormatter alloc] init];
        plain.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    return [fractional dateFromString:value] ?: [plain dateFromString:value];
}

static NSString *PreviewMessage(NSString *message) {
    NSString *value = [message stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    static const NSUInteger kPreviewMaxLength = 80;
    if (value.length > kPreviewMaxLength) {
        NSRange seqRange = [value rangeOfComposedCharacterSequenceAtIndex:kPreviewMaxLength];
        NSUInteger cut = (seqRange.location < kPreviewMaxLength) ? seqRange.location : kPreviewMaxLength;
        value = [[value substringToIndex:cut] stringByAppendingString:@"…"];
    }
    return value;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *path = nil;
        NSString *sensitivityArg = nil;
        NSMutableArray<NSString *> *extraKeywordOverrides = [NSMutableArray array];
        BOOL diffOnly = NO;
        BOOL quiet = NO;
        for (int i = 1; i < argc; i++) {
            NSString *arg = [NSString stringWithUTF8String:argv[i]];
            if ([arg isEqualToString:@"--sensitivity"] && i + 1 < argc) {
                sensitivityArg = [NSString stringWithUTF8String:argv[++i]];
            } else if ([arg isEqualToString:@"--extra-keyword"] && i + 1 < argc) {
                NSString *kw = [[NSString stringWithUTF8String:argv[++i]]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (kw.length > 0) {
                    [extraKeywordOverrides addObject:kw];
                }
            } else if ([arg isEqualToString:@"--diff-only"]) {
                diffOnly = YES;
            } else if ([arg isEqualToString:@"--quiet"]) {
                quiet = YES;
            } else if ([arg hasPrefix:@"--"]) {
                PrintUsage();
                return 2;
            } else if (path == nil) {
                path = arg;
            } else {
                PrintUsage();
                return 2;
            }
        }
        if (path.length == 0) {
            PrintUsage();
            return 2;
        }

        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (text == nil) {
            fprintf(stderr, "cannot read %s\n", path.UTF8String);
            return 1;
        }

        FMAConfig *config = nil;
        NSDictionary *header = nil;
        NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
        for (NSString *line in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            if (line.length == 0) continue;
            NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![parsed isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *record = (NSDictionary *)parsed;
            NSString *type = record[@"type"];
            if ([type isEqualToString:@"header"]) {
                header = record;
                id configDict = record[@"config"];
                if ([configDict isKindOfClass:[NSDictionary class]]) {
                    config = [FMAConfig configFromDictionary:(NSDictionary *)configDict];
                }
            } else if ([type isEqualToString:@"event"]) {
                [events addObject:record];
            }
        }

        if (!config) config = [FMAConfig defaultConfig];
        if (sensitivityArg.length > 0) {
            if ([sensitivityArg isEqualToString:@"strict"]) {
                config.sensitivity = FMASensitivityStrict;
            } else if ([sensitivityArg isEqualToString:@"balanced"]) {
                config.sensitivity = FMASensitivityBalanced;
            } else if ([sensitivityArg isEqualToString:@"sensitive"]) {
                config.sensitivity = FMASensitivitySensitive;
            } else {
                PrintUsage();
                return 2;
            }
        }

        if (extraKeywordOverrides.count > 0) {
            NSMutableArray<NSString *> *merged = [NSMutableArray arrayWithArray:config.extraKeywords ?: @[]];
            for (NSString *kw in extraKeywordOverrides) {
                if (![merged containsObject:kw]) {
                    [merged addObject:kw];
                }
            }
            config.extraKeywords = merged;
        }

        if (!quiet) {
            NSString *version = header[@"version"] ?: @"-";
            NSString *createdAt = header[@"createdAt"] ?: @"-";
            printf("capture: %s  version=%s  created=%s  sensitivity=%ld  cooldown=%.0fs  extraKeywords=%lu  events=%lu\n",
                   [path lastPathComponent].UTF8String, version.UTF8String, createdAt.UTF8String,
                   (long)config.sensitivity, config.cooldownSeconds,
                   (unsigned long)config.extraKeywords.count, (unsigned long)events.count);
            printf("%-26s %-14s %-22s %-22s %s\n", "timestamp", "process", "verdict", "captured", "message");
        }

        NSPredicate *streamPredicate = [FMALiveLogStream streamPredicateForProcessName:@"FindMyAlertDaemon"];
        FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:config];
        NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
        NSInteger triggers = 0;
        NSInteger mismatches = 0;
        for (NSDictionary *record in events) {
            NSString *process = record[@"process"] ?: @"";
            NSString *message = record[@"message"] ?: @"";
            NSString *subsystem = record[@"subsystem"] ?: @"";
            NSString *category = record[@"category"] ?: @"";
            NSString *capturedVerdict = record[@"verdict"] ?: @"-";
            NSString *storedTimestamp = record[@"timestamp"] ?: @"-";
            NSString *verdict = nil;
            NSString *detail = @"";

            BOOL admittedByStream = [streamPredicate evaluateWithObject:@{
                @"process": process,
                @"subsystem": subsystem
            }];
            if (!admittedByStream || ![FMALiveLogStream isRelevantEventProcess:process message:message]) {
                verdict = @"filtered";
            } else {
                FMADetectionResult *result = [engine processLogEventWithProcess:process
                                                                     subsystem:subsystem
                                                                      category:category
                                                                       message:message
                                                                     timestamp:ParseTimestamp(storedTimestamp)];
                if (result) {
                    verdict = result.verdict.length > 0
                        ? result.verdict
                        : (result.triggered ? @"triggered" : @"no-trigger");
                    if (result.triggered) {
                        triggers += 1;
                        detail = [NSString stringWithFormat:@"  %@ (%@)", result.trackType, result.confidence];
                    }
                } else {
                    NSString *reason = engine.lastDropReason;
                    verdict = reason.length > 0 ? reason : @"dropped";
                }
            }
            counts[verdict] = @([counts[verdict] integerValue] + 1);

            BOOL hasCapturedVerdict = (capturedVerdict.length > 0 && ![capturedVerdict isEqualToString:@"-"]);
            BOOL changed = hasCapturedVerdict && ![verdict isEqualToString:capturedVerdict];
            if (changed) {
                mismatches += 1;
            }

            if (!quiet && (!diffOnly || changed)) {
                printf("%-26s %-14s %-22s %-22s %s%s\n",
                       storedTimestamp.UTF8String, process.UTF8String, verdict.UTF8String,
                       capturedVerdict.UTF8String, PreviewMessage(message).UTF8String, detail.UTF8String);
            }
        }

        printf("\nsummary: %lu events, %ld triggered, %ld changed\n",
               (unsigned long)events.count, (long)triggers, (long)mismatches);
        for (NSString *key in [[counts allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
            printf("  %-24s %ld\n", key.UTF8String, (long)[counts[key] integerValue]);
        }
    }
    return 0;
}
