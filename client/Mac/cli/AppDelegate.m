//
//  AppDelegate.m
//  MacClient2
//
//  Created by Benoît et Kathy on 2013-05-08.
//
//

#import "AppDelegate.h"
#import "MacRDPUpdater.h"
#import <mfreerdp.h>
#import <mf_client.h>
#import <MRDPView.h>

#import <winpr/assert.h>
#import <freerdp/client/cmdline.h>
#import <freerdp/channels/rdpsnd.h>
#import <freerdp/channels/rdpgfx.h>
#import <freerdp/settings_types.h>
#import <freerdp/error.h>
#import "ConnectionDialog.h"
#import "KeychainStore.h"
#import "MacRDPThumbnailStore.h"

static AppDelegate *_singleDelegate = nil;
void AppDelegate_ConnectionResultEventHandler(void *context, const ConnectionResultEventArgs *e);
void AppDelegate_ErrorInfoEventHandler(void *ctx, const ErrorInfoEventArgs *e);
void AppDelegate_EmbedWindowEventHandler(void *context, const EmbedWindowEventArgs *e);
void AppDelegate_ResizeWindowEventHandler(void *context, const ResizeWindowEventArgs *e);
void mac_set_view_size(rdpContext *context, MRDPView *view);
static void mac_set_view_size_for_dimensions(MRDPView *view, UINT32 desktopWidth,
                                             UINT32 desktopHeight, BOOL keepFullScreen);

@interface AppDelegate ()
- (void)layoutEmbeddedView;
- (void)presentConnectionDialog;
- (BOOL)launchSessionProcessWithOptions:(NSDictionary *)options;
- (void)newConnection:(id)sender;
- (void)applyOptionsAndStartSession:(NSDictionary *)options;
- (void)finishSessionWithError;
- (void)resetSessionContext;
- (void)resetSessionContextForRetry;
@property(nonatomic, assign) BOOL isFromCommandLine;
/* Child process that hosts exactly one session (started by the launcher). */
@property(nonatomic, assign) BOOL isSessionChild;
@property(nonatomic, assign) NSUInteger childSessionCount;
@property(nonatomic, assign, getter=isShuttingDown) BOOL shuttingDown;
@property(nonatomic, assign, getter=isSessionActive) BOOL sessionActive;
@property(nonatomic, assign, getter=isErrorPresented) BOOL errorPresented;
@property(nonatomic, assign) BOOL contextReleaseInProgress;
@property(nonatomic, retain) NSDictionary *lastConnectionOptions;
/* Profile of the running session: keys the session thumbnail and the
 * password typed into the RDP credential dialog. */
@property(nonatomic, copy) NSString *sessionProfileIdentifier;
@property(nonatomic, retain) NSTimer *thumbnailTimer;
@end

static NSString *AppDelegateStringFromUTF8(const char *value)
{
	if (!value || value[0] == '\0')
		return nil;
	return [NSString stringWithUTF8String:value];
}

static void AppDelegateApplyCredentials(rdpSettings *settings, NSString *username, NSString *password,
                                        NSString *domain)
{
	char *parsedUsername = NULL;
	char *parsedDomain = NULL;
	const char *rawUsername = [username UTF8String];
	BOOL parsed = rawUsername && freerdp_parse_username(rawUsername, &parsedUsername, &parsedDomain);
	NSString *normalizedUsername = parsed ? AppDelegateStringFromUTF8(parsedUsername) : username;
	NSString *normalizedDomain = ([domain length] > 0) ? domain :
	    (parsed ? AppDelegateStringFromUTF8(parsedDomain) : nil);

	if ([normalizedUsername length] > 0)
		(void)freerdp_settings_set_string(settings, FreeRDP_Username, [normalizedUsername UTF8String]);
	if (password && [password length] > 0)
		(void)freerdp_settings_set_string(settings, FreeRDP_Password, [password UTF8String]);
	if ([normalizedDomain length] > 0)
		(void)freerdp_settings_set_string(settings, FreeRDP_Domain, [normalizedDomain UTF8String]);

	free(parsedUsername);
	free(parsedDomain);
}

static void AppDelegateApplyPerformanceSettings(rdpSettings *settings, BOOL graphicsPipeline,
                                                BOOL networkAutoDetect, BOOL lowBandwidth,
                                                BOOL turboPreset)
{
	/* Auto-detection must win over the legacy "weak channel" checkbox. The
	 * previous order forced Turbo profiles (which enable both flags) into the
	 * MODEM connection type, even on a fast LAN. */
	const UINT32 connectionType = networkAutoDetect ? CONNECTION_TYPE_AUTODETECT :
	    (lowBandwidth ? CONNECTION_TYPE_MODEM : CONNECTION_TYPE_LAN);
	(void)freerdp_set_connection_type(settings, connectionType);

	/* libfreerdp не реализует UDP-транспорт и всегда отвечает серверу E_ABORT,
	 * а SSL VPN пропускает только TCP. Не объявляем multitransport, чтобы сервер
	 * не тратил обмен на заведомо неудачное согласование UDP. */
	(void)freerdp_settings_set_bool(settings, FreeRDP_SupportMultitransport, FALSE);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_MultitransportFlags, 0);
	/* Флаг оставляем включённым всегда: Windows-серверы шлют RTT-запросы
	 * независимо от выбранного типа соединения, а при выключенном флаге
	 * FreeRDP считает это ошибкой протокола и рвёт сеанс ("Качество"). */
	(void)freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, TRUE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_FastPathInput, TRUE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_FastPathOutput, TRUE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_AutoReconnectionEnabled, TRUE);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_AutoReconnectMaxRetries, 20);
	(void)freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, TRUE);
	/* This FreeRDP branch uses SoftwareGdi as the H.264 decoder acceleration
	 * switch inside the RDPGFX glue. Keep it synchronized with the app-level
	 * hardware toggle instead of relying on the global default. */
	(void)freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, graphicsPipeline);
	(void)freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, graphicsPipeline);
	(void)freerdp_settings_set_bool(settings, FreeRDP_GfxH264, graphicsPipeline);
	(void)freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, FALSE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, FALSE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, graphicsPipeline);
	(void)freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, graphicsPipeline);
	(void)freerdp_settings_set_bool(settings, FreeRDP_GfxPlanar, graphicsPipeline);
	/* Малый кэш RDPGFX обязателен: с полным кэшем часть серверов сбрасывает
	 * TCP-соединение через несколько секунд после открытия канала графики. */
	(void)freerdp_settings_set_bool(settings, FreeRDP_GfxSmallCache, graphicsPipeline);
	(void)freerdp_settings_set_bool(settings, FreeRDP_GfxThinClient, !graphicsPipeline);
	(void)freerdp_settings_set_bool(settings, FreeRDP_SurfaceFrameMarkerEnabled, graphicsPipeline);
	/* Match the proven low-latency RDP profile used by Jump Desktop on the
	 * reference server: a 16-bit session, in-memory bitmap caching and no
	 * persistent cache I/O on the interactive path. FreeRDP still renders into
	 * the native 32-bit Mac framebuffer after decoding the server updates. */
	const BOOL lowLatency = turboPreset || lowBandwidth;
	(void)freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, lowLatency ? 16 : 32);
	(void)freerdp_settings_set_bool(settings, FreeRDP_BitmapCacheEnabled, TRUE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_BitmapCacheV3Enabled, TRUE);
	(void)freerdp_settings_set_bool(settings, FreeRDP_BitmapCachePersistEnabled, FALSE);
}

static NSString *AppDelegateReadableConnectionReason(UINT32 lastError, UINT32 errorInfoCode,
                                                      NSString *reportedMessage)
{
	switch (lastError)
	{
		case FREERDP_ERROR_DNS_ERROR:
		case FREERDP_ERROR_DNS_NAME_NOT_FOUND:
			return @"Не удалось найти сервер по указанному имени. Проверьте адрес и подключение к сети.";
		case FREERDP_ERROR_CONNECT_FAILED:
		case FREERDP_ERROR_CONNECT_TRANSPORT_FAILED:
		case FREERDP_ERROR_MCS_CONNECT_INITIAL_ERROR:
			return @"Сервер не ответил на RDP-подключение. Проверьте VPN, адрес и доступность TCP-порта 3389.";
		case FREERDP_ERROR_TLS_CONNECT_FAILED:
			return @"Не удалось установить защищённое соединение RDP. Проверьте сертификат и настройки шлюза.";
		case FREERDP_ERROR_AUTHENTICATION_FAILED:
		case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
		case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
			return @"Сервер отклонил вход. Проверьте имя пользователя, домен и пароль.";
		case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS:
			return @"Для входа не хватает учётных данных. Укажите пароль и повторите попытку.";
		case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED:
			return @"Учётная запись отключена на сервере.";
		case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
			return @"Учётная запись заблокирована на сервере.";
		case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
		case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
			return @"Срок действия пароля истёк или сервер требует его сменить.";
		case FREERDP_ERROR_SERVER_DENIED_CONNECTION:
			return @"Сервер отклонил подключение. Проверьте разрешения пользователя на удалённый рабочий стол.";
		case FREERDP_ERROR_INSUFFICIENT_PRIVILEGES:
			return @"У пользователя нет прав для подключения к удалённому рабочему столу.";
		case FREERDP_ERROR_SERVER_FRESH_CREDENTIALS_REQUIRED:
			return @"Сервер требует повторно ввести учётные данные.";
		case FREERDP_ERROR_RPC_INITIATED_LOGOFF:
			return @"Сеанс был завершён сервером: пользователь вышел из системы.";
		case FREERDP_ERROR_DISCONNECTED_BY_OTHER_CONNECTION:
			return @"Сеанс завершён другим подключением к этому пользователю.";
		case FREERDP_ERROR_IDLE_TIMEOUT:
			return @"Сеанс завершён сервером из-за простоя.";
		case FREERDP_ERROR_LOGON_TIMEOUT:
			return @"Сервер не завершил вход вовремя.";
		default:
			break;
	}

	switch (errorInfoCode)
	{
		case ERRINFO_RPC_INITIATED_LOGOFF:
			return @"Сеанс был завершён сервером: пользователь вышел из системы.";
		case ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION:
			return @"Сеанс завершён другим подключением к этому пользователю.";
		case ERRINFO_SERVER_DENIED_CONNECTION:
			return @"Сервер отклонил подключение. Проверьте разрешения пользователя на удалённый рабочий стол.";
		case ERRINFO_SERVER_INSUFFICIENT_PRIVILEGES:
			return @"У пользователя нет прав для подключения к удалённому рабочему столу.";
		case ERRINFO_LOGON_TIMEOUT:
			return @"Сервер не завершил вход вовремя.";
		default:
			break;
	}

	if ([reportedMessage isKindOfClass:[NSString class]] && [reportedMessage length] > 0)
		return reportedMessage;
	return @"Не удалось установить RDP-соединение. Проверьте адрес, сеть и учётные данные.";
}

static NSString *AppDelegateConnectionDiagnostic(rdpContext *context, NSString *reportedMessage,
                                                  UINT32 errorInfoCode)
{
	UINT32 lastError = context ? freerdp_get_last_error(context) : FREERDP_ERROR_NONE;
	NSString *reason = AppDelegateReadableConnectionReason(lastError, errorInfoCode, reportedMessage);
	NSMutableArray *lines = [NSMutableArray arrayWithObject:reason];

	if (context && context->settings)
	{
		const char *rawHost = freerdp_settings_get_string(context->settings, FreeRDP_ServerHostname);
		UINT32 port = freerdp_settings_get_uint32(context->settings, FreeRDP_ServerPort);
		NSString *host = AppDelegateStringFromUTF8(rawHost);
		if ([host length] > 0)
			[lines addObject:[NSString stringWithFormat:@"Сервер: %@:%u", host, port > 0 ? port : 3389]];
	}

	if (lastError != FREERDP_ERROR_NONE && lastError != FREERDP_ERROR_SUCCESS)
	{
		const char *name = freerdp_get_last_error_name(lastError);
		const char *detail = freerdp_get_last_error_string(lastError);
		NSString *errorName = AppDelegateStringFromUTF8(name);
		NSString *errorDetail = AppDelegateStringFromUTF8(detail);
		if ([errorName length] > 0)
			[lines addObject:[NSString stringWithFormat:@"Код FreeRDP: %@ (0x%08X)", errorName, lastError]];
		else
			[lines addObject:[NSString stringWithFormat:@"Код FreeRDP: 0x%08X", lastError]];
		if ([errorDetail length] > 0 && ![errorDetail isEqualToString:reason])
			[lines addObject:[NSString stringWithFormat:@"Детали: %@", errorDetail]];
	}

	if (errorInfoCode != ERRINFO_NONE)
	{
		const char *name = freerdp_get_error_info_name(errorInfoCode);
		const char *detail = freerdp_get_error_info_string(errorInfoCode);
		NSString *errorName = AppDelegateStringFromUTF8(name);
		NSString *errorDetail = AppDelegateStringFromUTF8(detail);
		if ([errorName length] > 0)
			[lines addObject:[NSString stringWithFormat:@"Состояние сервера: %@ (0x%08X)", errorName, errorInfoCode]];
		else
			[lines addObject:[NSString stringWithFormat:@"Состояние сервера: 0x%08X", errorInfoCode]];
		if ([errorDetail length] > 0 && ![errorDetail isEqualToString:reason])
			[lines addObject:[NSString stringWithFormat:@"Сообщение сервера: %@", errorDetail]];
	}

	return [lines componentsJoinedByString:@"\n"];
}

static BOOL AppDelegateParseServerAddress(NSString *address, NSString **host, UINT32 *port)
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
		*port = (UINT32)parsedPort;
	}
	else
		*port = 3389;

	if ([parsedHost length] == 0)
		return NO;

	*host = parsedHost;
	return YES;
}

@implementation AppDelegate

- (void)dealloc
{
	[mrdpView release];
	[commandLineArguments release];
	[_lastConnectionOptions release];
	[_thumbnailTimer invalidate];
	[_thumbnailTimer release];
	[_sessionProfileIdentifier release];
	[super dealloc];
}

@synthesize window = window;

@synthesize context = context;

@synthesize mrdpView = mrdpView;

@synthesize commandLineArguments = commandLineArguments;

- (void)startRdpSession
{
	self.shuttingDown = NO;
	self.sessionActive = NO;
	self.errorPresented = NO;
	self.contextReleaseInProgress = NO;

	NSScreen *screen = [[NSScreen screens] objectAtIndex:0];
	NSRect screenFrame = [screen frame];
	mfContext *mfc = (mfContext *)context;
	rdpSettings *settings = context->settings;

	WINPR_ASSERT(mfc);
	WINPR_ASSERT(settings);

	UINT32 width = 0;
	UINT32 height = 0;

	if (freerdp_settings_get_bool(settings, FreeRDP_Fullscreen))
	{
		width = ((UINT32)screenFrame.size.width) & ~1;
		height = (UINT32)screenFrame.size.height;
	}
	else
	{
		width = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
		height = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);
		if (width == 0)
			width = 1440;
		if (height == 0)
			height = 900;
		width &= ~1;
	}

	(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, width);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, height);

	NSString *winTitle;
	const char *WindowTitle = freerdp_settings_get_string(settings, FreeRDP_WindowTitle);

	if (WindowTitle && WindowTitle[0])
	{
		winTitle = [[NSString alloc]
		    initWithFormat:@"%@", [NSString stringWithCString:WindowTitle
		                                             encoding:NSUTF8StringEncoding]];
	}
	else
	{
		const char *name = freerdp_settings_get_string(settings, FreeRDP_ServerHostname);
		const UINT32 port = freerdp_settings_get_uint32(settings, FreeRDP_ServerPort);
		winTitle = [[NSString alloc]
		    initWithFormat:@"%@:%u",
		                   [NSString stringWithCString:name ? name : "MacRDP" encoding:NSUTF8StringEncoding],
		                   port];
	}

	NSRect contentRect = NSMakeRect(0, 0, width, height);
	NSWindowStyleMask style = NSWindowStyleMaskTitled |
	                          NSWindowStyleMaskClosable |
	                          NSWindowStyleMaskMiniaturizable |
	                          NSWindowStyleMaskResizable;
	self.window = [[NSWindow alloc] initWithContentRect:contentRect
	                                          styleMask:style
	                                            backing:NSBackingStoreBuffered
	                                              defer:NO];
	[self.window setTitle:winTitle];
	[self.window setAcceptsMouseMovedEvents:YES];
	[self.window center];
	[self.window setCollectionBehavior:NSWindowCollectionBehaviorFullScreenPrimary];
	[self.window setContentMinSize:NSMakeSize(640, 480)];
	[self.window setDelegate:self];
	[winTitle release];

	if (PubSub_SubscribeConnectionResult(context->pubSub, AppDelegate_ConnectionResultEventHandler) < 0 ||
	    PubSub_SubscribeErrorInfo(context->pubSub, AppDelegate_ErrorInfoEventHandler) < 0 ||
	    PubSub_SubscribeEmbedWindow(context->pubSub, AppDelegate_EmbedWindowEventHandler) < 0 ||
	    PubSub_SubscribeResizeWindow(context->pubSub, AppDelegate_ResizeWindowEventHandler) < 0)
	{
		[self rdpConnectError:@"Не удалось зарегистрировать обработчики RDP-сессии"];
		return;
	}

	if (freerdp_settings_get_bool(settings, FreeRDP_SupportDisplayControl))
	{
		const char *const dispChannel[] = { DISP_CHANNEL_NAME };
		(void)freerdp_client_add_dynamic_channel(settings, 1, dispChannel);
	}
	if (freerdp_settings_get_bool(settings, FreeRDP_RedirectClipboard))
	{
		const char *const cliprdrChannel[] = { CLIPRDR_SVC_CHANNEL_NAME };
		(void)freerdp_client_add_static_channel(settings, 1, cliprdrChannel);
	}
	if (freerdp_settings_get_bool(settings, FreeRDP_AudioPlayback))
	{
		const char *const rdpsndChannel[] = { RDPSND_CHANNEL_NAME };
		(void)freerdp_client_add_static_channel(settings, 1, rdpsndChannel);
	}
	if (freerdp_settings_get_bool(settings, FreeRDP_SupportGraphicsPipeline))
	{
		const char *const rdpgfxChannel[] = { RDPGFX_CHANNEL_NAME };
		(void)freerdp_client_add_dynamic_channel(settings, 1, rdpgfxChannel);
	}

	if (freerdp_client_start(context) != 0)
		[self rdpConnectError:@"Не удалось запустить RDP-сессию"];
	else if (mfc->view)
	{
		MRDPView *view = (MRDPView *)mfc->view;
		if (!self.mrdpView)
			self.mrdpView = view;

		/* Transfer the initial retain from the generic client launcher to the
		 * AppDelegate. The context keeps a non-owning pointer for callbacks, so
		 * shutdown never has to message a view it does not own. */
		if (mfc->view_ownership)
		{
			mfc->view_ownership = FALSE;
			[view release];
		}
	}
}

- (void)windowDidResize:(NSNotification *)notification
{
	[self layoutEmbeddedView];
	[self scheduleDisplayResize];
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification
{
	[self layoutEmbeddedView];
	[self applyDisplayResize];
}

- (void)windowDidExitFullScreen:(NSNotification *)notification
{
	[self layoutEmbeddedView];
	[self applyDisplayResize];
}

- (void)layoutEmbeddedView
{
	if (!self.window || !self.mrdpView)
		return;

	NSView *contentView = [self.window contentView];
	[self.mrdpView setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
	[self.mrdpView setFrame:[contentView bounds]];
	[self.mrdpView setNeedsDisplay:YES];
}

- (void)scheduleDisplayResize
{
	[NSObject cancelPreviousPerformRequestsWithTarget:self
	                                         selector:@selector(applyDisplayResize)
	                                           object:nil];
	[self performSelector:@selector(applyDisplayResize) withObject:nil afterDelay:0.3];
}

- (void)applyDisplayResize
{
	if (!self.window || !self.context)
		return;

	[self layoutEmbeddedView];

	mfContext *mfc = (mfContext *)self.context;
	if (!mfc || !mfc->view)
		return;

	NSSize size = [[self.window contentView] bounds].size;
	/* Display Control dimensions are RDP logical pixels. The desktop/device
	 * scale factors carry Retina density separately; multiplying by the native
	 * backing scale here makes the server render a desktop twice as large. */
	int width = (int)size.width;
	int height = (int)size.height;

	if (width < 320 || height < 240)
		return;

	mac_disp_send_resize(mfc, width, height);
}

- (void)applicationDidFinishLaunching:(NSNotification *)aNotification
{
	int status;
	mfContext *mfc;
	_singleDelegate = self;
	[self CreateContext];
	if ([commandLineArguments containsObject:@"--macrdp-session"])
	{
		NSData *input = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
		id parsed = [input length] ? [NSJSONSerialization JSONObjectWithData:input options:0 error:nil] : nil;
		if (![parsed isKindOfClass:[NSDictionary class]])
		{
			[NSApp terminate:nil];
			return;
		}
		self.isSessionChild = YES;
		self.isFromCommandLine = YES;
		[self applyOptionsAndStartSession:parsed];
		return;
	}
	status = [self ParseCommandLineArguments];
	mfc = (mfContext *)context;
	WINPR_ASSERT(mfc);

	const char *hostname = freerdp_settings_get_string(context->settings, FreeRDP_ServerHostname);

	if (status == 0 && hostname && hostname[0] != '\0')
	{
		self.isFromCommandLine = YES;
		[self startRdpSession];
	}
	else
	{
		self.isFromCommandLine = NO;
		[self presentConnectionDialog];
		[MacRDPUpdater checkAutomatically];
	}
}

- (void)checkForUpdates:(id)sender
{
	[MacRDPUpdater checkInteractively];
}

- (void)presentConnectionDialog
{
	if (self.isSessionChild)
	{
		[NSApp terminate:nil];
		return;
	}
	self.sessionActive = NO;
	self.errorPresented = NO;

	[ConnectionDialog showWithCompletionHandler:^(BOOL connected, NSDictionary *options) {
		if (!connected || ![options isKindOfClass:[NSDictionary class]])
		{
			if (!self.sessionActive && !self.isFromCommandLine && self.childSessionCount == 0)
				[NSApp terminate:self];
			return;
		}
		NSString *server = options[@"server"];
		if ([server length] == 0)
		{
			[self presentConnectionDialog];
			return;
		}

		/* Each connection runs in its own process so several desktops can be
		 * open at once while this window keeps the profile list. */
		if ([self launchSessionProcessWithOptions:options])
		{
			[self presentConnectionDialog];
			return;
		}
		[self applyOptionsAndStartSession:options];
	}];
}

- (BOOL)launchSessionProcessWithOptions:(NSDictionary *)options
{
	if (![NSJSONSerialization isValidJSONObject:options])
		return NO;
	NSData *payload = [NSJSONSerialization dataWithJSONObject:options options:0 error:nil];
	NSString *exe = [[NSBundle mainBundle] executablePath];
	if (!payload || !exe)
		return NO;

	NSTask *task = [[[NSTask alloc] init] autorelease];
	NSPipe *pipe = [NSPipe pipe];
	[task setExecutableURL:[NSURL fileURLWithPath:exe]];
	[task setArguments:@[ @"--macrdp-session" ]];
	[task setStandardInput:pipe];
	AppDelegate *owner = self;
	[task setTerminationHandler:^(NSTask *finished) {
		(void)finished;
		dispatch_async(dispatch_get_main_queue(), ^{
			if (owner.childSessionCount > 0)
				owner.childSessionCount -= 1;
		});
	}];
	NSError *error = nil;
	if (![task launchAndReturnError:&error])
		return NO;
	self.childSessionCount += 1;
	/* Password travels over the pipe, never through argv. */
	NSFileHandle *writer = [pipe fileHandleForWriting];
	@try
	{
		[writer writeData:payload];
	}
	@catch (NSException *e)
	{
	}
	[writer closeFile];
	return YES;
}

- (void)newConnection:(id)sender
{
	(void)sender;
	if (self.isSessionChild || self.isFromCommandLine)
	{
		/* Open another launcher window in a fresh process. */
		NSString *exe = [[NSBundle mainBundle] executablePath];
		if (!exe)
			return;
		NSTask *task = [[[NSTask alloc] init] autorelease];
		[task setExecutableURL:[NSURL fileURLWithPath:exe]];
		[task setArguments:@[]];
		[task launchAndReturnError:nil];
		return;
	}
	[self presentConnectionDialog];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag
{
	(void)sender;
	if (!self.isSessionChild && !self.isFromCommandLine && !self.sessionActive && !flag)
		[self presentConnectionDialog];
	return YES;
}

- (NSMenu *)applicationDockMenu:(NSApplication *)sender
{
	(void)sender;
	NSMenu *menu = [[[NSMenu alloc] init] autorelease];
	NSMenuItem *item = [[[NSMenuItem alloc] initWithTitle:@"Новое подключение"
	                                               action:@selector(newConnection:)
	                                        keyEquivalent:@""] autorelease];
	[item setTarget:self];
	[menu addItem:item];
	return menu;
}

- (void)applyOptionsAndStartSession:(NSDictionary *)options
{
	NSString *server = options[@"server"];
	NSString *username = options[@"username"];
	NSString *password = options[@"password"];
	NSString *domain = options[@"domain"];
	BOOL fullscreen = [options[@"fullscreen"] boolValue];
	BOOL retina = [options[@"retina"] boolValue];
	BOOL sound = [options[@"sound"] boolValue];
	BOOL clipboard = [options[@"clipboard"] boolValue];
	BOOL smoothGfx = [options[@"hardware"] boolValue];
	BOOL smartSizing = [options[@"smartSizing"] boolValue];
	BOOL dynamicResolution = [options[@"dynamicResolution"] boolValue];
	BOOL networkAutoDetect = [options[@"networkAutoDetect"] boolValue];
	BOOL lowBandwidth = [options[@"lowBandwidth"] boolValue];
	BOOL turboPreset = [options[@"qualityPreset"] isEqualToString:@"speed"];
	BOOL disableWallpaper = [options[@"disableWallpaper"] boolValue];
	BOOL disableAnimations = [options[@"disableAnimations"] boolValue];

	NSString *host = nil;
	UINT32 port = 3389;
	if (!AppDelegateParseServerAddress(server, &host, &port))
	{
		NSAlert *alert = [[[NSAlert alloc] init] autorelease];
		[alert setMessageText:@"Неверный адрес сервера"];
		[alert setInformativeText:@"Используйте имя/IP, host:port или IPv6 в формате [адрес]:port."];
		[alert runModal];
		[self presentConnectionDialog];
		return;
	}

	/* Keep the last profile only for an in-memory retry after a failed session.
	 * It is cleared as soon as the user returns to the profile list and is never
	 * written to defaults or logs. */
	self.lastConnectionOptions = options;
	NSString *profileIdentifier = options[@"profileId"];
	self.sessionProfileIdentifier = [profileIdentifier isKindOfClass:[NSString class]] ? profileIdentifier : nil;

	rdpSettings *settings = self.context->settings;
	(void)freerdp_settings_set_string(settings, FreeRDP_ServerHostname, [host UTF8String]);
	(void)freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, port);

	AppDelegateApplyCredentials(settings, username, password, domain);

	(void)freerdp_settings_set_bool(settings, FreeRDP_Fullscreen, fullscreen);

	(void)freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, clipboard);
	(void)freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl, dynamicResolution);
	(void)freerdp_settings_set_bool(settings, FreeRDP_DynamicResolutionUpdate, dynamicResolution);
	(void)freerdp_settings_set_bool(settings, FreeRDP_SmartSizing, smartSizing);

	NSString *resolution = options[@"resolution"];
	if (!fullscreen && [resolution isKindOfClass:[NSString class]] && [resolution rangeOfString:@"x"].location != NSNotFound)
	{
		NSArray *components = [resolution componentsSeparatedByString:@"x"];
		if ([components count] == 2)
		{
			NSInteger width = [components[0] integerValue];
			NSInteger height = [components[1] integerValue];
			if (width >= 640 && height >= 480)
			{
				(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, (UINT32)width);
				(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, (UINT32)height);
			}
		}
	}

	AppDelegateApplyPerformanceSettings(settings, smoothGfx, networkAutoDetect, lowBandwidth, turboPreset);
	const BOOL lowLatency = turboPreset || lowBandwidth;
	(void)freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, !lowLatency);
	(void)freerdp_settings_set_bool(settings, FreeRDP_AllowDesktopComposition, !disableAnimations);
	(void)freerdp_settings_set_bool(settings, FreeRDP_DisableFullWindowDrag, lowLatency || disableAnimations);
	(void)freerdp_settings_set_bool(settings, FreeRDP_DisableMenuAnims, lowLatency || disableAnimations);
	(void)freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, lowLatency || disableWallpaper);
	(void)freerdp_settings_set_bool(settings, FreeRDP_DisableThemes, lowLatency || disableAnimations);

	if (retina)
	{
		(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, 200);
		(void)freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, 200);
	}
	else
	{
		(void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, 100);
		(void)freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, 100);
	}

	(void)freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, sound);

	[self startRdpSession];
}

- (void)applicationWillBecomeActive:(NSNotification *)notification
{
	[mrdpView resume];
}

- (void)applicationWillResignActive:(NSNotification *)notification
{
	[mrdpView pause];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender
{
	(void)sender;
	self.shuttingDown = YES;

	if (context)
	{
		mfContext *mfc = (mfContext *)context;
		(void)freerdp_abort_connect_context(context);
		if (mfc && mfc->stopEvent)
			(void)SetEvent(mfc->stopEvent);
	}

	return NSTerminateNow;
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
	static BOOL terminating = NO;
	if (terminating)
		return;
	terminating = YES;
	self.shuttingDown = YES;
	[self ReleaseContext];
	/* Keep the delegate published until the client thread has been joined.
	 * ReleaseContext detaches the context first, so late callbacks are ignored
	 * while the worker still has a chance to finish cleanly. */
	_singleDelegate = nil;
}

- (void)windowWillClose:(NSNotification *)notification
{
	if (notification.object == self.window)
	{
		self.window = nil;
		if (self.shuttingDown || self.contextReleaseInProgress)
			return;
		if (self.isFromCommandLine)
		{
			[NSApp terminate:nil];
		}
		else
		{
			[self finishSessionWithError];
		}
	}
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender
{
	return NO;
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)app
{
	return YES;
}

- (int)ParseCommandLineArguments
{
	int i = 0;
	NSArray *args = self.commandLineArguments;
	if (!args)
		args = [[NSProcessInfo processInfo] arguments];
	WINPR_ASSERT(args);

	context->argc = WINPR_ASSERTING_INT_CAST(int, [args count]);
	context->argv = calloc(sizeof(char *), context->argc);

	for (NSString *str in args)
	{
		/* filter out some arguments added by XCode */
		if ([str isEqualToString:@"YES"])
			continue;

		if ([str isEqualToString:@"-NSDocumentRevisionsDebugMode"])
			continue;

		const size_t length = ([str lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + 1);
		if (length == 0)
			continue;
		char *cptr = (char *)malloc(length);
		if (!cptr)
			continue;
		(void)sprintf_s(cptr, length, "%s", [str UTF8String]);
		context->argv[i++] = cptr;
	}

	context->argc = i;
	const int status = freerdp_client_settings_parse_command_line(context->settings, context->argc,
	                                                              context->argv, FALSE);
	(void)freerdp_client_settings_command_line_status_print(context->settings, status, context->argc,
	                                                       context->argv);
	self.commandLineArguments = nil;
	return status;
}

- (void)CreateContext
{
	RDP_CLIENT_ENTRY_POINTS clientEntryPoints = WINPR_C_ARRAY_INIT;

	clientEntryPoints.Size = sizeof(RDP_CLIENT_ENTRY_POINTS);
	clientEntryPoints.Version = RDP_CLIENT_INTERFACE_VERSION;
	RdpClientEntry(&clientEntryPoints);
	context = freerdp_client_context_new(&clientEntryPoints);
}

static const NSTimeInterval AppDelegateThumbnailInterval = 30.0;
static const size_t AppDelegateThumbnailMaxWidth = 640;

- (void)captureSessionThumbnail
{
	if (!self.sessionProfileIdentifier || !MacRDPSessionThumbnailsEnabled())
		return;
	MRDPView *view = self.mrdpView;
	if (!view && context)
		view = (MRDPView *)((mfContext *)context)->view;
	CGImageRef snapshot = [view copyFramebufferSnapshotWithMaxWidth:AppDelegateThumbnailMaxWidth];
	if (snapshot)
	{
		MacRDPThumbnailSave(snapshot, self.sessionProfileIdentifier);
		CGImageRelease(snapshot);
	}
}

- (void)thumbnailTimerFired:(NSTimer *)timer
{
	if (self.sessionActive)
		[self captureSessionThumbnail];
}

- (void)stopThumbnailCapture
{
	[self.thumbnailTimer invalidate];
	self.thumbnailTimer = nil;
}

/* Main thread. Called once the RDP connection is established. */
- (void)sessionDidConnectWithPassword:(NSString *)sessionPassword
{
	[self stopThumbnailCapture];
	/* First snapshot shortly after logon, then periodically: the card always
	 * shows a recent view even if the app is quit without disconnecting. */
	self.thumbnailTimer = [NSTimer scheduledTimerWithTimeInterval:AppDelegateThumbnailInterval
	                                                       target:self
	                                                     selector:@selector(thumbnailTimerFired:)
	                                                     userInfo:nil
	                                                      repeats:YES];
	[self performSelector:@selector(captureSessionThumbnail) withObject:nil afterDelay:6.0];

	/* A password typed into the RDP credential dialog is remembered for the
	 * profile, so the next connection does not ask again. */
	NSString *profileIdentifier = self.sessionProfileIdentifier;
	NSString *profilePassword = self.lastConnectionOptions[@"password"];
	if ([profileIdentifier length] > 0 && [sessionPassword length] > 0 &&
	    ![sessionPassword isEqualToString:profilePassword ? profilePassword : @""])
	{
		NSString *identifierCopy = [profileIdentifier copy];
		NSString *passwordCopy = [sessionPassword copy];
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
			(void)MacRDPKeychainStorePasswordAllowingUI(identifierCopy, passwordCopy);
			[identifierCopy release];
			[passwordCopy release];
		});
	}
}

- (void)ReleaseContext
{
	rdpContext *localContext = context;
	if (!localContext || self.contextReleaseInProgress)
		return;
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(captureSessionThumbnail) object:nil];
	[self stopThumbnailCapture];
	if (self.sessionActive)
		[self captureSessionThumbnail];
	self.contextReleaseInProgress = YES;

	/* Detach first so a nested termination notification cannot stop the same
	 * context twice while the client thread is being joined. */
	context = nil;
	MRDPView *view = [mrdpView retain];
	mfContext *mfc = (mfContext *)localContext;
	const BOOL viewOwnedByClient = mfc && mfc->view_ownership;
	if (!view && mfc && mfc->view && !viewOwnedByClient)
		view = [(MRDPView *)mfc->view retain];
	[view pause];

	(void)freerdp_client_stop(localContext);
	if (!viewOwnedByClient)
		[view releaseResources];
	if (mfc)
	{
		mfc->view = nil;
		mfc->view_ownership = FALSE;
	}
	freerdp_client_context_free(localContext);
	self.mrdpView = nil;
	[view release];
	self.contextReleaseInProgress = NO;
}

/** *********************************************************************
 * called when we fail to connect to a RDP server - Make sure this is called from the main thread.
 ***********************************************************************/

- (void)rdpConnectError:(NSString *)withMessage
{
	if (self.errorPresented || self.shuttingDown || self.contextReleaseInProgress)
		return;
	self.errorPresented = YES;
	self.sessionActive = NO;

	mfContext *mfc = (mfContext *)context;
	if (mfc && mfc->view)
	{
		MRDPView *view = (MRDPView *)mfc->view;
		[view exitFullScreenModeWithOptions:nil];
	}
	NSString *message = withMessage ? withMessage :
	    AppDelegateConnectionDiagnostic(context, nil, ERRINFO_NONE);
	NSAlert *alert = [[NSAlert alloc] init];
	[alert setMessageText:@"Ошибка подключения RDP"];
	[alert setInformativeText:message];
	[alert addButtonWithTitle:@"Повторить"];
	[alert addButtonWithTitle:@"Скопировать диагностику"];
	[alert addButtonWithTitle:@"Закрыть"];
	NSDictionary *retryOptions = [self.lastConnectionOptions retain];
	if ([self window] && [[self window] isVisible])
	{
		[alert beginSheetModalForWindow:[self window] completionHandler:^(NSModalResponse returnCode) {
			if (returnCode == NSAlertFirstButtonReturn && retryOptions)
			{
				[self resetSessionContextForRetry];
				[self applyOptionsAndStartSession:retryOptions];
			}
			else
			{
				if (returnCode == NSAlertSecondButtonReturn)
				{
					NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
					[pasteboard clearContents];
					[pasteboard setString:message forType:NSPasteboardTypeString];
				}
				[self finishSessionWithError];
			}
			[retryOptions release];
			[alert release];
		}];
	}
	else
	{
		NSModalResponse returnCode = [alert runModal];
		if (returnCode == NSAlertFirstButtonReturn && retryOptions)
		{
			[self resetSessionContextForRetry];
			[self applyOptionsAndStartSession:retryOptions];
		}
		else
		{
			if (returnCode == NSAlertSecondButtonReturn)
			{
				NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
				[pasteboard clearContents];
				[pasteboard setString:message forType:NSPasteboardTypeString];
			}
			[self finishSessionWithError];
		}
		[retryOptions release];
		[alert release];
	}
}

- (void)sessionDidDisconnect
{
	if (self.shuttingDown || self.contextReleaseInProgress)
		return;

	self.sessionActive = NO;
	if (self.isFromCommandLine)
	{
		/* Сеанс завершился не по команде пользователя: объясняем причину, а не закрываемся молча. */
		if (!self.isErrorPresented && self.context)
		{
			self.errorPresented = YES;
			const UINT32 info = self.context->instance ? freerdp_error_info(self.context->instance)
			                                             : ERRINFO_NONE;
			NSAlert *alert = [[[NSAlert alloc] init] autorelease];
			alert.messageText = @"Сеанс завершён";
			alert.informativeText = AppDelegateConnectionDiagnostic(self.context, nil, info);
			[alert addButtonWithTitle:@"Закрыть"];
			[alert runModal];
		}
		[NSApp terminate:nil];
	}
	else
	{
		[self finishSessionWithError];
	}
}

- (void)finishSessionWithError
{
	if (self.shuttingDown || self.contextReleaseInProgress)
		return;

	if (self.window)
	{
		[self.window setDelegate:nil];
		[self.window close];
		self.window = nil;
	}

	if (self.isFromCommandLine)
	{
		[NSApp terminate:nil];
	}
	else
	{
		[self resetSessionContext];
		self.lastConnectionOptions = nil;
		[self presentConnectionDialog];
	}
}

- (void)resetSessionContext
{
	[self ReleaseContext];
	[self CreateContext];
	self.sessionActive = NO;
	self.errorPresented = NO;
}

- (void)resetSessionContextForRetry
{
	if (self.window)
	{
		[self.window setDelegate:nil];
		[self.window close];
		self.window = nil;
	}
	[self resetSessionContext];
}

- (void)alertDidEnd:(NSAlert *)a returnCode:(NSInteger)rc contextInfo:(void *)ci
{
	[self finishSessionWithError];
}

@end

/** *********************************************************************
 * On connection error, display message and quit application
 ***********************************************************************/

void AppDelegate_ConnectionResultEventHandler(void *ctx, const ConnectionResultEventArgs *e)
{
	rdpContext *context = (rdpContext *)ctx;
	NSLog(@"ConnectionResult event result:%d last_error:0x%08X\n", e->result,
	      context ? freerdp_get_last_error(context) : FREERDP_ERROR_NONE);

	if (_singleDelegate)
	{
		if (_singleDelegate.context != context)
			return;
		_singleDelegate.sessionActive = (e->result == 0);
		if (e->result == 0 && context && context->settings)
		{
			@autoreleasepool
			{
				const char *sessionPassword = freerdp_settings_get_string(context->settings, FreeRDP_Password);
				NSString *password = sessionPassword ? [NSString stringWithUTF8String:sessionPassword] : nil;
				[_singleDelegate performSelectorOnMainThread:@selector(sessionDidConnectWithPassword:)
				                                  withObject:password
				                               waitUntilDone:NO];
			}
		}
		if (e->result != 0)
		{
			NSString *message = AppDelegateConnectionDiagnostic(context, nil, ERRINFO_NONE);

			// Making sure this should be invoked on the main UI thread.
			if (!_singleDelegate.isShuttingDown && !_singleDelegate.isErrorPresented &&
			    !_singleDelegate.contextReleaseInProgress)
				[_singleDelegate performSelectorOnMainThread:@selector(rdpConnectError:)
				                                  withObject:message
				                               waitUntilDone:FALSE];
		}
	}
}

void AppDelegate_ErrorInfoEventHandler(void *ctx, const ErrorInfoEventArgs *e)
{
	rdpContext *context = (rdpContext *)ctx;
	NSLog(@"ErrorInfo event code:%d\n", e->code);

	if (_singleDelegate && _singleDelegate.context == context && !_singleDelegate.isShuttingDown &&
	    !_singleDelegate.isErrorPresented && !_singleDelegate.contextReleaseInProgress)
	{
		_singleDelegate.sessionActive = NO;
		NSString *message = AppDelegateConnectionDiagnostic((rdpContext *)ctx, nil, e->code);

		// Making sure this should be invoked on the main UI thread.
		[_singleDelegate performSelectorOnMainThread:@selector(rdpConnectError:)
		                                  withObject:message
		                               waitUntilDone:FALSE];
	}
}

void AppDelegate_EmbedWindowEventHandler(void *ctx, const EmbedWindowEventArgs *e)
{
	rdpContext *context = (rdpContext *)ctx;
	AppDelegate *delegate = _singleDelegate;

	if (delegate)
	{
		mfContext *mfc = (mfContext *)context;
		MRDPView *view = mfc ? (MRDPView *)mfc->view : nil;
		BOOL fullscreen = context && context->settings &&
		                 freerdp_settings_get_bool(context->settings, FreeRDP_Fullscreen);

		dispatch_async(dispatch_get_main_queue(), ^{
			if (delegate.context == context && delegate.window && view && !delegate.contextReleaseInProgress)
			{
				NSView *contentView = [delegate.window contentView];
				if ([view superview] != contentView)
					[contentView addSubview:view];
				[delegate layoutEmbeddedView];

				[delegate.window makeKeyAndOrderFront:nil];
				[NSApp activateIgnoringOtherApps:YES];

				if (fullscreen)
				{
					if (!([delegate.window styleMask] & NSWindowStyleMaskFullScreen))
					{
						[delegate.window toggleFullScreen:nil];
					}
				}
			}
		});
	}
}

void AppDelegate_ResizeWindowEventHandler(void *ctx, const ResizeWindowEventArgs *e)
{
	rdpContext *context = (rdpContext *)ctx;

	if (_singleDelegate)
	{
		AppDelegate *delegate = _singleDelegate;
		mfContext *mfc = (mfContext *)context;
		MRDPView *view = mfc ? (MRDPView *)mfc->view : nil;
		const UINT32 width = e->width;
		const UINT32 height = e->height;
		const BOOL keepFullScreen = context && context->settings &&
		                           freerdp_settings_get_bool(context->settings, FreeRDP_Fullscreen);
		dispatch_async(dispatch_get_main_queue(), ^{
			if (delegate.context == context && !delegate.contextReleaseInProgress)
				mac_set_view_size_for_dimensions(view, width, height, keepFullScreen);
		});
	}
}

static void mac_set_view_size_for_dimensions(MRDPView *view, UINT32 desktopWidth,
                                             UINT32 desktopHeight, BOOL keepFullScreen)
{
	if (!view || ![view window])
		return;

	NSWindow *window = [view window];
	BOOL isFullScreen = keepFullScreen || (([window styleMask] & NSWindowStyleMaskFullScreen) != 0);

	if (isFullScreen)
	{
		[view setFrame:[[window contentView] bounds]];
		return;
	}

	NSRect contentRect = [[window contentView] bounds];
	if (abs((int)contentRect.size.width - (int)desktopWidth) > 2 ||
	    abs((int)contentRect.size.height - (int)desktopHeight) > 2)
	{
		NSRect innerRect = NSMakeRect(0, 0, desktopWidth, desktopHeight);
		NSRect outerRect = [window frame];
		outerRect.size = [window frameRectForContentRect:innerRect].size;
		[window setFrame:outerRect display:YES];
	}

	[view setFrame:[[window contentView] bounds]];
	[window makeKeyAndOrderFront:view];
	[NSApp activateIgnoringOtherApps:YES];
}

void mac_set_view_size(rdpContext *context, MRDPView *view)
{
	if (!context || !context->settings)
		return;

	const UINT32 desktopWidth = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
	const UINT32 desktopHeight = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
	const BOOL keepFullScreen = freerdp_settings_get_bool(context->settings, FreeRDP_Fullscreen);
	mac_set_view_size_for_dimensions(view, desktopWidth, desktopHeight, keepFullScreen);
}
