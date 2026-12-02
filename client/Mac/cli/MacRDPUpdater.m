#import "MacRDPUpdater.h"

static NSString *const kLatestReleaseAPI = @"https://api.github.com/repos/Uugsx/MacRDP/releases/latest";
static NSString *const kReleasePagePrefix = @"https://github.com/Uugsx/MacRDP/";
static NSString *const kAutoCheckKey = @"MacRDPAutoUpdateCheck";
static NSString *const kLastCheckKey = @"MacRDPLastUpdateCheck";
static NSString *const kDownloadPrefix = @"https://github.com/Uugsx/MacRDP/releases/download/";
static const NSTimeInterval kCheckInterval = 24 * 3600;

static NSArray<NSNumber *> *MacRDPVersionParts(NSString *version)
{
	NSString *v = [version hasPrefix:@"v"] || [version hasPrefix:@"V"] ? [version substringFromIndex:1] : version;
	NSMutableArray *parts = [NSMutableArray array];
	for (NSString *piece in [v componentsSeparatedByString:@"."])
	{
		NSScanner *scanner = [NSScanner scannerWithString:piece];
		NSInteger n = 0;
		if (![scanner scanInteger:&n] || n < 0)
			return nil;
		[parts addObject:@(n)];
	}
	return [parts count] > 0 ? parts : nil;
}

@implementation MacRDPUpdater

+ (BOOL)isVersion:(NSString *)latest newerThan:(NSString *)current
{
	NSArray *a = MacRDPVersionParts(latest);
	NSArray *b = MacRDPVersionParts(current);
	if (!a || !b)
		return NO;
	const NSUInteger count = MAX([a count], [b count]);
	for (NSUInteger i = 0; i < count; i++)
	{
		const NSInteger x = i < [a count] ? [a[i] integerValue] : 0;
		const NSInteger y = i < [b count] ? [b[i] integerValue] : 0;
		if (x != y)
			return x > y;
	}
	return NO;
}

+ (void)checkInteractively
{
	[self performCheckInteractive:YES];
}

+ (void)checkAutomatically
{
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	if ([defaults objectForKey:kAutoCheckKey] && ![defaults boolForKey:kAutoCheckKey])
		return;
	NSDate *last = [defaults objectForKey:kLastCheckKey];
	if (last && -[last timeIntervalSinceNow] < kCheckInterval)
		return;
	[self performCheckInteractive:NO];
}

+ (void)performCheckInteractive:(BOOL)interactive
{
	NSURL *url = [NSURL URLWithString:kLatestReleaseAPI];
	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
	                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
	                                                   timeoutInterval:10];
	[request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
	[request setValue:@"MacRDP-update-check" forHTTPHeaderField:@"User-Agent"];

	[[[NSURLSession sharedSession]
	    dataTaskWithRequest:request
	      completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		      NSString *tag = nil;
		      NSString *page = nil;
		      NSString *dmg = nil;
		      NSString *sha = nil;
		      const NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
		                                   ? [(NSHTTPURLResponse *)response statusCode]
		                                   : 0;
		      if (!error && status == 200 && data)
		      {
			      id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
			      if ([json isKindOfClass:[NSDictionary class]])
			      {
				      id t = json[@"tag_name"];
				      id p = json[@"html_url"];
				      tag = [t isKindOfClass:[NSString class]] ? t : nil;
				      page = [p isKindOfClass:[NSString class]] ? p : nil;
				      for (id asset in [json[@"assets"] isKindOfClass:[NSArray class]] ? json[@"assets"] : @[])
				      {
					      NSString *name = [asset isKindOfClass:[NSDictionary class]] ? asset[@"name"] : nil;
					      NSString *link = [asset isKindOfClass:[NSDictionary class]] ? asset[@"browser_download_url"] : nil;
					      if ([name isKindOfClass:[NSString class]] && [name hasSuffix:@".dmg"] &&
					          [link isKindOfClass:[NSString class]] && [link hasPrefix:kDownloadPrefix])
						      dmg = link;
				      }
				      NSString *body = [json[@"body"] isKindOfClass:[NSString class]] ? json[@"body"] : @"";
				      NSRegularExpression *re = [NSRegularExpression
				          regularExpressionWithPattern:@"SHA-256:\\s*([0-9a-fA-F]{64})"
				                               options:0
				                                 error:nil];
				      NSTextCheckingResult *m = [re firstMatchInString:body options:0 range:NSMakeRange(0, [body length])];
				      if (m)
					      sha = [[body substringWithRange:[m rangeAtIndex:1]] lowercaseString];
			      }
		      }
		      dispatch_async(dispatch_get_main_queue(), ^{
			      [self handleTag:tag page:page dmg:dmg sha:sha failed:(tag == nil) interactive:interactive];
		      });
	      }] resume];
}

+ (void)handleTag:(NSString *)tag page:(NSString *)page dmg:(NSString *)dmg sha:(NSString *)sha failed:(BOOL)failed interactive:(BOOL)interactive
{
	if (failed)
	{
		/* Тихая проверка при сбое сети молчит и повторится при следующем запуске. */
		if (interactive)
			[self showAlert:@"Не удалось проверить обновления"
			           text:@"Проверьте подключение к интернету и повторите попытку."
			         button:nil
			            url:nil];
		return;
	}
	[[NSUserDefaults standardUserDefaults] setObject:[NSDate date] forKey:kLastCheckKey];

	NSString *current = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
	if (![self isVersion:tag newerThan:current ?: @"0"])
	{
		if (interactive)
			[self showAlert:@"Установлена последняя версия"
			           text:[NSString stringWithFormat:@"MacRDP %@ — актуальная версия.", current ?: @""]
			         button:nil
			            url:nil];
		return;
	}

	/* Открываем только страницу релизов проекта: адрес приходит из сети. */
	NSURL *target = [page hasPrefix:kReleasePagePrefix] ? [NSURL URLWithString:page] : nil;
	if (!target)
		target = [NSURL URLWithString:[kReleasePagePrefix stringByAppendingString:@"releases/latest"]];

	if (!interactive && [[NSApp delegate] respondsToSelector:@selector(sessionActive)] &&
	    [[(id)[NSApp delegate] valueForKey:@"sessionActive"] boolValue])
		return; /* не отвлекаем во время сеанса, напомним при следующем запуске */

	NSString *shown = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
	NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
	const BOOL canInstall = dmg && sha &&
	                        [[NSFileManager defaultManager]
	                            isWritableFileAtPath:[bundlePath stringByDeletingLastPathComponent]];

	NSAlert *alert = [[[NSAlert alloc] init] autorelease];
	[alert setMessageText:[NSString stringWithFormat:@"Доступна версия MacRDP %@", shown]];
	[alert setInformativeText:[NSString stringWithFormat:@"У вас установлена версия %@.", current ?: @""]];
	[alert addButtonWithTitle:canInstall ? @"Установить и перезапустить" : @"Скачать"];
	[alert addButtonWithTitle:@"Позже"];
	if ([alert runModal] != NSAlertFirstButtonReturn)
		return;
	if (canInstall)
		[self installFromURL:[NSURL URLWithString:dmg] sha256:sha fallbackPage:target];
	else
		[[NSWorkspace sharedWorkspace] openURL:target];
}

+ (void)failInstall:(NSString *)reason page:(NSURL *)page
{
	dispatch_async(dispatch_get_main_queue(), ^{
		NSAlert *alert = [[[NSAlert alloc] init] autorelease];
		[alert setMessageText:@"Не удалось установить обновление"];
		[alert setInformativeText:[NSString stringWithFormat:@"%@\nМожно скачать версию вручную.", reason]];
		[alert addButtonWithTitle:@"Скачать"];
		[alert addButtonWithTitle:@"Отмена"];
		if ([alert runModal] == NSAlertFirstButtonReturn)
			[[NSWorkspace sharedWorkspace] openURL:page];
	});
}

static int MacRDPRun(NSString *tool, NSArray *args, NSString **output)
{
	NSTask *task = [[[NSTask alloc] init] autorelease];
	NSPipe *pipe = [NSPipe pipe];
	[task setExecutableURL:[NSURL fileURLWithPath:tool]];
	[task setArguments:args];
	[task setStandardOutput:pipe];
	[task setStandardError:[NSPipe pipe]];
	if (![task launchAndReturnError:nil])
		return -1;
	NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
	[task waitUntilExit];
	if (output)
		*output = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
	return [task terminationStatus];
}

+ (void)installFromURL:(NSURL *)url sha256:(NSString *)sha fallbackPage:(NSURL *)page
{
	NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
	NSURLSessionDownloadTask *task = [[NSURLSession sharedSession]
	    downloadTaskWithURL:url
	      completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
		      if (error || !location)
		      {
			      [self failInstall:@"Ошибка загрузки." page:page];
			      return;
		      }
		      NSFileManager *fm = [NSFileManager defaultManager];
		      NSString *work = [NSTemporaryDirectory()
		          stringByAppendingPathComponent:[@"macrdp-update-" stringByAppendingString:[[NSUUID UUID] UUIDString]]];
		      NSString *dmg = [work stringByAppendingPathComponent:@"update.dmg"];
		      NSString *mnt = [work stringByAppendingPathComponent:@"mnt"];
		      NSString *stage = [work stringByAppendingPathComponent:@"MacRDP.app"];
		      [fm createDirectoryAtPath:mnt withIntermediateDirectories:YES attributes:nil error:nil];
		      if (![fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:dmg] error:nil])
		      {
			      [self failInstall:@"Не удалось сохранить файл." page:page];
			      return;
		      }
		      NSString *out = nil;
		      MacRDPRun(@"/usr/bin/shasum", @[ @"-a", @"256", dmg ], &out);
		      if (![[out lowercaseString] hasPrefix:sha])
		      {
			      [fm removeItemAtPath:work error:nil];
			      [self failInstall:@"Контрольная сумма не совпала." page:page];
			      return;
		      }
		      if (MacRDPRun(@"/usr/bin/hdiutil",
		                    @[ @"attach", @"-nobrowse", @"-readonly", @"-quiet", @"-mountpoint", mnt, dmg ],
		                    nil) != 0)
		      {
			      [self failInstall:@"Не удалось открыть образ." page:page];
			      return;
		      }
		      int rc = MacRDPRun(@"/usr/bin/ditto", @[ [mnt stringByAppendingPathComponent:@"MacRDP.app"], stage ], nil);
		      MacRDPRun(@"/usr/bin/hdiutil", @[ @"detach", @"-quiet", @"-force", mnt ], nil);
		      if (rc != 0 || MacRDPRun(@"/usr/bin/codesign", @[ @"--verify", @"--deep", stage ], nil) != 0)
		      {
			      [fm removeItemAtPath:work error:nil];
			      [self failInstall:@"Образ повреждён." page:page];
			      return;
		      }

		      /* Подмена выполняется после выхода: приложение нельзя заменить на ходу.
		       * open -n: процессы открытых сеансов продолжают работать, и без -n macOS
		       * лишь активирует один из них вместо запуска окна подключений. */
		      NSString *script = @"while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done\n"
		                         @"rm -rf \"$2\" && ditto \"$3\" \"$2\" && xattr -cr \"$2\"\n"
		                         @"rm -rf \"$4\"\n"
		                         @"open -n \"$2\"\n";
		      NSTask *helper = [[[NSTask alloc] init] autorelease];
		      [helper setExecutableURL:[NSURL fileURLWithPath:@"/bin/sh"]];
		      [helper setArguments:@[ @"-c", script, @"sh",
		                              [NSString stringWithFormat:@"%d", [[NSProcessInfo processInfo] processIdentifier]],
		                              bundlePath, stage, work ]];
		      if (![helper launchAndReturnError:nil])
		      {
			      [self failInstall:@"Не удалось запустить установщик." page:page];
			      return;
		      }
		      dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
	      }];
	[task resume];
}

+ (void)showAlert:(NSString *)title text:(NSString *)text button:(NSString *)button url:(NSURL *)url
{
	NSAlert *alert = [[[NSAlert alloc] init] autorelease];
	[alert setMessageText:title];
	[alert setInformativeText:text];
	[alert addButtonWithTitle:@"OK"];
	[alert runModal];
}

@end
