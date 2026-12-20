#import "../HookHelpers.h"
#import "NFBQuickDownloadManager.h"

static const NSInteger kNFBFeedDownloadButtonTag = 904201;
static const NSInteger kNFBImmersiveDownloadButtonTag = 904202;

#pragma mark - Best MP4 & Thumbnail Extraction (Zero Global State)

static NSURL* NFBBestMP4URLFromEntity(TFSTwitterEntityMedia* media) {
    if (!media || !media.videoInfo || media.videoInfo.variants.count == 0) {
        return nil;
    }
    NSURL* bestURL = nil;
    NSInteger bestPixels = -1;
    for (TFSTwitterEntityMediaVideoVariant* variant in media.videoInfo.variants) {
        NSURL* url = variant.url.length ? [NSURL URLWithString:variant.url] : nil;
        if (!url || ![variant.contentType isEqualToString:@"video/mp4"]) {
            continue;
        }
        NSArray<NSString*>* dims =
            [[BHTManager getVideoQuality:url.absoluteString] componentsSeparatedByString:@"x"];
        NSInteger pixels = (dims.count == 2) ? (dims[0].integerValue * dims[1].integerValue) : 0;
        if (pixels > bestPixels) {
            bestPixels = pixels;
            bestURL = url;
        }
    }
    return bestURL;
}

static TFSTwitterEntityMedia* NFBFirstVideoEntityFromArray(NSArray* items) {
    if (![items isKindOfClass:[NSArray class]]) return nil;
    for (id obj in items) {
        TFSTwitterEntityMedia* media = nil;
        if ([obj isKindOfClass:objc_getClass("TFSTwitterEntityMedia")]) {
            media = (TFSTwitterEntityMedia*)obj;
        } else if ([obj respondsToSelector:@selector(mediaEntity)]) {
            id candidate = ObjectForSelector(obj, @selector(mediaEntity));
            if ([candidate isKindOfClass:objc_getClass("TFSTwitterEntityMedia")]) {
                media = (TFSTwitterEntityMedia*)candidate;
            }
        }
        if (media && (media.mediaType == 3 || media.mediaType == 2) &&
            NFBBestMP4URLFromEntity(media) != nil) {
            return media;
        }
    }
    return nil;
}

static TFSTwitterEntityMedia* NFBVideoEntityFromStatusLike(id obj) {
    if (!obj) return nil;

    if ([obj isKindOfClass:objc_getClass("TFSTwitterEntityMedia")]) {
        return NFBFirstVideoEntityFromArray(@[obj]);
    }

    id entities = ObjectForSelector(obj, @selector(entities));
    if (entities) {
        id mediaArr = ObjectForSelector(entities, @selector(media));
        TFSTwitterEntityMedia* found = NFBFirstVideoEntityFromArray(mediaArr);
        if (found) return found;
    }

    id mediaEntities = ObjectForSelector(obj, @selector(mediaEntities));
    TFSTwitterEntityMedia* found = NFBFirstVideoEntityFromArray(mediaEntities);
    if (found) return found;

    id primaryInfo = ObjectForSelector(obj, @selector(primaryMediaInfo));
    if (primaryInfo) {
        found = NFBFirstVideoEntityFromArray(@[primaryInfo]);
        if (found) return found;
    }

    id status = ObjectForSelector(obj, @selector(status));
    if (status && status != obj) {
        found = NFBVideoEntityFromStatusLike(status);
        if (found) return found;
    }

    id statusVM = ObjectForSelector(obj, @selector(statusViewModel));
    if (statusVM && statusVM != obj) {
        found = NFBVideoEntityFromStatusLike(statusVM);
        if (found) return found;
    }

    return nil;
}

static TFSTwitterEntityMedia* NFBResolveVideoEntityForView(UIView* targetView) {
    if (!targetView) return nil;

    if ([targetView respondsToSelector:@selector(inlineMediaInfos)]) {
        NSArray* infos = ObjectForSelector(targetView, @selector(inlineMediaInfos));
        TFSTwitterEntityMedia* found = NFBFirstVideoEntityFromArray(infos);
        if (found) return found;
    }

    UIView* cursor = targetView;
    for (int depth = 0; cursor && depth < 14; depth++) {
        id vm = ObjectForSelector(cursor, @selector(viewModel));
        if (vm) {
            TFSTwitterEntityMedia* found = NFBVideoEntityFromStatusLike(vm);
            if (found) return found;
        }
        id statusVM = ObjectForSelector(cursor, @selector(statusViewModel));
        if (statusVM) {
            TFSTwitterEntityMedia* found = NFBVideoEntityFromStatusLike(statusVM);
            if (found) return found;
        }
        id status = ObjectForSelector(cursor, @selector(status));
        if (status) {
            TFSTwitterEntityMedia* found = NFBVideoEntityFromStatusLike(status);
            if (found) return found;
        }
        if ([cursor respondsToSelector:@selector(visibleInlineActionsView)]) {
            UIView* actionsView = ObjectForSelector(cursor, @selector(visibleInlineActionsView));
            id avm = ObjectForSelector(actionsView, @selector(viewModel));
            if (avm) {
                TFSTwitterEntityMedia* found = NFBVideoEntityFromStatusLike(avm);
                if (found) return found;
            }
        }
        if ([cursor isKindOfClass:[UITableViewCell class]] ||
            [cursor isKindOfClass:[UICollectionViewCell class]]) {
            break;
        }
        cursor = cursor.superview;
    }

    UIResponder* responder = targetView.nextResponder;
    for (int depth = 0; responder && depth < 8; depth++) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            id vm = ObjectForSelector(responder, @selector(viewModel))
                ?: ObjectForSelector(responder, @selector(statusViewModel))
                ?: ObjectForSelector(responder, @selector(currentStatusViewModel));
            TFSTwitterEntityMedia* found = NFBVideoEntityFromStatusLike(vm);
            if (found) return found;
            break;
        }
        responder = responder.nextResponder;
    }

    return nil;
}

static UIButton* NFBMakeDownloadButton(NSInteger tag, CGFloat size) {
    UIButton* btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.tag = tag;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.65];
    btn.tintColor = [UIColor whiteColor];
    btn.layer.cornerRadius = size * 0.5;
    btn.layer.borderWidth = 0.5;
    btn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.25].CGColor;
    UIImageSymbolConfiguration* symCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:(size * 0.44)
                                                        weight:UIImageSymbolWeightSemibold];
    [btn setImage:[UIImage systemImageNamed:@"arrow.down.to.line" withConfiguration:symCfg]
         forState:UIControlStateNormal];
    return btn;
}

#pragma mark - 1. Home Feed / Tweet Details Video Button (Top-Right, Auto Layout, Zero Duplicates)

%hook _TtC21TweetMediaAttachments14MultiMediaView

- (void)layoutSubviews {
    %orig;

    UIView* parentCheck = self.superview;
    Class immersiveClass = %c(_TtC14T1TwitterSwift17ImmersiveCardView);
    while (parentCheck) {
        if (immersiveClass && [parentCheck isKindOfClass:immersiveClass]) {
            UIButton* existing = [self viewWithTag:kNFBFeedDownloadButtonTag];
            existing.hidden = YES;
            return;
        }
        parentCheck = parentCheck.superview;
    }

    TFSTwitterEntityMedia* videoEntity = NFBResolveVideoEntityForView(self);
    UIButton* btn = [self viewWithTag:kNFBFeedDownloadButtonTag];

    if (!videoEntity || self.bounds.size.width < 80.0 || self.bounds.size.height < 80.0) {
        btn.hidden = YES;
        return;
    }

    if (!btn) {
        btn = NFBMakeDownloadButton(kNFBFeedDownloadButtonTag, 36.0);
        [btn addTarget:self
                action:@selector(nfb_quickFeedDownloadTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:btn];
        [NSLayoutConstraint activateConstraints:@[
            [btn.topAnchor constraintEqualToAnchor:self.topAnchor constant:10.0],
            [btn.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10.0],
            [btn.widthAnchor constraintEqualToConstant:36.0],
            [btn.heightAnchor constraintEqualToConstant:36.0],
        ]];
    }

    btn.hidden = NO;
    [self bringSubviewToFront:btn];
}

%new
- (void)nfb_quickFeedDownloadTapped:(UIButton*)sender {
    [UIView animateWithDuration:0.12 animations:^{
        sender.transform = CGAffineTransformMakeScale(0.86, 0.86);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.16 animations:^{
            sender.transform = CGAffineTransformIdentity;
        }];
    }];

    TFSTwitterEntityMedia* media = NFBResolveVideoEntityForView(self);
    NSURL* mp4URL = NFBBestMP4URLFromEntity(media);
    if (!mp4URL) return;

    NSURL* thumbURL = media.mediaURL.length ? [NSURL URLWithString:media.mediaURL] : nil;
    [[NFBQuickDownloadManager sharedManager] enqueueDownloadWithVideoURL:mp4URL
                                                            thumbnailURL:thumbURL];
}

%end

#pragma mark - 2. TikTok-style Fullscreen Immersive Player Button (Middle-Right, Right-Handed)

%hook _TtC14T1TwitterSwift17ImmersiveCardView

- (void)layoutSubviews {
    %orig;

    UIButton* btn = [self viewWithTag:kNFBImmersiveDownloadButtonTag];
    if (!btn) {
        btn = NFBMakeDownloadButton(kNFBImmersiveDownloadButtonTag, 44.0);
        [btn addTarget:self
                action:@selector(nfb_quickImmersiveDownloadTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:btn];
        [NSLayoutConstraint activateConstraints:@[
            [btn.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [btn.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12.0],
            [btn.widthAnchor constraintEqualToConstant:44.0],
            [btn.heightAnchor constraintEqualToConstant:44.0],
        ]];
    }

    [self bringSubviewToFront:btn];
}

%new
- (void)nfb_quickImmersiveDownloadTapped:(UIButton*)sender {
    [UIView animateWithDuration:0.12 animations:^{
        sender.transform = CGAffineTransformMakeScale(0.86, 0.86);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.16 animations:^{
            sender.transform = CGAffineTransformIdentity;
        }];
    }];

    TFSTwitterEntityMedia* media = NFBResolveVideoEntityForView(self);
    NSURL* mp4URL = NFBBestMP4URLFromEntity(media);
    NSURL* thumbURL = media.mediaURL.length ? [NSURL URLWithString:media.mediaURL] : nil;

    if (!mp4URL) {
        __block TFSTwitterEntityMedia* childMedia = nil;
        EnumerateSubviewsRecursively(self, ^(UIView* sub) {
            if (!childMedia && [sub respondsToSelector:@selector(inlineMediaInfos)]) {
                childMedia = NFBFirstVideoEntityFromArray(ObjectForSelector(sub, @selector(inlineMediaInfos)));
            }
        });
        if (childMedia) {
            mp4URL = NFBBestMP4URLFromEntity(childMedia);
            thumbURL = childMedia.mediaURL.length ? [NSURL URLWithString:childMedia.mediaURL] : nil;
        }
    }

    if (!mp4URL) return;

    [[NFBQuickDownloadManager sharedManager] enqueueDownloadWithVideoURL:mp4URL
                                                            thumbnailURL:thumbURL];
}

%end
