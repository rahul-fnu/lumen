#import "extensions/commands.h"
#include <sqlite3.h>

static NSURL *chromeApp() {
    return [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:LMChrome.bundleIdentifier];
}

static NSURL *webURL(NSString *value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSURL *url = [NSURL URLWithString:value];
    return LMWebURL(url) ? url : nil;
}

static void openChrome(NSURL *url, BOOL guest, LMCompletion done) {
    if (!guest) { LMOpenURL(url, LMChrome.bundleIdentifier, @"Google Chrome", done); return; }
    NSURL *app = chromeApp();
    if (!app) { done(@"Google Chrome is not installed."); return; }
    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    void (^finish)(NSRunningApplication *, NSError *) = ^(NSRunningApplication *running, NSError *error) {
        done(error.localizedDescription);
    };
    config.createsNewApplicationInstance = YES;
    config.arguments = url ? @[@"--guest", @"--new-window", url.absoluteString] : @[@"--guest", @"--new-window"];
    [NSWorkspace.sharedWorkspace openApplicationAtURL:app configuration:config completionHandler:finish];
}

static LMAction chromeAction(NSArray<NSString *> *args) {
    return ^(NSString *input, LMCompletion done) {
        if (!chromeApp()) { done(@"Google Chrome is not installed."); return; }
        NSString *verb = args.firstObject;
        if ([verb isEqualToString:@"guest"]) { openChrome(nil, YES, done); return; }
        NSArray *params = [verb isEqualToString:@"rename"] ? [args arrayByAddingObject:input] : args;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSString *warning = nil;
                NSArray *values = LMAutomate(@"chrome", params, &warning);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (warning || ![verb isEqualToString:@"current"]) { done(warning); return; }
                    NSURL *url = webURL(values.firstObject);
                    if (url) openChrome(url, YES, done);
                    else done(@"The active tab is not a regular web page.");
                });
            }
        });
    };
}

static void liveItems(NSMutableArray *rows, BOOL windows, NSString **warning) {
    for (NSDictionary *record in LMAutomate(@"chrome", @[windows ? @"windows" : @"tabs"], warning)) {
        NSString *windowId = record[@"windowId"], *tabId = record[@"tabId"];
        NSURL *url = webURL(record[@"url"]);
        NSString *title = record[@"title"];
        if (!title.length) title = url.host ?: @"New Tab";
        NSString *detail = windows ? [NSString stringWithFormat:@"%@ tabs", record[@"count"]] : url.host;
        LMEntry *entry = [LMEntry title:title detail:detail ?: @"Google Chrome"
                                   kind:windows ? @"Window" : @"Tab" symbol:windows ? @"macwindow" : @"rectangle.on.rectangle"];
        entry.url = url;
        entry.keywords = url.absoluteString ?: @"";
        entry.actionTitle = @"Switch";
        entry.run = windows ? chromeAction(@[@"focusWindow", windowId])
                            : chromeAction(@[@"focusTab", windowId, tabId]);
        if (!windows) entry.closeTab = chromeAction(@[@"closeTab", windowId, tabId]);
        [rows addObject:entry];
    }
}

static void addPage(NSMutableArray *rows, NSString *title, NSString *address, NSString *profile, BOOL bookmark) {
    NSURL *url = webURL(address);
    if (!url) return;
    NSString *detail = [NSString stringWithFormat:@"%@  /  %@", url.host, profile];
    LMEntry *entry = [LMEntry title:title.length ? title : url.host detail:detail
                               kind:bookmark ? @"Bookmark" : @"History" symbol:bookmark ? @"bookmark" : @"clock"];
    entry.url = url;
    entry.keywords = address;
    entry.run = ^(NSString *input, LMCompletion done) { openChrome(url, NO, done); };
    [rows addObject:entry];
}

static void bookmarks(NSMutableArray *rows, NSDictionary *node, NSString *profile) {
    if (![node isKindOfClass:NSDictionary.class]) return;
    if ([node[@"url"] isKindOfClass:NSString.class] && [node[@"name"] isKindOfClass:NSString.class])
        addPage(rows, node[@"name"], node[@"url"], profile, YES);
    if ([node[@"children"] isKindOfClass:NSArray.class])
        for (NSDictionary *child in node[@"children"]) bookmarks(rows, child, profile);
}

static void history(NSMutableArray *rows, NSString *path, NSString *profile, NSString **warning) {
    sqlite3 *db = nullptr;
    sqlite3_stmt *stmt = nullptr;
    int rc = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, nullptr);
    if (rc == SQLITE_OK) {
        sqlite3_busy_timeout(db, 200);
        rc = sqlite3_prepare_v2(db, "SELECT title, url FROM urls WHERE hidden = 0 "
                                    "ORDER BY last_visit_time DESC LIMIT 2500", -1, &stmt, nullptr);
    }
    if (rc == SQLITE_OK) {
        while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
            const char *title = (const char *)sqlite3_column_text(stmt, 0);
            const char *url = (const char *)sqlite3_column_text(stmt, 1);
            if (url) addPage(rows, [NSString stringWithUTF8String:title ?: ""],
                             [NSString stringWithUTF8String:url], profile, NO);
        }
    }
    if (rc != SQLITE_DONE)
        *warning = [NSString stringWithFormat:@"Cannot read history for %@: %s", profile, sqlite3_errstr(rc)];
    sqlite3_finalize(stmt);
    sqlite3_close(db);
}

static NSArray<LMEntry *> *chromeRows(NSString *mode, NSString **warning) {
    NSMutableArray<LMEntry *> *rows = [NSMutableArray array];
    BOOL all = [mode isEqualToString:@"all"];
    BOOL windows = [mode isEqualToString:@"windows"];
    if (windows || [mode isEqualToString:@"tabs"] || all) {
        liveItems(rows, windows, warning);
        if (!all) return rows;
    }

    NSString *root = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Google/Chrome"];
    NSFileManager *files = NSFileManager.defaultManager;
    NSError *error = nil;
    NSArray *profiles = [files contentsOfDirectoryAtPath:root error:&error];
    if (!profiles) { *warning = error.localizedDescription; return rows; }
    NSMutableArray *recent = [NSMutableArray array];
    for (NSString *profile in profiles) {
        if (![profile isEqualToString:@"Default"] && ![profile hasPrefix:@"Profile "]) continue;
        NSString *folder = [root stringByAppendingPathComponent:profile];
        if (all || [mode isEqualToString:@"bookmarks"]) {
            for (NSString *file in @[@"Bookmarks", @"AccountBookmarks"]) {
                NSString *path = [folder stringByAppendingPathComponent:file];
                if (![files fileExistsAtPath:path]) continue;
                NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
                id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
                if (![json isKindOfClass:NSDictionary.class] || ![json[@"roots"] isKindOfClass:NSDictionary.class]) {
                    *warning = error.localizedDescription ?: @"Could not read Chrome bookmarks.";
                    continue;
                }
                for (NSDictionary *node in [json[@"roots"] allValues]) bookmarks(rows, node, profile);
            }
        }
        if (all || [mode isEqualToString:@"history"]) {
            NSString *path = [folder stringByAppendingPathComponent:@"History"];
            if ([files fileExistsAtPath:path]) history(recent, path, profile, warning);
        }
    }
    [rows addObjectsFromArray:recent];
    return rows;
}

static NSString *const googleSearch = @"https://www.google.com/search?q=";
static NSString *const amazonSearch = @"https://www.amazon.com/s?k=";

static NSURL *website(NSString *text) {
    if ([text rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) return nil;
    NSString *address = [text containsString:@"://"] ? text : [@"https://" stringByAppendingString:text];
    return webURL(address);
}

static LMEntry *webAction(NSString *name, NSString *prompt, NSString *prefix, NSString *symbol,
                          NSString *keywords = @"") {
    LMEntry *entry = [LMEntry title:name detail:@"Google Chrome" kind:@"Command" symbol:symbol];
    entry.prompt = prompt;
    entry.keywords = keywords;
    entry.actionTitle = prompt && prefix ? @"Search" : @"Open";
    NSURL *(^destination)(NSString *) = ^NSURL *(NSString *text) {
        text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        return prefix ? webURL(prompt ? [prefix stringByAppendingString:LMEncode(text)] : prefix) : website(text);
    };
    entry.destination = destination;
    if (!prompt) entry.url = destination(@"");
    entry.run = ^(NSString *text, LMCompletion done) {
        NSURL *url = destination(text);
        if (!url) { done(@"Enter an HTTP or HTTPS address, such as example.com."); return; }
        openChrome(url, NO, done);
    };
    return entry;
}

@implementation LMChrome
+ (NSString *)bundleIdentifier { return @"com.google.Chrome"; }

+ (LMEntry *)websiteForInput:(NSString *)input {
    if (![input containsString:@"."] && ![input containsString:@"://"] &&
        ![input.lowercaseString hasPrefix:@"localhost"]) return nil;
    NSURL *site = website(input);
    if (!site || [site.host hasPrefix:@"."] || [site.host containsString:@".."] ||
        (![site.host containsString:@"."] && ![input containsString:@"://"] &&
                  ![site.host.lowercaseString isEqualToString:@"localhost"])) return nil;
    LMEntry *open = webAction([@"Open " stringByAppendingString:site.host], nil, site.absoluteString, @"globe");
    open.detail = site.absoluteString;
    open.kind = @"Website";
    open.actionTitle = @"Open in Chrome";
    open.bundleID = self.bundleIdentifier;
    return open;
}

+ (NSArray<LMEntry *> *)shortcuts:(NSString *)input {
    NSMutableArray *entries = [NSMutableArray array];
    LMEntry *open = [self websiteForInput:input];
    if (open) return @[open];
    if ([input containsString:@"://"]) return @[];
    NSString *encoded = LMEncode(input);
    for (LMEntry *command in @[
        webAction(@"Search Google", nil, [googleSearch stringByAppendingString:encoded], @"magnifyingglass"),
        webAction(@"Search Amazon Products", nil, [amazonSearch stringByAppendingString:encoded], @"cart")
    ]) {
        command.actionTitle = @"Search";
        command.detail = input;
        [entries addObject:command];
    }
    return entries;
}

+ (NSArray<LMEntry *> *)commands {
    NSMutableArray *entries = [NSMutableArray array];
    NSURL *app = chromeApp();
    for (NSArray *spec in @[
        @[@"tabs", @"Search Tabs", @"rectangle.on.rectangle"],
        @[@"all", @"Search All", @"magnifyingglass"],
        @[@"bookmarks", @"Search Bookmarks", @"bookmark"],
        @[@"history", @"Search History", @"clock"],
        @[@"windows", @"Search Windows", @"macwindow"],
        @[@"newTab", @"New Tab", @"plus.square"],
        @[@"newWindow", @"New Window", @"macwindow.badge.plus"],
        @[@"incognito", @"New Incognito Window", @"eyeglasses"],
        @[@"guest", @"New Guest Window", @"person.crop.circle"],
        @[@"current", @"Open Current Tab in Guest", @"arrow.up.forward.square"],
        @[@"rename", @"Name Window", @"pencil"]
    ]) {
        NSString *verb = spec[0];
        LMEntry *entry = [LMEntry title:spec[1] detail:@"Google Chrome" kind:@"Command" symbol:spec[2]];
        if ([verb isEqualToString:@"tabs"]) entry.alias = @"t";
        if ([entry.title hasPrefix:@"Search "]) {
            entry.load = ^NSArray<LMEntry *> *(NSString **warning) {
                if (!app) { *warning = @"Google Chrome is not installed."; return @[]; }
                return chromeRows(verb, warning);
            };
        } else {
            entry.run = chromeAction(@[verb]);
            entry.actionTitle = @"Run";
            if ([verb isEqualToString:@"rename"]) entry.prompt = @"Enter a name for the front Chrome window";
        }
        [entries addObject:entry];
    }
    LMEntry *google = webAction(@"Search Google", @"Search Google in Chrome", googleSearch, @"magnifyingglass", @"web");
    google.alias = @"g";
    NSArray *web = @[
        google,
        webAction(@"Open Website", @"Enter a website or URL", nil, @"globe", @"url link look up"),
        webAction(@"New Claude Chat", nil, @"https://claude.ai/new", @"bubble.left", @"session conversation"),
        webAction(@"Search Amazon Products", @"Search Amazon.com", amazonSearch, @"cart"),
        webAction(@"Claude Chat History", nil, @"https://claude.ai/recents", @"clock", @"sessions conversations")
    ];
    [entries insertObjects:web atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(1, web.count)]];
    return entries;
}
@end
