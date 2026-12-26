#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <Carbon/Carbon.h>
#import <dispatch/dispatch.h>

// Product state remains in Blood. This shim owns only short-lived OS handles and
// copies data across explicit byte buffers; it never logs selected text or keys.
static AVAudioPlayer *g_player = nil;
static EventHotKeyRef g_hotkey = NULL;
static id g_mouse_monitor = nil;
static volatile int g_triggered = 0;

static int64_t copy_string(NSString *value, uint8_t *out, size_t cap) {
    if (!value || !out || cap == 0) return 0;
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return 0;
    size_t n = MIN((size_t)[data length], cap);
    memcpy(out, [data bytes], n);
    return (int64_t)n;
}

static int64_t copy_data(NSData *data, uint8_t *out, size_t cap) {
    if (!data || !out || cap == 0) return 0;
    size_t n = MIN((size_t)[data length], cap);
    memcpy(out, [data bytes], n);
    return (int64_t)n;
}

int64_t bekhoon_permission(void) {
    NSDictionary *options = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @NO};
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options) ? 1 : 0;
}

void bekhoon_open_privacy_settings(void) {
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

static BOOL secure_element(AXUIElementRef element) {
    if (!element) return YES;
    CFTypeRef subrole = NULL;
    AXUIElementCopyAttributeValue(element, kAXSubroleAttribute, &subrole);
    BOOL secure = NO;
    if (subrole && CFGetTypeID(subrole) == CFStringGetTypeID()) {
        secure = CFStringCompare((CFStringRef)subrole, CFSTR("AXSecureTextField"), 0) == kCFCompareEqualTo;
    }
    if (subrole) CFRelease(subrole);
    return secure;
}

static AXUIElementRef focused_element(void) {
    AXUIElementRef system = AXUIElementCreateSystemWide();
    if (!system) return NULL;
    AXUIElementRef focused = NULL;
    AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute, (CFTypeRef *)&focused);
    CFRelease(system);
    return focused;
}

int64_t bekhoon_selected_text(uint8_t *out, size_t cap) {
    AXUIElementRef focused = focused_element();
    if (!focused) return 0;
    if (secure_element(focused)) {
        CFRelease(focused);
        return 0;
    }
    CFTypeRef selected = NULL;
    AXError error = AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute, &selected);
    CFRelease(focused);
    if (error != kAXErrorSuccess || !selected || CFGetTypeID(selected) != CFStringGetTypeID()) {
        if (selected) CFRelease(selected);
        return 0;
    }
    NSString *value = [(__bridge NSString *)selected copy];
    CFRelease(selected);
    return copy_string(value, out, cap);
}

static void collect_accessible_text(AXUIElementRef element, NSMutableString *result, int depth) {
    if (!element || depth > 64) return;
    CFTypeRef role = NULL;
    AXUIElementCopyAttributeValue(element, kAXRoleAttribute, &role);
    BOOL skip = NO;
    if (role && CFGetTypeID(role) == CFStringGetTypeID()) {
        CFStringRef r = (CFStringRef)role;
        skip = CFStringCompare(r, CFSTR("AXMenu"), 0) == kCFCompareEqualTo ||
               CFStringCompare(r, CFSTR("AXMenuBar"), 0) == kCFCompareEqualTo ||
               CFStringCompare(r, CFSTR("AXToolbar"), 0) == kCFCompareEqualTo;
    }
    if (role) CFRelease(role);
    if (skip) return;

    CFTypeRef value = NULL;
    AXUIElementCopyAttributeValue(element, kAXValueAttribute, &value);
    if (value && CFGetTypeID(value) == CFStringGetTypeID()) {
        NSString *text = (__bridge NSString *)value;
        if ([text length] > 0) {
            [result appendString:text];
            [result appendString:@"\n"];
        }
    }
    if (value) CFRelease(value);

    CFTypeRef children = NULL;
    AXUIElementCopyAttributeValue(element, kAXChildrenAttribute, &children);
    if (children && CFGetTypeID(children) == CFArrayGetTypeID()) {
        CFArrayRef array = (CFArrayRef)children;
        for (CFIndex i = 0; i < CFArrayGetCount(array); i++) {
            AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(array, i);
            collect_accessible_text(child, result, depth + 1);
        }
    }
    if (children) CFRelease(children);
}

int64_t bekhoon_document_text(uint8_t *out, size_t cap) {
    AXUIElementRef focused = focused_element();
    if (!focused || secure_element(focused)) {
        if (focused) CFRelease(focused);
        return 0;
    }
    NSMutableString *result = [NSMutableString stringWithCapacity:4096];
    collect_accessible_text(focused, result, 0);
    CFRelease(focused);
    return copy_string(result, out, cap);
}

static NSString *string_from_bytes(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0) return @"";
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static int64_t request_url(NSString *method, NSString *path, NSString *key, NSData *body, uint8_t *out, size_t cap) {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://openrouter.ai/api/v1%@", path]];
    if (!url) return -400;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    request.timeoutInterval = 30.0;
    if ([key length] > 0) [request setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = body;

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *response = nil;
    __block NSInteger status = -1;
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *raw, NSError *error) {
        if (error) status = -1;
        else status = [(NSHTTPURLResponse *)raw statusCode];
        response = [data copy];
        dispatch_semaphore_signal(done);
    }];
    [task resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    int64_t copied = 0;
    if (status >= 200 && status < 300) copied = copy_data(response, out, cap);
    [session invalidateAndCancel];
    if (status < 0) return -1;
    if (status < 200 || status >= 300) return -status;
    return copied;
}

int64_t bekhoon_fetch_json(const uint8_t *path, size_t path_len, const uint8_t *key, size_t key_len, uint8_t *out, size_t cap) {
    return request_url(@"GET", string_from_bytes(path, path_len), string_from_bytes(key, key_len), nil, out, cap);
}

int64_t bekhoon_synthesize(const uint8_t *body, size_t body_len, const uint8_t *key, size_t key_len, uint8_t *out, size_t cap) {
    NSData *json = [NSData dataWithBytes:body length:body_len];
    return request_url(@"POST", @"/audio/speech", string_from_bytes(key, key_len), json, out, cap);
}

int64_t bekhoon_play_audio(const uint8_t *audio, size_t audio_len, const uint8_t *format, size_t format_len) {
    if (!audio || audio_len == 0) return 0;
    NSData *data = [NSData dataWithBytes:audio length:audio_len];
    NSError *error = nil;
    g_player = [[AVAudioPlayer alloc] initWithData:data error:&error];
    if (!g_player || error) { g_player = nil; return 0; }
    [g_player prepareToPlay];
    return [g_player play] ? 1 : 0;
}

int64_t bekhoon_audio_playing(void) {
    return (g_player && [g_player isPlaying]) ? 1 : 0;
}

void bekhoon_stop_audio(void) {
    [g_player stop];
    g_player = nil;
}
void bekhoon_wait_audio(void) {
    while (g_player && [g_player isPlaying]) {
        if (g_triggered != 0) {
            [g_player stop];
            g_player = nil;
            return;
        }
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:0.05];
        [[NSRunLoop currentRunLoop] runUntilDate:until];
    }
}

int64_t bekhoon_read_key(uint8_t *out, size_t cap) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.banihas.bekhoon.openrouter",
        (__bridge id)kSecAttrAccount: @"api-key",
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess || !result) return 0;
    int64_t n = copy_data((__bridge NSData *)result, out, cap);
    CFRelease(result);
    return n;
}

int64_t bekhoon_write_key(const uint8_t *key, size_t key_len) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.banihas.bekhoon.openrouter",
        (__bridge id)kSecAttrAccount: @"api-key"
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
    NSData *data = [NSData dataWithBytes:key length:key_len];
    NSMutableDictionary *item = [query mutableCopy];
    item[(__bridge id)kSecValueData] = data;
    return SecItemAdd((__bridge CFDictionaryRef)item, NULL) == errSecSuccess ? 1 : 0;
}

void bekhoon_clear_key(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.banihas.bekhoon.openrouter",
        (__bridge id)kSecAttrAccount: @"api-key"
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
}
static NSString *preference_key(const uint8_t *key, size_t len) {
    return string_from_bytes(key, len);
}

int64_t bekhoon_get_bool(const uint8_t *key, size_t key_len, int64_t fallback) {
    NSString *name = preference_key(key, key_len);
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:name];
    if (!value) return fallback;
    return [[NSUserDefaults standardUserDefaults] boolForKey:name] ? 1 : 0;
}

void bekhoon_set_bool(const uint8_t *key, size_t key_len, int64_t value) {
    NSString *name = preference_key(key, key_len);
    [[NSUserDefaults standardUserDefaults] setBool:(value != 0) forKey:name];
}

int64_t bekhoon_get_string(const uint8_t *key, size_t key_len, uint8_t *out, size_t cap) {
    NSString *name = preference_key(key, key_len);
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:name];
    return [value isKindOfClass:[NSString class]] ? copy_string((NSString *)value, out, cap) : 0;
}

void bekhoon_set_string(const uint8_t *key, size_t key_len, const uint8_t *value, size_t value_len) {
    NSString *name = preference_key(key, key_len);
    NSString *text = string_from_bytes(value, value_len);
    [[NSUserDefaults standardUserDefaults] setObject:text forKey:name];
}

static void post_hotkey_event(void) {
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
        location:NSMakePoint(0, 0)
        modifierFlags:(NSEventModifierFlagCommand | NSEventModifierFlagOption)
        timestamp:0
        windowNumber:0
        context:nil
        characters:@"r"
        charactersIgnoringModifiers:@"r"
        isARepeat:NO
        keyCode:kVK_ANSI_R];
    if (event) [NSApp sendEvent:event];
}

static void post_tick_event(void) {
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
        location:NSMakePoint(0, 0)
        modifierFlags:0
        timestamp:0
        windowNumber:0
        context:nil
        characters:@""
        charactersIgnoringModifiers:@""
        isARepeat:NO
        keyCode:kVK_F12];
    if (event) [NSApp sendEvent:event];
}

static OSStatus hotkey_handler(EventHandlerCallRef next, EventRef event, void *data) {
    EventHotKeyID id;
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(id), NULL, &id);
    g_triggered = 1;
    dispatch_async(dispatch_get_main_queue(), ^{ post_hotkey_event(); });
    return noErr;
}

int64_t bekhoon_register_monitors(void) {
    if (!g_hotkey) {
        EventHotKeyID id = { .signature = 'BKHN', .id = 1 };
        EventTypeSpec hotkey_type = { kEventClassKeyboard, kEventHotKeyPressed };
        InstallApplicationEventHandler(NewEventHandlerUPP(hotkey_handler), 1, &hotkey_type, NULL, NULL);
        RegisterEventHotKey(kVK_ANSI_R, optionKey | cmdKey, id, GetApplicationEventTarget(), 0, &g_hotkey);
    }
    if (!g_mouse_monitor) {
        NSEventMask mask = NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp;
        g_mouse_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent *event) {
            g_triggered = 2;
            dispatch_async(dispatch_get_main_queue(), ^{ post_tick_event(); });
        }];
    }
    return 1;
}

int64_t bekhoon_poll_trigger(void) {
    int value = g_triggered;
    g_triggered = 0;
    return value;
}
