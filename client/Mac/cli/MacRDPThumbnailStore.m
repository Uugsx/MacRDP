#import "MacRDPThumbnailStore.h"

NSString *const MacRDPSessionThumbnailsDefaultsKey = @"MacRDP_SessionThumbnails";

BOOL MacRDPSessionThumbnailsEnabled(void)
{
	NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
	return [prefs objectForKey:MacRDPSessionThumbnailsDefaultsKey] ? [prefs boolForKey:MacRDPSessionThumbnailsDefaultsKey] : YES;
}

static NSURL *MacRDPThumbnailDirectory(void)
{
	NSURL *support = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
	                                                         inDomains:NSUserDomainMask] firstObject];
	if (!support)
		return nil;
	return [[support URLByAppendingPathComponent:@"MacRDP" isDirectory:YES]
	    URLByAppendingPathComponent:@"Thumbnails" isDirectory:YES];
}

/* Profile identifiers become file names: accept only letters, digits and '-'
 * so a crafted profile cannot point outside the thumbnail directory. */
static NSURL *MacRDPThumbnailURL(NSString *profileIdentifier)
{
	if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0 ||
	    [profileIdentifier length] > 64)
		return nil;
	NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
	[allowed addCharactersInString:@"-"];
	if ([profileIdentifier rangeOfCharacterFromSet:[allowed invertedSet]].location != NSNotFound)
		return nil;
	return [[MacRDPThumbnailDirectory() URLByAppendingPathComponent:profileIdentifier]
	    URLByAppendingPathExtension:@"png"];
}

void MacRDPThumbnailSave(CGImageRef image, NSString *profileIdentifier)
{
	NSURL *url = MacRDPThumbnailURL(profileIdentifier);
	if (!image || !url || !MacRDPSessionThumbnailsEnabled())
		return;

	CGImageRetain(image);
	[url retain];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		NSError *error = nil;
		[[NSFileManager defaultManager] createDirectoryAtURL:[url URLByDeletingLastPathComponent]
		                         withIntermediateDirectories:YES
		                                          attributes:@{ NSFilePosixPermissions: @0700 }
		                                               error:&error];
		NSBitmapImageRep *representation = [[NSBitmapImageRep alloc] initWithCGImage:image];
		NSData *png = [representation representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
		if (png)
			[png writeToURL:url options:NSDataWritingAtomic error:NULL];
		[representation release];
		CGImageRelease(image);
		[url release];
	});
}

NSImage *MacRDPThumbnailLoad(NSString *profileIdentifier)
{
	if (!MacRDPSessionThumbnailsEnabled())
		return nil;
	NSURL *url = MacRDPThumbnailURL(profileIdentifier);
	if (!url || ![[NSFileManager defaultManager] fileExistsAtPath:[url path]])
		return nil;
	return [[[NSImage alloc] initWithContentsOfURL:url] autorelease];
}

void MacRDPThumbnailDelete(NSString *profileIdentifier)
{
	NSURL *url = MacRDPThumbnailURL(profileIdentifier);
	if (url)
		[[NSFileManager defaultManager] removeItemAtURL:url error:NULL];
}

void MacRDPThumbnailDeleteAll(void)
{
	NSURL *directory = MacRDPThumbnailDirectory();
	if (directory)
		[[NSFileManager defaultManager] removeItemAtURL:directory error:NULL];
}
