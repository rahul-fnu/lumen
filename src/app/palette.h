#import "extensions/commands.h"

@protocol LMPaletteTarget <NSTextFieldDelegate>
- (void)openSelection:(id)sender;
- (void)showCommands:(id)sender;
- (void)showAppCommands:(id)sender;
- (void)rowClicked:(NSTableView *)table;
- (void)openInApp:(id)sender;
- (void)togglePreview:(id)sender;
- (void)goBack:(id)sender;
- (void)showActions:(id)sender;
@end

@interface LMPalette : NSPanel <NSTableViewDelegate, NSTableViewDataSource>
@property(readonly) NSTextField *field;
@property(readonly) LMEntry *selection;
@property(readonly) NSInteger selectedRow;
@property NSInteger restoreRow;
@property(readonly) NSURL *previewURL;
@property(readonly) BOOL previewing;
@property(copy) NSString *status;
- (instancetype)initWithTarget:(id<LMPaletteTarget>)target;
- (void)present;
- (void)focusSearch;
- (void)setScope:(LMEntry *)scope;
- (void)waitForResults;
- (void)displayRows:(NSArray<LMEntry *> *)rows empty:(NSString *)message;
- (void)moveSelection:(NSInteger)step;
- (void)showMenu:(NSMenu *)menu;
- (void)togglePreview;
- (BOOL)closePreview;
@end
