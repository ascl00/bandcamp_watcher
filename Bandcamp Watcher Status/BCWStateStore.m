//
//  BCWStateStore.m
//  Bandcamp Watcher Status
//
//  Read-only access to daemon's SQLite state database
//

#import "BCWStateStore.h"
#import <sqlite3.h>

static NSString * const kDefaultDBRelativePath = @"Library/Application Support/bandcamp_watcher/state.sqlite3";
static NSString * const kXDGStateRelativePath = @".local/state/bandcamp_watcher/state.sqlite3";
static const NSTimeInterval kStaleThreshold = 60.0;  // 60 seconds

@implementation BCWAlbumEvent

- (instancetype)initWithTimestamp:(NSDate *)timestamp
                           artist:(NSString *)artist
                            album:(NSString *)album
                         fileType:(NSString *)fileType
                       sourceType:(BCWSourceType)sourceType
                        eventType:(BCWEventType)eventType
                       sourcePath:(NSString *)sourcePath
                         destPath:(NSString *)destPath {
    self = [super init];
    if (self) {
        _timestamp = timestamp;
        _artist = [artist copy];
        _album = [album copy];
        _fileType = [fileType copy];
        _sourceType = sourceType;
        _eventType = eventType;
        _sourcePath = [sourcePath copy];
        _destPath = [destPath copy];
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %@ - %@ (%@)>",
            NSStringFromClass([self class]),
            self.artist, self.album, self.fileType];
}

@end

@implementation BCWRuntimeStatus

- (instancetype)initWithPID:(NSInteger)pid
                       mode:(NSString *)mode
                     status:(NSString *)status
                  startedAt:(nullable NSDate *)startedAt
                heartbeatAt:(nullable NSDate *)heartbeatAt
                 lastScanAt:(nullable NSDate *)lastScanAt
                  lastError:(nullable NSString *)lastError {
    self = [super init];
    if (self) {
        _pid = pid;
        _mode = [mode copy];
        _status = [status copy];
        _startedAt = startedAt;
        _heartbeatAt = heartbeatAt;
        _lastScanAt = lastScanAt;
        _lastError = [lastError copy];
    }
    return self;
}

- (BOOL)isStale {
    return [self secondsSinceHeartbeat] > kStaleThreshold;
}

- (NSTimeInterval)secondsSinceHeartbeat {
    if (!self.heartbeatAt) return DBL_MAX;
    return [[NSDate date] timeIntervalSinceDate:self.heartbeatAt];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %@ (pid: %ld, heartbeat: %@ ago)>",
            NSStringFromClass([self class]),
            self.status, (long)self.pid,
            self.isStale ? @"stale" : [NSString stringWithFormat:@"%.0fs", [self secondsSinceHeartbeat]]];
}

@end

@interface BCWStateStore () {
    sqlite3 *_db;
}
@property (readwrite, nonatomic, copy) NSString *dbPath;
@property (readwrite, nonatomic, getter=isAvailable) BOOL available;
@end

@implementation BCWStateStore

- (instancetype)init {
    return [self initWithDBPath:nil];
}

- (instancetype)initWithDBPath:(nullable NSString *)path {
    self = [super init];
    if (self) {
        if (path) {
            _dbPath = [path copy];
        } else {
            _dbPath = [self defaultDBPath];
        }
        _available = NO;
        [self refresh];
    }
    return self;
}

- (NSString *)defaultDBPath {
    // Try XDG_STATE_HOME first, then ~/.local/state, then fallback
    NSString *home = NSHomeDirectory();
    
    // Check XDG_STATE_HOME environment
    const char *xdgState = getenv("XDG_STATE_HOME");
    if (xdgState) {
        return [[NSString stringWithUTF8String:xdgState]
                stringByAppendingPathComponent:@"bandcamp_watcher/state.sqlite3"];
    }
    
    // Fallback to ~/.local/state
    return [home stringByAppendingPathComponent:kXDGStateRelativePath];
}

- (void)refresh {
    [self closeDatabase];
    
    // Check if file exists
    NSFileManager *fm = [NSFileManager defaultManager];
    self.available = [fm fileExistsAtPath:self.dbPath];
    
    if (!self.available) {
        return;
    }
    
    // Open read-write on purpose: the daemon's DB uses WAL, and a read-only
    // connection cannot recover a WAL left behind by an unclean daemon shutdown
    // (SQLITE_READONLY_RECOVERY). We only ever issue SELECTs.
    int rc = sqlite3_open(self.dbPath.UTF8String, &_db);
    if (rc != SQLITE_OK) {
        self.available = NO;
        [self closeDatabase];
        return;
    }
    
    // sqlite3_open succeeds even for files that are not valid databases; the
    // failure would only surface later as nil results on every query. Catch it
    // here so `available` reflects reality.
    sqlite3_stmt *check = NULL;
    rc = sqlite3_prepare_v2(_db, "SELECT count(*) FROM sqlite_master;", -1, &check, NULL);
    sqlite3_finalize(check);  // no-op when prepare fails (check is NULL)
    if (rc != SQLITE_OK) {
        self.available = NO;
        NSLog(@"BCWStateStore: %@ is not a valid SQLite database", self.dbPath);
        [self closeDatabase];
        return;
    }
    
    // The daemon holds a write lock briefly while it commits; retry for up to
    // 2s (matching the daemon's own busy_timeout) instead of failing instantly.
    sqlite3_busy_timeout(_db, 2000);
}

- (void)closeDatabase {
    if (!_db) {
        return;
    }
    int rc = sqlite3_close(_db);
    if (rc != SQLITE_OK) {
        // A failed close (e.g. an outstanding statement) leaves the handle
        // open. Keep it so the next refresh retries the close instead of
        // leaking it silently.
        NSLog(@"BCWStateStore: sqlite3_close failed (%d); will retry on next refresh", rc);
        return;
    }
    _db = NULL;
}

- (void)dealloc {
    [self closeDatabase];
}

#pragma mark - Queries

- (nullable BCWRuntimeStatus *)fetchRuntimeStatus {
    if (!_db) {
        [self refresh];
        if (!_db) return nil;
    }
    
    const char *sql = "SELECT pid, mode, status, started_at, heartbeat_at, last_error, last_scan_at "
                      "FROM runtime WHERE id = 1;";
    
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(_db, sql, -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        return nil;
    }
    
    BCWRuntimeStatus *status = nil;
    
    rc = sqlite3_step(stmt);
    if (rc == SQLITE_ROW) {
        NSInteger pid = sqlite3_column_int(stmt, 0);
        
        // mode is integer enum, map to string
        int modeVal = sqlite3_column_int(stmt, 1);
        NSString *mode = (modeVal == 2) ? @"oneshot" : @"watch";
        
        // status is integer enum, map to string
        int statusVal = sqlite3_column_int(stmt, 2);
        NSString *statusStr = [self statusStringFromEnum:statusVal];
        
        // timestamps
        NSDate *startedAt = [self dateFromColumn:stmt index:3];
        NSDate *heartbeatAt = [self dateFromColumn:stmt index:4];
        
        const char *errorCStr = (const char *)sqlite3_column_text(stmt, 5);
        NSString *lastError = errorCStr ? [[NSString alloc] initWithUTF8String:errorCStr] : nil;
        
        NSDate *lastScanAt = [self dateFromColumn:stmt index:6];
        
        status = [[BCWRuntimeStatus alloc] initWithPID:pid
                                                   mode:mode
                                                 status:statusStr
                                              startedAt:startedAt
                                            heartbeatAt:heartbeatAt
                                             lastScanAt:lastScanAt
                                              lastError:lastError];
    }
    
    sqlite3_finalize(stmt);
    return status;
}

- (NSArray<BCWAlbumEvent *> *)fetchRecentAlbums:(NSUInteger)limit {
    return [self fetchRecentEventsOfTypes:@[@(BCWEventTypeAlbumCopied),
                                             @(BCWEventTypeCopyFailed)] limit:limit];
}

- (NSArray<BCWAlbumEvent *> *)fetchRecentErrors:(NSUInteger)limit {
    return [self fetchRecentEventsOfTypes:@[@(BCWEventTypeCopyFailed)] limit:limit];
}

- (NSArray<BCWAlbumEvent *> *)fetchRecentEvents:(NSUInteger)limit {
    return [self fetchRecentEventsOfTypes:nil limit:limit];
}

#pragma mark - Private

- (nullable BCWAlbumEvent *)eventFromStatement:(sqlite3_stmt *)stmt {
    NSDate *timestamp = [self dateFromColumn:stmt index:0];
    if (!timestamp) return nil;

    const char *artist = (const char *)sqlite3_column_text(stmt, 2);
    const char *album = (const char *)sqlite3_column_text(stmt, 3);
    const char *fileType = (const char *)sqlite3_column_text(stmt, 4);
    const char *sourcePath = (const char *)sqlite3_column_text(stmt, 6);
    const char *destPath = (const char *)sqlite3_column_text(stmt, 7);

    return [[BCWAlbumEvent alloc]
            initWithTimestamp:timestamp
            artist:artist ? [NSString stringWithUTF8String:artist] : @""
            album:album ? [NSString stringWithUTF8String:album] : @""
            fileType:fileType ? [NSString stringWithUTF8String:fileType] : @""
            sourceType:(BCWSourceType)sqlite3_column_int(stmt, 5)
            eventType:(BCWEventType)sqlite3_column_int(stmt, 1)
            sourcePath:sourcePath ? [NSString stringWithUTF8String:sourcePath] : @""
            destPath:destPath ? [NSString stringWithUTF8String:destPath] : @""];
}

- (NSArray<BCWAlbumEvent *> *)fetchRecentEventsOfTypes:(nullable NSArray<NSNumber *> *)types limit:(NSUInteger)limit {
    if (!_db) {
        [self refresh];
        if (!_db) return @[];
    }
    
    NSMutableString *sql = [NSMutableString stringWithString:
        @"SELECT ts, type, artist, album, file_type, source_type, src_path, dest_path FROM events"];
    if (types.count > 0) {
        NSMutableArray<NSString *> *placeholders = [NSMutableArray arrayWithCapacity:types.count];
        for (NSUInteger i = 0; i < types.count; i++) {
            [placeholders addObject:@"?"];
        }
        [sql appendFormat:@" WHERE type IN (%@)", [placeholders componentsJoinedByString:@","]];
    }
    [sql appendString:@" ORDER BY ts DESC LIMIT ?;"];

    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(_db, sql.UTF8String, -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        return @[];
    }
    
    int paramIdx = 1;
    for (NSNumber *typeNum in types) {
        sqlite3_bind_int(stmt, paramIdx++, typeNum.intValue);
    }
    sqlite3_bind_int64(stmt, paramIdx, (sqlite3_int64)limit);
    
    NSMutableArray *events = [NSMutableArray array];
    
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        BCWAlbumEvent *event = [self eventFromStatement:stmt];
        if (event) [events addObject:event];
    }
    
    sqlite3_finalize(stmt);
    return [events copy];
}

- (nullable NSDate *)dateFromColumn:(sqlite3_stmt *)stmt index:(int)index {
    sqlite3_int64 val = sqlite3_column_int64(stmt, index);
    if (val == 0) return nil;
    return [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)val];
}

- (NSString *)statusStringFromEnum:(int)status {
    switch (status) {
        case 1: return @"starting";
        case 2: return @"running";
        case 3: return @"idle";
        case 4: return @"stopping";
        case 5: return @"stopped";
        case 6: return @"error";
        default: return @"unknown";
    }
}

@end
