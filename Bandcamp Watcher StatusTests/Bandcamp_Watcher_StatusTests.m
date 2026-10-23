//
//  Bandcamp_Watcher_StatusTests.m
//  Bandcamp Watcher StatusTests
//
//  Unit tests for the status app's service-monitor state parsing and
//  state-database access.
//

#import <XCTest/XCTest.h>
#import <sqlite3.h>
#import "BCWServiceMonitor.h"
#import "BCWStateStore.h"

// Test-only exposure of the pure state parser so it can be unit tested
// without spawning any launchctl processes.
@interface BCWServiceMonitor (Testing)
- (BCWServiceState)stateFromPrintOutcome:(BCWLaunchctlOutcome)outcome
                                 output:(nullable NSData *)output
                             errorOutput:(nullable NSData *)errorOutput;
@end

#pragma mark - BCWServiceMonitor state parsing

@interface BCWServiceMonitorStateTests : XCTestCase
@property (nonatomic, strong) BCWServiceMonitor *monitor;
@end

@implementation BCWServiceMonitorStateTests

- (void)setUp {
    [super setUp];
    self.monitor = [[BCWServiceMonitor alloc] initWithServiceLabel:@"launched.bandcamp_watcher"];
}

- (NSData *)dataFromString:(NSString *)string {
    return [string dataUsingEncoding:NSUTF8StringEncoding];
}

- (void)testInitialStateIsUnknown {
    XCTAssertEqual(self.monitor.currentState, BCWServiceStateUnknown);
}

- (void)testNilLabelFallsBackToDefault {
    BCWServiceMonitor *monitor = [[BCWServiceMonitor alloc] initWithServiceLabel:nil];
    XCTAssertEqualObjects(monitor.serviceLabel, @"launched.bandcamp_watcher");
}

- (void)testPrintRunningStateIsRunning {
    NSString *output =
        @"gui/501/launched.bandcamp_watcher = {\n"
        @"\ttype = Multi-Alias\n"
        @"\tstate = running\n"
        @"\tpid = 12345\n"
        @"}\n";
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeSucceeded
                                                         output:[self dataFromString:output]
                                                      errorOutput:nil];
    XCTAssertEqual(state, BCWServiceStateRunning);
}

- (void)testPrintPidIndicatorOnlyIsRunning {
    // Some launchd versions show a pid without an explicit "state = running".
    NSString *output =
        @"gui/501/launched.bandcamp_watcher = {\n"
        @"\tpid = 12345\n"
        @"}\n";
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeSucceeded
                                                         output:[self dataFromString:output]
                                                      errorOutput:nil];
    XCTAssertEqual(state, BCWServiceStateRunning);
}

- (void)testNonZeroExitWithoutNotFoundTextIsUnknown {
    // A non-zero exit that does not say the service is missing is ambiguous;
    // it must not be reported as "not installed".
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeNonZeroExit
                                                         output:[self dataFromString:@"some opaque error"]
                                                      errorOutput:nil];
    XCTAssertEqual(state, BCWServiceStateUnknown);
}

- (void)testNonZeroExitWithNotFoundTextIsNotRegistered {
    // `launchctl print` reports unknown services on stderr and exits non-zero.
    NSString *stderr =
        @"Could not find service \"launched.bandcamp_watcher\" in domain gui/501.";
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeNonZeroExit
                                                         output:nil
                                                      errorOutput:[self dataFromString:stderr]];
    XCTAssertEqual(state, BCWServiceStateNotRegistered);
}

- (void)testTimedOutOutcomeIsError {
    // A wedged launchctl is a failure of the check itself, not evidence
    // about the service.
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeTimedOut
                                                         output:nil errorOutput:nil];
    XCTAssertEqual(state, BCWServiceStateError);
}

- (void)testLaunchFailedOutcomeIsError {
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeLaunchFailed
                                                         output:nil errorOutput:nil];
    XCTAssertEqual(state, BCWServiceStateError);
}

- (void)testPrintNotFoundTextIsNotRegistered {
    NSString *output = @"Could not find service \"launched.bandcamp_watcher\" in domain gui/501.\n";
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeSucceeded
                                                         output:[self dataFromString:output]
                                                      errorOutput:nil];
    XCTAssertEqual(state, BCWServiceStateNotRegistered);
}

- (void)testPrintServicePresentButNotRunningIsEnabledNotRunning {
    NSString *output =
        @"gui/501/launched.bandcamp_watcher = {\n"
        @"\ttype = Multi-Alias\n"
        @"}\n";
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeSucceeded
                                                         output:[self dataFromString:output]
                                                      errorOutput:nil];
    XCTAssertEqual(state, BCWServiceStateEnabledNotRunning);
}

- (void)testPrintUnrelatedOutputIsUnknown {
    NSString *output = @"some output that matches nothing we look for\n";
    BCWServiceState state = [self.monitor stateFromPrintOutcome:BCWLaunchctlOutcomeSucceeded
                                                         output:[self dataFromString:output]
                                                      errorOutput:nil];
    XCTAssertEqual(state, BCWServiceStateUnknown);
}

@end

#pragma mark - BCWStateStore

@interface BCWStateStoreTests : XCTestCase
@property (nonatomic, copy) NSString *dbPath;
@property (nonatomic, strong) BCWStateStore *store;
@end

@implementation BCWStateStoreTests

- (void)tearDown {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *suffix in @[@"", @"-wal", @"-shm"]) {
        [fm removeItemAtPath:[self.dbPath stringByAppendingString:suffix] error:NULL];
    }
    [super tearDown];
}

/// Creates a temporary database with the daemon's runtime/events schema.
- (NSString *)makeDatabaseAtTemporaryPath {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"bcw_test_%@.sqlite3", [[NSUUID UUID] UUIDString]]];
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open(path.UTF8String, &db), SQLITE_OK,
                   @"opening temporary test database at %@", path);
    const char *sql =
        "CREATE TABLE runtime ("
        "    id INTEGER PRIMARY KEY CHECK (id = 1),"
        "    pid INTEGER,"
        "    mode INTEGER NOT NULL,"
        "    status INTEGER NOT NULL,"
        "    started_at INTEGER,"
        "    heartbeat_at INTEGER,"
        "    last_error TEXT,"
        "    last_scan_at INTEGER"
        ");"
        "CREATE TABLE events ("
        "    id INTEGER PRIMARY KEY AUTOINCREMENT,"
        "    ts INTEGER NOT NULL,"
        "    type INTEGER NOT NULL,"
        "    artist TEXT,"
        "    album TEXT,"
        "    file_type TEXT,"
        "    source_type INTEGER,"
        "    src_path TEXT,"
        "    dest_path TEXT,"
        "    message TEXT,"
        "    exit_code INTEGER"
        ");";
    char *errMsg = NULL;
    XCTAssertEqual(sqlite3_exec(db, sql, NULL, NULL, &errMsg), SQLITE_OK,
                   @"creating test schema: %@", errMsg ? @(errMsg) : @"");
    sqlite3_close(db);
    return path;
}

- (void)insertRuntimeRowPid:(NSInteger)pid
                       mode:(int)mode
                     status:(int)status
                heartbeatAt:(nullable NSNumber *)heartbeatAt {
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open(self.dbPath.UTF8String, &db), SQLITE_OK);
    const char *sql =
        "INSERT INTO runtime (id, pid, mode, status, started_at, heartbeat_at, last_error, last_scan_at) "
        "VALUES (1, ?, ?, ?, ?, ?, 'disk full', NULL);";
    sqlite3_stmt *stmt = NULL;
    XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, NULL), SQLITE_OK);
    sqlite3_bind_int(stmt, 1, (int)pid);
    sqlite3_bind_int(stmt, 2, mode);
    sqlite3_bind_int(stmt, 3, status);
    sqlite3_bind_int64(stmt, 4, (sqlite3_int64)([[NSDate date] timeIntervalSince1970] - 3600));
    if (heartbeatAt) {
        sqlite3_bind_int64(stmt, 5, (sqlite3_int64)heartbeatAt.intValue);
    } else {
        sqlite3_bind_null(stmt, 5);
    }
    XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE);
    sqlite3_finalize(stmt);
    sqlite3_close(db);
}

- (void)insertEventTs:(int64_t)ts
                type:(int)type
              artist:(NSString *)artist
               album:(NSString *)album
            fileType:(NSString *)fileType
          sourceType:(int)sourceType {
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open(self.dbPath.UTF8String, &db), SQLITE_OK);
    const char *sql =
        "INSERT INTO events (ts, type, artist, album, file_type, source_type, src_path, dest_path) "
        "VALUES (?, ?, ?, ?, ?, ?, '/src/a.flac', '/dst/a.flac');";
    sqlite3_stmt *stmt = NULL;
    XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, NULL), SQLITE_OK);
    sqlite3_bind_int64(stmt, 1, ts);
    sqlite3_bind_int(stmt, 2, type);
    sqlite3_bind_text(stmt, 3, artist.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(stmt, 4, album.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(stmt, 5, fileType.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_int(stmt, 6, sourceType);
    XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE);
    sqlite3_finalize(stmt);
    sqlite3_close(db);
}

#pragma mark - Availability

- (void)testMissingDatabaseIsUnavailable {
    self.dbPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                   [NSString stringWithFormat:@"bcw_missing_%@.sqlite3", [[NSUUID UUID] UUIDString]]];
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];

    XCTAssertFalse([self.store isAvailable]);
    XCTAssertNil([self.store fetchRuntimeStatus]);
    XCTAssertEqual([self.store fetchRecentAlbums:10].count, 0);
}

- (void)testCorruptDatabaseIsUnavailable {
    self.dbPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                   [NSString stringWithFormat:@"bcw_corrupt_%@.sqlite3", [[NSUUID UUID] UUIDString]]];
    NSString *garbage = @"this is not a sqlite database, just some random text that is long enough to matter";
    [[garbage dataUsingEncoding:NSUTF8StringEncoding] writeToFile:self.dbPath atomically:YES];
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];

    XCTAssertFalse([self.store isAvailable],
                   @"a file that is not a valid SQLite database must not be reported available");
    XCTAssertNil([self.store fetchRuntimeStatus]);
}

- (void)testValidDatabaseIsAvailable {
    self.dbPath = [self makeDatabaseAtTemporaryPath];
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];
    XCTAssertTrue([self.store isAvailable]);
}

#pragma mark - Runtime status

- (void)testFetchRuntimeStatus {
    self.dbPath = [self makeDatabaseAtTemporaryPath];
    [self insertRuntimeRowPid:4242 mode:1 /* watch */ status:2 /* running */
                   heartbeatAt:@((int64_t)([[NSDate date] timeIntervalSince1970] - 10))];
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];

    BCWRuntimeStatus *runtime = [self.store fetchRuntimeStatus];
    XCTAssertNotNil(runtime);
    XCTAssertEqual(runtime.pid, 4242);
    XCTAssertEqualObjects(runtime.mode, @"watch");
    XCTAssertEqualObjects(runtime.status, @"running");
    XCTAssertEqualObjects(runtime.lastError, @"disk full");
    XCTAssertNotNil(runtime.heartbeatAt);
    XCTAssertGreaterThan([runtime secondsSinceHeartbeat], 5.0);
    XCTAssertLessThan([runtime secondsSinceHeartbeat], 30.0);
    XCTAssertFalse(runtime.isStale);
}

- (void)testFetchRuntimeStatusOneshotMode {
    self.dbPath = [self makeDatabaseAtTemporaryPath];
    [self insertRuntimeRowPid:7 mode:2 /* oneshot */ status:5 /* stopped */ heartbeatAt:nil];
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];

    BCWRuntimeStatus *runtime = [self.store fetchRuntimeStatus];
    XCTAssertNotNil(runtime);
    XCTAssertEqualObjects(runtime.mode, @"oneshot");
    XCTAssertEqualObjects(runtime.status, @"stopped");
    XCTAssertNil(runtime.heartbeatAt);
}

- (void)testFetchRuntimeStatusWithNoRowIsNil {
    self.dbPath = [self makeDatabaseAtTemporaryPath];
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];
    XCTAssertNil([self.store fetchRuntimeStatus]);
}

- (void)testSecondsSinceHeartbeatWithoutHeartbeatIsMax {
    BCWRuntimeStatus *runtime = [[BCWRuntimeStatus alloc] initWithPID:1
                                                                mode:@"watch"
                                                              status:@"running"
                                                           startedAt:[NSDate date]
                                                         heartbeatAt:nil
                                                          lastScanAt:nil
                                                           lastError:nil];
    XCTAssertEqual([runtime secondsSinceHeartbeat], DBL_MAX);
    XCTAssertTrue(runtime.isStale);
}

#pragma mark - Recent albums

- (void)testFetchRecentAlbumsFiltersTypesAndOrdersByTimestamp {
    self.dbPath = [self makeDatabaseAtTemporaryPath];
    // album_copied=4, copy_failed=6, watcher_started=1 (must be filtered out)
    [self insertEventTs:100 type:4 artist:@"Artist One" album:@"Album One" fileType:@"flac" sourceType:1];
    [self insertEventTs:200 type:4 artist:@"Artist Two" album:@"Album Two" fileType:@"aac" sourceType:1];
    [self insertEventTs:250 type:1 artist:nil album:nil fileType:nil sourceType:1];
    [self insertEventTs:300 type:6 artist:@"Artist Three" album:@"Album Three" fileType:@"mp3" sourceType:2];
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];

    NSArray<BCWAlbumEvent *> *albums = [self.store fetchRecentAlbums:10];
    XCTAssertEqual(albums.count, 3, @"only album_copied and copy_failed events are expected");
    XCTAssertEqualObjects(albums[0].album, @"Album Three");
    XCTAssertEqual(albums[0].eventType, BCWEventTypeCopyFailed);
    XCTAssertEqual(albums[0].sourceType, BCWSourceTypeQobuz);
    XCTAssertEqualObjects(albums[1].album, @"Album Two");
    XCTAssertEqual(albums[1].eventType, BCWEventTypeAlbumCopied);
    XCTAssertEqualObjects(albums[2].album, @"Album One");
}

- (void)testFetchRecentAlbumsRespectsLimit {
    self.dbPath = [self makeDatabaseAtTemporaryPath];
    for (int i = 0; i < 5; i++) {
        [self insertEventTs:i type:4 artist:@"A" album:[NSString stringWithFormat:@"Album %d", i]
                  fileType:@"flac" sourceType:1];
    }
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];

    XCTAssertEqual([self.store fetchRecentAlbums:3].count, 3);
}

- (void)testFetchRecentAlbumsEmptyDatabase {
    self.dbPath = [self makeDatabaseAtTemporaryPath];
    self.store = [[BCWStateStore alloc] initWithDBPath:self.dbPath];
    XCTAssertEqual([self.store fetchRecentAlbums:10].count, 0);
}

@end
