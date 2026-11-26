#import "Arq7Restorer.h"
#import "Arq7KeySet.h"
#import "Arq7BackupRecord.h"
#import "Arq7BlobReader.h"
#import "Arq7BlobLoc.h"
#import "Arq7Node.h"
#import "Arq7Tree.h"
#import "Arq7ThawPlanner.h"
#import "S3Service.h"
#import "TargetConnection.h"
#import "FileAttributes.h"
#import "XAttrSet.h"
#import "DataInputStream.h"
#import "BufferedInputStream.h"
#import "Item.h"
#import "ByteSize.h"
#import "Spinner.h"
#import "SHA256Hash.h"
#import "NSString_extra.h"
#include <sys/stat.h>
#include <utime.h>

// Reissue restore requests for still-needed objects this often so their
// restore windows never lapse mid-restore (extensions are billed as GETs).
#define EXTENSION_INTERVAL_SECONDS (12 * 3600)
#define MAX_FILE_ATTEMPTS (3)
#define LISTING_CONSECUTIVE_FAILURE_LIMIT (16)


@interface Arq7RestoreWorkItem : NSObject
@property (strong) Arq7Node *node;
@property (strong) NSString *destPath;
@property BOOL restored;
@property NSUInteger attempts;
@end
@implementation Arq7RestoreWorkItem
@end


@interface Arq7Restorer() {
    NSString *_planUUID;
    NSString *_folderUUID;
    TargetConnection *_conn;
    Arq7KeySet *_keySet;
    NSString *_relativePath;
    NSString *_destinationPath;
    NSString *_backupRecordId;
    int _glacierRetrievalTier;
    NSUInteger _glacierRestoreDays;
    NSUInteger _pollMinutes;
    id <TargetConnectionDelegate> _delegate;
    Arq7BlobReader *_blobReader;
    NSMutableArray *_fileItems;         // Arq7RestoreWorkItem, walk order
    NSMutableArray *_dirItems;          // Arq7RestoreWorkItem, parents before children
    NSUInteger _jobs;
    NSMutableSet *_archivedObjectPaths;     // objects seen in GLACIER/DEEP_ARCHIVE
    NSMutableSet *_nonArchivedObjectPaths;  // objects that can be read without a restore
    NSMutableSet *_readyObjectPaths;        // archived objects confirmed restored
    NSDate *_lastExtensionDate;
    Spinner *_spinner;
    NSUInteger _collectedCount;
    BOOL _sweepInProgress;                  // a background request sweep is running; guarded by @synchronized(self)
    NSLock *_progressLock;                  // guards the download progress counters below
    NSUInteger _roundFilesTotal;
    NSUInteger _roundFilesDone;
    unsigned long long _roundBytesFetched;
}
@end


@implementation Arq7Restorer

- (instancetype)initWithPlanUUID:(NSString *)thePlanUUID
                      folderUUID:(NSString *)theFolderUUID
                targetConnection:(TargetConnection *)theConn
                          keySet:(Arq7KeySet *)theKeySet
                    relativePath:(NSString *)theRelativePath
                 destinationPath:(NSString *)theDestinationPath
                  backupRecordId:(NSString *)theBackupRecordId
            glacierRetrievalTier:(int)theGlacierRetrievalTier
              glacierRestoreDays:(NSUInteger)theGlacierRestoreDays
                     pollMinutes:(NSUInteger)thePollMinutes
                            jobs:(NSUInteger)theJobs
                        delegate:(id <TargetConnectionDelegate>)theDelegate {
    if (self = [super init]) {
        _jobs = theJobs > 0 ? theJobs : 1;
        _progressLock = [[NSLock alloc] init];
        _planUUID = thePlanUUID;
        _folderUUID = theFolderUUID;
        _conn = theConn;
        _keySet = theKeySet;
        _relativePath = theRelativePath;
        _destinationPath = theDestinationPath;
        _backupRecordId = theBackupRecordId;
        _glacierRetrievalTier = theGlacierRetrievalTier;
        _glacierRestoreDays = theGlacierRestoreDays;
        _pollMinutes = thePollMinutes;
        _delegate = theDelegate;
        _spinner = [[Spinner alloc] init];
    }
    return self;
}

- (NSString *)errorDomain {
    return @"Arq7RestorerErrorDomain";
}

- (BOOL)restore:(NSError **)error {
    // Load the requested backup record, or the most recent complete one.
    Arq7BackupRecord *record = nil;
    if (_backupRecordId != nil) {
        record = [Arq7BackupRecord backupRecordWithId:_backupRecordId
                                          forPlanUUID:_planUUID
                                           folderUUID:_folderUUID
                                     targetConnection:_conn
                                               keySet:_keySet
                                             delegate:_delegate
                                                error:error];
        if (record != nil && !record.isComplete) {
            fprintf(stderr, "warning: backup record %s is incomplete (the backup did not finish); some files may be missing or unrestorable\n",
                    [_backupRecordId UTF8String]);
        }
    } else {
        record = [Arq7BackupRecord mostRecentBackupRecordForPlanUUID:_planUUID
                                                          folderUUID:_folderUUID
                                                    targetConnection:_conn
                                                              keySet:_keySet
                                                            delegate:_delegate
                                                               error:error];
    }
    if (record == nil) {
        return NO;
    }

    printf("restoring backup from %s\n", [[record.creationDate description] UTF8String]);

    _blobReader = [[Arq7BlobReader alloc] initWithPlanUUID:_planUUID
                                          targetConnection:_conn
                                                    keySet:_keySet
                                                  delegate:_delegate];

    if (record.node == nil) {
        SETNSERROR([self errorDomain], -1, @"backup record has no node (version %d — Arq5-compat records not supported in Arq7Restorer)", record.version);
        return NO;
    }

    // The root node should be a tree node.
    if (![record.node isTree]) {
        SETNSERROR([self errorDomain], -1, @"root node is not a directory");
        return NO;
    }

    // Fetch the root tree.
    Arq7Tree *rootTree = [_blobReader treeForBlobLoc:record.node.treeBlobLoc error:error];
    if (rootTree == nil) {
        return NO;
    }

    _fileItems = [NSMutableArray array];
    _dirItems = [NSMutableArray array];

    [_spinner start:@"scanning backup contents"];
    BOOL collected = [self collectWorkItemsFromRootTree:rootTree error:error];
    [_spinner stop];
    if (!collected) {
        return NO;
    }

    return [self runRestoreLoop:error];
}


#pragma mark internal

// Walks to _relativePath (if any) and gathers the file/directory work items.
- (BOOL)collectWorkItemsFromRootTree:(Arq7Tree *)rootTree error:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];

    // Walk to relative path if specified.
    if (_relativePath != nil) {
        NSString *path = _relativePath;
        if ([path hasPrefix:@"/"]) {
            path = [path substringFromIndex:1];
        }
        while ([path hasSuffix:@"/"]) {
            // A trailing slash (e.g. from shell tab completion) would otherwise
            // become a literal "/" path component.
            path = [path substringToIndex:[path length] - 1];
        }
        NSArray *components = [path pathComponents];
        Arq7Tree *currentTree = rootTree;
        BOOL collected = NO;
        for (NSUInteger i = 0; i < [components count]; i++) {
            NSString *component = [components objectAtIndex:i];
            Arq7Node *childNode = [currentTree childNodeWithName:component];
            if (childNode == nil) {
                SETNSERROR([self errorDomain], ERROR_NOT_FOUND, @"path component '%@' not found", component);
                return NO;
            }
            if ([childNode isTree]) {
                currentTree = [_blobReader treeForBlobLoc:childNode.treeBlobLoc error:error];
                if (currentTree == nil) {
                    return NO;
                }
                if (i == [components count] - 1) {
                    // Last component is a directory — collect this subtree.
                    if (![fm createDirectoryAtPath:_destinationPath withIntermediateDirectories:YES attributes:nil error:error]) {
                        return NO;
                    }
                    if (![self collectTree:currentTree toPath:_destinationPath error:error]) {
                        return NO;
                    }
                    collected = YES;
                }
            } else {
                if (i < [components count] - 1) {
                    SETNSERROR([self errorDomain], -1, @"'%@' is not a directory", component);
                    return NO;
                }
                // Last component is a file — restore just this file.
                Arq7RestoreWorkItem *item = [[Arq7RestoreWorkItem alloc] init];
                item.node = childNode;
                item.destPath = _destinationPath;
                [_fileItems addObject:item];
                collected = YES;
            }
        }
        if (!collected) {
            SETNSERROR([self errorDomain], -1, @"unable to resolve relative path '%@'", _relativePath);
            return NO;
        }
        return YES;
    }
    if (![fm createDirectoryAtPath:_destinationPath withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }
    return [self collectTree:rootTree toPath:_destinationPath error:error];
}

// Creates the directory structure and gathers file/directory work items.
- (BOOL)collectTree:(Arq7Tree *)theTree toPath:(NSString *)theDestPath error:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSString *childName in [theTree childNodeNames]) {
        Arq7Node *childNode = [theTree childNodeWithName:childName];
        if ([childNode deleted]) {
            continue;
        }
        _collectedCount++;
        if (_collectedCount % 200 == 0) {
            [_spinner setLabel:[NSString stringWithFormat:@"scanning backup contents (%lu items)", (unsigned long)_collectedCount]];
        }

        NSString *childPath = [theDestPath stringByAppendingPathComponent:childName];

        if ([childNode isTree]) {
            if (![fm createDirectoryAtPath:childPath withIntermediateDirectories:YES attributes:nil error:error]) {
                return NO;
            }
            Arq7RestoreWorkItem *dirItem = [[Arq7RestoreWorkItem alloc] init];
            dirItem.node = childNode;
            dirItem.destPath = childPath;
            [_dirItems addObject:dirItem];

            Arq7Tree *childTree = [_blobReader treeForBlobLoc:childNode.treeBlobLoc error:error];
            if (childTree == nil) {
                return NO;
            }
            if (![self collectTree:childTree toPath:childPath error:error]) {
                return NO;
            }
        } else {
            Arq7RestoreWorkItem *fileItem = [[Arq7RestoreWorkItem alloc] init];
            fileItem.node = childNode;
            fileItem.destPath = childPath;
            [_fileItems addObject:fileItem];
        }
    }
    return YES;
}

- (NSArray *)objectPathsForNode:(Arq7Node *)theNode {
    NSMutableArray *ret = [NSMutableArray array];
    for (Arq7BlobLoc *blobLoc in [theNode dataBlobLocs]) {
        [self addObjectPathForBlobLoc:blobLoc toArray:ret];
    }
    [self addObjectPathForBlobLoc:[theNode aclBlobLoc] toArray:ret];
    for (Arq7BlobLoc *blobLoc in [theNode xattrsBlobLocs]) {
        [self addObjectPathForBlobLoc:blobLoc toArray:ret];
    }
    return ret;
}

- (void)addObjectPathForBlobLoc:(Arq7BlobLoc *)theBlobLoc toArray:(NSMutableArray *)theArray {
    if (theBlobLoc == nil || theBlobLoc.relativePath == nil) {
        return;
    }
    [theArray addObject:[NSString stringWithFormat:@"%@%@", [_conn pathPrefix], theBlobLoc.relativePath]];
}

// Updates the download progress shown by the spinner. Called from download workers.
- (void)noteFetchedBytes:(unsigned long long)theBytes {
    [_progressLock lock];
    _roundBytesFetched += theBytes;
    NSString *label = [NSString stringWithFormat:@"downloading: %lu of %lu ready files done, %@ fetched this round",
                       (unsigned long)_roundFilesDone, (unsigned long)_roundFilesTotal, [ByteSize descriptionForSize:_roundBytesFetched]];
    [_progressLock unlock];
    [_spinner setLabel:label];
}

// Lists (in parallel, uncached) the directories containing theObjectPaths and returns
// objectPath -> Item for those that were found. Items carry storageClass and, on S3,
// restoreStatus. Directories that could not be listed are added to outFailedDirectories.
- (NSDictionary *)itemsForObjectPaths:(NSSet *)theObjectPaths failedDirectories:(NSMutableSet *)outFailedDirectories sampleFailure:(NSString **)outSampleFailure {
    NSMutableSet *parentDirs = [NSMutableSet set];
    for (NSString *objectPath in theObjectPaths) {
        [parentDirs addObject:[objectPath stringByDeletingLastPathComponent]];
    }
    NSArray *dirs = [parentDirs allObjects];
    NSMutableDictionary *ret = [NSMutableDictionary dictionary];
    NSLock *lock = [[NSLock alloc] init];
    __block NSUInteger listedCount = 0;
    __block NSUInteger consecutiveFailures = 0;
    __block NSString *lastFailure = nil;
    dispatch_apply([dirs count], dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t idx) {
        @autoreleasepool {
            NSString *dir = [dirs objectAtIndex:idx];
            NSDictionary *itemsByName = nil;
            NSError *myError = nil;
            // When listing after listing fails, the cause is not the individual
            // directory; stop retrying each one so the round isn't held up for long.
            [lock lock];
            int maxAttempts = consecutiveFailures >= LISTING_CONSECUTIVE_FAILURE_LIMIT ? 1 : 3;
            [lock unlock];
            for (int attempt = 1; attempt <= maxAttempts && itemsByName == nil; attempt++) {
                if (attempt > 1) {
                    [NSThread sleepForTimeInterval:3.0 * attempt];
                }
                itemsByName = [self->_conn itemsByNameWithRestoreStatusAtPath:dir targetConnectionDelegate:self->_delegate error:&myError];
            }
            [lock lock];
            if (itemsByName == nil) {
                HSLogWarn(@"unable to list %@: %@", dir, myError);
                [outFailedDirectories addObject:dir];
                consecutiveFailures++;
                lastFailure = [myError localizedDescription];
            } else {
                consecutiveFailures = 0;
                for (NSString *name in itemsByName) {
                    NSString *itemPath = [dir stringByAppendingPathComponent:name];
                    if ([theObjectPaths containsObject:itemPath]) {
                        [ret setObject:[itemsByName objectForKey:name] forKey:itemPath];
                    }
                }
            }
            listedCount++;
            NSString *label = [NSString stringWithFormat:@"checking restore status (%lu of %lu directories)", (unsigned long)listedCount, (unsigned long)[dirs count]];
            [lock unlock];
            [self->_spinner setLabel:label];
        }
    });
    if (outSampleFailure != NULL) {
        *outSampleFailure = lastFailure;
    }
    return ret;
}

// Issues restore requests for theObjectPaths on a background queue (one sweep at a
// time) so that status checks and downloads continue meanwhile. Returns NO if a sweep
// is already running.
- (BOOL)startBackgroundSweepOfObjectPaths:(NSArray *)theObjectPaths description:(NSString *)theDescription {
    @synchronized(self) {
        if (_sweepInProgress) {
            return NO;
        }
        _sweepInProgress = YES;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        unsigned long long requested = 0;
        unsigned long long alreadyRestoring = 0;
        unsigned long long failed = 0;
        NSString *sampleFailure = nil;
        [Arq7ThawRequester requestRestoreOfObjectPaths:theObjectPaths
                                      targetConnection:self->_conn
                                                  days:self->_glacierRestoreDays
                                                  tier:self->_glacierRetrievalTier
                                          showProgress:NO
                                             requested:&requested
                                     alreadyInProgress:&alreadyRestoring
                                                failed:&failed
                                         sampleFailure:&sampleFailure];
        [self->_spinner printLine:[NSString stringWithFormat:@"%@ finished: %llu newly requested, %llu already thawed (window extended) or still thawing, %llu failed",
                                   theDescription, requested, alreadyRestoring, failed]];
        if (failed > 0) {
            [self->_spinner printLine:[NSString stringWithFormat:@"  the failed requests will be re-issued after the next status check; most recent error: %@", sampleFailure]];
        }
        @synchronized(self) {
            self->_sweepInProgress = NO;
        }
    });
    return YES;
}

// Restores theItems with up to _jobs downloads in parallel. Failed items get their
// attempt count bumped and are returned.
- (NSArray *)restoreItemsInParallel:(NSArray *)theItems restoredBytes:(unsigned long long *)outRestoredBytes {
    [_progressLock lock];
    _roundFilesTotal = [theItems count];
    _roundFilesDone = 0;
    _roundBytesFetched = 0;
    [_progressLock unlock];

    NSMutableArray *failedItems = [NSMutableArray array];
    __block unsigned long long restoredBytes = 0;
    NSLock *resultLock = [[NSLock alloc] init];
    dispatch_semaphore_t slots = dispatch_semaphore_create((long)_jobs);
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    for (Arq7RestoreWorkItem *item in theItems) {
        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
        dispatch_group_async(group, queue, ^{
            @autoreleasepool {
                NSError *fileError = nil;
                BOOL ok = [self restoreFile:item.node toPath:item.destPath error:&fileError];
                [resultLock lock];
                if (ok) {
                    item.restored = YES;
                    restoredBytes += [item.node isSparse] ? [item.node sparseLogicalSize] : [item.node itemSize];
                } else {
                    item.attempts++;
                    [failedItems addObject:item];
                    [self->_spinner printLine:[NSString stringWithFormat:@"error restoring %@: %@", item.destPath, [fileError localizedDescription]]];
                    if (item.attempts >= MAX_FILE_ATTEMPTS) {
                        [self->_spinner printLine:[NSString stringWithFormat:@"giving up on %@ after %d attempts", item.destPath, MAX_FILE_ATTEMPTS]];
                    }
                }
                [resultLock unlock];
                [self->_progressLock lock];
                self->_roundFilesDone++;
                [self->_progressLock unlock];
            }
            dispatch_semaphore_signal(slots);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    if (outRestoredBytes != NULL) {
        *outRestoredBytes = restoredBytes;
    }
    return failedItems;
}

- (BOOL)isArchivedStorageClass:(NSString *)theStorageClass {
    return [theStorageClass isEqualToString:@"GLACIER"] || [theStorageClass isEqualToString:@"DEEP_ARCHIVE"];
}

/*
 The restore loop. Each round:
   1. lists the directories of the objects still needed, which reports for every object
      whether it is archived and whether its restore is done, in progress or not requested;
   2. requests restores (in the background) for archived objects with none requested;
   3. downloads, in parallel, every file whose objects are all readable;
   4. keeps restored copies from expiring by extending them every 12 hours.
 Files become downloadable as soon as their objects thaw, including objects thawed by an
 earlier run, without waiting for the request sweep to finish.
*/
- (BOOL)runRestoreLoop:(NSError **)error {
    NSDate *startDate = [NSDate date];
    NSUInteger restoredTotal = 0;           // files downloaded and written by this run
    NSUInteger alreadyPresentTotal = 0;     // files skipped because they were already restored
    unsigned long long restoredBytesTotal = 0;
    _archivedObjectPaths = [NSMutableSet set];
    _nonArchivedObjectPaths = [NSMutableSet set];
    _readyObjectPaths = [NSMutableSet set];
    _lastExtensionDate = [NSDate date];

    // Resume support: a file already present with the expected size is considered done.
    [_spinner start:@"checking for files already restored"];
    for (Arq7RestoreWorkItem *item in _fileItems) {
        @autoreleasepool {
            unsigned long long expectedSize = [item.node isSparse] ? [item.node sparseLogicalSize] : [item.node itemSize];
            NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:item.destPath error:NULL];
            if (attributes != nil
                && [[attributes fileType] isEqualToString:NSFileTypeRegular]
                && [attributes fileSize] == expectedSize) {
                item.restored = YES;
                alreadyPresentTotal++;
            }
        }
    }
    [_spinner stop];
    printf("%lu files to restore; %lu already present and skipped\n",
           (unsigned long)([_fileItems count] - alreadyPresentTotal), (unsigned long)alreadyPresentTotal);
    fflush(stdout);

    NSUInteger round = 0;
    NSUInteger permanentFailures = 0;
    while (YES) {
        round++;
        NSUInteger restoredThisRound = 0;
        NSUInteger waitingCount = 0;
        @autoreleasepool {
            // Files still to restore, and the objects they need.
            NSMutableArray *pendingItems = [NSMutableArray array];
            NSMutableSet *neededObjectPaths = [NSMutableSet set];
            permanentFailures = 0;
            for (Arq7RestoreWorkItem *item in _fileItems) {
                if (item.restored) {
                    continue;
                }
                if (item.attempts >= MAX_FILE_ATTEMPTS) {
                    permanentFailures++;
                    continue;
                }
                [pendingItems addObject:item];
                [neededObjectPaths addObjectsFromArray:[self objectPathsForNode:item.node]];
            }
            if ([pendingItems count] == 0) {
                break;
            }

            // 1. Find out the state of every needed object we can't already read.
            NSMutableSet *objectPathsToCheck = [NSMutableSet setWithSet:neededObjectPaths];
            [objectPathsToCheck minusSet:_nonArchivedObjectPaths];
            [objectPathsToCheck minusSet:_readyObjectPaths];
            if ([objectPathsToCheck count] > 0) {
                [_spinner start:@"checking restore status"];
                NSMutableSet *failedDirectories = [NSMutableSet set];
                NSString *listingFailure = nil;
                NSDictionary *itemsByObjectPath = [self itemsForObjectPaths:objectPathsToCheck failedDirectories:failedDirectories sampleFailure:&listingFailure];
                [_spinner stop];

                NSMutableArray *objectPathsToRequest = [NSMutableArray array];
                NSUInteger thawingCount = 0;
                NSUInteger unknownCount = 0;
                for (NSString *objectPath in objectPathsToCheck) {
                    Item *objectItem = [itemsByObjectPath objectForKey:objectPath];
                    if (objectItem == nil) {
                        if ([failedDirectories containsObject:[objectPath stringByDeletingLastPathComponent]]) {
                            unknownCount++;     // couldn't list it this round; check again next round
                        } else {
                            // Not in the listing at all; let the download report the real error.
                            [_nonArchivedObjectPaths addObject:objectPath];
                        }
                        continue;
                    }
                    if (![self isArchivedStorageClass:[objectItem storageClass]]) {
                        [_nonArchivedObjectPaths addObject:objectPath];
                        continue;
                    }
                    [_archivedObjectPaths addObject:objectPath];
                    if ([[objectItem restoreStatus] isEqualToString:kItemRestoreStatusRestored]) {
                        [_readyObjectPaths addObject:objectPath];
                    } else if ([[objectItem restoreStatus] isEqualToString:kItemRestoreStatusInProgress]) {
                        thawingCount++;
                    } else {
                        [objectPathsToRequest addObject:objectPath];
                    }
                }

                // 2. Request restores for archived objects that have none, in the background.
                BOOL sweepStarted = NO;
                if ([objectPathsToRequest count] > 0) {
                    sweepStarted = [self startBackgroundSweepOfObjectPaths:objectPathsToRequest
                                                               description:[NSString stringWithFormat:@"restore requests for %lu objects", (unsigned long)[objectPathsToRequest count]]];
                }
                NSMutableSet *thawedAndNeeded = [NSMutableSet setWithSet:neededObjectPaths];
                [thawedAndNeeded intersectSet:_readyObjectPaths];
                if ([_archivedObjectPaths count] > 0 || unknownCount > 0) {
                    printf("round %lu (%.1f hours elapsed): %lu objects thawed, %lu thawing, %lu not yet requested%s\n",
                           (unsigned long)round, -[startDate timeIntervalSinceNow] / 3600.0,
                           (unsigned long)[thawedAndNeeded count], (unsigned long)thawingCount, (unsigned long)[objectPathsToRequest count],
                           [objectPathsToRequest count] == 0 ? "" : (sweepStarted ? " (requesting them in the background)" : " (request sweep still running)"));
                }
                if (unknownCount > 0) {
                    printf("  status unknown for %lu objects: %lu directories could not be listed and will be re-checked next round; most recent error: %s\n",
                           (unsigned long)unknownCount, (unsigned long)[failedDirectories count], [listingFailure UTF8String]);
                }
                fflush(stdout);
            }

            // 3. Download every file whose objects are all readable.
            NSMutableArray *readyItems = [NSMutableArray array];
            for (Arq7RestoreWorkItem *item in pendingItems) {
                BOOL ready = YES;
                for (NSString *objectPath in [self objectPathsForNode:item.node]) {
                    if (![_nonArchivedObjectPaths containsObject:objectPath] && ![_readyObjectPaths containsObject:objectPath]) {
                        ready = NO;
                        break;
                    }
                }
                if (ready) {
                    [readyItems addObject:item];
                }
            }
            waitingCount = [pendingItems count] - [readyItems count];
            if ([readyItems count] > 0) {
                [_spinner start:[NSString stringWithFormat:@"downloading %lu ready files", (unsigned long)[readyItems count]]];
                unsigned long long roundBytes = 0;
                NSArray *failedItems = [self restoreItemsInParallel:readyItems restoredBytes:&roundBytes];
                [_spinner stop];
                restoredThisRound = [readyItems count] - [failedItems count];
                restoredTotal += restoredThisRound;
                restoredBytesTotal += roundBytes;
                // A download may have failed because an object isn't actually readable any
                // more (its restored copy expired): forget what we believed about the failed
                // files' objects so the next round's listing decides again.
                for (Arq7RestoreWorkItem *item in failedItems) {
                    for (NSString *objectPath in [self objectPathsForNode:item.node]) {
                        if ([_archivedObjectPaths containsObject:objectPath]) {
                            [_readyObjectPaths removeObject:objectPath];
                        }
                    }
                    if (item.attempts < MAX_FILE_ATTEMPTS) {
                        waitingCount++;
                    }
                }
            }

            // 4. Keep restored copies of still-needed objects from expiring.
            if (waitingCount > 0 && -[_lastExtensionDate timeIntervalSinceNow] >= EXTENSION_INTERVAL_SECONDS) {
                NSMutableSet *objectPathsToExtend = [NSMutableSet set];
                for (Arq7RestoreWorkItem *item in _fileItems) {
                    if (item.restored || item.attempts >= MAX_FILE_ATTEMPTS) {
                        continue;
                    }
                    for (NSString *objectPath in [self objectPathsForNode:item.node]) {
                        if ([_readyObjectPaths containsObject:objectPath]) {
                            [objectPathsToExtend addObject:objectPath];
                        }
                    }
                }
                if ([objectPathsToExtend count] == 0) {
                    _lastExtensionDate = [NSDate date];
                } else if ([self startBackgroundSweepOfObjectPaths:[objectPathsToExtend allObjects]
                                                       description:[NSString stringWithFormat:@"restore window extension for %lu thawed objects", (unsigned long)[objectPathsToExtend count]]]) {
                    printf("extending the restore window of %lu thawed objects in the background\n", (unsigned long)[objectPathsToExtend count]);
                    fflush(stdout);
                    _lastExtensionDate = [NSDate date];
                }
            }
        }

        if (restoredThisRound > 0) {
            // Progress was made; more objects may have thawed meanwhile, so check again right away.
            printf("round %lu (%.1f hours elapsed): restored %lu files; %lu still waiting\n",
                   (unsigned long)round, -[startDate timeIntervalSinceNow] / 3600.0,
                   (unsigned long)restoredThisRound, (unsigned long)waitingCount);
            fflush(stdout);
            continue;
        }
        if (waitingCount == 0) {
            continue;   // nothing left that can be retried; the next pass ends the loop
        }
        NSUInteger secondsRemaining = _pollMinutes * 60;
        [_spinner start:@""];
        while (secondsRemaining > 0) {
            [_spinner setLabel:[NSString stringWithFormat:@"%lu file%s waiting on thaw; next check in %lu:%02lu",
                                (unsigned long)waitingCount, waitingCount == 1 ? "" : "s",
                                (unsigned long)(secondsRemaining / 60), (unsigned long)(secondsRemaining % 60)]];
            [NSThread sleepForTimeInterval:1.0];
            secondsRemaining--;
        }
        [_spinner stop];
    }

    [self applyCollectedDirectoryMetadata];
    printf("\nrestore %s after %.1f hours: %lu of %lu files accounted for\n"
           "  %lu restored by this run (%s)\n"
           "  %lu already present and skipped\n"
           "  %lu failed\n"
           "  %lu folders\n",
           permanentFailures > 0 ? "finished WITH FAILURES" : "complete",
           -[startDate timeIntervalSinceNow] / 3600.0,
           (unsigned long)(restoredTotal + alreadyPresentTotal), (unsigned long)[_fileItems count],
           (unsigned long)restoredTotal, [[ByteSize descriptionForSize:restoredBytesTotal] UTF8String],
           (unsigned long)alreadyPresentTotal,
           (unsigned long)permanentFailures,
           (unsigned long)[_dirItems count]);
    fflush(stdout);
    if (permanentFailures > 0) {
        SETNSERROR([self errorDomain], -1, @"%lu files could not be restored", (unsigned long)permanentFailures);
        return NO;
    }
    return YES;
}

// Applies directory metadata deepest-first so parent mtimes aren't disturbed afterward.
- (void)applyCollectedDirectoryMetadata {
    for (Arq7RestoreWorkItem *dirItem in [_dirItems reverseObjectEnumerator]) {
        NSError *myError = nil;
        if (![self applyMetadata:dirItem.node toPath:dirItem.destPath isDirectory:YES error:&myError]) {
            HSLogError(@"failed to apply metadata to %@: %@", dirItem.destPath, myError);
            // Non-fatal: continue.
        }
    }
}

- (BOOL)restoreFile:(Arq7Node *)theNode toPath:(NSString *)thePath error:(NSError **)error {
    // Assemble file data from dataBlobLocs into a hidden temporary file beside the
    // destination, and rename it into place only once all of its data is written.
    // An interrupted restore therefore never leaves a partial file under the real
    // name (which the resume check, comparing sizes only, could mistake for done).
    // The temporary name is derived from the file name, so a re-run reuses it.
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *finalPath = thePath;
    NSData *nameHash = [SHA256Hash hashData:[[finalPath lastPathComponent] dataUsingEncoding:NSUTF8StringEncoding]];
    NSString *tempName = [NSString stringWithFormat:@".arq_restore-%@.partial", [[NSString hexStringWithData:nameHash] substringToIndex:16]];
    thePath = [[finalPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:tempName];

    if (![fm createFileAtPath:thePath contents:nil attributes:nil]) {
        // File may already exist; open it for writing.
    }

    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:thePath];
    if (fh == nil) {
        // Try creating it.
        if (![[NSData data] writeToFile:thePath options:0 error:error]) {
            return NO;
        }
        fh = [NSFileHandle fileHandleForWritingAtPath:thePath];
    }
    if (fh == nil) {
        SETNSERROR([self errorDomain], -1, @"failed to open %@ for writing", thePath);
        return NO;
    }

    BOOL success = YES;
    NSError *blobError = nil;   // strong: must outlive the per-blob autorelease pools
    if ([theNode isSparse]) {
        // Sparse file (Tree version >= 4): the data blobs contain only the non-hole
        // regions; the holes list gives the zero ranges. Seeking past written data
        // leaves zero-filled ranges, which APFS stores sparsely.
        NSArray *holes = [theNode holes];
        NSUInteger holeIndex = 0;
        unsigned long long logicalOffset = 0;
        for (Arq7BlobLoc *blobLoc in [theNode dataBlobLocs]) {
            // Drain per blob: without this, every blob of the file (plus its encrypted
            // and compressed copies) stays in memory until the whole file is written.
            @autoreleasepool {
            NSData *blobData = [_blobReader dataForBlobLoc:blobLoc error:&blobError];
            if (blobData == nil) {
                success = NO;
                break;
            }
            [self noteFetchedBytes:[blobLoc length]];
            NSUInteger dataOffset = 0;
            while (dataOffset < [blobData length]) {
                while (holeIndex < [holes count]
                       && [[[holes objectAtIndex:holeIndex] objectAtIndex:0] unsignedLongLongValue] <= logicalOffset) {
                    unsigned long long holeOffset = [[[holes objectAtIndex:holeIndex] objectAtIndex:0] unsignedLongLongValue];
                    unsigned long long holeLength = [[[holes objectAtIndex:holeIndex] objectAtIndex:1] unsignedLongLongValue];
                    if (holeOffset + holeLength > logicalOffset) {
                        logicalOffset = holeOffset + holeLength;
                    }
                    holeIndex++;
                }
                unsigned long long nextBoundary = holeIndex < [holes count]
                    ? [[[holes objectAtIndex:holeIndex] objectAtIndex:0] unsignedLongLongValue]
                    : ULLONG_MAX;
                NSUInteger writeLength = (NSUInteger)MIN((unsigned long long)([blobData length] - dataOffset), nextBoundary - logicalOffset);
                [fh seekToFileOffset:logicalOffset];
                [fh writeData:[blobData subdataWithRange:NSMakeRange(dataOffset, writeLength)]];
                logicalOffset += writeLength;
                dataOffset += writeLength;
            }
            }
        }
        if (success) {
            [fh truncateFileAtOffset:[theNode sparseLogicalSize]];
        }
    } else {
        for (Arq7BlobLoc *blobLoc in [theNode dataBlobLocs]) {
            @autoreleasepool {
                NSData *blobData = [_blobReader dataForBlobLoc:blobLoc error:&blobError];
                if (blobData == nil) {
                    success = NO;
                    break;
                }
                [self noteFetchedBytes:[blobLoc length]];
                [fh writeData:blobData];
            }
        }
    }
    [fh closeFile];

    if (!success) {
        [fm removeItemAtPath:thePath error:NULL];
        if (error != NULL) {
            *error = blobError;
        }
        return NO;
    }

    // Restore extended attributes.
    for (Arq7BlobLoc *xattrBlobLoc in [theNode xattrsBlobLocs]) {
        NSData *xattrData = [_blobReader dataForBlobLoc:xattrBlobLoc error:error];
        if (xattrData == nil) {
            HSLogError(@"failed to read xattr blob for %@", thePath);
            continue;
        }
        DataInputStream *dis = [[DataInputStream alloc] initWithData:xattrData description:@"xattrs"];
        BufferedInputStream *bis = [[BufferedInputStream alloc] initWithUnderlyingStream:dis];
        NSError *myError = nil;
        XAttrSet *xattrSet = [[XAttrSet alloc] initWithBufferedInputStream:bis error:&myError];
        if (xattrSet != nil) {
            [xattrSet applyToFile:thePath error:&myError];
        }
    }

    // The data and extended attributes are complete: move the file into place.
    // (Metadata is applied afterwards because a locked file can't be renamed.)
    if (rename([thePath fileSystemRepresentation], [finalPath fileSystemRepresentation]) != 0) {
        int errnum = errno;
        [fm removeItemAtPath:thePath error:NULL];
        SETNSERROR([self errorDomain], -1, @"failed to move restored file into place at %@: %s", finalPath, strerror(errnum));
        return NO;
    }
    thePath = finalPath;

    // Apply file metadata.
    if (![self applyMetadata:theNode toPath:thePath isDirectory:NO error:error]) {
        HSLogError(@"failed to apply metadata to %@", thePath);
        // Non-fatal.
    }

    [_spinner printLine:[NSString stringWithFormat:@"restored %@", thePath]];
    return YES;
}

- (BOOL)applyMetadata:(Arq7Node *)theNode toPath:(NSString *)thePath isDirectory:(BOOL)isDirectory error:(NSError **)error {
    // Apply Unix permissions.
    if (theNode.mac_st_mode != 0) {
        NSError *myError = nil;
        if (![FileAttributes applyMode:theNode.mac_st_mode toPath:thePath isDirectory:isDirectory error:&myError]) {
            HSLogError(@"applyMode failed for %@: %@", thePath, myError);
        }
    }

    // Apply UID/GID.
    if (theNode.mac_st_uid != 0 || theNode.mac_st_gid != 0) {
        NSError *myError = nil;
        if (![FileAttributes applyUID:theNode.mac_st_uid gid:theNode.mac_st_gid toPath:thePath error:&myError]) {
            HSLogError(@"applyUID:gid: failed for %@: %@", thePath, myError);
        }
    }

    // Apply flags.
    if (theNode.mac_st_flags != 0) {
        NSError *myError = nil;
        if (![FileAttributes applyFlags:theNode.mac_st_flags toPath:thePath error:&myError]) {
            HSLogError(@"applyFlags failed for %@: %@", thePath, myError);
        }
    }

    // Apply mtime.
    if (theNode.modificationTime_sec != 0) {
        NSError *myError = nil;
        if (![FileAttributes applyMTimeSec:theNode.modificationTime_sec
                                 mTimeNSec:theNode.modificationTime_nsec
                                    toPath:thePath
                                     error:&myError]) {
            HSLogError(@"applyMTimeSec failed for %@: %@", thePath, myError);
        }
    }

    return YES;
}
@end
