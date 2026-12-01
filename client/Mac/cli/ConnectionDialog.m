#import "ConnectionDialog.h"
#import "KeychainStore.h"
#import "RDPProfileImporter.h"
#import "MacRDPThumbnailStore.h"

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <stdint.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

static ConnectionDialog *activeConnectionDialog = nil;

/* MACRDP_BACKGROUND=1 opens the window behind the active app (used for
 * automated checks so they do not take focus from the user). */
static void MRDPActivateApplication(void)
{
	if (!getenv("MACRDP_BACKGROUND"))
		[NSApp activateIgnoringOtherApps:YES];
}

typedef NS_ENUM(NSInteger, MRDPConnectionFilter)
{
	MRDPConnectionFilterAll = 0,
	MRDPConnectionFilterFavorites = 1,
	MRDPConnectionFilterRecent = 2,
	MRDPConnectionFilterGroup = 3,
	MRDPConnectionFilterApps = 4
};

typedef NS_ENUM(NSInteger, MRDPThemeMode)
{
	MRDPThemeModeSystem = 0,
	MRDPThemeModeLight = 1,
	MRDPThemeModeDark = 2
};

static MRDPThemeMode gMRDPThemeMode = MRDPThemeModeLight;
static NSString *const MRDPThemeDefaultsKey = @"MacRDP_ThemeModeV3";

static BOOL MRDPHasLiquidGlass(void)
{
	if (@available(macOS 14.0, *))
		return YES;
	return NO;
}

static BOOL MRDPHasNativeGlass(void)
{
	if (@available(macOS 26.0, *))
		return YES;
	return NO;
}

@interface MRDPFlippedView : NSView
@end

@implementation MRDPFlippedView

- (BOOL)isFlipped
{
	return YES;
}

@end

static BOOL MRDPIsDarkTheme(void)
{
	if (gMRDPThemeMode == MRDPThemeModeDark)
		return YES;
	if (gMRDPThemeMode == MRDPThemeModeLight)
		return NO;
	if (@available(macOS 10.14, *))
	{
		NSString *match = [[[NSApp effectiveAppearance]
			bestMatchFromAppearancesWithNames:@[ NSAppearanceNameDarkAqua, NSAppearanceNameAqua ]]
			lowercaseString];
		return [match isEqualToString:[NSAppearanceNameDarkAqua lowercaseString]];
	}
	return NO;
}

static NSColor *MRDPColor(CGFloat red, CGFloat green, CGFloat blue)
{
	return [NSColor colorWithCalibratedRed:red green:green blue:blue alpha:1.0];
}

static NSColor *MRDPColorWithAlpha(CGFloat red, CGFloat green, CGFloat blue, CGFloat alpha)
{
	return [NSColor colorWithCalibratedRed:red green:green blue:blue alpha:alpha];
}

static NSColor *MRDPBackgroundColor(void)
{
	return [NSColor clearColor];
}

static NSString *MRDPPluralString(NSUInteger count, NSString *one, NSString *few, NSString *many)
{
	NSUInteger n = count % 100;
	if (n >= 11 && n <= 19)
		return [NSString stringWithFormat:@"%lu %@", (unsigned long)count, many];
	NSUInteger rem = n % 10;
	if (rem == 1)
		return [NSString stringWithFormat:@"%lu %@", (unsigned long)count, one];
	if (rem >= 2 && rem <= 4)
		return [NSString stringWithFormat:@"%lu %@", (unsigned long)count, few];
	return [NSString stringWithFormat:@"%lu %@", (unsigned long)count, many];
}

static NSColor *MRDPSurfaceColor(void)
{
	if (MRDPIsDarkTheme())
		return [NSColor colorWithCalibratedWhite:1.0 alpha:0.07];
	return [NSColor colorWithCalibratedWhite:1.0 alpha:0.55];
}

static NSColor *MRDPBorderColor(void)
{
	if (MRDPIsDarkTheme())
		return [NSColor colorWithCalibratedWhite:1.0 alpha:0.12];
	return [NSColor colorWithCalibratedWhite:0.0 alpha:0.09];
}

static NSColor *MRDPTextColor(void)
{
	return [NSColor labelColor];
}

static NSColor *MRDPSecondaryTextColor(void)
{
	return [NSColor secondaryLabelColor];
}

static NSColor *MRDPAccentColor(void)
{
	if (MRDPIsDarkTheme())
		return [NSColor colorWithCalibratedRed:0.20 green:0.52 blue:0.88 alpha:1.0];
	return [NSColor colorWithCalibratedRed:0.10 green:0.44 blue:0.84 alpha:1.0];
}

static NSColor *MRDPSelectionColor(void)
{
	return [[MRDPAccentColor() colorWithAlphaComponent:0.18] retain];
}

static NSColor *MRDPAccentButtonColor(void)
{
	if (MRDPIsDarkTheme())
		return [NSColor colorWithCalibratedRed:0.18 green:0.48 blue:0.86 alpha:0.92];
	return [NSColor colorWithCalibratedRed:0.12 green:0.44 blue:0.84 alpha:0.95];
}

static NSColor *MRDPSuccessColor(void)
{
	return [NSColor systemGreenColor];
}

static NSColor *MRDPErrorColor(void)
{
	return [NSColor systemRedColor];
}

static NSView *MRDPCreateSidebarBackdrop(NSRect frame)
{
	NSVisualEffectView *sidebar = [[[NSVisualEffectView alloc] initWithFrame:frame] autorelease];
	[sidebar setMaterial:NSVisualEffectMaterialSidebar];
	[sidebar setBlendingMode:NSVisualEffectBlendingModeBehindWindow];
	[sidebar setState:NSVisualEffectStateActive];
	[sidebar setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
	return sidebar;
}

static NSImage *MRDPSystemImage(NSString *name, NSString *description)
{
	if (@available(macOS 11.0, *))
		return [NSImage imageWithSystemSymbolName:name accessibilityDescription:description];
	return nil;
}

static NSTextField *MRDPLabel(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color)
{
	NSTextField *label = [[NSTextField alloc] initWithFrame:NSZeroRect];
	[label setStringValue:text ? text : @""];
	[label setFont:[NSFont systemFontOfSize:size weight:weight]];
	[label setTextColor:color ? color : [NSColor labelColor]];
	[label setBordered:NO];
	[label setDrawsBackground:NO];
	[label setEditable:NO];
	[label setSelectable:NO];
	[label setLineBreakMode:NSLineBreakByTruncatingTail];
	return [label autorelease];
}

@interface MRDPButtonCell : NSButtonCell
@property (nonatomic, assign) CGFloat contentLeftPadding;
@property (nonatomic, assign) BOOL centerContent;
@end

@implementation MRDPButtonCell

- (instancetype)initTextCell:(NSString *)str
{
	self = [super initTextCell:str];
	if (self)
	{
		_contentLeftPadding = 0.0;
		_centerContent = NO;
	}
	return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
	self = [super initWithCoder:coder];
	if (self)
	{
		_contentLeftPadding = 0.0;
		_centerContent = NO;
	}
	return self;
}

- (id)copyWithZone:(NSZone *)zone
{
	MRDPButtonCell *c = [super copyWithZone:zone];
	c->_contentLeftPadding = _contentLeftPadding;
	c->_centerContent = _centerContent;
	return c;
}

- (NSSize)mrdpIconSize
{
	if (!self.image)
		return NSZeroSize;
	NSSize s = [self.image size];
	if (s.width <= 0 || s.height <= 0)
		return NSMakeSize(15, 15);
	CGFloat maxSide = 15.0;
	if (s.width > maxSide || s.height > maxSide)
	{
		CGFloat scale = maxSide / MAX(s.width, s.height);
		return NSMakeSize(ceil(s.width * scale), ceil(s.height * scale));
	}
	return s;
}

- (NSRect)imageRectForBounds:(NSRect)rect
{
	if (!self.image)
		return NSZeroRect;

	NSSize iconSize = [self mrdpIconSize];
	CGFloat iconW = iconSize.width;
	CGFloat iconH = iconSize.height;
	CGFloat originY = floor((rect.size.height - iconH) / 2.0);

	if (self.title && [self.title length] > 0)
	{
		if (self.centerContent)
		{
			NSDictionary *attrs = @{ NSFontAttributeName: self.font ? self.font : [NSFont systemFontOfSize:12] };
			NSSize titleSize = [self.title sizeWithAttributes:attrs];
			CGFloat spacing = 6.0;
			CGFloat totalW = iconW + spacing + ceil(titleSize.width);
			CGFloat startX = floor((rect.size.width - totalW) / 2.0);
			if (startX < 8.0)
				startX = 8.0;
			return NSMakeRect(startX, originY, iconW, iconH);
		}
		else
		{
			CGFloat pad = self.contentLeftPadding > 0 ? self.contentLeftPadding : 14.0;
			return NSMakeRect(pad, originY, iconW, iconH);
		}
	}
	else
	{
		CGFloat originX = floor((rect.size.width - iconW) / 2.0);
		return NSMakeRect(originX, originY, iconW, iconH);
	}
}

- (NSRect)titleRectForBounds:(NSRect)rect
{
	if (!self.title || [self.title length] == 0)
		return NSZeroRect;

	NSDictionary *attrs = @{ NSFontAttributeName: self.font ? self.font : [NSFont systemFontOfSize:12] };
	NSSize titleSize = [self.title sizeWithAttributes:attrs];
	CGFloat titleW = ceil(titleSize.width);
	CGFloat titleH = ceil(titleSize.height);
	CGFloat originY = floor((rect.size.height - titleH) / 2.0);

	if (self.image)
	{
		NSRect imgRect = [self imageRectForBounds:rect];
		CGFloat spacing = 6.0;
		CGFloat textX = NSMaxX(imgRect) + spacing;
		CGFloat availW = MAX(0, rect.size.width - textX - 8.0);
		return NSMakeRect(textX, originY, MIN(availW, titleW), titleH);
	}
	else
	{
		if (self.centerContent || self.alignment == NSTextAlignmentCenter)
		{
			CGFloat textX = floor((rect.size.width - titleW) / 2.0);
			if (textX < 8.0)
				textX = 8.0;
			return NSMakeRect(textX, originY, MIN(rect.size.width - 16.0, titleW), titleH);
		}
		else
		{
			CGFloat pad = self.contentLeftPadding > 0 ? self.contentLeftPadding : 14.0;
			CGFloat availW = MAX(0, rect.size.width - pad - 8.0);
			return NSMakeRect(pad, originY, MIN(availW, titleW), titleH);
		}
	}
}

@end

@interface MRDPPaddedButton : NSButton
@property (nonatomic, assign) CGFloat contentLeftPadding;
@property (nonatomic, assign) BOOL centerContent;
@end

@implementation MRDPPaddedButton

+ (Class)cellClass
{
	return [MRDPButtonCell class];
}

- (void)setContentLeftPadding:(CGFloat)padding
{
	_contentLeftPadding = padding;
	if ([[self cell] isKindOfClass:[MRDPButtonCell class]])
		((MRDPButtonCell *)[self cell]).contentLeftPadding = padding;
	[self setNeedsDisplay:YES];
}

- (void)setCenterContent:(BOOL)center
{
	_centerContent = center;
	if ([[self cell] isKindOfClass:[MRDPButtonCell class]])
		((MRDPButtonCell *)[self cell]).centerContent = center;
	[self setNeedsDisplay:YES];
}

@end

static void MRDPStyleButton(NSButton *button, BOOL accent)
{
	[button setFocusRingType:NSFocusRingTypeExterior];
	[button setWantsLayer:YES];
	CALayer *layer = [button layer];

	if (accent)
	{
		[button setBordered:NO];
		[layer setCornerRadius:10.0];
		[layer setBorderWidth:0.5];
		[layer setBorderColor:[[NSColor colorWithCalibratedWhite:1.0 alpha:0.25] CGColor]];
		[layer setBackgroundColor:[MRDPAccentButtonColor() CGColor]];
		[button setContentTintColor:[NSColor whiteColor]];
		[button setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]];
	}
	else
	{
		[button setBordered:NO];
		[layer setCornerRadius:8.0];
		[layer setBorderWidth:0.5];
		[layer setBorderColor:[MRDPBorderColor() CGColor]];
		[layer setBackgroundColor:[MRDPSurfaceColor() CGColor]];
		[button setContentTintColor:MRDPTextColor()];
		[button setFont:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium]];
	}
}

static void MRDPStyleDestructiveButton(NSButton *button)
{
	[button setBordered:NO];
	[button setFocusRingType:NSFocusRingTypeExterior];
	[button setWantsLayer:YES];
	CALayer *layer = [button layer];
	[layer setCornerRadius:8.0];
	[layer setBorderWidth:0.5];
	[layer setBorderColor:[[MRDPErrorColor() colorWithAlphaComponent:0.35] CGColor]];
	[layer setBackgroundColor:[[MRDPErrorColor() colorWithAlphaComponent:0.10] CGColor]];
	[button setContentTintColor:MRDPErrorColor()];
	[button setFont:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium]];
}

static MRDPPaddedButton *MRDPButton(NSString *title, NSString *symbol, id target, SEL action)
{
	MRDPPaddedButton *button = [[MRDPPaddedButton alloc] initWithFrame:NSZeroRect];
	[button setTitle:title ? title : @""];
	[button setTarget:target];
	[button setAction:action];
	[button setFont:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium]];
	[button setImagePosition:NSImageLeft];
	[button setImageScaling:NSImageScaleProportionallyDown];
	if (symbol)
		[button setImage:MRDPSystemImage(symbol, title)];
	MRDPStyleButton(button, NO);
	return [button autorelease];
}

static void MRDPStyleEditorField(NSTextField *field)
{
	[field setBezeled:YES];
	[field setBezelStyle:NSTextFieldRoundedBezel];
	[field setDrawsBackground:YES];
	[field setFocusRingType:NSFocusRingTypeDefault];
}

static void MRDPStylePopup(NSPopUpButton *popup)
{
	[popup setBordered:YES];
	[popup setBezelStyle:NSBezelStyleRounded];
	[popup setContentTintColor:MRDPTextColor()];
}

@interface MRDPProfileRowView : NSTableRowView
@end

@implementation MRDPProfileRowView

- (instancetype)initWithFrame:(NSRect)frame
{
	self = [super initWithFrame:frame];
	if (self)
	{
		[self setBackgroundColor:[NSColor clearColor]];
	}
	return self;
}

- (void)setSelected:(BOOL)selected
{
	[super setSelected:selected];
	[self setNeedsDisplay:YES];
}

- (void)drawBackgroundInRect:(NSRect)dirtyRect
{
	NSRect bounds = [self bounds];
	NSRect clearRect = NSIntersectionRect(dirtyRect, bounds);
	if (!NSIsEmptyRect(clearRect))
		NSRectFillUsingOperation(clearRect, NSCompositingOperationClear);

	const CGFloat cardLeftInset = 8.0;
	const CGFloat cardRightInset = 14.0;
	const CGFloat cardVerticalInset = 3.0;
	NSRect cardRect = NSMakeRect(bounds.origin.x + cardLeftInset,
	                             bounds.origin.y + cardVerticalInset,
	                             MAX(0.0, bounds.size.width - cardLeftInset - cardRightInset),
	                             MAX(0.0, bounds.size.height - cardVerticalInset * 2.0));
	NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:cardRect xRadius:10 yRadius:10];
	BOOL selected = self.selected;
	NSTableView *tableView = nil;
	for (NSView *view = self; view; view = [view superview])
	{
		if ([view isKindOfClass:[NSTableView class]])
		{
			tableView = (NSTableView *)view;
			break;
		}
	}
	if (tableView)
	{
		NSInteger row = [tableView rowForView:self];
		if (row >= 0)
			selected = [[tableView selectedRowIndexes] containsIndex:(NSUInteger)row];
	}

	if (selected)
	{
		[[MRDPAccentColor() colorWithAlphaComponent:0.16] setFill];
		[path fill];
	}
	else
	{
		/* Unselected rows are separated by a hairline only. */
		[MRDPBorderColor() setFill];
		NSRectFill(NSMakeRect(NSMinX(cardRect) + 12.0, NSMaxY(bounds) - 1.0, MAX(0.0, cardRect.size.width - 24.0), 1.0));
	}
}

- (void)drawSelectionInRect:(NSRect)dirtyRect
{
	[self drawBackgroundInRect:dirtyRect];
}

@end

static NSString *MRDPString(id value)
{
	return [value isKindOfClass:[NSString class]] ? value : @"";
}

static void MRDPSetDefault(NSMutableDictionary *profile, NSString *key, id value)
{
	if (![profile objectForKey:key] && value)
		[profile setObject:value forKey:key];
}

static void MRDPEnsureProfileDefaults(NSMutableDictionary *profile)
{
	if (![profile objectForKey:@"id"])
		[profile setObject:[[NSUUID UUID] UUIDString] forKey:@"id"];
	MRDPSetDefault(profile, @"name", @"Новое подключение");
	MRDPSetDefault(profile, @"server", @"");
	MRDPSetDefault(profile, @"username", @"");
	MRDPSetDefault(profile, @"domain", @"");
	MRDPSetDefault(profile, @"group", @"Личные");
	MRDPSetDefault(profile, @"favorite", @NO);
	MRDPSetDefault(profile, @"fullscreen", @NO);
	MRDPSetDefault(profile, @"retina", @YES);
	MRDPSetDefault(profile, @"smoothGfx", @YES);
	MRDPSetDefault(profile, @"sound", @YES);
	MRDPSetDefault(profile, @"clipboard", @YES);
	MRDPSetDefault(profile, @"smartSizing", @YES);
	MRDPSetDefault(profile, @"dynamicResolution", @YES);
	MRDPSetDefault(profile, @"resolution", @"window");
	/* Older profiles stored this option under smoothGfx. Preserve it before
	 * creating the new key so existing sessions do not silently lose RDPGFX. */
	if (![profile objectForKey:@"hardware"] && [profile objectForKey:@"smoothGfx"])
		profile[@"hardware"] = profile[@"smoothGfx"];
	MRDPSetDefault(profile, @"hardware", @YES);
	MRDPSetDefault(profile, @"networkAutoDetect", @YES);
	MRDPSetDefault(profile, @"lowBandwidth", @NO);
	MRDPSetDefault(profile, @"disableWallpaper", @NO);
	MRDPSetDefault(profile, @"disableAnimations", @NO);
	MRDPSetDefault(profile, @"qualityPreset", @"balanced");
}

static BOOL MRDPParseServerAddress(NSString *address, NSString **host, uint32_t *port)
{
	if (![address isKindOfClass:[NSString class]] || [address length] == 0 || !host || !port)
		return NO;

	NSString *parsedHost = address;
	NSString *portString = nil;
	NSUInteger firstColon = [address rangeOfString:@":"].location;
	NSUInteger lastColon = [address rangeOfString:@":" options:NSBackwardsSearch].location;

	if ([address hasPrefix:@"["])
	{
		NSRange closingBracket = [address rangeOfString:@"]"];
		if (closingBracket.location == NSNotFound || closingBracket.location <= 1)
			return NO;

		parsedHost = [address substringWithRange:NSMakeRange(1, closingBracket.location - 1)];
		if (closingBracket.location + 1 < [address length])
		{
			if ([address characterAtIndex:closingBracket.location + 1] != ':')
				return NO;
			portString = [address substringFromIndex:closingBracket.location + 2];
		}
	}
	else if (firstColon != NSNotFound && firstColon == lastColon)
	{
		if (firstColon == 0 || firstColon + 1 >= [address length])
			return NO;
		parsedHost = [address substringToIndex:firstColon];
		portString = [address substringFromIndex:firstColon + 1];
	}

	if (portString)
	{
		if ([portString length] == 0 ||
		    [portString rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound)
			return NO;

		NSInteger parsedPort = [portString integerValue];
		if (parsedPort < 1 || parsedPort > UINT16_MAX)
			return NO;
		*port = (uint32_t)parsedPort;
	}
	else
	{
		*port = 3389;
	}

	if ([parsedHost length] == 0)
		return NO;

	*host = parsedHost;
	return YES;
}

static BOOL MRDPProbeServer(NSString *address, NSUInteger *latencyMilliseconds)
{
	NSString *host = nil;
	uint32_t port = 3389;
	if (!MRDPParseServerAddress(address, &host, &port))
		return NO;

	NSString *service = [NSString stringWithFormat:@"%u", port];
	struct addrinfo hints;
	memset(&hints, 0, sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;
	hints.ai_protocol = IPPROTO_TCP;

	struct addrinfo *results = NULL;
	if (getaddrinfo([host UTF8String], [service UTF8String], &hints, &results) != 0)
		return NO;

	BOOL connected = NO;
	NSTimeInterval startTime = [NSDate timeIntervalSinceReferenceDate];
	for (struct addrinfo *candidate = results; candidate && !connected; candidate = candidate->ai_next)
	{
		int socketFD = socket(candidate->ai_family, candidate->ai_socktype, candidate->ai_protocol);
		if (socketFD < 0)
			continue;

		int flags = fcntl(socketFD, F_GETFL, 0);
		if (flags >= 0)
			(void)fcntl(socketFD, F_SETFL, flags | O_NONBLOCK);

		int connectResult = connect(socketFD, candidate->ai_addr, candidate->ai_addrlen);
		if (connectResult == 0)
		{
			connected = YES;
		}
		else if (errno == EINPROGRESS)
		{
			fd_set writeSet;
			FD_ZERO(&writeSet);
			FD_SET(socketFD, &writeSet);
			struct timeval timeout = { 2, 0 };
			int selectResult = select(socketFD + 1, NULL, &writeSet, NULL, &timeout);
			if (selectResult > 0 && FD_ISSET(socketFD, &writeSet))
			{
				int socketError = 0;
				socklen_t socketErrorLength = sizeof(socketError);
				if (getsockopt(socketFD, SOL_SOCKET, SO_ERROR, &socketError, &socketErrorLength) == 0 &&
				    socketError == 0)
					connected = YES;
			}
		}

		close(socketFD);
	}

	freeaddrinfo(results);
	if (connected && latencyMilliseconds)
	{
		NSTimeInterval elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
		*latencyMilliseconds = (NSUInteger)MAX(1.0, elapsed * 1000.0);
	}
	return connected;
}

typedef NS_ENUM(NSInteger, MRDPViewMode)
{
	MRDPViewModeGrid = 0,
	MRDPViewModeList = 1
};

typedef NS_ENUM(NSInteger, MRDPSortMode)
{
	MRDPSortModeManual = 0,
	MRDPSortModeName = 1,
	MRDPSortModeRecent = 2
};

typedef NS_ENUM(NSInteger, MRDPStatusFilter)
{
	MRDPStatusFilterAll = 0,
	MRDPStatusFilterAvailable = 1,
	MRDPStatusFilterUnreachable = 2,
	MRDPStatusFilterUnchecked = 3
};

typedef NS_ENUM(NSInteger, MRDPSettingsSection)
{
	MRDPSettingsSectionGeneral = 0,
	MRDPSettingsSectionCredentials = 1,
	MRDPSettingsSectionDisplay = 2,
	MRDPSettingsSectionFullscreen = 3,
	MRDPSettingsSectionResources = 4,
	MRDPSettingsSectionPerformance = 5,
	MRDPSettingsSectionKeyboard = 6,
	MRDPSettingsSectionAppearance = 7
};

static NSString *const MRDPViewModeDefaultsKey = @"MacRDP_ViewMode";
static NSString *const MRDPSortModeDefaultsKey = @"MacRDP_SortMode";
static NSString *const MRDPToolbarIdentifier = @"MacRDP.MainToolbar";
static NSString *const MRDPToolbarSidebarItem = @"MacRDP.Toolbar.Sidebar";
static NSString *const MRDPToolbarAddItem = @"MacRDP.Toolbar.Add";
static NSString *const MRDPToolbarViewItem = @"MacRDP.Toolbar.View";
static NSString *const MRDPToolbarSortItem = @"MacRDP.Toolbar.Sort";
static NSString *const MRDPToolbarFilterItem = @"MacRDP.Toolbar.Filter";
static NSString *const MRDPToolbarSettingsItem = @"MacRDP.Toolbar.Settings";
static NSString *const MRDPToolbarSearchItem = @"MacRDP.Toolbar.Search";
static const CGFloat MRDPSettingsSidebarWidth = 220.0;
static const CGFloat MRDPCardSpacing = 18.0;
static const CGFloat MRDPCardMinimumWidth = 200.0;
static const CGFloat MRDPGridPadding = 24.0;

/* Each entry: title, SF Symbol, badge color. The order matches MRDPSettingsSection. */
static NSArray *MRDPSettingsSections(void)
{
	return @[
		@[ @"Общие", @"gearshape.fill", [NSColor systemGrayColor] ],
		@[ @"Учётные данные", @"key.fill", [NSColor systemOrangeColor] ],
		@[ @"Экран", @"display", [NSColor systemBlueColor] ],
		@[ @"Полный экран", @"arrow.up.left.and.arrow.down.right", [NSColor systemGreenColor] ],
		@[ @"Ресурсы", @"speaker.wave.2.fill", [NSColor systemRedColor] ],
		@[ @"Скорость", @"speedometer", [NSColor systemTealColor] ],
		@[ @"Клавиатура", @"keyboard", [NSColor systemBrownColor] ],
		@[ @"Оформление", @"paintbrush.fill", [NSColor systemPinkColor] ]
	];
}

static NSUInteger MRDPStableHash(NSString *text)
{
	const char *bytes = [text UTF8String];
	NSUInteger hash = 5381;
	while (bytes && *bytes)
	{
		hash = ((hash << 5) + hash) + (unsigned char)*bytes;
		bytes++;
	}
	return hash;
}

static void MRDPStyleRowCard(NSView *row)
{
	[row setWantsLayer:YES];
	CALayer *layer = [row layer];
	[layer setCornerRadius:10.0];
	[layer setBackgroundColor:[MRDPSurfaceColor() CGColor]];
	[layer setBorderWidth:0.5];
	[layer setBorderColor:[MRDPBorderColor() CGColor]];
}

@class MRDPProfileCardView;

@interface ConnectionDialog () <NSToolbarDelegate>

@property (nonatomic, retain) NSMutableArray *profiles;
@property (nonatomic, assign) NSInteger selectedIndex;
@property (nonatomic, assign) NSInteger filterMode;
@property (nonatomic, retain) NSString *selectedGroup;
@property (nonatomic, retain) NSString *passwordDraft;
@property (nonatomic, retain) NSMutableDictionary *passwordCache;
@property (nonatomic, assign) NSUInteger passwordLoadGeneration;
@property (nonatomic, assign) NSUInteger probeGeneration;
@property (nonatomic, assign) BOOL passwordReady;
@property (nonatomic, assign) BOOL passwordDirty;
@property (nonatomic, assign) BOOL closingForConnection;
@property (nonatomic, assign) BOOL passwordStoreFailed;
@property (nonatomic, assign) BOOL probeRunning;
@property (nonatomic, assign) BOOL connectInProgress;
/* The profile the user chose last; restored when a filter hides it for a while. */
@property (nonatomic, copy) NSString *preferredProfileIdentifier;
/* profile id -> @YES/@NO: whether a password item exists in the keychain. */
@property (nonatomic, retain) NSMutableDictionary *passwordPresence;
/* profile id -> NSImage, or NSNull when there is no session snapshot. */
@property (nonatomic, retain) NSMutableDictionary *thumbnailCache;
@property (nonatomic, retain) NSArray *sidebarCountLabels;
@property (nonatomic, retain) NSImageView *emptyStateIcon;
@property (nonatomic, retain) NSTextField *emptyStateDetailLabel;
@property (nonatomic, retain) NSButton *emptyStateButton;
@property (nonatomic, retain) NSSwitch *thumbnailsSwitch;
@property (nonatomic, retain) NSTextField *passwordStatusLabel;
@property (nonatomic, retain) NSButton *forgetPasswordButton;
@property (nonatomic, assign) NSInteger activeInspectorTab;
@property (nonatomic, assign) MRDPThemeMode themeMode;
@property (nonatomic, assign) NSInteger viewMode;
@property (nonatomic, assign) NSInteger sortMode;
@property (nonatomic, assign) NSInteger statusFilter;

/* Main window */
@property (nonatomic, retain) NSSplitViewController *splitController;
@property (nonatomic, retain) NSView *sidebarView;
@property (nonatomic, retain) NSView *mainView;
@property (nonatomic, retain) NSView *groupContainer;
@property (nonatomic, retain) NSTextField *groupsLabel;
@property (nonatomic, retain) NSTextField *sidebarCountLabel;
@property (nonatomic, retain) NSTextField *listTitleLabel;
@property (nonatomic, retain) NSTextField *listCountLabel;
@property (nonatomic, retain) NSView *listFooterView;
@property (nonatomic, retain) NSTextField *listFooterStatusLabel;
@property (nonatomic, retain) NSTextField *listFooterMetaLabel;
@property (nonatomic, retain) NSTextField *toolbarStatusLabel;
@property (nonatomic, retain) NSTextField *emptyStateLabel;
@property (nonatomic, retain) NSSearchField *searchField;
@property (nonatomic, retain) NSTableView *tableView;
@property (nonatomic, retain) NSScrollView *profileScrollView;
@property (nonatomic, retain) NSScrollView *gridScrollView;
@property (nonatomic, retain) NSView *gridView;
@property (nonatomic, retain) NSMutableArray *cardViews;
@property (nonatomic, retain) NSSegmentedControl *viewModeControl;
@property (nonatomic, retain) NSMenu *sortMenu;
@property (nonatomic, retain) NSMenu *filterMenu;
@property (nonatomic, retain) MRDPPaddedButton *allFilterButton;
@property (nonatomic, retain) MRDPPaddedButton *favoriteFilterButton;
@property (nonatomic, retain) MRDPPaddedButton *recentFilterButton;
@property (nonatomic, retain) MRDPPaddedButton *appsFilterButton;
@property (nonatomic, retain) MRDPPaddedButton *settingsButton;
@property (nonatomic, retain) NSArray *groupButtons;

/* Settings window */
@property (nonatomic, retain) NSWindow *settingsWindow;
@property (nonatomic, retain) NSView *settingsSidebarView;
@property (nonatomic, retain) NSScrollView *settingsSectionScrollView;
@property (nonatomic, retain) NSTableView *settingsSectionTable;
@property (nonatomic, retain) NSView *inspectorPane;
@property (nonatomic, retain) NSView *inspectorSeparator;
@property (nonatomic, retain) NSView *inspectorContentView;
@property (nonatomic, retain) NSScrollView *inspectorScrollView;
@property (nonatomic, retain) NSTextField *headerTitleLabel;
@property (nonatomic, retain) NSTextField *headerSubtitleLabel;
@property (nonatomic, retain) NSTextField *inspectorStatusLabel;
@property (nonatomic, retain) NSTextField *sectionTitleLabel;
@property (nonatomic, retain) NSButton *favoriteButton;
@property (nonatomic, retain) MRDPPaddedButton *probeButton;
@property (nonatomic, retain) MRDPPaddedButton *duplicateButton;
@property (nonatomic, retain) MRDPPaddedButton *deleteButton;
@property (nonatomic, retain) MRDPPaddedButton *saveButton;
@property (nonatomic, retain) MRDPPaddedButton *connectButton;
@property (nonatomic, retain) NSPopUpButton *themePopup;

/* Per-profile controls shown in the settings window */
@property (nonatomic, retain) NSTextField *nameField;
@property (nonatomic, retain) NSTextField *serverField;
@property (nonatomic, retain) NSTextField *userField;
@property (nonatomic, retain) NSSecureTextField *passwordField;
@property (nonatomic, retain) NSTextField *domainField;
@property (nonatomic, retain) NSPopUpButton *groupPopup;
@property (nonatomic, retain) NSTextField *probeStatusLabel;
@property (nonatomic, retain) NSSwitch *fullscreenCheckbox;
@property (nonatomic, retain) NSSwitch *retinaCheckbox;
@property (nonatomic, retain) NSSwitch *smartSizingCheckbox;
@property (nonatomic, retain) NSSwitch *dynamicResolutionCheckbox;
@property (nonatomic, retain) NSPopUpButton *resolutionPopup;
@property (nonatomic, retain) NSSwitch *clipboardCheckbox;
@property (nonatomic, retain) NSSwitch *soundCheckbox;
@property (nonatomic, retain) NSSwitch *hardwareCheckbox;
@property (nonatomic, retain) NSSwitch *networkAutoDetectCheckbox;
@property (nonatomic, retain) NSSwitch *lowBandwidthCheckbox;
@property (nonatomic, retain) NSSwitch *disableWallpaperCheckbox;
@property (nonatomic, retain) NSSwitch *disableAnimationsCheckbox;
@property (nonatomic, retain) NSPopUpButton *qualityPresetPopup;
@property (nonatomic, retain) NSTextField *optimizationInfoLabel;

- (void)onAddProfile:(id)sender;
- (void)onImportProfiles:(id)sender;
- (void)onDuplicateProfile:(id)sender;
- (void)onDeleteProfile:(id)sender;
- (void)onSaveProfile:(id)sender;
- (void)onConnect:(id)sender;
- (void)updatePasswordStatus;
- (NSImage *)snapshotForProfile:(NSDictionary *)profile;
- (void)onCardConnect:(NSButton *)sender;
- (void)onProbe:(id)sender;
- (void)onSettings:(id)sender;
- (void)onTableFavorite:(NSButton *)sender;
- (void)reloadProfiles;
- (NSInteger)currentProfileIndexForAction;
- (NSInteger)profileIndexForVisibleRow:(NSInteger)row;
- (NSString *)optimizationInfoTextForProfile:(NSDictionary *)profile;
- (void)updateOptimizationInfo;
- (void)onCardMouseDown:(MRDPProfileCardView *)card clickCount:(NSInteger)clickCount;
- (NSMenu *)contextMenuForProfileIndex:(NSInteger)profileIndex;
- (void)layoutSidebar;
- (void)layoutMainView;
- (void)layoutSettingsWindow;

@end

/* Calls a layout selector whenever the view is resized or laid out. Used for
 * views owned by NSSplitViewController, whose frames are set by AppKit. */
@interface MRDPLayoutView : MRDPFlippedView
@property (nonatomic, assign) id layoutTarget;
@property (nonatomic, assign) SEL layoutAction;
@end

@implementation MRDPLayoutView

- (void)runLayoutAction
{
	if (self.layoutTarget && self.layoutAction)
		[self.layoutTarget performSelector:self.layoutAction];
}

- (void)setFrameSize:(NSSize)newSize
{
	[super setFrameSize:newSize];
	[self runLayoutAction];
}

- (void)layout
{
	[super layout];
	[self runLayoutAction];
}

@end

@interface MRDPGridView : MRDPFlippedView
@end

@implementation MRDPGridView

- (BOOL)acceptsFirstResponder
{
	return YES;
}

@end

/* Preview of a connection: the snapshot of its last session when there is
 * one, otherwise a "screen off" tile tinted per server. */
@interface MRDPThumbnailView : NSView
@property (nonatomic, copy) NSString *seed;
@property (nonatomic, retain) NSImage *snapshot;
/* YES draws an all-in-one computer (colour chin and stand) around the screen. */
@property (nonatomic, assign) BOOL drawsDevice;
+ (NSRect)deviceBodyRectForBounds:(NSRect)bounds;
+ (NSRect)deviceScreenRectForBounds:(NSRect)bounds;
@end

/* Per-server colour of the computer, picked from a calm palette. */
static const CGFloat MRDPDeviceTones[][3] = {
	{ 0.30, 0.53, 0.86 }, { 0.30, 0.68, 0.52 }, { 0.93, 0.56, 0.32 }, { 0.91, 0.74, 0.30 },
	{ 0.56, 0.46, 0.84 }, { 0.90, 0.46, 0.58 }, { 0.58, 0.63, 0.70 }
};

static const CGFloat *MRDPDeviceTone(NSString *seed)
{
	return MRDPDeviceTones[MRDPStableHash(seed ? seed : @"") % (sizeof(MRDPDeviceTones) / sizeof(MRDPDeviceTones[0]))];
}

static NSColor *MRDPToneColor(const CGFloat *tone, CGFloat factor, CGFloat alpha)
{
	return MRDPColorWithAlpha(MIN(1.0, tone[0] * factor), MIN(1.0, tone[1] * factor), MIN(1.0, tone[2] * factor), alpha);
}

/* A miniature desktop shown until the first session snapshot exists:
 * wallpaper, menu bar, one window and a dock. Expects a flipped context. */
static void MRDPDrawDesktopPlaceholder(NSRect rect, const CGFloat *tone)
{
	CGFloat w = rect.size.width;
	CGFloat h = rect.size.height;
	NSGradient *wallpaper = [[NSGradient alloc] initWithStartingColor:MRDPToneColor(tone, 1.18, 1.0)
	                                                      endingColor:MRDPToneColor(tone, 0.55, 1.0)];
	[wallpaper drawInRect:rect angle:60.0];
	[wallpaper release];

	[[NSColor colorWithCalibratedWhite:1.0 alpha:0.14] setFill];
	[[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMinX(rect) - w * 0.25, NSMinY(rect) + h * 0.55, w * 1.5, h * 1.0)] fill];

	CGFloat menuHeight = MAX(2.0, floor(h * 0.065));
	[[NSColor colorWithCalibratedWhite:1.0 alpha:0.30] setFill];
	NSRectFillUsingOperation(NSMakeRect(NSMinX(rect), NSMinY(rect), w, menuHeight), NSCompositingOperationSourceOver);

	if (w >= 60.0)
	{
		NSRect window = NSMakeRect(NSMinX(rect) + w * 0.16, NSMinY(rect) + h * 0.20, w * 0.50, h * 0.48);
		CGFloat radius = MAX(2.0, w * 0.018);
		NSShadow *shadow = [[NSShadow alloc] init];
		[shadow setShadowBlurRadius:w * 0.03];
		[shadow setShadowOffset:NSMakeSize(0.0, -w * 0.008)];
		[shadow setShadowColor:[NSColor colorWithCalibratedWhite:0.0 alpha:0.28]];
		[NSGraphicsContext saveGraphicsState];
		[shadow set];
		[[NSColor colorWithCalibratedWhite:0.97 alpha:0.94] setFill];
		[[NSBezierPath bezierPathWithRoundedRect:window xRadius:radius yRadius:radius] fill];
		[NSGraphicsContext restoreGraphicsState];
		[shadow release];

		CGFloat dot = MAX(1.5, floor(window.size.height * 0.085));
		NSColor *lights[] = { MRDPColor(1.0, 0.37, 0.34), MRDPColor(1.0, 0.74, 0.18), MRDPColor(0.16, 0.79, 0.25) };
		for (NSUInteger i = 0; i < 3; i++)
		{
			[lights[i] setFill];
			[[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMinX(window) + dot * (0.9 + i * 1.6), NSMinY(window) + dot * 0.8, dot, dot)] fill];
		}
		[MRDPToneColor(tone, 1.0, 0.35) setFill];
		for (NSUInteger i = 0; i < 3; i++)
		{
			CGFloat lineWidth = window.size.width * (i == 1 ? 0.48 : 0.66);
			NSRect line = NSMakeRect(NSMinX(window) + window.size.width * 0.10, NSMinY(window) + window.size.height * (0.38 + i * 0.17),
			                         lineWidth, MAX(1.5, window.size.height * 0.07));
			[[NSBezierPath bezierPathWithRoundedRect:line xRadius:line.size.height / 2.0 yRadius:line.size.height / 2.0] fill];
		}
	}

	CGFloat dockHeight = MAX(4.0, floor(h * 0.11));
	NSRect dock = NSMakeRect(NSMidX(rect) - w * 0.22, NSMaxY(rect) - dockHeight - MAX(2.0, h * 0.035), w * 0.44, dockHeight);
	[[NSColor colorWithCalibratedWhite:1.0 alpha:0.32] setFill];
	[[NSBezierPath bezierPathWithRoundedRect:dock xRadius:dockHeight * 0.32 yRadius:dockHeight * 0.32] fill];
	if (w >= 60.0)
	{
		CGFloat icon = dockHeight * 0.68;
		CGFloat gap = (dock.size.width - icon * 5.0) / 6.0;
		for (NSUInteger i = 0; i < 5; i++)
		{
			const CGFloat *iconTone = MRDPDeviceTones[(i * 2 + 1) % (sizeof(MRDPDeviceTones) / sizeof(MRDPDeviceTones[0]))];
			[MRDPToneColor(iconTone, 1.05, 1.0) setFill];
			NSRect iconRect = NSMakeRect(NSMinX(dock) + gap + i * (icon + gap), NSMidY(dock) - icon / 2.0, icon, icon);
			[[NSBezierPath bezierPathWithRoundedRect:iconRect xRadius:icon * 0.26 yRadius:icon * 0.26] fill];
		}
	}
}

@implementation MRDPThumbnailView

- (void)dealloc
{
	[_seed release];
	[_snapshot release];
	[super dealloc];
}

- (BOOL)isFlipped
{
	return YES;
}

+ (NSRect)deviceBodyRectForBounds:(NSRect)bounds
{
	CGFloat standHeight = floor(bounds.size.height * 0.15);
	return NSMakeRect(NSMinX(bounds), NSMinY(bounds), bounds.size.width, bounds.size.height - standHeight);
}

+ (NSRect)deviceScreenRectForBounds:(NSRect)bounds
{
	NSRect body = [self deviceBodyRectForBounds:bounds];
	CGFloat bezel = MAX(3.0, floor(body.size.width * 0.024));
	CGFloat chin = floor(body.size.height * 0.14);
	return NSMakeRect(NSMinX(body) + bezel, NSMinY(body) + bezel, body.size.width - bezel * 2.0,
	                  body.size.height - bezel - chin);
}

- (void)drawScreenContentInRect:(NSRect)rect radius:(CGFloat)radius tone:(const CGFloat *)tone
{
	[NSGraphicsContext saveGraphicsState];
	[[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] addClip];
	if (self.snapshot)
	{
		/* Aspect-fill: the remote desktop keeps its proportions. */
		NSSize imageSize = [self.snapshot size];
		CGFloat scale = MAX(rect.size.width / MAX(1.0, imageSize.width), rect.size.height / MAX(1.0, imageSize.height));
		NSSize drawSize = NSMakeSize(imageSize.width * scale, imageSize.height * scale);
		NSRect drawRect = NSMakeRect(NSMidX(rect) - drawSize.width / 2.0, NSMidY(rect) - drawSize.height / 2.0,
		                             drawSize.width, drawSize.height);
		[self.snapshot drawInRect:drawRect fromRect:NSZeroRect operation:NSCompositingOperationCopy
		                 fraction:1.0 respectFlipped:YES hints:@{ NSImageHintInterpolation: @(NSImageInterpolationHigh) }];
	}
	else
		MRDPDrawDesktopPlaceholder(rect, tone);
	[NSGraphicsContext restoreGraphicsState];
}

- (void)drawRect:(NSRect)dirtyRect
{
	NSRect bounds = [self bounds];
	const CGFloat *tone = MRDPDeviceTone(self.seed);
	BOOL dark = MRDPIsDarkTheme();
	if (!self.drawsDevice)
	{
		CGFloat radius = MIN(8.0, bounds.size.height * 0.10);
		[self drawScreenContentInRect:bounds radius:radius tone:tone];
		NSBezierPath *outline = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds, 0.5, 0.5) xRadius:radius - 0.5 yRadius:radius - 0.5];
		[[NSColor colorWithCalibratedWhite:dark ? 1.0 : 0.0 alpha:0.10] setStroke];
		[outline stroke];
		return;
	}

	NSRect body = [MRDPThumbnailView deviceBodyRectForBounds:bounds];
	NSRect screen = [MRDPThumbnailView deviceScreenRectForBounds:bounds];
	CGFloat w = body.size.width;
	CGFloat bodyRadius = MAX(6.0, floor(w * 0.04));

	/* Stand: a tapered neck behind the body and a flat foot. */
	CGFloat neckTop = NSMaxY(body) - 2.0;
	CGFloat footY = NSMaxY(bounds) - MAX(3.0, floor(w * 0.022));
	NSBezierPath *neck = [NSBezierPath bezierPath];
	[neck moveToPoint:NSMakePoint(NSMidX(body) - w * 0.10, neckTop)];
	[neck lineToPoint:NSMakePoint(NSMidX(body) + w * 0.10, neckTop)];
	[neck lineToPoint:NSMakePoint(NSMidX(body) + w * 0.125, footY)];
	[neck lineToPoint:NSMakePoint(NSMidX(body) - w * 0.125, footY)];
	[neck closePath];
	NSGradient *neckFill = [[NSGradient alloc] initWithStartingColor:MRDPToneColor(tone, 0.62, 1.0)
	                                                     endingColor:MRDPToneColor(tone, 0.88, 1.0)];
	[neckFill drawInBezierPath:neck angle:90.0];
	[neckFill release];
	NSRect foot = NSMakeRect(NSMidX(body) - w * 0.16, footY - 1.0, w * 0.32, NSMaxY(bounds) - footY);
	[MRDPToneColor(tone, 0.80, 1.0) setFill];
	[[NSBezierPath bezierPathWithRoundedRect:foot xRadius:foot.size.height / 2.0 yRadius:foot.size.height / 2.0] fill];

	/* Body: neutral front around the screen, colour chin below it. */
	NSBezierPath *bodyPath = [NSBezierPath bezierPathWithRoundedRect:body xRadius:bodyRadius yRadius:bodyRadius];
	NSShadow *shadow = [[NSShadow alloc] init];
	[shadow setShadowBlurRadius:w * 0.03];
	[shadow setShadowOffset:NSMakeSize(0.0, -w * 0.010)];
	[shadow setShadowColor:[NSColor colorWithCalibratedWhite:0.0 alpha:dark ? 0.45 : 0.18]];
	[NSGraphicsContext saveGraphicsState];
	[shadow set];
	[(dark ? MRDPColor(0.10, 0.10, 0.11) : MRDPColor(0.97, 0.97, 0.98)) setFill];
	[bodyPath fill];
	[NSGraphicsContext restoreGraphicsState];
	[shadow release];

	[NSGraphicsContext saveGraphicsState];
	[bodyPath addClip];
	NSRect chin = NSMakeRect(NSMinX(body), NSMaxY(screen) + MAX(2.0, floor(w * 0.012)), w, NSMaxY(body) - NSMaxY(screen));
	NSGradient *chinFill = [[NSGradient alloc] initWithStartingColor:MRDPToneColor(tone, 1.10, 1.0)
	                                                     endingColor:MRDPToneColor(tone, 0.90, 1.0)];
	[chinFill drawInRect:chin angle:90.0];
	[chinFill release];
	[NSGraphicsContext restoreGraphicsState];

	[[NSColor colorWithCalibratedWhite:dark ? 1.0 : 0.0 alpha:dark ? 0.10 : 0.08] setStroke];
	NSBezierPath *rim = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(body, 0.5, 0.5) xRadius:bodyRadius - 0.5 yRadius:bodyRadius - 0.5];
	[rim stroke];

	[self drawScreenContentInRect:screen radius:MAX(2.0, bodyRadius * 0.35) tone:tone];
}

@end

static NSString *MRDPRelativeDateString(id value)
{
	if (![value isKindOfClass:[NSDate class]])
		return nil;
	NSTimeInterval age = -[(NSDate *)value timeIntervalSinceNow];
	if (age < 60.0)
		return @"только что";
	static NSRelativeDateTimeFormatter *formatter = nil;
	if (!formatter)
	{
		formatter = [[NSRelativeDateTimeFormatter alloc] init];
		[formatter setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"ru_RU"] autorelease]];
		[formatter setUnitsStyle:NSRelativeDateTimeFormatterUnitsStyleShort];
	}
	return [formatter localizedStringForDate:value relativeToDate:[NSDate date]];
}

/* Small capsule drawn over the preview (port status). */
@interface MRDPBadgeView : NSView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, retain) NSColor *dotColor;
- (CGFloat)preferredWidth;
@end

@implementation MRDPBadgeView

- (void)dealloc
{
	[_text release];
	[_dotColor release];
	[super dealloc];
}

- (NSDictionary *)textAttributes
{
	return @{ NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold],
		      NSForegroundColorAttributeName: [NSColor whiteColor] };
}

- (CGFloat)preferredWidth
{
	return ceil([self.text ? self.text : @"" sizeWithAttributes:[self textAttributes]].width) + 24.0;
}

- (void)drawRect:(NSRect)dirtyRect
{
	NSRect bounds = [self bounds];
	NSBezierPath *capsule = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:bounds.size.height / 2.0
	                                                        yRadius:bounds.size.height / 2.0];
	[[NSColor colorWithCalibratedWhite:0.0 alpha:0.55] setFill];
	[capsule fill];
	[self.dotColor ? self.dotColor : [NSColor systemGrayColor] setFill];
	[[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(8, floor(bounds.size.height / 2.0) - 3.0, 6, 6)] fill];
	NSDictionary *attributes = [self textAttributes];
	NSSize size = [self.text sizeWithAttributes:attributes];
	[self.text drawAtPoint:NSMakePoint(18, floor((bounds.size.height - size.height) / 2.0)) withAttributes:attributes];
}

@end

@interface MRDPProfileCardView : NSView
@property (nonatomic, assign) ConnectionDialog *dialog;
@property (nonatomic, assign) NSInteger profileIndex;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, assign) BOOL favorite;
@property (nonatomic, retain) MRDPThumbnailView *thumbnailView;
@property (nonatomic, retain) NSTextField *nameLabel;
@property (nonatomic, retain) NSTextField *detailLabel;
@property (nonatomic, retain) MRDPBadgeView *statusBadge;
@property (nonatomic, retain) NSButton *starButton;
@property (nonatomic, retain) NSButton *connectOverlayButton;
+ (CGFloat)heightForWidth:(CGFloat)width;
- (void)configureWithProfile:(NSDictionary *)profile index:(NSInteger)index snapshot:(NSImage *)snapshot;
@end

@implementation MRDPProfileCardView

static const CGFloat MRDPCardRing = 4.0;

+ (CGFloat)thumbnailHeightForWidth:(CGFloat)width
{
	return floor((width - MRDPCardRing * 2.0) * 0.76);
}

+ (CGFloat)heightForWidth:(CGFloat)width
{
	return [self thumbnailHeightForWidth:width] + MRDPCardRing * 2.0 + 48.0;
}

- (instancetype)initWithFrame:(NSRect)frame
{
	self = [super initWithFrame:frame];
	if (self)
	{
		self.thumbnailView = [[[MRDPThumbnailView alloc] initWithFrame:NSZeroRect] autorelease];
		self.thumbnailView.drawsDevice = YES;
		[self addSubview:self.thumbnailView];

		self.statusBadge = [[[MRDPBadgeView alloc] initWithFrame:NSZeroRect] autorelease];
		[self addSubview:self.statusBadge];

		self.connectOverlayButton = [NSButton buttonWithTitle:@"" target:nil action:nil];
		[self.connectOverlayButton setBordered:NO];
		[self.connectOverlayButton setImagePosition:NSImageOnly];
		[self.connectOverlayButton setImage:MRDPSystemImage(@"play.fill", @"Подключиться")];
		[self.connectOverlayButton setContentTintColor:[NSColor whiteColor]];
		[self.connectOverlayButton setWantsLayer:YES];
		[[self.connectOverlayButton layer] setCornerRadius:22.0];
		[self.connectOverlayButton setToolTip:@"Подключиться"];
		[self.connectOverlayButton setHidden:YES];
		[self addSubview:self.connectOverlayButton];

		self.starButton = [NSButton buttonWithTitle:@"" target:nil action:nil];
		[self.starButton setBordered:NO];
		[self.starButton setImagePosition:NSImageOnly];
		[self.starButton setImageScaling:NSImageScaleProportionallyDown];
		[self.starButton setWantsLayer:YES];
		[[self.starButton layer] setCornerRadius:13.0];
		[self addSubview:self.starButton];

		self.nameLabel = MRDPLabel(@"", 13, NSFontWeightSemibold, [NSColor labelColor]);
		[self addSubview:self.nameLabel];
		self.detailLabel = MRDPLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
		[self addSubview:self.detailLabel];
	}
	return self;
}

- (void)dealloc
{
	[_thumbnailView release];
	[_nameLabel release];
	[_detailLabel release];
	[_statusBadge release];
	[_starButton release];
	[_connectOverlayButton release];
	[super dealloc];
}

- (BOOL)isFlipped
{
	return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event
{
	return YES;
}

- (void)updateOverlayVisibility
{
	[self.connectOverlayButton setHidden:!self.hovered];
	[self.starButton setHidden:!(self.hovered || self.favorite || self.selected)];
	[self setNeedsDisplay:YES];
}

- (void)setSelected:(BOOL)selected
{
	_selected = selected;
	[self.nameLabel setTextColor:selected ? MRDPAccentColor() : [NSColor labelColor]];
	[self updateOverlayVisibility];
}

- (void)updateTrackingAreas
{
	for (NSTrackingArea *area in [[[self trackingAreas] copy] autorelease])
		[self removeTrackingArea:area];
	NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:NSZeroRect
	                                                    options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow |
	                                                             NSTrackingInVisibleRect)
	                                                      owner:self
	                                                   userInfo:nil];
	[self addTrackingArea:area];
	[area release];
	[super updateTrackingAreas];
}

- (void)mouseEntered:(NSEvent *)event
{
	self.hovered = YES;
	[self updateOverlayVisibility];
}

- (void)mouseExited:(NSEvent *)event
{
	self.hovered = NO;
	[self updateOverlayVisibility];
}

- (NSRect)thumbnailFrame
{
	CGFloat width = [self bounds].size.width;
	return NSMakeRect(MRDPCardRing, MRDPCardRing, width - MRDPCardRing * 2.0,
	                  [MRDPProfileCardView thumbnailHeightForWidth:width]);
}

- (void)setFrameSize:(NSSize)newSize
{
	[super setFrameSize:newSize];
	NSRect thumbFrame = [self thumbnailFrame];
	[self.thumbnailView setFrame:thumbFrame];
	/* Overlays sit on the computer's screen, not on its chin or stand. */
	NSRect thumb = NSOffsetRect([MRDPThumbnailView deviceScreenRectForBounds:NSMakeRect(0.0, 0.0, thumbFrame.size.width, thumbFrame.size.height)],
	                            thumbFrame.origin.x, thumbFrame.origin.y);
	[self.starButton setFrame:NSMakeRect(NSMaxX(thumb) - 32.0, thumb.origin.y + 6.0, 26.0, 26.0)];
	[self.connectOverlayButton setFrame:NSMakeRect(floor(NSMidX(thumb) - 22.0), floor(NSMidY(thumb) - 22.0), 44.0, 44.0)];
	CGFloat badgeWidth = MIN([self.statusBadge preferredWidth], thumb.size.width - 16.0);
	[self.statusBadge setFrame:NSMakeRect(thumb.origin.x + 8.0, NSMaxY(thumb) - 28.0, badgeWidth, 20.0)];
	CGFloat textY = NSMaxY(thumbFrame) + MRDPCardRing + 8.0;
	[self.nameLabel setFrame:NSMakeRect(2.0, textY, newSize.width - 4.0, 18.0)];
	[self.detailLabel setFrame:NSMakeRect(2.0, textY + 19.0, newSize.width - 4.0, 16.0)];
}

- (void)configureWithProfile:(NSDictionary *)profile index:(NSInteger)index snapshot:(NSImage *)snapshot
{
	self.profileIndex = index;
	NSString *name = MRDPString(profile[@"name"]);
	NSString *server = MRDPString(profile[@"server"]);
	NSString *user = MRDPString(profile[@"username"]);
	NSString *domain = MRDPString(profile[@"domain"]);
	NSString *displayName = [name length] > 0 ? name : ([server length] > 0 ? server : @"Без имени");
	NSString *displayUser = [user length] > 0 && [domain length] > 0 ? [NSString stringWithFormat:@"%@\\%@", domain, user] : user;

	NSMutableArray *details = [NSMutableArray array];
	if ([displayUser length] > 0)
		[details addObject:displayUser];
	NSString *lastConnected = MRDPRelativeDateString(profile[@"lastConnectedAt"]);
	if (lastConnected)
		[details addObject:lastConnected];
	else if ([server length] > 0 && ![server isEqualToString:displayName])
		[details addObject:server];
	[self.nameLabel setStringValue:displayName];
	[self.detailLabel setStringValue:[details count] > 0 ? [details componentsJoinedByString:@"  ·  "] : @"сервер не указан"];
	[self setToolTip:[NSString stringWithFormat:@"%@\n%@\n%@", displayName,
	                                            [server length] > 0 ? server : @"сервер не указан",
	                                            [displayUser length] > 0 ? displayUser : @"пользователь не указан"]];

	self.thumbnailView.seed = [server length] > 0 ? server : displayName;
	self.thumbnailView.snapshot = snapshot;
	[self.thumbnailView setNeedsDisplay:YES];

	self.favorite = [profile[@"favorite"] boolValue];
	[self.starButton setImage:MRDPSystemImage(self.favorite ? @"star.fill" : @"star", self.favorite ? @"В избранном" : @"Добавить в избранное")];
	[self.starButton setContentTintColor:self.favorite ? [NSColor systemYellowColor] : [NSColor whiteColor]];
	[[self.starButton layer] setBackgroundColor:[[NSColor colorWithCalibratedWhite:0.0 alpha:0.35] CGColor]];
	[self.starButton setToolTip:self.favorite ? @"Убрать из избранного" : @"Добавить в избранное"];
	[self.starButton setTag:index];
	[self.starButton setTarget:self.dialog];
	[self.starButton setAction:@selector(onTableFavorite:)];

	[[self.connectOverlayButton layer] setBackgroundColor:[MRDPAccentButtonColor() CGColor]];
	[self.connectOverlayButton setTag:index];
	[self.connectOverlayButton setTarget:self.dialog];
	[self.connectOverlayButton setAction:@selector(onCardConnect:)];

	NSString *probeStatus = MRDPString(profile[@"probeStatus"]);
	if ([probeStatus isEqualToString:@"available"])
	{
		self.statusBadge.text = [NSString stringWithFormat:@"%@ мс", profile[@"probeLatency"] ?: @"—"];
		self.statusBadge.dotColor = [NSColor systemGreenColor];
	}
	else if ([probeStatus isEqualToString:@"unreachable"])
	{
		self.statusBadge.text = @"недоступен";
		self.statusBadge.dotColor = [NSColor systemRedColor];
	}
	[self.statusBadge setHidden:[probeStatus length] == 0];
	[self.statusBadge setNeedsDisplay:YES];
	[self setFrameSize:[self frame].size];
	[self updateOverlayVisibility];
}

- (void)drawRect:(NSRect)dirtyRect
{
	/* Selection and hover are a ring around the computer's body; the card
	 * itself has no box, so the grid reads as a row of computers. */
	if (!self.selected && !self.hovered)
		return;
	NSRect thumbFrame = [self thumbnailFrame];
	NSRect body = NSOffsetRect([MRDPThumbnailView deviceBodyRectForBounds:NSMakeRect(0.0, 0.0, thumbFrame.size.width, thumbFrame.size.height)],
	                           thumbFrame.origin.x, thumbFrame.origin.y);
	NSRect ring = NSInsetRect(body, -MRDPCardRing + 1.0, -MRDPCardRing + 1.0);
	CGFloat ringRadius = MAX(6.0, floor(body.size.width * 0.04)) + MRDPCardRing - 1.0;
	NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:ring xRadius:ringRadius yRadius:ringRadius];
	[path setLineWidth:self.selected ? 2.5 : 1.5];
	[(self.selected ? MRDPAccentColor() : [[NSColor labelColor] colorWithAlphaComponent:0.18]) setStroke];
	[path stroke];
}

- (void)mouseDown:(NSEvent *)event
{
	[self.dialog onCardMouseDown:self clickCount:[event clickCount]];
}

- (NSMenu *)menuForEvent:(NSEvent *)event
{
	return [self.dialog contextMenuForProfileIndex:self.profileIndex];
}

@end

@interface MRDPProfileTableView : NSTableView
@property (nonatomic, assign) ConnectionDialog *dialog;
@end

@implementation MRDPProfileTableView

- (NSMenu *)menuForEvent:(NSEvent *)event
{
	NSInteger row = [self rowAtPoint:[self convertPoint:[event locationInWindow] fromView:nil]];
	if (row < 0 || !self.dialog)
		return nil;
	return [self.dialog contextMenuForProfileIndex:[self.dialog profileIndexForVisibleRow:row]];
}

@end

@interface MRDPDialogWindow : NSWindow
@property (nonatomic, assign) ConnectionDialog *dialog;
@end

@implementation MRDPDialogWindow

- (BOOL)performKeyEquivalent:(NSEvent *)event
{
	NSEventModifierFlags flags = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;
	NSString *chars = [[event charactersIgnoringModifiers] lowercaseString];
	ConnectionDialog *dialog = self.dialog ? self.dialog : (ConnectionDialog *)[self windowController];
	BOOL isSettingsWindow = dialog && self == dialog.settingsWindow;

	if ((flags & NSEventModifierFlagCommand) && [chars isEqualToString:@","])
	{
		if (dialog)
			[dialog onSettings:nil];
		return YES;
	}
	if (isSettingsWindow && (flags & NSEventModifierFlagCommand) && [chars isEqualToString:@"w"])
	{
		[self performClose:nil];
		return YES;
	}
	if ((flags & NSEventModifierFlagCommand) && [chars isEqualToString:@"n"])
	{
		if (dialog)
			[dialog onAddProfile:nil];
		return YES;
	}
	if ((flags & (NSEventModifierFlagCommand | NSEventModifierFlagShift)) ==
	    (NSEventModifierFlagCommand | NSEventModifierFlagShift) && [chars isEqualToString:@"o"])
	{
		if (dialog)
			[dialog onImportProfiles:nil];
		return YES;
	}
	if (!isSettingsWindow && (flags & NSEventModifierFlagCommand) && [chars isEqualToString:@"f"])
	{
		if (dialog && dialog.searchField)
			[self makeFirstResponder:dialog.searchField];
		return YES;
	}
	if ((flags & NSEventModifierFlagCommand) && [chars isEqualToString:@"s"])
	{
		if (dialog)
			[dialog onSaveProfile:nil];
		return YES;
	}
	if ((flags & NSEventModifierFlagCommand) && [chars isEqualToString:@"d"])
	{
		if (dialog)
			[dialog onDuplicateProfile:nil];
		return YES;
	}
	if ((flags & NSEventModifierFlagCommand) && [chars isEqualToString:@"r"])
	{
		if (dialog)
			[dialog onProbe:nil];
		return YES;
	}
	if (!isSettingsWindow && (event.keyCode == 36 || event.keyCode == 76)) // Return / Enter
	{
		NSResponder *first = [self firstResponder];
		BOOL inSearch = dialog.searchField && (first == dialog.searchField || ([first isKindOfClass:[NSView class]] && [(NSView *)first isDescendantOf:dialog.searchField]));
		BOOL inTable = (first == dialog.tableView || ([first isKindOfClass:[NSView class]] && [(NSView *)first isDescendantOf:dialog.tableView]));
		BOOL inGrid = dialog.gridView && first == dialog.gridView;
		if ((flags & NSEventModifierFlagCommand) || inSearch || inTable || inGrid)
		{
			if (dialog)
				[dialog onConnect:nil];
			return YES;
		}
	}
	if (event.keyCode == 53) // Escape
	{
		if (isSettingsWindow)
		{
			[self performClose:nil];
			return YES;
		}
		if (dialog && [[dialog.searchField stringValue] length] > 0)
		{
			[dialog.searchField setStringValue:@""];
			[dialog reloadProfiles];
			[self makeFirstResponder:dialog.viewMode == MRDPViewModeGrid ? dialog.gridView : dialog.tableView];
			return YES;
		}
	}
	return [super performKeyEquivalent:event];
}

@end


@implementation ConnectionDialog

+ (void)showWithCompletionHandler:(ConnectionDialogCompletionHandler)handler
{
	if (activeConnectionDialog)
	{
		activeConnectionDialog.completionHandler = handler;
		[activeConnectionDialog resetConnectingState];
		[activeConnectionDialog.thumbnailCache removeAllObjects];
		[activeConnectionDialog reloadProfiles];
		[[activeConnectionDialog window] makeKeyAndOrderFront:nil];
		MRDPActivateApplication();
		return;
	}

	ConnectionDialog *dialog = [[ConnectionDialog alloc] init];
	activeConnectionDialog = dialog;
	dialog.completionHandler = handler;
	[dialog showWindow:nil];
	MRDPActivateApplication();
	[[dialog window] makeKeyAndOrderFront:nil];
}

- (instancetype)init
{
	NSRect frame = NSMakeRect(0, 0, 1120, 720);
	MRDPDialogWindow *win = [[MRDPDialogWindow alloc] initWithContentRect:frame
	                                                            styleMask:(NSWindowStyleMaskTitled          |
	                                                                      NSWindowStyleMaskClosable        |
	                                                                      NSWindowStyleMaskMiniaturizable  |
	                                                                      NSWindowStyleMaskResizable       |
	                                                                      NSWindowStyleMaskFullSizeContentView)
	                                                              backing:NSBackingStoreBuffered
	                                                                defer:NO];
	[win setTitle:@"MacRDP"];
	[win setTitleVisibility:NSWindowTitleHidden];
	[win setToolbarStyle:NSWindowToolbarStyleUnified];
	[win setHasShadow:YES];
	[win setMinSize:NSMakeSize(820, 520)];

	self = [super initWithWindow:win];
	[win release];
	if (self)
	{
		((MRDPDialogWindow *)[self window]).dialog = self;
		[[self window] setDelegate:self];
		_selectedIndex = 0;
		_filterMode = MRDPConnectionFilterAll;
		_activeInspectorTab = MRDPSettingsSectionGeneral;
		NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
		_viewMode = [prefs integerForKey:MRDPViewModeDefaultsKey] == MRDPViewModeList ? MRDPViewModeList : MRDPViewModeGrid;
		NSInteger storedSortMode = [prefs integerForKey:MRDPSortModeDefaultsKey];
		_sortMode = (storedSortMode >= MRDPSortModeManual && storedSortMode <= MRDPSortModeRecent) ? storedSortMode : MRDPSortModeManual;
		_statusFilter = MRDPStatusFilterAll;
		self.passwordCache = [NSMutableDictionary dictionary];
		self.passwordPresence = [NSMutableDictionary dictionary];
		self.thumbnailCache = [NSMutableDictionary dictionary];
		self.cardViews = [NSMutableArray array];
		[self loadProfiles];
		[self setupUI];
		[self selectProfileAtIndex:self.selectedIndex];
		if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)[self.profiles count])
			self.preferredProfileIdentifier = MRDPString(self.profiles[self.selectedIndex][@"id"]);
		[self reloadProfiles];
		[[self window] setContentSize:frame.size];
		[[self window] center];
		[[self window] setFrameAutosaveName:@"MacRDPMainWindow"];
		NSView *initialResponder = self.viewMode == MRDPViewModeGrid ? self.gridView : self.tableView;
		[[self window] setInitialFirstResponder:initialResponder];
		[[self window] makeFirstResponder:initialResponder];
		[self scrollSelectionToVisible];
	}
	return self;
}

- (void)dealloc
{
	[[[self window] toolbar] setDelegate:nil];
	((MRDPDialogWindow *)[self window]).dialog = nil;
	((MRDPLayoutView *)_sidebarView).layoutTarget = nil;
	((MRDPLayoutView *)_mainView).layoutTarget = nil;
	for (MRDPProfileCardView *card in _cardViews)
		card.dialog = nil;
	((MRDPProfileTableView *)_tableView).dialog = nil;
	[_tableView setDataSource:nil];
	[_tableView setDelegate:nil];
	[_settingsSectionTable setDataSource:nil];
	[_settingsSectionTable setDelegate:nil];
	[_searchField setDelegate:nil];
	[_searchField setTarget:nil];
	((MRDPDialogWindow *)_settingsWindow).dialog = nil;
	((MRDPLayoutView *)[_settingsWindow contentView]).layoutTarget = nil;
	[_settingsWindow setDelegate:nil];
	[_settingsWindow orderOut:nil];

	[_profiles release];
	[_selectedGroup release];
	[_passwordDraft release];
	[_passwordCache release];
	[_passwordPresence release];
	[_preferredProfileIdentifier release];
	[_thumbnailCache release];
	[_sidebarCountLabels release];
	[_emptyStateIcon release];
	[_emptyStateDetailLabel release];
	[_emptyStateButton release];
	[_thumbnailsSwitch release];
	[_passwordStatusLabel release];
	[_forgetPasswordButton release];
	[_splitController release];
	[_sidebarView release];
	[_mainView release];
	[_groupContainer release];
	[_groupsLabel release];
	[_sidebarCountLabel release];
	[_listTitleLabel release];
	[_listCountLabel release];
	[_listFooterView release];
	[_listFooterStatusLabel release];
	[_listFooterMetaLabel release];
	[_toolbarStatusLabel release];
	[_emptyStateLabel release];
	[_searchField release];
	[_tableView release];
	[_profileScrollView release];
	[_gridScrollView release];
	[_gridView release];
	[_cardViews release];
	[_viewModeControl release];
	[_sortMenu release];
	[_filterMenu release];
	[_allFilterButton release];
	[_favoriteFilterButton release];
	[_recentFilterButton release];
	[_appsFilterButton release];
	[_settingsButton release];
	[_groupButtons release];
	[_settingsWindow release];
	[_settingsSidebarView release];
	[_settingsSectionScrollView release];
	[_settingsSectionTable release];
	[_inspectorPane release];
	[_inspectorSeparator release];
	[_inspectorContentView release];
	[_inspectorScrollView release];
	[_headerTitleLabel release];
	[_headerSubtitleLabel release];
	[_inspectorStatusLabel release];
	[_sectionTitleLabel release];
	[_favoriteButton release];
	[_probeButton release];
	[_duplicateButton release];
	[_deleteButton release];
	[_saveButton release];
	[_connectButton release];
	[_themePopup release];
	[_nameField release];
	[_serverField release];
	[_userField release];
	[_passwordField release];
	[_domainField release];
	[_groupPopup release];
	[_probeStatusLabel release];
	[_fullscreenCheckbox release];
	[_retinaCheckbox release];
	[_smartSizingCheckbox release];
	[_dynamicResolutionCheckbox release];
	[_resolutionPopup release];
	[_clipboardCheckbox release];
	[_soundCheckbox release];
	[_hardwareCheckbox release];
	[_networkAutoDetectCheckbox release];
	[_lowBandwidthCheckbox release];
	[_disableWallpaperCheckbox release];
	[_disableAnimationsCheckbox release];
	[_qualityPresetPopup release];
	[_optimizationInfoLabel release];
	[_completionHandler release];
	[super dealloc];
}

#pragma mark - Persistence

- (void)loadProfiles
{
	NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
	NSInteger storedThemeMode = [prefs objectForKey:MRDPThemeDefaultsKey] ? [prefs integerForKey:MRDPThemeDefaultsKey] : MRDPThemeModeLight;
	if (storedThemeMode < MRDPThemeModeSystem || storedThemeMode > MRDPThemeModeDark)
		storedThemeMode = MRDPThemeModeLight;
	self.themeMode = (MRDPThemeMode)storedThemeMode;
	gMRDPThemeMode = self.themeMode;
	NSArray *saved = [prefs arrayForKey:@"MacRDP_ProfilesList"];
	BOOL hasSavedProfiles = [saved isKindOfClass:[NSArray class]];
	BOOL needsProfileMigration = NO;
	BOOL profileMigrationFailed = NO;

	self.profiles = [NSMutableArray array];
	if (hasSavedProfiles)
	{
		for (NSDictionary *dict in saved)
		{
			if (![dict isKindOfClass:[NSDictionary class]])
				continue;

			NSMutableDictionary *profile = [dict mutableCopy];
			NSString *profileIdentifier = profile[@"id"];
			if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0)
			{
				profileIdentifier = [[NSUUID UUID] UUIDString];
				profile[@"id"] = profileIdentifier;
				needsProfileMigration = YES;
			}

			BOOL removeLegacyPassword = YES;
			NSString *legacyPassword = profile[@"password"];
			if ([legacyPassword isKindOfClass:[NSString class]] && [legacyPassword length] > 0)
			{
				if (MacRDPKeychainStorePassword(profileIdentifier, legacyPassword))
					needsProfileMigration = YES;
				else
				{
					removeLegacyPassword = NO;
					profileMigrationFailed = YES;
				}
			}
			else if ([profile objectForKey:@"password"] != nil)
			{
				needsProfileMigration = YES;
			}

			if (removeLegacyPassword)
				[profile removeObjectForKey:@"password"];
			MRDPEnsureProfileDefaults(profile);
			/* Profiles created by the previous Turbo preset had both
			 * auto-detection and the weak-channel flag enabled. That combination
			 * was internally contradictory and made Turbo look like a modem
			 * profile. Keep the weak-channel option available, but migrate the
			 * generated Turbo state to the intended low-latency defaults. */
			if ([MRDPString(profile[@"qualityPreset"]) isEqualToString:@"speed"] &&
			    [profile[@"networkAutoDetect"] boolValue] && [profile[@"lowBandwidth"] boolValue])
			{
				profile[@"lowBandwidth"] = @NO;
				needsProfileMigration = YES;
			}
			[self.profiles addObject:profile];
			[profile release];
		}
	}
	else
	{
		NSString *legacyServer = [prefs stringForKey:@"MacRDP_Server"];
		NSString *legacyUser = [prefs stringForKey:@"MacRDP_Username"];
		NSString *legacyPass = [prefs stringForKey:@"MacRDP_Password"];
		NSString *legacyDomain = [prefs stringForKey:@"MacRDP_Domain"];
		BOOL legacyFs = [prefs boolForKey:@"MacRDP_Fullscreen"];
		BOOL legacyRetina = [prefs objectForKey:@"MacRDP_Retina"] ? [prefs boolForKey:@"MacRDP_Retina"] : YES;
		BOOL legacySound = [prefs objectForKey:@"MacRDP_Sound"] ? [prefs boolForKey:@"MacRDP_Sound"] : YES;

		if ([legacyServer length] > 0)
		{
			NSMutableDictionary *migrated = [NSMutableDictionary dictionaryWithDictionary:@{
				@"id": [[NSUUID UUID] UUIDString],
				@"name": [NSString stringWithFormat:@"Рабочий стол (%@)", legacyServer],
				@"server": legacyServer,
				@"username": legacyUser ? legacyUser : @"",
				@"domain": legacyDomain ? legacyDomain : @"",
				@"fullscreen": @(legacyFs),
				@"retina": @(legacyRetina),
				@"smoothGfx": @YES,
				@"sound": @(legacySound)
			}];
			MRDPEnsureProfileDefaults(migrated);
			[self.profiles addObject:migrated];
			if ([legacyPass length] > 0 && !MacRDPKeychainStorePassword(migrated[@"id"], legacyPass))
			{
				migrated[@"password"] = legacyPass;
				profileMigrationFailed = YES;
			}
		}
		else
		{
			NSMutableDictionary *defaultProfile = [NSMutableDictionary dictionaryWithDictionary:@{
				@"id": [[NSUUID UUID] UUIDString],
				@"name": @"Основной сервер",
				@"server": @"",
				@"username": @""
			}];
			MRDPEnsureProfileDefaults(defaultProfile);
			[self.profiles addObject:defaultProfile];
		}
	}

	if (!hasSavedProfiles && [self.profiles count] == 0)
	{
		NSMutableDictionary *defaultProfile = [NSMutableDictionary dictionaryWithDictionary:@{
			@"id": [[NSUUID UUID] UUIDString],
			@"name": @"Основной сервер",
			@"server": @"",
			@"username": @""
		}];
		MRDPEnsureProfileDefaults(defaultProfile);
		[self.profiles addObject:defaultProfile];
	}

	NSInteger lastIndex = [prefs integerForKey:@"MacRDP_SelectedProfileIndex"];
	self.selectedIndex = [self.profiles count] > 0 && lastIndex >= 0 && lastIndex < (NSInteger)[self.profiles count]
	                     ? lastIndex
	                     : ([self.profiles count] > 0 ? 0 : -1);
	if ((needsProfileMigration || !hasSavedProfiles) && !profileMigrationFailed)
		[self saveProfiles];
	if (!profileMigrationFailed)
		[prefs removeObjectForKey:@"MacRDP_Password"];
	[prefs synchronize];
}

- (void)saveProfiles
{
	NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
	NSMutableArray *persistedProfiles = [NSMutableArray arrayWithCapacity:[self.profiles count]];
	for (NSDictionary *profile in self.profiles)
	{
		NSMutableDictionary *persisted = [profile mutableCopy];
		[persisted removeObjectForKey:@"probeStatus"];
		[persisted removeObjectForKey:@"probeLatency"];
		[persisted removeObjectForKey:@"password"];
		[persistedProfiles addObject:persisted];
		[persisted release];
	}
	[prefs setObject:persistedProfiles forKey:@"MacRDP_ProfilesList"];
	[prefs setInteger:self.selectedIndex forKey:@"MacRDP_SelectedProfileIndex"];
	[prefs synchronize];
}

#pragma mark - UI construction

- (void)applyWindowAppearance
{
	if (!@available(macOS 10.14, *))
		return;

	NSAppearance *appearance = nil;
	if (self.themeMode == MRDPThemeModeDark)
		appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
	else if (self.themeMode == MRDPThemeModeLight)
		appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
	[[self window] setAppearance:appearance];
	[self.settingsWindow setAppearance:appearance];
}

- (void)applyTheme
{
	gMRDPThemeMode = self.themeMode;
	[self applyWindowAppearance];

	MRDPStyleButton(self.settingsButton, NO);
	[[self.settingsButton layer] setBackgroundColor:[[NSColor clearColor] CGColor]];
	[[self.settingsButton layer] setBorderWidth:0.0];
	[self.settingsButton setContentTintColor:[NSColor secondaryLabelColor]];
	[self.settingsButton setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightRegular]];
	for (NSButton *button in @[ self.probeButton, self.duplicateButton, self.saveButton ])
		MRDPStyleButton(button, NO);
	MRDPStyleButton(self.connectButton, YES);
	MRDPStyleDestructiveButton(self.deleteButton);
	[[self.listFooterView layer] setBackgroundColor:[MRDPSurfaceColor() CGColor]];
	[[self.inspectorSeparator layer] setBackgroundColor:[MRDPBorderColor() CGColor]];

	[self updateSidebarSelection];
	[self.tableView reloadData];
	[self rebuildGrid];
	[self updateListFooter];
	[self syncInspectorControlsToProfile];
	/* Controls in the settings window cache layer colours, so rebuild them for
	 * the new theme. Deferred: the theme popup itself lives in that content and
	 * may still be delivering its action. */
	dispatch_async(dispatch_get_main_queue(), ^{
		[self rebuildInspector];
	});
}

- (void)setupUI
{
	NSWindow *window = [self window];

	MRDPLayoutView *sidebar = [[[MRDPLayoutView alloc] initWithFrame:NSMakeRect(0, 0, 230, 720)] autorelease];
	sidebar.layoutTarget = self;
	sidebar.layoutAction = @selector(layoutSidebar);
	self.sidebarView = sidebar;

	MRDPLayoutView *main = [[[MRDPLayoutView alloc] initWithFrame:NSMakeRect(0, 0, 890, 720)] autorelease];
	main.layoutTarget = self;
	main.layoutAction = @selector(layoutMainView);
	self.mainView = main;

	NSViewController *sidebarController = [[[NSViewController alloc] initWithNibName:nil bundle:nil] autorelease];
	[sidebarController setView:self.sidebarView];
	NSViewController *contentController = [[[NSViewController alloc] initWithNibName:nil bundle:nil] autorelease];
	[contentController setView:self.mainView];

	NSSplitViewItem *sidebarItem = [NSSplitViewItem sidebarWithViewController:sidebarController];
	[sidebarItem setMinimumThickness:200];
	[sidebarItem setMaximumThickness:320];
	[sidebarItem setCanCollapse:YES];
	NSSplitViewItem *contentItem = [NSSplitViewItem splitViewItemWithViewController:contentController];
	[contentItem setMinimumThickness:560];

	self.splitController = [[[NSSplitViewController alloc] initWithNibName:nil bundle:nil] autorelease];
	[[self.splitController view] setFrame:NSMakeRect(0, 0, 1120, 720)];
	[self.splitController addSplitViewItem:sidebarItem];
	[self.splitController addSplitViewItem:contentItem];
	[window setContentViewController:self.splitController];

	[self buildSidebar];
	[self buildMainView];
	[self buildToolbar];
	[self buildSettingsWindow];
	[self rebuildSidebarGroups];
	[self applyTheme];
}

- (MRDPPaddedButton *)sidebarButtonWithTitle:(NSString *)title symbol:(NSString *)symbol tag:(NSInteger)tag
{
	MRDPPaddedButton *button = MRDPButton(title, symbol, self, @selector(onSidebarFilter:));
	button.tag = tag;
	[button setButtonType:NSButtonTypePushOnPushOff];
	[button setAllowsMixedState:NO];
	[button setAlignment:NSTextAlignmentLeft];
	[button setCenterContent:NO];
	[button setContentLeftPadding:12.0];
	[self.sidebarView addSubview:button];
	return button;
}

- (void)buildSidebar
{
	self.favoriteFilterButton = [self sidebarButtonWithTitle:@"Избранное" symbol:@"star" tag:MRDPConnectionFilterFavorites];
	self.allFilterButton = [self sidebarButtonWithTitle:@"Устройства" symbol:@"desktopcomputer" tag:MRDPConnectionFilterAll];
	self.recentFilterButton = [self sidebarButtonWithTitle:@"Недавние" symbol:@"clock" tag:MRDPConnectionFilterRecent];
	self.appsFilterButton = [self sidebarButtonWithTitle:@"Приложения" symbol:@"square.grid.2x2" tag:MRDPConnectionFilterApps];
	NSMutableArray *countLabels = [NSMutableArray array];
	for (NSUInteger index = 0; index < 4; index++)
	{
		NSTextField *countLabel = MRDPLabel(@"", 11, NSFontWeightMedium, [NSColor tertiaryLabelColor]);
		[countLabel setAlignment:NSTextAlignmentRight];
		[self.sidebarView addSubview:countLabel];
		[countLabels addObject:countLabel];
	}
	self.sidebarCountLabels = countLabels;

	self.groupsLabel = MRDPLabel(@"Группы", 11, NSFontWeightSemibold, [NSColor tertiaryLabelColor]);
	[self.sidebarView addSubview:self.groupsLabel];
	self.groupContainer = [[[MRDPFlippedView alloc] initWithFrame:NSMakeRect(8, 260, 214, 200)] autorelease];
	[self.sidebarView addSubview:self.groupContainer];

	self.sidebarCountLabel = MRDPLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
	[self.sidebarView addSubview:self.sidebarCountLabel];

	self.settingsButton = MRDPButton(@"Настройки", @"gearshape", self, @selector(onSettings:));
	[self.settingsButton setAlignment:NSTextAlignmentLeft];
	[self.settingsButton setCenterContent:NO];
	[self.settingsButton setContentLeftPadding:12.0];
	[self.settingsButton setToolTip:@"Настройки выбранного подключения (⌘,)"];
	[self.sidebarView addSubview:self.settingsButton];
}

- (NSScrollView *)makeContentScrollView
{
	NSScrollView *scrollView = [[[NSScrollView alloc] initWithFrame:NSZeroRect] autorelease];
	[scrollView setHasVerticalScroller:YES];
	[scrollView setHasHorizontalScroller:NO];
	[scrollView setAutohidesScrollers:YES];
	[scrollView setBorderType:NSNoBorder];
	[scrollView setDrawsBackground:NO];
	return scrollView;
}

- (void)buildMainView
{
	self.listTitleLabel = MRDPLabel(@"Устройства", 22, NSFontWeightBold, [NSColor labelColor]);
	[self.mainView addSubview:self.listTitleLabel];
	self.listCountLabel = MRDPLabel(@"", 12, NSFontWeightRegular, [NSColor secondaryLabelColor]);
	[self.mainView addSubview:self.listCountLabel];

	self.gridView = [[[MRDPGridView alloc] initWithFrame:NSMakeRect(0, 0, 600, 400)] autorelease];
	self.gridScrollView = [self makeContentScrollView];
	[self.gridScrollView setDocumentView:self.gridView];
	[self.mainView addSubview:self.gridScrollView];

	self.profileScrollView = [self makeContentScrollView];
	MRDPProfileTableView *table = [[[MRDPProfileTableView alloc] initWithFrame:NSZeroRect] autorelease];
	table.dialog = self;
	self.tableView = table;
	[table setHeaderView:nil];
	[table setRowHeight:74];
	[table setIntercellSpacing:NSMakeSize(0, 0)];
	[table setUsesAlternatingRowBackgroundColors:NO];
	[table setSelectionHighlightStyle:NSTableViewSelectionHighlightStyleNone];
	[table setAllowsMultipleSelection:NO];
	[table setBackgroundColor:[NSColor clearColor]];
	[table setGridColor:[NSColor clearColor]];
	if (@available(macOS 11.0, *))
		[table setStyle:NSTableViewStylePlain];
	[table setDataSource:self];
	[table setDelegate:self];
	[table setTarget:self];
	[table setDoubleAction:@selector(onTableDoubleClick:)];
	NSTableColumn *column = [[[NSTableColumn alloc] initWithIdentifier:@"ProfileColumn"] autorelease];
	[column setWidth:470];
	[table addTableColumn:column];
	[self.profileScrollView setDocumentView:table];
	[self.mainView addSubview:self.profileScrollView];

	self.emptyStateIcon = [[[NSImageView alloc] initWithFrame:NSZeroRect] autorelease];
	[self.emptyStateIcon setImageScaling:NSImageScaleProportionallyUpOrDown];
	[self.emptyStateIcon setContentTintColor:[NSColor tertiaryLabelColor]];
	[self.mainView addSubview:self.emptyStateIcon];
	self.emptyStateLabel = MRDPLabel(@"", 17, NSFontWeightSemibold, [NSColor labelColor]);
	[self.emptyStateLabel setAlignment:NSTextAlignmentCenter];
	[self.mainView addSubview:self.emptyStateLabel];
	self.emptyStateDetailLabel = MRDPLabel(@"", 12, NSFontWeightRegular, [NSColor secondaryLabelColor]);
	[self.emptyStateDetailLabel setAlignment:NSTextAlignmentCenter];
	[self.emptyStateDetailLabel setLineBreakMode:NSLineBreakByWordWrapping];
	[self.emptyStateDetailLabel setMaximumNumberOfLines:0];
	[self.mainView addSubview:self.emptyStateDetailLabel];
	self.emptyStateButton = [NSButton buttonWithTitle:@"" target:self action:@selector(onEmptyStateAction:)];
	[self.emptyStateButton setBezelStyle:NSBezelStyleRounded];
	[self.emptyStateButton setControlSize:NSControlSizeLarge];
	[self.emptyStateButton setKeyEquivalent:@""];
	[self.mainView addSubview:self.emptyStateButton];

	self.listFooterView = [[[MRDPFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 890, 30)] autorelease];
	[self.listFooterView setWantsLayer:YES];
	NSBox *separator = [[[NSBox alloc] initWithFrame:NSMakeRect(0, 0, 890, 1)] autorelease];
	[separator setBoxType:NSBoxSeparator];
	[separator setAutoresizingMask:NSViewWidthSizable];
	[self.listFooterView addSubview:separator];
	self.listFooterStatusLabel = MRDPLabel(@"", 11, NSFontWeightMedium, MRDPSecondaryTextColor());
	self.listFooterMetaLabel = MRDPLabel(@"", 11, NSFontWeightRegular, MRDPSecondaryTextColor());
	self.toolbarStatusLabel = MRDPLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
	[self.toolbarStatusLabel setAlignment:NSTextAlignmentRight];
	[self.listFooterView addSubview:self.listFooterStatusLabel];
	[self.listFooterView addSubview:self.listFooterMetaLabel];
	[self.listFooterView addSubview:self.toolbarStatusLabel];
	[self.mainView addSubview:self.listFooterView];
}

- (void)buildToolbar
{
	NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:MRDPToolbarIdentifier];
	[toolbar setDelegate:self];
	[toolbar setDisplayMode:NSToolbarDisplayModeIconAndLabel];
	[toolbar setAllowsUserCustomization:NO];
	[[self window] setToolbar:toolbar];
	[toolbar release];
	[self updateToolbarMenus];
}

- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar
{
	return @[ MRDPToolbarSidebarItem, NSToolbarSidebarTrackingSeparatorItemIdentifier,
		      NSToolbarFlexibleSpaceItemIdentifier, MRDPToolbarAddItem, MRDPToolbarViewItem,
		      MRDPToolbarSortItem, MRDPToolbarFilterItem, MRDPToolbarSettingsItem, MRDPToolbarSearchItem ];
}

- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar
{
	return [self toolbarDefaultItemIdentifiers:toolbar];
}

- (NSMenuItem *)addMenuItemTo:(NSMenu *)menu title:(NSString *)title action:(SEL)action tag:(NSInteger)tag
{
	NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:@""];
	[item setTarget:self];
	[item setTag:tag];
	return item;
}

- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar
        itemForItemIdentifier:(NSToolbarItemIdentifier)identifier
    willBeInsertedIntoToolbar:(BOOL)flag
{
	if ([identifier isEqualToString:MRDPToolbarSidebarItem])
	{
		NSToolbarItem *item = [[[NSToolbarItem alloc] initWithItemIdentifier:identifier] autorelease];
		[item setImage:MRDPSystemImage(@"sidebar.left", @"Боковая панель")];
		[item setLabel:@"Панель"];
		[item setToolTip:@"Показать или скрыть боковую панель"];
		[item setTarget:self.splitController];
		[item setAction:@selector(toggleSidebar:)];
		return item;
	}
	if ([identifier isEqualToString:MRDPToolbarAddItem])
	{
		NSMenu *menu = [[[NSMenu alloc] initWithTitle:@"Добавить"] autorelease];
		NSMenuItem *addItem = [self addMenuItemTo:menu title:@"Добавить подключение…" action:@selector(onAddProfile:) tag:0];
		[addItem setImage:MRDPSystemImage(@"desktopcomputer", nil)];
		NSMenuItem *importItem = [self addMenuItemTo:menu title:@"Импорт файла .rdp…" action:@selector(onImportProfiles:) tag:0];
		[importItem setImage:MRDPSystemImage(@"square.and.arrow.down", nil)];
		NSMenuToolbarItem *item = [[[NSMenuToolbarItem alloc] initWithItemIdentifier:identifier] autorelease];
		[item setMenu:menu];
		[item setShowsIndicator:NO];
		[item setImage:MRDPSystemImage(@"plus", @"Добавить")];
		[item setLabel:@"Добавить"];
		[item setToolTip:@"Добавить подключение или импортировать файл .rdp"];
		return item;
	}
	if ([identifier isEqualToString:MRDPToolbarViewItem])
	{
		NSSegmentedControl *control = [NSSegmentedControl segmentedControlWithImages:@[
			MRDPSystemImage(@"square.grid.2x2", @"Плитки"), MRDPSystemImage(@"list.bullet", @"Список") ]
		                                                               trackingMode:NSSegmentSwitchTrackingSelectOne
		                                                                     target:self
		                                                                     action:@selector(onViewModeChanged:)];
		[control setToolTip:@"Плитки" forSegment:MRDPViewModeGrid];
		[control setToolTip:@"Список" forSegment:MRDPViewModeList];
		[control setSelectedSegment:self.viewMode];
		self.viewModeControl = control;
		NSToolbarItem *item = [[[NSToolbarItem alloc] initWithItemIdentifier:identifier] autorelease];
		[item setView:control];
		[item setLabel:@"Вид"];
		return item;
	}
	if ([identifier isEqualToString:MRDPToolbarSortItem])
	{
		NSMenu *menu = [[[NSMenu alloc] initWithTitle:@"Сортировка"] autorelease];
		[self addMenuItemTo:menu title:@"В порядке добавления" action:@selector(onSortChanged:) tag:MRDPSortModeManual];
		[self addMenuItemTo:menu title:@"По имени" action:@selector(onSortChanged:) tag:MRDPSortModeName];
		[self addMenuItemTo:menu title:@"По последнему подключению" action:@selector(onSortChanged:) tag:MRDPSortModeRecent];
		self.sortMenu = menu;
		NSMenuToolbarItem *item = [[[NSMenuToolbarItem alloc] initWithItemIdentifier:identifier] autorelease];
		[item setMenu:menu];
		[item setShowsIndicator:NO];
		[item setImage:MRDPSystemImage(@"arrow.up.arrow.down", @"Сортировка")];
		[item setLabel:@"Сортировка"];
		[self updateToolbarMenus];
		return item;
	}
	if ([identifier isEqualToString:MRDPToolbarFilterItem])
	{
		NSMenu *menu = [[[NSMenu alloc] initWithTitle:@"Фильтр"] autorelease];
		[self addMenuItemTo:menu title:@"Все подключения" action:@selector(onStatusFilterChanged:) tag:MRDPStatusFilterAll];
		[menu addItem:[NSMenuItem separatorItem]];
		[self addMenuItemTo:menu title:@"Доступные" action:@selector(onStatusFilterChanged:) tag:MRDPStatusFilterAvailable];
		[self addMenuItemTo:menu title:@"Недоступные" action:@selector(onStatusFilterChanged:) tag:MRDPStatusFilterUnreachable];
		[self addMenuItemTo:menu title:@"Не проверенные" action:@selector(onStatusFilterChanged:) tag:MRDPStatusFilterUnchecked];
		self.filterMenu = menu;
		NSMenuToolbarItem *item = [[[NSMenuToolbarItem alloc] initWithItemIdentifier:identifier] autorelease];
		[item setMenu:menu];
		[item setShowsIndicator:NO];
		[item setImage:MRDPSystemImage(@"line.3.horizontal.decrease.circle", @"Фильтр")];
		[item setLabel:@"Фильтр"];
		[item setToolTip:@"Показать подключения по результату проверки порта"];
		[self updateToolbarMenus];
		return item;
	}
	if ([identifier isEqualToString:MRDPToolbarSettingsItem])
	{
		NSToolbarItem *item = [[[NSToolbarItem alloc] initWithItemIdentifier:identifier] autorelease];
		[item setImage:MRDPSystemImage(@"gearshape", @"Настройки")];
		[item setLabel:@"Настройки"];
		[item setToolTip:@"Настройки выбранного подключения (⌘,)"];
		[item setTarget:self];
		[item setAction:@selector(onSettings:)];
		return item;
	}
	if ([identifier isEqualToString:MRDPToolbarSearchItem])
	{
		NSSearchToolbarItem *item = [[[NSSearchToolbarItem alloc] initWithItemIdentifier:identifier] autorelease];
		[item setLabel:@"Поиск"];
		[item setPreferredWidthForSearchField:220];
		NSSearchField *field = [item searchField];
		[field setPlaceholderString:@"Поиск"];
		[field setTarget:self];
		[field setAction:@selector(onSearchCommit:)];
		[field setDelegate:self];
		self.searchField = field;
		return item;
	}
	return nil;
}

- (void)updateToolbarMenus
{
	for (NSMenuItem *item in [self.sortMenu itemArray])
		[item setState:[item tag] == self.sortMode ? NSControlStateValueOn : NSControlStateValueOff];
	for (NSMenuItem *item in [self.filterMenu itemArray])
	{
		if (![item isSeparatorItem])
			[item setState:[item tag] == self.statusFilter ? NSControlStateValueOn : NSControlStateValueOff];
	}
	for (NSToolbarItem *item in [[[self window] toolbar] items])
	{
		if ([[item itemIdentifier] isEqualToString:MRDPToolbarFilterItem])
			[item setImage:MRDPSystemImage(self.statusFilter == MRDPStatusFilterAll ? @"line.3.horizontal.decrease.circle"
			                                                                         : @"line.3.horizontal.decrease.circle.fill",
			                               @"Фильтр")];
	}
}

- (MRDPPaddedButton *)settingsFooterButton:(NSString *)title symbol:(NSString *)symbol action:(SEL)action
{
	MRDPPaddedButton *button = MRDPButton(title, symbol, self, action);
	[button setCenterContent:YES];
	[self.inspectorPane addSubview:button];
	return button;
}

- (void)buildSettingsWindow
{
	MRDPDialogWindow *settings = [[MRDPDialogWindow alloc] initWithContentRect:NSMakeRect(0, 0, 820, 600)
	                                                                 styleMask:(NSWindowStyleMaskTitled          |
	                                                                           NSWindowStyleMaskClosable        |
	                                                                           NSWindowStyleMaskMiniaturizable  |
	                                                                           NSWindowStyleMaskResizable       |
	                                                                           NSWindowStyleMaskFullSizeContentView)
	                                                                   backing:NSBackingStoreBuffered
	                                                                     defer:YES];
	settings.dialog = self;
	[settings setReleasedWhenClosed:NO];
	[settings setTitle:@"Настройки"];
	[settings setTitleVisibility:NSWindowTitleHidden];
	[settings setTitlebarAppearsTransparent:YES];
	[settings setMinSize:NSMakeSize(760, 480)];
	[settings setDelegate:self];
	self.settingsWindow = settings;
	[settings release];

	MRDPLayoutView *root = [[[MRDPLayoutView alloc] initWithFrame:NSMakeRect(0, 0, 820, 600)] autorelease];
	root.layoutTarget = self;
	root.layoutAction = @selector(layoutSettingsWindow);
	[self.settingsWindow setContentView:root];

	self.settingsSidebarView = MRDPCreateSidebarBackdrop(NSMakeRect(0, 0, MRDPSettingsSidebarWidth, 600));
	[self.settingsSidebarView setAutoresizingMask:NSViewNotSizable];
	[root addSubview:self.settingsSidebarView];

	NSTableView *sectionTable = [[[NSTableView alloc] initWithFrame:NSZeroRect] autorelease];
	[sectionTable setHeaderView:nil];
	[sectionTable setRowHeight:30];
	[sectionTable setIntercellSpacing:NSMakeSize(0, 4)];
	[sectionTable setBackgroundColor:[NSColor clearColor]];
	[sectionTable setAllowsEmptySelection:NO];
	if (@available(macOS 11.0, *))
		[sectionTable setStyle:NSTableViewStyleSourceList];
	[sectionTable setDataSource:self];
	[sectionTable setDelegate:self];
	NSTableColumn *sectionColumn = [[[NSTableColumn alloc] initWithIdentifier:@"SettingsSection"] autorelease];
	[sectionColumn setWidth:MRDPSettingsSidebarWidth - 24];
	[sectionTable addTableColumn:sectionColumn];
	self.settingsSectionTable = sectionTable;
	self.settingsSectionScrollView = [self makeContentScrollView];
	[self.settingsSectionScrollView setDocumentView:sectionTable];
	[self.settingsSidebarView addSubview:self.settingsSectionScrollView];

	self.inspectorPane = [[[MRDPFlippedView alloc] initWithFrame:NSZeroRect] autorelease];
	[root addSubview:self.inspectorPane];

	self.headerTitleLabel = MRDPLabel(@"", 15, NSFontWeightSemibold, [NSColor labelColor]);
	self.headerSubtitleLabel = MRDPLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
	self.inspectorStatusLabel = MRDPLabel(@"", 11, NSFontWeightMedium, [NSColor secondaryLabelColor]);
	[self.inspectorStatusLabel setAlignment:NSTextAlignmentRight];
	self.favoriteButton = [NSButton buttonWithTitle:@"" target:self action:@selector(onToggleFavorite:)];
	[self.favoriteButton setBordered:NO];
	[self.favoriteButton setImagePosition:NSImageOnly];
	[self.favoriteButton setImageScaling:NSImageScaleProportionallyUpOrDown];
	self.sectionTitleLabel = MRDPLabel(@"", 20, NSFontWeightBold, [NSColor labelColor]);
	self.inspectorSeparator = [[[NSView alloc] initWithFrame:NSZeroRect] autorelease];
	[self.inspectorSeparator setWantsLayer:YES];
	for (NSView *view in @[ self.headerTitleLabel, self.headerSubtitleLabel, self.inspectorStatusLabel,
	                        self.favoriteButton, self.inspectorSeparator, self.sectionTitleLabel ])
		[self.inspectorPane addSubview:view];

	self.inspectorScrollView = [self makeContentScrollView];
	[self.inspectorPane addSubview:self.inspectorScrollView];

	self.probeButton = [self settingsFooterButton:@"Проверить" symbol:@"dot.radiowaves.left.and.right" action:@selector(onProbe:)];
	[self.probeButton setToolTip:@"Проверить, отвечает ли RDP-порт (⌘R)"];
	/* Secondary actions are icon-only so the footer fits the minimum width. */
	self.duplicateButton = [self settingsFooterButton:@"" symbol:@"doc.on.doc" action:@selector(onDuplicateProfile:)];
	[self.duplicateButton setToolTip:@"Дублировать подключение (⌘D)"];
	[self.duplicateButton setAccessibilityLabel:@"Дублировать"];
	self.deleteButton = [self settingsFooterButton:@"" symbol:@"trash" action:@selector(onDeleteProfile:)];
	[self.deleteButton setToolTip:@"Удалить подключение"];
	[self.deleteButton setAccessibilityLabel:@"Удалить"];
	self.saveButton = [self settingsFooterButton:@"Сохранить" symbol:nil action:@selector(onSaveProfile:)];
	[self.saveButton setKeyEquivalent:@"s"];
	[self.saveButton setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
	self.connectButton = [self settingsFooterButton:@"Подключиться" symbol:@"arrow.right.circle.fill" action:@selector(onConnect:)];
	[self.connectButton setKeyEquivalent:@"\r"];
	MRDPStyleDestructiveButton(self.deleteButton);
	MRDPStyleButton(self.connectButton, YES);

	[sectionTable reloadData];
	[sectionTable selectRowIndexes:[NSIndexSet indexSetWithIndex:self.activeInspectorTab] byExtendingSelection:NO];
	[self.settingsWindow center];
	[self.settingsWindow setFrameAutosaveName:@"MacRDPSettingsWindow"];
	[self layoutSettingsWindow];
}

- (void)layoutSidebar
{
	/* AppKit resizes the view while it is being inserted, before the
	 * sidebar controls exist. */
	if (!self.settingsButton)
		return;
	NSRect bounds = [self.sidebarView bounds];
	CGFloat width = bounds.size.width;
	CGFloat height = bounds.size.height;
	CGFloat y = MAX(52.0, [self.sidebarView safeAreaInsets].top + 10.0);
	NSArray *filterButtons = @[ self.favoriteFilterButton, self.allFilterButton, self.recentFilterButton, self.appsFilterButton ];
	for (NSUInteger index = 0; index < [filterButtons count]; index++)
	{
		[filterButtons[index] setFrame:NSMakeRect(10, y, width - 20, 30)];
		[self.sidebarCountLabels[index] setFrame:NSMakeRect(width - 64, y + 7, 40, 16)];
		y += 32;
	}
	y += 16;
	[self.groupsLabel setFrame:NSMakeRect(20, y, width - 40, 16)];
	y += 22;
	CGFloat bottomReserved = 84;
	[self.groupContainer setFrame:NSMakeRect(8, y, width - 16, MAX(40, height - y - bottomReserved))];
	for (NSButton *button in self.groupButtons)
		[button setFrame:NSMakeRect(2, [button frame].origin.y, width - 20, 28)];
	[self.sidebarCountLabel setFrame:NSMakeRect(20, height - 74, width - 40, 16)];
	[self.settingsButton setFrame:NSMakeRect(10, height - 50, width - 20, 32)];
}

- (void)layoutMainView
{
	if (!self.listFooterView)
		return;
	NSRect bounds = [self.mainView bounds];
	CGFloat width = bounds.size.width;
	CGFloat height = bounds.size.height;
	CGFloat headerY = [self.mainView safeAreaInsets].top + 14.0;
	CGFloat footerHeight = 30.0;

	[self.listTitleLabel setFrame:NSMakeRect(MRDPGridPadding, headerY, width - MRDPGridPadding * 2.0, 30)];
	[self.listCountLabel setFrame:NSMakeRect(MRDPGridPadding + 1.0, headerY + 32, width - MRDPGridPadding * 2.0, 16)];

	CGFloat contentY = headerY + 58.0;
	CGFloat contentHeight = MAX(80.0, height - contentY - footerHeight);
	[self.gridScrollView setFrame:NSMakeRect(0, contentY, width, contentHeight)];
	NSRect listFrame = NSMakeRect(12, contentY, MAX(200.0, width - 24), contentHeight);
	[self.profileScrollView setFrame:listFrame];
	NSTableColumn *column = [[self.tableView tableColumns] firstObject];
	CGFloat tableWidth = MAX(300.0, [self.profileScrollView contentSize].width);
	[column setWidth:tableWidth];
	[self.tableView setFrame:NSMakeRect(0, 0, tableWidth, MAX(contentHeight, [self.tableView numberOfRows] * 74))];
	CGFloat emptyTop = contentY + MAX(40.0, floor((contentHeight - 230.0) / 2.0));
	CGFloat emptyWidth = MIN(420.0, MAX(200.0, width - 80));
	CGFloat emptyX = floor((width - emptyWidth) / 2.0);
	[self.emptyStateIcon setFrame:NSMakeRect(floor(width / 2.0 - 32.0), emptyTop, 64, 56)];
	[self.emptyStateLabel setFrame:NSMakeRect(emptyX, emptyTop + 72, emptyWidth, 24)];
	[self.emptyStateDetailLabel setFrame:NSMakeRect(emptyX, emptyTop + 100, emptyWidth, 48)];
	[self.emptyStateButton sizeToFit];
	NSRect buttonFrame = [self.emptyStateButton frame];
	buttonFrame.size.width = MAX(180.0, buttonFrame.size.width + 24.0);
	[self.emptyStateButton setFrame:NSMakeRect(floor(width / 2.0 - buttonFrame.size.width / 2.0), emptyTop + 160,
	                                           buttonFrame.size.width, buttonFrame.size.height)];

	[self.listFooterView setFrame:NSMakeRect(0, height - footerHeight, width, footerHeight)];
	CGFloat statusWidth = MIN(360.0, width * 0.4);
	[self.listFooterStatusLabel setFrame:NSMakeRect(MRDPGridPadding, 7, 96, 16)];
	[self.listFooterMetaLabel setFrame:NSMakeRect(MRDPGridPadding + 100, 7, MAX(60.0, width - MRDPGridPadding - 100 - statusWidth - 32), 16)];
	[self.toolbarStatusLabel setFrame:NSMakeRect(width - MRDPGridPadding - statusWidth, 7, statusWidth, 16)];
	[self layoutGrid];
}

- (void)layoutGrid
{
	if (!self.gridScrollView)
		return;

	CGFloat available = [self.gridScrollView contentSize].width;
	NSInteger columns = MAX(1, (NSInteger)floor((available - MRDPGridPadding * 2.0 + MRDPCardSpacing) /
	                                            (MRDPCardMinimumWidth + MRDPCardSpacing)));
	CGFloat cardWidth = MAX(160.0, floor((available - MRDPGridPadding * 2.0 - MRDPCardSpacing * (columns - 1)) / columns));
	CGFloat cardHeight = [MRDPProfileCardView heightForWidth:cardWidth];
	NSUInteger count = [self.cardViews count];
	NSUInteger rows = (count + (NSUInteger)columns - 1) / (NSUInteger)columns;
	CGFloat topPadding = 6.0;
	CGFloat documentHeight = MAX([self.gridScrollView contentSize].height,
	                             topPadding + rows * (cardHeight + MRDPCardSpacing) + MRDPGridPadding);
	[self.gridView setFrame:NSMakeRect(0, 0, available, documentHeight)];
	for (NSUInteger index = 0; index < count; index++)
	{
		NSInteger column = (NSInteger)(index % (NSUInteger)columns);
		NSInteger row = (NSInteger)(index / (NSUInteger)columns);
		MRDPProfileCardView *card = self.cardViews[index];
		[card setFrame:NSMakeRect(MRDPGridPadding + column * (cardWidth + MRDPCardSpacing),
		                          topPadding + row * (cardHeight + MRDPCardSpacing), cardWidth, cardHeight)];
	}
}

- (void)layoutSettingsWindow
{
	if (!self.connectButton)
		return;
	NSView *root = [self.settingsWindow contentView];
	NSRect bounds = [root bounds];
	CGFloat height = bounds.size.height;
	[self.settingsSidebarView setFrame:NSMakeRect(0, 0, MRDPSettingsSidebarWidth, height)];
	CGFloat sidebarTop = 52.0;
	[self.settingsSectionScrollView setFrame:NSMakeRect(8, 12, MRDPSettingsSidebarWidth - 16, MAX(60.0, height - sidebarTop - 12))];

	CGFloat paneWidth = MAX(300.0, bounds.size.width - MRDPSettingsSidebarWidth);
	[self.inspectorPane setFrame:NSMakeRect(MRDPSettingsSidebarWidth, 0, paneWidth, height)];
	CGFloat margin = 28.0;
	CGFloat innerWidth = paneWidth - margin * 2.0;
	[self.headerTitleLabel setFrame:NSMakeRect(margin, 14, innerWidth - 220, 20)];
	[self.headerSubtitleLabel setFrame:NSMakeRect(margin, 34, innerWidth - 220, 16)];
	[self.inspectorStatusLabel setFrame:NSMakeRect(paneWidth - margin - 240, 36, 210, 16)];
	[self.favoriteButton setFrame:NSMakeRect(paneWidth - margin - 22, 18, 22, 22)];
	[self.inspectorSeparator setFrame:NSMakeRect(margin, 60, innerWidth, 1)];
	[self.sectionTitleLabel setFrame:NSMakeRect(margin, 72, innerWidth, 28)];

	CGFloat footerY = height - 52.0;
	CGFloat scrollY = 108.0;
	[self.inspectorScrollView setFrame:NSMakeRect(margin - 4.0, scrollY, innerWidth + 8.0, MAX(80.0, footerY - scrollY - 10.0))];
	CGFloat contentWidth = [self.inspectorScrollView contentSize].width - 8.0;
	if (self.inspectorContentView && contentWidth > 100.0)
	{
		NSRect contentFrame = [self.inspectorContentView frame];
		contentFrame.size.width = contentWidth;
		contentFrame.origin.x = 4.0;
		[self.inspectorContentView setFrame:contentFrame];
	}

	CGFloat x = margin;
	[self.probeButton setFrame:NSMakeRect(x, footerY, 112, 32)];
	x += 118;
	[self.duplicateButton setFrame:NSMakeRect(x, footerY, 36, 32)];
	x += 42;
	[self.deleteButton setFrame:NSMakeRect(x, footerY, 36, 32)];
	[self.connectButton setFrame:NSMakeRect(paneWidth - margin - 150, footerY, 150, 32)];
	[self.saveButton setFrame:NSMakeRect(paneWidth - margin - 150 - 8 - 104, footerY, 104, 32)];
}

- (void)windowDidResize:(NSNotification *)notification
{
	if ([notification object] == self.settingsWindow)
	{
		[self layoutSettingsWindow];
		return;
	}
	[self layoutSidebar];
	[self layoutMainView];
}

- (void)rebuildSidebarGroups
{
	for (NSView *view in [[[self.groupContainer subviews] copy] autorelease])
		[view removeFromSuperview];

	NSArray *groups = [self profileGroups];
	NSMutableArray *buttons = [NSMutableArray arrayWithCapacity:[groups count]];
	CGFloat y = 0;
	for (NSString *group in groups)
	{
		MRDPPaddedButton *button = MRDPButton(group, @"folder", self, @selector(onSidebarGroup:));
		[button setButtonType:NSButtonTypePushOnPushOff];
		[button setAlignment:NSTextAlignmentLeft];
		[button setCenterContent:NO];
		[button setContentLeftPadding:12.0];
		[button setIdentifier:group];
		[button setFrame:NSMakeRect(2, y, [self.groupContainer bounds].size.width - 4, 28)];
		[self.groupContainer addSubview:button];
		[buttons addObject:button];
		y += 30;
	}
	self.groupButtons = buttons;
	[self updateSidebarSelection];
}

- (void)rebuildGrid
{
	for (MRDPProfileCardView *card in self.cardViews)
	{
		/* A card may be removed while its own star button is still delivering
		 * an action; keep it alive until the current event finishes. */
		[[card retain] autorelease];
		card.dialog = nil;
		[card removeFromSuperview];
	}
	[self.cardViews removeAllObjects];

	for (NSNumber *number in [self visibleProfileIndexes])
	{
		NSInteger profileIndex = [number integerValue];
		MRDPProfileCardView *card = [[[MRDPProfileCardView alloc] initWithFrame:NSMakeRect(0, 0, 220, 190)] autorelease];
		card.dialog = self;
		[card configureWithProfile:self.profiles[profileIndex] index:profileIndex
		                  snapshot:[self snapshotForProfile:self.profiles[profileIndex]]];
		card.selected = profileIndex == self.selectedIndex;
		[self.gridView addSubview:card];
		[self.cardViews addObject:card];
	}
	[self layoutGrid];
}

- (void)refreshCardForProfileIndex:(NSInteger)profileIndex
{
	if (profileIndex < 0 || profileIndex >= (NSInteger)[self.profiles count])
		return;
	for (MRDPProfileCardView *card in self.cardViews)
	{
		if (card.profileIndex == profileIndex)
			[card configureWithProfile:self.profiles[profileIndex] index:profileIndex
			                  snapshot:[self snapshotForProfile:self.profiles[profileIndex]]];
	}
}

- (NSImage *)snapshotForProfile:(NSDictionary *)profile
{
	NSString *identifier = MRDPString(profile[@"id"]);
	if ([identifier length] == 0)
		return nil;
	id cached = self.thumbnailCache[identifier];
	if (!cached)
	{
		NSImage *image = MacRDPThumbnailLoad(identifier);
		cached = image ? (id)image : (id)[NSNull null];
		self.thumbnailCache[identifier] = cached;
	}
	return [cached isKindOfClass:[NSImage class]] ? cached : nil;
}

- (void)onCardConnect:(NSButton *)sender
{
	NSInteger profileIndex = [sender tag];
	if (profileIndex < 0 || profileIndex >= (NSInteger)[self.profiles count])
		return;
	[self userSelectProfileAtIndex:profileIndex];
	if (profileIndex == self.selectedIndex)
		[self onConnect:nil];
}

- (void)updateCardSelection
{
	for (MRDPProfileCardView *card in self.cardViews)
		card.selected = card.profileIndex == self.selectedIndex;
}


#pragma mark - Data model and binding

- (NSArray *)visibleProfileIndexes
{
	if (self.filterMode == MRDPConnectionFilterApps)
		return @[];

	NSString *query = [[self.searchField stringValue] lowercaseString];
	NSMutableArray *visible = [NSMutableArray array];
	for (NSUInteger index = 0; index < [self.profiles count]; index++)
	{
		NSDictionary *profile = self.profiles[index];
		if (self.filterMode == MRDPConnectionFilterFavorites && ![profile[@"favorite"] boolValue])
			continue;
		if (self.filterMode == MRDPConnectionFilterRecent && !profile[@"lastConnectedAt"])
			continue;
		if (self.filterMode == MRDPConnectionFilterGroup && ![profile[@"group"] isEqualToString:self.selectedGroup])
			continue;
		NSString *probeStatus = MRDPString(profile[@"probeStatus"]);
		if (self.statusFilter == MRDPStatusFilterAvailable && ![probeStatus isEqualToString:@"available"])
			continue;
		if (self.statusFilter == MRDPStatusFilterUnreachable && ![probeStatus isEqualToString:@"unreachable"])
			continue;
		if (self.statusFilter == MRDPStatusFilterUnchecked && [probeStatus length] > 0)
			continue;

		if ([query length] > 0)
		{
			NSString *haystack = [[NSString stringWithFormat:@"%@ %@ %@ %@",
			                               MRDPString(profile[@"name"]),
			                               MRDPString(profile[@"server"]),
			                               MRDPString(profile[@"username"]),
			                               MRDPString(profile[@"group"])] lowercaseString];
			if ([haystack rangeOfString:query].location == NSNotFound)
				continue;
		}
		[visible addObject:@(index)];
	}

	if (self.filterMode == MRDPConnectionFilterRecent)
	{
		[visible sortUsingComparator:^NSComparisonResult(NSNumber *left, NSNumber *right) {
			NSDate *leftDate = self.profiles[[left integerValue]][@"lastConnectedAt"];
			NSDate *rightDate = self.profiles[[right integerValue]][@"lastConnectedAt"];
			return [rightDate compare:leftDate];
		}];
	}
	else if (self.sortMode == MRDPSortModeName)
	{
		[visible sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSNumber *left, NSNumber *right) {
			return [MRDPString(self.profiles[[left integerValue]][@"name"])
			    localizedStandardCompare:MRDPString(self.profiles[[right integerValue]][@"name"])];
		}];
	}
	else if (self.sortMode == MRDPSortModeRecent)
	{
		[visible sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSNumber *left, NSNumber *right) {
			NSDate *leftDate = self.profiles[[left integerValue]][@"lastConnectedAt"];
			NSDate *rightDate = self.profiles[[right integerValue]][@"lastConnectedAt"];
			BOOL hasLeft = [leftDate isKindOfClass:[NSDate class]];
			BOOL hasRight = [rightDate isKindOfClass:[NSDate class]];
			if (hasLeft && hasRight)
				return [rightDate compare:leftDate];
			if (hasLeft != hasRight)
				return hasLeft ? NSOrderedAscending : NSOrderedDescending;
			return NSOrderedSame;
		}];
	}
	return visible;
}

- (NSInteger)profileIndexForVisibleRow:(NSInteger)row
{
	NSArray *visible = [self visibleProfileIndexes];
	if (row < 0 || row >= (NSInteger)[visible count])
		return NSNotFound;
	return [visible[row] integerValue];
}

- (void)reloadProfiles
{
	NSArray *visible = [self visibleProfileIndexes];
	NSInteger selectedRow = [visible indexOfObject:@(self.selectedIndex)];
	BOOL hasSelection = selectedRow != NSNotFound;
	BOOL hasVisibleProfiles = [visible count] > 0;

	/* Reconcile the table before changing the inspector. NSTableView can keep
	 * recycled row views alive for one layout pass; hiding the scroll view while
	 * the filtered result is empty prevents stale cards from showing through the
	 * empty state. */
	[self.tableView deselectAll:nil];
	[self.tableView noteNumberOfRowsChanged];
	[self.tableView reloadData];
	[self rebuildGrid];
	BOOL gridMode = self.viewMode == MRDPViewModeGrid;
	[self.profileScrollView setHidden:!hasVisibleProfiles || gridMode];
	[self.gridScrollView setHidden:!hasVisibleProfiles || !gridMode];
	[self updateEmptyStateVisible:!hasVisibleProfiles];

	if (hasSelection)
	{
		[self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:selectedRow] byExtendingSelection:NO];
	}
	else if (hasVisibleProfiles)
	{
		[self updateSidebarSelection];
		[self updateCounts];
		NSInteger fallbackIndex = [visible[0] integerValue];
		for (NSNumber *number in visible)
		{
			if ([MRDPString(self.profiles[[number integerValue]][@"id"]) isEqualToString:self.preferredProfileIdentifier])
			{
				fallbackIndex = [number integerValue];
				break;
			}
		}
		[self selectProfileAtIndex:fallbackIndex];
		[self scrollSelectionToVisible];
		return;
	}
	else
	{
		self.selectedIndex = -1;
		self.passwordLoadGeneration++;
		self.passwordReady = NO;
		self.passwordDraft = @"";
		[self rebuildInspector];
		[self updateListFooter];
	}

	[self updateSidebarSelection];
	[self updateCounts];
}

typedef NS_ENUM(NSInteger, MRDPEmptyAction)
{
	MRDPEmptyActionNone = 0,
	MRDPEmptyActionAdd = 1,
	MRDPEmptyActionShowAll = 2,
	MRDPEmptyActionReset = 3
};

- (void)updateEmptyStateVisible:(BOOL)visible
{
	for (NSView *view in @[ self.emptyStateIcon, self.emptyStateLabel, self.emptyStateDetailLabel, self.emptyStateButton ])
		[view setHidden:!visible];
	if (!visible)
		return;

	BOOL searching = [[self.searchField stringValue] length] > 0;
	NSString *symbol = @"magnifyingglass";
	NSString *title = @"Ничего не найдено";
	NSString *detail = @"Измените запрос или сбросьте фильтр.";
	NSString *buttonTitle = @"Сбросить поиск и фильтр";
	MRDPEmptyAction action = MRDPEmptyActionReset;
	if ([self.profiles count] == 0)
	{
		symbol = @"display.2";
		title = @"Подключений пока нет";
		detail = @"Добавьте компьютер по имени или IP-адресу либо импортируйте файл .rdp.";
		buttonTitle = @"Добавить подключение";
		action = MRDPEmptyActionAdd;
	}
	else if (self.filterMode == MRDPConnectionFilterApps)
	{
		symbol = @"square.grid.2x2";
		title = @"Приложений нет";
		detail = @"MacRDP подключается к рабочим столам целиком. Отдельные приложения RemoteApp появятся здесь позже.";
		buttonTitle = @"";
		action = MRDPEmptyActionNone;
	}
	else if (!searching && self.statusFilter == MRDPStatusFilterAll && self.filterMode == MRDPConnectionFilterFavorites)
	{
		symbol = @"star";
		title = @"В избранном пусто";
		detail = @"Наведите на карточку и нажмите звёздочку, чтобы закрепить подключение здесь.";
		buttonTitle = @"Показать все устройства";
		action = MRDPEmptyActionShowAll;
	}
	else if (!searching && self.statusFilter == MRDPStatusFilterAll && self.filterMode == MRDPConnectionFilterRecent)
	{
		symbol = @"clock";
		title = @"Недавних подключений нет";
		detail = @"Здесь появятся компьютеры, к которым вы подключались.";
		buttonTitle = @"Показать все устройства";
		action = MRDPEmptyActionShowAll;
	}
	else if (!searching && self.statusFilter == MRDPStatusFilterAll && self.filterMode == MRDPConnectionFilterGroup)
	{
		symbol = @"folder";
		title = [NSString stringWithFormat:@"В группе «%@» пусто", self.selectedGroup ? self.selectedGroup : @""];
		detail = @"Группа подключения выбирается в его настройках, в разделе «Общие».";
		buttonTitle = @"Показать все устройства";
		action = MRDPEmptyActionShowAll;
	}
	else if (!searching && self.statusFilter != MRDPStatusFilterAll)
	{
		symbol = @"line.3.horizontal.decrease.circle";
		title = @"Нет подключений с таким состоянием";
		detail = @"Проверьте порт у подключений (⌘R) или выберите другой фильтр.";
	}
	[self.emptyStateIcon setImage:MRDPSystemImage(symbol, title)];
	[self.emptyStateLabel setStringValue:title];
	[self.emptyStateDetailLabel setStringValue:detail];
	[self.emptyStateButton setTitle:buttonTitle];
	[self.emptyStateButton setTag:action];
	[self.emptyStateButton setHidden:action == MRDPEmptyActionNone];
	[self layoutMainView];
}

- (void)onEmptyStateAction:(NSButton *)sender
{
	switch ([sender tag])
	{
		case MRDPEmptyActionAdd:
			[self onAddProfile:nil];
			break;
		case MRDPEmptyActionShowAll:
			self.filterMode = MRDPConnectionFilterAll;
			self.selectedGroup = nil;
			[self reloadProfiles];
			break;
		case MRDPEmptyActionReset:
			[self.searchField setStringValue:@""];
			self.statusFilter = MRDPStatusFilterAll;
			[self updateToolbarMenus];
			[self reloadProfiles];
			break;
		default:
			break;
	}
}

- (void)updateCounts
{
	NSArray *visible = [self visibleProfileIndexes];
	NSUInteger total = [self.profiles count];
	NSString *filterName = self.filterMode == MRDPConnectionFilterFavorites ? @"Избранное" :
	                        self.filterMode == MRDPConnectionFilterRecent ? @"Недавние" :
	                        self.filterMode == MRDPConnectionFilterApps ? @"Приложения" :
	                        self.filterMode == MRDPConnectionFilterGroup ? self.selectedGroup : @"Устройства";
	[self.listTitleLabel setStringValue:filterName ? filterName : @""];
	NSUInteger favoriteCount = 0;
	NSUInteger recentCount = 0;
	for (NSDictionary *profile in self.profiles)
	{
		if ([profile[@"favorite"] boolValue])
			favoriteCount++;
		if (profile[@"lastConnectedAt"])
			recentCount++;
	}
	NSArray *sidebarCounts = @[ @(favoriteCount), @(total), @(recentCount), @0 ];
	for (NSUInteger index = 0; index < [self.sidebarCountLabels count] && index < [sidebarCounts count]; index++)
	{
		NSUInteger count = [sidebarCounts[index] unsignedIntegerValue];
		[self.sidebarCountLabels[index] setStringValue:count > 0 ? [NSString stringWithFormat:@"%lu", (unsigned long)count] : @""];
	}
	
	NSString *totalGenitive = (total % 10 == 1 && total % 100 != 11) ? @"подключения" : @"подключений";
	if (self.filterMode == MRDPConnectionFilterApps)
		[self.listCountLabel setStringValue:@"Опубликованные приложения RemoteApp"];
	else
		[self.listCountLabel setStringValue:[NSString stringWithFormat:@"%lu из %lu %@",
		                                      (unsigned long)[visible count], (unsigned long)total, totalGenitive]];
	
	NSString *savedWord = (total % 10 == 1 && total % 100 != 11) ? @"сохранённый" : @"сохранённых";
	NSString *nounWord = (total % 10 == 1 && total % 100 != 11) ? @"профиль" : (total % 10 >= 2 && total % 10 <= 4 && (total % 100 < 10 || total % 100 >= 20)) ? @"профиля" : @"профилей";
	[self.sidebarCountLabel setStringValue:[NSString stringWithFormat:@"%lu %@ %@",
	                                        (unsigned long)total, savedWord, nounWord]];
	
	[self.toolbarStatusLabel setStringValue:MRDPPluralString(total, @"профиль", @"профиля", @"профилей")];
	[self updateListFooter];
}

- (void)updateListFooter
{
	if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)[self.profiles count])
	{
		[self.listFooterStatusLabel setStringValue:@""];
		[self.listFooterMetaLabel setStringValue:@"Подключение не выбрано"];
		return;
	}

	NSDictionary *profile = self.profiles[self.selectedIndex];
	NSString *address = MRDPString(profile[@"server"]);
	NSString *host = address;
	uint32_t port = 3389;
	MRDPParseServerAddress(address, &host, &port);
	NSString *probeStatus = MRDPString(profile[@"probeStatus"]);
	if ([probeStatus isEqualToString:@"available"])
	{
		[self.listFooterStatusLabel setStringValue:@"● Доступен"];
		[self.listFooterStatusLabel setTextColor:MRDPSuccessColor()];
	}
	else if ([probeStatus isEqualToString:@"unreachable"])
	{
		[self.listFooterStatusLabel setStringValue:@"● Недоступен"];
		[self.listFooterStatusLabel setTextColor:MRDPErrorColor()];
	}
	else
	{
		[self.listFooterStatusLabel setStringValue:@"Не проверен"];
		[self.listFooterStatusLabel setTextColor:MRDPSecondaryTextColor()];
	}
	NSString *user = MRDPString(profile[@"username"]);
	[self.listFooterMetaLabel setStringValue:[NSString stringWithFormat:@"%@  ·  %@  ·  порт %u",
	                                           host.length > 0 ? host : @"адрес не указан",
	                                           user.length > 0 ? user : @"пользователь не указан", port]];
}

- (void)updateSidebarSelection
{
	if (!self.allFilterButton)
		return;
	NSArray *filterButtons = @[ self.allFilterButton, self.favoriteFilterButton, self.recentFilterButton, self.appsFilterButton ];
	NSArray *filterStates = @[ @(self.filterMode == MRDPConnectionFilterAll),
	                           @(self.filterMode == MRDPConnectionFilterFavorites),
	                           @(self.filterMode == MRDPConnectionFilterRecent),
	                           @(self.filterMode == MRDPConnectionFilterApps) ];
	for (NSUInteger index = 0; index < [filterButtons count]; index++)
	{
		NSButton *button = filterButtons[index];
		BOOL selected = [filterStates[index] boolValue];
		[button setState:selected ? NSControlStateValueOn : NSControlStateValueOff];
		[button setBordered:NO];
		[button setWantsLayer:YES];
		CALayer *layer = [button layer];
		[layer setCornerRadius:8.0];
		if (selected)
		{
			NSColor *bg = MRDPIsDarkTheme() ? [NSColor colorWithCalibratedWhite:1.0 alpha:0.12]
			                                : [NSColor colorWithCalibratedWhite:0.0 alpha:0.08];
			[layer setBackgroundColor:[bg CGColor]];
			[layer setBorderWidth:0.0];
			[button setContentTintColor:[NSColor labelColor]];
			[button setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]];
		}
		else
		{
			[layer setBackgroundColor:[[NSColor clearColor] CGColor]];
			[layer setBorderWidth:0.0];
			[button setContentTintColor:[NSColor secondaryLabelColor]];
			[button setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightRegular]];
		}
	}
	for (NSButton *button in self.groupButtons)
	{
		BOOL selected = self.filterMode == MRDPConnectionFilterGroup && [button.identifier isEqualToString:self.selectedGroup];
		[button setState:selected ? NSControlStateValueOn : NSControlStateValueOff];
		[button setBordered:NO];
		[button setWantsLayer:YES];
		CALayer *layer = [button layer];
		[layer setCornerRadius:8.0];
		if (selected)
		{
			NSColor *bg = MRDPIsDarkTheme() ? [NSColor colorWithCalibratedWhite:1.0 alpha:0.12]
			                                : [NSColor colorWithCalibratedWhite:0.0 alpha:0.08];
			[layer setBackgroundColor:[bg CGColor]];
			[layer setBorderWidth:0.0];
			[button setContentTintColor:[NSColor labelColor]];
			[button setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]];
		}
		else
		{
			[layer setBackgroundColor:[[NSColor clearColor] CGColor]];
			[layer setBorderWidth:0.0];
			[button setContentTintColor:[NSColor secondaryLabelColor]];
			[button setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightRegular]];
		}
	}
}

- (void)clearInspectorControls
{
	self.nameField = nil;
	self.serverField = nil;
	self.userField = nil;
	self.passwordField = nil;
	self.domainField = nil;
	self.groupPopup = nil;
	self.probeStatusLabel = nil;
	self.fullscreenCheckbox = nil;
	self.retinaCheckbox = nil;
	self.smartSizingCheckbox = nil;
	self.dynamicResolutionCheckbox = nil;
	self.resolutionPopup = nil;
	self.clipboardCheckbox = nil;
	self.soundCheckbox = nil;
	self.hardwareCheckbox = nil;
	self.networkAutoDetectCheckbox = nil;
	self.lowBandwidthCheckbox = nil;
	self.disableWallpaperCheckbox = nil;
	self.disableAnimationsCheckbox = nil;
	self.qualityPresetPopup = nil;
	self.optimizationInfoLabel = nil;
	self.themePopup = nil;
	self.passwordStatusLabel = nil;
	self.forgetPasswordButton = nil;
	self.thumbnailsSwitch = nil;
}

- (void)syncInspectorControlsToProfile
{
	if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)[self.profiles count])
		return;

	NSMutableDictionary *profile = self.profiles[self.selectedIndex];
	if (self.nameField)
		profile[@"name"] = [self.nameField stringValue];
	if (self.serverField)
		profile[@"server"] = [self.serverField stringValue];
	if (self.userField)
		profile[@"username"] = [self.userField stringValue];
	if (self.domainField)
		profile[@"domain"] = [self.domainField stringValue];
	if (self.groupPopup)
		profile[@"group"] = self.groupPopup.selectedItem.title;
	if (self.passwordField)
		self.passwordDraft = [self.passwordField stringValue];
	if (self.fullscreenCheckbox)
		profile[@"fullscreen"] = @([self.fullscreenCheckbox state] == NSControlStateValueOn);
	if (self.retinaCheckbox)
		profile[@"retina"] = @([self.retinaCheckbox state] == NSControlStateValueOn);
	if (self.smartSizingCheckbox)
		profile[@"smartSizing"] = @([self.smartSizingCheckbox state] == NSControlStateValueOn);
	if (self.dynamicResolutionCheckbox)
		profile[@"dynamicResolution"] = @([self.dynamicResolutionCheckbox state] == NSControlStateValueOn);
	if (self.resolutionPopup)
		profile[@"resolution"] = self.resolutionPopup.selectedItem.representedObject ?: @"window";
	if (self.clipboardCheckbox)
		profile[@"clipboard"] = @([self.clipboardCheckbox state] == NSControlStateValueOn);
	if (self.soundCheckbox)
		profile[@"sound"] = @([self.soundCheckbox state] == NSControlStateValueOn);
	if (self.hardwareCheckbox)
		profile[@"hardware"] = @([self.hardwareCheckbox state] == NSControlStateValueOn);
	if (self.networkAutoDetectCheckbox)
		profile[@"networkAutoDetect"] = @([self.networkAutoDetectCheckbox state] == NSControlStateValueOn);
	if (self.lowBandwidthCheckbox)
		profile[@"lowBandwidth"] = @([self.lowBandwidthCheckbox state] == NSControlStateValueOn);
	if (self.disableWallpaperCheckbox)
		profile[@"disableWallpaper"] = @([self.disableWallpaperCheckbox state] == NSControlStateValueOn);
	if (self.disableAnimationsCheckbox)
		profile[@"disableAnimations"] = @([self.disableAnimationsCheckbox state] == NSControlStateValueOn);
	if (self.qualityPresetPopup)
		profile[@"qualityPreset"] = self.qualityPresetPopup.selectedItem.representedObject ?: @"balanced";
}

- (BOOL)updateCurrentProfileFromFields:(BOOL)requireKeychain
{
	if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)[self.profiles count])
		return YES;
	NSString *enteredPassword = self.passwordField ? [self.passwordField stringValue] : @"";
	if ([enteredPassword length] > 0)
	{
		self.passwordDraft = enteredPassword;
		self.passwordReady = YES;
	}

	[self syncInspectorControlsToProfile];
	NSMutableDictionary *profile = self.profiles[self.selectedIndex];
	if ([enteredPassword length] > 0)
	{
		NSString *profileIdentifier = profile[@"id"];
		if ([profileIdentifier isKindOfClass:[NSString class]] && [profileIdentifier length] > 0)
			[self.passwordCache setObject:enteredPassword forKey:profileIdentifier];
	}
	NSString *name = MRDPString(profile[@"name"]);
	if ([name length] == 0)
	{
		name = MRDPString(profile[@"server"]);
		if ([name length] == 0)
			name = @"Новое подключение";
		profile[@"name"] = name;
	}

	/* Do not touch a protected Keychain item merely because the profile was
	 * selected. Only persist a value after the user has edited the password
	 * field; otherwise FreeRDP can show its native credential dialog. */
	if (self.passwordDirty && requireKeychain)
	{
		[self storePasswordInBackground:self.passwordDraft ? self.passwordDraft : @""
		           forProfileIdentifier:profile[@"id"]];
		self.passwordDirty = NO;
	}
	else if (!self.passwordDirty)
		self.passwordStoreFailed = NO;

	[self.headerTitleLabel setStringValue:name];
	[self updateInspectorActionState];
	return YES;
}

#pragma mark - Password storage

- (BOOL)profileHasSavedPassword:(NSString *)profileIdentifier
{
	if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0)
		return NO;
	NSNumber *known = self.passwordPresence[profileIdentifier];
	if (!known)
	{
		known = @(MacRDPKeychainHasPassword(profileIdentifier));
		self.passwordPresence[profileIdentifier] = known;
	}
	return [known boolValue];
}

- (void)updatePasswordStatus
{
	if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)[self.profiles count])
		return;
	BOOL saved = [self profileHasSavedPassword:self.profiles[self.selectedIndex][@"id"]];
	if (self.passwordField)
		[self.passwordField setPlaceholderString:saved ? @"Сохранён — введите новый, чтобы заменить"
		                                               : @"Не сохранён — спросят при подключении"];
	[self.passwordStatusLabel setStringValue:saved ? @"Сохранён в связке ключей" : @"Не сохранён"];
	[self.passwordStatusLabel setTextColor:saved ? MRDPSuccessColor() : MRDPSecondaryTextColor()];
	[self.forgetPasswordButton setEnabled:saved];
}

/* Keychain access can show the macOS approval dialog and block until the user
 * answers, so it never runs on the main thread. */
- (void)storePasswordInBackground:(NSString *)password forProfileIdentifier:(NSString *)profileIdentifier
{
	if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0)
		return;
	NSString *identifierCopy = [profileIdentifier copy];
	NSString *passwordCopy = [(password ? password : @"") copy];
	BOOL removing = [passwordCopy length] == 0;
	self.passwordPresence[identifierCopy] = @(!removing);
	if (removing)
		[self.passwordCache removeObjectForKey:identifierCopy];
	[self updatePasswordStatus];

	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		BOOL stored = MacRDPKeychainStorePasswordAllowingUI(identifierCopy, passwordCopy);
		BOOL present = MacRDPKeychainHasPassword(identifierCopy);
		dispatch_async(dispatch_get_main_queue(), ^{
			self.passwordPresence[identifierCopy] = @(present);
			self.passwordStoreFailed = !stored;
			if (!stored)
				[self setStatusText:@"macOS не разрешила сохранить пароль в связке ключей"];
			else
				[self setStatusText:removing ? @"Пароль удалён из связки ключей" : @"Пароль сохранён в связке ключей"];
			[self updatePasswordStatus];
			[identifierCopy release];
			[passwordCopy release];
		});
	});
}

- (void)onForgetPassword:(id)sender
{
	if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)[self.profiles count])
		return;
	self.passwordDraft = @"";
	self.passwordReady = NO;
	self.passwordDirty = NO;
	[self.passwordField setStringValue:@""];
	[self storePasswordInBackground:@"" forProfileIdentifier:self.profiles[self.selectedIndex][@"id"]];
}

- (void)selectProfileAtIndex:(NSInteger)index
{
	if (index < 0 || index >= (NSInteger)[self.profiles count])
		return;

	[self syncInspectorControlsToProfile];
	self.selectedIndex = index;
	NSDictionary *profile = self.profiles[index];
	self.passwordLoadGeneration++;
	NSString *profileIdentifier = [profile[@"id"] copy];
	NSString *legacyPassword = [profile[@"password"] isKindOfClass:[NSString class]] ? profile[@"password"] : nil;
	NSString *cachedPassword = [profileIdentifier length] > 0 ? [self.passwordCache objectForKey:profileIdentifier] : nil;
	if (![cachedPassword isKindOfClass:[NSString class]])
		cachedPassword = nil;
	NSString *selectedPassword = legacyPassword ? legacyPassword : cachedPassword;
	self.passwordDraft = selectedPassword ? selectedPassword : @"";
	self.passwordReady = selectedPassword != nil;
	self.passwordDirty = NO;
	[self rebuildInspector];
	[self updatePasswordStatus];
	[self updateListFooter];
	NSArray *visible = [self visibleProfileIndexes];
	NSInteger row = [visible indexOfObject:@(index)];
	if (row != NSNotFound)
		[self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
	[self updateCardSelection];

	if (!profileIdentifier || [profileIdentifier length] == 0 || selectedPassword)
	{
		[profileIdentifier release];
		[self updateInspectorActionState];
		return;
	}
	[profileIdentifier release];
}

- (NSInteger)currentProfileIndexForAction
{
	/* The table is the source of truth for an action initiated from the list.
	 * selectedIndex is also used by the inspector, but it can briefly lag while
	 * AppKit delivers a row-selection notification or when a filter is active.
	 * Resolving the visible row here prevents Delete/Duplicate/Probe from
	 * operating on a different profile than the one the user clicked. */
	NSInteger row = [self.tableView selectedRow];
	NSInteger profileIndex = [self profileIndexForVisibleRow:row];
	if (profileIndex != NSNotFound)
		return profileIndex;

	if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)[self.profiles count])
		return self.selectedIndex;
	return NSNotFound;
}

- (NSString *)legacyPasswordForProfile:(NSDictionary *)profile
{
	if (![profile isKindOfClass:[NSDictionary class]])
		return nil;

	NSDictionary *legacyDefaults = [[NSUserDefaults standardUserDefaults]
	    persistentDomainForName:@"com.macrdp.client"];
	if (![legacyDefaults isKindOfClass:[NSDictionary class]])
		return nil;

	NSString *server = profile[@"server"];
	NSString *username = profile[@"username"];
	NSString *legacyServer = legacyDefaults[@"MacRDP_Server"];
	NSString *legacyUsername = legacyDefaults[@"MacRDP_Username"];
	NSString *legacyPassword = legacyDefaults[@"MacRDP_Password"];
	if ([legacyPassword isKindOfClass:[NSString class]] && [legacyPassword length] > 0 &&
	    [server isEqualToString:legacyServer] && [username isEqualToString:legacyUsername])
		return [[legacyPassword copy] autorelease];

	NSArray *legacyProfiles = legacyDefaults[@"MacRDP_ProfilesList"];
	for (NSDictionary *legacyProfile in legacyProfiles)
	{
		if (![legacyProfile isKindOfClass:[NSDictionary class]])
			continue;
		if (![server isEqualToString:legacyProfile[@"server"]] ||
		    ![username isEqualToString:legacyProfile[@"username"]])
			continue;
		legacyPassword = legacyProfile[@"password"];
		if ([legacyPassword isKindOfClass:[NSString class]] && [legacyPassword length] > 0)
			return [[legacyPassword copy] autorelease];
	}
	return nil;
}

- (void)loadPasswordForConnectionForProfile:(NSDictionary *)profile
{
	if (![profile isKindOfClass:[NSDictionary class]] || [self.passwordDraft length] > 0)
		return;

	NSString *profileIdentifier = profile[@"id"];
	if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0)
		return;

	NSString *password = [self.passwordCache objectForKey:profileIdentifier];
	BOOL ownsPassword = NO;
	if (![password isKindOfClass:[NSString class]] || [password length] == 0)
	{
		password = MacRDPKeychainCopyPassword(profileIdentifier);
		ownsPassword = YES;
	}
	if (![password isKindOfClass:[NSString class]] || [password length] == 0)
	{
		if (ownsPassword)
			[password release];
		password = [[self legacyPasswordForProfile:profile] retain];
		ownsPassword = YES;
	}

	if ([password isKindOfClass:[NSString class]] && [password length] > 0)
	{
		[self.passwordCache setObject:password forKey:profileIdentifier];
		self.passwordDraft = password;
		self.passwordReady = YES;
	}

	if (ownsPassword)
		[password release];
}

#pragma mark - Inspector

- (NSArray *)profileGroups
{
	NSMutableSet *groups = [NSMutableSet setWithObjects:@"Личные", @"Тестовые", nil];
	for (NSDictionary *profile in self.profiles)
	{
		NSString *group = profile[@"group"];
		if ([group length] > 0)
			[groups addObject:group];
	}
	return [[groups allObjects] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

- (CGFloat)heightForText:(NSString *)text font:(NSFont *)font width:(CGFloat)width
{
	if ([text length] == 0)
		return 0.0;
	NSRect textRect = [text boundingRectWithSize:NSMakeSize(width, CGFLOAT_MAX)
	                                     options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
	                                  attributes:@{ NSFontAttributeName: font }];
	return ceil(textRect.size.height) + 2.0;
}

/* A settings row in the style of macOS System Settings: title, optional
 * explanation underneath and a control aligned to the right edge. */
- (NSView *)addRowWithTitle:(NSString *)title
                     detail:(NSString *)detail
                    control:(NSView *)control
               controlWidth:(CGFloat)controlWidth
                          y:(CGFloat *)y
{
	NSView *content = self.inspectorContentView;
	CGFloat width = [content bounds].size.width;
	CGFloat textWidth = MAX(160.0, width - 32.0 - (control ? controlWidth + 20.0 : 0.0));
	NSFont *detailFont = [NSFont systemFontOfSize:11];
	CGFloat detailHeight = [self heightForText:detail font:detailFont width:textWidth];
	CGFloat rowHeight = MAX(46.0, 12.0 + 18.0 + (detailHeight > 0.0 ? 3.0 + detailHeight : 0.0) + 11.0);

	MRDPFlippedView *row = [[[MRDPFlippedView alloc] initWithFrame:NSMakeRect(0, *y, width, rowHeight)] autorelease];
	[row setAutoresizingMask:NSViewWidthSizable];
	MRDPStyleRowCard(row);

	NSTextField *titleLabel = MRDPLabel(title, 13, NSFontWeightRegular, [NSColor labelColor]);
	[titleLabel setFrame:NSMakeRect(16, 12, textWidth, 18)];
	[titleLabel setAutoresizingMask:NSViewWidthSizable];
	[row addSubview:titleLabel];

	if (detailHeight > 0.0)
	{
		NSTextField *detailLabel = MRDPLabel(detail, 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
		[detailLabel setLineBreakMode:NSLineBreakByWordWrapping];
		[detailLabel setMaximumNumberOfLines:0];
		[detailLabel setFrame:NSMakeRect(16, 33, textWidth, detailHeight)];
		[detailLabel setAutoresizingMask:NSViewWidthSizable];
		[row addSubview:detailLabel];
	}

	if (control)
	{
		NSRect controlFrame = [control frame];
		controlFrame.size.width = controlWidth;
		controlFrame.origin.x = width - 16.0 - controlWidth;
		controlFrame.origin.y = floor((rowHeight - controlFrame.size.height) / 2.0);
		[control setFrame:controlFrame];
		[control setAutoresizingMask:NSViewMinXMargin];
		[row addSubview:control];
	}

	[content addSubview:row];
	*y += rowHeight + 8.0;
	return row;
}

- (NSSwitch *)addSwitchWithTitle:(NSString *)title detail:(NSString *)detail on:(BOOL)on y:(CGFloat *)y
{
	NSSwitch *toggle = [[[NSSwitch alloc] initWithFrame:NSZeroRect] autorelease];
	[toggle sizeToFit];
	[toggle setState:on ? NSControlStateValueOn : NSControlStateValueOff];
	[toggle setAccessibilityLabel:title];
	[self addRowWithTitle:title detail:detail control:toggle controlWidth:NSWidth([toggle frame]) y:y];
	return toggle;
}

- (NSPopUpButton *)addPopupWithTitle:(NSString *)title
                              detail:(NSString *)detail
                               items:(NSArray *)items
                            selected:(id)selectedValue
                                   y:(CGFloat *)y
{
	NSPopUpButton *popup = [[[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 230, 26) pullsDown:NO] autorelease];
	for (NSArray *item in items)
	{
		[popup addItemWithTitle:item[0]];
		[popup.lastItem setRepresentedObject:item[1]];
	}
	MRDPStylePopup(popup);
	for (NSMenuItem *item in [popup itemArray])
	{
		if ([[item representedObject] isEqual:selectedValue])
		{
			[popup selectItem:item];
			break;
		}
	}
	[popup setAccessibilityLabel:title];
	[self addRowWithTitle:title detail:detail control:popup controlWidth:230 y:y];
	return popup;
}

- (NSTextField *)addTextFieldWithLabel:(NSString *)label
                          placeholder:(NSString *)placeholder
                               secure:(BOOL)secure
                                    y:(CGFloat *)y
{
	NSView *content = self.inspectorContentView;
	CGFloat width = [content bounds].size.width;
	CGFloat rowHeight = 46.0;
	MRDPFlippedView *row = [[[MRDPFlippedView alloc] initWithFrame:NSMakeRect(0, *y, width, rowHeight)] autorelease];
	[row setAutoresizingMask:NSViewWidthSizable];
	MRDPStyleRowCard(row);

	NSTextField *labelView = MRDPLabel(label, 13, NSFontWeightRegular, [NSColor labelColor]);
	[labelView setFrame:NSMakeRect(16, 14, 130, 18)];
	[row addSubview:labelView];

	NSRect fieldFrame = NSMakeRect(156, 11, width - 156 - 16, 24);
	NSTextField *field = secure ? [[[NSSecureTextField alloc] initWithFrame:fieldFrame] autorelease]
	                            : [[[NSTextField alloc] initWithFrame:fieldFrame] autorelease];
	[field setPlaceholderString:placeholder];
	[field setFont:[NSFont systemFontOfSize:13]];
	[field setDelegate:self];
	[field setAutoresizingMask:NSViewWidthSizable];
	[field setAccessibilityLabel:label];
	MRDPStyleEditorField(field);
	[row addSubview:field];

	[content addSubview:row];
	*y += rowHeight + 8.0;
	return field;
}

- (void)addSectionTitle:(NSString *)title y:(CGFloat *)y
{
	NSTextField *section = MRDPLabel(title, 13, NSFontWeightSemibold, [NSColor labelColor]);
	[section setFrame:NSMakeRect(2, *y, [self.inspectorContentView bounds].size.width - 4, 20)];
	[section setAutoresizingMask:NSViewWidthSizable];
	[self.inspectorContentView addSubview:section];
	*y += 26.0;
}

- (NSTextField *)addInfoText:(NSString *)text y:(CGFloat *)y
{
	CGFloat width = [self.inspectorContentView bounds].size.width - 4.0;
	NSTextField *info = MRDPLabel(text, 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
	[info setLineBreakMode:NSLineBreakByWordWrapping];
	[info setMaximumNumberOfLines:0];
	/* Reserve room for the longest text this label may receive later. */
	CGFloat height = MAX(44.0, [self heightForText:text font:[NSFont systemFontOfSize:11] width:width] + 16.0);
	[info setFrame:NSMakeRect(2, *y, width, height)];
	[info setAutoresizingMask:NSViewWidthSizable];
	[self.inspectorContentView addSubview:info];
	*y += height + 8.0;
	return info;
}

- (CGFloat)buildGeneralSectionForProfile:(NSDictionary *)profile
{
	CGFloat y = 4;
	[self addSectionTitle:@"Подключение" y:&y];
	self.nameField = [self addTextFieldWithLabel:@"Название" placeholder:@"Например: Рабочий сервер" secure:NO y:&y];
	[self.nameField setStringValue:MRDPString(profile[@"name"])];
	self.serverField = [self addTextFieldWithLabel:@"Сервер" placeholder:@"Имя, IP-адрес или host:port" secure:NO y:&y];
	[self.serverField setStringValue:MRDPString(profile[@"server"])];

	NSMutableArray *groupItems = [NSMutableArray array];
	for (NSString *group in [self profileGroups])
		[groupItems addObject:@[ group, group ]];
	self.groupPopup = [self addPopupWithTitle:@"Группа"
	                                   detail:@"Группы показываются в боковой панели главного окна."
	                                    items:groupItems
	                                 selected:MRDPString(profile[@"group"])
	                                        y:&y];
	y += 12;

	[self addSectionTitle:@"Диагностика" y:&y];
	self.probeStatusLabel = MRDPLabel(@"Порт ещё не проверялся", 12, NSFontWeightMedium, [NSColor secondaryLabelColor]);
	[self.probeStatusLabel setAlignment:NSTextAlignmentRight];
	[self.probeStatusLabel setFrame:NSMakeRect(0, 0, 200, 18)];
	NSString *probeStatus = profile[@"probeStatus"];
	if ([probeStatus isEqualToString:@"available"])
	{
		[self.probeStatusLabel setStringValue:[NSString stringWithFormat:@"Доступен · %@ ms", profile[@"probeLatency"] ?: @""]];
		[self.probeStatusLabel setTextColor:MRDPSuccessColor()];
	}
	else if ([probeStatus isEqualToString:@"unreachable"])
	{
		[self.probeStatusLabel setStringValue:@"Нет ответа на TCP-порту"];
		[self.probeStatusLabel setTextColor:MRDPErrorColor()];
	}
	[self addRowWithTitle:@"Проверка RDP-порта"
	               detail:@"Кнопка «Проверить» (⌘R) делает короткий TCP-тест до RDP-порта. Сеанс не запускается: так можно отличить проблему сети от ошибки входа."
	              control:self.probeStatusLabel
	         controlWidth:200
	                    y:&y];
	return y;
}

- (CGFloat)buildCredentialsSectionForProfile:(NSDictionary *)profile
{
	CGFloat y = 4;
	[self addSectionTitle:@"Учётная запись Windows" y:&y];
	self.userField = [self addTextFieldWithLabel:@"Пользователь" placeholder:@"Имя пользователя Windows" secure:NO y:&y];
	[self.userField setStringValue:MRDPString(profile[@"username"])];
	self.passwordField = (NSSecureTextField *)[self addTextFieldWithLabel:@"Пароль" placeholder:@"Хранится в связке ключей" secure:YES y:&y];
	[self.passwordField setStringValue:self.passwordDraft ? self.passwordDraft : @""];
	self.domainField = [self addTextFieldWithLabel:@"Домен" placeholder:@"Необязательно" secure:NO y:&y];
	[self.domainField setStringValue:MRDPString(profile[@"domain"])];

	NSView *passwordControls = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 28)] autorelease];
	self.passwordStatusLabel = MRDPLabel(@"", 12, NSFontWeightMedium, [NSColor secondaryLabelColor]);
	[self.passwordStatusLabel setAlignment:NSTextAlignmentRight];
	[self.passwordStatusLabel setFrame:NSMakeRect(0, 5, 176, 18)];
	[passwordControls addSubview:self.passwordStatusLabel];
	self.forgetPasswordButton = [NSButton buttonWithTitle:@"Забыть" target:self action:@selector(onForgetPassword:)];
	[self.forgetPasswordButton setBezelStyle:NSBezelStyleRounded];
	[self.forgetPasswordButton setToolTip:@"Удалить сохранённый пароль из связки ключей"];
	[self.forgetPasswordButton setFrame:NSMakeRect(188, 0, 112, 28)];
	[passwordControls addSubview:self.forgetPasswordButton];
	y += 4;
	[self addRowWithTitle:@"Сохранённый пароль"
	               detail:@"Новый пароль запоминается при сохранении профиля или при подключении."
	              control:passwordControls
	         controlWidth:300
	                    y:&y];
	[self updatePasswordStatus];
	y += 4;
	[self addInfoText:@"Пароль хранится в связке ключей macOS, а не в файле настроек. Если поле пустое, пароль спросят при подключении. Пароли из файлов .rdp не импортируются." y:&y];
	return y;
}

- (CGFloat)buildDisplaySectionForProfile:(NSDictionary *)profile
{
	CGFloat y = 4;
	[self addSectionTitle:@"Разрешение" y:&y];
	self.resolutionPopup = [self addPopupWithTitle:@"Разрешение удалённого рабочего стола"
	                                        detail:@"«Размер окна» подстраивает рабочий стол под окно MacRDP. Фиксированное разрешение удобно для слабых каналов."
	                                         items:@[ @[ @"Размер окна", @"window" ],
	                                                  @[ @"1280 × 720", @"1280x720" ],
	                                                  @[ @"1440 × 900", @"1440x900" ],
	                                                  @[ @"1920 × 1080", @"1920x1080" ],
	                                                  @[ @"2560 × 1440", @"2560x1440" ],
	                                                  @[ @"2880 × 1800", @"2880x1800" ] ]
	                                      selected:MRDPString(profile[@"resolution"])
	                                             y:&y];
	self.retinaCheckbox = [self addSwitchWithTitle:@"HiDPI / Retina-чёткость"
	                                        detail:@"Передавать картинку в полном разрешении экрана Retina: текст чётче, но данных больше."
	                                            on:[profile[@"retina"] boolValue]
	                                             y:&y];
	y += 12;
	[self addSectionTitle:@"Окно сеанса" y:&y];
	self.smartSizingCheckbox = [self addSwitchWithTitle:@"Подгонять рабочий стол под размер окна"
	                                             detail:@"Масштабировать картинку, если окно меньше удалённого рабочего стола."
	                                                 on:[profile[@"smartSizing"] boolValue]
	                                                  y:&y];
	self.dynamicResolutionCheckbox = [self addSwitchWithTitle:@"Менять разрешение при изменении окна"
	                                                   detail:@"Сообщать серверу новый размер окна, чтобы Windows перестраивала рабочий стол без масштабирования."
	                                                       on:[profile[@"dynamicResolution"] boolValue]
	                                                        y:&y];
	return y;
}

- (CGFloat)buildFullscreenSectionForProfile:(NSDictionary *)profile
{
	CGFloat y = 4;
	[self addSectionTitle:@"Полноэкранный режим" y:&y];
	self.fullscreenCheckbox = [self addSwitchWithTitle:@"Открывать в полноэкранном режиме"
	                                            detail:@"Сеанс сразу займёт весь экран. MacRDP автоматически использует логический размер монитора, фиксированное разрешение из раздела «Экран» при этом не применяется."
	                                                on:[profile[@"fullscreen"] boolValue]
	                                                 y:&y];
	return y;
}

- (CGFloat)buildResourcesSectionForProfile:(NSDictionary *)profile
{
	CGFloat y = 4;
	[self addSectionTitle:@"Перенаправление" y:&y];
	self.clipboardCheckbox = [self addSwitchWithTitle:@"Общий буфер обмена"
	                                           detail:@"Копировать и вставлять между macOS и Windows."
	                                               on:[profile[@"clipboard"] boolValue]
	                                                y:&y];
	self.soundCheckbox = [self addSwitchWithTitle:@"Звук с удалённого компьютера"
	                                       detail:@"Воспроизводить звук Windows на этом Mac."
	                                           on:[profile[@"sound"] boolValue]
	                                            y:&y];
	y += 4;
	[self addInfoText:@"Камера, микрофон и локальные диски не подключаются автоматически. Их можно будет добавить после проверки совместимости с сервером." y:&y];
	return y;
}

- (CGFloat)buildPerformanceSectionForProfile:(NSDictionary *)profile
{
	CGFloat y = 4;
	[self addSectionTitle:@"Профиль скорости" y:&y];
	self.qualityPresetPopup = [self addPopupWithTitle:@"Режим"
	                                           detail:@"Выбор режима сразу настраивает переключатели ниже; их можно поменять вручную."
	                                            items:@[ @[ @"Авто / баланс", @"balanced" ],
	                                                     @[ @"Turbo — минимум задержки", @"speed" ],
	                                                     @[ @"Качество — максимум деталей", @"quality" ] ]
	                                         selected:MRDPString(profile[@"qualityPreset"])
	                                                y:&y];
	[self.qualityPresetPopup setTarget:self];
	[self.qualityPresetPopup setAction:@selector(onQualityPresetChanged:)];
	self.hardwareCheckbox = [self addSwitchWithTitle:@"Аппаратный H.264 / RDPGFX"
	                                          detail:@"Современный графический конвейер с аппаратным декодированием видео. Работает, если сервер его поддерживает."
	                                              on:[profile[@"hardware"] boolValue]
	                                               y:&y];
	self.networkAutoDetectCheckbox = [self addSwitchWithTitle:@"Автоопределение сети"
	                                                   detail:@"Сервер сам измеряет канал и подбирает качество картинки."
	                                                       on:[profile[@"networkAutoDetect"] boolValue]
	                                                        y:&y];
	self.lowBandwidthCheckbox = [self addSwitchWithTitle:@"Профиль слабого канала"
	                                              detail:@"Меньше цветов и тяжёлых эффектов. Помогает на мобильном интернете и VPN, но в быстрой сети добавляет задержку."
	                                                  on:[profile[@"lowBandwidth"] boolValue]
	                                                   y:&y];
	y += 12;
	[self addSectionTitle:@"Отключать ради скорости" y:&y];
	self.disableWallpaperCheckbox = [self addSwitchWithTitle:@"Отключать обои рабочего стола"
	                                                  detail:@"Однотонный фон вместо обоев: меньше данных при прокрутке и перерисовке."
	                                                      on:[profile[@"disableWallpaper"] boolValue]
	                                                       y:&y];
	self.disableAnimationsCheckbox = [self addSwitchWithTitle:@"Отключать анимации и темы Windows"
	                                                   detail:@"Окна и меню открываются без анимации, меньше трафика."
	                                                       on:[profile[@"disableAnimations"] boolValue]
	                                                        y:&y];
	y += 4;
	self.optimizationInfoLabel = [self addInfoText:[self optimizationInfoTextForProfile:profile] y:&y];
	return y;
}

- (CGFloat)buildKeyboardSection
{
	CGFloat y = 4;
	[self addSectionTitle:@"Сочетания клавиш в окне подключений" y:&y];
	NSArray *shortcuts = @[
		@[ @"Новое подключение", @"⌘N" ],
		@[ @"Импорт файла .rdp", @"⇧⌘O" ],
		@[ @"Поиск", @"⌘F" ],
		@[ @"Подключиться к выбранному", @"↩ или двойной щелчок" ],
		@[ @"Сохранить изменения", @"⌘S" ],
		@[ @"Дублировать подключение", @"⌘D" ],
		@[ @"Проверить RDP-порт", @"⌘R" ],
		@[ @"Открыть настройки", @"⌘," ],
		@[ @"Очистить поиск / закрыть настройки", @"Esc" ]
	];
	for (NSArray *shortcut in shortcuts)
	{
		NSTextField *keys = MRDPLabel(shortcut[1], 12, NSFontWeightMedium, [NSColor secondaryLabelColor]);
		[keys setAlignment:NSTextAlignmentRight];
		[keys setFrame:NSMakeRect(0, 0, 180, 18)];
		[self addRowWithTitle:shortcut[0] detail:nil control:keys controlWidth:180 y:&y];
	}
	return y;
}

- (CGFloat)buildAppearanceSection
{
	CGFloat y = 4;
	[self addSectionTitle:@"Тема" y:&y];
	self.themePopup = [self addPopupWithTitle:@"Оформление окон MacRDP"
	                                   detail:@"Относится к окну подключений и настройкам. Удалённый рабочий стол не меняется."
	                                    items:@[ @[ @"Светлая", @(MRDPThemeModeLight) ],
	                                             @[ @"Тёмная", @(MRDPThemeModeDark) ],
	                                             @[ @"Как в системе", @(MRDPThemeModeSystem) ] ]
	                                 selected:@(self.themeMode)
	                                        y:&y];
	[self.themePopup setTarget:self];
	[self.themePopup setAction:@selector(onThemeChanged:)];
	y += 12;
	[self addSectionTitle:@"Карточки подключений" y:&y];
	self.thumbnailsSwitch = [self addSwitchWithTitle:@"Снимок последнего сеанса"
	                                          detail:@"Показывать на карточке уменьшенный снимок удалённого рабочего стола. Снимки хранятся только на этом Mac; при выключении они удаляются."
	                                              on:MacRDPSessionThumbnailsEnabled()
	                                               y:&y];
	[self.thumbnailsSwitch setTarget:self];
	[self.thumbnailsSwitch setAction:@selector(onThumbnailsChanged:)];
	return y;
}

- (void)onThumbnailsChanged:(NSSwitch *)sender
{
	BOOL enabled = [sender state] == NSControlStateValueOn;
	[[NSUserDefaults standardUserDefaults] setBool:enabled forKey:MacRDPSessionThumbnailsDefaultsKey];
	if (!enabled)
		MacRDPThumbnailDeleteAll();
	[self.thumbnailCache removeAllObjects];
	[self reloadProfiles];
}

- (NSString *)optimizationInfoTextForProfile:(NSDictionary *)profile
{
	NSString *preset = MRDPString(profile[@"qualityPreset"]);
	NSString *graphicsState = [profile[@"hardware"] boolValue] ? @"включён" : @"выключен";
	if ([preset isEqualToString:@"speed"])
		return [NSString stringWithFormat:@"Turbo снижает задержку: 16-bit цвет, bitmap cache, автоопределение сети и автоматическое восстановление. Тяжёлые эффекты Windows отключаются. Графический конвейер сейчас %@ и запрашивается только при поддержке сервером.", graphicsState];
	if ([preset isEqualToString:@"quality"])
		return [NSString stringWithFormat:@"Качество сохраняет 32-bit цвет и эффекты Windows для стабильной локальной сети. Графический конвейер сейчас %@; при зависаниях переключите его вручную.", graphicsState];
	return [NSString stringWithFormat:@"Авто / баланс сохраняет детали, использует bitmap cache и подбирает сетевой режим автоматически. Графический конвейер сейчас %@; RDPGFX/H.264 зависит от возможностей сервера.", graphicsState];
}

- (void)updateOptimizationInfo
{
	if (!self.optimizationInfoLabel || self.selectedIndex < 0 ||
	    self.selectedIndex >= (NSInteger)[self.profiles count])
		return;
	[self.optimizationInfoLabel setStringValue:[self optimizationInfoTextForProfile:self.profiles[self.selectedIndex]]];
}

- (void)updateFavoriteButton
{
	BOOL hasValid = self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)[self.profiles count];
	BOOL favorite = hasValid && [self.profiles[self.selectedIndex][@"favorite"] boolValue];
	[self.favoriteButton setHidden:!hasValid];
	[self.favoriteButton setImage:MRDPSystemImage(favorite ? @"star.fill" : @"star", favorite ? @"В избранном" : @"Добавить в избранное")];
	[self.favoriteButton setContentTintColor:favorite ? [NSColor systemYellowColor] : [NSColor tertiaryLabelColor]];
	[self.favoriteButton setToolTip:favorite ? @"Убрать из избранного" : @"Добавить в избранное"];
}

- (void)rebuildInspector
{
	for (NSView *view in [[[self.inspectorScrollView.documentView subviews] copy] autorelease])
		[view removeFromSuperview];
	[self clearInspectorControls];

	CGFloat contentWidth = MAX(420.0, [self.inspectorScrollView contentSize].width - 8.0);
	self.inspectorContentView = [[[MRDPFlippedView alloc] initWithFrame:NSMakeRect(4, 0, contentWidth, 400)] autorelease];
	[self.inspectorScrollView setDocumentView:self.inspectorContentView];

	NSArray *sections = MRDPSettingsSections();
	NSInteger section = self.activeInspectorTab;
	if (section < 0 || section >= (NSInteger)[sections count])
		section = MRDPSettingsSectionGeneral;
	[self.sectionTitleLabel setStringValue:sections[section][0]];
	[self updateFavoriteButton];

	BOOL hasProfile = self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)[self.profiles count];
	NSDictionary *profile = hasProfile ? self.profiles[self.selectedIndex] : nil;
	if (hasProfile)
	{
		NSString *name = MRDPString(profile[@"name"]);
		NSString *server = MRDPString(profile[@"server"]);
		NSString *user = MRDPString(profile[@"username"]);
		[self.headerTitleLabel setStringValue:name.length > 0 ? name : @"Параметры подключения"];
		[self.headerSubtitleLabel setStringValue:[NSString stringWithFormat:@"%@  ·  %@", server.length > 0 ? server : @"сервер не указан",
		                                                                         user.length > 0 ? user : @"пользователь не указан"]];
		BOOL available = [profile[@"probeStatus"] isEqualToString:@"available"];
		[self.inspectorStatusLabel setStringValue:available ? [NSString stringWithFormat:@"Порт отвечает · %@ ms", profile[@"probeLatency"]]
		                                                    : @"Готов к подключению"];
		[self.inspectorStatusLabel setTextColor:available ? MRDPSuccessColor() : MRDPSecondaryTextColor()];
		[self.settingsWindow setTitle:[NSString stringWithFormat:@"Настройки — %@", name.length > 0 ? name : server]];
	}
	else
	{
		[self.headerTitleLabel setStringValue:@"Нет выбранного подключения"];
		[self.headerSubtitleLabel setStringValue:@"Выберите подключение в главном окне или создайте новое"];
		[self.inspectorStatusLabel setStringValue:@""];
		[self.settingsWindow setTitle:@"Настройки"];
	}

	CGFloat height = 0;
	if (section == MRDPSettingsSectionKeyboard)
		height = [self buildKeyboardSection];
	else if (section == MRDPSettingsSectionAppearance)
		height = [self buildAppearanceSection];
	else if (!hasProfile)
	{
		NSTextField *emptyInspectorLabel = MRDPLabel(@"Создайте подключение (⌘N или «Добавить» на панели инструментов)\nили выберите его в главном окне.", 13, NSFontWeightMedium, [NSColor secondaryLabelColor]);
		[emptyInspectorLabel setAlignment:NSTextAlignmentCenter];
		[emptyInspectorLabel setLineBreakMode:NSLineBreakByWordWrapping];
		[emptyInspectorLabel setMaximumNumberOfLines:0];
		[emptyInspectorLabel setFrame:NSMakeRect(20, 80, contentWidth - 40, 70)];
		[emptyInspectorLabel setAutoresizingMask:NSViewWidthSizable];
		[self.inspectorContentView addSubview:emptyInspectorLabel];
		height = 200;
	}
	else
	{
		switch (section)
		{
			case MRDPSettingsSectionCredentials:
				height = [self buildCredentialsSectionForProfile:profile];
				break;
			case MRDPSettingsSectionDisplay:
				height = [self buildDisplaySectionForProfile:profile];
				break;
			case MRDPSettingsSectionFullscreen:
				height = [self buildFullscreenSectionForProfile:profile];
				break;
			case MRDPSettingsSectionResources:
				height = [self buildResourcesSectionForProfile:profile];
				break;
			case MRDPSettingsSectionPerformance:
				height = [self buildPerformanceSectionForProfile:profile];
				break;
			default:
				height = [self buildGeneralSectionForProfile:profile];
				break;
		}
	}
	[self.inspectorContentView setFrame:NSMakeRect(4, 0, contentWidth,
	                                               MAX([self.inspectorScrollView contentSize].height, height + 16.0))];
	[self.inspectorContentView scrollPoint:NSZeroPoint];
	[self updateInspectorActionState];
}


- (void)updateInspectorActionState
{
	BOOL hasValid = self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)[self.profiles count];
	/* A saved password is useful, but it must not be a prerequisite for opening
	 * the connection: FreeRDP already provides a native credential dialog. */
	BOOL enabled = hasValid;
	BOOL canDelete = hasValid;
	[self.saveButton setEnabled:enabled];
	[self.connectButton setEnabled:enabled];
	[self.duplicateButton setEnabled:enabled];
	[self.deleteButton setEnabled:canDelete];
	[self.probeButton setEnabled:hasValid && !self.probeRunning];
	[self.favoriteButton setEnabled:hasValid];
}

#pragma mark - Table view

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView
{
	if (tableView == self.settingsSectionTable)
		return [MRDPSettingsSections() count];
	return [[self visibleProfileIndexes] count];
}

- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row
{
	if (tableView == self.settingsSectionTable)
		return nil;
	return [[[MRDPProfileRowView alloc] initWithFrame:NSZeroRect] autorelease];
}

- (NSView *)settingsSectionCellForTableView:(NSTableView *)tableView row:(NSInteger)row
{
	NSTableCellView *cell = [tableView makeViewWithIdentifier:@"MRDPSettingsSectionCell" owner:self];
	if (!cell)
	{
		cell = [[[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, MRDPSettingsSidebarWidth - 24, 30)] autorelease];
		cell.identifier = @"MRDPSettingsSectionCell";

		NSView *badge = [[[NSView alloc] initWithFrame:NSMakeRect(6, 4, 22, 22)] autorelease];
		[badge setWantsLayer:YES];
		[[badge layer] setCornerRadius:6.0];
		[badge setIdentifier:@"badge"];
		[cell addSubview:badge];

		NSImageView *icon = [[[NSImageView alloc] initWithFrame:NSMakeRect(3, 3, 16, 16)] autorelease];
		[icon setImageScaling:NSImageScaleProportionallyDown];
		[icon setContentTintColor:[NSColor whiteColor]];
		[icon setIdentifier:@"icon"];
		[badge addSubview:icon];

		NSTextField *title = MRDPLabel(@"", 13, NSFontWeightRegular, [NSColor labelColor]);
		[title setFrame:NSMakeRect(36, 6, MRDPSettingsSidebarWidth - 70, 18)];
		[title setAutoresizingMask:NSViewWidthSizable];
		[cell addSubview:title];
		[cell setTextField:title];
	}

	NSArray *section = MRDPSettingsSections()[row];
	[[cell textField] setStringValue:section[0]];
	for (NSView *view in [cell subviews])
	{
		if (![[view identifier] isEqualToString:@"badge"])
			continue;
		[[view layer] setBackgroundColor:[(NSColor *)section[2] CGColor]];
		for (NSView *subview in [view subviews])
		{
			if ([subview isKindOfClass:[NSImageView class]])
				[(NSImageView *)subview setImage:MRDPSystemImage(section[1], section[0])];
		}
	}
	return cell;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row
{
	if (tableView == self.settingsSectionTable)
		return [self settingsSectionCellForTableView:tableView row:row];

	NSTableCellView *cell = [tableView makeViewWithIdentifier:@"MRDPProfileCell" owner:self];
	if (!cell)
	{
		cell = [[[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 460, 74)] autorelease];
		cell.identifier = @"MRDPProfileCell";

		MRDPThumbnailView *thumbnail = [[[MRDPThumbnailView alloc] initWithFrame:NSMakeRect(26, 12, 66, 50)] autorelease];
		thumbnail.drawsDevice = YES;
		[thumbnail setIdentifier:@"thumbnail"];
		[cell addSubview:thumbnail];

		NSTextField *name = MRDPLabel(@"", 14, NSFontWeightSemibold, [NSColor labelColor]);
		[name setIdentifier:@"name"];
		[cell addSubview:name];

		NSTextField *server = MRDPLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
		[server setIdentifier:@"server"];
		[cell addSubview:server];

		NSTextField *status = MRDPLabel(@"", 10, NSFontWeightMedium, [NSColor secondaryLabelColor]);
		[status setIdentifier:@"status"];
		[cell addSubview:status];

		NSButton *star = [NSButton buttonWithTitle:@"" target:self action:@selector(onTableFavorite:)];
		[star setIdentifier:@"star"];
		[star setImagePosition:NSImageOnly];
		[star setImageScaling:NSImageScaleProportionallyDown];
		[cell addSubview:star];
	}

	NSInteger profileIndex = [self profileIndexForVisibleRow:row];
	if (profileIndex == NSNotFound)
		return cell;
	NSDictionary *profile = self.profiles[profileIndex];
	MRDPThumbnailView *thumbnail = nil;
	NSButton *star = nil;
	NSTextField *name = nil;
	NSTextField *server = nil;
	NSTextField *status = nil;
	for (NSView *view in [cell subviews])
	{
		NSString *identifier = [view identifier];
		if ([identifier isEqualToString:@"thumbnail"])
			thumbnail = (MRDPThumbnailView *)view;
		else if ([identifier isEqualToString:@"star"])
			star = (NSButton *)view;
		else if ([identifier isEqualToString:@"name"])
			name = (NSTextField *)view;
		else if ([identifier isEqualToString:@"server"])
			server = (NSTextField *)view;
		else if ([identifier isEqualToString:@"status"])
			status = (NSTextField *)view;
	}
	CGFloat cellWidth = MAX(300.0, [tableColumn width]);
	[cell setFrame:NSMakeRect(0.0, 0.0, cellWidth, 74.0)];
	CGFloat starWidth = 30.0;
	CGFloat starRightInset = 16.0;
	CGFloat textX = 114.0;
	CGFloat starX = MAX(textX, cellWidth - starRightInset - starWidth);
	CGFloat textWidth = MAX(120.0, starX - textX - 12.0);
	[name setFrame:NSMakeRect(textX, 40.0, textWidth, 20.0)];
	[server setFrame:NSMakeRect(textX, 22.0, textWidth, 16.0)];
	[status setFrame:NSMakeRect(textX, 4.0, textWidth, 16.0)];
	NSString *displayName = MRDPString(profile[@"name"]).length > 0 ? MRDPString(profile[@"name"]) : @"Без имени";
	name.stringValue = displayName;
	server.stringValue = [NSString stringWithFormat:@"%@  ·  %@", MRDPString(profile[@"server"]), MRDPString(profile[@"username"])];
	thumbnail.seed = MRDPString(profile[@"server"]).length > 0 ? MRDPString(profile[@"server"]) : displayName;
	thumbnail.snapshot = [self snapshotForProfile:profile];
	[thumbnail setNeedsDisplay:YES];
	NSString *probeStatus = profile[@"probeStatus"];
	NSString *lastConnected = MRDPRelativeDateString(profile[@"lastConnectedAt"]);
	if ([probeStatus isEqualToString:@"available"])
	{
		status.stringValue = [NSString stringWithFormat:@"● Доступен  ·  %@ мс", profile[@"probeLatency"]];
		status.textColor = MRDPSuccessColor();
	}
	else if ([probeStatus isEqualToString:@"unreachable"])
	{
		status.stringValue = @"● Недоступен";
		status.textColor = MRDPErrorColor();
	}
	else
	{
		status.stringValue = lastConnected ? [NSString stringWithFormat:@"Подключались %@", lastConnected] : @"Ещё не подключались";
		status.textColor = [NSColor tertiaryLabelColor];
	}

	BOOL isFav = [profile[@"favorite"] boolValue];
	if (isFav)
	{
		[star setImage:MRDPSystemImage(@"star.fill", @"В избранном")];
		[star setContentTintColor:[NSColor systemYellowColor]];
	}
	else
	{
		[star setImage:MRDPSystemImage(@"star", @"Не в избранном")];
		[star setContentTintColor:[NSColor tertiaryLabelColor]];
	}
	star.tag = profileIndex;
	[star setFrame:NSMakeRect(starX, 23.0, starWidth, 28.0)];
	[star setBordered:NO];
	return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification
{
	if ([notification object] == self.settingsSectionTable)
	{
		NSInteger section = [self.settingsSectionTable selectedRow];
		if (section < 0 || section == self.activeInspectorTab)
			return;
		[self syncInspectorControlsToProfile];
		self.activeInspectorTab = section;
		[self rebuildInspector];
		return;
	}

	NSInteger row = [self.tableView selectedRow];
	NSInteger profileIndex = [self profileIndexForVisibleRow:row];
	if (profileIndex == NSNotFound)
		return;
	[self userSelectProfileAtIndex:profileIndex];
}

/* Selection initiated by the user from the list or the grid. Persist edits of
 * the current profile first; selecting must not wait for an asynchronous
 * Keychain read, so only a ready password is written. */
- (void)userSelectProfileAtIndex:(NSInteger)profileIndex
{
	if (profileIndex < 0 || profileIndex >= (NSInteger)[self.profiles count] || profileIndex == self.selectedIndex)
		return;
	/* Keychain writes are asynchronous, so edits can always be persisted
	 * before switching profiles. */
	[self updateCurrentProfileFromFields:YES];
	[self saveProfiles];
	self.preferredProfileIdentifier = MRDPString(self.profiles[profileIndex][@"id"]);
	[self selectProfileAtIndex:profileIndex];
}

- (void)onTableDoubleClick:(id)sender
{
	if ([self.tableView clickedRow] >= 0)
		[self onConnect:nil];
}

- (void)onCardMouseDown:(MRDPProfileCardView *)card clickCount:(NSInteger)clickCount
{
	[[self window] makeFirstResponder:self.gridView];
	[self userSelectProfileAtIndex:card.profileIndex];
	if (clickCount >= 2 && card.profileIndex == self.selectedIndex)
		[self onConnect:nil];
}

- (NSMenu *)contextMenuForProfileIndex:(NSInteger)profileIndex
{
	if (profileIndex == NSNotFound || profileIndex < 0 || profileIndex >= (NSInteger)[self.profiles count])
		return nil;
	[self userSelectProfileAtIndex:profileIndex];

	NSMenu *menu = [[[NSMenu alloc] initWithTitle:@"Подключение"] autorelease];
	[self addMenuItemTo:menu title:@"Подключиться" action:@selector(onConnect:) tag:0];
	[self addMenuItemTo:menu title:@"Изменить…" action:@selector(onEditProfile:) tag:0];
	[menu addItem:[NSMenuItem separatorItem]];
	BOOL favorite = [self.profiles[profileIndex][@"favorite"] boolValue];
	[self addMenuItemTo:menu title:favorite ? @"Убрать из избранного" : @"Добавить в избранное" action:@selector(onToggleFavorite:) tag:0];
	[self addMenuItemTo:menu title:@"Проверить порт" action:@selector(onProbe:) tag:0];
	[self addMenuItemTo:menu title:@"Дублировать" action:@selector(onDuplicateProfile:) tag:0];
	[menu addItem:[NSMenuItem separatorItem]];
	[self addMenuItemTo:menu title:@"Удалить подключение…" action:@selector(onDeleteProfile:) tag:0];
	return menu;
}


#pragma mark - Actions

- (void)onSidebarFilter:(NSButton *)sender
{
	self.filterMode = sender.tag;
	self.selectedGroup = nil;
	[self reloadProfiles];
}

- (void)onSidebarGroup:(NSButton *)sender
{
	self.filterMode = MRDPConnectionFilterGroup;
	self.selectedGroup = sender.identifier;
	[self reloadProfiles];
}

- (void)showSettingsSection:(NSInteger)section
{
	[self syncInspectorControlsToProfile];
	if (section < 0 || section >= (NSInteger)[MRDPSettingsSections() count])
		section = MRDPSettingsSectionGeneral;
	self.activeInspectorTab = section;
	[self.settingsSectionTable selectRowIndexes:[NSIndexSet indexSetWithIndex:section] byExtendingSelection:NO];
	[self.settingsWindow makeKeyAndOrderFront:nil];
	[self layoutSettingsWindow];
	[self rebuildInspector];
}

- (void)onSettings:(id)sender
{
	[self showSettingsSection:self.activeInspectorTab];
}

- (void)onEditProfile:(id)sender
{
	NSInteger profileIndex = [self currentProfileIndexForAction];
	if (profileIndex == NSNotFound)
		return;
	[self userSelectProfileAtIndex:profileIndex];
	[self showSettingsSection:MRDPSettingsSectionGeneral];
}

- (void)onViewModeChanged:(NSSegmentedControl *)sender
{
	self.viewMode = [sender selectedSegment] == MRDPViewModeList ? MRDPViewModeList : MRDPViewModeGrid;
	[[NSUserDefaults standardUserDefaults] setInteger:self.viewMode forKey:MRDPViewModeDefaultsKey];
	[self reloadProfiles];
	[self layoutMainView];
	[[self window] makeFirstResponder:self.viewMode == MRDPViewModeGrid ? self.gridView : self.tableView];
	[self scrollSelectionToVisible];
}

- (void)scrollSelectionToVisible
{
	if (self.viewMode == MRDPViewModeGrid)
	{
		for (MRDPProfileCardView *card in self.cardViews)
		{
			if (card.profileIndex == self.selectedIndex)
			{
				[self.gridView scrollRectToVisible:NSInsetRect([card frame], 0, -MRDPCardSpacing)];
				return;
			}
		}
		return;
	}
	NSInteger row = [self.tableView selectedRow];
	if (row >= 0)
		[self.tableView scrollRowToVisible:row];
}

- (void)onSortChanged:(NSMenuItem *)sender
{
	self.sortMode = [sender tag];
	[[NSUserDefaults standardUserDefaults] setInteger:self.sortMode forKey:MRDPSortModeDefaultsKey];
	[self updateToolbarMenus];
	[self reloadProfiles];
}

- (void)onStatusFilterChanged:(NSMenuItem *)sender
{
	self.statusFilter = [sender tag];
	[self updateToolbarMenus];
	[self reloadProfiles];
}

- (void)onThemeChanged:(NSPopUpButton *)sender
{
	NSNumber *mode = sender.selectedItem.representedObject;
	if (![mode isKindOfClass:[NSNumber class]])
		return;

	self.themeMode = (MRDPThemeMode)[mode integerValue];
	gMRDPThemeMode = self.themeMode;
	NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
	[prefs setInteger:self.themeMode forKey:MRDPThemeDefaultsKey];
	[prefs synchronize];
	[self applyTheme];
}

- (void)onSearchCommit:(id)sender
{
	[self reloadProfiles];
	/* The search field also sends its action when it merely loses focus; an
	 * empty query must not move the selection to the first profile. */
	if ([[self.searchField stringValue] length] > 0 && [[self visibleProfileIndexes] count] > 0)
		[self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
}

- (void)controlTextDidChange:(NSNotification *)notification
{
	if (notification.object == self.searchField)
	{
		[self reloadProfiles];
	}
	else if (notification.object == self.passwordField)
	{
		self.passwordDraft = [self.passwordField stringValue];
		self.passwordReady = [[self.passwordDraft stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0;
		self.passwordDirty = YES;
		[self updateInspectorActionState];
	}
	else if (notification.object == self.nameField || notification.object == self.serverField ||
	         notification.object == self.userField || notification.object == self.domainField)
	{
		if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)[self.profiles count])
		{
			NSMutableDictionary *profile = self.profiles[self.selectedIndex];
			if (self.nameField)
				profile[@"name"] = [self.nameField stringValue];
			if (self.serverField)
				profile[@"server"] = [self.serverField stringValue];
			if (self.userField)
				profile[@"username"] = [self.userField stringValue];

			NSString *name = MRDPString(profile[@"name"]);
			NSString *server = MRDPString(profile[@"server"]);
			NSString *user = MRDPString(profile[@"username"]);
			[self.headerTitleLabel setStringValue:name.length > 0 ? name : @"Параметры подключения"];
			[self.headerSubtitleLabel setStringValue:[NSString stringWithFormat:@"%@  ·  %@",
			                                           server.length > 0 ? server : @"сервер не указан",
			                                           user.length > 0 ? user : @"пользователь не указан"]];
			[self updateListFooter];
			NSArray *visible = [self visibleProfileIndexes];
			NSInteger row = [visible indexOfObject:@(self.selectedIndex)];
			if (row != NSNotFound)
			{
				[self.tableView reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:row]
				                          columnIndexes:[NSIndexSet indexSetWithIndex:0]];
			}
			[self refreshCardForProfileIndex:self.selectedIndex];
		}
	}
}

- (void)onImportProfiles:(id)sender
{
	if (![self updateCurrentProfileFromFields:YES])
		return;

	NSOpenPanel *panel = [NSOpenPanel openPanel];
	[panel setCanChooseFiles:YES];
	[panel setCanChooseDirectories:NO];
	[panel setAllowsMultipleSelection:YES];
	[panel setAllowsOtherFileTypes:NO];
	[panel setAllowedFileTypes:@[@"rdp"]];
	[panel setTitle:@"Импорт RDP-подключений"];
	[panel setMessage:@"Выберите один или несколько файлов .rdp для добавления в MacRDP."];
	[panel setPrompt:@"Импортировать"];
	if ([panel runModal] != NSModalResponseOK)
		return;

	NSUInteger importedCount = 0;
	NSInteger firstImportedIndex = [self.profiles count];
	NSMutableArray *errors = [NSMutableArray array];
	for (NSURL *url in [panel URLs])
	{
		NSError *error = nil;
		NSDictionary *parsedProfile = [RDPProfileImporter profileFromRDPFileURL:url error:&error];
		if (![parsedProfile isKindOfClass:[NSDictionary class]])
		{
			NSString *fileName = [url lastPathComponent] ?: @"RDP-файл";
			NSString *reason = [error localizedDescription] ?: @"не удалось прочитать файл";
			[errors addObject:[NSString stringWithFormat:@"%@ — %@", fileName, reason]];
			continue;
		}

		NSMutableDictionary *profile = [parsedProfile mutableCopy];
		MRDPEnsureProfileDefaults(profile);
		[self.profiles addObject:profile];
		[profile release];
		importedCount++;
	}

	if (importedCount > 0)
	{
		self.filterMode = MRDPConnectionFilterAll;
		self.selectedGroup = nil;
		[self rebuildSidebarGroups];
		[self selectProfileAtIndex:firstImportedIndex];
		self.preferredProfileIdentifier = MRDPString(self.profiles[firstImportedIndex][@"id"]);
		[self saveProfiles];
		[self reloadProfiles];
	}

	NSMutableArray *summaryLines = [NSMutableArray array];
	if (importedCount > 0)
		[summaryLines addObject:[NSString stringWithFormat:@"Добавлено подключений: %lu.", (unsigned long)importedCount]];
	if ([errors count] > 0)
	{
		[summaryLines addObject:[NSString stringWithFormat:@"Пропущено файлов: %lu.", (unsigned long)[errors count]]];
		[summaryLines addObject:[errors componentsJoinedByString:@"\n"]];
	}
	if (importedCount > 0)
		[summaryLines addObject:@"Пароли из RDP-файлов не импортируются. Их можно ввести при подключении и сохранить в связке ключей."];

	NSAlert *alert = [[[NSAlert alloc] init] autorelease];
	[alert setMessageText:importedCount > 0 ? @"Импорт завершён" : @"Не удалось импортировать подключения"];
	[alert setInformativeText:[summaryLines componentsJoinedByString:@"\n\n"]];
	[alert addButtonWithTitle:@"ОК"];
	[alert runModal];
}

- (void)onAddProfile:(id)sender
{
	if (![self updateCurrentProfileFromFields:YES])
		return;

	NSMutableDictionary *profile = [NSMutableDictionary dictionaryWithDictionary:@{
		@"id": [[NSUUID UUID] UUIDString],
		@"name": [NSString stringWithFormat:@"Подключение %lu", (unsigned long)[self.profiles count] + 1],
		@"server": @"",
		@"username": @"",
		@"group": @"Личные"
	}];
	MRDPEnsureProfileDefaults(profile);
	[self.profiles addObject:profile];
	self.filterMode = MRDPConnectionFilterAll;
	self.selectedGroup = nil;
	[self rebuildSidebarGroups];
	[self selectProfileAtIndex:[self.profiles count] - 1];
	self.preferredProfileIdentifier = MRDPString([self.profiles lastObject][@"id"]);
	[self saveProfiles];
	[self reloadProfiles];
	[self showSettingsSection:MRDPSettingsSectionGeneral];
	if (self.serverField)
		[self.settingsWindow makeFirstResponder:self.serverField];
}

- (void)onDuplicateProfile:(id)sender
{
	NSInteger sourceIndex = [self currentProfileIndexForAction];
	if (sourceIndex == NSNotFound)
		return;
	if (sourceIndex != self.selectedIndex)
		[self selectProfileAtIndex:sourceIndex];
	if (![self updateCurrentProfileFromFields:YES])
		return;
	NSMutableDictionary *copy = [self.profiles[sourceIndex] mutableCopy];
	copy[@"id"] = [[NSUUID UUID] UUIDString];
	copy[@"name"] = [NSString stringWithFormat:@"%@ — копия", MRDPString(copy[@"name"])];
	copy[@"favorite"] = @NO;
	[copy removeObjectForKey:@"lastConnectedAt"];
	[self.profiles addObject:copy];
	[copy release];
	[self rebuildSidebarGroups];
	[self selectProfileAtIndex:[self.profiles count] - 1];
	self.preferredProfileIdentifier = MRDPString([self.profiles lastObject][@"id"]);
	[self saveProfiles];
	[self reloadProfiles];
}

- (void)onDeleteProfile:(id)sender
{
	NSInteger deleteIndex = [self currentProfileIndexForAction];
	if (deleteIndex == NSNotFound)
		return;
	if (deleteIndex != self.selectedIndex)
		[self selectProfileAtIndex:deleteIndex];

	NSAlert *alert = [[[NSAlert alloc] init] autorelease];
	[alert setMessageText:@"Удалить подключение?"];
	[alert setInformativeText:[NSString stringWithFormat:@"Профиль «%@» и его пароль будут удалены из MacRDP.", MRDPString(self.profiles[deleteIndex][@"name"])]];
	[alert addButtonWithTitle:@"Удалить"];
	[alert addButtonWithTitle:@"Отмена"];
	if ([alert runModal] != NSAlertFirstButtonReturn)
		return;

	NSDictionary *profile = self.profiles[deleteIndex];
	NSString *deletedIdentifier = MRDPString(profile[@"id"]);
	/* The approval dialog may be needed for an item of an older build, so the
	 * keychain is cleaned up in the background. */
	[self storePasswordInBackground:@"" forProfileIdentifier:deletedIdentifier];
	[self.passwordCache removeObjectForKey:deletedIdentifier];
	[self.thumbnailCache removeObjectForKey:deletedIdentifier];
	MacRDPThumbnailDelete(deletedIdentifier);
	self.passwordLoadGeneration++;
	self.passwordReady = NO;
	self.passwordDraft = @"";
	[self.profiles removeObjectAtIndex:deleteIndex];
	NSInteger nextIndex = [self.profiles count] > 0 ? MIN(deleteIndex, (NSInteger)[self.profiles count] - 1) : -1;
	self.selectedIndex = -1;
	[self rebuildSidebarGroups];
	if (nextIndex >= 0)
		[self selectProfileAtIndex:nextIndex];
	else
	{
		[self rebuildInspector];
		[self updateListFooter];
	}
	[self saveProfiles];
	[self reloadProfiles];
}

- (void)onToggleFavorite:(id)sender
{
	if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)[self.profiles count])
		return;
	[self syncInspectorControlsToProfile];
	NSMutableDictionary *profile = self.profiles[self.selectedIndex];
	profile[@"favorite"] = @(![profile[@"favorite"] boolValue]);
	[self updateFavoriteButton];
	[self saveProfiles];
	[self reloadProfiles];
}

- (void)onTableFavorite:(NSButton *)sender
{
	NSInteger index = sender.tag;
	if (index < 0 || index >= (NSInteger)[self.profiles count])
		return;
	NSMutableDictionary *profile = self.profiles[index];
	profile[@"favorite"] = @(![profile[@"favorite"] boolValue]);
	if (index == self.selectedIndex)
		[self updateFavoriteButton];
	[self saveProfiles];
	[self reloadProfiles];
}

- (void)onSaveProfile:(id)sender
{
	if (![self updateCurrentProfileFromFields:YES])
		return;
	[self saveProfiles];
	[self rebuildSidebarGroups];
	[self reloadProfiles];
	[self setStatusText:@"Профиль сохранён"];

	NSString *origTitle = [[self.saveButton title] copy];
	[self.saveButton setTitle:@"✓ Сохранено"];
	[self.saveButton.layer setBorderColor:[[MRDPSuccessColor() colorWithAlphaComponent:0.6] CGColor]];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[self.saveButton setTitle:origTitle];
		[self.saveButton.layer setBorderColor:[MRDPBorderColor() CGColor]];
		[origTitle release];
	});
}

- (void)onConnect:(id)sender
{
	if (self.connectInProgress || self.closingForConnection)
		return;
	if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)[self.profiles count])
		return;
	/* Persists edits; a newly typed password is written to the keychain in the
	 * background and used for this session right away. */
	[self updateCurrentProfileFromFields:YES];
	[self syncInspectorControlsToProfile];
	NSMutableDictionary *profile = self.profiles[self.selectedIndex];
	NSString *server = [MRDPString(profile[@"server"]) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if ([server length] == 0)
	{
		NSAlert *alert = [[[NSAlert alloc] init] autorelease];
		[alert setMessageText:@"Укажите адрес сервера"];
		[alert setInformativeText:@"Введите IP-адрес, имя хоста или host:port."];
		[alert runModal];
		[self showSettingsSection:MRDPSettingsSectionGeneral];
		if (self.serverField)
			[self.settingsWindow makeFirstResponder:self.serverField];
		return;
	}

	profile[@"lastConnectedAt"] = [NSDate date];
	[self saveProfiles];

	NSString *profileIdentifier = MRDPString(profile[@"id"]);
	if ([self.passwordDraft length] == 0)
	{
		NSString *cached = [self.passwordCache objectForKey:profileIdentifier];
		if ([cached isKindOfClass:[NSString class]] && [cached length] > 0)
			self.passwordDraft = cached;
	}
	if ([self.passwordDraft length] == 0 && [self profileHasSavedPassword:profileIdentifier])
	{
		/* Reading may need the user's approval after a rebuild: do it off the
		 * main thread and continue once the keychain answers. */
		self.connectInProgress = YES;
		[self setEnabled:NO forButton:self.connectButton];
		[self.connectButton setTitle:@"Подключение…"];
		[self setStatusText:@"Читаю пароль из связки ключей…"];
		NSInteger profileIndex = self.selectedIndex;
		NSString *identifierCopy = [profileIdentifier copy];
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			NSString *password = MacRDPKeychainCopyPasswordAllowingUI(identifierCopy);
			dispatch_async(dispatch_get_main_queue(), ^{
				self.connectInProgress = NO;
				if ([password length] > 0)
					[self.passwordCache setObject:password forKey:identifierCopy];
				if (profileIndex == self.selectedIndex && profileIndex < (NSInteger)[self.profiles count] &&
				    [MRDPString(self.profiles[profileIndex][@"id"]) isEqualToString:identifierCopy])
				{
					if ([password length] > 0)
					{
						self.passwordDraft = password;
						self.passwordReady = YES;
					}
					[self finishConnectWithProfile:self.profiles[profileIndex] server:server];
				}
				else
					[self resetConnectingState];
				[password release];
				[identifierCopy release];
			});
		});
		return;
	}
	if ([self.passwordDraft length] == 0)
		[self loadPasswordForConnectionForProfile:profile];
	[self finishConnectWithProfile:profile server:server];
}

- (void)finishConnectWithProfile:(NSDictionary *)profile server:(NSString *)server
{
	NSMutableDictionary *options = [NSMutableDictionary dictionaryWithDictionary:@{
		@"profileId": MRDPString(profile[@"id"]),
		@"name": MRDPString(profile[@"name"]),
		@"server": server,
		@"username": MRDPString(profile[@"username"]),
		@"password": self.passwordDraft ? self.passwordDraft : @"",
		@"domain": MRDPString(profile[@"domain"]),
		@"fullscreen": profile[@"fullscreen"] ?: @NO,
		@"retina": profile[@"retina"] ?: @YES,
		@"sound": profile[@"sound"] ?: @YES,
		@"clipboard": profile[@"clipboard"] ?: @YES,
		@"smoothGfx": profile[@"hardware"] ?: @NO,
		@"hardware": profile[@"hardware"] ?: @NO,
		@"smartSizing": profile[@"smartSizing"] ?: @YES,
		@"dynamicResolution": profile[@"dynamicResolution"] ?: @YES,
		@"resolution": profile[@"resolution"] ?: @"window",
		@"networkAutoDetect": profile[@"networkAutoDetect"] ?: @YES,
		@"lowBandwidth": profile[@"lowBandwidth"] ?: @NO,
		@"disableWallpaper": profile[@"disableWallpaper"] ?: @NO,
		@"disableAnimations": profile[@"disableAnimations"] ?: @NO
	}];

	self.closingForConnection = YES;
	[self setEnabled:NO forButton:self.connectButton];
	[self.connectButton setTitle:@"Подключение…"];
	[self.settingsWindow orderOut:nil];
	[[self window] orderOut:nil];
	if (self.completionHandler)
		self.completionHandler(YES, options);
}

- (void)onCancel:(id)sender
{
	[[self window] close];
	if (self.completionHandler)
		self.completionHandler(NO, nil);
}

- (void)onQualityPresetChanged:(NSPopUpButton *)sender
{
	NSString *preset = sender.selectedItem.representedObject;
	if ([preset isEqualToString:@"speed"])
	{
		[self.hardwareCheckbox setState:NSControlStateValueOn];
		[self.networkAutoDetectCheckbox setState:NSControlStateValueOn];
		/* A weak-channel profile adds latency on a healthy LAN. Turbo relies on
		 * auto-detection and leaves this separate option available for manual use. */
		[self.lowBandwidthCheckbox setState:NSControlStateValueOff];
		[self.disableWallpaperCheckbox setState:NSControlStateValueOn];
		[self.disableAnimationsCheckbox setState:NSControlStateValueOn];
	}
	else if ([preset isEqualToString:@"quality"])
	{
		[self.hardwareCheckbox setState:NSControlStateValueOn];
		[self.networkAutoDetectCheckbox setState:NSControlStateValueOff];
		[self.lowBandwidthCheckbox setState:NSControlStateValueOff];
		[self.disableWallpaperCheckbox setState:NSControlStateValueOff];
		[self.disableAnimationsCheckbox setState:NSControlStateValueOff];
	}
	else
	{
		[self.hardwareCheckbox setState:NSControlStateValueOn];
		[self.networkAutoDetectCheckbox setState:NSControlStateValueOn];
		[self.lowBandwidthCheckbox setState:NSControlStateValueOff];
		[self.disableWallpaperCheckbox setState:NSControlStateValueOff];
		[self.disableAnimationsCheckbox setState:NSControlStateValueOff];
	}
	[self syncInspectorControlsToProfile];
	[self updateOptimizationInfo];
}

- (void)onProbe:(id)sender
{
	if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)[self.profiles count] || self.probeRunning)
		return;

	[self syncInspectorControlsToProfile];
	NSString *address = [MRDPString(self.profiles[self.selectedIndex][@"server"])
	    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if ([address length] == 0)
	{
		[self setStatusText:@"Сначала укажите сервер"];
		return;
	}
	NSString *host = nil;
	uint32_t port = 3389;
	if (!MRDPParseServerAddress(address, &host, &port))
	{
		[self setStatusText:@"Неверный адрес сервера"];
		return;
	}

	self.probeRunning = YES;
	self.probeGeneration++;
	NSUInteger generation = self.probeGeneration;
	NSInteger profileIndex = self.selectedIndex;
	NSString *profileIdentifier = [self.profiles[profileIndex][@"id"] copy];
	[self.probeButton setTitle:@"Проверяем…"];
	[self setEnabled:NO forButton:self.connectButton];
	[self setStatusText:[NSString stringWithFormat:@"Проверяем %@:%u…", host, port]];

	dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
		NSUInteger latency = 0;
		BOOL available = MRDPProbeServer(address, &latency);
		dispatch_async(dispatch_get_main_queue(), ^{
			if (generation != self.probeGeneration ||
			    profileIndex < 0 ||
			    profileIndex >= (NSInteger)[self.profiles count] ||
			    ![self.profiles[profileIndex][@"id"] isEqualToString:profileIdentifier])
			{
				self.probeRunning = NO;
				[self.probeButton setTitle:@"Проверить"];
				[self updateInspectorActionState];
				[profileIdentifier release];
				return;
			}
			self.probeRunning = NO;
			[self.probeButton setTitle:@"Проверить"];
			NSMutableDictionary *profile = self.profiles[profileIndex];
			profile[@"probeStatus"] = available ? @"available" : @"unreachable";
			if (available)
				profile[@"probeLatency"] = @(latency);
			else
				[profile removeObjectForKey:@"probeLatency"];
			[self setStatusText:available ? [NSString stringWithFormat:@"Порт отвечает · %lu ms", (unsigned long)latency]
			                            : @"Нет ответа на RDP-порту"];
			[self rebuildInspector];
			[self reloadProfiles];
			[profileIdentifier release];
		});
	});
}

- (void)setEnabled:(BOOL)enabled forButton:(NSButton *)button
{
	[button setEnabled:enabled];
}

- (void)setStatusText:(NSString *)text
{
	[self.toolbarStatusLabel setStringValue:text ? text : @""];
}

- (void)resetConnectingState
{
	self.closingForConnection = NO;
	[self setEnabled:YES forButton:self.connectButton];
	[self.connectButton setTitle:@"Подключиться"];
	[self setStatusText:@"Готов к подключению"];
}

- (void)windowWillClose:(NSNotification *)notification
{
	if ([notification object] == self.settingsWindow)
	{
		/* Closing settings keeps the edits, as in System Settings. */
		if (!self.closingForConnection && [self updateCurrentProfileFromFields:YES])
		{
			[self saveProfiles];
			[self rebuildSidebarGroups];
			[self reloadProfiles];
		}
		return;
	}

	[self.settingsWindow setDelegate:nil];
	[self.settingsWindow orderOut:nil];
	if (!self.closingForConnection && [self updateCurrentProfileFromFields:YES])
		[self saveProfiles];
	if (activeConnectionDialog == self)
	{
		activeConnectionDialog = nil;
		[self autorelease];
	}
	if (!self.closingForConnection && self.completionHandler)
	{
		self.completionHandler(NO, nil);
	}
}

@end
