#import "spotify_store.h"

static NSDictionary *tokenQuery() {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"local.lumen.launcher.spotify",
             (__bridge id)kSecAttrAccount: @"refresh"};
}

NSString *LMReadSpotifyRefresh(OSStatus *status) {
    NSMutableDictionary *query = [tokenQuery() mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = nullptr;
    *status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (*status != errSecSuccess) return nil;
    id data = CFBridgingRelease(result);
    NSString *token = [data isKindOfClass:NSData.class] ?
        [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (!token.length) *status = errSecDecode;
    return token;
}

OSStatus LMSaveSpotifyRefresh(NSString *token) {
    NSDictionary *data = @{(__bridge id)kSecValueData: [token dataUsingEncoding:NSUTF8StringEncoding]};
    NSMutableDictionary *query = [tokenQuery() mutableCopy];
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)data);
    if (status != errSecItemNotFound) return status;
    [query addEntriesFromDictionary:data];
    return SecItemAdd((__bridge CFDictionaryRef)query, nullptr);
}

OSStatus LMDeleteSpotifyRefresh() {
    return SecItemDelete((__bridge CFDictionaryRef)tokenQuery());
}
