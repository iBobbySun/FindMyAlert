#import <Foundation/Foundation.h>
#import <assert.h>
#import "../Daemon/LiveLogStream.h"

static void assertTrue(BOOL cond, const char *name) {
    if (!cond) {
        fprintf(stderr, "FAILED: %s\n", name);
        exit(1);
    }
    printf("PASS: %s\n", name);
}

static BOOL relevant(NSString *process, NSString *message) {
    return [FMALiveLogStream isRelevantEventProcess:process message:message];
}

static void testFindMyDaemonsAreAlwaysRelevant(void) {
    assertTrue(relevant(@"fmfd", @"FMFRefreshCommand created"), "fmfd line is always relevant");
    assertTrue(relevant(@"findmydeviced", @"some internal line"), "findmydeviced line is always relevant");
    assertTrue(relevant(@"findmylocateagent", @""), "findmylocateagent line is always relevant");
    assertTrue(relevant(@"FindMy", @"FMAppDelegate applicationDidBecomeActive(_:)"), "FindMy line is always relevant");
}

static void testApsdMessageConditions(void) {
    assertTrue(relevant(@"apsd", @"Received incoming push for topic com.apple.icloud.fmip"), "apsd fmip topic passes");
    assertTrue(relevant(@"apsd", @"Incoming message topic com.apple.mobileme.fmf3"), "apsd fmf topic passes");
    assertTrue(relevant(@"apsd", @"push for com.apple.icloud.fmd"), "apsd fmd topic passes (case insensitive)");
    assertTrue(relevant(@"apsd", @"FindMy wake delivered"), "apsd findmy mention passes (case insensitive)");
    assertTrue(relevant(@"apsd", @"Setting enabled topics: (com.apple.icloud.fmip, com.apple.icloud.fmf)"),
               "apsd topic setup still reaches the engine, which filters it");
    assertTrue(!relevant(@"apsd", @"keepalive connection established"), "unrelated apsd line is dropped");
    assertTrue(!relevant(@"apsd", @""), "empty apsd message is dropped");
}

static void testLocationdMessageConditions(void) {
    assertTrue(relevant(@"locationd", @"client com.apple.icloud.findmydeviced started location updates"),
               "locationd findmydeviced client passes");
    assertTrue(relevant(@"locationd", @"connection from fmfd"), "locationd fmfd mention passes");
    assertTrue(relevant(@"locationd", @"findmylocateagent requested"), "locationd findmylocateagent mention passes");
    assertTrue(!relevant(@"locationd", @"Location changed"), "unrelated locationd line is dropped");
}

static void testSpringBoardMessageConditions(void) {
    assertTrue(relevant(@"SpringBoard", @"Activating foreground application com.apple.findmy"),
               "SpringBoard findmy activation passes");
    assertTrue(relevant(@"runningboardd", @"launch com.apple.findmy"), "runningboardd findmy line passes");
    assertTrue(!relevant(@"SpringBoard", @"Activating foreground application com.apple.mobilemail"),
               "unrelated SpringBoard line is dropped");
    assertTrue(!relevant(@"runningboardd", @"process exited"), "unrelated runningboardd line is dropped");
}

static void testUnwatchedProcesses(void) {
    assertTrue(!relevant(@"sharingd", @"com.apple.findmy fmip fmf"), "unwatched process is dropped even with keywords");
    assertTrue(!relevant(@"FindMyAlertDaemon", @"FindMyAlert live stream self-check"),
               "the daemon's own lines are admitted by the stream, not by this filter");
    assertTrue(!relevant(@"", @"fmip"), "empty process is dropped");
}

static void testWatchedProcesses(void) {
    NSArray<NSString *> *watched = [FMALiveLogStream watchedProcessNames];
    assertTrue([watched containsObject:@"fmfd"], "fmfd is subscribed");
    assertTrue([watched containsObject:@"findmydeviced"], "findmydeviced is subscribed");
    assertTrue([watched containsObject:@"findmylocateagent"], "findmylocateagent is subscribed");
    assertTrue([watched containsObject:@"SpringBoard"], "SpringBoard is subscribed for self-open state");
    assertTrue([watched containsObject:@"runningboardd"], "runningboardd is subscribed for self-open state");
    assertTrue(![watched containsObject:@"apsd"], "apsd subscription is pruned");
    assertTrue(![watched containsObject:@"locationd"], "locationd subscription is pruned");
    assertTrue(![watched containsObject:@"FindMy"], "FindMy app subscription is pruned");
}

static void testStreamPredicate(void) {
    NSPredicate *predicate = [FMALiveLogStream streamPredicateForProcessName:@"FindMyAlertDaemon"];
    assertTrue([predicate evaluateWithObject:@{@"process": @"FindMyAlertDaemon"}],
               "stream predicate admits the daemon's own probe");
    assertTrue([predicate evaluateWithObject:@{@"process": @"fmfd"}], "stream predicate admits fmfd");
    assertTrue([predicate evaluateWithObject:@{@"process": @"findmydeviced"}],
               "stream predicate admits findmydeviced");
    assertTrue([predicate evaluateWithObject:@{@"process": @"findmylocateagent"}],
               "stream predicate admits findmylocateagent");
    assertTrue([predicate evaluateWithObject:@{@"process": @"SpringBoard"}],
               "stream predicate admits SpringBoard");
    assertTrue([predicate evaluateWithObject:@{@"process": @"runningboardd"}],
               "stream predicate admits runningboardd");
    assertTrue(![predicate evaluateWithObject:@{@"process": @"apsd"}],
               "stream predicate rejects apsd");
    assertTrue(![predicate evaluateWithObject:@{@"process": @"locationd"}],
               "stream predicate rejects locationd");
    assertTrue(![predicate evaluateWithObject:@{@"process": @"FindMy"}],
               "stream predicate rejects the FindMy app");
    assertTrue(![predicate evaluateWithObject:@{@"process": @"sharingd"}],
               "stream predicate rejects unrelated processes");
}

int main(void) {
    @autoreleasepool {
        testFindMyDaemonsAreAlwaysRelevant();
        testApsdMessageConditions();
        testLocationdMessageConditions();
        testSpringBoardMessageConditions();
        testUnwatchedProcesses();
        testWatchedProcesses();
        testStreamPredicate();
        printf("ALL LIVE LOG STREAM FILTER TESTS PASSED\n");
    }
    return 0;
}
