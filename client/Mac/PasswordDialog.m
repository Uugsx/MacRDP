/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * MacFreeRDP
 *
 * Copyright 2013 Christian Hofstaedtler
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#import "PasswordDialog.h"
#import <freerdp/client/cmdline.h>
#import <CoreGraphics/CoreGraphics.h>

/* ──────────────────────────────────────────────────────────────────────────────
 *  Вспомогательные категории
 * ────────────────────────────────────────────────────────────────────────────*/

@interface NSView (LiquidGlassLayout)
- (void)pinToSuperviewEdges;
@end

@implementation NSView (LiquidGlassLayout)
- (void)pinToSuperviewEdges
{
	self.translatesAutoresizingMaskIntoConstraints = NO;
	NSView *sv = self.superview;
	[NSLayoutConstraint activateConstraints:@[
		[self.leadingAnchor constraintEqualToAnchor:sv.leadingAnchor],
		[self.trailingAnchor constraintEqualToAnchor:sv.trailingAnchor],
		[self.topAnchor constraintEqualToAnchor:sv.topAnchor],
		[self.bottomAnchor constraintEqualToAnchor:sv.bottomAnchor],
	]];
}
@end

/* ──────────────────────────────────────────────────────────────────────────────
 *  PasswordDialog
 * ────────────────────────────────────────────────────────────────────────────*/

@interface PasswordDialog () <NSWindowDelegate>
@property BOOL modalCode;
@end

@implementation PasswordDialog

@synthesize usernameText;
@synthesize passwordText;
@synthesize messageLabel;
@synthesize serverHostname;
@synthesize username;
@synthesize password;
@synthesize domain;
@synthesize modalCode;

/* Константы макета */
static const CGFloat kWindowWidth   = 440.0;
static const CGFloat kWindowHeight  = 295.0;
static const CGFloat kSidePadding   = 28.0;
static const CGFloat kIconSize      = 52.0;
static const CGFloat kFieldHeight   = 28.0;
static const CGFloat kButtonHeight  = 32.0;
static const CGFloat kCornerRadius  = 14.0;

- (id)init
{
	/* Создаём окно с fullSizeContentView для Liquid Glass эффекта */
	NSRect frame = NSMakeRect(0, 0, kWindowWidth, kWindowHeight);
	NSWindowStyleMask styleMask = (NSWindowStyleMaskTitled       |
	                               NSWindowStyleMaskClosable     |
	                               NSWindowStyleMaskFullSizeContentView);
	NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
	                                            styleMask:styleMask
	                                              backing:NSBackingStoreBuffered
	                                                defer:NO];
	[win setTitle:@"Аутентификация"];
	win.titlebarAppearsTransparent = YES;
	win.titleVisibility            = NSWindowTitleHidden;
	win.movableByWindowBackground  = YES;

	self = [super initWithWindow:win];
	[win release];
	if (!self)
		return nil;

	[[self window] setDelegate:self];
	[self buildUI];
	return self;
}

/* ──────────────────────────────────────────────────────────────────────────────
 *  Построение UI
 * ────────────────────────────────────────────────────────────────────────────*/

- (void)buildUI
{
	NSView *contentView = [[self window] contentView];

	/* ── Frosted glass корневой контейнер ── */
	NSVisualEffectView *blur = [[NSVisualEffectView alloc] initWithFrame:contentView.bounds];
	blur.material         = NSVisualEffectMaterialHUDWindow;
	blur.blendingMode     = NSVisualEffectBlendingModeBehindWindow;
	blur.state            = NSVisualEffectStateActive;
	[contentView addSubview:blur];
	[blur pinToSuperviewEdges];

	/* ── Иконка замка (SF Symbol) ── */
	NSImageView *iconView = [self makeIconViewWithSymbol:@"lock.circle.fill"
	                                               color:[NSColor controlAccentColor]
	                                                size:kIconSize];

	/* ── Заголовок ── */
	NSTextField *titleLabel = [self makeLabelWithText:@"Подключение"
	                                             font:[NSFont systemFontOfSize:18
	                                                                    weight:NSFontWeightSemibold]
	                                            align:NSTextAlignmentCenter];

	/* ── Подзаголовок (имя сервера) ── */
	self.messageLabel = [self makeLabelWithText:@""
	                                       font:[NSFont systemFontOfSize:12
	                                                              weight:NSFontWeightRegular]
	                                      align:NSTextAlignmentCenter];
	self.messageLabel.textColor = [NSColor secondaryLabelColor];

	/* ── Разделитель ── */
	NSBox *separator = [[NSBox alloc] init];
	separator.boxType   = NSBoxSeparator;
	separator.translatesAutoresizingMaskIntoConstraints = NO;

	/* ── Карточка с полями ввода ── */
	NSView *fieldsCard = [self makeFieldsCard];

	/* ── Кнопки ── */
	NSButton *cancelBtn = [self makeCancelButton];
	NSButton *loginBtn  = [self makeLoginButton];

	/* ── Stack layout ── */
	NSStackView *stack = [[NSStackView alloc] init];
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	stack.orientation  = NSUserInterfaceLayoutOrientationVertical;
	stack.alignment    = NSLayoutAttributeCenterX;
	stack.distribution = NSStackViewDistributionFill;
	stack.spacing      = 0;

	[stack addArrangedSubview:iconView];
	[stack setCustomSpacing:10 afterView:iconView];
	[stack addArrangedSubview:titleLabel];
	[stack setCustomSpacing:4 afterView:titleLabel];
	[stack addArrangedSubview:self.messageLabel];
	[stack setCustomSpacing:18 afterView:self.messageLabel];
	[stack addArrangedSubview:separator];
	[stack setCustomSpacing:18 afterView:separator];
	[stack addArrangedSubview:fieldsCard];
	[stack setCustomSpacing:20 afterView:fieldsCard];

	[blur addSubview:stack];

	/* ── Кнопки внизу ── */
	NSStackView *buttonRow = [[NSStackView alloc] init];
	buttonRow.translatesAutoresizingMaskIntoConstraints = NO;
	buttonRow.orientation  = NSUserInterfaceLayoutOrientationHorizontal;
	buttonRow.alignment    = NSLayoutAttributeCenterY;
	buttonRow.distribution = NSStackViewDistributionFill;
	buttonRow.spacing      = 10;
	[buttonRow addArrangedSubview:cancelBtn];
	[buttonRow addArrangedSubview:loginBtn];
	[blur addSubview:buttonRow];

	/* ── Constraints ── */
	CGFloat topPadding = 28.0; /* отступ от верха, включая zone titlebar */
	[NSLayoutConstraint activateConstraints:@[
		/* Центральный стек */
		[stack.leadingAnchor constraintEqualToAnchor:blur.leadingAnchor constant:kSidePadding],
		[stack.trailingAnchor constraintEqualToAnchor:blur.trailingAnchor constant:-kSidePadding],
		[stack.topAnchor constraintEqualToAnchor:blur.topAnchor constant:topPadding],

		/* Разделитель: полная ширина стека */
		[separator.widthAnchor constraintEqualToAnchor:stack.widthAnchor],

		/* Карточка полей */
		[fieldsCard.widthAnchor constraintEqualToAnchor:stack.widthAnchor],

		/* Кнопки */
		[buttonRow.trailingAnchor constraintEqualToAnchor:blur.trailingAnchor constant:-kSidePadding],
		[buttonRow.bottomAnchor constraintEqualToAnchor:blur.bottomAnchor constant:-20],
		[cancelBtn.widthAnchor constraintEqualToConstant:100],
		[loginBtn.widthAnchor constraintEqualToConstant:100],
		[cancelBtn.heightAnchor constraintEqualToConstant:kButtonHeight],
		[loginBtn.heightAnchor constraintEqualToConstant:kButtonHeight],
	]];

	[iconView release];
	[separator release];
	[stack release];
	[buttonRow release];
}

/* Карточка с полями ввода (Username + Password) */
- (NSView *)makeFieldsCard
{
	NSView *card = [[NSView alloc] init];
	card.translatesAutoresizingMaskIntoConstraints = NO;
	card.wantsLayer   = YES;
	card.layer.cornerRadius     = kCornerRadius;
	card.layer.backgroundColor  = [NSColor.windowBackgroundColor
	                                colorWithAlphaComponent:0.35].CGColor;
	card.layer.borderWidth      = 0.5;
	card.layer.borderColor      = [NSColor.separatorColor CGColor];

	/* Вертикальный стек полей */
	NSStackView *fieldStack = [[NSStackView alloc] init];
	fieldStack.translatesAutoresizingMaskIntoConstraints = NO;
	fieldStack.orientation  = NSUserInterfaceLayoutOrientationVertical;
	fieldStack.alignment    = NSLayoutAttributeLeft;
	fieldStack.distribution = NSStackViewDistributionFill;
	fieldStack.spacing      = 0;

	/* Ряд "Имя пользователя" */
	NSView *userRow = [self makeFieldRow:@"person"
	                         placeholder:@"Пользователь"
	                           isSecure:NO
	                          fieldRef:&usernameText];

	/* Разделитель между полями */
	NSBox *innerSep = [[NSBox alloc] init];
	innerSep.boxType = NSBoxSeparator;

	/* Ряд "Пароль" */
	NSView *passRow = [self makeFieldRow:@"lock"
	                         placeholder:@"Пароль"
	                           isSecure:YES
	                          fieldRef:&passwordText];

	[fieldStack addArrangedSubview:userRow];
	[fieldStack addArrangedSubview:innerSep];
	[fieldStack addArrangedSubview:passRow];

	[card addSubview:fieldStack];

	[NSLayoutConstraint activateConstraints:@[
		[fieldStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
		[fieldStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
		[fieldStack.topAnchor constraintEqualToAnchor:card.topAnchor],
		[fieldStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
		[innerSep.widthAnchor constraintEqualToAnchor:card.widthAnchor],
		[userRow.widthAnchor constraintEqualToAnchor:card.widthAnchor],
		[passRow.widthAnchor constraintEqualToAnchor:card.widthAnchor],
	]];

	[fieldStack release];
	[innerSep release];
	return [card autorelease];
}

/* Один ряд поля ввода с SF Symbol иконкой слева */
- (NSView *)makeFieldRow:(NSString *)symbolName
             placeholder:(NSString *)placeholder
               isSecure:(BOOL)isSecure
              fieldRef:(NSTextField **)fieldRef
{
	NSView *row = [[NSView alloc] init];
	row.translatesAutoresizingMaskIntoConstraints = NO;

	/* Иконка */
	NSImageView *icon = [[NSImageView alloc] init];
	icon.translatesAutoresizingMaskIntoConstraints = NO;
	if (@available(macOS 11.0, *)) {
		NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration
		    configurationWithPointSize:15 weight:NSFontWeightMedium];
		icon.image = [NSImage imageWithSystemSymbolName:symbolName
		                       accessibilityDescription:nil];
		icon.symbolConfiguration = cfg;
	}
	icon.contentTintColor = [NSColor tertiaryLabelColor];
	[row addSubview:icon];

	/* Поле ввода */
	NSTextField *field;
	if (isSecure) {
		field = [[NSSecureTextField alloc] init];
	} else {
		field = [[NSTextField alloc] init];
	}
	field.translatesAutoresizingMaskIntoConstraints = NO;
	field.placeholderString = placeholder;
	field.bordered          = NO;
	field.drawsBackground   = NO;
	field.focusRingType     = NSFocusRingTypeNone;
	field.font              = [NSFont systemFontOfSize:14];
	field.bezelStyle        = NSTextFieldSquareBezel;
	[row addSubview:field];
	*fieldRef = field;

	[NSLayoutConstraint activateConstraints:@[
		[row.heightAnchor constraintEqualToConstant:kFieldHeight + 10],

		[icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:14],
		[icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
		[icon.widthAnchor constraintEqualToConstant:20],
		[icon.heightAnchor constraintEqualToConstant:20],

		[field.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:10],
		[field.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14],
		[field.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
	]];

	[icon release];
	[field release];
	return [row autorelease];
}

/* ── Фабрики UI-элементов ── */

- (NSImageView *)makeIconViewWithSymbol:(NSString *)symbol
                                  color:(NSColor *)color
                                   size:(CGFloat)size
{
	NSImageView *view = [[NSImageView alloc] init];
	view.translatesAutoresizingMaskIntoConstraints = NO;
	if (@available(macOS 11.0, *)) {
		NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration
		    configurationWithPointSize:size weight:NSFontWeightLight];
		view.image = [NSImage imageWithSystemSymbolName:symbol
		                       accessibilityDescription:nil];
		view.symbolConfiguration = cfg;
	}
	view.contentTintColor = color;
	[NSLayoutConstraint activateConstraints:@[
		[view.widthAnchor constraintEqualToConstant:size],
		[view.heightAnchor constraintEqualToConstant:size],
	]];
	return [view autorelease];
}

- (NSTextField *)makeLabelWithText:(NSString *)text
                              font:(NSFont *)font
                             align:(NSTextAlignment)align
{
	NSTextField *lbl = [NSTextField labelWithString:text];
	lbl.translatesAutoresizingMaskIntoConstraints = NO;
	lbl.font          = font;
	lbl.alignment     = align;
	lbl.lineBreakMode = NSLineBreakByTruncatingTail;
	return lbl;
}

- (NSButton *)makeCancelButton
{
	NSButton *btn = [[NSButton alloc] init];
	btn.translatesAutoresizingMaskIntoConstraints = NO;
	[btn setTitle:@"Отмена"];
	[btn setBezelStyle:NSBezelStyleRounded];
	[btn setTarget:self];
	[btn setAction:@selector(onCancel:)];
	[btn setKeyEquivalent:@"\e"];
	return [btn autorelease];
}

- (NSButton *)makeLoginButton
{
	NSButton *btn = [[NSButton alloc] init];
	btn.translatesAutoresizingMaskIntoConstraints = NO;
	[btn setTitle:@"Войти"];
	[btn setBezelStyle:NSBezelStyleRounded];
	[btn setTarget:self];
	[btn setAction:@selector(onOK:)];
	[btn setKeyEquivalent:@"\r"];

	/* Акцентный стиль основной кнопки */
	if (@available(macOS 14.0, *)) {
		btn.hasDestructiveAction = NO;
	}
	[btn setButtonType:NSButtonTypeMomentaryPushIn];
	return [btn autorelease];
}

/* ──────────────────────────────────────────────────────────────────────────────
 *  Загрузка данных в UI
 * ────────────────────────────────────────────────────────────────────────────*/

- (BOOL)windowShouldClose:(NSWindow *)sender
{
	[NSApp stopModalWithCode:0];
	return YES;
}

- (void)windowDidLoad
{
	[super windowDidLoad];

	if (self.serverHostname) {
		[self.window setTitle:self.serverHostname];
		[self.messageLabel setStringValue:self.serverHostname];
	} else {
		[self.messageLabel setStringValue:@"Введите учётные данные"];
	}

	NSMutableString *domainUser = [[[NSMutableString alloc] initWithString:@""] autorelease];
	if (self.domain != nil &&
	    [[self.domain stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
	        length] > 0) {
		[domainUser appendFormat:@"%@\\", self.domain];
	}
	if (self.username != nil) {
		[domainUser appendString:self.username];
	}
	[self.usernameText setStringValue:domainUser];

	if ([domainUser length] > 0) {
		[self.window makeFirstResponder:self.passwordText];
	}
}

- (IBAction)onOK:(NSObject *)sender
{
	char *submittedUser   = nullptr;
	char *submittedDomain = nullptr;

	if (freerdp_parse_username(
	        [self.usernameText.stringValue cStringUsingEncoding:NSUTF8StringEncoding],
	        &submittedUser, &submittedDomain)) {
		if (submittedUser)
			self.username = [NSString stringWithCString:submittedUser
			                                   encoding:NSUTF8StringEncoding];
		if (submittedDomain)
			self.domain = [NSString stringWithCString:submittedDomain
			                                 encoding:NSUTF8StringEncoding];
	} else {
		self.username = self.usernameText.stringValue;
	}

	self.password = self.passwordText.stringValue;
	free(submittedUser);
	free(submittedDomain);
	[NSApp stopModalWithCode:1];
}

- (IBAction)onCancel:(NSObject *)sender
{
	[NSApp stopModalWithCode:0];
}

- (BOOL)runModal:(NSWindow *)mainWindow
{
	[self windowDidLoad];
	[self.window center];
	[self.window setLevel:NSFloatingWindowLevel];
	[self.window makeKeyAndOrderFront:nil];
	[NSApp activateIgnoringOtherApps:YES];
	NSInteger code = [NSApp runModalForWindow:self.window];
	self.modalCode = (code == 1);
	[self.window orderOut:nil];
	return self.modalCode;
}

- (void)dealloc
{
	[serverHostname release];
	[username release];
	[password release];
	[domain release];
	[super dealloc];
}

@end
