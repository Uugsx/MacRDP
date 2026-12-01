#import <Cocoa/Cocoa.h>

typedef void (^ConnectionDialogCompletionHandler)(BOOL connected, NSDictionary *options);

@interface ConnectionDialog : NSWindowController <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate>

@property (nonatomic, copy) ConnectionDialogCompletionHandler completionHandler;

+ (void)showWithCompletionHandler:(ConnectionDialogCompletionHandler)handler;

@end
