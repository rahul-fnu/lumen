#import "extensions/commands.h"
#import "extensions/spotify/spotify_store.h"
#include "app/session.hpp"
#include <atomic>
#include <cstdio>
#include <cstdlib>

static void check(bool condition, const char *message) {
    if (!condition) {
        std::fprintf(stderr, "Command check failed: %s\n", message);
        std::exit(1);
    }
}

// The test target links this store instead of touching the user's Keychain.
static std::atomic<int> reads{0};
NSString *LMReadSpotifyRefresh(OSStatus *status) {
    *status = ++reads == 1 ? errSecAuthFailed : errSecUserCanceled;
    return nil;
}
OSStatus LMSaveSpotifyRefresh(NSString *) { std::abort(); }
OSStatus LMDeleteSpotifyRefresh() { std::abort(); }

static void checkKeychainRecovery(LMEntry *artist) {
    __block NSArray<LMEntry *> *choices;
    __block NSString *message;
    __block int replies = 0;
    LMMatches completion = ^(NSArray<LMEntry *> *rows, NSString *error) {
        choices = rows;
        message = error;
        ++replies;
    };
    void (^waitFor)(int) = ^(int count) {
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
        while (replies < count && deadline.timeIntervalSinceNow > 0)
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        check(replies == count, "pending Spotify searches finish");
    };
    artist.search(@"Radiohead", completion);
    artist.search(@"Radiohead", completion);
    waitFor(2);
    NSString *denied = [NSString stringWithFormat:@"%d", (int)errSecAuthFailed];
    check(reads == 1 && [message containsString:denied], "one Keychain read and a useful denial code");
    check(choices.count == 3 && [choices[0].url.host isEqualToString:@"open.spotify.com"] &&
          choices[1].search && choices[2].run, "desktop search, retry and reconnect remain available");
    artist.search(@"Radiohead", completion);
    waitFor(3);
    check(reads == 1, "no repeated permission prompts");
    LMEntry *retry = choices[1];
    retry.search(retry.argument, completion);
    waitFor(4);
    check(reads == 2 && [message containsString:@"cancelled"] && [choices[1].argument isEqualToString:@"Radiohead"],
          "explicit retry preserves the original query after cancellation");
}

int main() {
    @autoreleasepool {
        [NSUserDefaults.standardUserDefaults registerDefaults:@{@"LumenSpotifyClientID": @"test-only"}];
        NSMutableArray *commands = [NSMutableArray array];
        for (Class<LMExtension> provider in @[LMChrome.class, LMSpotify.class]) {
            for (LMEntry *entry in [provider commands]) {
                entry.bundleID = [provider bundleIdentifier];
                [commands addObject:entry];
            }
        }
        NSArray<LMEntry *> *apps = LMApplications(commands);
        check(apps.count == 2, "one launcher entry per extension provider");
        LMEntry *chrome = LMAppScope(apps[0], commands);
        check([chrome.children.firstObject.title isEqualToString:@"Search Tabs"], "Chrome default");
        check([LMAppMatches(chrome, @"google").firstObject.title isEqualToString:@"Search Google"], "scoped filter");
        check([LMAppMatches(chrome, @"claude session").firstObject.title isEqualToString:@"New Claude Chat"], "Claude");
        check([LMAppMatches(chrome, @"amazon").firstObject.title isEqualToString:@"Search Amazon Products"], "Amazon");
        check([LMAppMatches(chrome, @"example.com/news").firstObject.url.absoluteString
               isEqualToString:@"https://example.com/news"], "bare website");
        LMEntry *site = [LMChrome websiteForInput:@"https://example.com/news?q=cats#today"];
        check(site.run && [site.url isEqual:site.destination(@"")] &&
              [site.url.absoluteString isEqualToString:@"https://example.com/news?q=cats#today"],
              "Chrome launch and preview use the same URL");
        check([LMChrome websiteForInput:@"localhost:8080"].url.port.integerValue == 8080,
              "localhost with explicit port");
        check(![LMChrome websiteForInput:@"a normal search"] && ![LMChrome websiteForInput:@"file:///tmp/note.txt"] &&
              ![LMChrome websiteForInput:@"https://user@example.com"] && ![LMChrome websiteForInput:@"../relative"],
              "ordinary queries, file paths and credentials are not website results");
        LMEntry *google = LMAppMatches(chrome, @"google").firstObject;
        check(LMAliasEntry(commands, @"t") == chrome.children.firstObject, "one-key tab search");
        LMEntry *tabs = LMAliasEntry(commands, @" T   Release Notes ");
        check(tabs.boundCommand.load && [tabs.argument isEqualToString:@"Release Notes"], "prefilter tabs");
        LMEntry *search = LMAliasEntry(commands, @"g AC/DC & Friends");
        check(search.boundCommand == google && [search.url.absoluteString
              isEqualToString:@"https://www.google.com/search?q=AC%2FDC%20%26%20Friends"], "inline Google preview");
        check(LMAliasEntry(commands, @"g   ") == google && !google.argument, "bare alias keeps the original prompt");
        check(!LMAliasEntry(commands, @"gmail") && !LMAliasEntry(commands, @"spotify") &&
              !LMAliasEntry(commands, @"g.example.com"), "aliases only match complete tokens");
        check([google.destination(@"a & b").absoluteString isEqualToString:@"https://www.google.com/search?q=a%20%26%20b"],
              "prompt preview resolves before opening Chrome");
        check(!LMAppMatches(chrome, @"file:///tmp/test").count, "non-web URL rejected");
        check([LMEncode(@"A+B & C") isEqualToString:@"A%2BB%20%26%20C"], "query encoding");

        LMEntry *other = [LMEntry title:@"Other" detail:@"" kind:@"Application" symbol:@"app"];
        other.bundleID = @"example.Other";
        other.url = [NSURL fileURLWithPath:@"/Applications/Other.app"];
        LMEntry *generic = LMAppScope(other, commands);
        check(generic.children.count == 3 && !LMAppMatches(generic, @"tabs").count, "generic app actions");

        LMEntry *spotify = LMAppScope(apps[1], commands);
        check([LMSpotify noActiveDevice:@{@"error": @{@"reason": @"NO_ACTIVE_DEVICE"}}] &&
              [LMSpotify noActiveDevice:@{@"error": @{@"message": @"Player command failed: No active device found"}}],
              "Spotify Connect can fall back to local playback when no device is active");
        check(![LMSpotify noActiveDevice:@{@"error": @{@"message": @"Track not found"}}] &&
              ![LMSpotify noActiveDevice:@{@"error": NSNull.null}] && ![LMSpotify noActiveDevice:nil],
              "other API errors must not trigger local playback");
        LMEntry *artist = LMAliasEntry(commands, @"sp Radiohead");
        check(artist.boundCommand.search && [artist.boundCommand.title isEqualToString:@"Play Artist"] &&
              [artist.argument isEqualToString:@"Radiohead"], "inline Spotify artist search");
        NSArray<LMEntry *> *choices = LMAppMatches(spotify, @"Sample music");
        check(choices.count == 4 && [choices.lastObject.url.host isEqualToString:@"open.spotify.com"],
              "song, playlist, artist and open-in-Spotify choices");
        NSString *identifier = @"0123456789abcdefghijkl";
        NSArray *types = @[@"track", @"playlist", @"artist"];
        for (NSUInteger i = 0; i < types.count; ++i) {
            NSString *url = [NSString stringWithFormat:@"https://open.spotify.com/%@/%@", types[i], identifier];
            LMEntry *open = [LMSpotify openItem:[url stringByAppendingString:@"?si=share"]];
            check(open.openInApp && [open.url.absoluteString isEqualToString:url], "open directly in Spotify");
            check(LMAppMatches(spotify, url).firstObject.openInApp != nil, "Spotify menu recognizes links");
            __block BOOL matched = NO;
            choices[i].search([url stringByAppendingString:@"?si=example"], ^(NSArray<LMEntry *> *rows, NSString *error) {
                matched = !error && rows.count == 1 && rows.firstObject.openInApp && rows.firstObject.run &&
                    [rows.firstObject.url.absoluteString isEqualToString:url];
            });
            check(matched, "Spotify share link resolves locally");
        }
        __block BOOL rejected = NO;
        choices[0].search([@"spotify:artist:" stringByAppendingString:identifier],
                          ^(NSArray<LMEntry *> *rows, NSString *error) { rejected = !rows && error.length; });
        check(rejected, "wrong Spotify item type rejected");
        check(![LMSpotify openItem:@"https://not-open.spotify.com/track/0123456789abcdefghijkl"],
              "unrelated domains cannot dispatch Spotify URIs");

        LMEntry *catalog = [LMEntry new];
        std::vector<LMPage> pages = {{nil, @"chrome", 0}, {chrome, @"google", 1}, {google, @"new music", 0}};
        NSArray *saved = LMSavePages(pages, catalog, commands);
        auto restored = LMRestorePages(saved, catalog, commands, apps);
        check(restored.size() == 3 && [restored[1].scope.bundleID isEqualToString:LMChrome.bundleIdentifier] &&
              restored[1].row == 1 && restored[2].scope == google && [restored[2].text isEqualToString:@"new music"],
              "restore app, command, query and selection");
        check(LMRestorePages(saved, catalog, @[], apps).size() == 2, "missing command returns to app menu");
        LMEntry *login = LMAppMatches(spotify, @"connect").firstObject;
        pages = {{nil, @"spotify", 0}, {spotify, @"connect", 0}, {login, @"private sign-in input", 0}};
        check(LMSavePages(pages, catalog, commands).count == 2, "sign-in input is never saved");
        pages = {{nil, @"https://example.org/?private=1", 0}, {[LMEntry new], @"temporary results", 0}};
        NSArray *redacted = LMSavePages(pages, catalog, commands);
        check(redacted.count == 1 && [redacted[0][@"text"] isEqualToString:@"https://example.org/"],
              "restore the URL without parameters or temporary results");
        pages = {{nil, @"g https://example.org/path?private=1", 0}};
        check([LMSavePages(pages, catalog, commands).firstObject[@"text"] isEqualToString:@"g https://example.org/path"],
              "inline URL parameters aren't saved");
        checkKeychainRecovery(artist.boundCommand);
        std::puts("Extension checks passed");
    }
    return 0;
}
