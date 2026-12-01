#ifndef MACRDP_THUMBNAIL_STORE_H
#define MACRDP_THUMBNAIL_STORE_H

#import <Cocoa/Cocoa.h>

/* Snapshots of the last remote session, shown on the connection cards.
 * Stored as PNG files in ~/Library/Application Support/MacRDP/Thumbnails. */

/* NSUserDefaults key; a missing value means enabled. */
extern NSString *const MacRDPSessionThumbnailsDefaultsKey;

BOOL MacRDPSessionThumbnailsEnabled(void);
/* Writes the image asynchronously. Ignores identifiers that are not plain UUID-like names. */
void MacRDPThumbnailSave(CGImageRef image, NSString *profileIdentifier);
/* Returns an autoreleased image or nil. */
NSImage *MacRDPThumbnailLoad(NSString *profileIdentifier);
void MacRDPThumbnailDelete(NSString *profileIdentifier);
void MacRDPThumbnailDeleteAll(void);

#endif
