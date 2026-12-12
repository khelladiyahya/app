#import "MediaDownloads.h"
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>

// MARK: - Conteneur faible sécurisé (évite les crashs mémoire au recyclage des cellules)

@interface NFBWeakBox : NSObject
@property (nonatomic, weak) id value;
+ (instancetype)boxWithValue:(id)value;
@end

@implementation NFBWeakBox
+ (instancetype)boxWithValue:(id)value {
    NFBWeakBox *box = [self new];
    box.value = value;
    return box;
}
@end

// MARK: - Cache des variantes MP4 haute qualité + Anti-doublons

static NSMutableDictionary<NSString *, NSString *> *NFBVideoMP4Cache(void) {
    static NSMutableDictionary<NSString *, NSString *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });
    return cache;
}

static dispatch_queue_t NFBVideoCacheQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.nfb.videocache", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static NSString *NFBExtractVideoIDFromURLString(NSString *urlString) {
    if (urlString.length == 0) return nil;
    NSString *decoded = [urlString stringByRemovingPercentEncoding] ?: urlString;
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"([0-9]{10,22})"
                                                          options:0
                                                            error:nil];
    });
    NSTextCheckingResult *match = [regex firstMatchInString:decoded
                                                    options:0
                                                      range:NSMakeRange(0, decoded.length)];
    if (match && match.numberOfRanges > 1) {
        return [decoded substringWithRange:[match rangeAtIndex:1]];
    }
    return nil;
}

static void NFBCacheVideoInfoVariants(id videoInfo) {
    if (!videoInfo || ![videoInfo respondsToSelector:@selector(variants)]) return;
    NSArray *variants = [videoInfo valueForKey:@"variants"];
    if (![variants isKindOfClass:[NSArray class]] || variants.count == 0) return;

    NSString *bestURL = nil;
    long long bestBitrate = -1;
    NSString *videoID = nil;

    for (id variant in variants) {
        NSString *contentType = [variant respondsToSelector:@selector(contentType)]
                                    ? [variant valueForKey:@"contentType"]
                                    : nil;
        NSString *urlStr = [variant respondsToSelector:@selector(url)]
                               ? [variant valueForKey:@"url"]
                               : nil;
        if (![urlStr isKindOfClass:[NSString class]] || urlStr.length == 0) continue;

        if (!videoID) {
            videoID = NFBExtractVideoIDFromURLString(urlStr);
        }

        if ([contentType isKindOfClass:[NSString class]] &&
            [contentType containsString:@"mp4"]) {
            long long br = 0;
            if ([variant respondsToSelector:@selector(bitrate)]) {
                id brObj = [variant valueForKey:@"bitrate"];
                if ([brObj respondsToSelector:@selector(longLongValue)]) {
                    br = [brObj longLongValue];
                }
            }
            if (!bestURL || br >= bestBitrate) {
                bestBitrate = br;
                bestURL = urlStr;
            }
        }
    }

    if (bestURL && videoID) {
        dispatch_async(NFBVideoCacheQueue(), ^{
            NFBVideoMP4Cache()[videoID] = bestURL;
        });
    }
}

static NSURL *NFBResolveBestMP4URL(NSURL *rawURL) {
    if (!rawURL) return nil;
    NSString *rawStr = rawURL.absoluteString;
    NSString *videoID = NFBExtractVideoIDFromURLString(rawStr);

    if (videoID) {
        __block NSString *cached = nil;
        dispatch_sync(NFBVideoCacheQueue(), ^{
            cached = NFBVideoMP4Cache()[videoID];
        });
        if (cached.length > 0) {
            return [NSURL URLWithString:cached];
        }
    }

    NSString *decoded = [rawStr stringByRemovingPercentEncoding] ?: rawStr;
    if ([decoded hasPrefix:@"http"] && [decoded containsString:@".mp4"]) {
        return [NSURL URLWithString:decoded] ?: rawURL;
    }
    return nil;
}

static NSString *NFBMediaKeyForURL(NSURL *url) {
    if (!url) return nil;
    return NFBExtractVideoIDFromURLString(url.absoluteString) ?: url.absoluteString;
}

static NSString *NFBMediaKeyForPlayer(AVPlayer *player) {
    if (player && [player.currentItem.asset isKindOfClass:[AVURLAsset class]]) {
        NSURL *rawURL = ((AVURLAsset *)player.currentItem.asset).URL;
        return NFBMediaKeyForURL(rawURL);
    }
    return nil;
}

// MARK: - Bouton flottant 1-clic (déclaration)

@interface NFBQuickDownloadButton : UIButton
@property (nonatomic, weak) AVPlayer *nfb_player;
@property (nonatomic, copy) NSString *nfb_mediaKey;
- (void)nfb_setDownloadedStyle:(BOOL)downloaded;
@end

@implementation NFBQuickDownloadButton
- (void)nfb_setDownloadedStyle:(BOOL)downloaded {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:15.0
                                                        weight:UIImageSymbolWeightBold];
    if (downloaded) {
        self.backgroundColor = [UIColor colorWithRed:0.12 green:0.65 blue:0.32 alpha:0.88];
        self.tintColor = UIColor.whiteColor;
        [self setImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:cfg]
              forState:UIControlStateNormal];
    } else {
        self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.58];
        self.tintColor = UIColor.whiteColor;
        [self setImage:[UIImage systemImageNamed:@"arrow.down.to.line" withConfiguration:cfg]
              forState:UIControlStateNormal];
    }
}
@end

// MARK: - Gestionnaire de téléchargements simultanés + Pilule Dynamic Island

static NSString *const kNFBDownloadedHistoryDefaultsKey = @"NFBDownloadedVideoHistory_v1";

@interface NFBQuickDownloadManager : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskProgress;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskExpectedBytes;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *taskMediaKeys;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSURLSessionDownloadTask *> *activeTasks;
@property (nonatomic, strong) NSMutableSet<NSString *> *activeKeys;
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *downloadedHistory;
@property (nonatomic, strong) NSHashTable<NFBQuickDownloadButton *> *trackedButtons;
@property (nonatomic, assign) NSInteger batchTotalCount;
@property (nonatomic, assign) NSInteger batchCompletedCount;
@property (nonatomic, assign) NSUInteger pillGeneration;

@property (nonatomic, strong) UIView *pillView;
@property (nonatomic, strong) UIImageView *pillIconView;
@property (nonatomic, strong) UILabel *pillLabel;
@property (nonatomic, strong) UIView *pillBarTrack;
@property (nonatomic, strong) UIView *pillBarFill;

+ (instancetype)sharedManager;
- (BOOL)isAlreadyDownloadedKey:(NSString *)mediaKey;
- (void)registerButton:(NFBQuickDownloadButton *)button;
- (void)enqueueDownloadWithURL:(NSURL *)url mediaKey:(NSString *)mediaKey;
- (void)showTransientPillMessage:(NSString *)message icon:(NSString *)symbolName color:(UIColor *)color;
@end

@implementation NFBQuickDownloadManager

+ (instancetype)sharedManager {
    static NFBQuickDownloadManager *manager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[self alloc] init];
    });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.HTTPMaximumConnectionsPerHost = 6;
        _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
        _taskProgress = [NSMutableDictionary dictionary];
        _taskExpectedBytes = [NSMutableDictionary dictionary];
        _taskMediaKeys = [NSMutableDictionary dictionary];
        _activeTasks = [NSMutableDictionary dictionary];
        _activeKeys = [NSMutableSet set];
        _trackedButtons = [NSHashTable weakObjectsHashTable];

        NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kNFBDownloadedHistoryDefaultsKey];
        _downloadedHistory = saved ? [NSMutableOrderedSet orderedSetWithArray:saved] : [NSMutableOrderedSet orderedSet];
    }
    return self;
}

- (BOOL)isAlreadyDownloadedKey:(NSString *)mediaKey {
    if (mediaKey.length == 0) return NO;
    return [self.downloadedHistory containsObject:mediaKey];
}

- (void)markMediaKeyDownloaded:(NSString *)mediaKey {
    if (mediaKey.length == 0) return;
    [self.downloadedHistory removeObject:mediaKey];
    [self.downloadedHistory addObject:mediaKey];
    while (self.downloadedHistory.count > 500) {
        [self.downloadedHistory removeObjectAtIndex:0];
    }
    [[NSUserDefaults standardUserDefaults] setObject:self.downloadedHistory.array
                                              forKey:kNFBDownloadedHistoryDefaultsKey];

    for (NFBQuickDownloadButton *btn in self.trackedButtons) {
        if ([btn.nfb_mediaKey isEqualToString:mediaKey]) {
            [btn nfb_setDownloadedStyle:YES];
        }
    }
}

- (void)registerButton:(NFBQuickDownloadButton *)button {
    if (button) {
        [self.trackedButtons addObject:button];
    }
}

- (UIWindow *)activeKeyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive &&
            [scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *w in windowScene.windows) {
                if (w.isKeyWindow) return w;
            }
            if (windowScene.windows.firstObject) return windowScene.windows.firstObject;
        }
    }
    return nil;
}

- (void)ensurePillOnMainThread {
    UIWindow *window = [self activeKeyWindow];
    if (!window) return;

    CGFloat topInset = window.safeAreaInsets.top;
    CGFloat pillHeight = 34.0;
    CGFloat pillWidth = MIN(255.0, window.bounds.size.width - 40.0);
    CGFloat pillY = (topInset >= 48.0) ? (topInset - 2.0) : (MAX(topInset, 20.0) + 4.0);
    CGFloat pillX = (window.bounds.size.width - pillWidth) * 0.5;

    if (!self.pillView || self.pillView.superview != window) {
        [self.pillView removeFromSuperview];

        UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(pillX, pillY, pillWidth, pillHeight)];
        pill.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.95];
        pill.layer.cornerRadius = pillHeight * 0.5;
        pill.layer.borderWidth = 0.6;
        pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
        pill.layer.shadowColor = UIColor.blackColor.CGColor;
        pill.layer.shadowOpacity = 0.35;
        pill.layer.shadowRadius = 8.0;
        pill.layer.shadowOffset = CGSizeMake(0, 3);
        pill.clipsToBounds = YES;
        pill.alpha = 0.0;
        pill.layer.zPosition = 99999;
        pill.userInteractionEnabled = YES;

        UITapGestureRecognizer *tap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePillTapped)];
        [pill addGestureRecognizer:tap];

        UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(12, 8, 16, 16)];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.tintColor = [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0];
        [pill addSubview:icon];

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(34, 4, pillWidth - 46, 22)];
        label.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
        label.textColor = UIColor.whiteColor;
        label.textAlignment = NSTextAlignmentCenter;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.8;
        [pill addSubview:label];

        UIView *track = [[UIView alloc] initWithFrame:CGRectMake(16, pillHeight - 3.5, pillWidth - 32, 2.5)];
        track.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        track.layer.cornerRadius = 1.25;
        track.clipsToBounds = YES;

        UIView *fill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 2.5)];
        fill.backgroundColor = [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0];
        [track addSubview:fill];
        [pill addSubview:track];

        [window addSubview:pill];
        self.pillView = pill;
        self.pillIconView = icon;
        self.pillLabel = label;
        self.pillBarTrack = track;
        self.pillBarFill = fill;
    } else {
        self.pillView.frame = CGRectMake(pillX, pillY, pillWidth, pillHeight);
        self.pillLabel.frame = CGRectMake(34, 4, pillWidth - 46, 22);
        self.pillBarTrack.frame = CGRectMake(16, pillHeight - 3.5, pillWidth - 32, 2.5);
        [window bringSubviewToFront:self.pillView];
    }
}

- (void)handlePillTapped {
    if (self.activeTasks.count == 0) return;

    NSArray<NSURLSessionDownloadTask *> *tasksToCancel = [self.activeTasks.allValues copy];
    [self.activeTasks removeAllObjects];
    [self.taskProgress removeAllObjects];
    [self.taskExpectedBytes removeAllObjects];
    [self.taskMediaKeys removeAllObjects];
    [self.activeKeys removeAllObjects];
    self.batchTotalCount = 0;
    self.batchCompletedCount = 0;

    for (NSURLSessionDownloadTask *task in tasksToCancel) {
        [task cancel];
    }

    UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
    [gen notificationOccurred:UINotificationFeedbackTypeWarning];

    [self showTransientPillMessage:@"Téléchargement annulé"
                              icon:@"xmark.circle.fill"
                             color:[UIColor systemOrangeColor]];
}

- (void)showTransientPillMessage:(NSString *)message icon:(NSString *)symbolName color:(UIColor *)color {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.taskProgress.count > 0) return;
        [self ensurePillOnMainThread];
        if (!self.pillView) return;

        self.pillGeneration += 1;
        NSUInteger genID = self.pillGeneration;

        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:14.0 weight:UIImageSymbolWeightSemibold];
        self.pillIconView.image = [UIImage systemImageNamed:symbolName withConfiguration:cfg];
        self.pillIconView.tintColor = color;
        self.pillLabel.text = message;
        self.pillBarFill.backgroundColor = color;
        self.pillBarFill.frame = CGRectMake(0, 0, self.pillBarTrack.bounds.size.width, 2.5);

        [UIView animateWithDuration:0.2 animations:^{
            self.pillView.alpha = 1.0;
        }];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.pillGeneration == genID && self.taskProgress.count == 0) {
                [UIView animateWithDuration:0.25 animations:^{
                    self.pillView.alpha = 0.0;
                }];
            }
        });
    });
}

- (void)updatePillProgressOnMainThread {
    [self ensurePillOnMainThread];
    if (!self.pillView) return;

    NSUInteger activeCount = self.taskProgress.count;
    if (activeCount == 0) return;

    self.pillGeneration += 1;

    double activeSum = 0.0;
    for (NSNumber *val in self.taskProgress.allValues) {
        activeSum += val.doubleValue;
    }

    long long totalExpectedBytes = 0;
    for (NSNumber *bytes in self.taskExpectedBytes.allValues) {
        if (bytes.longLongValue > 0) {
            totalExpectedBytes += bytes.longLongValue;
        }
    }

    NSInteger total = MAX(self.batchTotalCount, (NSInteger)activeCount);
    double overallProgress = ((double)self.batchCompletedCount + activeSum) / (double)MAX(total, 1);
    overallProgress = MAX(0.03, MIN(0.99, overallProgress));
    NSInteger percent = (NSInteger)llround(overallProgress * 100.0);

    NSInteger currentIndex = MIN(self.batchCompletedCount + 1, total);
    NSString *countStr = (total > 1)
                             ? [NSString stringWithFormat:@"%ld/%ld", (long)currentIndex, (long)total]
                             : @"1 vidéo";

    NSString *sizeStr = @"";
    if (totalExpectedBytes > 0) {
        double mb = (double)totalExpectedBytes / (1024.0 * 1024.0);
        sizeStr = [NSString stringWithFormat:@" • %.1f Mo", mb];
    }

    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:14.0 weight:UIImageSymbolWeightSemibold];
    UIColor *accent = [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0];
    self.pillIconView.image = [UIImage systemImageNamed:@"arrow.down.circle.fill" withConfiguration:cfg];
    self.pillIconView.tintColor = accent;
    self.pillLabel.text = [NSString stringWithFormat:@"%@ • %ld%%%@", countStr, (long)percent, sizeStr];
    self.pillBarFill.backgroundColor = accent;

    CGFloat targetWidth = self.pillBarTrack.bounds.size.width * overallProgress;
    [UIView animateWithDuration:0.18 animations:^{
        self.pillView.alpha = 1.0;
        self.pillBarFill.frame = CGRectMake(0, 0, targetWidth, 2.5);
    }];
}

- (void)finishTaskID:(NSNumber *)taskID success:(BOOL)success {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.taskProgress[taskID]) {
            return;
        }

        NSString *mediaKey = self.taskMediaKeys[taskID];
        if (mediaKey) {
            [self.activeKeys removeObject:mediaKey];
            [self.taskMediaKeys removeObjectForKey:taskID];
            if (success) {
                [self markMediaKeyDownloaded:mediaKey];
            }
        }
        [self.taskProgress removeObjectForKey:taskID];
        [self.taskExpectedBytes removeObjectForKey:taskID];
        [self.activeTasks removeObjectForKey:taskID];

        if (success) {
            self.batchCompletedCount += 1;
            UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
            [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
        }

        if (self.taskProgress.count > 0) {
            [self updatePillProgressOnMainThread];
        } else {
            NSInteger savedCount = self.batchCompletedCount;
            self.batchTotalCount = 0;
            self.batchCompletedCount = 0;

            if (success || savedCount > 0) {
                NSString *doneMsg = (savedCount > 1)
                                        ? [NSString stringWithFormat:@"%ld vidéos enregistrées", (long)savedCount]
                                        : @"Enregistré dans Photos";
                [self showTransientPillMessage:doneMsg
                                          icon:@"checkmark.circle.fill"
                                         color:[UIColor systemGreenColor]];
            } else {
                [self showTransientPillMessage:@"Échec du téléchargement"
                                          icon:@"exclamationmark.circle.fill"
                                         color:[UIColor systemRedColor]];
            }
        }
    });
}

- (void)enqueueDownloadWithURL:(NSURL *)url mediaKey:(NSString *)mediaKey {
    if (!url) return;
    NSString *key = mediaKey.length > 0 ? mediaKey : url.absoluteString;

    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self isAlreadyDownloadedKey:key]) {
            UIImpactFeedbackGenerator *impact =
                [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleSoft];
            [impact impactOccurred];
            [self showTransientPillMessage:@"Déjà dans Photos"
                                      icon:@"checkmark.circle.fill"
                                     color:[UIColor systemGreenColor]];
            return;
        }

        if ([self.activeKeys containsObject:key]) {
            return;
        }
        [self.activeKeys addObject:key];

        UIImpactFeedbackGenerator *impact =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [impact impactOccurred];

        if (self.taskProgress.count == 0) {
            self.batchTotalCount = 0;
            self.batchCompletedCount = 0;
        }
        self.batchTotalCount += 1;

        NSURLSessionDownloadTask *task = [self.session downloadTaskWithURL:url];
        NSNumber *taskID = @(task.taskIdentifier);
        self.taskProgress[taskID] = @(0.03);
        self.taskMediaKeys[taskID] = key;
        self.activeTasks[taskID] = task;
        [self updatePillProgressOnMainThread];
        [task resume];
    });
}

- (void)URLSession:(NSURLSession *)session
                 downloadTask:(NSURLSessionDownloadTask *)downloadTask
                 didWriteData:(int64_t)bytesWritten
            totalBytesWritten:(int64_t)totalBytesWritten
    totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    double progress = 0.25;
    if (totalBytesExpectedToWrite > 0) {
        progress = (double)totalBytesWritten / (double)totalBytesExpectedToWrite;
    }
    NSNumber *taskID = @(downloadTask.taskIdentifier);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.taskProgress[taskID]) {
            self.taskProgress[taskID] = @(MAX(0.03, MIN(0.98, progress)));
            if (totalBytesExpectedToWrite > 0) {
                self.taskExpectedBytes[taskID] = @(totalBytesExpectedToWrite);
            }
            [self updatePillProgressOnMainThread];
        }
    });
}

- (void)URLSession:(NSURLSession *)session
                 downloadTask:(NSURLSessionDownloadTask *)downloadTask
    didFinishDownloadingToURL:(NSURL *)location {
    NSNumber *taskID = @(downloadTask.taskIdentifier);
    NSString *fileName = [NSString stringWithFormat:@"nfb_%@.mp4", [[NSUUID UUID] UUIDString]];
    NSURL *destURL = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:fileName];

    NSError *copyError = nil;
    [[NSFileManager defaultManager] copyItemAtURL:location toURL:destURL error:&copyError];
    if (copyError) {
        [self finishTaskID:taskID success:NO];
        return;
    }

    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:destURL];
    } completionHandler:^(BOOL success, NSError *error) {
        [[NSFileManager defaultManager] removeItemAtURL:destURL error:nil];
        [self finishTaskID:taskID success:success];
    }];
}

- (void)URLSession:(NSURLSession *)session
                    task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    if (error) {
        if (error.code == NSURLErrorCancelled) {
            return;
        }
        [self finishTaskID:@(task.taskIdentifier) success:NO];
    }
}

@end

// MARK: - Emplacement fixe du bouton 1-clic (ancré à l'écran en plein écran / Reels, au cadre visible sur le feed)

static const void *kNFBQuickBtnOnViewKey = &kNFBQuickBtnOnViewKey;
static const void *kNFBQuickBtnOnLayerKey = &kNFBQuickBtnOnLayerKey;

static UIView *NFBFindHostViewForLayer(CALayer *layer) {
    CALayer *cur = layer;
    while (cur) {
        if ([cur.delegate isKindOfClass:[UIView class]]) {
            return (UIView *)cur.delegate;
        }
        cur = cur.superlayer;
    }
    return nil;
}

static UIViewController *NFBFindOwningViewController(UIView *view) {
    UIResponder *responder = view;
    while (responder) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            return (UIViewController *)responder;
        }
        responder = responder.nextResponder;
    }
    return nil;
}

static UIView *NFBFindFixedTargetView(UIView *hostView, BOOL *isFullscreenOut) {
    if (!hostView) return nil;
    CGSize screenSize = UIScreen.mainScreen.bounds.size;

    // 1. Vérifier si la vidéo est dans une cellule (Feed ou Reels)
    UIView *cur = hostView;
    UIView *cellContainer = nil;
    BOOL isFullscreenCell = NO;

    while (cur) {
        if ([cur isKindOfClass:[UICollectionViewCell class]]) {
            cellContainer = ((UICollectionViewCell *)cur).contentView;
            isFullscreenCell = (cur.bounds.size.height >= screenSize.height * 0.80);
            break;
        }
        if ([cur isKindOfClass:[UITableViewCell class]]) {
            cellContainer = ((UITableViewCell *)cur).contentView;
            isFullscreenCell = (cur.bounds.size.height >= screenSize.height * 0.80);
            break;
        }
        cur = cur.superview;
    }

    // Cas A : Mode Reels (cellule plein écran) -> ancré sur le contentView fixe de la cellule
    if (cellContainer && isFullscreenCell) {
        if (isFullscreenOut) *isFullscreenOut = YES;
        return cellContainer;
    }

    // Cas B : Lecteur plein écran (hors cellule de feed) -> ancré sur la vue fixe du ViewController (hors zoom !)
    if (!cellContainer) {
        UIViewController *vc = NFBFindOwningViewController(hostView);
        if (vc && vc.view && vc.view.window) {
            if (isFullscreenOut) *isFullscreenOut = YES;
            return vc.view;
        }
    }

    // Cas C : Mode Feed -> ancré sur le cadre visible (clipsToBounds) à l'intérieur de la cellule
    if (isFullscreenOut) *isFullscreenOut = NO;
    UIView *bestClipped = nil;
    UIView *fallbackTarget = hostView;
    cur = hostView;

    while (cur &&
           ![cur isKindOfClass:[UITableViewCell class]] &&
           ![cur isKindOfClass:[UICollectionViewCell class]]) {
        CGSize sz = cur.bounds.size;
        if (sz.width >= 80.0 && sz.height >= 80.0 &&
            sz.width <= screenSize.width + 2.0 &&
            sz.height < screenSize.height * 0.80) {
            if (cur.clipsToBounds || cur.layer.masksToBounds) {
                bestClipped = cur;
            }
            if (fabs(sz.height - hostView.bounds.size.height) <= 32.0 &&
                fabs(sz.width - hostView.bounds.size.width) <= 32.0) {
                fallbackTarget = cur;
            }
        }
        cur = cur.superview;
    }

    return bestClipped ?: fallbackTarget;
}

static void NFBHandleQuickDownloadTap(NFBQuickDownloadButton *sender) {
    AVPlayer *player = sender.nfb_player;
    NSURL *targetURL = nil;
    NSString *mediaKey = sender.nfb_mediaKey;

    if (player && [player.currentItem.asset isKindOfClass:[AVURLAsset class]]) {
        NSURL *rawURL = ((AVURLAsset *)player.currentItem.asset).URL;
        targetURL = NFBResolveBestMP4URL(rawURL);
        if (mediaKey.length == 0) {
            mediaKey = NFBMediaKeyForURL(rawURL);
        }
    }

    if (targetURL) {
        [[NFBQuickDownloadManager sharedManager] enqueueDownloadWithURL:targetURL mediaKey:mediaKey];
    } else {
        UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
        [gen notificationOccurred:UINotificationFeedbackTypeError];
    }
}

static NFBQuickDownloadButton *NFBGetButtonForLayer(AVPlayerLayer *playerLayer) {
    NFBWeakBox *box = objc_getAssociatedObject(playerLayer, kNFBQuickBtnOnLayerKey);
    if ([box isKindOfClass:[NFBWeakBox class]] && [box.value isKindOfClass:[NFBQuickDownloadButton class]]) {
        return (NFBQuickDownloadButton *)box.value;
    }
    return nil;
}

static void NFBAttachOrUpdateButtonForPlayerLayer(AVPlayerLayer *playerLayer, AVPlayer *player) {
    if (!playerLayer) return;

    if (!player) {
        NFBQuickDownloadButton *oldBtn = NFBGetButtonForLayer(playerLayer);
        if (oldBtn && (oldBtn.nfb_player == nil || oldBtn.nfb_player == playerLayer.player)) {
            oldBtn.hidden = YES;
        }
        return;
    }

    UIView *hostView = NFBFindHostViewForLayer(playerLayer);
    if (!hostView || !hostView.window ||
        hostView.bounds.size.width < 80.0 || hostView.bounds.size.height < 80.0) {
        return;
    }

    BOOL isFullscreen = NO;
    UIView *targetView = NFBFindFixedTargetView(hostView, &isFullscreen);
    if (!targetView || !targetView.window) return;

    NFBQuickDownloadButton *btn = objc_getAssociatedObject(targetView, kNFBQuickBtnOnViewKey);
    if (!btn) {
        btn = [NFBQuickDownloadButton buttonWithType:UIButtonTypeSystem];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        btn.layer.cornerRadius = 18.0;
        btn.clipsToBounds = YES;
        btn.layer.zPosition = 9999;

        [btn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            NFBHandleQuickDownloadTap((NFBQuickDownloadButton *)action.sender);
        }] forControlEvents:UIControlEventTouchUpInside];

        [targetView addSubview:btn];

        NSLayoutYAxisAnchor *topAnchor = isFullscreen
                                             ? targetView.safeAreaLayoutGuide.topAnchor
                                             : targetView.topAnchor;
        NSLayoutXAxisAnchor *trailingAnchor = isFullscreen
                                                  ? targetView.safeAreaLayoutGuide.trailingAnchor
                                                  : targetView.trailingAnchor;
        // En plein écran : placé juste en dessous du bouton "..." en haut à droite
        CGFloat topConstant = isFullscreen ? 56.0 : 10.0;
        CGFloat trailingConstant = isFullscreen ? -14.0 : -10.0;

        [NSLayoutConstraint activateConstraints:@[
            [btn.widthAnchor constraintEqualToConstant:36.0],
            [btn.heightAnchor constraintEqualToConstant:36.0],
            [btn.topAnchor constraintEqualToAnchor:topAnchor constant:topConstant],
            [btn.trailingAnchor constraintEqualToAnchor:trailingAnchor constant:trailingConstant]
        ]];

        objc_setAssociatedObject(targetView, kNFBQuickBtnOnViewKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [[NFBQuickDownloadManager sharedManager] registerButton:btn];
    }

    btn.nfb_player = player;
    NSString *mediaKey = NFBMediaKeyForPlayer(player);
    btn.nfb_mediaKey = mediaKey;
    BOOL alreadySaved = [[NFBQuickDownloadManager sharedManager] isAlreadyDownloadedKey:mediaKey];
    [btn nfb_setDownloadedStyle:alreadySaved];

    btn.hidden = NO;
    if (btn.superview == targetView) {
        [targetView bringSubviewToFront:btn];
    }
    objc_setAssociatedObject(playerLayer, kNFBQuickBtnOnLayerKey,
                             [NFBWeakBox boxWithValue:btn],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook TFSTwitterEntityMedia
- (id)videoInfo {
    id info = %orig;
    if (info) {
        NFBCacheVideoInfoVariants(info);
    }
    return info;
}
%end

%hook AVPlayerLayer
- (void)setPlayer:(AVPlayer *)player {
    %orig;
    if (![BHTSettings boolForKey:@"download_videos"]) return;
    __weak AVPlayerLayer *weakLayer = self;
    __weak AVPlayer *weakPlayer = player;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVPlayerLayer *strongLayer = weakLayer;
        if (strongLayer) {
            NFBAttachOrUpdateButtonForPlayerLayer(strongLayer, weakPlayer);
        }
    });
}

- (void)layoutSublayers {
    %orig;
    if (![BHTSettings boolForKey:@"download_videos"]) return;
    AVPlayer *player = self.player;
    if (!player || self.bounds.size.width < 80.0 || self.bounds.size.height < 80.0) return;

    NFBQuickDownloadButton *existing = NFBGetButtonForLayer(self);
    if (!existing || existing.hidden || existing.nfb_player != player) {
        __weak AVPlayerLayer *weakLayer = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            AVPlayerLayer *strongLayer = weakLayer;
            if (strongLayer && strongLayer.player) {
                NFBAttachOrUpdateButtonForPlayerLayer(strongLayer, strongLayer.player);
            }
        });
    }
}
%end

// MARK: - Voice messages

%hook AVURLAsset
- (id)initWithURL:(NSURL*)url options:(NSDictionary*)options {
    CaptureVoiceURL(url, @"AVURLAsset");
    return %orig;
}
%end

%hook AVAudioPlayer
- (id)initWithContentsOfURL:(NSURL*)url error:(NSError**)outError {
    CaptureVoiceURL(url, @"AVAudioPlayer");
    return %orig;
}
- (id)initWithContentsOfURL:(NSURL*)url
               fileTypeHint:(NSString*)utiString
                      error:(NSError**)outError {
    CaptureVoiceURL(url, @"AVAudioPlayer/fileTypeHint");
    return %orig;
}
%end

%hook _TtC6ChatUI26MessageAttachmentAudioView

- (void)layoutSubviews {
    %orig;

    if (![BHTSettings boolForKey:@"download_voice_messages"] ||
        VoiceDownloadLongPressRecognizer(self) != nil) {
        return;
    }

    UILongPressGestureRecognizer* longPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self
                action:@selector(nfb_handleVoiceDownloadLongPress:)];
    longPress.minimumPressDuration = 0.5;
    longPress.numberOfTouchesRequired = 2;
    longPress.cancelsTouchesInView = NO;

    [self addGestureRecognizer:longPress];
    SetVoiceDownloadLongPressRecognizer(self, longPress);
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)gestureRecognizer {
    if (gestureRecognizer == VoiceDownloadLongPressRecognizer(self)) {
        return YES;
    }
    return %orig;
}

%new
- (void)nfb_handleVoiceDownloadLongPress:(UILongPressGestureRecognizer*)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }

    NSURL* voiceURL = nfbLastCapturedVoiceURL;
    if (voiceURL == nil) {
        return;
    }

    TFNActionItem* downloadItem = [objc_getClass("TFNActionItem")
        actionItemWithTitle:[[BHTBundle sharedBundle]
                                localizedStringForKey:@"DOWNLOAD_ACTIVITY_VIEW_LABEL"]
                  imageName:@"arrow_down_circle_stroke"
                     action:^{
                         DownloadVoiceMessage(voiceURL);
                     }];

    TFNMenuSheetViewController* sheet = [[objc_getClass("TFNMenuSheetViewController") alloc]
        initWithActionItems:@[downloadItem]];

    [sheet tfnPresentedCustomPresentFromViewController:topMostController()
                                              animated:YES
                                            completion:nil];
}

%end

// MARK: - Save tweet as an image

%hook TTAStatusInlineShareButton
- (void)didLongPressActionButton:(UILongPressGestureRecognizer*)gestureRecognizer {
    if ([BHTSettings boolForKey:@"tweet_to_image"]) {
        if (gestureRecognizer.state == UIGestureRecognizerStateBegan) {
            UIView* statusView = self.superview;
            while (statusView && ![statusView respondsToSelector:@selector(eventHandler)]) {
                statusView = statusView.superview;
            }

            UIView* tweetView = nil;
            id eventHandler = [(T1StandardStatusView*)statusView eventHandler];
            if ([eventHandler isKindOfClass:UIView.class]) {
                tweetView = eventHandler;
            }

            if (tweetView == nil) {
                UIView* ancestor = self.superview;
                while (ancestor && ![ancestor isKindOfClass:UITableViewCell.class] &&
                       ![ancestor isKindOfClass:UICollectionViewCell.class]) {
                    ancestor = ancestor.superview;
                }
                tweetView = ancestor;
            }

            if (tweetView == nil) {
                return %orig;
            }

            UIImage* tweetImage = imageFromView(tweetView);
            NSData* pngData = UIImagePNGRepresentation(tweetImage);
            NSURL* pngURL = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
                URLByAppendingPathComponent:[NSString
                                                stringWithFormat:@"%@.png", [[NSUUID UUID] UUIDString]]];
            [pngData writeToURL:pngURL atomically:YES];
            UIActivityViewController* acVC =
                [[UIActivityViewController alloc] initWithActivityItems:@[pngURL]
                                                  applicationActivities:nil];
            if (is_iPad()) {
                acVC.popoverPresentationController.sourceView = self;
                acVC.popoverPresentationController.sourceRect = self.frame;
            }
            [topMostController() presentViewController:acVC animated:true completion:nil];
            return;
        }
    }
    return %orig;
}
%end

// MARK: - Tweet video download (menu ... -> Plus)

%hook UIViewController
- (NSArray*)_t1_actionItemsForStatus:(__unsafe_unretained id)status
                             account:(__unsafe_unretained id)account
                     shareableEntity:(__unsafe_unretained id)shareableEntity
                           entityURL:(__unsafe_unretained id)entityURL
                              source:(__unsafe_unretained id)source
                             options:(NSUInteger)options
                     scribeComponent:(__unsafe_unretained id)scribeComponent
                           doneBlock:(__unsafe_unretained id)doneBlock {
    NSArray* origItems = %orig;

    if (![BHTSettings boolForKey:@"download_videos"] ||
        ![status respondsToSelector:@selector(entities)]) {
        return origItems;
    }

    NSArray* mediaEntities = [[status entities] media];
    BOOL hasVideo = NO;
    for (TFSTwitterEntityMedia* media in mediaEntities) {
        if ([media isKindOfClass:%c(TFSTwitterEntityMedia)] &&
            (media.mediaType == 2 || media.mediaType == 3)) {
            hasVideo = YES;
            break;
        }
    }
    if (!hasVideo) {
        return origItems;
    }

    static char downloaderKey;
    DownloadInlineButton* downloader = objc_getAssociatedObject(self, &downloaderKey);
    if (!downloader) {
        downloader = [%c(DownloadInlineButton) new];
        objc_setAssociatedObject(self, &downloaderKey, downloader, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    TFNActionItem* downloadItem = [%c(TFNActionItem)
        actionItemWithTitle:[[BHTBundle sharedBundle] localizedStringForKey:@"DOWNLOAD_VIDEOS_TITLE"]
                  imageName:@"arrow_down_circle_stroke"
                     action:^{
                         [downloader presentDownloadOptionsForMediaEntities:mediaEntities];
                     }];

    NSMutableArray* newItems = origItems ? [origItems mutableCopy] : [NSMutableArray array];
    NSUInteger insertIndex = newItems.count > 0 ? newItems.count - 1 : 0;
    [newItems insertObject:downloadItem atIndex:insertIndex];
    return newItems;
}
%end
