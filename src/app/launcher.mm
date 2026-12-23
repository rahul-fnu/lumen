#import <Carbon/Carbon.h>
#import <CoreServices/CoreServices.h>
#import "palette.h"
#include "search/engine.hpp"
#include "session.hpp"
#include <fcntl.h>
#include <string_view>
#include <unistd.h>

using namespace lumen;

static NSString *ns(const std::string& s) {
    return [NSString stringWithUTF8String:s.c_str()];
}

static LMEntry *localEntry(const Item& item) {
    NSString *path = ns(item.path.string());
    NSString *parent = path.stringByDeletingLastPathComponent.stringByAbbreviatingWithTildeInPath;
    if ([parent hasPrefix:@"~/"]) parent = [parent substringFromIndex:2];
    NSString *location = [parent stringByReplacingOccurrencesOfString:@"/" withString:@"  \u203a  "];
    NSString *ext = path.pathExtension.uppercaseString;
    NSString *kind = item.app ? @"Application" : item.folder ? @"Folder" :
        (ext.length && ext.length <= 8 ? ext : @"File");
    LMEntry *entry = [LMEntry title:ns(item.name()) detail:item.app ? @"" : location
                               kind:kind symbol:item.folder ? @"folder" : @"doc"];
    entry.url = [NSURL fileURLWithPath:path isDirectory:item.app || item.folder];
    entry.iconURL = entry.url;
    entry.application = item.app;
    return entry;
}

static NSString *const sessionKey = @"LumenLastSearchV1";
static constexpr EventHotKeyID shortcutID = {0x4c756d6e, 1};

static std::string_view volumePath(std::string_view path) {
    constexpr std::string_view data = "/System/Volumes/Data";
    if (path.starts_with("/System/Volumes/Data/")) path.remove_prefix(data.size());
    while (path.size() > 1 && path.back() == '/') path.remove_suffix(1);
    return path;
}

struct WatchPlan {
    std::vector<fs::path> directories, missing;
    std::vector<std::string> roots;
    bool operator==(const WatchPlan&) const = default;

    void add(const fs::path& root) {
        std::error_code ec;
        if (!fs::is_directory(root, ec)) {
            missing.push_back(root);
            return;
        }
        auto resolved = fs::weakly_canonical(root, ec);
        if (ec) resolved = root;
        roots.emplace_back(volumePath(root.native()));
        if (resolved != root) roots.emplace_back(volumePath(resolved.native()));
        directories.push_back(resolved);
    }

    bool relevant(std::string_view path, FSEventStreamEventFlags flags, bool notes) const {
        path = volumePath(path);
        bool structural = flags & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
                                   kFSEventStreamEventFlagItemRenamed);
        bool modified = (flags & kFSEventStreamEventFlagItemModified) ||
            ((flags & kFSEventStreamEventFlagItemInodeMetaMod) && (flags & kFSEventStreamEventFlagItemIsDir));
        if (!structural && !modified) return false;
        for (auto& root : roots) {
            if (path == root) return structural;
            if (!path.starts_with(root) || path[root.size()] != '/') continue;
            fs::path relative(path.substr(root.size()+1));
            if (Scan::relevant(relative, structural, notes && !(flags & kFSEventStreamEventFlagItemIsDir)))
                return true;
        }
        return false;
    }
};

// Only the vnode queue touches the sources. A write to the parent is not
// itself a reason to rescan; check for the missing directory first.
static void watchMissing(NSString *root, NSMutableDictionary<NSString *, dispatch_source_t> *sources,
                         dispatch_queue_t queue, dispatch_group_t closing, dispatch_block_t appeared) {
    fs::path path(root.fileSystemRepresentation);
    auto child = path;
    std::error_code ec;
    while (child != child.root_path() && !fs::is_directory(child.parent_path(), ec))
        child = child.parent_path();
    int fd = open(child.parent_path().c_str(), O_EVTONLY | O_CLOEXEC | O_DIRECTORY);
    if (fd < 0) { NSLog(@"Could not watch for a missing search folder"); return; }
    auto source = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE, queue);
    if (!source) {
        close(fd);
        NSLog(@"Could not create search folder monitor");
        return;
    }
    sources[root] = source;
    dispatch_group_enter(closing);
    dispatch_source_set_cancel_handler(source, ^{
        close(fd);
        dispatch_group_leave(closing);
    });
    __weak NSMutableDictionary<NSString *, dispatch_source_t> *weakSources = sources;
    void (^probe)(bool) = ^(bool event) {
        auto monitors = weakSources;
        dispatch_source_t active = monitors[root];
        if (!active || dispatch_source_get_handle(active) != uintptr_t(fd)) return;
        bool moved = event && (dispatch_source_get_data(active) &
            (DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE));
        std::error_code error;
        bool exists = fs::is_directory(path, error);
        if (!exists && !moved && (child == path || !fs::is_directory(child, error))) return;
        dispatch_source_cancel(active);
        [monitors removeObjectForKey:root];
        if (exists) dispatch_async(dispatch_get_main_queue(), appeared);
        else watchMissing(root, monitors, queue, closing, appeared);
    };
    dispatch_source_set_event_handler(source, ^{ probe(true); });
    // Cover creation between the scan and registration.
    dispatch_source_set_registration_handler(source, ^{ probe(false); });
    dispatch_activate(source);
}

@interface Launcher : NSObject <NSApplicationDelegate, LMPaletteTarget> {
    LMPalette *_window;
    NSStatusItem *_statusItem;
    NSMenu *_statusMenu;
    NSMenuItem *_notes, *_indexInfo, *_shortcutInfo, *_retryShortcut;
    NSRunningApplication *_previousApp;
    EventHandlerRef _hotKeyHandler;
    EventHotKeyRef _hotKey;
    dispatch_queue_t _queries, _sources, _writes, _vnodeQueue;
    dispatch_group_t _closing;
    NSMutableDictionary<NSString *, dispatch_source_t> *_parents;
    std::shared_ptr<Usage> _usage;
    fs::path _usageFile;
    FSEventStreamRef _stream;
    WatchPlan _watch;
    NSTimer *_refreshTimer;
    NSTimeInterval _firstChange, _lastAutomatic;
    BOOL _rewatch, _automatic, _manualPending, _changed;
    std::shared_ptr<Index> _index;
    std::shared_ptr<Model> _model;
    std::atomic<uint64_t> _request;
    uint64_t _submittedRevision;
    std::atomic_bool _stopping;
    BOOL _loading, _reading, _running, _suspended;
    NSUInteger _sourceVersion;
    NSArray<LMEntry *> *_commands, *_applications, *_content;
    LMEntry *_catalog, *_scope;
    std::vector<LMPage> _backStack;
    LMPage _resume;
    NSString *_resumeNotice;
    NSArray<LMEntry *> *_resumeChoices;
    NSString *_warning, *_indexWarning, *_commandWarning;
}
- (void)toggle;
- (void)filesChanged:(size_t)count paths:(char **)paths flags:(const FSEventStreamEventFlags *)flags;
@end

static void changed(ConstFSEventStreamRef, void *context, size_t count, void *paths,
                    const FSEventStreamEventFlags flags[], const FSEventStreamEventId[]) {
    Launcher *launcher = (__bridge Launcher *)context;
    [launcher filesChanged:count paths:static_cast<char **>(paths) flags:flags];
}

static OSStatus pressed(EventHandlerCallRef, EventRef event, void *context) {
    EventHotKeyID key{};
    OSStatus status = GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
                                        nullptr, sizeof(key), nullptr, &key);
    if (status != noErr || key.signature != shortcutID.signature || key.id != shortcutID.id)
        return eventNotHandledErr;
    Launcher *launcher = (__bridge Launcher *)context;
    dispatch_async(dispatch_get_main_queue(), ^{ [launcher toggle]; });
    return noErr;
}

@implementation Launcher
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    _queries = dispatch_queue_create("local.lumen.search", DISPATCH_QUEUE_SERIAL);
    _sources = dispatch_queue_create("local.lumen.sources", DISPATCH_QUEUE_SERIAL);
    _writes = dispatch_queue_create("local.lumen.usage", DISPATCH_QUEUE_SERIAL);
    _vnodeQueue = dispatch_queue_create("local.lumen.folders", DISPATCH_QUEUE_SERIAL);
    _closing = dispatch_group_create();
    _request = 0;
    _stopping = false;
    _usage = std::make_shared<Usage>();
    _usageFile = fs::path(NSHomeDirectory().fileSystemRepresentation)/"Library/Application Support/Lumen/usage.bin";
    _suspended = YES;
    dispatch_group_async(_closing, _writes, ^{
        std::error_code ec;
        if (!self->_usage->load(self->_usageFile) && fs::exists(self->_usageFile, ec))
            NSLog(@"Could not read local usage history");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self->_stopping.load()) [self startLauncher];
        });
    });
}

- (void)startLauncher {
    NSMenu *bar = [NSMenu new];
    NSMenuItem *root = [bar addItemWithTitle:@"Lumen" action:nullptr keyEquivalent:@""];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Lumen"];
    menu.autoenablesItems = NO;
    root.submenu = menu;
    [menu addItemWithTitle:@"New Search" action:@selector(newSearch:) keyEquivalent:@"l"].target = self;
    [menu addItemWithTitle:@"Preview Link" action:@selector(togglePreview:) keyEquivalent:@"y"].target = self;
    [menu addItemWithTitle:@"Extensions" action:@selector(showCommands:) keyEquivalent:@"e"].target = self;
    [menu addItemWithTitle:@"Actions" action:@selector(showActions:) keyEquivalent:@"k"].target = self;
    [menu addItemWithTitle:@"Refresh" action:@selector(refresh:) keyEquivalent:@"r"].target = self;
    [menu addItemWithTitle:@"Quit Lumen" action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenuItem *edit = [bar addItemWithTitle:@"Edit" action:nullptr keyEquivalent:@""];
    edit.submenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit.submenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit.submenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit.submenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit.submenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [edit.submenu addItemWithTitle:@"Copy Path or Link" action:@selector(copyLocation:) keyEquivalent:@"C"].target = self;
    NSApp.mainMenu = bar;
    _catalog = [LMEntry title:@"Search extensions and commands" detail:@"Extensions"
                         kind:@"Extensions" symbol:@"puzzlepiece.extension"];
    _window = [[LMPalette alloc] initWithTarget:self];
    [self installStatusItem];
    [self registerShortcut];
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(retryIfUnavailable:) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
    [workspace addObserver:self selector:@selector(shortcutAfterWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [self reloadCommands];
    NSArray *pages = [NSUserDefaults.standardUserDefaults arrayForKey:sessionKey];
    _backStack = LMRestorePages(pages, _catalog, _commands, _applications);
    if (!_backStack.empty()) {
        _resume = _backStack.back();
        _backStack.pop_back();
    }
    _suspended = YES;
    [self present];
    [self refreshIndex];
}

- (void)installStatusItem {
    _statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSStatusBarButton *button = _statusItem.button;
    NSImage *icon = [NSImage imageWithSystemSymbolName:@"sparkle.magnifyingglass" accessibilityDescription:@"Lumen"]
        ?: [NSImage imageWithSystemSymbolName:@"magnifyingglass" accessibilityDescription:@"Lumen"];
    button.image = [icon imageWithSymbolConfiguration:
        [NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightMedium]];
    button.toolTip = @"Lumen: Click to search, right-click for options";
    button.target = self;
    button.action = @selector(statusClicked:);
    [button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];

    _statusMenu = [[NSMenu alloc] initWithTitle:@"Lumen"];
    _statusMenu.autoenablesItems = NO;
    [_statusMenu addItemWithTitle:@"Show Lumen" action:@selector(showLumen:) keyEquivalent:@""].target = self;
    [_statusMenu addItemWithTitle:@"New Search" action:@selector(newSearch:) keyEquivalent:@"l"].target = self;
    [_statusMenu addItemWithTitle:@"Extensions" action:@selector(showCommands:) keyEquivalent:@"e"].target = self;
    [_statusMenu addItem:NSMenuItem.separatorItem];
    _shortcutInfo = [_statusMenu addItemWithTitle:@"Option-Space" action:nullptr keyEquivalent:@""];
    _shortcutInfo.enabled = NO;
    _retryShortcut = [_statusMenu addItemWithTitle:@"Retry Option-Space" action:@selector(resetShortcut:) keyEquivalent:@""];
    _retryShortcut.target = self;
    [_statusMenu addItem:NSMenuItem.separatorItem];
    _indexInfo = [_statusMenu addItemWithTitle:@"Preparing search..." action:nullptr keyEquivalent:@""];
    _indexInfo.enabled = NO;
    [_statusMenu addItemWithTitle:@"Refresh Index" action:@selector(refreshRoot:) keyEquivalent:@"r"].target = self;
    _notes = [_statusMenu addItemWithTitle:@"Search Inside Local Text Notes" action:@selector(toggleNotes:) keyEquivalent:@""];
    _notes.target = self;
    _notes.state = [NSUserDefaults.standardUserDefaults boolForKey:@"notes"] ? NSControlStateValueOn : NSControlStateValueOff;
    [_statusMenu addItem:NSMenuItem.separatorItem];
    [_statusMenu addItemWithTitle:@"Quit Lumen" action:@selector(terminate:) keyEquivalent:@"q"].target = NSApp;
}

- (void)registerShortcut {
    if (_stopping.load() || _hotKey) return;
    OSStatus status = noErr;
    if (!_hotKeyHandler) {
        EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
        status = InstallApplicationEventHandler(pressed, 1, &spec, (__bridge void *)self, &_hotKeyHandler);
    }
    // A shared registration can deliver the same press to two competing launchers.
    if (status == noErr)
        status = RegisterEventHotKey(kVK_Space, optionKey, shortcutID, GetApplicationEventTarget(),
                                     kEventHotKeyExclusive, &_hotKey);
    if (status != noErr) {
        _hotKey = nullptr;
        _shortcutInfo.title = status == eventHotKeyExistsErr ? @"Option-Space is in use by another app" :
            [NSString stringWithFormat:@"Option-Space unavailable (%d)", (int)status];
        _retryShortcut.title = @"Retry Option-Space";
        _statusItem.button.toolTip = [@"Lumen: " stringByAppendingString:_shortcutInfo.title];
    } else {
        _shortcutInfo.title = @"Option-Space registered";
        _retryShortcut.title = @"Re-register Option-Space";
        _statusItem.button.toolTip = @"Lumen: Option-Space to search, right-click for options";
    }
    if (_window.isVisible && !_scope) [self lookup];
}

- (void)retryIfUnavailable:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{ [self registerShortcut]; });
}

- (void)shortcutAfterWake:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{ [self resetShortcut:nil]; });
}

- (void)resetShortcut:(id)sender {
    if (_stopping.load()) return;
    if (_hotKey) {
        OSStatus status = UnregisterEventHotKey(_hotKey);
        if (status != noErr && status != eventHotKeyInvalidErr) {
            _shortcutInfo.title = [NSString stringWithFormat:@"Could not reset Option-Space (%d)", (int)status];
            return;
        }
        _hotKey = nullptr;
    }
    [self registerShortcut];
}

- (void)statusClicked:(NSStatusBarButton *)button {
    NSEvent *event = NSApp.currentEvent;
    if (event.type == NSEventTypeRightMouseUp || (event.modifierFlags & NSEventModifierFlagControl)) {
        NSPoint below = NSMakePoint(0, button.isFlipped ? NSMaxY(button.bounds) : NSMinY(button.bounds));
        [_statusMenu popUpMenuPositioningItem:nil atLocation:below inView:button];
    } else [self toggle];
}

- (void)showLumen:(id)sender { [self present]; }

- (void)present {
    if (_stopping.load()) return;
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (front && front.processIdentifier != NSRunningApplication.currentApplication.processIdentifier)
        _previousApp = front;
    if (!_suspended && _window.isVisible) {
        [_window focusSearch];
        return;
    }
    _suspended = NO;
    [_window present];
    _window.restoreRow = _resume.row;
    [self enter:_resume.scope text:_resume.text];
    if (_resumeChoices.count) [_window displayRows:_resumeChoices empty:nil];
    if (_resumeNotice) _window.status = _resumeNotice;
    _resumeChoices = nil;
    _resumeNotice = nil;
    _resume = LMPage{};
}

- (void)newSearch:(id)sender {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:sessionKey];
    _backStack.clear();
    _resumeChoices = nil;
    _resumeNotice = nil;
    _resume = LMPage{};
    _window.restoreRow = -1;
    if (_suspended || !_window.isVisible) [self present];
    else [self enter:nil text:@""];
}

- (LMPage)currentPage {
    return {_scope, _scope.privateInput ? @"" : [_window.field.stringValue copy], _window.selectedRow};
}

- (void)suspendSearch {
    if (_suspended) return;
    _suspended = YES;
    ++_request;
    ++_sourceVersion;
    _resume = [self currentPage];
    auto pages = _backStack;
    pages.push_back(_resume);
    [NSUserDefaults.standardUserDefaults setObject:LMSavePages(pages, _catalog, _commands) forKey:sessionKey];
    [_window closePreview];
    _content = nil;
    if (_scope.privateInput) _window.field.stringValue = @"";
}

- (void)applicationDidResignActive:(NSNotification *)notification {
    if (!NSApp.isActive && !_suspended) [self dismiss];
}

- (void)dismiss {
    [self suspendSearch];
    [_window orderOut:nil];
    _window.field.stringValue = @"";
    [_window displayRows:@[] empty:nil];
}

- (void)cancelSearch {
    [self dismiss];
    if (_previousApp && !_previousApp.isTerminated) [_previousApp activateWithOptions:0];
    _previousApp = nil;
}

- (void)toggle {
    if (_stopping.load()) return;
    if (!_suspended && _window.isVisible && _window.isOnActiveSpace && _window.isKeyWindow && NSApp.isActive)
        [self cancelSearch];
    else [self present];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)visible {
    if (!_window) return YES;
    if (!_hotKey) [self registerShortcut];
    [self present];
    return NO;
}

- (void)toggleNotes:(id)sender {
    BOOL enabled = _notes.state != NSControlStateValueOn;
    _notes.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"notes"];
    [self refreshIndex];
}

- (void)refresh:(id)sender {
    if (_scope == _catalog) [self reloadCommands];
    if (_scope) [self enter:_scope text:_window.field.stringValue];
    else [self refreshRoot:sender];
}

- (void)reloadCommands {
    NSString *warning = nil;
    _commands = LMCommands(&warning);
    _applications = LMApplications(_commands);
    _commandWarning = warning;
}

- (void)refreshRoot:(id)sender {
    [self reloadCommands];
    [self refreshIndex];
}

- (void)stopWatching {
    auto parents = _parents;
    _parents = nil;
    dispatch_async(_vnodeQueue, ^{
        for (dispatch_source_t source in parents.allValues) dispatch_source_cancel(source);
        [parents removeAllObjects];
    });
    if (!_stream) return;
    FSEventStreamStop(_stream);
    FSEventStreamInvalidate(_stream);
    FSEventStreamRelease(_stream);
    _stream = nullptr;
}

- (void)watch:(const WatchPlan&)plan since:(FSEventStreamEventId)since restart:(BOOL)restart {
    if (_stopping.load() || (!restart && plan == _watch && (_stream || plan.directories.empty()))) return;
    [self stopWatching];
    _watch = plan;
    if (!plan.missing.empty()) {
        _parents = [NSMutableDictionary dictionary];
        auto parents = _parents;
        auto queue = _vnodeQueue;
        auto closing = _closing;
        __weak Launcher *weakSelf = self;
        __weak NSMutableDictionary<NSString *, dispatch_source_t> *weakParents = parents;
        for (auto& root : plan.missing) {
            NSString *path = ns(root.string());
            dispatch_async(queue, ^{
                watchMissing(path, parents, queue, closing, ^{
                    Launcher *launcher = weakSelf;
                    if (!launcher || launcher->_stopping.load() || !launcher->_parents ||
                        launcher->_parents != weakParents) return;
                    launcher->_rewatch = YES;
                    [launcher scheduleRefresh];
                });
            });
        }
    }
    if (plan.directories.empty()) return;
    NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
    for (auto& dir : plan.directories) [paths addObject:ns(dir.string())];
    FSEventStreamContext context = {0, (__bridge void *)self, CFRetain, CFRelease, nullptr};
    auto stream = FSEventStreamCreate(kCFAllocatorDefault, changed, &context,
        (__bridge CFArrayRef)paths.array, since, 0.35,
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot);
    if (stream) {
        FSEventStreamSetDispatchQueue(stream, dispatch_get_main_queue());
        if (FSEventStreamStart(stream)) {
            _stream = stream;
            return;
        }
        FSEventStreamInvalidate(stream);
        FSEventStreamRelease(stream);
    }
    NSLog(@"Could not start automatic index refresh");
}

- (void)filesChanged:(size_t)count paths:(char **)paths flags:(const FSEventStreamEventFlags *)flags {
    if (_stopping.load()) return;
    bool notes = _notes.state == NSControlStateValueOn;
    bool refresh = false;
    for (size_t i = 0; i < count; ++i) {
        if (flags[i] & (kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped))
            _rewatch = YES;
        if (_rewatch || (flags[i] & (kFSEventStreamEventFlagMustScanSubDirs |
                kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)) ||
            (!refresh && _watch.relevant(paths[i], flags[i], notes))) refresh = true;
    }
    if (refresh) [self scheduleRefresh];
}

- (void)scheduleRefresh {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!_changed) _firstChange = now;
    _changed = YES;
    if (_loading) return;
    // Coalesce bursts, but never slide the deadline indefinitely during a build.
    NSTimeInterval due = MAX(_lastAutomatic + 5, MIN(now + 0.8, _firstChange + 5));
    if (_refreshTimer && now >= due) return;
    [_refreshTimer invalidate];
    _refreshTimer = [NSTimer scheduledTimerWithTimeInterval:MAX(0.01, due - now)
        target:self selector:@selector(automaticRefresh:) userInfo:nil repeats:NO];
}

- (void)automaticRefresh:(NSTimer *)timer {
    _lastAutomatic = NSProcessInfo.processInfo.systemUptime;
    [self refreshIndexAutomatically:YES];
}

- (void)refreshIndex {
    [self refreshIndexAutomatically:NO];
}

- (void)refreshIndexAutomatically:(BOOL)automatic {
    if (_stopping.load()) return;
    if (_loading) {
        if (automatic) _changed = YES;
        else _manualPending = YES;
        return;
    }
    [_refreshTimer invalidate];
    _refreshTimer = nil;
    _changed = _manualPending = NO;
    _loading = YES;
    _automatic = automatic;
    BOOL restart = _rewatch;
    _rewatch = NO;
    _indexWarning = nil;
    _indexInfo.title = @"Scanning apps and folders...";
    bool notes = _notes.state == NSControlStateValueOn;
    bool initial = !_index;
    fs::path home(NSHomeDirectory().fileSystemRepresentation);
    auto usage = _usage;
    dispatch_group_async(_closing, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSString *message, *warning = nil;
            try {
                auto since = FSEventsGetCurrentEventId();
                std::vector<fs::path> applications{"/Applications", "/System/Applications", home/"Applications"};
                std::vector<fs::path> folders{home/"Desktop", home/"Documents", home/"Downloads"};
                fs::path finder = "/System/Library/CoreServices/Finder.app";
                Scan scan;
                scan.append(applications, true);
                if (fs::is_directory(finder)) scan.items.push_back({finder, true});
                if (initial) {
                    auto apps = std::make_shared<Index>(scan.items, usage);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        self->_index = apps;
                        if (!self->_scope) [self lookup];
                    });
                }
                scan.append(folders, false);
                WatchPlan plan;
                for (auto& root : applications) plan.add(root);
                for (auto& root : folders) plan.add(root);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self watch:plan since:since restart:restart];
                });
                auto index = std::make_shared<Index>(std::move(scan.items), usage);
                dispatch_async(dispatch_get_main_queue(), ^{
                    self->_index = index;
                    self->_indexInfo.title = @"Preparing semantic search...";
                    if (!automatic && !self->_scope) [self lookup];
                });
                auto data = home/"Library/Application Support/Lumen/native";
                auto artifact = Model::artifact(data);
                bool installed = fs::exists(artifact);
                if (installed && !index->items.empty()) {
                    if (!self->_model) self->_model = std::make_shared<Model>(artifact);
                    index->embed(self->_model, data, notes, &self->_stopping);
                }
                std::string summary = std::to_string(index->items.size()) + " items | ";
                summary += installed ? (notes ? "Semantic + notes" : "Semantic + names") : "Names only";
                if (scan.errors) summary += " | " + std::to_string(scan.errors) + " inaccessible";
                message = ns(summary);
            } catch (const std::exception& error) {
                message = warning = [NSString stringWithFormat:@"Index error: %s", error.what()];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_loading = NO;
                self->_indexInfo.title = (self->_stream || self->_watch.directories.empty()) ? message :
                    [message stringByAppendingString:@" | Automatic refresh unavailable"];
                self->_indexWarning = warning;
                if (self->_stopping.load()) return;
                if (self->_manualPending) { [self refreshIndex]; return; }
                if (!self->_scope && !self->_window.previewing)
                    [self lookupPreservingRow:automatic];
                if (self->_changed) [self scheduleRefresh];
            });
        }
    });
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    [self suspendSearch];
    _stopping = true;
    [_refreshTimer invalidate];
    [self stopWatching];
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    // Free the shortcut before a pending indexing job finishes shutting down.
    if (_hotKey) { UnregisterEventHotKey(_hotKey); _hotKey = nullptr; }
    if (_hotKeyHandler) { RemoveEventHandler(_hotKeyHandler); _hotKeyHandler = nullptr; }
    ++_request;
    // Queue the notification after all vnode registrations and cancellations.
    dispatch_group_t closing = _closing;
    dispatch_async(_vnodeQueue, ^{
        dispatch_group_notify(closing, dispatch_get_main_queue(), ^{
            [NSApp replyToApplicationShouldTerminate:YES];
        });
    });
    return NSTerminateLater;
}

- (void)showCommands:(id)sender {
    if (!_window.isVisible || !NSApp.isActive) [self present];
    if (_scope != _catalog) [self push:_catalog];
}

- (void)showAppCommands:(id)sender {
    LMEntry *app = _window.selection;
    if (app.application) [self push:LMAppScope(app, _commands)];
}

- (void)push:(LMEntry *)scope {
    _backStack.push_back([self currentPage]);
    _window.restoreRow = 0;
    [self enter:scope.boundCommand ?: scope text:scope.argument ?: @""];
}

- (void)goBack:(id)sender {
    if ([_window closePreview]) return;
    if (_backStack.empty()) { [self cancelSearch]; return; }
    LMPage previous = _backStack.back();
    _backStack.pop_back();
    _window.restoreRow = previous.row;
    [self enter:previous.scope text:previous.text];
}

- (void)enter:(LMEntry *)scope text:(NSString *)text {
    NSUInteger version = ++_sourceVersion;
    _scope = scope;
    _content = scope == _catalog ? _commands : scope.children;
    _warning = scope == _catalog ? _commandWarning : nil;
    _reading = scope.load != nil;
    [_window setScope:scope];
    _window.field.stringValue = text;
    [_window makeFirstResponder:_window.field];
    [_window.field selectText:nil];
    [self lookup];
    if (!_reading) return;
    dispatch_async(_sources, ^{
        @autoreleasepool {
            NSString *warning = nil;
            NSArray *rows = scope.load(&warning);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (version != self->_sourceVersion) return;
                self->_reading = NO;
                self->_warning = warning;
                self->_content = rows;
                [self lookup];
            });
        }
    });
}

- (void)displayLocal:(NSArray<LMEntry *> *)rows empty:(NSString *)empty preserveRow:(BOOL)preserve {
    LMEntry *selected = _window.selection;
    if (preserve && selected && rows.count) {
        NSUInteger row = [rows indexOfObjectPassingTest:^BOOL(LMEntry *entry, NSUInteger, BOOL *) {
            return selected.url ? [selected.url isEqual:entry.url] : selected == entry;
        }];
        _window.restoreRow = row == NSNotFound ? MIN(_window.selectedRow, NSInteger(rows.count - 1)) : NSInteger(row);
    }
    [_window displayRows:rows empty:empty];
}

- (void)showLocal:(Results)results index:(const std::shared_ptr<Index>&)index
          matches:(NSArray<LMEntry *> *)commands query:(NSString *)query preserveRow:(BOOL)preserve {
    NSMutableArray<LMEntry *> *rows = [NSMutableArray array];
    for (LMEntry *app in _applications) {
        if ([app.title caseInsensitiveCompare:query] == NSOrderedSame ||
            [app.keywords caseInsensitiveCompare:query] == NSOrderedSame) {
            [rows addObject:app];
            commands = @[];
            break;
        }
    }
    for (size_t i = 0; i < results.size; ++i) {
        LMEntry *entry = localEntry(index->items[results.ids[i]]);
        if (![entry.url.path isEqualToString:rows.firstObject.url.path]) [rows addObject:entry];
    }
    NSUInteger offset = 0;
    if (rows.count && [rows.firstObject.title localizedCaseInsensitiveContainsString:query]) offset = 1;
    [rows insertObjects:commands atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(offset, commands.count)]];
    if (results.pending && !rows.count) [_window waitForResults];
    else [self displayLocal:rows empty:_loading && !_automatic ? @"Indexing..." : @"No matching apps, files or commands"
                preserveRow:preserve];
}

- (void)lookup {
    [self lookupPreservingRow:NO];
}

- (void)lookupPreservingRow:(BOOL)preserve {
    if (_suspended || !_window.isVisible || _stopping.load()) return;
    if (preserve && _submittedRevision && _submittedRevision == _request.load()) return;
    uint64_t revision = ++_request;
    NSString *query = [_window.field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (_scope) {
        _window.status = _warning ?: (_scope == _catalog ? @"Extensions" :
            [NSString stringWithFormat:@"%@  /  %@", _scope.detail, _scope.bundleID && _scope.children ? @"Extensions" : _scope.title]);
        if (_reading) { [_window displayRows:@[] empty:@"Loading..."]; return; }
        if (_scope.prompt) {
            NSArray *rows = query.length ? @[_scope] : @[];
            if (query.length && _scope.search && [_scope.bundleID isEqualToString:LMSpotify.bundleIdentifier]) {
                LMEntry *open = [LMSpotify openItem:query] ?: [LMSpotify searchItem:query];
                rows = @[_scope, open];
            }
            [_window displayRows:rows empty:_scope.prompt];
            return;
        }
        auto content = _content;
        NSString *empty = _warning ?: (query.length ? @"No matching results" : @"No items to show");
        if (_scope.bundleID && _scope.children) {
            [_window displayRows:LMAppMatches(_scope, query) empty:empty];
        } else if (content.count < 200 || !query.length) {
            [_window displayRows:LMFilter(content, query, 100) empty:empty];
        } else {
            [_window waitForResults];
            dispatch_async(_queries, ^{
                @autoreleasepool {
                    if (self->_request.load() != revision) return;
                    NSArray *matches = LMFilter(content, query, 100);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self->_request.load() == revision) [self->_window displayRows:matches empty:empty];
                    });
                }
            });
        }
        return;
    }
    NSString *issue = _indexWarning ?: _commandWarning ?: (!_hotKey ? _shortcutInfo.title : nil);
    _window.status = issue ?: (_loading && !_automatic ? @"Indexing..." : @"Lumen");
    if (!query.length) { [_window displayRows:@[] empty:issue]; return; }
    LMEntry *shortcut = LMAliasEntry(_commands, query);
    if (shortcut.argument) {
        [_window displayRows:@[shortcut] empty:nil];
        return;
    }
    auto index = _index;
    std::string text(query.UTF8String);
    auto rows = index ? index->preview(text) : Results{};
    if (shortcut) {
        NSMutableArray *matches = [NSMutableArray arrayWithObject:shortcut];
        for (size_t i = 0; i < rows.size; ++i)
            [matches addObject:localEntry(index->items[rows.ids[i]])];
        [self displayLocal:matches empty:nil preserveRow:preserve];
        return;
    }
    LMEntry *site = [LMChrome websiteForInput:query];
    LMEntry *spotify = [LMSpotify openItem:query];
    if (site || spotify) {
        NSMutableArray *links = [NSMutableArray array];
        if (spotify) [links addObject:spotify];
        if (site) [links addObject:site];
        // A filename such as notes.txt can also look like a bare domain.
        if (![query containsString:@"://"] && !spotify) {
            for (size_t i = 0; i < rows.size; ++i) {
                LMEntry *entry = localEntry(index->items[rows.ids[i]]);
                if ([entry.title caseInsensitiveCompare:query] == NSOrderedSame) [links insertObject:entry atIndex:0];
                else [links addObject:entry];
            }
        }
        [self displayLocal:links empty:nil preserveRow:preserve];
        return;
    }
    NSArray *commands = query.length >= 2 ? LMFilter(_commands, query, 24) : @[];
    if (!preserve || !rows.pending || !_window.selection)
        [self showLocal:rows index:index matches:commands query:query preserveRow:preserve];
    if (!rows.pending) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC), _queries, ^{
        if (self->_request.load() != revision) return;
        try {
            auto results = index->search(text);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_request.load() != revision) return;
                [self showLocal:results index:index matches:commands query:query preserveRow:preserve];
            });
        } catch (const std::exception& error) {
            NSString *message = [NSString stringWithFormat:@"Search error: %s", error.what()];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_request.load() == revision) {
                    self->_window.status = message;
                    if (!self->_window.selection) [self->_window displayRows:@[] empty:message];
                }
            });
        }
    });
}

- (void)controlTextDidChange:(NSNotification *)notification {
    [_window closePreview];
    _window.restoreRow = -1;
    [self lookup];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)editor doCommandBySelector:(SEL)command {
    if (command == @selector(cancelOperation:)) [self goBack:nil];
    else if (command == @selector(insertTab:) && _window.selection.application) [self showAppCommands:nil];
    else if (command == @selector(insertBacktab:) && _scope) [self goBack:nil];
    else if (command == @selector(deleteBackward:) && _scope && !_window.field.stringValue.length) [self goBack:nil];
    else if (command == @selector(insertNewline:)) {
        if ((NSApp.currentEvent.modifierFlags & NSEventModifierFlagCommand) && _window.selection.openInApp)
            [self openInApp:nil];
        else if (NSApp.currentEvent.modifierFlags & NSEventModifierFlagCommand) [self reveal:nil];
        else [self openSelection:nil];
    } else if (command == @selector(moveUp:) || command == @selector(moveDown:))
        [_window moveSelection:command == @selector(moveDown:) ? 1 : -1];
    else return NO;
    return YES;
}

- (void)showActions:(id)sender {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Actions"];
    LMEntry *item = _window.selection;
    if (item) {
        [menu addItemWithTitle:item.actionTitle action:@selector(openSelection:) keyEquivalent:@""].target = self;
        if (item.application && item.url)
            [menu addItemWithTitle:@"App Extensions" action:@selector(showAppCommands:) keyEquivalent:@""].target = self;
        if (item.url.isFileURL)
            [menu addItemWithTitle:@"Reveal in Finder" action:@selector(reveal:) keyEquivalent:@"\r"].target = self;
        if (item.openInApp && item.run)
            [menu addItemWithTitle:@"Open in Spotify" action:@selector(openInApp:) keyEquivalent:@"\r"].target = self;
        if (_window.previewURL)
            [menu addItemWithTitle:_window.previewing ? @"Close Preview" : @"Preview Link"
                            action:@selector(togglePreview:) keyEquivalent:@"y"].target = self;
        if (item.url)
            [menu addItemWithTitle:item.url.isFileURL ? @"Copy Path" : @"Copy Link"
                            action:@selector(copyLocation:) keyEquivalent:@"C"].target = self;
        if (item.closeTab)
            [menu addItemWithTitle:@"Close Tab" action:@selector(closeTab:) keyEquivalent:@""].target = self;
        [menu addItem:NSMenuItem.separatorItem];
    }
    [menu addItemWithTitle:@"Extensions" action:@selector(showCommands:) keyEquivalent:@"e"].target = self;
    [menu addItemWithTitle:@"New Search" action:@selector(newSearch:) keyEquivalent:@"l"].target = self;
    [menu addItemWithTitle:@"Refresh" action:@selector(refresh:) keyEquivalent:@"r"].target = self;
    [_window showMenu:menu];
}

- (void)copyLocation:(id)sender {
    NSURL *url = _window.selection.url;
    if (!url) { NSBeep(); return; }
    NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    BOOL success = [pasteboard setString:url.isFileURL ? url.path : url.absoluteString forType:NSPasteboardTypeString];
    _window.status = success ? @"Copied to clipboard" : @"Could not copy to clipboard";
}

- (void)reveal:(id)sender {
    NSURL *url = _window.selection.url;
    if (!url.isFileURL) { NSBeep(); return; }
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
    [self dismiss];
}

- (void)performAction:(LMAction)action refresh:(BOOL)refresh {
    if (_running) return;
    _running = YES;
    NSUInteger version = _sourceVersion;
    action(_window.selection.argument ?: _window.field.stringValue, ^(NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_running = NO;
            if (error && self->_suspended && version + 1 == self->_sourceVersion)
                self->_resumeNotice = error;
            if (version != self->_sourceVersion) return;
            if (error) {
                self->_window.status = error;
                NSBeep();
            } else if (refresh) [self refresh:nil];
            else [self dismiss];
        });
    });
}

- (void)closeTab:(id)sender {
    LMAction action = _window.selection.closeTab;
    if (action) [self performAction:action refresh:YES];
}

- (void)togglePreview:(id)sender { [_window togglePreview]; }

- (void)openInApp:(id)sender {
    LMAction action = _window.selection.openInApp;
    if (action) [self performAction:action refresh:NO];
}

- (void)rowClicked:(NSTableView *)table {
    if (table.clickedRow < 0 || table.clickedRow != table.selectedRow) return;
    LMEntry *item = _window.selection;
    BOOL single = item.openInApp || item.search || item.boundCommand || [item.kind isEqualToString:@"Website"] ||
        ([item.bundleID isEqualToString:LMSpotify.bundleIdentifier] && (item.application || item.url.isFileURL));
    if (NSApp.currentEvent.clickCount != (single ? 1 : 2)) return;
    if (item.openInApp) [self openInApp:table];
    else [self openSelection:table];
}

- (void)submitSearch:(LMEntry *)item {
    LMEntry *command = item.boundCommand ?: item;
    NSString *text = item.argument ?: [_window.field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    uint64_t revision = ++_request;
    _submittedRevision = revision;
    [_window waitForResults];
    _window.status = [@"Searching " stringByAppendingString:command.detail];
    command.search(text, ^(NSArray<LMEntry *> *rows, NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // macOS can temporarily deactivate the launcher for a Keychain prompt.
            if (error && self->_suspended && revision + 1 == self->_request.load()) {
                self->_resumeNotice = error;
                self->_resumeChoices = rows;
            }
            if (self->_request.load() != revision) return;
            if (error || !rows.count) {
                [self->_window displayRows:rows.count ? rows : @[item] empty:nil];
                self->_window.status = error ?: @"No matches. Try a different name.";
                return;
            }
            LMEntry *matches = [LMEntry title:text detail:command.detail kind:@"Results" symbol:command.symbol];
            matches.children = rows;
            [self push:matches];
        });
    });
}

- (void)openSelection:(id)sender {
    if (_stopping.load()) return;
    LMEntry *item = _window.selection;
    if (!item) return;
    LMEntry *command = item.boundCommand ?: item;
    if (item.application && !item.url) {
        [self showAppCommands:nil];
    } else if (command.load || (item.prompt && _scope != item)) {
        [self push:item];
    } else if (command.search) {
        [self submitSearch:item];
    } else if (command.run) {
        [self performAction:command.run refresh:NO];
    } else if (item.openInApp) {
        [self openInApp:nil];
    } else if ([NSWorkspace.sharedWorkspace openURL:item.url]) {
        if (item.url.isFileURL) {
            _usage->record(item.url.path.fileSystemRepresentation);
            dispatch_group_async(_closing, _writes, ^{
                if (!self->_usage->save(self->_usageFile)) NSLog(@"Could not save local usage history");
            });
        }
        [self dismiss];
    } else _window.status = @"Could not open the selected item. Press Command-R to refresh.";
}
@end

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        __attribute__((objc_precise_lifetime)) Launcher *delegate = [Launcher new];
        NSApp.delegate = delegate;
        [NSApp run];
    }
    return 0;
}
