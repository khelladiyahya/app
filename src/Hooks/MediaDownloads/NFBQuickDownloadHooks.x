#import "../HookHelpers.h"
#import "NFBQuickDownloadManager.h"

static const NSInteger kNFBFeedDownloadButtonTag = 904201;
static const NSInteger kNFBImmersiveDownloadButtonTag = 904202;

#pragma mark - Safe Selector & Ivar Helpers (Zero Unrecognized Selector Crash)

static id NFBSafeObject(id obj, SEL sel) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) {
        return nil;
    }
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (NSException* e) {
        return nil;
    }
}

static NSURL* NFBBestMP4URLFromEntity(TFSTwitterEntityMedia* media) {
    if (!media) return nil;
    @try {
        TFSTwitterEntityMediaVideoInfo* videoInfo = NFBSafeObject(media, @selector(videoInfo));
        NSArray* variants = NFBSafeObject(videoInfo, @selector(variants));
        if (![variants isKindOfClass:[NSArray class]] || variants.count == 0) {
            return nil;
        }
        NSURL* bestURL = nil;
        NSInteger bestPixels = -1;
        for (TFSTwitterEntityMediaVideoVariant* variant in variants) {
            NSString* urlStr = NFBSafeObject(variant, @selector(url));
            NSString* contentType = NFBSafeObject(variant, @selector(contentType));
            NSURL* url = urlStr.length ? [NSURL URLWithString:urlStr] : nil;
            if (!url || ![contentType isEqualToString:@"video/mp4"]) {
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
    } @catch (NSException* e) {
        return nil;
    }
}

static TFSTwitterEntityMedia* NFBFirstVideoEntityFromArray(NSArray* items) {
    if (![items isKindOfClass:[NSArray class]]) return nil;
    Class mediaClass = objc_getClass("TFSTwitterEntityMedia");
    for (id obj in items) {
        TFSTwitterEntityMedia* media = nil;
        if (mediaClass && [obj isKindOfClass:mediaClass]) {
            media = (TFSTwitterEntityMedia*)obj;
        } else {
            id candidate = NFBSafeObject(obj, @selector(mediaEntity));
            if (mediaClass && [candidate isKindOfClass:mediaClass]) {
                media = (TFSTwitterEntityMedia*)candidate;
            }
        }
        if (media && NFBBestMP4URLFromEntity(media) != nil) {
            return media;
        }
    }
    return nil;
}

static TFSTwitterEntityMedia* NFBVideoEntityFromStatusLike(id obj) {
    if (!obj) return nil;

    Class mediaClass = objc_getClass("TFSTwitterEntityMedia");
    if (mediaClass && [obj isKindOfClass:mediaClass]) {
        return NFBBestMP4URLFromEntity((TFSTwitterEntityMedia*)obj) ? (TFSTwitterEntityMedia*)obj : nil;
    }

    id entities = NFBSafeObject(obj, @selector(entities));
    if (entities) {
        id mediaArr = NFBSafeObject(entities, @selector(media));
        TFSTwitterEntityMedia* found = NFBFirstVideoEntityFromArray(mediaArr);
        if (found) return found;
    }

    id mediaEntities = NFBSafeObject(obj, @selector(mediaEntities));
    TFSTwitterEntityMedia* found = NFBFirstVideoEntityFromArray(mediaEntities);
    if (found) return found;

    id primaryInfo = NFBSafeObject(obj, @selector(primaryMediaInfo));
    if (primaryInfo) {
        found = NFBFirstVideoEntityFromArray(@[primaryInfo]);
        if (found) return found;
    }

    id status = NFBSafeObject(obj, @selector(status));
    if (status && status != obj) {
        found = NFBVideoEntityFromStatusLike(status);
        if (found) return found;
    }

    id statusVM = NFBSafeObject(obj, @selector(statusViewModel));
    if (statusVM && statusVM != obj) {
        found = NFBVideoEntityFromStatusLike(statusVM);
        if (found) return found;
    }

    return nil;
}

static TFSTwitterEntityMedia* NFBResolveVideoEntityForView(UIView* targetView) {
    if (!targetView) return nil;

    // 1. Direct inlineMediaInfos on MultiMediaView
    NSArray* infos = NFBSafeObject(targetView, @selector(inlineMediaInfos));
    TFSTwitterEntityMedia* found = NFBFirstVideoEntityFromArray(infos);
    if (found) return found;

    // 2. Walk up superview chain to the enclosing tweet view / cell ONLY
    UIView* cursor = targetView;
    for (int depth = 0; cursor && depth < 14; depth++) {
        id vm = NFBSafeObject(cursor, @selector(viewModel))
            ?: NFBSafeObject(cursor, @selector(statusViewModel))
            ?: NFBSafeObject(cursor, @selector(status))
            ?: objectIvar(cursor, "viewModel")
            ?: objectIvar(cursor, "statusViewModel");
        if (vm) {
            found = NFBVideoEntityFromStatusLike(vm);
            if (found) return found;
        }

        UIView* actionsView = NFBSafeObject(cursor, @selector(visibleInlineActionsView));
        if (actionsView) {
            id avm = NFBSafeObject(actionsView, @selector(viewModel));
            found = NFBVideoEntityFromStatusLike(avm);
            if (found) return found;
        }

        if ([cursor isKindOfClass:[UITableViewCell class]] ||
            [cursor isKindOfClass:[UICollectionViewCell class]]) {
            // Also check subviews of this cell for inlineActionsView (holds viewModel)
            __block TFSTwitterEntityMedia* cellFound = nil;
            EnumerateSubviewsRecursively(cursor, ^(UIView* sub) {
                if (cellFound) return;
                id svm = NFBSafeObject(sub, @selector(viewModel));
                if (svm) {
                    cellFound = NFBVideoEntityFromStatusLike(svm);
                }
            });
            if (cellFound) return cellFound;
            break;
        }
        cursor = cursor.superview;
    }

    // 3. Check responder chain for Immersive view controller / card viewModel
    UIResponder* responder = targetView.nextResponder;
    for (int depth = 0; responder && depth < 10; depth++) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            id vm = NFBSafeObject(responder, @selector(viewModel))
                ?: NFBSafeObject(responder, @selector(statusViewModel))
                ?: NFBSafeObject(responder, @selector(currentStatusViewModel))
                ?: NFBSafeObject(responder, @selector(currentCardViewModel))
                ?: objectIvar(responder, "viewModel");
            found = NFBVideoEntityFromStatusLike(vm);
            if (found) return found;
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

    NSString* thumbStr = NFBSafeObject(media, @selector(mediaURL));
    NSURL* thumbURL = thumbStr.length ? [NSURL URLWithString:thumbStr] : nil;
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
    NSString* thumbStr = NFBSafeObject(media, @selector(mediaURL));
    NSURL* thumbURL = thumbStr.length ? [NSURL URLWithString:thumbStr] : nil;

    if (!mp4URL) {
        __block TFSTwitterEntityMedia* childMedia = nil;
        EnumerateSubviewsRecursively(self, ^(UIView* sub) {
            if (childMedia) return;
            NSArray* infos = NFBSafeObject(sub, @selector(inlineMediaInfos));
            childMedia = NFBFirstVideoEntityFromArray(infos);
            if (!childMedia) {
                id svm = NFBSafeObject(sub, @selector(viewModel));
                childMedia = NFBVideoEntityFromStatusLike(svm);
            }
        });
        if (childMedia) {
            mp4URL = NFBBestMP4URLFromEntity(childMedia);
            NSString* cThumb = NFBSafeObject(childMedia, @selector(mediaURL));
            thumbURL = cThumb.length ? [NSURL URLWithString:cThumb] : nil;
        }
    }

    if (!mp4URL) return;

    [[NFBQuickDownloadManager sharedManager] enqueueDownloadWithVideoURL:mp4URL
                                                            thumbnailURL:thumbURL];
}

%end
