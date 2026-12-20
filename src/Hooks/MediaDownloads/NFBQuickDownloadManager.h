#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface NFBQuickDownloadManager : NSObject

+ (instancetype)sharedManager;

- (void)enqueueDownloadWithVideoURL:(NSURL*)videoURL
                       thumbnailURL:(nullable NSURL*)thumbnailURL;

- (void)toggleDrawerExpanded;

@end

NS_ASSUME_NONNULL_END
