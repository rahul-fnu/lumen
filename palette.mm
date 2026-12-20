#import "palette.h"
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>

static const CGFloat barHeight = 68, rowHeight = 50, footerHeight = 40;

static NSImage *symbol(NSString *name, CGFloat size) {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    return [image imageWithSymbolConfiguration:
        [NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightRegular]];
}

static NSTextField *label(CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *text = [NSTextField labelWithString:@""];
    text.font = [NSFont systemFontOfSize:size weight:weight];
    text.textColor = color;
    text.usesSingleLineMode = YES;
    text.lineBreakMode = NSLineBreakByTruncatingTail;
    return text;
}

static NSButton *button(NSString *title, id target, SEL action) {
    NSButton *control = [NSButton buttonWithTitle:title target:target action:action];
    control.bordered = NO;
    control.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    control.focusRingType = NSFocusRingTypeNone;
    return control;
}

@interface LMSurface : NSVisualEffectView
@end
@implementation LMSurface
- (BOOL)isFlipped { return YES; }
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    self.layer.borderColor = NSColor.separatorColor.CGColor;
}
@end

@interface LMTable : NSTableView
@end
@implementation LMTable
- (BOOL)acceptsFirstResponder { return NO; }
@end

@interface LMRow : NSTableRowView
@end
@implementation LMRow
- (void)drawSelectionInRect:(NSRect)dirtyRect {
    NSRect bounds = NSInsetRect(self.bounds, 0, 1);
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:10 yRadius:10];
    [[NSColor.controlAccentColor colorWithAlphaComponent:0.19] setFill];
    [shape fill];
}
- (NSBackgroundStyle)interiorBackgroundStyle { return NSBackgroundStyleNormal; }
@end

@interface LMCell : NSTableCellView {
    NSImageView *_icon;
    NSTextField *_title, *_detail, *_kind;
}
- (void)configure:(LMEntry *)entry image:(NSImage *)image;
@end

@implementation LMCell
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _icon = [NSImageView new];
        _icon.imageScaling = NSImageScaleProportionallyUpOrDown;
        _title = label(14, NSFontWeightMedium, NSColor.labelColor);
        _detail = label(12, NSFontWeightRegular, NSColor.secondaryLabelColor);
        _detail.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _kind = label(12, NSFontWeightRegular, NSColor.secondaryLabelColor);
        _kind.alignment = NSTextAlignmentRight;
        for (NSView *view in @[_icon, _title, _detail, _kind]) [self addSubview:view];
    }
    return self;
}
- (void)configure:(LMEntry *)entry image:(NSImage *)image {
    _title.stringValue = entry.title;
    _detail.stringValue = entry.detail ?: @"";
    _kind.stringValue = entry.alias.length ? [NSString stringWithFormat:@"%@  /  %@", entry.alias, entry.kind] : entry.kind;
    _icon.image = image;
    _icon.contentTintColor = image.isTemplate ? NSColor.controlAccentColor : nil;
    self.toolTip = entry.url.isFileURL ? entry.url.path : entry.title;
    self.needsLayout = YES;
}
- (void)layout {
    [super layout];
    CGFloat width = NSWidth(self.bounds);
    CGFloat trailing = MIN(110, ceil(_kind.intrinsicContentSize.width) + 2);
    CGFloat available = MAX(0, width - 54 - trailing - 34);
    CGFloat size = _icon.image.isTemplate ? 22 : 30;
    _icon.frame = NSMakeRect(27 - size/2, (rowHeight - size)/2, size, size);
    _title.frame = NSMakeRect(54, _detail.stringValue.length ? 6 : 15, available, 20);
    _detail.frame = NSMakeRect(54, 26, available, 17);
    _kind.frame = NSMakeRect(width - trailing - 16, 17, trailing, 17);
}
@end

@interface LMPalette () <WKNavigationDelegate>
@end

@implementation LMPalette {
    LMSurface *_surface;
    NSImageView *_searchIcon;
    NSButton *_extensions, *_back, *_primary, *_actions, *_secondary;
    NSBox *_topLine, *_bottomLine;
    NSTextField *_caption, *_empty;
    NSScrollView *_scroll;
    LMTable *_list;
    NSArray<LMEntry *> *_rows;
    NSCache<NSString *, NSImage *> *_icons;
    NSInteger _visibleRows;
    BOOL _pending, _reloading;
    __weak LMEntry *_scope;
    WKWebView *_preview;
    NSURL *_loadedURL;
    NSString *_previousStatus;
}

- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }

- (instancetype)initWithTarget:(id<LMPaletteTarget>)target {
    self = [super initWithContentRect:NSMakeRect(0, 0, 700, barHeight)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    if (!self) return nil;
    _restoreRow = -1;
    self.title = @"Lumen";
    self.opaque = NO;
    self.backgroundColor = NSColor.clearColor;
    self.hasShadow = YES;
    self.level = NSFloatingWindowLevel;
    self.hidesOnDeactivate = NO;
    self.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace | NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.movableByWindowBackground = YES;
    _surface = [[LMSurface alloc] initWithFrame:self.contentView.bounds];
    _surface.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    _surface.material = NSVisualEffectMaterialPopover;
    _surface.state = NSVisualEffectStateActive;
    _surface.wantsLayer = YES;
    _surface.layer.cornerRadius = 19;
    _surface.layer.cornerCurve = kCACornerCurveContinuous;
    _surface.layer.masksToBounds = YES;
    _surface.layer.borderWidth = 0.7;
    _surface.layer.borderColor = NSColor.separatorColor.CGColor;
    self.contentView = _surface;

    _searchIcon = [NSImageView imageViewWithImage:symbol(@"magnifyingglass", 23)];
    _searchIcon.contentTintColor = NSColor.secondaryLabelColor;
    _field = [NSTextField new];
    _field.font = [NSFont systemFontOfSize:23 weight:NSFontWeightRegular];
    _field.bezeled = NO;
    _field.drawsBackground = NO;
    _field.usesSingleLineMode = YES;
    _field.focusRingType = NSFocusRingTypeNone;
    _field.delegate = target;
    [_field setAccessibilityLabel:@"Search Lumen"];
    _extensions = button(@"", target, @selector(showCommands:));
    _extensions.image = symbol(@"puzzlepiece.extension", 17);
    _extensions.imagePosition = NSImageOnly;
    _extensions.contentTintColor = NSColor.secondaryLabelColor;
    _extensions.toolTip = @"Extensions  \u2318E";
    [_extensions setAccessibilityLabel:@"Extensions"];
    _back = button(@"", target, @selector(goBack:));
    _back.image = symbol(@"chevron.left", 17);
    _back.imagePosition = NSImageOnly;
    _back.toolTip = @"Back  Esc";
    [_back setAccessibilityLabel:@"Back"];

    _icons = [NSCache new];
    _icons.countLimit = 128;
    _list = [[LMTable alloc] initWithFrame:NSMakeRect(0, 0, 680, rowHeight)];
    _list.style = NSTableViewStylePlain;
    _list.headerView = nil;
    _list.backgroundColor = NSColor.clearColor;
    _list.intercellSpacing = NSZeroSize;
    _list.rowHeight = rowHeight;
    _list.focusRingType = NSFocusRingTypeNone;
    _list.delegate = self;
    _list.dataSource = self;
    _list.target = target;
    _list.action = @selector(rowClicked:);
    _list.doubleAction = @selector(rowClicked:);
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"result"];
    column.resizingMask = NSTableColumnAutoresizingMask;
    [_list addTableColumn:column];
    _scroll = [NSScrollView new];
    _scroll.drawsBackground = NO;
    _scroll.hasVerticalScroller = YES;
    _scroll.autohidesScrollers = YES;
    _scroll.scrollerStyle = NSScrollerStyleOverlay;
    _scroll.documentView = _list;
    _empty = label(14, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _empty.alignment = NSTextAlignmentCenter;
    _topLine = [NSBox new];
    _bottomLine = [NSBox new];
    _topLine.boxType = _bottomLine.boxType = NSBoxSeparator;
    _caption = label(12, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _secondary = button(@"", target, @selector(showAppCommands:));
    _secondary.contentTintColor = NSColor.controlAccentColor;
    _secondary.hidden = YES;
    _primary = button(@"Open", target, @selector(openSelection:));
    _primary.image = symbol(@"return", 11);
    _primary.imagePosition = NSImageRight;
    _actions = button(@"Actions  \u2318K", target, @selector(showActions:));
    for (NSView *view in @[_searchIcon, _field, _extensions, _back, _topLine, _scroll,
                           _empty, _bottomLine, _caption, _secondary, _primary, _actions])
        [_surface addSubview:view];
    [self setScope:nil];
    return self;
}

- (void)present {
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *candidate in NSScreen.screens)
        if (NSPointInRect(NSEvent.mouseLocation, candidate.frame)) { screen = candidate; break; }
    NSRect visible = screen.visibleFrame;
    CGFloat width = MIN(700, NSWidth(visible) - 36);
    _visibleRows = MAX(1, MIN(8, floor((NSHeight(visible) - 175) / rowHeight)));
    CGFloat room = barHeight + rowHeight * _visibleRows + footerHeight + 32;
    CGFloat inset = MAX(12, MIN(round(NSHeight(visible) * 0.23), NSHeight(visible) - room));
    [self setFrame:NSMakeRect(round(NSMidX(visible) - width/2),
        NSMaxY(visible) - inset - barHeight, width, barHeight) display:NO];
    [self displayRows:@[] empty:nil];
    [self focusSearch];
}

- (void)focusSearch {
    if (NSApp.isHidden) [NSApp unhideWithoutActivation];
    [NSApp activateIgnoringOtherApps:YES];
    [self orderFrontRegardless];
    [self makeKeyAndOrderFront:nil];
    [self makeFirstResponder:_field];
}

- (void)setScope:(LMEntry *)scope {
    [self closePreview];
    _scope = scope;
    _back.hidden = !scope;
    _extensions.hidden = scope != nil;
    _searchIcon.image = symbol(scope.symbol ?: @"magnifyingglass", scope ? 19 : 23);
    _field.placeholderString = scope.prompt ?: scope.title ?: @"Search apps, files or enter a URL";
    CGFloat x = scope ? 48 : 20;
    _back.frame = NSMakeRect(12, 17, 30, 34);
    _searchIcon.frame = NSMakeRect(x, 19, 30, 30);
    _field.frame = NSMakeRect(x + 42, 19, NSWidth(self.frame) - x - (scope ? 60 : 98), 31);
    _extensions.frame = NSMakeRect(NSWidth(self.frame) - 50, 18, 32, 32);
}

- (void)setStatus:(NSString *)text {
    _caption.stringValue = text ?: @"Lumen";
    _caption.toolTip = text;
}
- (NSString *)status { return _caption.stringValue; }

- (void)waitForResults {
    // Don't collapse the panel between keystrokes or open a stale selection.
    _pending = YES;
    _primary.enabled = NO;
    _secondary.hidden = YES;
}

- (void)layoutResults {
    BOOL expanded = _rows.count || _empty.stringValue.length;
    CGFloat width = NSWidth(self.frame);
    NSUInteger visible = MIN(_rows.count, NSUInteger(_preview ? 1 : _visibleRows));
    CGFloat body = visible ? visible * rowHeight + 14 : 78;
    CGFloat previewHeight = _preview ? MIN(340, MAX(120, (_visibleRows - 1) * rowHeight)) : 0;
    CGFloat height = barHeight + (expanded ? body + previewHeight + footerHeight : 0);
    if (height != NSHeight(self.frame)) {
        // Keep the caret stationary while the results expand downwards.
        [self setFrame:NSMakeRect(NSMinX(self.frame), NSMaxY(self.frame) - height, width, height) display:YES];
        [self invalidateShadow];
    }
    _topLine.hidden = _bottomLine.hidden = _caption.hidden = _actions.hidden = !expanded;
    _scroll.hidden = _primary.hidden = !_rows.count;
    _empty.hidden = !_empty.stringValue.length || _rows.count;
    _empty.frame = NSMakeRect(18, barHeight + 28, width - 36, 22);
    _topLine.frame = NSMakeRect(0, barHeight, width, 1);
    _scroll.frame = NSMakeRect(9, barHeight + 7, width - 18, body - 14);
    if (_preview) _preview.frame = NSMakeRect(10, barHeight + body, width - 20, previewHeight - 8);
    NSTableColumn *column = _list.tableColumns.firstObject;
    column.width = _scroll.contentSize.width;
    _bottomLine.frame = NSMakeRect(0, height - footerHeight, width, 1);
    _caption.frame = NSMakeRect(22, height - 28, width - 275, 18);
    _secondary.frame = NSMakeRect(width - 395, height - 34, 150, 28);
    _primary.frame = NSMakeRect(width - 246, height - 34, 134, 28);
    _actions.frame = NSMakeRect(width - 112, height - 34, 98, 28);
}

- (void)displayRows:(NSArray<LMEntry *> *)rows empty:(NSString *)message {
    LMEntry *old = self.selection;
    NSInteger selected = _list.selectedRow;
    _pending = NO;
    _primary.enabled = YES;
    _rows = rows;
    _empty.stringValue = message ?: @"";
    [self layoutResults];
    _reloading = YES;
    [_list reloadData];
    _reloading = NO;
    if (!rows.count) { _secondary.hidden = YES; [self closePreview]; return; }
    if (_restoreRow >= 0 && NSUInteger(_restoreRow) < rows.count) {
        selected = _restoreRow;
        _restoreRow = -1;
    } else if (selected < 0 || NSUInteger(selected) >= rows.count ||
               (old != rows[selected] && ![old.url isEqual:rows[selected].url])) selected = 0;
    [_list selectRowIndexes:[NSIndexSet indexSetWithIndex:selected] byExtendingSelection:NO];
    [_list scrollRowToVisible:selected];
    [self updateSelection];
}

- (NSInteger)selectedRow { return MAX(0, _list.selectedRow); }

- (NSURL *)previewURL {
    LMEntry *item = self.selection;
    NSURL *url = item == _scope && item.destination ? item.destination(_field.stringValue) : item.url;
    return LMWebURL(url) ? url : nil;
}

- (BOOL)previewing { return _preview != nil; }

- (BOOL)closePreview {
    if (!_preview) return NO;
    _preview.navigationDelegate = nil;
    [_preview stopLoading];
    [_preview removeFromSuperview];
    _preview = nil;
    _loadedURL = nil;
    self.status = _previousStatus;
    _previousStatus = nil;
    [self layoutResults];
    [self updateSelection];
    if (_list.selectedRow >= 0) [_list scrollRowToVisible:_list.selectedRow];
    if (self.isKeyWindow) [self makeFirstResponder:_field];
    return YES;
}

- (void)togglePreview {
    if ([self closePreview]) return;
    NSURL *url = self.previewURL;
    if (!url) { NSBeep(); return; }
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    configuration.defaultWebpagePreferences.allowsContentJavaScript = NO;
    _loadedURL = url;
    _previousStatus = self.status;
    self.status = @"Loading preview...";
    _preview = [[WKWebView alloc] initWithFrame:NSZeroRect configuration:configuration];
    _preview.navigationDelegate = self;
    _preview.pageZoom = 0.78;
    _preview.wantsLayer = YES;
    _preview.layer.cornerRadius = 10;
    _preview.layer.masksToBounds = YES;
    [_surface addSubview:_preview];
    [self layoutResults];
    [_list scrollRowToVisible:_list.selectedRow];
    [self updateSelection];
    [_preview loadRequest:[NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                       timeoutInterval:12]];
}

- (void)webView:(WKWebView *)view decidePolicyForNavigationAction:(WKNavigationAction *)action
        decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    BOOL allow = view == _preview && action.targetFrame.isMainFrame &&
                 action.navigationType == WKNavigationTypeOther &&
                 [action.request.HTTPMethod isEqualToString:@"GET"] && LMWebURL(action.request.URL);
    decide(allow ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
    if (view == _preview) self.status = view.title.length ? view.title : view.URL.host;
}

- (void)webView:(WKWebView *)view didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (view != _preview || error.code == NSURLErrorCancelled) return;
    [self closePreview];
    self.status = [@"Preview unavailable: " stringByAppendingString:error.localizedDescription];
}

- (void)webView:(WKWebView *)view didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self webView:view didFailNavigation:navigation withError:error];
}

- (void)sendEvent:(NSEvent *)event {
    if (_preview && event.type == NSEventTypeKeyDown) {
        if (event.keyCode == kVK_Escape) { [self closePreview]; return; }
        if (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) {
            [_primary performClick:nil];
            return;
        }
    }
    [super sendEvent:event];
}

- (LMEntry *)selection {
    NSInteger i = _list.selectedRow;
    return !_pending && i >= 0 && NSUInteger(i) < _rows.count ? _rows[i] : nil;
}
- (void)updateSelection {
    LMEntry *item = self.selection;
    if (_preview && ![_loadedURL isEqual:self.previewURL]) [self closePreview];
    _secondary.hidden = NO;
    if (item.application) {
        _secondary.title = @"Extensions   Tab \u21e5";
        _secondary.action = @selector(showAppCommands:);
    } else if (item.openInApp && item.run) {
        _secondary.title = @"Open in Spotify  \u2318\u21a9";
        _secondary.action = @selector(openInApp:);
    } else if (self.previewURL) {
        _secondary.title = _preview ? @"Close Preview  Esc" : @"Preview  \u2318Y";
        _secondary.action = @selector(togglePreview:);
    } else _secondary.hidden = YES;
    [_caption setFrameSize:NSMakeSize(MAX(0, NSWidth(self.frame) - (_secondary.hidden ? 275 : 425)), 18)];
    _primary.title = item.actionTitle ?: @"Open";
}
- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    if (!_reloading) [self updateSelection];
}
- (void)moveSelection:(NSInteger)step {
    NSInteger count = _rows.count;
    if (!count) return;
    _restoreRow = -1;
    NSInteger row = (_list.selectedRow + count + step) % count;
    [_list selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    [_list scrollRowToVisible:row];
}
- (void)showMenu:(NSMenu *)menu {
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSWidth(self.frame) - 240,
        _actions.hidden ? barHeight : NSMinY(_actions.frame)) inView:_surface];
    [self makeFirstResponder:_field];
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)table { return _rows.count; }
- (NSTableRowView *)tableView:(NSTableView *)table rowViewForRow:(NSInteger)row {
    return [LMRow new];
}
- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    LMCell *cell = (LMCell *)[table makeViewWithIdentifier:@"entry" owner:self];
    if (!cell) {
        cell = [[LMCell alloc] initWithFrame:NSMakeRect(0, 0, column.width, rowHeight)];
        cell.identifier = @"entry";
    }
    LMEntry *entry = _rows[row];
    NSString *path = entry.iconURL.path;
    NSImage *image = path ? [_icons objectForKey:path] : nil;
    if (path && !image) {
        image = [NSWorkspace.sharedWorkspace iconForFile:path];
        if (image) [_icons setObject:image forKey:path];
    }
    [cell configure:entry image:image ?: symbol(entry.symbol, 20)];
    return cell;
}
@end
