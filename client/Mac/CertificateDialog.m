/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * MacFreeRDP
 *
 * Copyright 2018 Armin Novak <armin.novak@thincast.com>
 * Copyright 2018 Thicast Technologies GmbH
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

#import "CertificateDialog.h"
#import <freerdp/client/cmdline.h>
#import <CoreGraphics/CoreGraphics.h>

/* ──────────────────────────────────────────────────────────────────────────────
 *  Константы макета
 * ────────────────────────────────────────────────────────────────────────────*/

static const CGFloat kCertWindowWidth   = 520.0;
static const CGFloat kCertWindowHeight  = 370.0;
static const CGFloat kCertSidePadding   = 28.0;
static const CGFloat kCertIconSize      = 52.0;
static const CGFloat kCertCornerRadius  = 14.0;
static const CGFloat kCertRowHeight     = 36.0;
static const CGFloat kCertButtonHeight  = 32.0;

/* ──────────────────────────────────────────────────────────────────────────────
 *  CertificateDialog
 * ────────────────────────────────────────────────────────────────────────────*/

@interface CertificateDialog () <NSWindowDelegate>
@property int result;
/* Динамическая иконка щита */
@property (nonatomic, assign) NSImageView *iconView;
@end

@implementation CertificateDialog

@synthesize textCommonName;
@synthesize textFingerprint;
@synthesize textIssuer;
@synthesize textSubject;
@synthesize textMismatch;
@synthesize messageLabel;
@synthesize serverHostname;
@synthesize commonName;
@synthesize fingerprint;
@synthesize issuer;
@synthesize subject;
@synthesize hostMismatch;
@synthesize changed;
@synthesize result;

- (id)init
{
	NSRect frame = NSMakeRect(0, 0, kCertWindowWidth, kCertWindowHeight);
	NSWindowStyleMask styleMask = (NSWindowStyleMaskTitled       |
	                               NSWindowStyleMaskClosable     |
	                               NSWindowStyleMaskFullSizeContentView);
	NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
	                                            styleMask:styleMask
	                                              backing:NSBackingStoreBuffered
	                                                defer:NO];
	[win setTitle:@"Проверка сертификата"];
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

	/* ── Frosted glass фон ── */
	NSVisualEffectView *blur = [[NSVisualEffectView alloc] initWithFrame:contentView.bounds];
	blur.material     = NSVisualEffectMaterialHUDWindow;
	blur.blendingMode = NSVisualEffectBlendingModeBehindWindow;
	blur.state        = NSVisualEffectStateActive;
	blur.translatesAutoresizingMaskIntoConstraints = NO;
	[contentView addSubview:blur];
	[NSLayoutConstraint activateConstraints:@[
		[blur.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor],
		[blur.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor],
		[blur.topAnchor constraintEqualToAnchor:contentView.topAnchor],
		[blur.bottomAnchor constraintEqualToAnchor:contentView.bottomAnchor],
	]];

	/* ── Иконка щита (изменится при mismatch в windowDidLoad) ── */
	self.iconView = [self makeShieldIcon];

	/* ── Заголовок ── */
	self.messageLabel = [NSTextField labelWithString:@""];
	self.messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
	self.messageLabel.font      = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
	self.messageLabel.alignment = NSTextAlignmentCenter;

	/* ── Предупреждение о mismatch ── */
	self.textMismatch = [NSTextField labelWithString:@""];
	self.textMismatch.translatesAutoresizingMaskIntoConstraints = NO;
	self.textMismatch.font      = [NSFont systemFontOfSize:12];
	self.textMismatch.alignment = NSTextAlignmentCenter;
	self.textMismatch.textColor = [NSColor systemOrangeColor];
	self.textMismatch.lineBreakMode = NSLineBreakByWordWrapping;

	/* ── Разделитель ── */
	NSBox *sep = [[NSBox alloc] init];
	sep.boxType = NSBoxSeparator;
	sep.translatesAutoresizingMaskIntoConstraints = NO;

	/* ── Карточка с деталями сертификата ── */
	NSView *certCard = [self makeCertCard];

	/* ── Кнопки ── */
	NSButton *cancelBtn  = [self makeDestructiveButton:@"Отклонить"
	                                            action:@selector(onCancel:)];
	NSButton *tempBtn    = [self makeSecondaryButton:@"Временно"
	                                          action:@selector(onTemporary:)];
	NSButton *acceptBtn  = [self makeAccentButton:@"Принять"
	                                       action:@selector(onAccept:)];

	/* ── Главный стек ── */
	NSStackView *mainStack = [[NSStackView alloc] init];
	mainStack.translatesAutoresizingMaskIntoConstraints = NO;
	mainStack.orientation  = NSUserInterfaceLayoutOrientationVertical;
	mainStack.alignment    = NSLayoutAttributeCenterX;
	mainStack.distribution = NSStackViewDistributionFill;
	mainStack.spacing      = 0;

	[mainStack addArrangedSubview:self.iconView];
	[mainStack setCustomSpacing:10 afterView:self.iconView];
	[mainStack addArrangedSubview:self.messageLabel];
	[mainStack setCustomSpacing:6 afterView:self.messageLabel];
	[mainStack addArrangedSubview:self.textMismatch];
	[mainStack setCustomSpacing:14 afterView:self.textMismatch];
	[mainStack addArrangedSubview:sep];
	[mainStack setCustomSpacing:14 afterView:sep];
	[mainStack addArrangedSubview:certCard];

	[blur addSubview:mainStack];

	/* ── Ряд кнопок ── */
	NSStackView *btnRow = [[NSStackView alloc] init];
	btnRow.translatesAutoresizingMaskIntoConstraints = NO;
	btnRow.orientation  = NSUserInterfaceLayoutOrientationHorizontal;
	btnRow.alignment    = NSLayoutAttributeCenterY;
	btnRow.distribution = NSStackViewDistributionFill;
	btnRow.spacing      = 10;
	[btnRow addArrangedSubview:cancelBtn];
	[btnRow addArrangedSubview:tempBtn];
	[btnRow addArrangedSubview:acceptBtn];
	[blur addSubview:btnRow];

	/* ── Constraints ── */
	[NSLayoutConstraint activateConstraints:@[
		[mainStack.leadingAnchor constraintEqualToAnchor:blur.leadingAnchor constant:kCertSidePadding],
		[mainStack.trailingAnchor constraintEqualToAnchor:blur.trailingAnchor constant:-kCertSidePadding],
		[mainStack.topAnchor constraintEqualToAnchor:blur.topAnchor constant:28],

		[sep.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
		[certCard.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
		[self.messageLabel.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
		[self.textMismatch.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],

		[btnRow.trailingAnchor constraintEqualToAnchor:blur.trailingAnchor constant:-kCertSidePadding],
		[btnRow.bottomAnchor constraintEqualToAnchor:blur.bottomAnchor constant:-20],

		[cancelBtn.widthAnchor constraintEqualToConstant:105],
		[cancelBtn.heightAnchor constraintEqualToConstant:kCertButtonHeight],
		[tempBtn.widthAnchor constraintEqualToConstant:105],
		[tempBtn.heightAnchor constraintEqualToConstant:kCertButtonHeight],
		[acceptBtn.widthAnchor constraintEqualToConstant:105],
		[acceptBtn.heightAnchor constraintEqualToConstant:kCertButtonHeight],
	]];

	[sep release];
	[mainStack release];
	[btnRow release];
	[blur release];
}

/* Карточка деталей сертификата */
- (NSView *)makeCertCard
{
	NSView *card = [[NSView alloc] init];
	card.translatesAutoresizingMaskIntoConstraints = NO;
	card.wantsLayer              = YES;
	card.layer.cornerRadius      = kCertCornerRadius;
	card.layer.backgroundColor   = [NSColor.windowBackgroundColor
	                                 colorWithAlphaComponent:0.30].CGColor;
	card.layer.borderWidth       = 0.5;
	card.layer.borderColor       = [NSColor.separatorColor CGColor];

	NSStackView *rows = [[NSStackView alloc] init];
	rows.translatesAutoresizingMaskIntoConstraints = NO;
	rows.orientation  = NSUserInterfaceLayoutOrientationVertical;
	rows.alignment    = NSLayoutAttributeLeading;
	rows.distribution = NSStackViewDistributionFill;
	rows.spacing      = 0;

	/* Поля: (метка, поле-значение) */
	struct { NSString *label; NSTextField **field; } certFields[] = {
		{ @"Имя",        &textCommonName  },
		{ @"Субъект",    &textSubject     },
		{ @"Издатель",   &textIssuer      },
		{ @"Отпечаток",  &textFingerprint },
	};

	for (NSUInteger i = 0; i < 4; i++) {
		if (i > 0) {
			NSBox *innerSep = [[NSBox alloc] init];
			innerSep.boxType = NSBoxSeparator;
			[rows addArrangedSubview:innerSep];
			[innerSep.widthAnchor constraintEqualToAnchor:rows.widthAnchor].active = YES;
			[innerSep release];
		}
		NSView *row = [self makeCertRow:certFields[i].label fieldRef:certFields[i].field];
		[rows addArrangedSubview:row];
		[row.widthAnchor constraintEqualToAnchor:rows.widthAnchor].active = YES;
	}

	[card addSubview:rows];
	[NSLayoutConstraint activateConstraints:@[
		[rows.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
		[rows.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
		[rows.topAnchor constraintEqualToAnchor:card.topAnchor],
		[rows.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
	]];

	[rows release];
	return [card autorelease];
}

/* Один ряд сертификата: метка слева, значение справа */
- (NSView *)makeCertRow:(NSString *)labelText fieldRef:(NSTextField **)fieldRef
{
	NSView *row = [[NSView alloc] init];
	row.translatesAutoresizingMaskIntoConstraints = NO;

	NSTextField *lbl = [NSTextField labelWithString:labelText];
	lbl.translatesAutoresizingMaskIntoConstraints = NO;
	lbl.font      = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
	lbl.textColor = [NSColor secondaryLabelColor];
	lbl.alignment = NSTextAlignmentRight;
	[row addSubview:lbl];

	NSTextField *val = [NSTextField labelWithString:@"—"];
	val.translatesAutoresizingMaskIntoConstraints = NO;
	val.font              = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
	val.textColor         = [NSColor labelColor];
	val.lineBreakMode     = NSLineBreakByTruncatingMiddle;
	val.toolTip           = @"";
	[row addSubview:val];
	*fieldRef = val;

	[NSLayoutConstraint activateConstraints:@[
		[row.heightAnchor constraintEqualToConstant:kCertRowHeight],

		[lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:14],
		[lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
		[lbl.widthAnchor constraintEqualToConstant:72],

		[val.leadingAnchor constraintEqualToAnchor:lbl.trailingAnchor constant:10],
		[val.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14],
		[val.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
	]];

	return [row autorelease];
}

/* ── Фабрики иконок и кнопок ── */

- (NSImageView *)makeShieldIcon
{
	NSImageView *view = [[NSImageView alloc] init];
	view.translatesAutoresizingMaskIntoConstraints = NO;
	if (@available(macOS 11.0, *)) {
		NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration
		    configurationWithPointSize:kCertIconSize weight:NSFontWeightLight];
		view.image = [NSImage imageWithSystemSymbolName:@"checkmark.shield.fill"
		                       accessibilityDescription:nil];
		view.symbolConfiguration = cfg;
	}
	view.contentTintColor = [NSColor systemGreenColor];
	[NSLayoutConstraint activateConstraints:@[
		[view.widthAnchor constraintEqualToConstant:kCertIconSize],
		[view.heightAnchor constraintEqualToConstant:kCertIconSize],
	]];
	return [view autorelease];
}

- (void)updateShieldIconForMismatch:(BOOL)mismatch
{
	if (@available(macOS 11.0, *)) {
		NSString *symbol = mismatch ? @"exclamationmark.shield.fill" : @"checkmark.shield.fill";
		self.iconView.image = [NSImage imageWithSystemSymbolName:symbol
		                                  accessibilityDescription:nil];
		self.iconView.contentTintColor = mismatch
		    ? [NSColor systemOrangeColor]
		    : [NSColor systemGreenColor];
	}
}

- (NSButton *)makeDestructiveButton:(NSString *)title action:(SEL)action
{
	NSButton *btn = [[NSButton alloc] init];
	btn.translatesAutoresizingMaskIntoConstraints = NO;
	[btn setTitle:title];
	[btn setBezelStyle:NSBezelStyleRounded];
	[btn setTarget:self];
	[btn setAction:action];
	[btn setKeyEquivalent:@"\e"];
	return [btn autorelease];
}

- (NSButton *)makeSecondaryButton:(NSString *)title action:(SEL)action
{
	NSButton *btn = [[NSButton alloc] init];
	btn.translatesAutoresizingMaskIntoConstraints = NO;
	[btn setTitle:title];
	[btn setBezelStyle:NSBezelStyleRounded];
	[btn setTarget:self];
	[btn setAction:action];
	return [btn autorelease];
}

- (NSButton *)makeAccentButton:(NSString *)title action:(SEL)action
{
	NSButton *btn = [[NSButton alloc] init];
	btn.translatesAutoresizingMaskIntoConstraints = NO;
	[btn setTitle:title];
	[btn setBezelStyle:NSBezelStyleRounded];
	[btn setTarget:self];
	[btn setAction:action];
	[btn setKeyEquivalent:@"\r"];
	[btn setButtonType:NSButtonTypeMomentaryPushIn];
	return [btn autorelease];
}

/* ──────────────────────────────────────────────────────────────────────────────
 *  Загрузка данных
 * ────────────────────────────────────────────────────────────────────────────*/

- (BOOL)windowShouldClose:(NSWindow *)sender
{
	[NSApp stopModalWithCode:0];
	return YES;
}

- (void)windowDidLoad
{
	[super windowDidLoad];

	if (self.serverHostname)
		[self.window setTitle:self.serverHostname];

	NSString *serverName = self.serverHostname ? self.serverHostname : @"сервера";
	if (self.changed) {
		[self.messageLabel setStringValue:
		    [NSString stringWithFormat:@"Изменён сертификат %@", serverName]];
	} else {
		[self.messageLabel setStringValue:
		    [NSString stringWithFormat:@"Сертификат %@", serverName]];
	}

	if (!self.hostMismatch) {
		[self.textMismatch setStringValue:@"Имя сервера совпадает с сертификатом."];
		self.textMismatch.textColor = [NSColor secondaryLabelColor];
	} else {
		[self.textMismatch setStringValue:@"⚠️  Имя сервера не совпадает с сертификатом!"];
		self.textMismatch.textColor = [NSColor systemOrangeColor];
	}
	[self updateShieldIconForMismatch:self.hostMismatch];

	/* Заполнение значений; обновляем toolTip для длинных строк */
	NSString *cnVal   = self.commonName  ? self.commonName  : @"—";
	NSString *subVal  = self.subject     ? self.subject     : @"—";
	NSString *issVal  = self.issuer      ? self.issuer      : @"—";
	NSString *fpVal   = self.fingerprint ? self.fingerprint : @"—";

	[self.textCommonName  setStringValue:cnVal];
	[self.textSubject     setStringValue:subVal];
	[self.textIssuer      setStringValue:issVal];
	[self.textFingerprint setStringValue:fpVal];

	self.textCommonName.toolTip  = cnVal;
	self.textSubject.toolTip     = subVal;
	self.textIssuer.toolTip      = issVal;
	self.textFingerprint.toolTip = fpVal;
}

- (IBAction)onAccept:(NSObject *)sender
{
	[NSApp stopModalWithCode:1];
}

- (IBAction)onTemporary:(NSObject *)sender
{
	[NSApp stopModalWithCode:2];
}

- (IBAction)onCancel:(NSObject *)sender
{
	[NSApp stopModalWithCode:0];
}

- (int)runModal:(NSWindow *)mainWindow
{
	[self windowDidLoad];
	[self.window center];
	[self.window setLevel:NSFloatingWindowLevel];
	[self.window makeKeyAndOrderFront:nil];
	[NSApp activateIgnoringOtherApps:YES];
	NSInteger code = [NSApp runModalForWindow:self.window];
	self.result    = (code > 0) ? (int)code : 0;
	[self.window orderOut:nil];
	return self.result;
}

- (void)dealloc
{
	[serverHostname release];
	[commonName release];
	[fingerprint release];
	[issuer release];
	[subject release];
	[super dealloc];
}

@end
