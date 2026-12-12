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

// MARK: - Cache des variantes MP4 haute qualité + Gestionnaire de téléchargements simultanés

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

@interface NFBQuickDownloadManager : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskProgress;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *taskURLs;
@property (nonatomic, strong) NSMutableSet<NSString *> *activeURLs;
@property (nonatomic, strong) UIView *progressTrack;
@property (nonatomic, strong) UIView *progressFill;
+ (instancetype)sharedManager;
- (void)enqueueDownloadWithURL:(NSURL *)url;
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
        _taskURLs = [NSMutableDictionary dictionary];
        _activeURLs = [NSMutableSet set];
    }
    return self;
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

- (void)ensureProgressBarOnMainThread {
    UIWindow *window = [self activeKeyWindow];
    if (!window) return;

    CGFloat topInset = window.safeAreaInsets.top;
    CGFloat barY = (topInset > 20.0) ? topInset : 0.0;
    CGFloat width = window.bounds.size.width;

    if (!self.progressTrack || self.progressTrack.superview != window) {
        [self.progressTrack removeFromSuperview];
        UIView *track = [[UIView alloc] initWithFrame:CGRectMake(0, barY, width, 3.5)];
        track.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.25];
        track.userInteractionEnabled = NO;
        track.alpha = 0.0;
        track.layer.zPosition = 99999;

        UIView *fill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 3.5)];
        fill.backgroundColor = [UIColor colorWithRed:0.11 green:0.63 blue:0.95 alpha:1.0];
        [track addSubview:fill];

        [window addSubview:track];
        self.progressTrack = track;
        self.progressFill = fill;
    } else {
        self.progressTrack.frame = CGRectMake(0, barY, width, 3.5);
        [window bringSubviewToFront:self.progressTrack];
    }
}

- (void)updateProgressBarOnMainThread {
    [self ensureProgressBarOnMainThread];
    if (!self.progressTrack) return;

    NSUInteger count = self.taskProgress.count;
    if (count == 0) return;

    double sum = 0.0;
    for (NSNumber *val in self.taskProgress.allValues) {
        sum += val.doubleValue;
    }
    double avg = MAX(0.05, MIN(1.0, sum / (double)count));
    CGFloat targetWidth = self.progressTrack.bounds.size.width * avg;

    self.progressFill.backgroundColor = [UIColor colorWithRed:0.11 green:0.63 blue:0.95 alpha:1.0];
    [UIView animateWithDuration:0.18 animations:^{
        self.progressTrack.alpha = 1.0;
        self.progressFill.frame = CGRectMake(0, 0, targetWidth, 3.5);
    }];
}

- (void)finishTaskID:(NSNumber *)taskID success:(BOOL)success {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *urlKey = self.taskURLs[taskID];
        if (urlKey) {
            [self.activeURLs removeObject:urlKey];
            [self.taskURLs removeObjectForKey:taskID];
        }
        [self.taskProgress removeObjectForKey:taskID];

        if (success) {
            UINotificationFeedbackGenerator *gen = [[UINotificationFeedbackGenerator alloc] init];
            [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
        }

        if (self.taskProgress.count > 0) {
            [self updateProgressBarOnMainThread];
        } else if (self.progressTrack) {
            UIColor *endColor = success ? [UIColor systemGreenColor] : [UIColor systemRedColor];
            [UIView animateWithDuration:0.2 animations:^{
                self.progressFill.backgroundColor = endColor;
                self.progressFill.frame = CGRectMake(0, 0, self.progressTrack.bounds.size.width, 3.5);
            } completion:^(BOOL finished) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (self.taskProgress.count == 0) {
                        [UIView animateWithDuration:0.25 animations:^{
                            self.progressTrack.alpha = 0.0;
                        } completion:^(BOOL done) {
                            if (self.taskProgress.count == 0) {
                                self.progressFill.frame = CGRectMake(0, 0, 0, 3.5);
                            }
                        }];
                    }
                });
            }];
        }
    });
}

- (void)enqueueDownloadWithURL:(NSURL *)url {
    if (!url) return;
    NSString *urlKey = url.absoluteString;

    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.activeURLs containsObject:urlKey]) {
            return;
        }
        [self.activeURLs addObject:urlKey];

        UIImpactFeedbackGenerator *impact =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [impact impactOccurred];

        NSURLSessionDownloadTask *task = [self.session downloadTaskWithURL:url];
        NSNumber *taskID = @(task.taskIdentifier);
        self.taskProgress[taskID] = @(0.05);
        self.taskURLs[taskID] = urlKey;
        [self updateProgressBarOnMainThread];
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
            self.taskProgress[taskID] = @(MAX(0.05, MIN(0.98, progress)));
            [self updateProgressBarOnMainThread];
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
        [self finishTaskID:@(task.taskIdentifier) success:NO];
    }
}

@end

// MARK: - Bouton flottant 1-clic (Feed + Reels)

@interface NFBQuickDownloadButton : UIButton
@property (nonatomic, weak) AVPlayer *nfb_player;
@end

@implementation NFBQuickDownloadButton
@end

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

static UIView *NFBFindInteractiveTargetView(UIView *hostView, BOOL *isFullscreenOut) {
    if (!hostView) return nil;
    CGFloat screenHeight = UIScreen.mainScreen.bounds.size.height;
    BOOL isFullscreen = (hostView.bounds.size.height >= screenHeight * 0.70);
    if (isFullscreenOut) *isFullscreenOut = isFullscreen;

    if (isFullscreen) {
        UIView *cur = hostView;
        while (cur) {
            if ([cur isKindOfClass:[UICollectionViewCell class]]) {
                return ((UICollectionViewCell *)cur).contentView;
            }
            if ([cur isKindOfClass:[UITableViewCell class]]) {
                return ((UITableViewCell *)cur).contentView;
            }
            cur = cur.superview;
        }
        return hostView.superview ?: hostView;
    } else {
        UIView *target = hostView;
        UIView *cur = hostView.superview;
        while (cur &&
               ![cur isKindOfClass:[UITableViewCell class]] &&
               ![cur isKindOfClass:[UICollectionViewCell class]]) {
            if (fabs(cur.bounds.size.height - hostView.bounds.size.height) <= 24.0 &&
                fabs(cur.bounds.size.width - hostView.bounds.size.width) <= 24.0) {
                target = cur;
            } else if (target.userInteractionEnabled) {
                break;
            }
            cur = cur.superview;
        }
        return target;
    }
}

static void NFBHandleQuickDownloadTap(NFBQuickDownloadButton *sender) {
    AVPlayer *player = sender.nfb_player;
    NSURL *targetURL = nil;

    if (player && [player.currentItem.asset isKindOfClass:[AVURLAsset class]]) {
        NSURL *rawURL = ((AVURLAsset *)player.currentItem.asset).URL;
        targetURL = NFBResolveBestMP4URL(rawURL);
    }

    if (targetURL) {
        [[NFBQuickDownloadManager sharedManager] enqueueDownloadWithURL:targetURL];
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
        if (oldBtn) oldBtn.hidden = YES;
        return;
    }

    UIView *hostView = NFBFindHostViewForLayer(playerLayer);
    if (!hostView || !hostView.window ||
        hostView.bounds.size.width < 80.0 || hostView.bounds.size.height < 80.0) {
        return;
    }

    BOOL isFullscreen = NO;
    UIView *targetView = NFBFindInteractiveTargetView(hostView, &isFullscreen);
    if (!targetView || !targetView.window) return;

    NFBQuickDownloadButton *btn = objc_getAssociatedObject(targetView, kNFBQuickBtnOnViewKey);
    if (!btn) {
        btn = [NFBQuickDownloadButton buttonWithType:UIButtonTypeSystem];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
        btn.tintColor = UIColor.whiteColor;
        btn.layer.cornerRadius = 18.0;
        btn.clipsToBounds = YES;
        btn.layer.zPosition = 9999;

        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:15.0
                                                            weight:UIImageSymbolWeightBold];
        [btn setImage:[UIImage systemImageNamed:@"arrow.down.to.line" withConfiguration:cfg]
             forState:UIControlStateNormal];

        [btn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            NFBHandleQuickDownloadTap((NFBQuickDownloadButton *)action.sender);
        }] forControlEvents:UIControlEventTouchUpInside];

        [targetView addSubview:btn];

        NSLayoutYAxisAnchor *topAnchor = isFullscreen
                                             ? targetView.safeAreaLayoutGuide.topAnchor
                                             : targetView.topAnchor;
        CGFloat topConstant = isFullscreen ? 58.0 : 10.0;
        CGFloat trailingConstant = isFullscreen ? -14.0 : -10.0;

        [NSLayoutConstraint activateConstraints:@[
            [btn.widthAnchor constraintEqualToConstant:36.0],
            [btn.heightAnchor constraintEqualToConstant:36.0],
            [btn.topAnchor constraintEqualToAnchor:topAnchor constant:topConstant],
            [btn.trailingAnchor constraintEqualToAnchor:targetView.trailingAnchor constant:trailingConstant]
        ]];

        objc_setAssociatedObject(targetView, kNFBQuickBtnOnViewKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    btn.nfb_player = player;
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
