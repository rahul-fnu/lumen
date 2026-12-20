#pragma once

#import "extensions/commands.h"
#include <vector>

struct LMPage {
    LMEntry *scope = nil;
    NSString *text = @"";
    NSInteger row = 0;
};

// Only save routes and user input, never result objects, browser records or
// commands to replay. A transient result page resumes at its search prompt.
inline NSArray *LMSavePages(const std::vector<LMPage>& pages, LMEntry *catalog, NSArray<LMEntry *> *commands) {
    NSMutableArray *saved = [NSMutableArray array];
    for (const auto& page : pages) {
        LMEntry *scope = page.scope;
        if (scope.privateInput) break;
        NSString *route;
        if (!scope) route = @"home";
        else if (scope == catalog) route = @"catalog";
        else if (scope.children && scope.bundleID.length)
            route = [@"app:" stringByAppendingString:scope.bundleID];
        else if ([commands containsObject:scope] && (scope.load || scope.prompt))
            route = [NSString stringWithFormat:@"command:%@:%@", scope.bundleID ?: @"", scope.title];
        else break;

        NSString *text = page.text ?: @"";
        if (text.length > 2048 || [text containsString:@"@"]) text = @"";
        NSRange parameters = [text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]];
        if (parameters.location != NSNotFound && [LMChrome websiteForInput:LMAliasEntry(commands, text).argument ?: text])
            text = [text substringToIndex:parameters.location];
        [saved addObject:@{@"route": route, @"text": text, @"row": @(page.row)}];
    }
    return saved;
}

inline std::vector<LMPage> LMRestorePages(NSArray *saved, LMEntry *catalog, NSArray<LMEntry *> *commands,
                                         NSArray<LMEntry *> *applications) {
    std::vector<LMPage> pages;
    for (NSDictionary *page in saved) {
        if (![page isKindOfClass:NSDictionary.class]) break;
        NSString *route = page[@"route"], *text = page[@"text"];
        NSNumber *row = page[@"row"];
        if (![route isKindOfClass:NSString.class] || ![text isKindOfClass:NSString.class] ||
            ![row isKindOfClass:NSNumber.class]) break;
        LMEntry *scope = nil;
        if (pages.empty()) {
            if (![route isEqualToString:@"home"]) break;
        } else if ([route isEqualToString:@"catalog"]) {
            scope = catalog;
        } else if ([route hasPrefix:@"app:"]) {
            NSString *identifier = [route substringFromIndex:4];
            LMEntry *app = nil;
            for (LMEntry *candidate in applications)
                if ([candidate.bundleID isEqualToString:identifier]) { app = candidate; break; }
            if (!app) {
                NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:identifier];
                if (!url) break;
                app = [LMEntry title:url.lastPathComponent.stringByDeletingPathExtension
                              detail:@"" kind:@"Application" symbol:@"app"];
                app.bundleID = identifier;
                app.url = url;
            }
            scope = LMAppScope(app, commands);
        } else {
            for (LMEntry *command in commands) {
                if (command.privateInput || (!command.load && !command.prompt)) continue;
                NSString *key = [NSString stringWithFormat:@"command:%@:%@", command.bundleID ?: @"", command.title];
                if ([route isEqualToString:key]) { scope = command; break; }
            }
            if (!scope) break;
        }
        pages.push_back({scope, text, MAX(0L, MIN(99L, row.integerValue))});
    }
    return pages;
}
