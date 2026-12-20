#import <AppKit/AppKit.h>

@class LMEntry;
typedef void (^LMCompletion)(NSString *error);
typedef void (^LMAction)(NSString *input, LMCompletion done);
typedef NSArray<LMEntry *> *(^LMSource)(NSString **warning);
typedef void (^LMMatches)(NSArray<LMEntry *> *rows, NSString *error);
typedef void (^LMSearch)(NSString *input, LMMatches done);

@interface LMEntry : NSObject
@property(copy) NSString *title;
@property(copy) NSString *detail;
@property(copy) NSString *kind;
@property(copy) NSString *symbol;
@property(copy) NSString *keywords;
@property(copy) NSString *alias;
@property(strong) LMEntry *boundCommand;
@property(copy) NSString *argument;
@property(copy) NSString *actionTitle;
@property(copy) NSString *prompt;
@property(copy) NSURL *url;
@property(copy) NSURL *iconURL;
@property(copy) NSString *bundleID;
@property BOOL application;
@property(copy) NSArray<LMEntry *> *children;
@property(copy) LMSource load;
@property(copy) LMSearch search;
@property(copy) LMAction run;
@property(copy) LMAction openInApp;
@property(copy) LMAction closeTab;
@property(copy) NSURL *(^destination)(NSString *input);
@property BOOL privateInput;
+ (instancetype)title:(NSString *)title detail:(NSString *)detail
                 kind:(NSString *)kind symbol:(NSString *)symbol;
@end

@protocol LMExtension
+ (NSString *)bundleIdentifier;
+ (NSArray<LMEntry *> *)commands;
@end

@interface LMChrome : NSObject <LMExtension>
+ (LMEntry *)websiteForInput:(NSString *)input;
+ (NSArray<LMEntry *> *)shortcuts:(NSString *)input;
@end

@interface LMSpotify : NSObject <LMExtension>
+ (LMEntry *)openItem:(NSString *)input;
+ (LMEntry *)searchItem:(NSString *)query;
+ (BOOL)noActiveDevice:(NSDictionary *)response;
@end

NSString *LMEncode(NSString *value);
BOOL LMWebURL(NSURL *url);
void LMOpenURL(NSURL *url, NSString *bundleID, NSString *appName, LMCompletion done);
NSArray *LMAutomate(NSString *scriptName, NSArray<NSString *> *args, NSString **warning);
NSArray<LMEntry *> *LMCommands(NSString **warning);
LMEntry *LMAliasEntry(NSArray<LMEntry *> *commands, NSString *query);
NSArray<LMEntry *> *LMApplications(NSArray<LMEntry *> *commands);
LMEntry *LMAppScope(LMEntry *app, NSArray<LMEntry *> *commands);
NSArray<LMEntry *> *LMAppMatches(LMEntry *scope, NSString *query);
NSArray<LMEntry *> *LMFilter(NSArray<LMEntry *> *entries, NSString *query, NSUInteger limit, BOOL scoped = NO);
