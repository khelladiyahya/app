//
//  DownloadInlineButton.m
//  NeoFreeBird
//
//  Original author: BandarHelal at 09/04/2022
//  Modified by: actuallyaridan at 27/04/2025
//  Modified for 1-tap instant max-quality download
//

#import "DownloadInlineButton.h"
#import <objc/runtime.h>
#import "Core/BHTBundle.h"
#import "Core/BHTSettings.h"

#pragma mark - Helpers
static UIWindow* KeyWindow(void) {
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:UIWindowScene.class])
            continue;
        for (UIWindow* window in ((UIWindowScene*)scene).windows) {
            if (window.isKeyWindow)
                return window;
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

static UIViewController* TopMostController(void) {
    UIViewController* top = KeyWindow().rootViewController;
    while (top.presentedViewController)
        top = top.presentedViewController;
    return top;
}

#pragma mark - DownloadInlineButton
@interface DownloadInlineButton ()
@property (nonatomic, strong) TFNHUD* hud;
@end

@implementation DownloadInlineButton

#pragma mark - Instant Download Handler
- (void)presentDownloadOptionsForMediaEntities:(NSArray*)mediaEntities {
    @try {
        NSMutableArray<TFSTwitterEntityMedia*>* videoEntities = [NSMutableArray new];
        for (TFSTwitterEntityMedia* media in mediaEntities) {
            if ((media.mediaType == 2 || media.mediaType == 3) &&
                media.videoInfo.variants.count > 0) {
                [videoEntities addObject:media];
            }
        }
        if (videoEntities.count == 0) {
            return;
        }

        NSString* downloadingText = [[BHTBundle sharedBundle]
            localizedStringForKey:@"DOWNLOAD_LIVE_ACTIVITY_DOWNLOADING"];

        void (^showHUD)(NSString*) = ^(NSString* text) {
            if (self.hud) {
                [self.hud setText:text];
            } else {
                self.hud = [[objc_getClass("TFNHUD") alloc] initWithText:text];
                [self.hud show];
            }
        };

        void (^dismissHUD)(void) = ^{
            [self.hud hide];
            self.hud = nil;
        };

        void (^notifySuccess)(NSURL*) = ^(NSURL* outFile) {
            UINotificationFeedbackGenerator* feedback = [UINotificationFeedbackGenerator new];
            [feedback prepare];
            [feedback notificationOccurred:UINotificationFeedbackTypeSuccess];
            [BHTManager save:outFile];
        };

        void (^notifyError)(void) = ^{
            UINotificationFeedbackGenerator* feedback = [UINotificationFeedbackGenerator new];
            [feedback prepare];
            [feedback notificationOccurred:UINotificationFeedbackTypeError];
        };

        // Sélectionne automatiquement le flux MP4 avec la plus haute résolution
        NSURL* (^bestMP4URL)(TFSTwitterEntityMedia*) = ^NSURL*(TFSTwitterEntityMedia* media) {
            NSURL* bestURL = nil;
            NSInteger bestPixels = -1;
            for (TFSTwitterEntityMediaVideoVariant* variant in media.videoInfo.variants) {
                NSURL* url = variant.url.length ? [NSURL URLWithString:variant.url] : nil;
                if (!url || ![variant.contentType isEqualToString:@"video/mp4"])
                    continue;

                NSArray<NSString*>* dims =
                    [[BHTManager getVideoQuality:url.absoluteString]
                        componentsSeparatedByString:@"x"];
                NSInteger pixels =
                    dims.count == 2 ? dims[0].integerValue * dims[1].integerValue : 0;
                if (pixels > bestPixels || !bestURL) {
                    bestPixels = pixels;
                    bestURL = url;
                }
            }
            return bestURL;
        };

        // Flux HLS de secours uniquement si aucun MP4 direct n'existe
        NSURL* (^hlsURLForMedia)(TFSTwitterEntityMedia*) = ^NSURL*(TFSTwitterEntityMedia* media) {
            for (TFSTwitterEntityMediaVideoVariant* variant in media.videoInfo.variants) {
                NSURL* url = variant.url.length ? [NSURL URLWithString:variant.url] : nil;
                if (url && [variant.contentType isEqualToString:@"application/x-mpegURL"]) {
                    return url;
                }
            }
            return nil;
        };

        // Téléchargement direct ultra-rapide via NSURLSession (sans FFmpeg)
        void (^directMP4Download)(NSURL*, void (^)(void)) = ^(NSURL* url, void (^completion)(void)) {
            NSURLSessionDownloadTask* task = [[NSURLSession sharedSession]
                downloadTaskWithURL:url
                  completionHandler:^(NSURL* location, NSURLResponse* response, NSError* error) {
                      NSURL* outFile = nil;
                      if (location && !error) {
                          outFile = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
                              URLByAppendingPathComponent:
                                  [NSString stringWithFormat:@"%@.mp4", NSUUID.UUID.UUIDString]];
                          NSError* moveError = nil;
                          [[NSFileManager defaultManager] moveItemAtURL:location
                                                                  toURL:outFile
                                                                  error:&moveError];
                          if (moveError) {
                              outFile = nil;
                          }
                      }
                      dispatch_async(dispatch_get_main_queue(), ^{
                          if (outFile) {
                              notifySuccess(outFile);
                          } else {
                              notifyError();
                          }
                          if (completion)
                              completion();
                      });
                  }];
            [task resume];
        };

        // Secours FFmpeg pour les rares vidéos uniquement en HLS (m3u8)
        void (^fallbackHLSDownload)(NSURL*, void (^)(void)) = ^(NSURL* url, void (^completion)(void)) {
            NSURL* outFile = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
                URLByAppendingPathComponent:
                    [NSString stringWithFormat:@"%@.mp4", NSUUID.UUID.UUIDString]];
            NSString* cmd = [NSString stringWithFormat:@"-i %@ -c copy %@",
                                                       url.absoluteString, outFile.path];
            [FFmpegKit executeAsync:cmd
               withCompleteCallback:^(FFmpegSession* session) {
                   BOOL ok = [ReturnCode isSuccess:[session getReturnCode]];
                   dispatch_async(dispatch_get_main_queue(), ^{
                       if (ok) {
                           notifySuccess(outFile);
                       } else {
                           notifyError();
                       }
                       if (completion)
                           completion();
                   });
               }];
        };

        NSArray<TFSTwitterEntityMedia*>* queue = videoEntities.copy;
        __block void (^downloadNext)(NSUInteger);
        downloadNext = ^(NSUInteger idx) {
            if (idx >= queue.count) {
                dismissHUD();
                downloadNext = nil;
                return;
            }

            NSString* statusText = queue.count > 1
                ? [NSString stringWithFormat:@"%@ (%lu/%lu)",
                                             downloadingText,
                                             (unsigned long)(idx + 1),
                                             (unsigned long)queue.count]
                : downloadingText;
            showHUD(statusText);

            TFSTwitterEntityMedia* media = queue[idx];
            NSURL* mp4 = bestMP4URL(media);
            if (mp4) {
                directMP4Download(mp4, ^{
                    downloadNext(idx + 1);
                });
            } else {
                NSURL* hls = hlsURLForMedia(media);
                if (hls) {
                    fallbackHLSDownload(hls, ^{
                        downloadNext(idx + 1);
                    });
                } else {
                    downloadNext(idx + 1);
                }
            }
        };

        downloadNext(0);
    } @catch (__unused NSException* ex) {
        [self.hud hide];
        self.hud = nil;
        UIAlertController* alert = [UIAlertController
            alertControllerWithTitle:
                [[BHTBundle sharedBundle] localizedTwitterStringForKey:@"ERROR_ALERT_TITLE"]
                             message:[[BHTBundle sharedBundle]
                                         localizedStringForKey:@"UNKNOWN_ERROR"]
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction
                             actionWithTitle:[[BHTBundle sharedBundle]
                                                 localizedTwitterStringForKey:@"OK_ACTION_LABEL"]
                                       style:UIAlertActionStyleDefault
                                     handler:nil]];
        [TopMostController() presentViewController:alert animated:YES completion:nil];
    }
}

@end
