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

// MARK: - Gestionnaire de téléchargements simultanés + Dynamic Island agrandie (INCHANGÉ)

static NSString *const kNFBDownloadedHistoryDefaultsKey = @"NFBDownloadedVideoHistory_v1";
static const long long kNFBLargeFileWarningBytes = 500LL * 1024LL * 1024LL; // 500 Mo

@interface NFBQuickDownloadManager : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskProgress;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskWrittenBytes;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskExpectedBytes;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *taskMediaKeys;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskIndexNumbers;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSURLSessionDownloadTask *> *activeTasks;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *taskOrder;
@property (nonatomic, strong) NSMutableSet<NSString *> *activeKeys;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *largeFileWarnedTaskIDs;
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *downloadedHistory;
@property (nonatomic, strong) NSHashTable<NFBQuickDownloadButton *> *trackedButtons;

@property (nonatomic, assign) NSInteger batchTotalCount;
@property (nonatomic, assign) NSInteger batchCompletedCount;
@property (nonatomic, assign) long long batchCompletedBytes;
@property (nonatomic, assign) NSUInteger pillGeneration;

@property (nonatomic, assign) CFAbsoluteTime lastSpeedSampleTime;
@property (nonatomic, assign) long long lastSpeedSampleBytes;
@property (nonatomic, assign) double smoothedBytesPerSecond;
@property (nonatomic, assign) CFAbsoluteTime lastUIUpdateTime;

@property (nonatomic, assign) BOOL isExpanded;
@property (nonatomic, assign) UIBackgroundTaskIdentifier bgTaskID;

@property (nonatomic, strong) UIView *pillView;
@property (nonatomic, strong) UIView *pillHeaderView;
@property (nonatomic, strong) UIImageView *pillIconView;
@property (nonatomic, strong) UILabel *pillLabel;
@property (nonatomic, strong) UILabel *pillSubLabel;
@property (nonatomic, strong) UIImageView *pillChevronView;
@property (nonatomic, strong) UIView *pillBarTrack;
@property (nonatomic, strong) UIView *pillBarFill;
@property (nonatomic, strong) UIScrollView *pillListScrollView;

+ (instancetype)sharedManager;
- (UIWindow *)activeKeyWindow;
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
        _taskWrittenBytes = [NSMutableDictionary dictionary];
        _taskExpectedBytes = [NSMutableDictionary dictionary];
        _taskMediaKeys = [NSMutableDictionary dictionary];
        _taskIndexNumbers = [NSMutableDictionary dictionary];
        _activeTasks = [NSMutableDictionary dictionary];
        _taskOrder = [NSMutableArray array];
        _activeKeys = [NSMutableSet set];
        _largeFileWarnedTaskIDs = [NSMutableSet set];
        _trackedButtons = [NSHashTable weakObjectsHashTable];
        _bgTaskID = UIBackgroundTaskInvalid;

        NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kNFBDownloadedHistoryDefaultsKey];
        _downloadedHistory = saved ? [NSMutableOrderedSet orderedSetWithArray:saved] : [NSMutableOrderedSet orderedSet];
    }
    return self;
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
    if (self.activeTasks.count == 0) {
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        if (self.bgTaskID != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:self.bgTaskID];
            self.bgTaskID = UIBackgroundTaskInvalid;
        }
    }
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

- (CGRect)pillFrameForWindow:(UIWindow *)window expanded:(BOOL)expanded itemCount:(NSUInteger)itemCount {
    CGFloat topInset = window.safeAreaInsets.top;
    CGFloat pillY = (topInset >= 48.0) ? (topInset - 2.0) : (MAX(topInset, 20.0) + 4.0);
    CGFloat maxW = window.bounds.size.width - 22.0;
    CGFloat pillWidth = expanded ? MIN(356.0, maxW) : MIN(318.0, maxW);
    CGFloat headerH = 50.0;
    CGFloat listH = 0.0;
    if (expanded && itemCount > 0) {
        listH = MIN((CGFloat)itemCount * 40.0 + 10.0, 220.0);
    }
    CGFloat totalH = headerH + listH;
    CGFloat pillX = (window.bounds.size.width - pillWidth) * 0.5;
    return CGRectMake(pillX, pillY, pillWidth, totalH);
}

- (void)ensurePillOnMainThread {
    UIWindow *window = [self activeKeyWindow];
    if (!window) return;

    CGRect targetFrame = [self pillFrameForWindow:window
                                         expanded:(self.isExpanded && self.taskOrder.count > 0)
                                        itemCount:self.taskOrder.count];
    CGFloat pillWidth = targetFrame.size.width;
    CGFloat headerH = 50.0;

    if (!self.pillView || self.pillView.superview != window) {
        [self.pillView removeFromSuperview];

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

        UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(14, 15, 20, 20)];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.tintColor = [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0];
        [header addSubview:icon];

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(40, 6, pillWidth - 68, 18)];
        label.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
        label.textColor = UIColor.whiteColor;
        label.textAlignment = NSTextAlignmentLeft;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.78;
        [header addSubview:label];

        UILabel *subLabel = [[UILabel alloc] initWithFrame:CGRectMake(40, 25, pillWidth - 68, 15)];
        subLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
        subLabel.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
        subLabel.textAlignment = NSTextAlignmentLeft;
        subLabel.adjustsFontSizeToFitWidth = YES;
        subLabel.minimumScaleFactor = 0.78;
        [header addSubview:subLabel];

        UIImageView *chevron = [[UIImageView alloc] initWithFrame:CGRectMake(pillWidth - 28, 17, 15, 15)];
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

        [window addSubview:pill];
        self.pillView = pill;
        self.pillHeaderView = header;
        self.pillIconView = icon;
        self.pillLabel = label;
        self.pillSubLabel = subLabel;
        self.pillChevronView = chevron;
        self.pillBarTrack = track;
        self.pillBarFill = fill;
        self.pillListScrollView = scroll;
    } else {
        [window bringSubviewToFront:self.pillView];
    }
}

- (void)layoutPillSubviewsAnimated:(BOOL)animated {
    UIWindow *window = [self activeKeyWindow];
    if (!window || !self.pillView) return;

    BOOL showList = (self.isExpanded && self.taskOrder.count > 0);
    CGRect targetFrame = [self pillFrameForWindow:window expanded:showList itemCount:self.taskOrder.count];
    CGFloat w = targetFrame.size.width;
    CGFloat headerH = 50.0;
    CGFloat listH = MAX(0.0, targetFrame.size.height - headerH);

    void (^applyLayout)(void) = ^{
        self.pillView.frame = targetFrame;
        self.pillHeaderView.frame = CGRectMake(0, 0, w, headerH);
        self.pillLabel.frame = CGRectMake(40, 6, w - 68, 18);
        self.pillSubLabel.frame = CGRectMake(40, 25, w - 68, 15);
        self.pillChevronView.frame = CGRectMake(w - 28, 17, 15, 15);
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
    if (w < 100.0) {
        UIWindow *window = [self activeKeyWindow];
        w = window ? MIN(356.0, window.bounds.size.width - 22.0) : 320.0;
    }

    CGFloat y = 4.0;
    CGFloat rowH = 40.0;

    for (NSNumber *taskID in self.taskOrder) {
        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(10, y, w - 20, rowH - 4)];
        row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        row.layer.cornerRadius = 11.0;

        long long written = [self.taskWrittenBytes[taskID] longLongValue];
        long long expected = [self.taskExpectedBytes[taskID] longLongValue];
        double prog = [self.taskProgress[taskID] doubleValue];
        NSInteger pct = (NSInteger)llround(prog * 100.0);
        NSInteger idx = [self.taskIndexNumbers[taskID] integerValue];
        BOOL isLarge = (expected >= kNFBLargeFileWarningBytes);

        NSString *sizeText = @"Calcul...";
        if (expected > 0) {
            double wMB = (double)written / (1024.0 * 1024.0);
            double eMB = (double)expected / (1024.0 * 1024.0);
            sizeText = [NSString stringWithFormat:@"%.0f/%.0f Mo", wMB, eMB];
        }

        UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectMake(10, 4, w - 76, 16)];
        titleLbl.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
        titleLbl.textColor = isLarge ? [UIColor systemOrangeColor] : UIColor.whiteColor;
        titleLbl.text = isLarge
                            ? [NSString stringWithFormat:@"⚠️ Vidéo #%ld (>500 Mo)", (long)idx]
                            : [NSString stringWithFormat:@"Vidéo #%ld", (long)idx];
        [row addSubview:titleLbl];

        UILabel *detailLbl = [[UILabel alloc] initWithFrame:CGRectMake(10, 20, w - 76, 14)];
        detailLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular];
        detailLbl.textColor = isLarge ? [UIColor colorWithRed:1.0 green:0.7 blue:0.3 alpha:1.0]
                                      : [UIColor colorWithWhite:0.72 alpha:1.0];
        detailLbl.text = [NSString stringWithFormat:@"%@ • %ld%%", sizeText, (long)pct];
        [row addSubview:detailLbl];

        UIButton *cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        cancelBtn.frame = CGRectMake(row.bounds.size.width - 34, 4, 28, 28);
        cancelBtn.backgroundColor = [UIColor colorWithRed:0.9 green:0.25 blue:0.25 alpha:0.22];
        cancelBtn.tintColor = [UIColor systemRedColor];
        cancelBtn.layer.cornerRadius = 14.0;
        UIImageSymbolConfiguration *xCfg =
            [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightBold];
        [cancelBtn setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:xCfg]
                   forState:UIControlStateNormal];

        NSNumber *capturedTaskID = taskID;
        __weak typeof(self) weakSelf = self;
        [cancelBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            [weakSelf cancelSingleTaskID:capturedTaskID];
        }] forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:cancelBtn];

        [self.pillListScrollView addSubview:row];
        y += rowH;
    }

    self.pillListScrollView.contentSize = CGSizeMake(w, y + 4.0);
}

- (void)handlePillHeaderTapped {
    if (self.taskOrder.count == 0) return;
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

- (void)cancelSingleTaskID:(NSNumber *)taskID {
    if (!taskID) return;
    NSURLSessionDownloadTask *task = self.activeTasks[taskID];
    NSString *mediaKey = self.taskMediaKeys[taskID];

    if (mediaKey) {
        [self.activeKeys removeObject:mediaKey];
    }
    [self.activeTasks removeObjectForKey:taskID];
    [self.taskProgress removeObjectForKey:taskID];
    [self.taskWrittenBytes removeObjectForKey:taskID];
    [self.taskExpectedBytes removeObjectForKey:taskID];
    [self.taskMediaKeys removeObjectForKey:taskID];
    [self.taskIndexNumbers removeObjectForKey:taskID];
    [self.taskOrder removeObject:taskID];
    [self.largeFileWarnedTaskIDs removeObject:taskID];

    if (self.batchTotalCount > 0) {
        self.batchTotalCount -= 1;
    }

    [task cancel];

    UIImpactFeedbackGenerator *impact =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [impact impactOccurred];

    if (self.taskOrder.count == 0) {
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
        [self layoutPillSubviewsAnimated:YES];
        [self rebuildExpandedListOnMainThread];
        [self updatePillProgressOnMainThreadForce:YES];
    }
}

- (void)showTransientPillMessage:(NSString *)message icon:(NSString *)symbolName color:(UIColor *)color {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.taskProgress.count > 0) return;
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
        self.pillSubLabel.text = @"Appuyez sur ↓ pour télécharger";
        self.pillChevronView.hidden = YES;
        self.pillView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
        self.pillBarFill.backgroundColor = color;
        self.pillBarFill.frame = CGRectMake(0, 0, self.pillBarTrack.bounds.size.width, 3.0);

        [UIView animateWithDuration:0.2 animations:^{
            self.pillView.alpha = 1.0;
        }];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.pillGeneration == genID && self.taskProgress.count == 0) {
                [UIView animateWithDuration:0.25 animations:^{
                    self.pillView.alpha = 0.0;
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

    NSUInteger activeCount = self.taskProgress.count;
    if (activeCount == 0) return;

    self.pillGeneration += 1;

    long long activeWritten = 0;
    long long activeExpected = 0;
    double activeProgressSum = 0.0;
    BOOL hasLargeFile = NO;

    for (NSNumber *tid in self.taskOrder) {
        long long w = [self.taskWrittenBytes[tid] longLongValue];
        long long e = [self.taskExpectedBytes[tid] longLongValue];
        activeWritten += w;
        if (e > 0) {
            activeExpected += e;
            if (e >= kNFBLargeFileWarningBytes) {
                hasLargeFile = YES;
            }
        }
        activeProgressSum += [self.taskProgress[tid] doubleValue];
    }

    long long totalWrittenBatch = self.batchCompletedBytes + activeWritten;
    long long totalExpectedBatch = self.batchCompletedBytes + activeExpected;

    if (self.lastSpeedSampleTime > 0 && (now - self.lastSpeedSampleTime) >= 0.45) {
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
    if (self.smoothedBytesPerSecond > 1024.0 && totalExpectedBatch > totalWrittenBatch) {
        double remSec = (double)(totalExpectedBatch - totalWrittenBatch) / self.smoothedBytesPerSecond;
        etaStr = [self formattedETAForSeconds:remSec];
    }

    UIColor *accent = hasLargeFile
                          ? [UIColor systemOrangeColor]
                          : [UIColor colorWithRed:0.15 green:0.68 blue:1.0 alpha:1.0];

    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
    self.pillIconView.image = [UIImage systemImageNamed:(hasLargeFile ? @"exclamationmark.triangle.fill" : @"arrow.down.circle.fill")
                                      withConfiguration:cfg];
    self.pillIconView.tintColor = accent;
    self.pillView.layer.borderColor = hasLargeFile
                                          ? [UIColor systemOrangeColor].CGColor
                                          : [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;

    self.pillLabel.text = [NSString stringWithFormat:@"%@ • %ld%% • %@", countStr, (long)percent, sizeStr];
    self.pillSubLabel.text = [NSString stringWithFormat:@"%@ • ⏱ %@%@",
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

    CGFloat targetWidth = self.pillBarTrack.bounds.size.width * overallProgress;
    [UIView animateWithDuration:0.18 animations:^{
        self.pillView.alpha = 1.0;
        self.pillBarFill.frame = CGRectMake(0, 0, targetWidth, 3.0);
    }];
}

- (void)finishTaskID:(NSNumber *)taskID success:(BOOL)success {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.taskProgress[taskID]) {
            return;
        }

        long long expected = [self.taskExpectedBytes[taskID] longLongValue];
        long long written = [self.taskWrittenBytes[taskID] longLongValue];
        long long finalSize = MAX(expected, written);

        NSString *mediaKey = self.taskMediaKeys[taskID];
        if (mediaKey) {
            [self.activeKeys removeObject:mediaKey];
            [self.taskMediaKeys removeObjectForKey:taskID];
            if (success) {
                [self markMediaKeyDownloaded:mediaKey];
            }
        }
        [self.taskProgress removeObjectForKey:taskID];
        [self.taskWrittenBytes removeObjectForKey:taskID];
        [self.taskExpectedBytes removeObjectForKey:taskID];
        [self.taskIndexNumbers removeObjectForKey:taskID];
        [self.activeTasks removeObjectForKey:taskID];
        [self.taskOrder removeObject:taskID];
        [self.largeFileWarnedTaskIDs removeObject:taskID];

        if (success) {
            self.batchCompletedCount += 1;
            self.batchCompletedBytes += finalSize;
            UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
            [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
        }

        if (self.taskOrder.count > 0) {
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

        if (self.taskOrder.count == 0) {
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
        NSNumber *taskID = @(task.taskIdentifier);
        self.taskProgress[taskID] = @(0.03);
        self.taskWrittenBytes[taskID] = @(0);
        self.taskExpectedBytes[taskID] = @(0);
        self.taskMediaKeys[taskID] = key;
        self.taskIndexNumbers[taskID] = @(self.batchTotalCount);
        self.activeTasks[taskID] = task;
        [self.taskOrder addObject:taskID];

        if (self.isExpanded) {
            [self layoutPillSubviewsAnimated:YES];
            [self rebuildExpandedListOnMainThread];
        }
        [self updatePillProgressOnMainThreadForce:YES];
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
            self.taskWrittenBytes[taskID] = @(totalBytesWritten);
            if (totalBytesExpectedToWrite > 0) {
                self.taskExpectedBytes[taskID] = @(totalBytesExpectedToWrite);
                if (totalBytesExpectedToWrite >= kNFBLargeFileWarningBytes &&
                    ![self.largeFileWarnedTaskIDs containsObject:taskID]) {
                    [self.largeFileWarnedTaskIDs addObject:taskID];
                    UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
                    [gen notificationOccurred:UINotificationFeedbackTypeWarning];
                    [self updatePillProgressOnMainThreadForce:YES];
                    return;
                }
            }
            [self updatePillProgressOnMainThreadForce:NO];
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

// MARK: - Bouton unique déplaçable au doigt pour le mode Plein écran / Reels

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

    UIView *cur = hostView;
    while (cur) {
        if ([cur isKindOfClass:[UITableViewCell class]]) {
            return NO; // Vidéo sur l'accueil (Feed)
        }
        cur = cur.superview;
    }

    CGSize screenSize = hostView.window.bounds.size;
    CGRect frameInWindow = [hostView convertRect:hostView.bounds toView:hostView.window];
    return (frameInWindow.size.width >= screenSize.width - 8.0) &&
           (frameInWindow.size.height >= 120.0);
}

static void NFBHandleQuickDownloadTap(NFBQuickDownloadButton *sender) {
    AVPlayerLayer *layer = sender.nfb_playerLayer;
    AVPlayer *livePlayer = (layer && layer.superlayer) ? layer.player : nil;

    if (!livePlayer || ![livePlayer.currentItem.asset isKindOfClass:[AVURLAsset class]]) {
        UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
        [gen notificationOccurred:UINotificationFeedbackTypeError];
        return;
    }

    NSURL *rawURL = ((AVURLAsset *)livePlayer.currentItem.asset).URL;
    NSURL *targetURL = NFBResolveBestMP4URL(rawURL);
    NSString *mediaKey = NFBMediaKeyForURL(rawURL);

    if (targetURL) {
        sender.nfb_mediaKey = mediaKey;
        [[NFBQuickDownloadManager sharedManager] enqueueDownloadWithURL:targetURL mediaKey:mediaKey];
    } else {
        UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
        [gen notificationOccurred:UINotificationFeedbackTypeError];
    }
}

@interface NFBFullscreenDownloadOverlay : NSObject
@property (nonatomic, strong) NSHashTable<AVPlayerLayer *> *fullscreenLayers;
@property (nonatomic, strong) NFBQuickDownloadButton *floatingButton;
@property (nonatomic, strong) NSTimer *pollTimer;
+ (instancetype)sharedOverlay;
- (void)registerFullscreenLayer:(AVPlayerLayer *)layer;
- (void)refreshNow;
@end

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
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.35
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
            NFBHandleQuickDownloadTap((NFBQuickDownloadButton *)action.sender);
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

- (void)refreshNow {
    UIWindow *window = [[NFBQuickDownloadManager sharedManager] activeKeyWindow];
    if (!window) {
        self.floatingButton.hidden = YES;
        return;
    }

    AVPlayerLayer *activeLayer = nil;
    CGFloat bestScore = -1.0;
    BOOL hasAnyValidFullscreenLayer = NO;
    CGRect screenBounds = window.bounds;

    for (AVPlayerLayer *layer in [self.fullscreenLayers allObjects]) {
        if (!NFBIsFullscreenPlayerLayer(layer)) continue;
        hasAnyValidFullscreenLayer = YES;

        AVPlayer *player = layer.player;
        if (!player || player.rate <= 0.01f) continue;

        UIView *hostView = NFBFindHostViewForLayer(layer);
        CGRect rect = [hostView convertRect:hostView.bounds toView:window];
        CGRect visible = CGRectIntersection(rect, screenBounds);
        if (CGRectIsNull(visible) || visible.size.width < 100.0 || visible.size.height < 100.0) {
            continue;
        }

        CGFloat area = visible.size.width * visible.size.height;
        if (area > bestScore) {
            bestScore = area;
            activeLayer = layer;
        }
    }

    if (!hasAnyValidFullscreenLayer) {
        self.floatingButton.hidden = YES;
        self.floatingButton.nfb_playerLayer = nil;
        self.floatingButton.nfb_mediaKey = nil;
        [self stopPolling];
        return;
    }

    if (!activeLayer) {
        self.floatingButton.hidden = YES;
        return;
    }

    [self ensureFloatingButtonInWindow:window];
    self.floatingButton.nfb_playerLayer = activeLayer;
    NSString *mediaKey = NFBMediaKeyForPlayer(activeLayer.player);
    self.floatingButton.nfb_mediaKey = mediaKey;
    BOOL alreadySaved = (mediaKey.length > 0) &&
                        [[NFBQuickDownloadManager sharedManager] isAlreadyDownloadedKey:mediaKey];
    [self.floatingButton nfb_setDownloadedStyle:alreadySaved];
    self.floatingButton.hidden = NO;
    [window bringSubviewToFront:self.floatingButton];
}

@end

// MARK: - Bouton 1-clic sur l'accueil (Feed uniquement, inchangé)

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

    // Mode Plein écran / Reels -> délégué au bouton unique déplaçable au doigt
    if (NFBIsFullscreenPlayerLayer(playerLayer)) {
        [[NFBFullscreenDownloadOverlay sharedOverlay] registerFullscreenLayer:playerLayer];
        return;
    }

    // Mode Accueil (Feed) -> bouton dans le cadre de la vidéo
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
            NFBHandleQuickDownloadTap((NFBQuickDownloadButton *)action.sender);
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
