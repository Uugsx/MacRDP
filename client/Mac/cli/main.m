//
//  main.m
//  MacClient2
//
//  Created by Benoît et Kathy on 2013-05-08.
//
//

#import <Cocoa/Cocoa.h>
#import "AppDelegate.h"
#include <freerdp/client/cmdline.h>

static void MRDPUncaughtExceptionHandler(NSException *exception)
{
	NSString *msg = [NSString stringWithFormat:@"CRASH EXCEPTION: %@\nReason: %@\nUserInfo: %@\nStack:\n%@\n",
	                 [exception name], [exception reason], [exception userInfo], [[exception callStackSymbols] componentsJoinedByString:@"\n"]];
	NSLog(@"%@", msg);
	[msg writeToFile:@"/tmp/mrdp_crash.log" atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

int main(int argc, char *argv[])
{
	@autoreleasepool {
		NSSetUncaughtExceptionHandler(&MRDPUncaughtExceptionHandler);
		freerdp_client_warn_deprecated(argc, argv);
		NSMutableArray *commandLineArguments = [NSMutableArray arrayWithCapacity:(NSUInteger)argc];
		for (int i = 0; i < argc; i++)
		{
			NSString *argument = [NSString stringWithUTF8String:argv[i]];
			if (argument)
				[commandLineArguments addObject:argument];
		}
		for (int i = 0; i < argc; i++)
		{
			char *ctemp = argv[i];
			size_t length = strlen(ctemp);
			if (length >= 3 &&
			    (memcmp(ctemp, "/p:", 3) == 0 || memcmp(ctemp, "-p:", 3) == 0))
			{
				memset(ctemp + 3, '*', length - 3);
			}
		}

		NSApplication *app = [NSApplication sharedApplication];
		[app setActivationPolicy:NSApplicationActivationPolicyRegular];

		NSMenu *menubar = [[NSMenu alloc] init];

		NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
		[menubar addItem:appMenuItem];
		NSMenu *appMenu = [[NSMenu alloc] init];
		NSMenuItem *quitMenuItem = [[NSMenuItem alloc] initWithTitle:@"Quit MacRDP"
		                                                      action:@selector(terminate:)
		                                               keyEquivalent:@"q"];
		NSMenuItem *updateMenuItem = [[NSMenuItem alloc] initWithTitle:@"Проверить обновления…"
		                                                        action:@selector(checkForUpdates:)
		                                                 keyEquivalent:@""];
		NSMenuItem *newConnItem = [[NSMenuItem alloc] initWithTitle:@"Новое подключение"
		                                                    action:@selector(newConnection:)
		                                             keyEquivalent:@"n"];
		[appMenu addItem:newConnItem];
		[appMenu addItem:[NSMenuItem separatorItem]];
		[appMenu addItem:updateMenuItem];
		[appMenu addItem:[NSMenuItem separatorItem]];
		[appMenu addItem:quitMenuItem];
		[appMenuItem setSubmenu:appMenu];

		NSMenuItem *editMenuItem = [[NSMenuItem alloc] init];
		[menubar addItem:editMenuItem];
		NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
		[editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
		[editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
		[editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
		[editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
		[editMenuItem setSubmenu:editMenu];

		[app setMainMenu:menubar];

		AppDelegate *delegate = [[AppDelegate alloc] init];
		delegate.commandLineArguments = commandLineArguments;
		[app setDelegate:delegate];
		[updateMenuItem setTarget:delegate];
		[newConnItem setTarget:delegate];

		[app run];
	}
	return 0;
}
