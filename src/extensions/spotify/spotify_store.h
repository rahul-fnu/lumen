#import <Foundation/Foundation.h>
#import <Security/Security.h>

NSString *LMReadSpotifyRefresh(OSStatus *status);
OSStatus LMSaveSpotifyRefresh(NSString *token);
OSStatus LMDeleteSpotifyRefresh();
