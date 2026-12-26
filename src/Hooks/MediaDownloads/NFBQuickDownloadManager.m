#import "NFBQuickDownloadManager.h"
#import <Photos/Photos.h>
#import <QuartzCore/QuartzCore.h>

typedef NS_ENUM(NSInteger, NFBDownloadState) {
    NFBDownloadStateDownloading = 0,
    NFBDownloadStatePaused = 1,
    NFBDownloadStateSaving = 2,
    NFBDownloadStateCompleted = 3,
    NFBDownloadStateFailed = 4,
};

@interface NFBDownloadItem : NSObject
@property (nonatomic, copy) NSString* identifier;
@property (nonatomic, strong) NSURL* videoURL;
@property (nonatomic, strong, nullable) NSURL* thumbnailURL;
@property (nonatomic, strong, nullable) UIImage* thumbnailImage;
@property (nonatomic, assign) int64_t bytesWritten;
@property (nonatomic, assign) int64_t totalBytesExpected;
@property (nonatomic, assign) NFBDownloadState state;
@property (nonatomic, assign) BOOL autoPausedBySystem;
@property (nonatomic, strong, nullable) NSData* resumeData;
@property (nonatomic, strong, nullable) NSURLSessionDownloadTask* task;
@end

@implementation NFBDownloadItem
@end

@interface NFBDownloadRowCell : UITableViewCell
@property (nonatomic, strong) UIImageView* thumbView;
@property (nonatomic, strong) UILabel* statusLabel;
@property (nonatomic, strong) UILabel* sizeLabel;
@property (nonatomic, strong) UIProgressView* progressView;
@property (nonatomic, strong) UIButton* actionButton;
@property (nonatomic, copy, nullable) void (^onActionTap)(void);
@end

@implementation NFBDownloadRowCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString*)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        _thumbView = [[UIImageView alloc] init];
        _thumbView.translatesAutoresizingMaskIntoConstraints = NO;
        _thumbView.contentMode = UIViewContentModeScaleAspectFill;
        _thumbView.clipsToBounds = YES;
        _thumbView.layer.cornerRadius = 8.0;
        _thumbView.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
        [self.contentView addSubview:_thumbView];

        _statusLabel = [[UILabel alloc] init];
        _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _statusLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        _statusLabel.textColor = [UIColor whiteColor];
        [self.contentView addSubview:_statusLabel];

        _sizeLabel = [[UILabel alloc] init];
        _sizeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _sizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular];
        _sizeLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.78];
        [self.contentView addSubview:_sizeLabel];

        _progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _progressView.translatesAutoresizingMaskIntoConstraints = NO;
        _progressView.trackTintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.18];
        _progressView.progressTintColor = [UIColor systemOrangeColor];
        [self.contentView addSubview:_progressView];

        _actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _actionButton.translatesAutoresizingMaskIntoConstraints = NO;
        _actionButton.tintColor = [UIColor whiteColor];
        _actionButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.14];
        _actionButton.layer.cornerRadius = 15.0;
        [_actionButton addTarget:self action:@selector(handleAction) forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_actionButton];

        [NSLayoutConstraint activateConstraints:@[
            [_thumbView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12.0],
            [_thumbView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_thumbView.widthAnchor constraintEqualToConstant:44.0],
            [_thumbView.heightAnchor constraintEqualToConstant:44.0],

            [_actionButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12.0],
            [_actionButton.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_actionButton.widthAnchor constraintEqualToConstant:30.0],
            [_actionButton.heightAnchor constraintEqualToConstant:30.0],

            [_statusLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:9.0],
            [_statusLabel.leadingAnchor constraintEqualToAnchor:_thumbView.trailingAnchor constant:10.0],
            [_statusLabel.trailingAnchor constraintEqualToAnchor:_actionButton.leadingAnchor constant:-8.0],

            [_sizeLabel.topAnchor constraintEqualToAnchor:_statusLabel.bottomAnchor constant:2.0],
            [_sizeLabel.leadingAnchor constraintEqualToAnchor:_statusLabel.leadingAnchor],
            [_sizeLabel.trailingAnchor constraintEqualToAnchor:_statusLabel.trailingAnchor],

            [_progressView.topAnchor constraintEqualToAnchor:_sizeLabel.bottomAnchor constant:5.0],
            [_progressView.leadingAnchor constraintEqualToAnchor:_statusLabel.leadingAnchor],
            [_progressView.trailingAnchor constraintEqualToAnchor:_statusLabel.trailingAnchor],
            [_progressView.heightAnchor constraintEqualToConstant:3.0],
        ]];
    }
    return self;
}

- (void)handleAction {
    if (self.onActionTap) {
        self.onActionTap();
    }
}

@end

@interface NFBQuickDownloadManager () <NSURLSessionDownloadDelegate, UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) NSURLSession* downloadSession;
@property (nonatomic, strong) NSMutableArray<NFBDownloadItem*>* items;
@property (nonatomic, strong) NSByteCountFormatter* byteFormatter;

// Dynamic Island UI
@property (nonatomic, strong, nullable) UIView* containerView;
@property (nonatomic, strong, nullable) UIView* pillView;
@property (nonatomic, strong, nullable) UIImageView* pillThumbView;
@property (nonatomic, strong, nullable) UILabel* pillTitleLabel;
@property (nonatomic, strong, nullable) UILabel* pillDetailLabel;
@property (nonatomic, strong, nullable) UIProgressView* pillProgressView;
@property (nonatomic, strong, nullable) UIButton* expandButton;
@property (nonatomic, strong, nullable) UIView* drawerView;
@property (nonatomic, strong, nullable) UITableView* tableView;
@property (nonatomic, strong, nullable) NSLayoutConstraint* drawerHeightConstraint;

@property (nonatomic, assign) BOOL isExpanded;
@property (nonatomic, assign) BOOL wasDownloading;
@property (nonatomic, assign) CFTimeInterval lastSampleTime;
@property (nonatomic, assign) double lastSampleBytes;
@property (nonatomic, assign) double smoothedBytesPerSec;
@property (nonatomic, assign) CFTimeInterval lastUIUpdateTime;
@property (nonatomic, strong, nullable) NSTimer* autoHideTimer;
@property (nonatomic, assign) UIBackgroundTaskIdentifier bgTaskId;
@end

@implementation NFBQuickDownloadManager

+ (instancetype)sharedManager {
    static NFBQuickDownloadManager* instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[NFBQuickDownloadManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _items = [NSMutableArray array];

        _bgTaskId = UIBackgroundTaskInvalid;
        NSURLSessionConfiguration* config =
            [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:@"com.nfb.quickdownloads.bg"];
        if (!config) {
            config = [NSURLSessionConfiguration defaultSessionConfiguration];
        }
        config.discretionary = NO;
        config.sessionSendsLaunchEvents = YES;
        config.HTTPMaximumConnectionsPerHost = 4;
        config.timeoutIntervalForRequest = 30.0;
        config.timeoutIntervalForResource = 3600.0;
        _downloadSession = [NSURLSession sessionWithConfiguration:config
                                                         delegate:self
                                                    delegateQueue:[NSOperationQueue mainQueue]];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];

        _byteFormatter = [[NSByteCountFormatter alloc] init];
        _byteFormatter.allowedUnits = NSByteCountFormatterUseKB | NSByteCountFormatterUseMB | NSByteCountFormatterUseGB;
        _byteFormatter.countStyle = NSByteCountFormatterCountStyleFile;
        _byteFormatter.includesUnit = YES;
        _byteFormatter.adaptive = YES;
    }
    return self;
}

#pragma mark - Public API

- (void)enqueueDownloadWithVideoURL:(NSURL*)videoURL thumbnailURL:(nullable NSURL*)thumbnailURL {
    if (!videoURL) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        // Avoid duplicate active download of the exact same URL
        for (NFBDownloadItem* existing in self.items) {
            if ([existing.videoURL.absoluteString isEqualToString:videoURL.absoluteString] &&
                (existing.state == NFBDownloadStateDownloading || existing.state == NFBDownloadStateSaving)) {
                [self refreshUIForced:YES];
                return;
            }
        }

        NFBDownloadItem* item = [[NFBDownloadItem alloc] init];
        item.identifier = NSUUID.UUID.UUIDString;
        item.videoURL = videoURL;
        item.thumbnailURL = thumbnailURL;
        item.state = NFBDownloadStateDownloading;

        [self.items insertObject:item atIndex:0];
        if (self.items.count > 25) {
            [self.items removeLastObject];
        }

        if (thumbnailURL) {
            [self fetchThumbnailForItem:item];
        }

        NSURLSessionDownloadTask* task = [self.downloadSession downloadTaskWithURL:videoURL];
        task.taskDescription = item.identifier;
        item.task = task;
        item.autoPausedBySystem = NO;
        [self ensureBackgroundTaskRunning];
        [task resume];

        [self.autoHideTimer invalidate];
        self.autoHideTimer = nil;
        [self refreshUIForced:YES];
    });
}

- (void)toggleDrawerExpanded {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isExpanded = !self.isExpanded;
        [self.autoHideTimer invalidate];
        self.autoHideTimer = nil;
        [self updateDrawerLayoutAnimated:YES];
        [self.tableView reloadData];
    });
}

#pragma mark - Thumbnail Loader

- (void)fetchThumbnailForItem:(NFBDownloadItem*)item {
    if (!item.thumbnailURL) return;
    NSURL* url = item.thumbnailURL;
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
        if (!data || error) return;
        UIImage* image = [UIImage imageWithData:data];
        if (!image) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            item.thumbnailImage = image;
            [self refreshUIForced:YES];
        });
    }] resume];
}

#pragma mark - Pause / Resume

- (void)togglePauseForItem:(NFBDownloadItem*)item {
    if (item.state == NFBDownloadStateDownloading && item.task) {
        item.state = NFBDownloadStatePaused;
        NSURLSessionDownloadTask* task = item.task;
        item.task = nil;
        [task cancelByProducingResumeData:^(NSData* resumeData) {
            dispatch_async(dispatch_get_main_queue(), ^{
                item.resumeData = resumeData;
                [self refreshUIForced:YES];
            });
        }];
        [self refreshUIForced:YES];
    } else if (item.state == NFBDownloadStatePaused || item.state == NFBDownloadStateFailed) {
        item.state = NFBDownloadStateDownloading;
        NSURLSessionDownloadTask* newTask = nil;
        if (item.resumeData.length > 0) {
            newTask = [self.downloadSession downloadTaskWithResumeData:item.resumeData];
            item.resumeData = nil;
        } else {
            item.bytesWritten = 0;
            newTask = [self.downloadSession downloadTaskWithURL:item.videoURL];
        }
        newTask.taskDescription = item.identifier;
        item.task = newTask;
        item.autoPausedBySystem = NO;
        [self ensureBackgroundTaskRunning];
        [newTask resume];
        [self refreshUIForced:YES];
    }
}

#pragma mark - NSURLSessionDownloadDelegate

- (void)ensureBackgroundTaskRunning {
    if (self.bgTaskId != UIBackgroundTaskInvalid) return;
    __weak typeof(self) weakSelf = self;
    self.bgTaskId = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"NFBQuickDownloads"
                                                                 expirationHandler:^{
        [weakSelf endBackgroundTaskIfNeededForce:YES];
    }];
}

- (void)endBackgroundTaskIfNeededForce:(BOOL)force {
    if (self.bgTaskId == UIBackgroundTaskInvalid) return;
    if (!force) {
        for (NFBDownloadItem* item in self.items) {
            if (item.state == NFBDownloadStateDownloading || item.state == NFBDownloadStateSaving) {
                return;
            }
        }
    }
    UIBackgroundTaskIdentifier tid = self.bgTaskId;
    self.bgTaskId = UIBackgroundTaskInvalid;
    [[UIApplication sharedApplication] endBackgroundTask:tid];
}

- (void)handleAppDidBecomeActive {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NFBDownloadItem* item in self.items) {
            if (item.state == NFBDownloadStatePaused && item.autoPausedBySystem) {
                [self togglePauseForItem:item];
            }
        }
        [self refreshUIForced:YES];
    });
}

- (nullable NFBDownloadItem*)itemForTask:(NSURLSessionTask*)task {
    for (NFBDownloadItem* item in self.items) {
        if (item.task == task ||
            (task.taskDescription.length > 0 && [item.identifier isEqualToString:task.taskDescription])) {
            return item;
        }
    }
    return nil;
}

- (void)URLSession:(NSURLSession*)session
                 downloadTask:(NSURLSessionDownloadTask*)downloadTask
                 didWriteData:(int64_t)bytesWritten
            totalBytesWritten:(int64_t)totalBytesWritten
    totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    NFBDownloadItem* item = [self itemForTask:downloadTask];
    if (!item) return;

    item.bytesWritten = totalBytesWritten;
    if (totalBytesExpectedToWrite > 0) {
        item.totalBytesExpected = totalBytesExpectedToWrite;
    }
    [self refreshUIForced:NO];
}

- (void)URLSession:(NSURLSession*)session
                 downloadTask:(NSURLSessionDownloadTask*)downloadTask
    didFinishDownloadingToURL:(NSURL*)location {
    NFBDownloadItem* item = [self itemForTask:downloadTask];
    if (!item) return;

    item.task = nil;
    item.state = NFBDownloadStateSaving;
    if (item.totalBytesExpected > 0) {
        item.bytesWritten = item.totalBytesExpected;
    }

    NSURL* tempMP4 = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:[NSString stringWithFormat:@"nfb_%@.mp4", item.identifier]];
    [[NSFileManager defaultManager] removeItemAtURL:tempMP4 error:nil];
    NSError* moveErr = nil;
    BOOL moved = [[NSFileManager defaultManager] moveItemAtURL:location toURL:tempMP4 error:&moveErr];
    if (!moved) {
        item.state = NFBDownloadStateFailed;
        [self refreshUIForced:YES];
        return;
    }

    [self refreshUIForced:YES];
    [self saveVideoFileToPhotos:tempMP4 forItem:item];
}

- (void)URLSession:(NSURLSession*)session
                    task:(NSURLSessionTask*)task
    didCompleteWithError:(nullable NSError*)error {
    if (!error) return;
    NFBDownloadItem* item = [self itemForTask:task];
    if (!item) return;

    if (item.state == NFBDownloadStatePaused) {
        return;
    }

    NSData* resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData];
    if (resumeData.length > 0) {
        item.resumeData = resumeData;
        item.state = NFBDownloadStatePaused;
        item.autoPausedBySystem = YES;
    } else {
        item.state = NFBDownloadStateFailed;
    }
    item.task = nil;
    [self endBackgroundTaskIfNeededForce:NO];
    [self refreshUIForced:YES];
}

#pragma mark - Photos Saving

- (nullable PHAssetCollection*)fetchOrCreateAlbumNamed:(NSString*)title {
    PHFetchOptions* options = [[PHFetchOptions alloc] init];
    options.predicate = [NSPredicate predicateWithFormat:@"title = %@", title];
    PHAssetCollection* existing = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                                           subtype:PHAssetCollectionSubtypeAny
                                                                           options:options].firstObject;
    if (existing) return existing;

    __block NSString* createdId = nil;
    [[PHPhotoLibrary sharedPhotoLibrary] performChangesAndWait:^{
        PHAssetCollectionChangeRequest* req =
            [PHAssetCollectionChangeRequest creationRequestForAssetCollectionWithTitle:title];
        createdId = req.placeholderForCreatedAssetCollection.localIdentifier;
    } error:nil];
    if (!createdId) return nil;
    return [PHAssetCollection fetchAssetCollectionsWithLocalIdentifiers:@[createdId] options:nil].firstObject;
}

- (void)saveVideoFileToPhotos:(NSURL*)fileURL forItem:(NFBDownloadItem*)item {
    void (^doSave)(BOOL) = ^(BOOL canManageAlbum) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            PHAssetCollection* album = canManageAlbum ? [self fetchOrCreateAlbumNamed:@"X Downloads"] : nil;
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetCreationRequest* req = [PHAssetCreationRequest creationRequestForAsset];
                [req addResourceWithType:PHAssetResourceTypeVideo fileURL:fileURL options:nil];
                if (album && req.placeholderForCreatedAsset) {
                    PHAssetCollectionChangeRequest* albumReq =
                        [PHAssetCollectionChangeRequest changeRequestForAssetCollection:album];
                    [albumReq addAssets:@[req.placeholderForCreatedAsset]];
                }
            } completionHandler:^(BOOL success, NSError* error) {
                [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{
                    item.state = success ? NFBDownloadStateCompleted : NFBDownloadStateFailed;
                    [self endBackgroundTaskIfNeededForce:NO];
                    [self refreshUIForced:YES];
                });
            }];
        });
    };

    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        doSave(status == PHAuthorizationStatusAuthorized);
    } else if (status == PHAuthorizationStatusNotDetermined) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus newStatus) {
            if (newStatus == PHAuthorizationStatusAuthorized || newStatus == PHAuthorizationStatusLimited) {
                doSave(newStatus == PHAuthorizationStatusAuthorized);
            } else {
                [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{
                    item.state = NFBDownloadStateFailed;
                    [self refreshUIForced:YES];
                });
            }
        }];
    } else {
        [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
        item.state = NFBDownloadStateFailed;
        [self refreshUIForced:YES];
    }
}

#pragma mark - Dynamic Island UI

- (nullable UIWindow*)activeKeyWindow {
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow* w in ((UIWindowScene*)scene).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

- (void)ensureUIInstalled {
    UIWindow* window = [self activeKeyWindow];
    if (!window) return;

    if (self.containerView) {
        if (self.containerView.superview != window) {
            [self.containerView removeFromSuperview];
            [window addSubview:self.containerView];
            [self pinContainerToWindow:window];
        }
        [window bringSubviewToFront:self.containerView];
        return;
    }

    UIView* container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    container.backgroundColor = [UIColor clearColor];
    self.containerView = container;

    // Top row: Dynamic Island Pill + Round Expand/History Button
    UIView* pill = [[UIView alloc] init];
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.93];
    pill.layer.cornerRadius = 22.0;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.layer.borderWidth = 0.5;
    pill.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.15].CGColor;
    pill.clipsToBounds = YES;
    self.pillView = pill;

    UIImageView* thumb = [[UIImageView alloc] init];
    thumb.translatesAutoresizingMaskIntoConstraints = NO;
    thumb.contentMode = UIViewContentModeScaleAspectFill;
    thumb.clipsToBounds = YES;
    thumb.layer.cornerRadius = 14.0;
    thumb.tintColor = [UIColor systemOrangeColor];
    thumb.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    [pill addSubview:thumb];
    self.pillThumbView = thumb;

    UILabel* title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    title.textColor = [UIColor whiteColor];
    [pill addSubview:title];
    self.pillTitleLabel = title;

    UILabel* detail = [[UILabel alloc] init];
    detail.translatesAutoresizingMaskIntoConstraints = NO;
    detail.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightMedium];
    detail.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.82];
    [pill addSubview:detail];
    self.pillDetailLabel = detail;

    UIProgressView* progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    progress.translatesAutoresizingMaskIntoConstraints = NO;
    progress.trackTintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];
    progress.progressTintColor = [UIColor systemOrangeColor];
    [pill addSubview:progress];
    self.pillProgressView = progress;

    UITapGestureRecognizer* pillTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleDrawerExpanded)];
    [pill addGestureRecognizer:pillTap];

    UIButton* expandBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    expandBtn.translatesAutoresizingMaskIntoConstraints = NO;
    expandBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.93];
    expandBtn.tintColor = [UIColor whiteColor];
    expandBtn.layer.cornerRadius = 22.0;
    expandBtn.layer.borderWidth = 0.5;
    expandBtn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.15].CGColor;
    [expandBtn setImage:[UIImage systemImageNamed:@"chevron.down"] forState:UIControlStateNormal];
    [expandBtn addTarget:self action:@selector(toggleDrawerExpanded) forControlEvents:UIControlEventTouchUpInside];
    self.expandButton = expandBtn;

    // Expandable drawer with thumbnails, progress, pause/resume & history
    UIView* drawer = [[UIView alloc] init];
    drawer.translatesAutoresizingMaskIntoConstraints = NO;
    drawer.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.94];
    drawer.layer.cornerRadius = 20.0;
    drawer.layer.cornerCurve = kCACornerCurveContinuous;
    drawer.layer.borderWidth = 0.5;
    drawer.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.15].CGColor;
    drawer.clipsToBounds = YES;
    drawer.hidden = YES;
    self.drawerView = drawer;

    UITableView* table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    table.translatesAutoresizingMaskIntoConstraints = NO;
    table.backgroundColor = [UIColor clearColor];
    table.separatorColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
    table.rowHeight = 62.0;
    table.dataSource = self;
    table.delegate = self;
    [table registerClass:[NFBDownloadRowCell class] forCellReuseIdentifier:@"NFBRow"];
    [drawer addSubview:table];
    self.tableView = table;

    [container addSubview:pill];
    [container addSubview:expandBtn];
    [container addSubview:drawer];
    [window addSubview:container];

    self.drawerHeightConstraint = [drawer.heightAnchor constraintEqualToConstant:0.0];

    [NSLayoutConstraint activateConstraints:@[
        [pill.topAnchor constraintEqualToAnchor:container.topAnchor],
        [pill.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [pill.heightAnchor constraintEqualToConstant:44.0],

        [expandBtn.topAnchor constraintEqualToAnchor:container.topAnchor],
        [expandBtn.leadingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:8.0],
        [expandBtn.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [expandBtn.widthAnchor constraintEqualToConstant:44.0],
        [expandBtn.heightAnchor constraintEqualToConstant:44.0],

        [thumb.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:8.0],
        [thumb.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
        [thumb.widthAnchor constraintEqualToConstant:28.0],
        [thumb.heightAnchor constraintEqualToConstant:28.0],

        [title.topAnchor constraintEqualToAnchor:pill.topAnchor constant:6.0],
        [title.leadingAnchor constraintEqualToAnchor:thumb.trailingAnchor constant:8.0],
        [title.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-12.0],

        [detail.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:1.0],
        [detail.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [detail.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],

        [progress.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:12.0],
        [progress.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-12.0],
        [progress.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-3.0],
        [progress.heightAnchor constraintEqualToConstant:2.5],

        [drawer.topAnchor constraintEqualToAnchor:pill.bottomAnchor constant:8.0],
        [drawer.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [drawer.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [drawer.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
        self.drawerHeightConstraint,

        [table.topAnchor constraintEqualToAnchor:drawer.topAnchor],
        [table.bottomAnchor constraintEqualToAnchor:drawer.bottomAnchor],
        [table.leadingAnchor constraintEqualToAnchor:drawer.leadingAnchor],
        [table.trailingAnchor constraintEqualToAnchor:drawer.trailingAnchor],
    ]];

    [self pinContainerToWindow:window];
    container.alpha = 0.0;
}

- (void)pinContainerToWindow:(UIWindow*)window {
    CGFloat topOffset = MAX(window.safeAreaInsets.top - 4.0, 12.0);
    [NSLayoutConstraint activateConstraints:@[
        [self.containerView.topAnchor constraintEqualToAnchor:window.topAnchor constant:topOffset],
        [self.containerView.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [self.containerView.widthAnchor constraintEqualToConstant:MIN(window.bounds.size.width - 28.0, 326.0)],
    ]];
}

- (void)updateDrawerLayoutAnimated:(BOOL)animated {
    CGFloat targetHeight = self.isExpanded ? MIN(self.items.count * 62.0, 310.0) : 0.0;
    self.drawerHeightConstraint.constant = targetHeight;
    if (self.isExpanded) {
        self.drawerView.hidden = NO;
    }
    NSString* chevron = self.isExpanded ? @"chevron.up" : @"chevron.down";
    [self.expandButton setImage:[UIImage systemImageNamed:chevron] forState:UIControlStateNormal];

    void (^changes)(void) = ^{
        [self.containerView.superview layoutIfNeeded];
    };
    void (^completion)(BOOL) = ^(BOOL finished) {
        if (!self.isExpanded) {
            self.drawerView.hidden = YES;
        }
    };
    if (animated) {
        [UIView animateWithDuration:0.28 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:changes completion:completion];
    } else {
        changes();
        completion(YES);
    }
}

- (NSString*)formatDuration:(double)seconds {
    NSInteger s = MAX(1, (NSInteger)llround(seconds));
    if (s < 60) return [NSString stringWithFormat:@"~%lds", (long)s];
    NSInteger m = s / 60;
    NSInteger remS = s % 60;
    if (m < 60) return [NSString stringWithFormat:@"~%ldm %lds", (long)m, (long)remS];
    return [NSString stringWithFormat:@"~%ldh %ldm", (long)(m / 60), (long)(m % 60)];
}

- (void)refreshUIForced:(BOOL)forced {
    CFTimeInterval now = CACurrentMediaTime();
    if (!forced && (now - self.lastUIUpdateTime) < 0.25) {
        return;
    }
    self.lastUIUpdateTime = now;

    [self ensureUIInstalled];
    if (!self.containerView) return;

    NSInteger activeCount = 0;
    NSInteger pausedCount = 0;
    double sumWritten = 0.0;
    double sumTotal = 0.0;
    UIImage* firstThumb = nil;

    for (NFBDownloadItem* item in self.items) {
        if (!firstThumb && item.thumbnailImage) {
            firstThumb = item.thumbnailImage;
        }
        if (item.state == NFBDownloadStateDownloading || item.state == NFBDownloadStateSaving) {
            activeCount++;
            sumWritten += (double)item.bytesWritten;
            sumTotal += (double)MAX(item.totalBytesExpected, item.bytesWritten);
        } else if (item.state == NFBDownloadStatePaused) {
            pausedCount++;
        }
    }

    if (firstThumb) {
        self.pillThumbView.image = firstThumb;
    } else {
        self.pillThumbView.image = [UIImage systemImageNamed:activeCount > 0 ? @"arrow.down.circle.fill" : @"checkmark.circle.fill"];
    }

    if (activeCount > 0) {
        self.wasDownloading = YES;
        [self.autoHideTimer invalidate];
        self.autoHideTimer = nil;

        if (self.lastSampleTime > 0.0) {
            double dt = now - self.lastSampleTime;
            double db = sumWritten - self.lastSampleBytes;
            if (dt >= 0.35 && db > 0.0) {
                double instant = db / dt;
                self.smoothedBytesPerSec = self.smoothedBytesPerSec <= 0.0
                    ? instant
                    : (self.smoothedBytesPerSec * 0.75 + instant * 0.25);
                self.lastSampleTime = now;
                self.lastSampleBytes = sumWritten;
            } else if (sumWritten < self.lastSampleBytes) {
                self.lastSampleTime = now;
                self.lastSampleBytes = sumWritten;
                self.smoothedBytesPerSec = 0.0;
            }
        } else {
            self.lastSampleTime = now;
            self.lastSampleBytes = sumWritten;
        }

        double ratio = sumTotal > 0.0 ? MIN(1.0, MAX(0.0, sumWritten / sumTotal)) : 0.0;
        NSInteger pct = (NSInteger)llround(ratio * 100.0);
        NSString* wStr = [self.byteFormatter stringFromByteCount:(long long)sumWritten];
        NSString* tStr = sumTotal > 0.0 ? [self.byteFormatter stringFromByteCount:(long long)sumTotal] : @"…";

        NSString* etaStr = @"";
        if (self.smoothedBytesPerSec > 1024.0 && sumTotal > sumWritten) {
            etaStr = [NSString stringWithFormat:@" • %@", [self formatDuration:(sumTotal - sumWritten) / self.smoothedBytesPerSec]];
        }

        self.pillTitleLabel.text = activeCount == 1
            ? [NSString stringWithFormat:@"Téléchargement (%ld%%)", (long)pct]
            : [NSString stringWithFormat:@"%ld vidéos (%ld%%)", (long)activeCount, (long)pct];
        self.pillDetailLabel.text = [NSString stringWithFormat:@"%@ / %@%@", wStr, tStr, etaStr];
        self.pillProgressView.hidden = NO;
        self.pillProgressView.progressTintColor = [UIColor systemOrangeColor];
        self.pillProgressView.progress = (float)ratio;
        self.pillThumbView.tintColor = [UIColor systemOrangeColor];

        [self showContainerVisible:YES];
    } else if (pausedCount > 0) {
        self.pillTitleLabel.text = [NSString stringWithFormat:@"%ld en pause", (long)pausedCount];
        self.pillDetailLabel.text = @"Appuie sur ⌄ pour reprendre";
        self.pillProgressView.hidden = YES;
        self.pillThumbView.tintColor = [UIColor systemYellowColor];
        [self showContainerVisible:YES];
    } else if (self.wasDownloading) {
        self.wasDownloading = NO;
        self.lastSampleTime = 0.0;
        self.lastSampleBytes = 0.0;
        self.smoothedBytesPerSec = 0.0;

        self.pillTitleLabel.text = @"Terminé ✓";
        self.pillDetailLabel.text = @"Enregistré dans « X Downloads »";
        self.pillProgressView.hidden = NO;
        self.pillProgressView.progressTintColor = [UIColor systemGreenColor];
        self.pillProgressView.progress = 1.0f;
        self.pillThumbView.tintColor = [UIColor systemGreenColor];
        [self showContainerVisible:YES];

        if (!self.isExpanded) {
            [self.autoHideTimer invalidate];
            self.autoHideTimer = [NSTimer scheduledTimerWithTimeInterval:3.5 repeats:NO block:^(NSTimer* t) {
                if (!self.isExpanded) {
                    [self showContainerVisible:NO];
                }
            }];
        }
    }

    if (self.isExpanded) {
        [self updateDrawerLayoutAnimated:NO];
        [self.tableView reloadData];
    }
}

- (void)showContainerVisible:(BOOL)visible {
    if (!self.containerView) return;
    CGFloat targetAlpha = visible ? 1.0 : 0.0;
    if (fabs(self.containerView.alpha - targetAlpha) < 0.01) return;
    [UIView animateWithDuration:0.25 animations:^{
        self.containerView.alpha = targetAlpha;
    }];
}

#pragma mark - UITableViewDataSource

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    return self.items.count;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    NFBDownloadRowCell* cell = [tableView dequeueReusableCellWithIdentifier:@"NFBRow" forIndexPath:indexPath];
    NFBDownloadItem* item = self.items[indexPath.row];

    cell.thumbView.image = item.thumbnailImage ?: [UIImage systemImageNamed:@"film"];
    NSString* wStr = [self.byteFormatter stringFromByteCount:item.bytesWritten];
    NSString* tStr = item.totalBytesExpected > 0
        ? [self.byteFormatter stringFromByteCount:item.totalBytesExpected]
        : @"…";
    float ratio = item.totalBytesExpected > 0
        ? MIN(1.0f, MAX(0.0f, (float)item.bytesWritten / (float)item.totalBytesExpected))
        : 0.0f;

    switch (item.state) {
        case NFBDownloadStateDownloading:
            cell.statusLabel.text = [NSString stringWithFormat:@"Téléchargement (%d%%)", (int)llround(ratio * 100.0f)];
            cell.sizeLabel.text = [NSString stringWithFormat:@"%@ / %@", wStr, tStr];
            cell.progressView.progressTintColor = [UIColor systemOrangeColor];
            cell.progressView.progress = ratio;
            cell.actionButton.hidden = NO;
            [cell.actionButton setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
            break;
        case NFBDownloadStatePaused:
            cell.statusLabel.text = @"En pause";
            cell.sizeLabel.text = [NSString stringWithFormat:@"%@ / %@", wStr, tStr];
            cell.progressView.progressTintColor = [UIColor systemYellowColor];
            cell.progressView.progress = ratio;
            cell.actionButton.hidden = NO;
            [cell.actionButton setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
            break;
        case NFBDownloadStateSaving:
            cell.statusLabel.text = @"Enregistrement galerie…";
            cell.sizeLabel.text = tStr;
            cell.progressView.progressTintColor = [UIColor systemBlueColor];
            cell.progressView.progress = 1.0f;
            cell.actionButton.hidden = YES;
            break;
        case NFBDownloadStateCompleted:
            cell.statusLabel.text = @"Enregistré ✓";
            cell.sizeLabel.text = tStr;
            cell.progressView.progressTintColor = [UIColor systemGreenColor];
            cell.progressView.progress = 1.0f;
            cell.actionButton.hidden = YES;
            break;
        case NFBDownloadStateFailed:
            cell.statusLabel.text = @"Échec — réessayer";
            cell.sizeLabel.text = wStr;
            cell.progressView.progressTintColor = [UIColor systemRedColor];
            cell.progressView.progress = ratio;
            cell.actionButton.hidden = NO;
            [cell.actionButton setImage:[UIImage systemImageNamed:@"arrow.clockwise"] forState:UIControlStateNormal];
            break;
    }

    __weak typeof(self) weakSelf = self;
    cell.onActionTap = ^{
        [weakSelf togglePauseForItem:item];
    };
    return cell;
}

@end
