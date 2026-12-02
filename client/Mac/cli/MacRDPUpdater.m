#import "MacRDPUpdater.h"

static NSString *const kLatestReleaseAPI = @"https://api.github.com/repos/Uugsx/MacRDP/releases/latest";
static NSString *const kReleasePagePrefix = @"https://github.com/Uugsx/MacRDP/";
static NSString *const kAutoCheckKey = @"MacRDPAutoUpdateCheck";
static NSString *const kLastCheckKey = @"MacRDPLastUpdateCheck";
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
			      }
		      }
		      dispatch_async(dispatch_get_main_queue(), ^{
			      [self handleTag:tag page:page failed:(tag == nil) interactive:interactive];
		      });
	      }] resume];
}

+ (void)handleTag:(NSString *)tag page:(NSString *)page failed:(BOOL)failed interactive:(BOOL)interactive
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
	[self showAlert:[NSString stringWithFormat:@"Доступна версия MacRDP %@", shown]
	           text:[NSString stringWithFormat:@"У вас установлена версия %@.", current ?: @""]
	         button:@"Скачать"
	            url:target];
}

+ (void)showAlert:(NSString *)title text:(NSString *)text button:(NSString *)button url:(NSURL *)url
{
	NSAlert *alert = [[[NSAlert alloc] init] autorelease];
	[alert setMessageText:title];
	[alert setInformativeText:text];
	if (button)
	{
		[alert addButtonWithTitle:button];
		[alert addButtonWithTitle:@"Позже"];
	}
	else
		[alert addButtonWithTitle:@"OK"];
	if ([alert runModal] == NSAlertFirstButtonReturn && url)
		[[NSWorkspace sharedWorkspace] openURL:url];
}

@end
