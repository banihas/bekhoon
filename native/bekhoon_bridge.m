#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <unistd.h>

// Product state remains in Blood. This shim owns only short-lived OS handles and
// copies data across explicit byte buffers; it never logs selected text or keys.
static AVAudioPlayer *g_player = nil;
static id g_mouse_monitor = nil;
static uint64_t g_ui_host = 0;
static CFMachPortRef g_pointer_tap = NULL;
static CFRunLoopSourceRef g_pointer_tap_source = NULL;
static BOOL g_pointer_tap_listen_only = NO;
static id g_pointer_window_observer = nil;
static CGRect g_pointer_window_rect = {{0, 0}, {0, 0}};
static void (*g_original_window_send_event)(id, SEL, NSEvent *) = NULL;
static id g_activate_observer = nil;

extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);
static pid_t g_last_external_pid = 0;
static _Atomic int g_triggered = 0;
static BOOL g_mouse_down = NO;
static BOOL g_up_pending = NO;
static BOOL g_gesture_changed = NO;

static void refresh_gesture_baseline(void);

static NSMutableArray *g_results = nil;
static NSLock *g_results_lock = nil;
static uint64_t g_next_request_id = 1;
static NSURLSession *g_http_session = nil;

static NSString *string_from_bytes(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0) return @"";
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static int64_t copy_string(NSString *value, uint8_t *out, size_t cap) {
    if (!value || !out || cap == 0) return 0;
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return 0;
    size_t n = MIN((size_t)[data length], cap);
    memcpy(out, [data bytes], n);
    return (int64_t)n;
}

static int64_t copy_string_sized(NSString *value, uint8_t *out, size_t cap) {
    if (!value) return 0;
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return 0;
    size_t n = (size_t)[data length];
    if (n == 0) return 0;
    if (!out || n > cap) return -(int64_t)n;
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

static void remember_external_app(NSRunningApplication *app) {
    if (!app) return;
    pid_t pid = app.processIdentifier;
    if (pid > 0 && pid != NSProcessInfo.processInfo.processIdentifier) {
        g_last_external_pid = pid;
    }
}

static void install_workspace_observer(void) {
    if (g_activate_observer) return;
    remember_external_app([NSWorkspace sharedWorkspace].frontmostApplication);
    g_activate_observer = [[NSWorkspace sharedWorkspace].notificationCenter
        addObserverForName:NSWorkspaceDidActivateApplicationNotification
        object:nil
        queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note) {
            remember_external_app(note.userInfo[NSWorkspaceApplicationKey]);
            if (g_mouse_down || g_up_pending) {
                g_gesture_changed = NO;
                refresh_gesture_baseline();
            }
        }];
}

static AXUIElementRef focused_element(void) {
    NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
    pid_t self_pid = NSProcessInfo.processInfo.processIdentifier;
    pid_t front_pid = front ? front.processIdentifier : 0;
    if (front_pid == self_pid) {
        if (g_last_external_pid <= 0) return NULL;
        AXUIElementRef app = AXUIElementCreateApplication(g_last_external_pid);
        if (!app) return NULL;
        AXUIElementRef focused = NULL;
        AXError error = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, (CFTypeRef *)&focused);
        CFRelease(app);
        if (error != kAXErrorSuccess || !focused) {
            if (focused) CFRelease(focused);
            return NULL;
        }
        return focused;
    }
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
    return copy_string_sized(value, out, cap);
}

static NSString *copy_attr_string(AXUIElementRef element, CFStringRef attr) {
    CFTypeRef value = NULL;
    if (!element) return nil;
    if (AXUIElementCopyAttributeValue(element, attr, &value) != kAXErrorSuccess || !value) return nil;
    NSString *result = nil;
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
        result = [(__bridge NSString *)value copy];
    }
    CFRelease(value);
    return result;
}

typedef struct {
    BOOL has_selection;
    pid_t pid;
    BOOL has_range;
    CFRange range;
    NSUInteger text_hash;
    NSUInteger text_length;
} BKSelectionToken;

static BKSelectionToken g_gesture_before;

static BKSelectionToken selection_token(void) {
    BKSelectionToken token;
    memset(&token, 0, sizeof(token));
    AXUIElementRef focused = focused_element();
    if (!focused) return token;
    if (secure_element(focused)) {
        CFRelease(focused);
        return token;
    }
    pid_t pid = 0;
    if (AXUIElementGetPid(focused, &pid) == kAXErrorSuccess) token.pid = pid;
    NSString *selected = copy_attr_string(focused, kAXSelectedTextAttribute);
    CFTypeRef range_value = NULL;
    CFRange range = {0, 0};
    BOOL has_range = NO;
    if (AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute, &range_value) == kAXErrorSuccess &&
        range_value && CFGetTypeID(range_value) == AXValueGetTypeID()) {
        if (AXValueGetValue((AXValueRef)range_value, kAXValueCFRangeType, &range)) {
            has_range = range.location >= 0 && range.length >= 0;
        }
    }
    if (range_value) CFRelease(range_value);
    CFRelease(focused);
    if (!selected) return token;
    token.has_selection = selected.length > 0;
    token.text_hash = selected.hash;
    token.text_length = selected.length;
    token.has_range = has_range;
    token.range = range;
    return token;
}

static BOOL same_selection(BKSelectionToken a, BKSelectionToken b) {
    if (a.has_selection != b.has_selection) return NO;
    if (!a.has_selection) return YES;
    if (a.pid != b.pid || a.text_length != b.text_length || a.text_hash != b.text_hash) return NO;
    if (a.has_range != b.has_range) return NO;
    if (a.has_range && (a.range.location != b.range.location || a.range.length != b.range.length)) return NO;
    return YES;
}

static void refresh_gesture_baseline(void) {
    g_gesture_before = selection_token();
}

static BOOL bool_attr(AXUIElementRef element, CFStringRef attr) {
    CFTypeRef value = NULL;
    if (!element) return NO;
    if (AXUIElementCopyAttributeValue(element, attr, &value) != kAXErrorSuccess || !value) return NO;
    BOOL result = NO;
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        result = CFBooleanGetValue((CFBooleanRef)value) ? YES : NO;
    }
    CFRelease(value);
    return result;
}

static BOOL string_has_code_hint(NSString *value) {
    if (!value) return NO;
    NSString *lower = [value lowercaseString];
    return [lower containsString:@"code"] ||
           [lower containsString:@"highlight"] ||
           [lower containsString:@"monospace"] ||
           [lower containsString:@"language-"] ||
           [lower containsString:@"prettyprint"];
}

static BOOL dom_code_hint(AXUIElementRef element) {
    CFTypeRef value = NULL;
    if (!element) return NO;
    if (AXUIElementCopyAttributeValue(element, CFSTR("AXDOMClassList"), &value) != kAXErrorSuccess || !value) return NO;
    BOOL code = NO;
    CFTypeID type = CFGetTypeID(value);
    if (type == CFStringGetTypeID()) {
        code = string_has_code_hint((__bridge NSString *)value);
    } else if (type == CFArrayGetTypeID()) {
        CFArrayRef array = (CFArrayRef)value;
        CFIndex count = CFArrayGetCount(array);
        for (CFIndex i = 0; i < count; i++) {
            CFTypeRef item = CFArrayGetValueAtIndex(array, i);
            if (item && CFGetTypeID(item) == CFStringGetTypeID() && string_has_code_hint((__bridge NSString *)item)) {
                code = YES;
                break;
            }
        }
    }
    CFRelease(value);
    return code;
}

static BOOL monospaced_font(AXUIElementRef element) {
    CFTypeRef value = NULL;
    if (!element) return NO;
    if (AXUIElementCopyAttributeValue(element, CFSTR("AXFont"), &value) != kAXErrorSuccess || !value) return NO;
    BOOL mono = NO;
    if ([((__bridge id)value) isKindOfClass:[NSFont class]]) {
        NSFont *font = (__bridge NSFont *)value;
        mono = [font isFixedPitch] ? YES : NO;
    }
    CFRelease(value);
    return mono;
}

static BOOL subtree_has_secure(AXUIElementRef element, int depth) {
    if (!element || depth > 64) return NO;
    if (secure_element(element)) return YES;
    CFTypeRef children = NULL;
    BOOL found = NO;
    if (AXUIElementCopyAttributeValue(element, kAXChildrenAttribute, &children) == kAXErrorSuccess &&
        children && CFGetTypeID(children) == CFArrayGetTypeID()) {
        CFArrayRef array = (CFArrayRef)children;
        CFIndex count = CFArrayGetCount(array);
        for (CFIndex i = 0; i < count && !found; i++) {
            AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(array, i);
            if (subtree_has_secure(child, depth + 1)) found = YES;
        }
    }
    if (children) CFRelease(children);
    return found;
}

typedef enum {
    BKR_ROOT = 0,
    BKR_WEBAREA = 1,
    BKR_SCROLLAREA = 2,
    BKR_GROUP = 3,
    BKR_PARAGRAPH = 4,
    BKR_HEADING = 5,
    BKR_STATICTEXT = 6,
    BKR_LINK = 7,
    BKR_TEXTFIELD = 8,
    BKR_TABLE = 9,
    BKR_GRID = 10,
    BKR_ROW = 11,
    BKR_CELL = 12,
    BKR_FOOTER = 13,
    BKR_HEADER = 14,
    BKR_NAVIGATION = 15,
    BKR_SIDEBAR = 16,
    BKR_MENU = 17,
    BKR_TOOLBAR = 18,
    BKR_CODE = 19
} BKRole;

static int32_t role_code(NSString *role, NSString *subrole) {
    if (!role) role = @"";
    if (!subrole) subrole = @"";
    if ([subrole isEqualToString:@"AXLandmarkContentInfo"] || [subrole containsString:@"Footer"]) return BKR_FOOTER;
    if ([subrole isEqualToString:@"AXLandmarkBanner"] || [subrole containsString:@"Header"]) return BKR_HEADER;
    if ([subrole isEqualToString:@"AXLandmarkNavigation"] ||
        [subrole isEqualToString:@"AXLandmarkComplementary"] ||
        [subrole isEqualToString:@"AXLandmarkSearch"] ||
        [subrole containsString:@"Navigation"] ||
        [subrole containsString:@"Sidebar"]) return BKR_NAVIGATION;
    if ([role isEqualToString:@"AXWebArea"]) return BKR_WEBAREA;
    if ([role isEqualToString:@"AXScrollArea"]) return BKR_SCROLLAREA;
    if ([role isEqualToString:@"AXHeading"]) return BKR_HEADING;
    if ([role isEqualToString:@"AXStaticText"]) return BKR_STATICTEXT;
    if ([role isEqualToString:@"AXLink"]) return BKR_LINK;
    if ([role isEqualToString:@"AXTextArea"]) return BKR_PARAGRAPH;
    if ([role isEqualToString:@"AXTextField"] || [role isEqualToString:@"AXComboBox"]) return BKR_TEXTFIELD;
    if ([role isEqualToString:@"AXTable"] || [role isEqualToString:@"AXOutline"] || [role isEqualToString:@"AXBrowser"]) return BKR_TABLE;
    if ([role isEqualToString:@"AXGrid"]) return BKR_GRID;
    if ([role isEqualToString:@"AXRow"]) return BKR_ROW;
    if ([role isEqualToString:@"AXCell"]) return BKR_CELL;
    if ([role isEqualToString:@"AXMenu"] || [role isEqualToString:@"AXMenuItem"] || [role isEqualToString:@"AXMenuBarItem"]) return BKR_MENU;
    if ([role isEqualToString:@"AXToolbar"]) return BKR_TOOLBAR;
    if ([role isEqualToString:@"AXSidebar"]) return BKR_SIDEBAR;
    if (string_has_code_hint(role) || string_has_code_hint(subrole)) return BKR_CODE;
    return BKR_GROUP;
}

typedef struct {
    NSMutableData *records;
    NSMutableString *flat;
    NSMutableData *boundaries;
    NSMutableArray<NSString *> *text_ancestors;
    uint64_t record_count;
    uint64_t flat_len;
    BOOL flat_has_text;
    int64_t root_text_start;
} CollectContext;

static BOOL editable_role(NSString *role) {
    if (!role) return NO;
    return [role isEqualToString:@"AXTextField"] ||
           [role isEqualToString:@"AXTextArea"] ||
           [role isEqualToString:@"AXComboBox"];
}

static uint64_t append_flat(CollectContext *ctx, NSString *text) {
    if (ctx->flat_has_text) {
        if (ctx->boundaries) {
            uint64_t boundary = ctx->flat_len;
            [ctx->boundaries appendBytes:&boundary length:sizeof(boundary)];
        }
        [ctx->flat appendString:@"\n"];
        ctx->flat_len += 1;
    }
    uint64_t start = ctx->flat_len;
    [ctx->flat appendString:text];
    ctx->flat_len += (uint64_t)[text lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    ctx->flat_has_text = YES;
    return start;
}

static uint64_t append_record(CollectContext *ctx, uint64_t parent, int32_t role, uint32_t flags, NSString *text) {
    NSData *text_data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    uint64_t index = ctx->record_count++;
    NSString *header = [NSString stringWithFormat:@"%d %u %llu %llu\n",
        role, flags, (unsigned long long)parent, (unsigned long long)[text_data length]];
    [ctx->records appendData:[header dataUsingEncoding:NSUTF8StringEncoding]];
    [ctx->records appendData:text_data];
    [ctx->records appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
    return index;
}

static BOOL collect_node(AXUIElementRef element, CollectContext *ctx, uint64_t parent_index, int depth, BOOL inherited_hidden, BOOL is_root) {
    if (!element || depth > 64) return NO;
    if (secure_element(element)) return YES;
    NSString *role_str = copy_attr_string(element, kAXRoleAttribute);
    if (role_str && ([role_str isEqualToString:@"AXMenu"] ||
                     [role_str isEqualToString:@"AXMenuBar"] ||
                     [role_str isEqualToString:@"AXToolbar"])) {
        return NO;
    }
    if (!is_root && editable_role(role_str)) return NO;
    NSString *subrole_str = copy_attr_string(element, kAXSubroleAttribute);
    NSString *text = copy_attr_string(element, kAXValueAttribute);
    CFTypeRef children = NULL;
    AXUIElementCopyAttributeValue(element, kAXChildrenAttribute, &children);
    BOOL has_children = children && CFGetTypeID(children) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)children) > 0;
    BOOL secure_descendant = NO;
    if (text.length > 0 && has_children) {
        CFArrayRef array = (CFArrayRef)children;
        CFIndex count = CFArrayGetCount(array);
        for (CFIndex i = 0; i < count && !secure_descendant; i++) {
            AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(array, i);
            if (subtree_has_secure(child, depth + 1)) secure_descendant = YES;
        }
    }
    if (secure_descendant) text = nil;
    int32_t role = role_code(role_str, subrole_str);
    NSString *description = copy_attr_string(element, kAXRoleDescriptionAttribute);
    BOOL code_hint = string_has_code_hint(role_str) ||
                     string_has_code_hint(subrole_str) ||
                     string_has_code_hint(description) ||
                     dom_code_hint(element);
    BOOL mono = monospaced_font(element);
    if (code_hint) role = BKR_CODE;
    BOOL hidden = inherited_hidden || bool_attr(element, kAXHiddenAttribute);
    uint32_t flags = (hidden ? 1u : 0u) | (mono ? 4u : 0u) | (code_hint ? 8u : 0u);
    BOOL text_nonempty = text.length > 0;
    BOOL duplicate_text = NO;
    if (text_nonempty) {
        for (NSString *ancestor in ctx->text_ancestors) {
            if ([ancestor isEqualToString:text]) {
                duplicate_text = YES;
                break;
            }
        }
    }
    BOOL structural = role == BKR_TABLE || role == BKR_GRID || role == BKR_ROW || role == BKR_CELL ||
                      role == BKR_FOOTER || role == BKR_HEADER || role == BKR_NAVIGATION ||
                      role == BKR_SIDEBAR || role == BKR_CODE;
    uint64_t child_parent = parent_index;
    if (text_nonempty && !duplicate_text) {
        uint64_t flat_start = append_flat(ctx, text);
        if (is_root) ctx->root_text_start = (int64_t)flat_start;
        child_parent = append_record(ctx, parent_index, role, flags, text);
    } else if (structural) {
        child_parent = append_record(ctx, parent_index, role, flags, @"");
    }
    if (text_nonempty) [ctx->text_ancestors addObject:text];
    BOOL any_secure = secure_descendant;
    if (has_children) {
        CFArrayRef array = (CFArrayRef)children;
        CFIndex count = CFArrayGetCount(array);
        for (CFIndex i = 0; i < count; i++) {
            AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(array, i);
            if (collect_node(child, ctx, child_parent, depth + 1, hidden, NO)) any_secure = YES;
        }
    }
    if (text_nonempty) [ctx->text_ancestors removeLastObject];
    if (children) CFRelease(children);
    return any_secure;
}

static NSUInteger utf8_length_at(NSString *text, NSUInteger index, NSUInteger *units) {
    unichar ch = [text characterAtIndex:index];
    NSUInteger count = 1;
    NSUInteger bytes = 3;
    if (ch < 0x80) {
        bytes = 1;
    } else if (ch < 0x800) {
        bytes = 2;
    } else if (CFStringIsSurrogateHighCharacter(ch) && index + 1 < text.length &&
               CFStringIsSurrogateLowCharacter([text characterAtIndex:index + 1])) {
        count = 2;
        bytes = 4;
    }
    if (units) *units = count;
    return bytes;
}

static NSString *normalized_text(NSString *text) {
    NSMutableString *out = [NSMutableString string];
    NSCharacterSet *spaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSUInteger i = 0;
    NSUInteger length = text.length;
    while (i < length) {
        unichar ch = [text characterAtIndex:i];
        if ([spaces characterIsMember:ch]) {
            while (i < length && [spaces characterIsMember:[text characterAtIndex:i]]) {
                NSUInteger units = 1;
                utf8_length_at(text, i, &units);
                i += units;
            }
            if (out.length > 0 && i < length) [out appendString:@" "];
            continue;
        }
        NSUInteger units = 1;
        utf8_length_at(text, i, &units);
        [out appendString:[text substringWithRange:NSMakeRange(i, units)]];
        i += units;
    }
    return [out copy];
}

static NSString *normalized_haystack(NSString *text, NSData *boundaries, NSMutableData *flags, NSMutableData *end_offsets) {
    NSMutableString *out = [NSMutableString string];
    NSCharacterSet *spaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    const uint64_t *bounds = boundaries ? (const uint64_t *)boundaries.bytes : NULL;
    NSUInteger bound_count = boundaries ? boundaries.length / sizeof(uint64_t) : 0;
    NSUInteger next_bound = 0;
    NSUInteger i = 0;
    NSUInteger length = text.length;
    uint64_t bytes = 0;
    while (i < length) {
        BOOL is_boundary = next_bound < bound_count && bounds[next_bound] == bytes;
        unichar ch = [text characterAtIndex:i];
        BOOL is_space = !is_boundary && [spaces characterIsMember:ch];
        if (is_boundary || is_space) {
            BOOL has_real_space = NO;
            while (i < length) {
                ch = [text characterAtIndex:i];
                BOOL boundary_here = next_bound < bound_count && bounds[next_bound] == bytes;
                if (boundary_here) {
                    NSUInteger units = 1;
                    bytes += utf8_length_at(text, i, &units);
                    i += units;
                    next_bound += 1;
                } else if ([spaces characterIsMember:ch]) {
                    has_real_space = YES;
                    NSUInteger units = 1;
                    bytes += utf8_length_at(text, i, &units);
                    i += units;
                } else {
                    break;
                }
            }
            if (out.length > 0 && i < length) {
                [out appendString:@" "];
                uint8_t kind = has_real_space ? 1u : 2u;
                [flags appendBytes:&kind length:sizeof(kind)];
                [end_offsets appendBytes:&bytes length:sizeof(bytes)];
            }
            continue;
        }
        NSUInteger units = 1;
        bytes += utf8_length_at(text, i, &units);
        [out appendString:[text substringWithRange:NSMakeRange(i, units)]];
        uint8_t kind = 0u;
        for (NSUInteger k = 0; k < units; k++) {
            [flags appendBytes:&kind length:sizeof(kind)];
            [end_offsets appendBytes:&bytes length:sizeof(bytes)];
        }
        i += units;
    }
    return [out copy];
}

static uint64_t selection_anchor(NSString *selected, NSString *flat, NSData *boundaries) {
    if (!selected || selected.length == 0) return UINT64_MAX;
    NSString *needle = normalized_text(selected);
    if (needle.length == 0) return UINT64_MAX;
    NSMutableData *flags_data = [NSMutableData data];
    NSMutableData *end_data = [NSMutableData data];
    NSString *haystack = normalized_haystack(flat, boundaries, flags_data, end_data);
    if (haystack.length == 0 || needle.length > haystack.length) return UINT64_MAX;
    const uint8_t *flags = (const uint8_t *)flags_data.bytes;
    const uint64_t *end_offsets = (const uint64_t *)end_data.bytes;
    NSUInteger hay_length = haystack.length;
    NSUInteger needle_length = needle.length;
    unichar first = [needle characterAtIndex:0];
    NSCharacterSet *word_chars = [NSCharacterSet alphanumericCharacterSet];
    BOOL found = NO;
    BOOL ambiguous = NO;
    uint64_t best_anchor = UINT64_MAX;
    BOOL word_found = NO;
    BOOL word_ambiguous = NO;
    uint64_t word_anchor = UINT64_MAX;
    for (NSUInteger start = 0; start < hay_length; start++) {
        if (flags[start] != 0 || [haystack characterAtIndex:start] != first) continue;
        NSUInteger h = start;
        NSUInteger n = 0;
        while (n < needle_length && h < hay_length) {
            unichar nc = [needle characterAtIndex:n];
            uint8_t kind = flags[h];
            if (kind == 2u) {
                if (nc == ' ') n += 1;
                h += 1;
            } else if (kind == 1u) {
                if (nc != ' ') break;
                h += 1;
                n += 1;
            } else {
                if ([haystack characterAtIndex:h] != nc) break;
                h += 1;
                n += 1;
            }
        }
        if (n < needle_length) continue;
        uint64_t anchor = end_offsets[h - 1];
        found = YES;
        if (best_anchor == UINT64_MAX) {
            best_anchor = anchor;
        } else if (anchor != best_anchor) {
            ambiguous = YES;
        }
        BOOL left_boundary = start == 0 || ![word_chars characterIsMember:[haystack characterAtIndex:start - 1]];
        BOOL right_boundary = h >= hay_length || ![word_chars characterIsMember:[haystack characterAtIndex:h]];
        if (left_boundary && right_boundary) {
            word_found = YES;
            if (word_anchor == UINT64_MAX) {
                word_anchor = anchor;
            } else if (anchor != word_anchor) {
                word_ambiguous = YES;
            }
        }
    }
    if (word_found) {
        if (word_ambiguous) return UINT64_MAX;
        return word_anchor;
    }
    if (!found || ambiguous) return UINT64_MAX;
    return best_anchor;
}

static uint64_t compute_anchor(AXUIElementRef focused, NSString *root_value, int64_t root_text_start, NSMutableString *flat, NSData *boundaries) {
    if (!focused || flat.length == 0) return UINT64_MAX;
    NSString *selected = copy_attr_string(focused, kAXSelectedTextAttribute);
    CFRange range = {0, 0};
    BOOL has_range = NO;
    CFTypeRef range_value = NULL;
    if (AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute, &range_value) == kAXErrorSuccess &&
        range_value && CFGetTypeID(range_value) == AXValueGetTypeID()) {
        if (AXValueGetValue((AXValueRef)range_value, kAXValueCFRangeType, &range)) {
            has_range = range.location >= 0 && range.length >= 0;
        }
    }
    if (range_value) CFRelease(range_value);
    if (root_value && root_text_start >= 0 && has_range) {
        NSInteger end = range.location + range.length;
        if (end >= 0 && end <= (NSInteger)root_value.length) {
            NSString *prefix = [root_value substringToIndex:(NSUInteger)end];
            NSUInteger bytes = [prefix lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
            return (uint64_t)root_text_start + (uint64_t)bytes;
        }
    }
    return selection_anchor(selected, flat, boundaries);
}

int64_t bekhoon_document_text(uint8_t *out, size_t cap) {
    AXUIElementRef focused = focused_element();
    if (!focused || secure_element(focused)) {
        if (focused) CFRelease(focused);
        return 0;
    }
    CollectContext ctx;
    ctx.records = [NSMutableData data];
    ctx.flat = [NSMutableString string];
    ctx.boundaries = [NSMutableData data];
    ctx.text_ancestors = [NSMutableArray array];
    ctx.record_count = 0;
    ctx.flat_len = 0;
    ctx.flat_has_text = NO;
    ctx.root_text_start = -1;
    collect_node(focused, &ctx, UINT64_MAX, 0, NO, YES);
    NSString *root_value = copy_attr_string(focused, kAXValueAttribute);
    uint64_t anchor = compute_anchor(focused, root_value, ctx.root_text_start, ctx.flat, ctx.boundaries);
    CFRelease(focused);
    NSMutableData *packet = [NSMutableData data];
    NSString *header = [NSString stringWithFormat:@"BKD1 %llu\n", (unsigned long long)anchor];
    [packet appendData:[header dataUsingEncoding:NSUTF8StringEncoding]];
    [packet appendData:ctx.records];
    size_t packet_len = (size_t)[packet length];
    if (packet_len == 0) return 0;
    if (!out || packet_len > cap) return -(int64_t)packet_len;
    return copy_data(packet, out, cap);
}

static void results_init(void) {
    if (!g_results) {
        g_results = [NSMutableArray array];
        g_results_lock = [NSLock new];
    }
}

static void store_result(uint64_t req_id, int64_t kind, int64_t status, NSData *data) {
    results_init();
    NSDictionary *entry = @{
        @"id": @(req_id),
        @"kind": @(kind),
        @"status": @(status),
        @"data": data ?: [NSData data]
    };
    [g_results_lock lock];
    [g_results addObject:entry];
    [g_results_lock unlock];
}

static NSURLSession *http_session(void) {
    if (!g_http_session) {
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 30.0;
        g_http_session = [NSURLSession sessionWithConfiguration:configuration];
    }
    return g_http_session;
}

static NSURLRequest *build_request(NSString *method, NSString *path, NSString *key, NSData *body) {
    if (!path) return nil;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://openrouter.ai/api/v1%@", path]];
    if (!url) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    request.timeoutInterval = 30.0;
    if (key.length > 0) [request setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (body) request.HTTPBody = body;
    return request;
}

static uint64_t start_http_request(NSString *method, NSString *path, NSString *key, NSData *body, uint64_t kind) {
    results_init();
    uint64_t req_id = g_next_request_id++;
    NSURLRequest *request = build_request(method, path, key, body);
    if (!request) {
        store_result(req_id, (int64_t)kind, -400, nil);
        return req_id;
    }
    NSURLSessionDataTask *task = [http_session() dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *raw, NSError *error) {
            int64_t status = -1;
            NSData *payload = nil;
            if (!error && [raw isKindOfClass:[NSHTTPURLResponse class]]) {
                NSInteger code = [(NSHTTPURLResponse *)raw statusCode];
                if (code >= 200 && code < 300) {
                    status = 0;
                    payload = data ? [data copy] : [NSData data];
                } else {
                    status = (int64_t)code;
                }
            }
            store_result(req_id, (int64_t)kind, status, payload);
        }];
    [task resume];
    return req_id;
}

uint64_t bekhoon_fetch_start(const uint8_t *path, size_t path_len, const uint8_t *key, size_t key_len, uint64_t kind) {
    return start_http_request(@"GET", string_from_bytes(path, path_len), string_from_bytes(key, key_len), nil, kind);
}

uint64_t bekhoon_synthesize_start(const uint8_t *body, size_t body_len, const uint8_t *key, size_t key_len, uint64_t kind) {
    NSData *json = [NSData dataWithBytes:body length:body_len];
    return start_http_request(@"POST", @"/audio/speech", string_from_bytes(key, key_len), json, kind);
}

static BOOL trusted_release_url(NSString *url) {
    return [url hasPrefix:@"https://github.com/banihas/bekhoon/releases/download/"] &&
        ![url containsString:@".."] && ![url containsString:@"\\"];
}

static uint64_t start_absolute_request(NSString *url_string, uint64_t kind) {
    results_init();
    uint64_t req_id = g_next_request_id++;
    if (!trusted_release_url(url_string)) {
        store_result(req_id, (int64_t)kind, -400, nil);
        return req_id;
    }
    NSURL *url = [NSURL URLWithString:url_string];
    if (!url || ![url.scheme isEqualToString:@"https"] || ![url.host isEqualToString:@"github.com"]) {
        store_result(req_id, (int64_t)kind, -400, nil);
        return req_id;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 60.0;
    [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Accept"];
    NSURLSessionDataTask *task = [http_session() dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *raw, NSError *error) {
            int64_t status = -1;
            NSData *payload = nil;
            if (!error && [raw isKindOfClass:[NSHTTPURLResponse class]]) {
                NSInteger code = [(NSHTTPURLResponse *)raw statusCode];
                if (code >= 200 && code < 300) {
                    status = 0;
                    payload = data ? [data copy] : [NSData data];
                } else {
                    status = (int64_t)code;
                }
            }
            store_result(req_id, (int64_t)kind, status, payload);
        }];
    [task resume];
    return req_id;
}

uint64_t bekhoon_update_check_start(void) {
    results_init();
    uint64_t req_id = g_next_request_id++;
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/repos/banihas/bekhoon/releases/latest"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 30.0;
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"Bekhoon/0.2.1 (+https://github.com/banihas/bekhoon)" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask *task = [http_session() dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *raw, NSError *error) {
            int64_t status = -1;
            NSData *payload = nil;
            if (!error && [raw isKindOfClass:[NSHTTPURLResponse class]]) {
                NSInteger code = [(NSHTTPURLResponse *)raw statusCode];
                if (code >= 200 && code < 300) {
                    status = 0;
                    payload = data ? [data copy] : [NSData data];
                } else {
                    status = (int64_t)code;
                }
            }
            store_result(req_id, 2, status, payload);
        }];
    [task resume];
    return req_id;
}

uint64_t bekhoon_update_download_start(const uint8_t *url, size_t url_len, uint64_t kind) {
    return start_absolute_request(string_from_bytes(url, url_len), kind);
}

static void install_result(uint64_t request_id, int64_t status, NSString *message) {
    NSData *data = message ? [message dataUsingEncoding:NSUTF8StringEncoding] : [NSData data];
    store_result(request_id, 5, status, data);
}

static BOOL run_ditto(NSString *archive, NSString *destination) {
    NSTask *task = [NSTask new];
    task.launchPath = @"/usr/bin/ditto";
    task.arguments = @[@"-x", @"-k", archive, destination];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    @try {
        [task launch];
        [task waitUntilExit];
    } @catch (__unused NSException *exception) {
        return NO;
    }
    return task.terminationStatus == 0;
}

static void install_update(uint64_t request_id, NSData *archive, NSString *expected_version) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *bundle = [NSBundle mainBundle].bundlePath;
        if (!bundle || ![bundle.pathExtension.lowercaseString isEqualToString:@"app"]) {
            install_result(request_id, -400, @"Bekhoon must run from a .app bundle to install updates.");
            return;
        }
        NSString *parent = [bundle stringByDeletingLastPathComponent];
        if (access(parent.fileSystemRepresentation, W_OK) != 0 || ![fm isWritableFileAtPath:parent]) {
            install_result(request_id, -403, @"The current Bekhoon.app location is not writable.");
            return;
        }
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"Bekhoon-update-%@", [NSUUID UUID].UUIDString]];
        NSString *extract = [root stringByAppendingPathComponent:@"extract"];
        NSString *archive_path = [root stringByAppendingPathComponent:@"Bekhoon.zip"];
        NSError *error = nil;
        if (![fm createDirectoryAtPath:extract withIntermediateDirectories:YES attributes:nil error:&error] ||
            ![archive writeToFile:archive_path options:NSDataWritingAtomic error:&error]) {
            [fm removeItemAtPath:root error:nil];
            install_result(request_id, -500, @"Could not stage the downloaded update.");
            return;
        }
        if (!run_ditto(archive_path, extract)) {
            [fm removeItemAtPath:root error:nil];
            install_result(request_id, -422, @"The update archive could not be extracted.");
            return;
        }
        NSString *candidate = [extract stringByAppendingPathComponent:@"Bekhoon.app"];
        BOOL candidate_is_directory = NO;
        if (![fm fileExistsAtPath:candidate isDirectory:&candidate_is_directory] || !candidate_is_directory) {
            [fm removeItemAtPath:root error:nil];
            install_result(request_id, -422, @"The update archive must contain Bekhoon.app at its root.");
            return;
        }
        NSString *plist_path = [candidate stringByAppendingPathComponent:@"Contents/Info.plist"];
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:plist_path];
        if (![plist[@"CFBundleIdentifier"] isEqualToString:@"com.banihas.bekhoon"] ||
            ![plist[@"CFBundleShortVersionString"] isEqualToString:expected_version]) {
            [fm removeItemAtPath:root error:nil];
            install_result(request_id, -422, @"The downloaded bundle identity or version did not match the release.");
            return;
        }
        NSString *helper = [root stringByAppendingPathComponent:@"install.sh"];
        NSString *script = @"#!/bin/sh\nset -eu\nold=$1\nnew=$2\nroot=$3\npid=$4\nwhile kill -0 \"$pid\" 2>/dev/null; do sleep 0.1; done\nbackup=\"${old}.bekhoon-backup.$$\"\nif ! /bin/mv \"$old\" \"$backup\"; then /bin/rm -rf \"$root\"; exit 1; fi\nif /bin/mv \"$new\" \"$old\"; then /bin/rm -rf \"$backup\" \"$root\"; /usr/bin/open \"$old\"; exit 0; fi\n/bin/rm -rf \"$old\"\n/bin/mv \"$backup\" \"$old\"\n/bin/rm -rf \"$root\"\nexit 1\n";
        if (![script writeToFile:helper atomically:YES encoding:NSUTF8StringEncoding error:&error] ||
            ![fm setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:helper error:&error]) {
            [fm removeItemAtPath:root error:nil];
            install_result(request_id, -500, @"Could not prepare the update installer.");
            return;
        }
        NSTask *task = [NSTask new];
        task.launchPath = @"/bin/sh";
        task.arguments = @[helper, bundle, candidate, root, [NSString stringWithFormat:@"%d", getpid()]];
        task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        task.standardError = [NSFileHandle fileHandleWithNullDevice];
        @try {
            [task launch];
        } @catch (__unused NSException *exception) {
            [fm removeItemAtPath:root error:nil];
            install_result(request_id, -500, @"Could not start the detached update installer.");
            return;
        }
        install_result(request_id, 0, @"Update installer ready.");
    }
}

uint64_t bekhoon_update_install_start(const uint8_t *zip, size_t zip_len, const uint8_t *version, size_t version_len) {
    results_init();
    uint64_t req_id = g_next_request_id++;
    NSData *archive = zip && zip_len > 0 ? [NSData dataWithBytes:zip length:zip_len] : nil;
    NSString *expected = string_from_bytes(version, version_len);
    if (!archive || expected.length == 0) {
        install_result(req_id, -400, @"The verified update archive was empty.");
        return req_id;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        install_update(req_id, archive, expected);
    });
    return req_id;
}

int64_t bekhoon_bundle_version(uint8_t *out, size_t cap) {
    return copy_string([NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"], out, cap);
}

int64_t bekhoon_update_last_check(void) {
    return (int64_t)[[NSUserDefaults standardUserDefaults] doubleForKey:@"updates.lastCheck"];
}

void bekhoon_update_set_last_check(void) {
    [[NSUserDefaults standardUserDefaults] setDouble:[[NSDate date] timeIntervalSince1970] forKey:@"updates.lastCheck"];
}

int64_t bekhoon_update_now(void) {
    return (int64_t)[[NSDate date] timeIntervalSince1970];
}

void bekhoon_open_release_url(const uint8_t *url, size_t url_len) {
    NSString *value = string_from_bytes(url, url_len);
    if ([value hasPrefix:@"https://github.com/banihas/bekhoon/releases/"]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:value]];
    }
}

void bekhoon_terminate(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSApplication sharedApplication] terminate:nil];
    });
}

int64_t bekhoon_peek_result(int64_t *meta, size_t meta_len) {
    if (!meta || meta_len < 4) return 0;
    results_init();
    BOOL has = NO;
    [g_results_lock lock];
    if (g_results.count > 0) {
        NSDictionary *entry = g_results[0];
        meta[0] = [entry[@"id"] longLongValue];
        meta[1] = [entry[@"kind"] longLongValue];
        meta[2] = [entry[@"status"] longLongValue];
        meta[3] = (int64_t)[(NSData *)entry[@"data"] length];
        has = YES;
    }
    [g_results_lock unlock];
    return has ? 1 : 0;
}

int64_t bekhoon_take_result(uint8_t *out, size_t cap) {
    results_init();
    NSData *data = nil;
    [g_results_lock lock];
    if (g_results.count > 0) {
        NSDictionary *entry = g_results[0];
        data = entry[@"data"];
        [g_results removeObjectAtIndex:0];
    }
    [g_results_lock unlock];
    return copy_data(data, out, cap);
}

void bekhoon_drop_result(void) {
    results_init();
    [g_results_lock lock];
    if (g_results.count > 0) [g_results removeObjectAtIndex:0];
    [g_results_lock unlock];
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
    if (!key || key_len == 0) return 0;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.banihas.bekhoon.openrouter",
        (__bridge id)kSecAttrAccount: @"api-key"
    };
    NSData *data = [NSData dataWithBytes:key length:key_len];
    NSDictionary *attributes = @{(__bridge id)kSecValueData: data};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attributes);
    if (status == errSecItemNotFound) {
        NSMutableDictionary *item = [query mutableCopy];
        item[(__bridge id)kSecValueData] = data;
        status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
    }
    return status == errSecSuccess ? 1 : 0;
}

int64_t bekhoon_clear_key(void) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.banihas.bekhoon.openrouter",
        (__bridge id)kSecAttrAccount: @"api-key"
    };
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
    return (status == errSecSuccess || status == errSecItemNotFound) ? 1 : 0;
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

static uint32_t pointer_mods(NSEventModifierFlags flags) {
    uint32_t mods = 0;
    if (flags & NSEventModifierFlagCommand) mods |= 1u;
    if (flags & NSEventModifierFlagShift) mods |= 2u;
    if (flags & NSEventModifierFlagOption) mods |= 4u;
    if (flags & NSEventModifierFlagControl) mods |= 8u;
    return mods;
}

static NSView *pointer_view(NSWindow *window) {
    if (!window || !window.contentView) return nil;
    Class metal_class = NSClassFromString(@"UiMetalView");
    if (!metal_class) return window.contentView;
    for (NSView *view in window.contentView.subviews) {
        if ([view isKindOfClass:metal_class]) return view;
    }
    return window.contentView;
}

static BOOL post_pointer_event(NSEvent *event) {
    if (!event || !event.window || g_ui_host == 0) return NO;
    NSView *view = pointer_view(event.window);
    NSPoint point = [view convertPoint:event.locationInWindow fromView:nil];
    int64_t x = (int64_t)lround(point.x * 16.0);
    int64_t y = (int64_t)lround(point.y * 16.0);
    uint32_t mods = pointer_mods(event.modifierFlags);
    switch (event.type) {
        case NSEventTypeLeftMouseDown:
            return blood_ui_post_event(g_ui_host, 4u, mods, x, y) != 0;
        case NSEventTypeLeftMouseUp:
            return blood_ui_post_event(g_ui_host, 5u, mods, x, y) != 0;
        case NSEventTypeScrollWheel: {
            double unit = event.hasPreciseScrollingDeltas ? 16.0 : 640.0;
            int64_t dx = (int64_t)lround(event.scrollingDeltaX * unit);
            int64_t dy = (int64_t)lround(event.scrollingDeltaY * unit);
            if (dx == 0 && dy == 0) return YES;
            return blood_ui_post_event(g_ui_host, 3u, mods, x, y) != 0 &&
                   blood_ui_post_event(g_ui_host, 6u, mods, dx, dy) != 0;
        }
        default:
            return NO;
    }
}

static BOOL view_contains_hit(NSView *view, NSView *hit) {
    for (NSView *node = hit; node; node = node.superview) {
        if (node == view) return YES;
    }
    return NO;
}

static BOOL window_event_hits_metal(NSWindow *window, NSEvent *event, NSView **view_out) {
    NSView *view = pointer_view(window);
    if (!view || !window.contentView || view.hidden || view.alphaValue == 0.0) return NO;
    NSPoint content_point = [window.contentView convertPoint:event.locationInWindow fromView:nil];
    NSView *hit = [window.contentView hitTest:content_point];
    if (!view_contains_hit(view, hit)) return NO;
    if (view_out) *view_out = view;
    return YES;
}

static void bekhoon_window_send_event(id self, SEL selector, NSEvent *event) {
    NSWindow *window = (NSWindow *)self;
    NSEventType type = event.type;
    BOOL pointer = type == NSEventTypeLeftMouseDown ||
                   type == NSEventTypeLeftMouseUp ||
                   type == NSEventTypeLeftMouseDragged;
    NSView *view = nil;
    if (g_ui_host != 0 && pointer && window_event_hits_metal(window, event, &view)) {
        if (type == NSEventTypeLeftMouseDown) {
            if (!window.isKeyWindow) {
                [window makeKeyAndOrderFront:nil];
                [NSApp activateIgnoringOtherApps:YES];
            }
            // Blood's standard-window pump calls -[NSWindow sendEvent:] directly. That
            // bypasses NSEvent's local-monitor hook, so UiMetalView never gets the down
            // event. Post the same fixed-point event to Blood and suppress AppKit's
            // responder dispatch; the pump supplies the matching release on the next turn.
            if (post_pointer_event(event)) return;
        } else if (type == NSEventTypeLeftMouseUp || type == NSEventTypeLeftMouseDragged) {
            // EV_UP/EV_MOVE were already queued by Blood's poller before it entered
            // -[NSWindow sendEvent:]. Avoid a second responder dispatch for the Metal view.
            return;
        }
    }
    if (g_original_window_send_event) g_original_window_send_event(self, selector, event);
}

static NSWindow *bekhoon_main_window(void);
static void update_pointer_window_rect(NSWindow *window);

static uint32_t pointer_mods_from_cg_flags(CGEventFlags flags) {
    uint32_t mods = 0;
    if (flags & kCGEventFlagMaskCommand) mods |= 1u;
    if (flags & kCGEventFlagMaskShift) mods |= 2u;
    if (flags & kCGEventFlagMaskAlternate) mods |= 4u;
    if (flags & kCGEventFlagMaskControl) mods |= 8u;
    return mods;
}

static BOOL post_screen_pointer_event(CGEventType type, CGEventRef event) {
    CGPoint point = CGEventGetLocation(event);
    NSWindow *window = bekhoon_main_window();
    if (g_ui_host == 0 || !window || !NSApp.isActive || !window.isKeyWindow) return NO;
    update_pointer_window_rect(window);
    if (!CGRectContainsPoint(g_pointer_window_rect, point) ||
        point.y < g_pointer_window_rect.origin.y + 32.0) return NO;
    int64_t x = (int64_t)lround((point.x - g_pointer_window_rect.origin.x) * 16.0);
    int64_t y = (int64_t)lround((point.y - g_pointer_window_rect.origin.y) * 16.0);
    uint32_t mods = pointer_mods_from_cg_flags(CGEventGetFlags(event));
    if (type == kCGEventLeftMouseDown) return blood_ui_post_event(g_ui_host, 4u, mods, x, y) != 0;
    if (type == kCGEventLeftMouseUp) return blood_ui_post_event(g_ui_host, 5u, mods, x, y) != 0;
    if (type == kCGEventScrollWheel) {
        int64_t dx = CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2) * 16;
        int64_t dy = CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1) * 16;
        if (dx == 0 && dy == 0) return YES;
        return blood_ui_post_event(g_ui_host, 3u, mods, x, y) != 0 &&
               blood_ui_post_event(g_ui_host, 6u, mods, dx, dy) != 0;
    }
    return NO;
}

static CGEventRef pointer_tap_callback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *ctx) {
    (void)proxy; (void)ctx;
    if (g_pointer_tap_listen_only) return event;
    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp || type == kCGEventScrollWheel) {
        BOOL forwarded = post_screen_pointer_event(type, event);
        if (forwarded) {
            if (type == kCGEventLeftMouseDown) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [NSApp activateIgnoringOtherApps:YES];
                });
            }
            return NULL;
        }
    }
    return event;
}

static NSWindow *bekhoon_main_window(void) {
    NSWindow *window = NSApp.keyWindow;
    if (window) return window;
    for (NSWindow *candidate in NSApp.windows) {
        if (candidate.isVisible && candidate.title.length > 0) return candidate;
    }
    return nil;
}

static void update_pointer_window_rect(NSWindow *window) {
    if (!window) return;
    NSScreen *screen = window.screen ?: NSScreen.mainScreen;
    if (!screen) return;
    CGRect frame = window.frame;
    CGRect screen_frame = screen.frame;
    g_pointer_window_rect = CGRectMake(frame.origin.x,
        CGRectGetMaxY(screen_frame) - CGRectGetMaxY(frame), frame.size.width, frame.size.height);
}

static void observe_pointer_window(NSWindow *window) {
    if (!window || g_pointer_window_observer) return;
    g_pointer_window_observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:nil object:window queue:nil
        usingBlock:^(__unused NSNotification *note) {
            update_pointer_window_rect(window);
        }];
}

static BOOL install_pointer_tap(NSWindow *window) {
    if (g_pointer_tap || !window) return g_pointer_tap != NULL;
    update_pointer_window_rect(window);
    NSScreen *screen = window.screen ?: NSScreen.mainScreen;
    if (!screen) return NO;
    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) |
                       CGEventMaskBit(kCGEventLeftMouseUp) |
                       CGEventMaskBit(kCGEventScrollWheel);
    g_pointer_tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap,
        kCGEventTapOptionDefault, mask, pointer_tap_callback, NULL);
    if (!g_pointer_tap) {
        g_pointer_tap = CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap,
            kCGEventTapOptionListenOnly, mask, pointer_tap_callback, NULL);
        g_pointer_tap_listen_only = (g_pointer_tap != NULL);
    }
    if (!g_pointer_tap) return NO;
    g_pointer_tap_source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_pointer_tap, 0);
    if (!g_pointer_tap_source) {
        CFRelease(g_pointer_tap);
        g_pointer_tap = NULL;
        return NO;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), g_pointer_tap_source, kCFRunLoopCommonModes);
    CGEventTapEnable(g_pointer_tap, true);
    return YES;
}

static BOOL install_window_event_hook(void) {
    Class window_class = [NSWindow class];
    Method method = class_getInstanceMethod(window_class, @selector(sendEvent:));
    if (!method || g_original_window_send_event) return g_original_window_send_event != NULL;
    g_original_window_send_event = (void (*)(id, SEL, NSEvent *))method_getImplementation(method);
    method_setImplementation(method, (IMP)bekhoon_window_send_event);
    return YES;
}

int64_t bekhoon_set_ui_host(uint64_t host) {
    g_ui_host = host;
    NSWindow *window = bekhoon_main_window();
    BOOL tap_ok = install_pointer_tap(window);
    observe_pointer_window(window);
    if (!tap_ok) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            NSWindow *late_window = bekhoon_main_window();
            install_pointer_tap(late_window);
            observe_pointer_window(late_window);
        });
    }
    BOOL hook_ok = install_window_event_hook();
    return (tap_ok || hook_ok) ? 1 : 0;
}
void bekhoon_set_string(const uint8_t *key, size_t key_len, const uint8_t *value, size_t value_len) {
    NSString *name = preference_key(key, key_len);
    NSString *text = string_from_bytes(value, value_len);
    [[NSUserDefaults standardUserDefaults] setObject:text forKey:name];
}

int64_t bekhoon_register_monitors(void) {
    install_workspace_observer();
    if (!g_mouse_monitor) {
        NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp;
        g_mouse_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent *event) {
            if (event.type == NSEventTypeLeftMouseDown) {
                g_mouse_down = YES;
                g_up_pending = NO;
                g_gesture_changed = NO;
                refresh_gesture_baseline();
            } else if (event.type == NSEventTypeLeftMouseUp) {
                g_mouse_down = NO;
                g_up_pending = YES;
            }
        }];
    }
    return 1;
}

int64_t bekhoon_poll_trigger(void) {
    if (g_mouse_down && ([NSEvent pressedMouseButtons] & 1) != 0) {
        if (!same_selection(selection_token(), g_gesture_before)) {
            g_gesture_changed = YES;
        }
        return atomic_exchange_explicit(&g_triggered, 0, memory_order_acq_rel);
    }
    if (g_mouse_down) {
        g_mouse_down = NO;
        g_up_pending = YES;
    }
    if (g_up_pending) {
        g_up_pending = NO;
        BKSelectionToken current = selection_token();
        BOOL changed = g_gesture_changed || !same_selection(current, g_gesture_before);
        g_gesture_changed = NO;
        if (current.has_selection && changed) {
            atomic_store_explicit(&g_triggered, 1, memory_order_release);
        }
    }
    return atomic_exchange_explicit(&g_triggered, 0, memory_order_acq_rel);
}
