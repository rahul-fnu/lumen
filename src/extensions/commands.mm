#import "commands.h"

@implementation LMEntry
+ (instancetype)title:(NSString *)title detail:(NSString *)detail
                 kind:(NSString *)kind symbol:(NSString *)symbol {
    LMEntry *entry = [LMEntry new];
    entry.title = title;
    entry.detail = detail;
    entry.kind = kind;
    entry.symbol = symbol;
    entry.keywords = @"";
    entry.actionTitle = @"Open";
    return entry;
}
@end

NSString *LMEncode(NSString *value) {
    return [value stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet];
}

BOOL LMWebURL(NSURL *url) {
    if (!url.host.length || url.user || url.password) return NO;
    NSString *scheme = url.scheme.lowercaseString;
    return [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"];
}

void LMOpenURL(NSURL *url, NSString *bundleID, NSString *appName, LMCompletion done) {
    NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
    NSURL *app = [workspace URLForApplicationWithBundleIdentifier:bundleID];
    if (!app) { done([appName stringByAppendingString:@" is not installed."]); return; }
    if (!url) { done(@"Invalid link."); return; }
    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    config.activates = YES;
    [workspace openURLs:@[url] withApplicationAtURL:app configuration:config
        completionHandler:^(NSRunningApplication *running, NSError *error) {
            if (error || !running) {
                done(error.localizedDescription ?: [@"Could not open " stringByAppendingString:appName]);
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [running unhide];
                [running activateWithOptions:0];
                done(nil);
            });
        }];
}

// The two bundled scripts receive data as arguments, never as script source.
NSArray *LMAutomate(NSString *scriptName, NSArray<NSString *> *args, NSString **warning) {
    NSString *script = [NSBundle.mainBundle pathForResource:scriptName ofType:@"js"];
    if (!script) { *warning = @"Extension is missing. Rebuild Lumen."; return @[]; }
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = [@[@"-l", @"JavaScript", script] arrayByAddingObjectsFromArray:args];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) { *warning = error.localizedDescription; return @[]; }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus) {
        NSString *message = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if ([message containsString:@"-1743"]) {
            *warning = @"Allow Lumen in System Settings > Privacy & Security > Automation.";
        } else {
            NSString *reason = [message componentsSeparatedByString:@"execution error:"].lastObject;
            *warning = [reason stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!(*warning).length) *warning = @"The application did not respond.";
        }
        return @[];
    }
    id rows = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (![rows isKindOfClass:NSArray.class]) {
        *warning = error.localizedDescription ?: @"Unexpected response from the application.";
        return @[];
    }
    return rows;
}

NSArray<LMEntry *> *LMFilter(NSArray<LMEntry *> *entries, NSString *query, NSUInteger limit, BOOL scoped) {
    if (!query.length)
        return [entries subarrayWithRange:NSMakeRange(0, MIN(entries.count, limit))];
    NSMutableArray<NSString *> *include = [NSMutableArray array], *exclude = [NSMutableArray array];
    for (NSString *word in [query.lowercaseString componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (!word.length) continue;
        if ([word hasPrefix:@"-"] && word.length > 1) [exclude addObject:[word substringFromIndex:1]];
        else [include addObject:[word hasPrefix:@"\\-"] ? [word substringFromIndex:1] : word];
    }
    NSMutableArray *matches = [NSMutableArray array];
    for (LMEntry *entry in entries) {
        NSString *text = [NSString stringWithFormat:@"%@ %@ %@", entry.title,
                          scoped ? @"" : entry.detail, entry.keywords].lowercaseString;
        BOOL keep = YES;
        for (NSString *word in include) if (![text containsString:word]) { keep = NO; break; }
        if (!keep) continue;
        for (NSString *word in exclude) if ([text containsString:word]) { keep = NO; break; }
        if (keep) [matches addObject:entry];
        if (matches.count == limit) break;
    }
    return matches;
}

LMEntry *LMAliasEntry(NSArray<LMEntry *> *commands, NSString *query) {
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    query = [query stringByTrimmingCharactersInSet:space];
    NSRange separator = [query rangeOfCharacterFromSet:space];
    NSString *key = separator.location == NSNotFound ? query : [query substringToIndex:separator.location];
    if (!key.length) return nil;
    for (LMEntry *command in commands) {
        if (!command.alias.length || command.privateInput ||
            [command.alias caseInsensitiveCompare:key] != NSOrderedSame) continue;
        if (separator.location == NSNotFound) return command;
        if (!command.prompt && !command.load) return nil;

        NSString *argument = [[query substringFromIndex:NSMaxRange(separator)] stringByTrimmingCharactersInSet:space];
        LMEntry *result = [LMEntry title:command.title detail:argument kind:command.kind symbol:command.symbol];
        result.boundCommand = command;
        result.argument = argument;
        result.alias = command.alias;
        result.iconURL = command.iconURL;
        result.actionTitle = command.actionTitle;
        if (command.destination) result.url = command.destination(argument);
        return result;
    }
    return nil;
}

static LMEntry *webCommand(NSDictionary *spec) {
    NSString *name = spec[@"title"], *pattern = spec[@"url"];
    if (![name isKindOfClass:NSString.class] || !name.length || ![pattern isKindOfClass:NSString.class]) return nil;
    NSString *prefix = [pattern componentsSeparatedByString:@"{query}"].firstObject;
    NSURLComponents *parts = [NSURLComponents componentsWithString:prefix];
    if (![parts.scheme.lowercaseString isEqualToString:@"https"] || !parts.host.length ||
        parts.user || parts.password) return nil;
    LMEntry *entry = [LMEntry title:name detail:parts.host kind:@"Quicklink" symbol:@"link"];
    if (spec[@"bundleIdentifier"]) {
        if (![spec[@"bundleIdentifier"] isKindOfClass:NSString.class] || ![spec[@"bundleIdentifier"] length]) return nil;
        entry.bundleID = spec[@"bundleIdentifier"];
        entry.iconURL = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:entry.bundleID];
    }
    if ([pattern containsString:@"{query}"]) {
        entry.prompt = [name stringByAppendingString:@"..."];
        entry.actionTitle = @"Search";
    }
    NSURL *(^destination)(NSString *) = ^NSURL *(NSString *input) {
        NSString *encoded = LMEncode(input);
        NSURL *url = [NSURL URLWithString:[pattern stringByReplacingOccurrencesOfString:@"{query}" withString:encoded]];
        return LMWebURL(url) && [url.host isEqualToString:parts.host] ? url : nil;
    };
    entry.destination = destination;
    entry.run = ^(NSString *input, LMCompletion done) {
        NSURL *url = destination(input);
        if (!url || ![NSWorkspace.sharedWorkspace openURL:url])
            done(@"Could not open this quicklink.");
        else done(nil);
    };
    return entry;
}

NSArray<LMEntry *> *LMCommands(NSString **warning) {
    NSMutableArray *entries = [NSMutableArray array];
    for (Class<LMExtension> provider in @[LMChrome.class, LMSpotify.class]) {
        NSString *identifier = [provider bundleIdentifier];
        NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:identifier];
        for (LMEntry *entry in [provider commands]) {
            entry.bundleID = identifier;
            entry.iconURL = url;
            [entries addObject:entry];
        }
    }
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Lumen/quicklinks.json"];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return entries;
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
    id specs = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
    if (![specs isKindOfClass:NSArray.class]) {
        *warning = error.localizedDescription ?: @"quicklinks.json must contain a list of commands.";
        return entries;
    }

    for (id spec in specs) {
        LMEntry *entry = [spec isKindOfClass:NSDictionary.class] ? webCommand(spec) : nil;
        if (!entry) {
            *warning = @"Skipped an invalid quicklink. Check its title and HTTPS URL.";
            continue;
        }
        NSString *alias = spec[@"alias"];
        if (alias) {
            if (![alias isKindOfClass:NSString.class] ||
                [alias rangeOfString:@"^[A-Za-z][A-Za-z0-9_-]{0,15}$" options:NSRegularExpressionSearch].location == NSNotFound ||
                LMAliasEntry(entries, alias)) {
                *warning = [NSString stringWithFormat:@"Invalid or duplicate alias for %@. The quicklink is still available by name.", entry.title];
            } else entry.alias = alias.lowercaseString;
        }
        [entries addObject:entry];
    }
    return entries;
}

NSArray<LMEntry *> *LMApplications(NSArray<LMEntry *> *commands) {
    NSMutableSet *seen = [NSMutableSet set];
    NSMutableArray *apps = [NSMutableArray array];
    for (LMEntry *command in commands) {
        if (!command.bundleID || [seen containsObject:command.bundleID]) continue;
        if (!command.iconURL && [command.kind isEqualToString:@"Quicklink"]) continue;
        [seen addObject:command.bundleID];
        NSString *name = command.iconURL.lastPathComponent.stringByDeletingPathExtension ?: command.detail;
        LMEntry *app = [LMEntry title:name detail:@"" kind:command.iconURL ? @"Application" : @"Extension"
                              symbol:command.symbol];
        app.application = YES;
        app.bundleID = command.bundleID;
        app.url = app.iconURL = command.iconURL;
        if ([command.bundleID isEqualToString:LMChrome.bundleIdentifier]) app.keywords = @"chrome";
        if (!app.url) app.actionTitle = @"Extensions";
        [apps addObject:app];
    }
    return apps;
}

LMEntry *LMAppScope(LMEntry *app, NSArray<LMEntry *> *commands) {
    NSString *identifier = app.bundleID ?: [NSBundle bundleWithURL:app.url].bundleIdentifier;
    LMEntry *scope = [LMEntry title:[NSString stringWithFormat:@"Search %@ commands", app.title]
                             detail:app.title kind:@"Extensions" symbol:@"puzzlepiece.extension"];
    NSMutableArray *items = [NSMutableArray array];
    for (LMEntry *command in commands)
        if ([command.bundleID isEqualToString:identifier]) [items addObject:command];
    NSURL *url = app.url;
    if (url) {
        LMEntry *open = [LMEntry title:[@"Open " stringByAppendingString:app.title]
                                detail:app.title kind:@"Action" symbol:@"arrow.up.forward.app"];
        open.url = open.iconURL = url;
        open.bundleID = identifier;
        [items addObject:open];
        LMEntry *reveal = [LMEntry title:@"Reveal in Finder" detail:app.title kind:@"Action" symbol:@"folder"];
        reveal.run = ^(NSString *input, LMCompletion done) {
            [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
            done(nil);
        };
        [items addObject:reveal];
        LMEntry *copy = [LMEntry title:@"Copy Path" detail:app.title kind:@"Action" symbol:@"doc.on.doc"];
        copy.actionTitle = @"Copy";
        copy.run = ^(NSString *input, LMCompletion done) {
            [NSPasteboard.generalPasteboard clearContents];
            done([NSPasteboard.generalPasteboard setString:url.path forType:NSPasteboardTypeString]
                ? nil : @"Could not copy the path.");
        };
        [items addObject:copy];
    }
    scope.children = items;
    scope.bundleID = identifier;
    return scope;
}

NSArray<LMEntry *> *LMAppMatches(LMEntry *scope, NSString *query) {
    if ([scope.bundleID isEqualToString:LMSpotify.bundleIdentifier] && query.length) {
        LMEntry *link = [LMSpotify openItem:query];
        if (link) return @[link];
    }
    NSArray *matches = LMFilter(scope.children, query, 100, YES);
    if (!query.length || matches.count) return matches;
    if ([scope.bundleID isEqualToString:LMChrome.bundleIdentifier]) return [LMChrome shortcuts:query];
    if (![scope.bundleID isEqualToString:LMSpotify.bundleIdentifier]) return matches;

    NSMutableArray *choices = [NSMutableArray array];
    for (LMEntry *command in scope.children) {
        if (!command.search) continue;
        LMEntry *choice = [LMEntry title:command.title detail:query kind:@"Spotify" symbol:command.symbol];
        choice.actionTitle = @"Find";
        choice.search = command.search;
        [choices addObject:choice];
    }
    [choices addObject:[LMSpotify searchItem:query]];
    return choices;
}
