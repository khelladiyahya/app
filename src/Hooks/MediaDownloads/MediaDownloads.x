#import "MediaDownloads.h"
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>

// MARK: - Conteneur faible sécurisé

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

// MARK: - Cache des variantes MP4 haute qualité + Extraction d'ID stricte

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

    static NSRegularExpression *strictRegex = nil;
    static NSRegularExpression *fallbackRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        strictRegex = [NSRegularExpression
            regularExpressionWithPattern:@"(?:ext_tw_video|amplify_video|tweet_video|media)/([0-9]{10,22})"
                                 options:0
                                   error:nil];
        fallbackRegex = [NSRegularExpression
            regularExpressionWithPattern:@"/([0-9]{15,22})(?:/|\\.|\\?|$)"
                                 options:0
                                   error:nil];
    });

    NSTextCheckingResult *match = [strictRegex firstMatchInString:decoded
                                                          options:0
                                                            range:NSMakeRange(0, decoded.length)];
    if (match && match.numberOfRanges > 1) {
        return [decoded substringWithRange:[match rangeAtIndex:1]];
    }

    match = [fallbackRegex firstMatchInString:decoded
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
@property (nonatomic, weak) AVPlayerLayer *nfb_playerLayer;
@property (nonatomic, copy) NSString *nfb_mediaKey;
- (void)nfb_setDownloadedStyle:(BOOL)downloaded;
- (void)nfb_resetForReuse;
@end

@implementation NFBQuickDownloadButton
- (void)nfb_setDownloadedStyle:(BOOL)downloaded {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:15.0
                                                        weight:UIImageSymbolWeightBold];
    if (downloaded) {
        self.backgroundColor = [UIColor colorWithRed:0.12 green:0.65 blue:0.32 alpha:0.90];
        self.tintColor = UIColor.whiteColor;
        [self setImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:cfg]
              forState:UIControlStateNormal];
    } else {
        self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];
        self.tintColor = UIColor.whiteColor;
        [self setImage:[UIImage systemImageNamed:@"arrow.down.to.line" withConfiguration:cfg]
              forState:UIControlStateNormal];
    }
}

- (void)nfb_resetForReuse {
    self.nfb_playerLayer = nil;
    self.nfb_mediaKey = nil;
    self.hidden = YES;
    [self nfb_setDownloadedStyle:NO];
}
@end

// MARK: - Modèle de tâche active / en pause

@interface NFBDownloadEntry : NSObject
@property (nonatomic, copy) NSString *mediaKey;
@property (nonatomic, strong) NSURL *sourceURL;
@property (nonatomic, assign) NSInteger displayIndex;
@property (nonatomic, strong) NSURLSessionDownloadTask *task;
@property (nonatomic, strong) NSData *resumeData;
@property (nonatomic, assign) BOOL isPaused;
@property (nonatomic, assign) double progress;
@property (nonatomic, assign) long long writtenBytes;
@property (nonatomic, assign) long long expectedBytes;
@property (nonatomic, strong) UIImage *thumbnail;
@property (nonatomic, assign) BOOL largeFileWarned;
@end

@implementation NFBDownloadEntry
@end

// MARK: - Gestionnaire : Dynamic Island scindée (Pilule gauche + Rond droit), Miniatures, Pause/Reprise, Priorité réseau & Auto-Engage

static NSString *const kNFBDownloadedHistoryDefaultsKey = @"NFBDownloadedVideoHistory_v1";
static NSString *const kNFBHistoryRecordsDefaultsKey = @"NFBDownloadHistoryRecords_v1";
static NSString *const kNFBAutoEngageEnabledDefaultsKey = @"NFBAutoEngageEnabled_v1";
static const long long kNFBLargeFileWarningBytes = 500LL * 1024LL * 1024LL; // 500 Mo

@interface NFBQuickDownloadManager : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableArray<NFBDownloadEntry *> *entries;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NFBDownloadEntry *> *taskIDToEntry;
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *downloadedHistory;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *historyRecords;
@property (nonatomic, strong) NSHashTable<NFBQuickDownloadButton *> *trackedButtons;
@property (nonatomic, strong) NSHashTable<AVPlayerItem *> *trackedPlayerItems;

@property (nonatomic, assign) NSInteger batchTotalCount;
@property (nonatomic, assign) NSInteger batchCompletedCount;
@property (nonatomic, assign) long long batchCompletedBytes;
@property (nonatomic, assign) NSUInteger pillGeneration;

@property (nonatomic, assign) CFAbsoluteTime lastSpeedSampleTime;
@property (nonatomic, assign) long long lastSpeedSampleBytes;
@property (nonatomic, assign) double smoothedBytesPerSecond;
@property (nonatomic, assign) CFAbsoluteTime lastUIUpdateTime;

@property (nonatomic, assign) BOOL isExpanded;
@property (nonatomic, assign) BOOL autoPausedForBackground;
@property (nonatomic, assign) UIBackgroundTaskIdentifier bgTaskID;

// Dynamic Island : Pilule gauche + Rond droit
@property (nonatomic, strong) UIView *pillView;
@property (nonatomic, strong) UIView *pillHeaderView;
@property (nonatomic, strong) UIImageView *pillIconView;
@property (nonatomic, strong) UILabel *pillLabel;
@property (nonatomic, strong) UILabel *pillSubLabel;
@property (nonatomic, strong) UIImageView *pillChevronView;
@property (nonatomic, strong) UIView *pillBarTrack;
@property (nonatomic, strong) UIView *pillBarFill;
@property (nonatomic, strong) UIScrollView *pillListScrollView;
@property (nonatomic, strong) UIButton *historyCircleButton;

// Panneau Historique & Contrôle (ouvert depuis le rond droit)
@property (nonatomic, strong) UIView *panelBackdropView;
@property (nonatomic, strong) UIView *panelCardView;
@property (nonatomic, strong) UIScrollView *panelScrollView;
@property (nonatomic, strong) UISwitch *autoEngageSwitch;

+ (instancetype)sharedManager;
- (UIWindow *)activeKeyWindow;
- (BOOL)isAlreadyDownloadedKey:(NSString *)mediaKey;
- (BOOL)isAutoEngageEnabled;
- (BOOL)hasRunningDownloads;
- (void)registerButton:(NFBQuickDownloadButton *)button;
- (void)registerPlayerItem:(AVPlayerItem *)item;
- (void)enqueueDownloadWithURL:(NSURL *)url
                      mediaKey:(NSString *)mediaKey
                     thumbnail:(UIImage *)thumbnail;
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
        config.networkServiceType = NSURLNetworkServiceTypeResponsiveData;
        _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];

        _entries = [NSMutableArray array];
        _taskIDToEntry = [NSMutableDictionary dictionary];
        _trackedButtons = [NSHashTable weakObjectsHashTable];
        _trackedPlayerItems = [NSHashTable weakObjectsHashTable];
        _bgTaskID = UIBackgroundTaskInvalid;

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSArray *saved = [defaults arrayForKey:kNFBDownloadedHistoryDefaultsKey];
        _downloadedHistory = saved ? [NSMutableOrderedSet orderedSetWithArray:saved] : [NSMutableOrderedSet orderedSet];

        NSArray *records = [defaults arrayForKey:kNFBHistoryRecordsDefaultsKey];
        _historyRecords = records ? [records mutableCopy] : [NSMutableArray array];

        if ([defaults objectForKey:kNFBAutoEngageEnabledDefaultsKey] == nil) {
            [defaults setBool:YES forKey:kNFBAutoEngageEnabledDefaultsKey];
        }

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppWillResignActive)
                                                     name:UIApplicationWillResignActiveNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
    }
    return self;
}

- (BOOL)isAutoEngageEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kNFBAutoEngageEnabledDefaultsKey];
}

- (BOOL)hasRunningDownloads {
    for (NFBDownloadEntry *e in self.entries) {
        if (!e.isPaused && e.task != nil) return YES;
    }
    return NO;
}

// MARK: - Priorité réseau (réduit le pré-chargement du feed pendant les téléchargements)

- (void)registerPlayerItem:(AVPlayerItem *)item {
    if (!item) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.trackedPlayerItems addObject:item];
        if ([self hasRunningDownloads]) {
            item.preferredForwardBufferDuration = 2.0;
        }
    });
}

- (void)applyFeedNetworkPriority {
    BOOL downloading = [self hasRunningDownloads];
    for (AVPlayerItem *item in self.trackedPlayerItems) {
        if (item) {
            item.preferredForwardBufferDuration = downloading ? 2.0 : 0.0;
        }
    }
}

// MARK: - Pause / Reprise automatique au passage en arrière-plan

- (void)handleAppWillResignActive {
    if (![self hasRunningDownloads]) return;
    self.autoPausedForBackground = YES;
    for (NFBDownloadEntry *entry in [self.entries copy]) {
        if (!entry.isPaused && entry.task) {
            [self pauseEntry:entry];
        }
    }
}

- (void)handleAppDidBecomeActive {
    if (self.autoPausedForBackground) {
        self.autoPausedForBackground = NO;
        for (NFBDownloadEntry *entry in [self.entries copy]) {
            if (entry.isPaused) {
                [self resumeEntry:entry];
            }
        }
    }
}

- (void)beginBackgroundProtectionIfNeeded {
    if (self.bgTaskID == UIBackgroundTaskInvalid) {
        __weak typeof(self) weakSelf = self;
        self.bgTaskID = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"NFBQuickDownloads"
                                                                   expirationHandler:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf && strongSelf.bgTaskID != UIBackgroundTaskInvalid) {
                [[UIApplication sharedApplication] endBackgroundTask:strongSelf.bgTaskID];
                strongSelf.bgTaskID = UIBackgroundTaskInvalid;
            }
        }];
    }
    [UIApplication sharedApplication].idleTimerDisabled = YES;
}

- (void)endBackgroundProtectionIfIdle {
    if (![self hasRunningDownloads]) {
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        if (self.bgTaskID != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:self.bgTaskID];
            self.bgTaskID = UIBackgroundTaskInvalid;
        }
    }
    [self applyFeedNetworkPriority];
}

// MARK: - Stockage miniatures & historique

- (NSString *)thumbsDirectoryPath {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [caches stringByAppendingPathComponent:@"NFBDownloadThumbs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return dir;
}

- (NSString *)saveThumbnailImage:(UIImage *)image forKey:(NSString *)mediaKey {
    if (!image || mediaKey.length == 0) return @"";
    NSString *safeName = [[mediaKey componentsSeparatedByCharactersInSet:
                           [[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@"_"];
    if (safeName.length > 40) {
        safeName = [safeName substringToIndex:40];
    }
    NSString *fileName = [NSString stringWithFormat:@"%@.jpg", safeName];
    NSString *fullPath = [[self thumbsDirectoryPath] stringByAppendingPathComponent:fileName];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.72);
    if (jpeg) {
        [jpeg writeToFile:fullPath atomically:YES];
        return fileName;
    }
    return @"";
}

- (UIImage *)loadThumbnailFileName:(NSString *)fileName {
    if (fileName.length == 0) return nil;
    NSString *fullPath = [[self thumbsDirectoryPath] stringByAppendingPathComponent:fileName];
    return [UIImage imageWithContentsOfFile:fullPath];
}

- (void)recordCompletedDownloadKey:(NSString *)mediaKey
                         sizeBytes:(long long)sizeBytes
                         thumbnail:(UIImage *)thumbnail {
    if (mediaKey.length == 0) return;

    [self.downloadedHistory removeObject:mediaKey];
    [self.downloadedHistory addObject:mediaKey];
    while (self.downloadedHistory.count > 500) {
        [self.downloadedHistory removeObjectAtIndex:0];
    }
    [[NSUserDefaults standardUserDefaults] setObject:self.downloadedHistory.array
                                              forKey:kNFBDownloadedHistoryDefaultsKey];

    NSString *thumbFile = [self saveThumbnailImage:thumbnail forKey:mediaKey];
    NSDictionary *rec = @{
        @"key": mediaKey,
        @"size": @(sizeBytes),
        @"date": @([[NSDate date] timeIntervalSince1970]),
        @"thumb": thumbFile ?: @""
    };
    [self.historyRecords insertObject:rec atIndex:0];
    while (self.historyRecords.count > 60) {
        NSDictionary *old = self.historyRecords.lastObject;
        NSString *oldThumb = old[@"thumb"];
        if (oldThumb.length > 0) {
            NSString *oldPath = [[self thumbsDirectoryPath] stringByAppendingPathComponent:oldThumb];
            [[NSFileManager defaultManager] removeItemAtPath:oldPath error:nil];
        }
        [self.historyRecords removeLastObject];
    }
    [[NSUserDefaults standardUserDefaults] setObject:self.historyRecords
                                              forKey:kNFBHistoryRecordsDefaultsKey];

    for (NFBQuickDownloadButton *btn in self.trackedButtons) {
        if ([btn.nfb_mediaKey isEqualToString:mediaKey]) {
            [btn nfb_setDownloadedStyle:YES];
        }
    }
}

- (BOOL)isAlreadyDownloadedKey:(NSString *)mediaKey {
    if (mediaKey.length == 0) return NO;
    return [self.downloadedHistory containsObject:mediaKey];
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

- (NSString *)formattedETAForSeconds:(double)seconds {
    if (seconds <= 0 || isnan(seconds) || isinf(seconds)) return @"--";
    NSInteger sec = (NSInteger)llround(seconds);
    if (sec < 60) {
        return [NSString stringWithFormat:@"~%lds", (long)MAX(1, sec)];
    }
    NSInteger mins = sec / 60;
    NSInteger rem = sec % 60;
    if (mins < 60) {
        return [NSString stringWithFormat:@"~%ldm%02lds", (long)mins, (long)rem];
    }
    NSInteger hrs = mins / 60;
    mins = mins % 60;
    return [NSString stringWithFormat:@"~%ldh%02ldm", (long)hrs, (long)mins];
}

// MARK: - Géométrie Dynamic Island scindée (Pilule gauche + Rond droit)

- (CGRect)pillFrameForWindow:(UIWindow *)window expanded:(BOOL)expanded itemCount:(NSUInteger)itemCount {
    CGFloat topInset = window.safeAreaInsets.top;
    CGFloat pillY = (topInset >= 48.0) ? (topInset - 2.0) : (MAX(topInset, 20.0) + 4.0);
    CGFloat circleSize = 50.0;
    CGFloat gap = 8.0;
    CGFloat maxTotalW = window.bounds.size.width - 20.0;
    CGFloat maxPillW = maxTotalW - circleSize - gap;
    CGFloat pillWidth = expanded ? MIN(306.0, maxPillW) : MIN(266.0, maxPillW);
    CGFloat headerH = 50.0;
    CGFloat listH = 0.0;
    if (expanded && itemCount > 0) {
        listH = MIN((CGFloat)itemCount * 46.0 + 10.0, 236.0);
    }
    CGFloat totalGroupW = pillWidth + gap + circleSize;
    CGFloat pillX = (window.bounds.size.width - totalGroupW) * 0.5;
    return CGRectMake(pillX, pillY, pillWidth, headerH + listH);
}

- (CGRect)circleFrameForPillFrame:(CGRect)pillFrame {
    return CGRectMake(CGRectGetMaxX(pillFrame) + 8.0, pillFrame.origin.y, 50.0, 50.0);
}

- (void)ensurePillOnMainThread {
    UIWindow *window = [self activeKeyWindow];
    if (!window) return;

    CGRect targetFrame = [self pillFrameForWindow:window
                                         expanded:(self.isExpanded && self.entries.count > 0)
                                        itemCount:self.entries.count];
    CGFloat pillWidth = targetFrame.size.width;
    CGFloat headerH = 50.0;

    if (!self.pillView || self.pillView.superview != window) {
        [self.pillView removeFromSuperview];
        [self.historyCircleButton removeFromSuperview];

        UIView *pill = [[UIView alloc] initWithFrame:targetFrame];
        pill.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.96];
        pill.layer.cornerRadius = 25.0;
        pill.layer.borderWidth = 0.8;
        pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
        pill.layer.shadowColor = UIColor.blackColor.CGColor;
        pill.layer.shadowOpacity = 0.4;
        pill.layer.shadowRadius = 10.0;
        pill.layer.shadowOffset = CGSizeMake(0, 4);
        pill.clipsToBounds = YES;
        pill.alpha = 0.0;
        pill.layer.zPosition = 99999;
        pill.userInteractionEnabled = YES;

        UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, pillWidth, headerH)];
        header.userInteractionEnabled = YES;
        UITapGestureRecognizer *tap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePillHeaderTapped)];
        [header addGestureRecognizer:tap];
        [pill addSubview:header];

        UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(13, 15, 20, 20)];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.tintColor = [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0];
        [header addSubview:icon];

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(38, 6, pillWidth - 62, 18)];
        label.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightSemibold];
        label.textColor = UIColor.whiteColor;
        label.textAlignment = NSTextAlignmentLeft;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.76;
        [header addSubview:label];

        UILabel *subLabel = [[UILabel alloc] initWithFrame:CGRectMake(38, 25, pillWidth - 62, 15)];
        subLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
        subLabel.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
        subLabel.textAlignment = NSTextAlignmentLeft;
        subLabel.adjustsFontSizeToFitWidth = YES;
        subLabel.minimumScaleFactor = 0.76;
        [header addSubview:subLabel];

        UIImageView *chevron = [[UIImageView alloc] initWithFrame:CGRectMake(pillWidth - 24, 17, 14, 14)];
        chevron.contentMode = UIViewContentModeScaleAspectFit;
        chevron.tintColor = [UIColor colorWithWhite:0.7 alpha:1.0];
        [header addSubview:chevron];

        UIView *track = [[UIView alloc] initWithFrame:CGRectMake(16, headerH - 4.0, pillWidth - 32, 3.0)];
        track.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        track.layer.cornerRadius = 1.5;
        track.clipsToBounds = YES;

        UIView *fill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 3.0)];
        fill.backgroundColor = [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0];
        [track addSubview:fill];
        [header addSubview:track];

        UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, headerH, pillWidth, 0)];
        scroll.showsVerticalScrollIndicator = YES;
        scroll.alwaysBounceVertical = NO;
        [pill addSubview:scroll];

        UIButton *circle = [UIButton buttonWithType:UIButtonTypeSystem];
        circle.frame = [self circleFrameForPillFrame:targetFrame];
        circle.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.96];
        circle.layer.cornerRadius = 25.0;
        circle.layer.borderWidth = 0.8;
        circle.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        circle.layer.shadowColor = UIColor.blackColor.CGColor;
        circle.layer.shadowOpacity = 0.4;
        circle.layer.shadowRadius = 10.0;
        circle.layer.shadowOffset = CGSizeMake(0, 4);
        circle.tintColor = UIColor.whiteColor;
        circle.alpha = 0.0;
        circle.layer.zPosition = 99999;

        UIImageSymbolConfiguration *histCfg =
            [UIImageSymbolConfiguration configurationWithPointSize:17.0 weight:UIImageSymbolWeightSemibold];
        [circle setImage:[UIImage systemImageNamed:@"clock.arrow.circlepath" withConfiguration:histCfg]
                forState:UIControlStateNormal];
        [circle addTarget:self action:@selector(openHistoryPanel) forControlEvents:UIControlEventTouchUpInside];

        [window addSubview:pill];
        [window addSubview:circle];

        self.pillView = pill;
        self.pillHeaderView = header;
        self.pillIconView = icon;
        self.pillLabel = label;
        self.pillSubLabel = subLabel;
        self.pillChevronView = chevron;
        self.pillBarTrack = track;
        self.pillBarFill = fill;
        self.pillListScrollView = scroll;
        self.historyCircleButton = circle;
    } else {
        [window bringSubviewToFront:self.pillView];
        [window bringSubviewToFront:self.historyCircleButton];
    }
}

- (void)layoutPillSubviewsAnimated:(BOOL)animated {
    UIWindow *window = [self activeKeyWindow];
    if (!window || !self.pillView) return;

    BOOL showList = (self.isExpanded && self.entries.count > 0);
    CGRect targetFrame = [self pillFrameForWindow:window expanded:showList itemCount:self.entries.count];
    CGRect circleFrame = [self circleFrameForPillFrame:targetFrame];
    CGFloat w = targetFrame.size.width;
    CGFloat headerH = 50.0;
    CGFloat listH = MAX(0.0, targetFrame.size.height - headerH);

    void (^applyLayout)(void) = ^{
        self.pillView.frame = targetFrame;
        self.historyCircleButton.frame = circleFrame;
        self.pillHeaderView.frame = CGRectMake(0, 0, w, headerH);
        self.pillLabel.frame = CGRectMake(38, 6, w - 62, 18);
        self.pillSubLabel.frame = CGRectMake(38, 25, w - 62, 15);
        self.pillChevronView.frame = CGRectMake(w - 24, 17, 14, 14);
        self.pillBarTrack.frame = CGRectMake(16, headerH - 4.0, w - 32, 3.0);
        self.pillListScrollView.frame = CGRectMake(0, headerH, w, listH);
        self.pillListScrollView.alpha = showList ? 1.0 : 0.0;
    };

    if (animated) {
        [UIView animateWithDuration:0.25
                              delay:0.0
             usingSpringWithDamping:0.84
              initialSpringVelocity:0.6
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:applyLayout
                         completion:nil];
    } else {
        applyLayout();
    }
}

- (void)rebuildExpandedListOnMainThread {
    if (!self.isExpanded || !self.pillListScrollView) return;

    for (UIView *sub in [self.pillListScrollView.subviews copy]) {
        [sub removeFromSuperview];
    }

    CGFloat w = self.pillListScrollView.bounds.size.width;
    if (w < 100.0) w = 266.0;

    CGFloat y = 4.0;
    CGFloat rowH = 46.0;

    for (NFBDownloadEntry *entry in self.entries) {
        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(8, y, w - 16, rowH - 4)];
        row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        row.layer.cornerRadius = 11.0;

        UIImageView *thumbView = [[UIImageView alloc] initWithFrame:CGRectMake(6, 5, 32, 32)];
        thumbView.layer.cornerRadius = 7.0;
        thumbView.clipsToBounds = YES;
        thumbView.contentMode = UIViewContentModeScaleAspectFill;
        thumbView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        if (entry.thumbnail) {
            thumbView.image = entry.thumbnail;
        } else {
            thumbView.contentMode = UIViewContentModeCenter;
            thumbView.tintColor = [UIColor colorWithWhite:0.6 alpha:1.0];
            thumbView.image = [UIImage systemImageNamed:@"film"];
        }
        [row addSubview:thumbView];

        NSInteger pct = (NSInteger)llround(entry.progress * 100.0);
        BOOL isLarge = (entry.expectedBytes >= kNFBLargeFileWarningBytes);

        NSString *sizeText = @"Calcul...";
        if (entry.expectedBytes > 0) {
            double wMB = (double)entry.writtenBytes / (1024.0 * 1024.0);
            double eMB = (double)entry.expectedBytes / (1024.0 * 1024.0);
            sizeText = [NSString stringWithFormat:@"%.0f/%.0f Mo", wMB, eMB];
        }

        UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectMake(44, 5, w - 104, 16)];
        titleLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
        titleLbl.textColor = entry.isPaused ? [UIColor systemYellowColor]
                                            : (isLarge ? [UIColor systemOrangeColor] : UIColor.whiteColor);
        titleLbl.text = entry.isPaused
                            ? [NSString stringWithFormat:@"⏸ Vidéo #%ld (Pause)", (long)entry.displayIndex]
                            : (isLarge
                                   ? [NSString stringWithFormat:@"⚠️ Vidéo #%ld (>500 Mo)", (long)entry.displayIndex]
                                   : [NSString stringWithFormat:@"Vidéo #%ld", (long)entry.displayIndex]);
        [row addSubview:titleLbl];

        UILabel *detailLbl = [[UILabel alloc] initWithFrame:CGRectMake(44, 22, w - 104, 14)];
        detailLbl.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightRegular];
        detailLbl.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
        detailLbl.text = [NSString stringWithFormat:@"%@ • %ld%%", sizeText, (long)pct];
        [row addSubview:detailLbl];

        UIButton *cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        cancelBtn.frame = CGRectMake(row.bounds.size.width - 34, 7, 28, 28);
        cancelBtn.backgroundColor = [UIColor colorWithRed:0.9 green:0.25 blue:0.25 alpha:0.22];
        cancelBtn.tintColor = [UIColor systemRedColor];
        cancelBtn.layer.cornerRadius = 14.0;
        UIImageSymbolConfiguration *xCfg =
            [UIImageSymbolConfiguration configurationWithPointSize:10.5 weight:UIImageSymbolWeightBold];
        [cancelBtn setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:xCfg]
                   forState:UIControlStateNormal];

        __weak typeof(self) weakSelf = self;
        [cancelBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            [weakSelf cancelEntry:entry];
        }] forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:cancelBtn];

        [self.pillListScrollView addSubview:row];
        y += rowH;
    }

    self.pillListScrollView.contentSize = CGSizeMake(w, y + 4.0);
}

// MARK: - Panneau Historique & Contrôle (Rond droit)

- (void)openHistoryPanel {
    UIWindow *window = [self activeKeyWindow];
    if (!window) return;

    UIImpactFeedbackGenerator *impact =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [impact impactOccurred];

    [self closeHistoryPanelAnimated:NO];

    UIView *backdrop = [[UIView alloc] initWithFrame:window.bounds];
    backdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    backdrop.alpha = 0.0;
    backdrop.layer.zPosition = 100000;

    UIButton *dismissBg = [UIButton buttonWithType:UIButtonTypeCustom];
    dismissBg.frame = backdrop.bounds;
    [dismissBg addTarget:self action:@selector(handleClosePanelTap) forControlEvents:UIControlEventTouchUpInside];
    [backdrop addSubview:dismissBg];

    CGFloat cardW = MIN(372.0, window.bounds.size.width - 24.0);
    CGFloat cardH = MIN(560.0, window.bounds.size.height - window.safeAreaInsets.top - window.safeAreaInsets.bottom - 60.0);
    CGFloat cardX = (window.bounds.size.width - cardW) * 0.5;
    CGFloat cardY = window.safeAreaInsets.top + 24.0;

    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(cardX, cardY, cardW, cardH)];
    card.backgroundColor = [UIColor colorWithWhite:0.09 alpha:0.98];
    card.layer.cornerRadius = 24.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
    card.clipsToBounds = YES;
    [backdrop addSubview:card];

    UILabel *headerTitle = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, cardW - 64, 24)];
    headerTitle.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    headerTitle.textColor = UIColor.whiteColor;
    headerTitle.text = @"Téléchargements & Historique";
    [card addSubview:headerTitle];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.frame = CGRectMake(cardW - 42, 12, 30, 30);
    closeBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    closeBtn.tintColor = UIColor.whiteColor;
    closeBtn.layer.cornerRadius = 15.0;
    [closeBtn setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    [closeBtn addTarget:self action:@selector(handleClosePanelTap) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:closeBtn];

    UIView *engageBox = [[UIView alloc] initWithFrame:CGRectMake(14, 50, cardW - 28, 50)];
    engageBox.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    engageBox.layer.cornerRadius = 14.0;

    UILabel *engageTitle = [[UILabel alloc] initWithFrame:CGRectMake(12, 7, cardW - 100, 18)];
    engageTitle.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    engageTitle.textColor = UIColor.whiteColor;
    engageTitle.text = @"Auto-Like + Signet (Algo X)";
    [engageBox addSubview:engageTitle];

    UILabel *engageSub = [[UILabel alloc] initWithFrame:CGRectMake(12, 26, cardW - 100, 15)];
    engageSub.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    engageSub.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    engageSub.text = @"Délai naturel 1-3s après téléchargement";
    [engageBox addSubview:engageSub];

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = [self isAutoEngageEnabled];
    sw.center = CGPointMake(engageBox.bounds.size.width - 36, 25);
    [sw addTarget:self action:@selector(handleAutoEngageSwitch:) forControlEvents:UIControlEventValueChanged];
    [engageBox addSubview:sw];
    [card addSubview:engageBox];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 108, cardW, cardH - 116)];
    scroll.showsVerticalScrollIndicator = YES;
    [card addSubview:scroll];

    [window addSubview:backdrop];
    self.panelBackdropView = backdrop;
    self.panelCardView = card;
    self.panelScrollView = scroll;
    self.autoEngageSwitch = sw;

    [self rebuildHistoryPanelContent];

    [UIView animateWithDuration:0.2 animations:^{
        backdrop.alpha = 1.0;
    }];
}

- (void)handleAutoEngageSwitch:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:kNFBAutoEngageEnabledDefaultsKey];
}

- (void)handleClosePanelTap {
    [self closeHistoryPanelAnimated:YES];
}

- (void)closeHistoryPanelAnimated:(BOOL)animated {
    if (!self.panelBackdropView) return;
    UIView *toRemove = self.panelBackdropView;
    self.panelBackdropView = nil;
    self.panelCardView = nil;
    self.panelScrollView = nil;
    self.autoEngageSwitch = nil;

    if (animated) {
        [UIView animateWithDuration:0.18 animations:^{
            toRemove.alpha = 0.0;
        } completion:^(BOOL finished) {
            [toRemove removeFromSuperview];
        }];
    } else {
        [toRemove removeFromSuperview];
    }
}

- (void)rebuildHistoryPanelContent {
    if (!self.panelScrollView) return;

    for (UIView *sub in [self.panelScrollView.subviews copy]) {
        [sub removeFromSuperview];
    }

    CGFloat w = self.panelScrollView.bounds.size.width;
    CGFloat y = 4.0;

    if (self.entries.count > 0) {
        UILabel *secLbl = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w - 130, 20)];
        secLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
        secLbl.textColor = [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0];
        secLbl.text = [NSString stringWithFormat:@"EN COURS (%lu)", (unsigned long)self.entries.count];
        [self.panelScrollView addSubview:secLbl];

        BOOL anyRunning = [self hasRunningDownloads];
        UIButton *allPauseBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        allPauseBtn.frame = CGRectMake(w - 116, y - 3, 102, 26);
        allPauseBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        allPauseBtn.layer.cornerRadius = 13.0;
        allPauseBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        [allPauseBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [allPauseBtn setTitle:(anyRunning ? @"Tout pauser" : @"Tout reprendre") forState:UIControlStateNormal];

        __weak typeof(self) weakSelf = self;
        [allPauseBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            if ([weakSelf hasRunningDownloads]) {
                for (NFBDownloadEntry *e in [weakSelf.entries copy]) {
                    if (!e.isPaused) [weakSelf pauseEntry:e];
                }
            } else {
                for (NFBDownloadEntry *e in [weakSelf.entries copy]) {
                    if (e.isPaused) [weakSelf resumeEntry:e];
                }
            }
            [weakSelf rebuildHistoryPanelContent];
        }] forControlEvents:UIControlEventTouchUpInside];
        [self.panelScrollView addSubview:allPauseBtn];
        y += 28.0;

        for (NFBDownloadEntry *entry in self.entries) {
            UIView *row = [[UIView alloc] initWithFrame:CGRectMake(14, y, w - 28, 60)];
            row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.07];
            row.layer.cornerRadius = 14.0;

            UIImageView *thumb = [[UIImageView alloc] initWithFrame:CGRectMake(8, 8, 44, 44)];
            thumb.layer.cornerRadius = 9.0;
            thumb.clipsToBounds = YES;
            thumb.contentMode = UIViewContentModeScaleAspectFill;
            thumb.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
            thumb.image = entry.thumbnail ?: [UIImage systemImageNamed:@"film"];
            [row addSubview:thumb];

            NSInteger pct = (NSInteger)llround(entry.progress * 100.0);
            NSString *sizeStr = @"Calcul...";
            if (entry.expectedBytes > 0) {
                sizeStr = [NSString stringWithFormat:@"%.1f / %.1f Mo",
                           (double)entry.writtenBytes / (1024.0 * 1024.0),
                           (double)entry.expectedBytes / (1024.0 * 1024.0)];
            }

            UILabel *tLbl = [[UILabel alloc] initWithFrame:CGRectMake(60, 10, row.bounds.size.width - 140, 18)];
            tLbl.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
            tLbl.textColor = entry.isPaused ? [UIColor systemYellowColor] : UIColor.whiteColor;
            tLbl.text = [NSString stringWithFormat:@"Vidéo #%ld • %ld%%", (long)entry.displayIndex, (long)pct];
            [row addSubview:tLbl];

            UILabel *dLbl = [[UILabel alloc] initWithFrame:CGRectMake(60, 31, row.bounds.size.width - 140, 16)];
            dLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightRegular];
            dLbl.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
            dLbl.text = entry.isPaused ? [NSString stringWithFormat:@"En pause • %@", sizeStr] : sizeStr;
            [row addSubview:dLbl];

            UIButton *prBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            prBtn.frame = CGRectMake(row.bounds.size.width - 74, 15, 30, 30);
            prBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
            prBtn.tintColor = entry.isPaused ? [UIColor systemGreenColor] : [UIColor systemYellowColor];
            prBtn.layer.cornerRadius = 15.0;
            [prBtn setImage:[UIImage systemImageNamed:(entry.isPaused ? @"play.fill" : @"pause.fill")]
                   forState:UIControlStateNormal];
            [prBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
                if (entry.isPaused) {
                    [weakSelf resumeEntry:entry];
                } else {
                    [weakSelf pauseEntry:entry];
                }
                [weakSelf rebuildHistoryPanelContent];
            }] forControlEvents:UIControlEventTouchUpInside];
            [row addSubview:prBtn];

            UIButton *cBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            cBtn.frame = CGRectMake(row.bounds.size.width - 38, 15, 30, 30);
            cBtn.backgroundColor = [UIColor colorWithRed:0.9 green:0.25 blue:0.25 alpha:0.22];
            cBtn.tintColor = [UIColor systemRedColor];
            cBtn.layer.cornerRadius = 15.0;
            [cBtn setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
            [cBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
                [weakSelf cancelEntry:entry];
                [weakSelf rebuildHistoryPanelContent];
            }] forControlEvents:UIControlEventTouchUpInside];
            [row addSubview:cBtn];

            [self.panelScrollView addSubview:row];
            y += 66.0;
        }
        y += 8.0;
    }

    UILabel *histLbl = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w - 32, 20)];
    histLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
    histLbl.textColor = [UIColor systemGreenColor];
    histLbl.text = [NSString stringWithFormat:@"ENREGISTRÉES (%lu)", (unsigned long)self.historyRecords.count];
    [self.panelScrollView addSubview:histLbl];
    y += 26.0;

    if (self.historyRecords.count == 0) {
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w - 32, 30)];
        empty.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
        empty.textColor = [UIColor colorWithWhite:0.55 alpha:1.0];
        empty.text = @"Aucune vidéo enregistrée pour le moment.";
        [self.panelScrollView addSubview:empty];
        y += 36.0;
    } else {
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"dd/MM HH:mm";

        for (NSDictionary *rec in self.historyRecords) {
            UIView *row = [[UIView alloc] initWithFrame:CGRectMake(14, y, w - 28, 58)];
            row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
            row.layer.cornerRadius = 13.0;

            UIImageView *thumb = [[UIImageView alloc] initWithFrame:CGRectMake(7, 7, 44, 44)];
            thumb.layer.cornerRadius = 8.0;
            thumb.clipsToBounds = YES;
            thumb.contentMode = UIViewContentModeScaleAspectFill;
            thumb.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
            UIImage *img = [self loadThumbnailFileName:rec[@"thumb"]];
            thumb.image = img ?: [UIImage systemImageNamed:@"checkmark.circle.fill"];
            [row addSubview:thumb];

            double mb = [rec[@"size"] longLongValue] / (1024.0 * 1024.0);
            NSDate *dt = [NSDate dateWithTimeIntervalSince1970:[rec[@"date"] doubleValue]];
            NSString *dateStr = [df stringFromDate:dt];

            UILabel *tLbl = [[UILabel alloc] initWithFrame:CGRectMake(60, 10, row.bounds.size.width - 74, 18)];
            tLbl.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
            tLbl.textColor = UIColor.whiteColor;
            tLbl.text = [NSString stringWithFormat:@"Vidéo enregistrée • %.1f Mo", mb];
            [row addSubview:tLbl];

            UILabel *dLbl = [[UILabel alloc] initWithFrame:CGRectMake(60, 30, row.bounds.size.width - 74, 16)];
            dLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightRegular];
            dLbl.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
            dLbl.text = [NSString stringWithFormat:@"Dans Photos • %@", dateStr];
            [row addSubview:dLbl];

            [self.panelScrollView addSubview:row];
            y += 64.0;
        }
    }

    self.panelScrollView.contentSize = CGSizeMake(w, y + 12.0);
}

// MARK: - Actions Pause / Reprendre / Annuler

- (void)pauseEntry:(NFBDownloadEntry *)entry {
    if (!entry || entry.isPaused || !entry.task) return;
    entry.isPaused = YES;
    NSURLSessionDownloadTask *task = entry.task;
    [self.taskIDToEntry removeObjectForKey:@(task.taskIdentifier)];
    entry.task = nil;

    __weak typeof(self) weakSelf = self;
    [task cancelByProducingResumeData:^(NSData *resumeData) {
        dispatch_async(dispatch_get_main_queue(), ^{
            entry.resumeData = resumeData;
            [weakSelf endBackgroundProtectionIfIdle];
            [weakSelf updatePillProgressOnMainThreadForce:YES];
            if (weakSelf.panelScrollView) {
                [weakSelf rebuildHistoryPanelContent];
            }
        });
    }];
}

- (void)resumeEntry:(NFBDownloadEntry *)entry {
    if (!entry || !entry.isPaused) return;
    entry.isPaused = NO;

    NSURLSessionDownloadTask *newTask = nil;
    if (entry.resumeData.length > 0) {
        newTask = [self.session downloadTaskWithResumeData:entry.resumeData];
        entry.resumeData = nil;
    } else if (entry.sourceURL) {
        newTask = [self.session downloadTaskWithURL:entry.sourceURL];
    }
    if (!newTask) return;

    newTask.priority = NSURLSessionTaskPriorityHigh;
    entry.task = newTask;
    self.taskIDToEntry[@(newTask.taskIdentifier)] = entry;

    [self beginBackgroundProtectionIfNeeded];
    [self applyFeedNetworkPriority];
    [newTask resume];
    [self updatePillProgressOnMainThreadForce:YES];
}

- (void)cancelEntry:(NFBDownloadEntry *)entry {
    if (!entry) return;
    if (entry.task) {
        [self.taskIDToEntry removeObjectForKey:@(entry.task.taskIdentifier)];
        [entry.task cancel];
        entry.task = nil;
    }
    entry.resumeData = nil;
    [self.entries removeObject:entry];

    if (self.batchTotalCount > 0) {
        self.batchTotalCount -= 1;
    }

    UIImpactFeedbackGenerator *impact =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [impact impactOccurred];

    if (self.entries.count == 0) {
        self.isExpanded = NO;
        self.batchTotalCount = 0;
        self.batchCompletedCount = 0;
        self.batchCompletedBytes = 0;
        self.smoothedBytesPerSecond = 0;
        [self layoutPillSubviewsAnimated:YES];
        [self endBackgroundProtectionIfIdle];
        [self showTransientPillMessage:@"Téléchargement annulé"
                                  icon:@"xmark.circle.fill"
                                 color:[UIColor systemOrangeColor]];
    } else {
        [self endBackgroundProtectionIfIdle];
        [self layoutPillSubviewsAnimated:YES];
        [self rebuildExpandedListOnMainThread];
        [self updatePillProgressOnMainThreadForce:YES];
    }
}

- (void)handlePillHeaderTapped {
    if (self.entries.count == 0) return;
    self.isExpanded = !self.isExpanded;

    UIImpactFeedbackGenerator *impact =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [impact impactOccurred];

    [self layoutPillSubviewsAnimated:YES];
    if (self.isExpanded) {
        [self rebuildExpandedListOnMainThread];
    }
    [self updatePillProgressOnMainThreadForce:YES];
}

// MARK: - Affichage Pilule + Rond

- (void)showTransientPillMessage:(NSString *)message icon:(NSString *)symbolName color:(UIColor *)color {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.entries.count > 0) return;
        self.isExpanded = NO;
        [self ensurePillOnMainThread];
        if (!self.pillView) return;

        [self layoutPillSubviewsAnimated:YES];

        self.pillGeneration += 1;
        NSUInteger genID = self.pillGeneration;

        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
        self.pillIconView.image = [UIImage systemImageNamed:symbolName withConfiguration:cfg];
        self.pillIconView.tintColor = color;
        self.pillLabel.text = message;
        self.pillSubLabel.text = @"Rond droit : Historique & Pause";
        self.pillChevronView.hidden = YES;
        self.pillView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
        self.pillBarFill.backgroundColor = color;
        self.pillBarFill.frame = CGRectMake(0, 0, self.pillBarTrack.bounds.size.width, 3.0);

        [UIView animateWithDuration:0.2 animations:^{
            self.pillView.alpha = 1.0;
            self.historyCircleButton.alpha = 1.0;
        }];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.pillGeneration == genID && self.entries.count == 0 && !self.panelBackdropView) {
                [UIView animateWithDuration:0.25 animations:^{
                    self.pillView.alpha = 0.0;
                    self.historyCircleButton.alpha = 0.0;
                }];
            }
        });
    });
}

- (void)updatePillProgressOnMainThreadForce:(BOOL)force {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!force && (now - self.lastUIUpdateTime) < 0.25) {
        return;
    }
    self.lastUIUpdateTime = now;

    [self ensurePillOnMainThread];
    if (!self.pillView) return;

    NSUInteger activeCount = self.entries.count;
    if (activeCount == 0) return;

    self.pillGeneration += 1;

    long long activeWritten = 0;
    long long activeExpected = 0;
    double activeProgressSum = 0.0;
    BOOL hasLargeFile = NO;
    BOOL allPaused = YES;

    for (NFBDownloadEntry *e in self.entries) {
        if (!e.isPaused) allPaused = NO;
        activeWritten += e.writtenBytes;
        if (e.expectedBytes > 0) {
            activeExpected += e.expectedBytes;
            if (e.expectedBytes >= kNFBLargeFileWarningBytes) {
                hasLargeFile = YES;
            }
        }
        activeProgressSum += e.progress;
    }

    long long totalWrittenBatch = self.batchCompletedBytes + activeWritten;
    long long totalExpectedBatch = self.batchCompletedBytes + activeExpected;

    if (!allPaused && self.lastSpeedSampleTime > 0 && (now - self.lastSpeedSampleTime) >= 0.45) {
        double dt = now - self.lastSpeedSampleTime;
        long long dBytes = totalWrittenBatch - self.lastSpeedSampleBytes;
        if (dBytes >= 0 && dt > 0.0) {
            double instantSpeed = (double)dBytes / dt;
            if (self.smoothedBytesPerSecond <= 0.0) {
                self.smoothedBytesPerSecond = instantSpeed;
            } else {
                self.smoothedBytesPerSecond = 0.35 * instantSpeed + 0.65 * self.smoothedBytesPerSecond;
            }
        }
        self.lastSpeedSampleTime = now;
        self.lastSpeedSampleBytes = totalWrittenBatch;
    } else if (self.lastSpeedSampleTime == 0) {
        self.lastSpeedSampleTime = now;
        self.lastSpeedSampleBytes = totalWrittenBatch;
    }

    NSInteger total = MAX(self.batchTotalCount, (NSInteger)activeCount);
    double overallProgress = 0.0;
    if (totalExpectedBatch > 0 && activeExpected > 0) {
        overallProgress = (double)totalWrittenBatch / (double)totalExpectedBatch;
    } else {
        overallProgress = ((double)self.batchCompletedCount + activeProgressSum) / (double)MAX(total, 1);
    }
    overallProgress = MAX(0.03, MIN(0.99, overallProgress));
    NSInteger percent = (NSInteger)llround(overallProgress * 100.0);

    NSInteger currentIndex = MIN(self.batchCompletedCount + 1, total);
    NSString *countStr = (total > 1)
                             ? [NSString stringWithFormat:@"%ld/%ld", (long)currentIndex, (long)total]
                             : @"1 vidéo";

    double writtenMB = (double)totalWrittenBatch / (1024.0 * 1024.0);
    double expectedMB = (double)totalExpectedBatch / (1024.0 * 1024.0);
    NSString *sizeStr = (totalExpectedBatch > 0)
                            ? [NSString stringWithFormat:@"%.0f/%.0f Mo", writtenMB, expectedMB]
                            : [NSString stringWithFormat:@"%.1f Mo", writtenMB];

    double speedMBs = self.smoothedBytesPerSecond / (1024.0 * 1024.0);
    NSString *speedStr = (speedMBs > 0.05)
                             ? [NSString stringWithFormat:@"%.1f Mo/s", speedMBs]
                             : @"-- Mo/s";

    NSString *etaStr = @"--";
    if (!allPaused && self.smoothedBytesPerSecond > 1024.0 && totalExpectedBatch > totalWrittenBatch) {
        double remSec = (double)(totalExpectedBatch - totalWrittenBatch) / self.smoothedBytesPerSecond;
        etaStr = [self formattedETAForSeconds:remSec];
    }

    UIColor *accent = allPaused
                          ? [UIColor systemYellowColor]
                          : (hasLargeFile
                                 ? [UIColor systemOrangeColor]
                                 : [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0]);

    NSString *iconName = allPaused
                             ? @"pause.circle.fill"
                             : (hasLargeFile ? @"exclamationmark.triangle.fill" : @"arrow.down.circle.fill");
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
    self.pillIconView.image = [UIImage systemImageNamed:iconName withConfiguration:cfg];
    self.pillIconView.tintColor = accent;
    self.pillView.layer.borderColor = hasLargeFile
                                          ? [UIColor systemOrangeColor].CGColor
                                          : [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;

    self.pillLabel.text = [NSString stringWithFormat:@"%@ • %ld%% • %@", countStr, (long)percent, sizeStr];
    self.pillSubLabel.text = allPaused
                                 ? @"En pause • Touche le rond droit"
                                 : [NSString stringWithFormat:@"%@ • ⏱ %@%@",
                                    speedStr, etaStr, hasLargeFile ? @" • >500 Mo !" : @""];

    UIImageSymbolConfiguration *chevCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:12.0 weight:UIImageSymbolWeightBold];
    self.pillChevronView.hidden = NO;
    self.pillChevronView.image = [UIImage systemImageNamed:(self.isExpanded ? @"chevron.up" : @"chevron.down")
                                         withConfiguration:chevCfg];
    self.pillBarFill.backgroundColor = accent;

    [self layoutPillSubviewsAnimated:NO];
    if (self.isExpanded) {
        [self rebuildExpandedListOnMainThread];
    }
    if (self.panelScrollView) {
        [self rebuildHistoryPanelContent];
    }

    CGFloat targetWidth = self.pillBarTrack.bounds.size.width * overallProgress;
    [UIView animateWithDuration:0.18 animations:^{
        self.pillView.alpha = 1.0;
        self.historyCircleButton.alpha = 1.0;
        self.pillBarFill.frame = CGRectMake(0, 0, targetWidth, 3.0);
    }];
}

- (void)finishEntry:(NFBDownloadEntry *)entry success:(BOOL)success finalThumb:(UIImage *)finalThumb {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!entry || ![self.entries containsObject:entry]) return;

        long long finalSize = MAX(entry.expectedBytes, entry.writtenBytes);
        if (entry.task) {
            [self.taskIDToEntry removeObjectForKey:@(entry.task.taskIdentifier)];
            entry.task = nil;
        }
        [self.entries removeObject:entry];

        if (success) {
            self.batchCompletedCount += 1;
            self.batchCompletedBytes += finalSize;
            [self recordCompletedDownloadKey:entry.mediaKey
                                   sizeBytes:finalSize
                                   thumbnail:(finalThumb ?: entry.thumbnail)];
            UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
            [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
        }

        if (self.entries.count > 0) {
            if (self.isExpanded) {
                [self layoutPillSubviewsAnimated:YES];
                [self rebuildExpandedListOnMainThread];
            }
            [self updatePillProgressOnMainThreadForce:YES];
        } else {
            NSInteger savedCount = self.batchCompletedCount;
            self.batchTotalCount = 0;
            self.batchCompletedCount = 0;
            self.batchCompletedBytes = 0;
            self.lastSpeedSampleTime = 0;
            self.lastSpeedSampleBytes = 0;
            self.smoothedBytesPerSecond = 0;
            self.isExpanded = NO;

            [self endBackgroundProtectionIfIdle];

            if (self.panelScrollView) {
                [self rebuildHistoryPanelContent];
            }

            if (savedCount > 0) {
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

- (void)enqueueDownloadWithURL:(NSURL *)url
                      mediaKey:(NSString *)mediaKey
                     thumbnail:(UIImage *)thumbnail {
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

        for (NFBDownloadEntry *existing in self.entries) {
            if ([existing.mediaKey isEqualToString:key]) {
                return;
            }
        }

        UIImpactFeedbackGenerator *impact =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [impact impactOccurred];

        if (self.entries.count == 0) {
            self.batchTotalCount = 0;
            self.batchCompletedCount = 0;
            self.batchCompletedBytes = 0;
            self.lastSpeedSampleTime = 0;
            self.lastSpeedSampleBytes = 0;
            self.smoothedBytesPerSecond = 0;
        }
        self.batchTotalCount += 1;

        [self beginBackgroundProtectionIfNeeded];

        NSURLSessionDownloadTask *task = [self.session downloadTaskWithURL:url];
        task.priority = NSURLSessionTaskPriorityHigh;

        NFBDownloadEntry *entry = [NFBDownloadEntry new];
        entry.mediaKey = key;
        entry.sourceURL = url;
        entry.displayIndex = self.batchTotalCount;
        entry.task = task;
        entry.progress = 0.03;
        entry.thumbnail = thumbnail;

        [self.entries addObject:entry];
        self.taskIDToEntry[@(task.taskIdentifier)] = entry;

        [self applyFeedNetworkPriority];

        if (self.isExpanded) {
            [self layoutPillSubviewsAnimated:YES];
            [self rebuildExpandedListOnMainThread];
        }
        [self updatePillProgressOnMainThreadForce:YES];
        [task resume];
    });
}

// MARK: - NSURLSessionDownloadDelegate

- (void)URLSession:(NSURLSession *)session
                 downloadTask:(NSURLSessionDownloadTask *)downloadTask
                 didWriteData:(int64_t)bytesWritten
            totalBytesWritten:(int64_t)totalBytesWritten
    totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    NSNumber *taskID = @(downloadTask.taskIdentifier);
    dispatch_async(dispatch_get_main_queue(), ^{
        NFBDownloadEntry *entry = self.taskIDToEntry[taskID];
        if (!entry) return;

        double progress = (totalBytesExpectedToWrite > 0)
                              ? ((double)totalBytesWritten / (double)totalBytesExpectedToWrite)
                              : 0.25;
        entry.progress = MAX(0.03, MIN(0.98, progress));
        entry.writtenBytes = totalBytesWritten;
        if (totalBytesExpectedToWrite > 0) {
            entry.expectedBytes = totalBytesExpectedToWrite;
            if (totalBytesExpectedToWrite >= kNFBLargeFileWarningBytes && !entry.largeFileWarned) {
                entry.largeFileWarned = YES;
                UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
                [gen notificationOccurred:UINotificationFeedbackTypeWarning];
                [self updatePillProgressOnMainThreadForce:YES];
                return;
            }
        }
        [self updatePillProgressOnMainThreadForce:NO];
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
        dispatch_async(dispatch_get_main_queue(), ^{
            NFBDownloadEntry *entry = self.taskIDToEntry[taskID];
            [self finishEntry:entry success:NO finalThumb:nil];
        });
        return;
    }

    UIImage *generatedThumb = nil;
    AVURLAsset *asset = [AVURLAsset assetWithURL:destURL];
    AVAssetImageGenerator *imgGen = [[AVAssetImageGenerator alloc] initWithAsset:asset];
    imgGen.appliesPreferredTrackTransform = YES;
    imgGen.maximumSize = CGSizeMake(160, 160);
    CGImageRef cgImg = [imgGen copyCGImageAtTime:CMTimeMakeWithSeconds(0.2, 600) actualTime:NULL error:nil];
    if (cgImg) {
        generatedThumb = [UIImage imageWithCGImage:cgImg];
        CGImageRelease(cgImg);
    }

    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:destURL];
    } completionHandler:^(BOOL success, NSError *error) {
        [[NSFileManager defaultManager] removeItemAtURL:destURL error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            NFBDownloadEntry *entry = self.taskIDToEntry[taskID];
            [self finishEntry:entry success:success finalThumb:generatedThumb];
        });
    }];
}

- (void)URLSession:(NSURLSession *)session
                    task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    if (!error || error.code == NSURLErrorCancelled) return;
    NSNumber *taskID = @(task.taskIdentifier);
    dispatch_async(dispatch_get_main_queue(), ^{
        NFBDownloadEntry *entry = self.taskIDToEntry[taskID];
        [self finishEntry:entry success:NO finalThumb:nil];
    });
}

@end

// MARK: - Helpers : Auto-Like + Signet naturel, capture miniature, détection stricte Plein écran / Reels

static NSString *const kNFBFullscreenBtnXKey = @"NFBFullscreenBtnCenterX_v1";
static NSString *const kNFBFullscreenBtnYKey = @"NFBFullscreenBtnCenterY_v1";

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

static BOOL NFBIsFullscreenPlayerLayer(AVPlayerLayer *playerLayer) {
    if (!playerLayer || !playerLayer.superlayer) return NO;
    UIView *hostView = NFBFindHostViewForLayer(playerLayer);
    if (!hostView || !hostView.window) return NO;

    BOOL inTableCell = NO;
    BOOL inCollectionCell = NO;
    UIView *cur = hostView;
    while (cur) {
        if ([cur isKindOfClass:[UITableViewCell class]]) {
            inTableCell = YES;
            break;
        }
        if ([cur isKindOfClass:[UICollectionViewCell class]]) {
            inCollectionCell = YES;
        }
        cur = cur.superview;
    }
    if (inTableCell) return NO; // Toujours l'accueil (Feed)

    CGSize screenSize = hostView.window.bounds.size;
    CGRect frameInWindow = [hostView convertRect:hostView.bounds toView:hostView.window];
    BOOL fullWidth = (frameInWindow.size.width >= screenSize.width - 8.0);
    BOOL fullHeight = (frameInWindow.size.height >= screenSize.height * 0.72);

    // En mode TikTok/Reels (UICollectionViewCell), la vidéo occupe quasi toute la hauteur
    if (inCollectionCell) {
        return fullWidth && fullHeight;
    }
    // En mode plein écran classique (hors cellule), exige toute la largeur et une vraie hauteur
    return fullWidth && (frameInWindow.size.height >= 200.0);
}

static UIImage *NFBCaptureSnapshotForView(UIView *view) {
    if (!view || view.bounds.size.width < 20 || view.bounds.size.height < 20) return nil;
    CGSize target = CGSizeMake(120, 120);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [view drawViewHierarchyInRect:CGRectMake(0, 0, target.width, target.height) afterScreenUpdates:NO];
    }];
}

static UIControl *NFBFindActionControlInView(UIView *root, NSArray<NSString *> *keywords) {
    if (!root || root.hidden || root.alpha < 0.05) return nil;
    NSString *clsName = NSStringFromClass([root class]);
    if ([root isKindOfClass:[UIControl class]]) {
        for (NSString *kw in keywords) {
            if ([clsName rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) {
                return (UIControl *)root;
            }
        }
    }
    for (UIView *sub in root.subviews) {
        UIControl *found = NFBFindActionControlInView(sub, keywords);
        if (found) return found;
    }
    return nil;
}

static void NFBTriggerAutoEngageFromHostView(UIView *hostView) {
    if (![[NFBQuickDownloadManager sharedManager] isAutoEngageEnabled] || !hostView) return;

    UIView *container = hostView;
    while (container.superview &&
           ![container isKindOfClass:[UITableViewCell class]] &&
           ![container isKindOfClass:[UICollectionViewCell class]]) {
        container = container.superview;
    }
    __weak UIView *weakContainer = container ?: hostView.window;

    double likeDelay = 0.8 + ((double)arc4random_uniform(70) / 100.0);
    double bookmarkDelay = likeDelay + 1.2 + ((double)arc4random_uniform(100) / 100.0);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(likeDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *c = weakContainer;
        if (!c || !c.window) return;
        UIControl *likeBtn = NFBFindActionControlInView(c, @[@"FavoriteButton", @"LikeButton"]);
        if (likeBtn && !likeBtn.isSelected) {
            [likeBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(bookmarkDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *c = weakContainer;
        if (!c || !c.window) return;
        UIControl *bmBtn = NFBFindActionControlInView(c, @[@"BookmarkButton"]);
        if (bmBtn && !bmBtn.isSelected) {
            [bmBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
    });
}

// MARK: - Bouton unique déplaçable au doigt (STRICTEMENT mode Plein écran / Reels)

@interface NFBFullscreenDownloadOverlay : NSObject
@property (nonatomic, strong) NSHashTable<AVPlayerLayer *> *fullscreenLayers;
@property (nonatomic, strong) NFBQuickDownloadButton *floatingButton;
@property (nonatomic, strong) NSTimer *pollTimer;
+ (instancetype)sharedOverlay;
- (void)registerFullscreenLayer:(AVPlayerLayer *)layer;
- (AVPlayerLayer *)resolveBestVisibleFullscreenLayer;
- (void)refreshNow;
@end

static void NFBHandleQuickDownloadTap(NFBQuickDownloadButton *sender, BOOL isFullscreenButton) {
    AVPlayerLayer *layer = isFullscreenButton
                               ? [[NFBFullscreenDownloadOverlay sharedOverlay] resolveBestVisibleFullscreenLayer]
                               : sender.nfb_playerLayer;
    AVPlayer *livePlayer = (layer && layer.superlayer) ? layer.player : nil;

    if (!livePlayer || ![livePlayer.currentItem.asset isKindOfClass:[AVURLAsset class]]) {
        UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
        [gen notificationOccurred:UINotificationFeedbackTypeError];
        [[NFBQuickDownloadManager sharedManager] showTransientPillMessage:@"Patiente 1 sec et réessaie"
                                                                     icon:@"hourglass"
                                                                    color:[UIColor systemOrangeColor]];
        return;
    }

    NSURL *rawURL = ((AVURLAsset *)livePlayer.currentItem.asset).URL;
    NSURL *targetURL = NFBResolveBestMP4URL(rawURL);
    NSString *mediaKey = NFBMediaKeyForURL(rawURL);

    if (targetURL) {
        sender.nfb_playerLayer = layer;
        sender.nfb_mediaKey = mediaKey;
        UIView *hostView = NFBFindHostViewForLayer(layer);
        UIImage *snap = NFBCaptureSnapshotForView(hostView);
        [[NFBQuickDownloadManager sharedManager] enqueueDownloadWithURL:targetURL
                                                               mediaKey:mediaKey
                                                              thumbnail:snap];
        NFBTriggerAutoEngageFromHostView(hostView);
    } else {
        UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
        [gen notificationOccurred:UINotificationFeedbackTypeError];
        [[NFBQuickDownloadManager sharedManager] showTransientPillMessage:@"Flux MP4 pas encore prêt"
                                                                     icon:@"exclamationmark.circle.fill"
                                                                    color:[UIColor systemOrangeColor]];
    }
}

@implementation NFBFullscreenDownloadOverlay

+ (instancetype)sharedOverlay {
    static NFBFullscreenDownloadOverlay *overlay = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        overlay = [[self alloc] init];
    });
    return overlay;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _fullscreenLayers = [NSHashTable weakObjectsHashTable];
    }
    return self;
}

- (void)registerFullscreenLayer:(AVPlayerLayer *)layer {
    if (!layer) return;
    [self.fullscreenLayers addObject:layer];
    [self startPollingIfNeeded];
    [self refreshNow];
}

- (void)startPollingIfNeeded {
    if (self.pollTimer) return;
    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                     repeats:YES
                                                       block:^(NSTimer *timer) {
        [weakSelf refreshNow];
    }];
}

- (void)stopPolling {
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (CGPoint)clampedCenter:(CGPoint)center inWindow:(UIWindow *)window {
    CGFloat radius = 22.0;
    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat minX = safe.left + radius + 8.0;
    CGFloat maxX = window.bounds.size.width - safe.right - radius - 8.0;
    CGFloat minY = safe.top + radius + 56.0;
    CGFloat maxY = window.bounds.size.height - safe.bottom - radius - 24.0;
    return CGPointMake(MAX(minX, MIN(maxX, center.x)), MAX(minY, MIN(maxY, center.y)));
}

- (void)ensureFloatingButtonInWindow:(UIWindow *)window {
    if (!window) return;
    if (!self.floatingButton) {
        NFBQuickDownloadButton *btn = [NFBQuickDownloadButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(0, 0, 44.0, 44.0);
        btn.layer.cornerRadius = 22.0;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
        btn.layer.shadowColor = UIColor.blackColor.CGColor;
        btn.layer.shadowOpacity = 0.35;
        btn.layer.shadowRadius = 6.0;
        btn.layer.shadowOffset = CGSizeMake(0, 2);
        btn.layer.zPosition = 99990;
        btn.hidden = YES;
        [btn nfb_setDownloadedStyle:NO];

        [btn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            NFBHandleQuickDownloadTap((NFBQuickDownloadButton *)action.sender, YES);
        }] forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan =
            [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
        [btn addGestureRecognizer:pan];

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        CGFloat savedX = [defaults objectForKey:kNFBFullscreenBtnXKey]
                             ? [defaults doubleForKey:kNFBFullscreenBtnXKey]
                             : (window.bounds.size.width - 34.0);
        CGFloat savedY = [defaults objectForKey:kNFBFullscreenBtnYKey]
                             ? [defaults doubleForKey:kNFBFullscreenBtnYKey]
                             : (window.bounds.size.height * 0.52);
        btn.center = [self clampedCenter:CGPointMake(savedX, savedY) inWindow:window];

        [window addSubview:btn];
        self.floatingButton = btn;
        [[NFBQuickDownloadManager sharedManager] registerButton:btn];
    } else if (self.floatingButton.superview != window) {
        [self.floatingButton removeFromSuperview];
        [window addSubview:self.floatingButton];
        self.floatingButton.center = [self clampedCenter:self.floatingButton.center inWindow:window];
    }
}

- (void)handleDrag:(UIPanGestureRecognizer *)pan {
    UIWindow *window = self.floatingButton.window;
    if (!window) return;

    CGPoint translation = [pan translationInView:window];
    CGPoint nextCenter = CGPointMake(self.floatingButton.center.x + translation.x,
                                     self.floatingButton.center.y + translation.y);
    self.floatingButton.center = [self clampedCenter:nextCenter inWindow:window];
    [pan setTranslation:CGPointZero inView:window];

    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setDouble:self.floatingButton.center.x forKey:kNFBFullscreenBtnXKey];
        [defaults setDouble:self.floatingButton.center.y forKey:kNFBFullscreenBtnYKey];
    }
}

- (AVPlayerLayer *)resolveBestVisibleFullscreenLayer {
    UIWindow *window = [[NFBQuickDownloadManager sharedManager] activeKeyWindow];
    if (!window) return nil;

    AVPlayerLayer *bestPlaying = nil;
    CGFloat bestPlayingArea = -1.0;
    AVPlayerLayer *bestVisiblePaused = nil;
    CGFloat bestPausedArea = -1.0;
    CGRect screenBounds = window.bounds;

    for (AVPlayerLayer *layer in [self.fullscreenLayers allObjects]) {
        if (!NFBIsFullscreenPlayerLayer(layer)) continue;
        AVPlayer *player = layer.player;
        if (!player || ![player.currentItem.asset isKindOfClass:[AVURLAsset class]]) continue;

        UIView *hostView = NFBFindHostViewForLayer(layer);
        CGRect rect = [hostView convertRect:hostView.bounds toView:window];
        CGRect visible = CGRectIntersection(rect, screenBounds);
        if (CGRectIsNull(visible) || visible.size.width < 120.0 || visible.size.height < 120.0) {
            continue;
        }

        CGFloat area = visible.size.width * visible.size.height;
        if (player.rate > 0.01f) {
            if (area > bestPlayingArea) {
                bestPlayingArea = area;
                bestPlaying = layer;
            }
        } else {
            if (area > bestPausedArea) {
                bestPausedArea = area;
                bestVisiblePaused = layer;
            }
        }
    }
    return bestPlaying ?: bestVisiblePaused;
}

- (void)refreshNow {
    UIWindow *window = [[NFBQuickDownloadManager sharedManager] activeKeyWindow];
    if (!window) {
        self.floatingButton.hidden = YES;
        return;
    }

    AVPlayerLayer *activeLayer = [self resolveBestVisibleFullscreenLayer];
    NSString *mediaKey = activeLayer ? NFBMediaKeyForPlayer(activeLayer.player) : nil;

    if (!activeLayer || mediaKey.length == 0) {
        self.floatingButton.hidden = YES;
        self.floatingButton.nfb_playerLayer = nil;
        self.floatingButton.nfb_mediaKey = nil;
        if (!activeLayer) {
            [self stopPolling];
        }
        return;
    }

    [self ensureFloatingButtonInWindow:window];
    self.floatingButton.nfb_playerLayer = activeLayer;
    self.floatingButton.nfb_mediaKey = mediaKey;
    BOOL alreadySaved = [[NFBQuickDownloadManager sharedManager] isAlreadyDownloadedKey:mediaKey];
    [self.floatingButton nfb_setDownloadedStyle:alreadySaved];
    self.floatingButton.hidden = NO;
    [window bringSubviewToFront:self.floatingButton];
}

@end

// MARK: - Bouton 1-clic sur l'accueil (verrouillé au premier plan sur chaque vidéo)

static const void *kNFBQuickBtnOnViewKey = &kNFBQuickBtnOnViewKey;
static const void *kNFBQuickBtnOnLayerKey = &kNFBQuickBtnOnLayerKey;

static void NFBResetQuickButtonsInViewHierarchy(UIView *rootView) {
    if (!rootView) return;
    NFBQuickDownloadButton *directBtn = objc_getAssociatedObject(rootView, kNFBQuickBtnOnViewKey);
    if (directBtn) {
        [directBtn nfb_resetForReuse];
    }
    for (UIView *sub in rootView.subviews) {
        if ([sub isKindOfClass:[NFBQuickDownloadButton class]]) {
            [(NFBQuickDownloadButton *)sub nfb_resetForReuse];
        } else {
            NFBResetQuickButtonsInViewHierarchy(sub);
        }
    }
}

static UIView *NFBFindFeedCardTargetView(UIView *hostView) {
    if (!hostView || !hostView.window) return nil;
    CGSize screenSize = hostView.window.bounds.size;
    UIView *bestCard = nil;
    UIView *cur = hostView;
    while (cur &&
           ![cur isKindOfClass:[UITableViewCell class]] &&
           ![cur isKindOfClass:[UICollectionViewCell class]]) {
        CGSize sz = cur.bounds.size;
        BOOL isClippedCard = (cur.clipsToBounds || cur.layer.masksToBounds || cur.layer.cornerRadius >= 6.0);
        if (isClippedCard &&
            sz.width >= 80.0 && sz.height >= 80.0 &&
            sz.width <= screenSize.width &&
            sz.height < screenSize.height * 0.85) {
            bestCard = cur;
        }
        cur = cur.superview;
    }
    return bestCard ?: hostView;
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
        if (oldBtn && (oldBtn.nfb_playerLayer == nil || oldBtn.nfb_playerLayer == playerLayer)) {
            [oldBtn nfb_resetForReuse];
        }
        [[NFBFullscreenDownloadOverlay sharedOverlay] refreshNow];
        return;
    }

    if (player.currentItem) {
        [[NFBQuickDownloadManager sharedManager] registerPlayerItem:player.currentItem];
    }

    if (NFBIsFullscreenPlayerLayer(playerLayer)) {
        [[NFBFullscreenDownloadOverlay sharedOverlay] registerFullscreenLayer:playerLayer];
        return;
    }

    UIView *hostView = NFBFindHostViewForLayer(playerLayer);
    if (!hostView || !hostView.window ||
        hostView.bounds.size.width < 80.0 || hostView.bounds.size.height < 80.0) {
        return;
    }

    UIView *targetView = NFBFindFeedCardTargetView(hostView);
    if (!targetView || !targetView.window) return;

    NFBQuickDownloadButton *btn = objc_getAssociatedObject(targetView, kNFBQuickBtnOnViewKey);
    if (!btn) {
        btn = [NFBQuickDownloadButton buttonWithType:UIButtonTypeSystem];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        btn.layer.cornerRadius = 18.0;
        btn.clipsToBounds = YES;
        btn.layer.zPosition = 99999;

        [btn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            NFBHandleQuickDownloadTap((NFBQuickDownloadButton *)action.sender, NO);
        }] forControlEvents:UIControlEventTouchUpInside];

        [targetView addSubview:btn];

        [NSLayoutConstraint activateConstraints:@[
            [btn.widthAnchor constraintEqualToConstant:36.0],
            [btn.heightAnchor constraintEqualToConstant:36.0],
            [btn.topAnchor constraintEqualToAnchor:targetView.topAnchor constant:10.0],
            [btn.trailingAnchor constraintEqualToAnchor:targetView.trailingAnchor constant:-10.0]
        ]];

        objc_setAssociatedObject(targetView, kNFBQuickBtnOnViewKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [[NFBQuickDownloadManager sharedManager] registerButton:btn];
    }

    btn.nfb_playerLayer = playerLayer;
    NSString *mediaKey = NFBMediaKeyForPlayer(player);
    btn.nfb_mediaKey = mediaKey;
    BOOL alreadySaved = (mediaKey.length > 0) &&
                        [[NFBQuickDownloadManager sharedManager] isAlreadyDownloadedKey:mediaKey];
    [btn nfb_setDownloadedStyle:alreadySaved];

    btn.hidden = NO;
    btn.alpha = 1.0;
    btn.layer.zPosition = 99999;
    if (btn.superview == targetView) {
        [targetView bringSubviewToFront:btn];
    }
    objc_setAssociatedObject(playerLayer, kNFBQuickBtnOnLayerKey,
                             [NFBWeakBox boxWithValue:btn],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook UITableViewCell
- (void)prepareForReuse {
    %orig;
    NFBResetQuickButtonsInViewHierarchy(self.contentView);
}
%end

%hook UICollectionViewCell
- (void)prepareForReuse {
    %orig;
    NFBResetQuickButtonsInViewHierarchy(self.contentView);
}
%end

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

    if (NFBIsFullscreenPlayerLayer(self)) {
        __weak AVPlayerLayer *weakLayer = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            AVPlayerLayer *strongLayer = weakLayer;
            if (strongLayer && strongLayer.player) {
                [[NFBFullscreenDownloadOverlay sharedOverlay] registerFullscreenLayer:strongLayer];
            }
        });
        return;
    }

    NFBQuickDownloadButton *existing = NFBGetButtonForLayer(self);
    NSString *currentKey = NFBMediaKeyForPlayer(player);
    BOOL keyChanged = (currentKey.length > 0 && ![existing.nfb_mediaKey isEqualToString:currentKey]);

    if (!existing || existing.hidden || existing.nfb_playerLayer != self || keyChanged) {
        __weak AVPlayerLayer *weakLayer = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            AVPlayerLayer *strongLayer = weakLayer;
            if (strongLayer && strongLayer.player) {
                NFBAttachOrUpdateButtonForPlayerLayer(strongLayer, strongLayer.player);
            }
        });
    } else if (existing.superview) {
        // Maintient toujours le bouton au-dessus des contrôles de lecture sur l'accueil
        existing.hidden = NO;
        existing.layer.zPosition = 99999;
        [existing.superview bringSubviewToFront:existing];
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
