#import "extensions/commands.h"
#import <AuthenticationServices/AuthenticationServices.h>
#import <CommonCrypto/CommonDigest.h>
#import "spotify_store.h"

static NSString *const clientKey = @"LumenSpotifyClientID";
static NSString *const redirect = @"lumen-spotify://callback";
static NSString *const connectMessage = @"Use Connect Spotify to authorize playback.";

static NSString *clientID() {
    return [NSUserDefaults.standardUserDefaults stringForKey:clientKey];
}

static NSString *base64url(NSData *data) {
    NSString *value = [data base64EncodedStringWithOptions:0];
    value = [value stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    value = [value stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [value stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

static NSString *form(NSDictionary<NSString *, NSString *> *values) {
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *key in values)
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", key, LMEncode(values[key])]];
    return [pairs componentsJoinedByString:@"&"];
}

static NSString *keychainMessage(NSString *operation, OSStatus status) {
    NSString *reason;
    switch (status) {
        case errSecUserCanceled: reason = @"Permission cancelled. Retry when ready."; break;
        case errSecAuthFailed: reason = @"Access denied. Retry and approve Lumen, or reconnect."; break;
        case errSecInteractionNotAllowed:
        case errSecNotAvailable: reason = @"Unlock your login keychain and retry."; break;
        case errSecItemNotFound:
        case errSecDecode: reason = @"No usable Spotify login. Reconnect Spotify."; break;
        default: reason = CFBridgingRelease(SecCopyErrorMessageString(status, nullptr)) ?: @"Access unavailable.";
    }
    return [NSString stringWithFormat:@"Keychain %@ (%d): %@", operation, (int)status, reason];
}

typedef void (^SpotifyResponse)(NSDictionary *json, NSString *error);

@interface LMSpotifyClient : NSObject <ASWebAuthenticationPresentationContextProviding> {
    ASWebAuthenticationSession *_login;
    NSURLSession *_network;
    dispatch_queue_t _keychain;
    NSString *_access;
    NSDate *_expires;
    NSMutableArray<LMCompletion> *_waiting;
}
@property(copy) NSString *keychainIssue;
- (void)connect:(NSString *)client done:(LMCompletion)done;
- (void)disconnect:(LMCompletion)done;
- (void)send:(NSURLRequest *)request retry:(BOOL)retry done:(SpotifyResponse)done;
@end

@implementation LMSpotifyClient
- (instancetype)init {
    if ((self = [super init])) {
        _keychain = dispatch_queue_create("local.lumen.spotify.keychain", DISPATCH_QUEUE_SERIAL);
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.URLCache = nil;
        config.timeoutIntervalForRequest = 15;
        _network = [NSURLSession sessionWithConfiguration:config];
    }
    return self;
}

- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:(ASWebAuthenticationSession *)session {
    return NSApp.keyWindow;
}

- (void)exchange:(NSDictionary *)fields done:(LMCompletion)done {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://accounts.spotify.com/api/token"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [form(fields) dataUsingEncoding:NSUTF8StringEncoding];
    [[_network dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) { done(error.localizedDescription); return; }
            BOOL refresh = fields[@"refresh_token"] != nil;
            if (refresh && ![clientID() isEqualToString:fields[@"client_id"]]) { done(connectMessage); return; }
            id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr] : nil;
            if (((NSHTTPURLResponse *)response).statusCode != 200 || ![json isKindOfClass:NSDictionary.class] ||
                ![json[@"access_token"] isKindOfClass:NSString.class] || ![json[@"access_token"] length] ||
                ![json[@"expires_in"] isKindOfClass:NSNumber.class] || [json[@"expires_in"] doubleValue] <= 30) {
                done(@"Spotify authorization failed. Check your client ID and reconnect.");
                return;
            }
            NSString *replacement = json[@"refresh_token"];
            if ((!refresh || replacement) && (![replacement isKindOfClass:NSString.class] || !replacement.length)) {
                done(@"Spotify did not return a valid refresh token. Reconnect Spotify.");
                return;
            }
            NSDate *expires = [NSDate dateWithTimeIntervalSinceNow:[json[@"expires_in"] doubleValue]];
            dispatch_async(self->_keychain, ^{
                OSStatus status = replacement ? LMSaveSpotifyRefresh(replacement) : errSecSuccess;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (status != errSecSuccess) {
                        self.keychainIssue = keychainMessage(@"save", status);
                        done(self.keychainIssue);
                        return;
                    }
                    [NSUserDefaults.standardUserDefaults setObject:fields[@"client_id"] forKey:clientKey];
                    self.keychainIssue = nil;
                    self->_access = json[@"access_token"];
                    self->_expires = expires;
                    done(nil);
                });
            });
        });
    }] resume];
}

- (void)connect:(NSString *)client done:(LMCompletion)done {
    if (_waiting) { done(@"Spotify is refreshing. Wait a moment and try again."); return; }
    client = [client stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!client.length || [client rangeOfString:@"^[a-fA-F0-9]{32}$" options:NSRegularExpressionSearch].location == NSNotFound) {
        done(@"Enter the public client ID from developer.spotify.com/dashboard.");
        return;
    }
    uint8_t bytes[32], digest[CC_SHA256_DIGEST_LENGTH];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) {
        done(@"Could not initialize Spotify authorization.");
        return;
    }
    NSString *verifier = base64url([NSData dataWithBytes:bytes length:sizeof(bytes)]);
    CC_SHA256(verifier.UTF8String, (CC_LONG)verifier.length, digest);
    NSString *challenge = base64url([NSData dataWithBytes:digest length:sizeof(digest)]);
    NSString *state = NSUUID.UUID.UUIDString;
    NSString *params = form(@{@"client_id": client, @"response_type": @"code", @"redirect_uri": redirect,
                              @"scope": @"user-modify-playback-state", @"state": state,
                              @"code_challenge_method": @"S256", @"code_challenge": challenge});
    NSURL *url = [NSURL URLWithString:[@"https://accounts.spotify.com/authorize?" stringByAppendingString:params]];
    _login = [[ASWebAuthenticationSession alloc] initWithURL:url callbackURLScheme:@"lumen-spotify"
        completionHandler:^(NSURL *callback, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_login = nil;
                if (!callback || error) { done(error.localizedDescription ?: @"Spotify sign-in was cancelled."); return; }
                NSURLComponents *parts = [NSURLComponents componentsWithURL:callback resolvingAgainstBaseURL:NO];
                NSMutableDictionary *values = [NSMutableDictionary dictionary];
                for (NSURLQueryItem *item in parts.queryItems) values[item.name] = item.value;
                if (![parts.scheme isEqualToString:@"lumen-spotify"] || ![parts.host isEqualToString:@"callback"] ||
                    ![state isEqualToString:values[@"state"]] || ![values[@"code"] length]) {
                    done(@"Spotify did not authorize this request.");
                    return;
                }
                [self exchange:@{@"grant_type": @"authorization_code", @"code": values[@"code"],
                                 @"client_id": client, @"code_verifier": verifier, @"redirect_uri": redirect}
                           done:done];
            });
        }];
    _login.presentationContextProvider = self;
    if (![_login start]) {
        _login = nil;
        done(@"Could not start Spotify sign-in.");
    }
}

- (void)disconnect:(LMCompletion)done {
    if (_waiting) { done(@"Spotify is refreshing. Wait a moment and try again."); return; }
    dispatch_async(_keychain, ^{
        OSStatus status = LMDeleteSpotifyRefresh();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (status != errSecSuccess && status != errSecItemNotFound) {
                done(keychainMessage(@"remove", status));
                return;
            }
            [NSUserDefaults.standardUserDefaults removeObjectForKey:clientKey];
            self->_access = nil;
            self->_expires = nil;
            self.keychainIssue = nil;
            done(nil);
        });
    });
}

- (void)finishRefresh:(NSString *)error {
    NSArray *pending = _waiting;
    _waiting = nil;
    for (LMCompletion callback in pending) callback(error);
}

- (void)refresh:(LMCompletion)done {
    if (_waiting) { [_waiting addObject:[done copy]]; return; }
    NSString *client = clientID();
    if (!client) { done(connectMessage); return; }
    if (_keychainIssue) { done(_keychainIssue); return; }
    // Coalesce requests before the OS can show a Keychain permission prompt.
    _waiting = [NSMutableArray arrayWithObject:[done copy]];
    dispatch_async(_keychain, ^{
        OSStatus status;
        NSString *token = LMReadSpotifyRefresh(&status);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![clientID() isEqualToString:client]) { [self finishRefresh:connectMessage]; return; }
            if (status != errSecSuccess) {
                self.keychainIssue = keychainMessage(@"read", status);
                [self finishRefresh:self.keychainIssue];
                return;
            }
            [self exchange:@{@"client_id": client, @"grant_type": @"refresh_token", @"refresh_token": token}
                       done:^(NSString *error) { [self finishRefresh:error]; }];
        });
    });
}

- (void)send:(NSURLRequest *)request retry:(BOOL)retry done:(SpotifyResponse)done {
    if (!_access || _expires.timeIntervalSinceNow < 30) {
        [self refresh:^(NSString *error) {
            if (error) done(nil, error);
            else [self send:request retry:retry done:done];
        }];
        return;
    }
    NSMutableURLRequest *authorized = [request mutableCopy];
    [authorized setValue:[@"Bearer " stringByAppendingString:_access] forHTTPHeaderField:@"Authorization"];
    [[_network dataTaskWithRequest:authorized completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) { done(nil, error.localizedDescription); return; }
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
            if (status == 401 && retry) {
                self->_access = nil;
                [self send:request retry:NO done:done];
            } else if (status == 401) done(nil, connectMessage);
            else if (status == 403) done(nil, @"Check Spotify Premium and access to your Spotify app.");
            else if (status == 429) done(nil, @"Spotify request limit reached. Try again later.");
            else if (status == 204) done(@{}, nil);
            else if (status == 200 || status == 404) {
                id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr] : nil;
                NSDictionary *body = [json isKindOfClass:NSDictionary.class] ? json : nil;
                if (status == 404) done(body, @"Spotify could not find this item or player.");
                else if (body) done(body, nil);
                else done(nil, @"Invalid response from Spotify.");
            } else done(nil, [NSString stringWithFormat:@"Spotify request failed (%ld).", (long)status]);
        });
    }] resume];
}
@end

static NSString *spotifyID(NSString *input, NSString *type) {
    NSString *prefix = [NSString stringWithFormat:@"spotify:%@:", type];
    NSString *identifier;
    if ([input hasPrefix:prefix]) {
        identifier = [input substringFromIndex:prefix.length];
    } else {
        NSURL *link = [NSURL URLWithString:input];
        if (![link.scheme.lowercaseString isEqualToString:@"https"] ||
            ![link.host.lowercaseString isEqualToString:@"open.spotify.com"] || link.user || link.password) return nil;
        NSArray *parts = link.pathComponents;
        NSUInteger first = parts.count > 1 && [parts[1] hasPrefix:@"intl-"] ? 2 : 1;
        if (parts.count != first + 2 || ![parts[first] isEqualToString:type]) return nil;
        identifier = parts.lastObject;
    }
    return [identifier rangeOfString:@"^[A-Za-z0-9]{22}$" options:NSRegularExpressionSearch].location == NSNotFound
        ? nil : identifier;
}

static LMAction openInSpotify(NSString *uri) {
    NSURL *link = [NSURL URLWithString:uri];
    return ^(NSString *input, LMCompletion done) {
        LMOpenURL(link, LMSpotify.bundleIdentifier, @"Spotify", done);
    };
}

static void playOnMac(NSString *uri, LMCompletion done) {
    if (![NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:LMSpotify.bundleIdentifier]) {
        done(@"No active player. Install Spotify for Mac or use another Spotify Connect device.");
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *warning = nil;
        LMAutomate(@"spotify", @[uri], &warning);
        done(warning);
    });
}

static void playURI(LMSpotifyClient *client, NSString *uri, LMCompletion done) {
    if (!clientID()) { playOnMac(uri, done); return; }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.spotify.com/v1/me/player/play"]];
    request.HTTPMethod = @"PUT";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSDictionary *body = [uri hasPrefix:@"spotify:track:"] ? @{@"uris": @[uri]} : @{@"context_uri": uri};
    NSError *error = nil;
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:&error];
    if (error) { done(error.localizedDescription); return; }
    [client send:request retry:YES done:^(NSDictionary *json, NSString *error) {
        // A newly launched client may be available but not active in Spotify Connect.
        if (error && [LMSpotify noActiveDevice:json]) playOnMac(uri, done);
        else done(error);
    }];
}

static LMEntry *playable(LMSpotifyClient *client, NSString *type, NSString *identifier,
                         NSString *title, NSString *detail) {
    NSString *uri = [NSString stringWithFormat:@"spotify:%@:%@", type, identifier];
    BOOL song = [type isEqualToString:@"track"];
    LMEntry *entry = [LMEntry title:title detail:detail kind:song ? @"Song" : type.capitalizedString
                              symbol:song ? @"music.note" : ([type isEqualToString:@"artist"] ? @"person" : @"music.note.list")];
    entry.actionTitle = @"Play";
    entry.url = [NSURL URLWithString:[NSString stringWithFormat:@"https://open.spotify.com/%@/%@", type, identifier]];
    entry.openInApp = openInSpotify(uri);
    entry.run = ^(NSString *input, LMCompletion done) {
        NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
        NSURL *app = [workspace URLForApplicationWithBundleIdentifier:LMSpotify.bundleIdentifier];
        if (!app || [NSRunningApplication runningApplicationsWithBundleIdentifier:LMSpotify.bundleIdentifier].count) {
            playURI(client, uri, done);
            return;
        }
        NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
        config.createsNewApplicationInstance = NO;
        config.activates = YES;
        [workspace openApplicationAtURL:app configuration:config
            completionHandler:^(NSRunningApplication *running, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!running || error) { done(error.localizedDescription ?: @"Could not launch Spotify."); return; }
                    playURI(client, uri, done);
                });
            }];
    };
    return entry;
}

static LMEntry *spotifySearchLink(NSString *type, NSString *query) {
    NSString *encoded = LMEncode(query);
    BOOL installed = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:LMSpotify.bundleIdentifier] != nil;
    LMEntry *entry = [LMEntry title:[NSString stringWithFormat:@"Search Spotify for \u201c%@\u201d", query]
                             detail:installed ? @"Spotify desktop app" : @"Spotify Web Player"
                               kind:@"Search" symbol:@"music.note"];
    NSString *suffix = type.length ? [NSString stringWithFormat:@"/%@s", type] : @"";
    entry.url = [NSURL URLWithString:[NSString stringWithFormat:@"https://open.spotify.com/search/%@%@", encoded, suffix]];
    entry.actionTitle = installed ? @"Open in Spotify" : @"Open Web Player";
    if (installed) entry.openInApp = openInSpotify([@"spotify:search:" stringByAppendingString:encoded]);
    return entry;
}

static LMEntry *reconnectCommand(LMSpotifyClient *client) {
    LMEntry *entry = [LMEntry title:@"Reconnect Spotify" detail:@"Sign in again with the saved client ID"
                               kind:@"Command" symbol:@"person.crop.circle"];
    entry.actionTitle = @"Sign In";
    entry.run = ^(NSString *input, LMCompletion done) {
        NSString *saved = clientID();
        if (!saved.length) { done(connectMessage); return; }
        [client connect:saved done:done];
    };
    return entry;
}

static void searchSpotify(LMSpotifyClient *client, NSString *type, NSString *query, LMEntry *connect, LMMatches done) {
    NSString *identifier = spotifyID(query, type);
    if (identifier) {
        done(@[playable(client, type, identifier, @"Play Spotify link", query)], nil);
        return;
    }
    if ([query containsString:@"://"] || [query hasPrefix:@"spotify:"]) {
        done(nil, @"Paste a Spotify link matching the selected item type.");
        return;
    }
    if (!clientID()) {
        done(@[spotifySearchLink(type, query), connect], nil);
        return;
    }
    NSString *params = form(@{@"type": type, @"q": query, @"limit": @"8"});
    NSURL *url = [NSURL URLWithString:[@"https://api.spotify.com/v1/search?" stringByAppendingString:params]];
    [client send:[NSURLRequest requestWithURL:url] retry:YES done:^(NSDictionary *json, NSString *error) {
        if ([error isEqualToString:client.keychainIssue]) {
            LMEntry *retry = [LMEntry title:@"Retry Keychain" detail:@"Retry this Spotify search after allowing access"
                                      kind:@"Command" symbol:@"key"];
            retry.actionTitle = @"Retry";
            retry.argument = query;
            retry.search = ^(NSString *input, LMMatches finish) {
                client.keychainIssue = nil;
                searchSpotify(client, type, input, connect, finish);
            };
            done(@[spotifySearchLink(type, query), retry, reconnectCommand(client)], error);
            return;
        }
        if (error) { done(nil, error); return; }
        id group = json[[type stringByAppendingString:@"s"]];
        if (![group isKindOfClass:NSDictionary.class] || ![group[@"items"] isKindOfClass:NSArray.class]) {
            done(nil, @"Spotify returned an unexpected list.");
            return;
        }
        NSMutableArray *items = [NSMutableArray array];
        for (NSDictionary *match in group[@"items"]) {
            if (![match isKindOfClass:NSDictionary.class] || ![match[@"name"] isKindOfClass:NSString.class] ||
                ![match[@"uri"] isKindOfClass:NSString.class]) continue;
            NSString *key = spotifyID(match[@"uri"], type);
            if (!key) continue;
            NSString *detail = @"Spotify";
            if ([match[@"artists"] isKindOfClass:NSArray.class]) {
                NSMutableArray *artists = [NSMutableArray array];
                for (id artist in match[@"artists"])
                    if ([artist isKindOfClass:NSDictionary.class] && [artist[@"name"] isKindOfClass:NSString.class])
                        [artists addObject:artist[@"name"]];
                if (artists.count) detail = [artists componentsJoinedByString:@", "];
            } else if ([match[@"owner"] isKindOfClass:NSDictionary.class] &&
                       [match[@"owner"][@"display_name"] isKindOfClass:NSString.class]) {
                detail = match[@"owner"][@"display_name"];
            }
            [items addObject:playable(client, type, key, match[@"name"], detail)];
        }
        done(items, nil);
    }];
}

@implementation LMSpotify
+ (NSString *)bundleIdentifier { return @"com.spotify.client"; }

+ (BOOL)noActiveDevice:(NSDictionary *)response {
    NSDictionary *error = response[@"error"];
    if (![error isKindOfClass:NSDictionary.class]) return NO;
    if ([error[@"reason"] isEqual:@"NO_ACTIVE_DEVICE"]) return YES;
    NSString *message = error[@"message"];
    return [message isKindOfClass:NSString.class] && [message localizedCaseInsensitiveContainsString:@"no active device"];
}

+ (LMEntry *)openItem:(NSString *)input {
    if (![input hasPrefix:@"spotify:"] && ![input.lowercaseString containsString:@"open.spotify.com/"]) return nil;
    if ([input hasPrefix:@"open.spotify.com/"]) input = [@"https://" stringByAppendingString:input];
    for (NSString *type in @[@"track", @"playlist", @"artist"]) {
        NSString *identifier = spotifyID(input, type);
        if (!identifier) continue;
        NSString *uri = [NSString stringWithFormat:@"spotify:%@:%@", type, identifier];
        LMEntry *entry = [LMEntry title:@"Open in Spotify" detail:uri kind:@"Spotify" symbol:@"music.note"];
        entry.url = [NSURL URLWithString:[NSString stringWithFormat:@"https://open.spotify.com/%@/%@", type, identifier]];
        entry.iconURL = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:self.bundleIdentifier];
        entry.openInApp = openInSpotify(uri);
        entry.actionTitle = @"Open in Spotify";
        return entry;
    }
    return nil;
}

+ (LMEntry *)searchItem:(NSString *)query {
    return spotifySearchLink(nil, query);
}

+ (NSArray<LMEntry *> *)commands {
    static LMSpotifyClient *client;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ client = [LMSpotifyClient new]; });
    LMEntry *connect = [LMEntry title:@"Connect Spotify" detail:@"Spotify" kind:@"Command" symbol:@"person.crop.circle"];
    connect.prompt = @"Spotify Developer client ID (not the secret)";
    connect.privateInput = YES;
    connect.actionTitle = @"Connect";
    connect.run = ^(NSString *input, LMCompletion done) { [client connect:input done:done]; };
    NSMutableArray *entries = [NSMutableArray array];
    for (NSArray *spec in @[@[@"track", @"Song", @"music.note"], @[@"playlist", @"Playlist", @"music.note.list"],
                             @[@"artist", @"Artist", @"person"]]) {
        NSString *type = spec[0], *name = spec[1];
        LMEntry *entry = [LMEntry title:[@"Play " stringByAppendingString:name] detail:@"Spotify" kind:@"Command" symbol:spec[2]];
        entry.keywords = type;
        if ([type isEqualToString:@"artist"]) entry.alias = @"sp";
        entry.prompt = [NSString stringWithFormat:@"%@ name, Spotify link or URI", name];
        entry.actionTitle = @"Find";
        entry.search = ^(NSString *query, LMMatches done) { searchSpotify(client, type, query, connect, done); };
        [entries addObject:entry];
    }
    [entries addObject:connect];
    if (clientID().length) [entries addObject:reconnectCommand(client)];
    LMEntry *disconnect = [LMEntry title:@"Disconnect Spotify" detail:@"Spotify" kind:@"Command" symbol:@"person.crop.circle.badge.minus"];
    disconnect.run = ^(NSString *input, LMCompletion done) { [client disconnect:done]; };
    [entries addObject:disconnect];
    return entries;
}
@end
