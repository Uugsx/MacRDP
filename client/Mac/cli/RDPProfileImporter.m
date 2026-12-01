#import "RDPProfileImporter.h"

static NSString *const RDPProfileImporterErrorDomain = @"MacRDP.RDPProfileImporter";

static NSError *RDPProfileImporterError(NSString *description)
{
	return [NSError errorWithDomain:RDPProfileImporterErrorDomain
	                           code:1
	                       userInfo:@{ NSLocalizedDescriptionKey: description }];
}

static NSString *RDPProfileImporterTextFromData(NSData *data)
{
	if (![data isKindOfClass:[NSData class]] || [data length] == 0)
		return nil;

	const uint8_t *bytes = [data bytes];
	NSUInteger length = [data length];
	NSMutableArray *encodings = [NSMutableArray arrayWithObjects:
		@(NSUTF8StringEncoding),
		@(NSUTF16LittleEndianStringEncoding),
		@(NSUTF16BigEndianStringEncoding),
		@(NSWindowsCP1251StringEncoding),
		@(NSWindowsCP1252StringEncoding),
		nil];

	if (length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE)
	{
		[encodings removeObject:@(NSUTF8StringEncoding)];
		[encodings removeObject:@(NSUTF16BigEndianStringEncoding)];
	}
	else if (length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF)
	{
		[encodings removeObject:@(NSUTF8StringEncoding)];
		[encodings removeObject:@(NSUTF16LittleEndianStringEncoding)];
	}
	else if (length >= 4 && bytes[1] == 0 && bytes[3] == 0)
	{
		[encodings removeObject:@(NSUTF8StringEncoding)];
		[encodings removeObject:@(NSUTF16BigEndianStringEncoding)];
	}

	for (NSNumber *encodingNumber in encodings)
	{
		NSString *text = [[[NSString alloc] initWithData:data encoding:[encodingNumber unsignedIntegerValue]] autorelease];
		if ([text length] > 0)
		{
			if ([text characterAtIndex:0] == 0xFEFF)
				text = [text substringFromIndex:1];
			return text;
		}
	}
	return nil;
}

static NSString *RDPProfileImporterTrim(NSString *value)
{
	if (![value isKindOfClass:[NSString class]])
		return @"";
	return [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSDictionary *RDPProfileImporterSettingsFromText(NSString *text)
{
	NSMutableDictionary *settings = [NSMutableDictionary dictionary];
	NSArray *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
	for (NSString *rawLine in lines)
	{
		NSString *line = RDPProfileImporterTrim(rawLine);
		if ([line length] == 0 || [line hasPrefix:@"#"])
			continue;

		NSRange firstSeparator = [line rangeOfString:@":"];
		if (firstSeparator.location == NSNotFound || firstSeparator.location == 0)
			continue;
		NSUInteger typeStart = firstSeparator.location + firstSeparator.length;
		if (typeStart >= [line length])
			continue;

		NSRange secondSeparator = [line rangeOfString:@":"
		                                      options:0
		                                        range:NSMakeRange(typeStart, [line length] - typeStart)];
		if (secondSeparator.location == NSNotFound)
			continue;

		NSString *key = [[line substringToIndex:firstSeparator.location] lowercaseString];
		NSString *type = [[line substringWithRange:NSMakeRange(typeStart, secondSeparator.location - typeStart)] lowercaseString];
		NSString *value = RDPProfileImporterTrim([line substringFromIndex:secondSeparator.location + secondSeparator.length]);
		if ([key length] == 0 || [type length] == 0)
			continue;
		settings[key] = value;
	}
	return settings;
}

static BOOL RDPProfileImporterBoolean(NSDictionary *settings, NSString *key, BOOL fallback)
{
	NSString *value = settings[key];
	if (![value isKindOfClass:[NSString class]] || [value length] == 0)
		return fallback;
	NSString *normalized = [value lowercaseString];
	if ([normalized isEqualToString:@"1"] || [normalized isEqualToString:@"yes"] || [normalized isEqualToString:@"true"])
		return YES;
	if ([normalized isEqualToString:@"0"] || [normalized isEqualToString:@"no"] || [normalized isEqualToString:@"false"])
		return NO;
	return fallback;
}

static NSInteger RDPProfileImporterInteger(NSDictionary *settings, NSString *key, NSInteger fallback)
{
	NSString *value = settings[key];
	if (![value isKindOfClass:[NSString class]] || [value length] == 0)
		return fallback;
	return [value integerValue];
}

static BOOL RDPProfileImporterHasExplicitPort(NSString *server)
{
	if ([server hasPrefix:@"["])
	{
		NSRange closingBracket = [server rangeOfString:@"]"];
		return closingBracket.location != NSNotFound && closingBracket.location + 1 < [server length] &&
		       [server characterAtIndex:closingBracket.location + 1] == ':';
	}
	NSRange firstColon = [server rangeOfString:@":"];
	NSRange lastColon = [server rangeOfString:@":" options:NSBackwardsSearch];
	if (firstColon.location == NSNotFound || firstColon.location != lastColon.location)
		return NO;
	NSString *port = [server substringFromIndex:firstColon.location + 1];
	return [port length] > 0 && [port rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
}

static NSString *RDPProfileImporterServerAddress(NSString *server, NSInteger port)
{
	if (port <= 0 || port == 3389 || RDPProfileImporterHasExplicitPort(server))
		return server;
	if ([server rangeOfString:@":"].location != NSNotFound)
		return [NSString stringWithFormat:@"[%@]:%ld", server, (long)port];
	return [NSString stringWithFormat:@"%@:%ld", server, (long)port];
}

@implementation RDPProfileImporter

+ (NSDictionary *)profileFromRDPFileURL:(NSURL *)url error:(NSError **)error
{
	if (![url isKindOfClass:[NSURL class]] || ![url isFileURL])
	{
		if (error)
			*error = RDPProfileImporterError(@"Указан недопустимый путь к RDP-файлу.");
		return nil;
	}

	NSData *data = [NSData dataWithContentsOfURL:url];
	NSString *text = RDPProfileImporterTextFromData(data);
	if ([text length] == 0)
	{
		if (error)
			*error = RDPProfileImporterError(@"Файл пустой или имеет неподдерживаемую кодировку.");
		return nil;
	}

	NSDictionary *settings = RDPProfileImporterSettingsFromText(text);
	NSString *server = settings[@"full address"];
	if ([server length] == 0)
		server = settings[@"alternate full address"];
	if ([server length] == 0)
		server = settings[@"server address"];
	if ([server length] == 0)
	{
		if (error)
			*error = RDPProfileImporterError(@"В файле не найден адрес удалённого компьютера (full address).");
		return nil;
	}

	NSInteger port = RDPProfileImporterInteger(settings, @"server port", 3389);
	server = RDPProfileImporterServerAddress(RDPProfileImporterTrim(server), port);
	NSString *fileName = [[[url lastPathComponent] stringByDeletingPathExtension] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if ([fileName length] == 0)
		fileName = server;

	NSInteger width = RDPProfileImporterInteger(settings, @"desktopwidth", 0);
	NSInteger height = RDPProfileImporterInteger(settings, @"desktopheight", 0);
	NSString *resolution = (width >= 640 && height >= 480) ? [NSString stringWithFormat:@"%ldx%ld", (long)width, (long)height] : @"window";
	NSInteger audioMode = RDPProfileImporterInteger(settings, @"audiomode", 0);
	BOOL disableWallpaper = RDPProfileImporterBoolean(settings, @"disable wallpaper", NO);
	BOOL disableAnimations = RDPProfileImporterBoolean(settings, @"disable menu anims", NO) ||
	                        RDPProfileImporterBoolean(settings, @"disable themes", NO);

	return @{
		@"id": [[NSUUID UUID] UUIDString],
		@"name": fileName,
		@"server": server,
		@"username": RDPProfileImporterTrim(settings[@"username"]),
		@"domain": RDPProfileImporterTrim(settings[@"domain"]),
		@"group": @"Импортированные",
		@"favorite": @NO,
		@"fullscreen": @(RDPProfileImporterInteger(settings, @"screen mode id", 1) == 2),
		@"retina": @YES,
		@"sound": @(audioMode != 2),
		@"clipboard": @(RDPProfileImporterBoolean(settings, @"redirectclipboard", YES)),
		@"smartSizing": @(RDPProfileImporterBoolean(settings, @"smart sizing", YES)),
		@"dynamicResolution": @(RDPProfileImporterBoolean(settings, @"dynamic resolution", YES)),
		@"resolution": resolution,
		/* Keep the compatibility path as the imported default. RDPGFX/H.264
		 * can be enabled explicitly from the Speed tab for a known-good host. */
		@"hardware": @NO,
		@"networkAutoDetect": @(RDPProfileImporterBoolean(settings, @"networkautodetect", YES)),
		@"lowBandwidth": @NO,
		@"disableWallpaper": @(disableWallpaper),
		@"disableAnimations": @(disableAnimations),
		@"qualityPreset": @"balanced"
	};
}

@end
