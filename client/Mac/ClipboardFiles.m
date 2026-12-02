#import "ClipboardFiles.h"
#include <errno.h>
#import "MRDPView.h"

#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>

#import <freerdp/utils/cliprdr_utils.h>
#import <winpr/shell.h>

static const NSUInteger kMaxLocalEntries = 20000;
static const UINT32 kMaxRangeBytes = 16 * 1024 * 1024;
static const UINT32 kDownloadChunk = 256 * 1024;
static const UINT64 kMaxDownloadBytes = 4ULL * 1024 * 1024 * 1024;
static const UINT64 kWindowsEpochOffset100ns = 116444736000000000ULL;

/* ───────────── Mac → Windows ───────────── */

@interface MRDPClipLocalEntry : NSObject
{
@public
	NSString *path;
	NSString *relName; /* с разделителем '\\' */
	UINT64 size;
	BOOL isDir;
	UINT64 mtime100ns;
}
@end
@implementation MRDPClipLocalEntry
- (void)dealloc
{
	[path release];
	[relName release];
	[super dealloc];
}
@end

/* ───────────── Windows → Mac ───────────── */

@interface MRDPClipDownload : NSObject
{
@public
	CliprdrClientContext *cliprdr;
	mfContext *mfc;
	NSString *root;
	NSMutableArray<NSString *> *paths; /* NSNull для пропущенных */
	NSMutableArray<NSNumber *> *isDirs;
	NSMutableArray<NSNumber *> *sizes;
	NSMutableArray<NSNumber *> *hasSize;
	NSUInteger index;
	UINT64 offset;
	int fd;
	UINT32 streamId;
	BOOL waitingSize;
	BOOL cancelled;
	NSMutableArray<NSURL *> *topLevel;
}
@end
@implementation MRDPClipDownload
- (instancetype)init
{
	self = [super init];
	if (self)
	{
		fd = -1;
		paths = [[NSMutableArray alloc] init];
		isDirs = [[NSMutableArray alloc] init];
		sizes = [[NSMutableArray alloc] init];
		hasSize = [[NSMutableArray alloc] init];
		topLevel = [[NSMutableArray alloc] init];
	}
	return self;
}
- (void)dealloc
{
	if (fd >= 0)
		close(fd);
	[root release];
	[paths release];
	[isDirs release];
	[sizes release];
	[hasSize release];
	[topLevel release];
	[super dealloc];
}
@end

@interface MRDPFileClipState : NSObject
{
@public
	NSMutableArray<MRDPClipLocalEntry *> *local;
	MRDPClipDownload *download;
	UINT32 nextStream;
}
@end
@implementation MRDPFileClipState
- (instancetype)init
{
	self = [super init];
	if (self)
		local = [[NSMutableArray alloc] init];
	return self;
}
- (void)dealloc
{
	[local release];
	[download release];
	[super dealloc];
}
@end

static NSObject *gStateGuard = nil;

static MRDPFileClipState *mac_files_state(mfContext *mfc, BOOL create)
{
	if (!mfc)
		return nil;
	@synchronized(gStateGuard ?: (gStateGuard = [[NSObject alloc] init]))
	{
		if (!mfc->fileClip && create)
			mfc->fileClip = [[MRDPFileClipState alloc] init];
		return (MRDPFileClipState *)mfc->fileClip;
	}
}

UINT32 mac_cliprdr_files_format_ids(mfContext *mfc, UINT32 *groupId, UINT32 *contentsId)
{
	if (!mfc || !mfc->clipboard)
		return 0;
	const UINT32 group = ClipboardRegisterFormat(mfc->clipboard, MAC_CLIP_FORMAT_FILE_GROUP);
	const UINT32 contents = ClipboardRegisterFormat(mfc->clipboard, MAC_CLIP_FORMAT_FILE_CONTENTS);
	if (groupId)
		*groupId = group;
	if (contentsId)
		*contentsId = contents;
	return (group && contents) ? 2 : 0;
}

static UINT64 mac_files_filetime(time_t t)
{
	return ((UINT64)t * 10000000ULL) + kWindowsEpochOffset100ns;
}

static void mac_files_add_local(NSMutableArray *list, NSString *path, NSString *rel, BOOL followLinks)
{
	struct stat st;
	if ((followLinks ? stat([path fileSystemRepresentation], &st)
	                 : lstat([path fileSystemRepresentation], &st)) != 0)
		return;
	const BOOL dir = S_ISDIR(st.st_mode);
	if (!dir && !S_ISREG(st.st_mode))
		return;
	if ([rel length] == 0 || [rel length] >= 260)
		return;
	MRDPClipLocalEntry *entry = [[MRDPClipLocalEntry alloc] init];
	entry->path = [path copy];
	entry->relName = [[rel stringByReplacingOccurrencesOfString:@"/" withString:@"\\"] copy];
	entry->isDir = dir;
	entry->size = dir ? 0 : (UINT64)st.st_size;
	entry->mtime100ns = mac_files_filetime(st.st_mtime);
	[list addObject:entry];
	[entry release];
}

BOOL mac_cliprdr_files_set_local(mfContext *mfc, NSArray<NSURL *> *urls)
{
	MRDPFileClipState *state = mac_files_state(mfc, YES);
	if (!state)
		return NO;
	NSMutableArray *list = [[NSMutableArray alloc] init];
	NSFileManager *fm = [NSFileManager defaultManager];
	for (NSURL *url in urls)
	{
		if (![url isFileURL])
			continue;
		NSString *path = [url path];
		NSString *name = [path lastPathComponent];
		mac_files_add_local(list, path, name, YES);
		BOOL isDir = NO;
		if ([fm fileExistsAtPath:path isDirectory:&isDir] && isDir)
		{
			NSDirectoryEnumerator *en = [fm enumeratorAtPath:path];
			NSString *child;
			while ((child = [en nextObject]) != nil && [list count] < kMaxLocalEntries)
				mac_files_add_local(list, [path stringByAppendingPathComponent:child],
				                    [name stringByAppendingPathComponent:child], NO);
		}
		if ([list count] >= kMaxLocalEntries)
			break;
	}
	@synchronized(state)
	{
		[state->local setArray:list];
	}
	const BOOL ok = [list count] > 0;
	[list release];
	return ok;
}

void mac_cliprdr_files_clear_local(mfContext *mfc)
{
	MRDPFileClipState *state = mac_files_state(mfc, NO);
	if (!state)
		return;
	@synchronized(state)
	{
		[state->local removeAllObjects];
	}
}

BOOL mac_cliprdr_files_local_active(mfContext *mfc)
{
	MRDPFileClipState *state = mac_files_state(mfc, NO);
	if (!state)
		return NO;
	@synchronized(state)
	{
		return [state->local count] > 0;
	}
}

BOOL mac_cliprdr_files_answer_format_request(CliprdrClientContext *cliprdr, UINT32 requestedFormatId)
{
	mfContext *mfc = cliprdr ? (mfContext *)cliprdr->custom : NULL;
	UINT32 group = 0, contents = 0;
	if (!mfc || mac_cliprdr_files_format_ids(mfc, &group, &contents) == 0)
		return NO;
	if (requestedFormatId != group && requestedFormatId != contents)
		return NO;
	if (!mac_cliprdr_files_local_active(mfc))
		return NO;

	CLIPRDR_FORMAT_DATA_RESPONSE response = WINPR_C_ARRAY_INIT;
	BYTE *data = NULL;
	UINT32 size = 0;

	if (requestedFormatId == group)
	{
		MRDPFileClipState *state = mac_files_state(mfc, NO);
		FILEDESCRIPTORW *array = NULL;
		UINT32 count = 0;
		@synchronized(state)
		{
			count = (UINT32)[state->local count];
			array = (FILEDESCRIPTORW *)calloc(count ? count : 1, sizeof(FILEDESCRIPTORW));
			for (UINT32 i = 0; array && i < count; i++)
			{
				MRDPClipLocalEntry *e = state->local[i];
				FILEDESCRIPTORW *d = &array[i];
				d->dwFlags = FD_ATTRIBUTES | FD_FILESIZE | FD_WRITESTIME | FD_PROGRESSUI;
				d->dwFileAttributes = e->isDir ? 0x10 : 0x80;
				d->nFileSizeLow = (DWORD)(e->size & 0xFFFFFFFFULL);
				d->nFileSizeHigh = (DWORD)(e->size >> 32);
				d->ftLastWriteTime.dwLowDateTime = (DWORD)(e->mtime100ns & 0xFFFFFFFFULL);
				d->ftLastWriteTime.dwHighDateTime = (DWORD)(e->mtime100ns >> 32);
				const NSUInteger len = MIN([e->relName length], (NSUInteger)259);
				[e->relName getCharacters:(unichar *)d->cFileName range:NSMakeRange(0, len)];
			}
		}
		if (array && count > 0 &&
		    cliprdr_serialize_file_list_ex(CB_STREAM_FILECLIP_ENABLED | CB_FILECLIP_NO_FILE_PATHS, array,
		                                   count, &data, &size) == CHANNEL_RC_OK)
		{
			response.common.msgFlags = CB_RESPONSE_OK;
			response.common.dataLen = size;
			response.requestedFormatData = data;
		}
		else
		{
			response.common.msgFlags = CB_RESPONSE_FAIL;
		}
		free(array);
	}
	else
	{
		response.common.msgFlags = CB_RESPONSE_FAIL;
	}

	(void)cliprdr->ClientFormatDataResponse(cliprdr, &response);
	free(data);
	return YES;
}

static UINT mac_files_send_contents_response(CliprdrClientContext *cliprdr, UINT32 streamId,
                                             BOOL ok, const BYTE *data, UINT32 size)
{
	CLIPRDR_FILE_CONTENTS_RESPONSE response = WINPR_C_ARRAY_INIT;
	response.common.msgType = CB_FILECONTENTS_RESPONSE;
	response.common.msgFlags = ok ? CB_RESPONSE_OK : CB_RESPONSE_FAIL;
	response.common.dataLen = ok ? size : 0;
	response.streamId = streamId;
	response.cbRequested = ok ? size : 0;
	response.requestedData = ok ? data : NULL;
	return cliprdr->ClientFileContentsResponse(cliprdr, &response);
}

UINT mac_cliprdr_files_server_contents_request(CliprdrClientContext *cliprdr,
                                               const CLIPRDR_FILE_CONTENTS_REQUEST *request)
{
	mfContext *mfc = cliprdr ? (mfContext *)cliprdr->custom : NULL;
	MRDPFileClipState *state = mac_files_state(mfc, NO);
	if (request)
	if (!state || !request)
		return mac_files_send_contents_response(cliprdr, request ? request->streamId : 0, NO, NULL, 0);

	NSString *path = nil;
	UINT64 fileSize = 0;
	BOOL isDir = NO;
	@synchronized(state)
	{
		if (request->listIndex < [state->local count])
		{
			MRDPClipLocalEntry *e = state->local[request->listIndex];
			path = [[e->path copy] autorelease];
			fileSize = e->size;
			isDir = e->isDir;
		}
	}
	if (!path || isDir)
		return mac_files_send_contents_response(cliprdr, request->streamId, NO, NULL, 0);

	if (request->dwFlags & FILECONTENTS_SIZE)
	{
		BYTE raw[8];
		for (int i = 0; i < 8; i++)
			raw[i] = (BYTE)((fileSize >> (8 * i)) & 0xFF);
		return mac_files_send_contents_response(cliprdr, request->streamId, YES, raw, 8);
	}

	if (!(request->dwFlags & FILECONTENTS_RANGE))
		return mac_files_send_contents_response(cliprdr, request->streamId, NO, NULL, 0);

	const UINT64 position = ((UINT64)request->nPositionHigh << 32) | request->nPositionLow;
	UINT32 want = request->cbRequested;
	if (want > kMaxRangeBytes)
		want = kMaxRangeBytes;
	BYTE *buffer = want ? (BYTE *)malloc(want) : NULL;
	ssize_t got = 0;
	if (buffer)
	{
		const int fd = open([path fileSystemRepresentation], O_RDONLY);
		if (fd >= 0)
		{
			UINT32 total = 0;
			while (total < want)
			{
				const ssize_t n = pread(fd, buffer + total, want - total, (off_t)(position + total));
				if (n <= 0)
					break;
				total += (UINT32)n;
			}
			got = total;
			close(fd);
		}
		else
			got = -1;
	}
	const UINT rc = mac_files_send_contents_response(cliprdr, request->streamId, buffer && got >= 0, buffer,
	                                                 got > 0 ? (UINT32)got : 0);
	free(buffer);
	return rc;
}

/* ───────────── загрузка Windows → Mac ───────────── */

BOOL mac_cliprdr_files_is_group_format(const CLIPRDR_FORMAT *format)
{
	return format && format->formatName && strcmp(format->formatName, MAC_CLIP_FORMAT_FILE_GROUP) == 0;
}

static NSString *mac_files_sanitized_path(NSString *root, const WCHAR *wname)
{
	size_t len = 0;
	while (len < 260 && wname[len])
		len++;
	NSString *name = [NSString stringWithCharacters:(const unichar *)wname length:len];
	NSMutableArray *parts = [NSMutableArray array];
	for (NSString *part in [name componentsSeparatedByString:@"\\"])
	{
		if ([part length] == 0 || [part isEqualToString:@"."])
			continue;
		if ([part isEqualToString:@".."])
			return nil;
		[parts addObject:[part stringByReplacingOccurrencesOfString:@"/" withString:@"_"]];
	}
	if ([parts count] == 0)
		return nil;
	return [root stringByAppendingPathComponent:[parts componentsJoinedByString:@"/"]];
}

static NSString *mac_files_temp_base(void)
{
	return [NSTemporaryDirectory() stringByAppendingPathComponent:@"MacRDP-Clipboard"];
}

static void mac_files_remove_dir(NSString *path)
{
	if (path)
		[[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

static void mac_files_abort(MRDPClipDownload *job)
{
	job->cancelled = YES;
	if (job->fd >= 0)
	{
		close(job->fd);
		job->fd = -1;
	}
	mac_files_remove_dir(job->root);
}

static UINT mac_files_send_request(MRDPClipDownload *job, UINT32 flags, UINT64 position, UINT32 length)
{
	MRDPFileClipState *state = mac_files_state(job->mfc, NO);
	CLIPRDR_FILE_CONTENTS_REQUEST request = WINPR_C_ARRAY_INIT;
	request.common.msgType = CB_FILECONTENTS_REQUEST;
	request.common.msgFlags = 0;
	job->streamId = ++state->nextStream;
	request.streamId = job->streamId;
	request.listIndex = (UINT32)job->index;
	request.dwFlags = flags;
	request.nPositionLow = (UINT32)(position & 0xFFFFFFFFULL);
	request.nPositionHigh = (UINT32)(position >> 32);
	request.cbRequested = length;
	request.haveClipDataId = FALSE;
	const UINT rrc = job->cliprdr->ClientFileContentsRequest(job->cliprdr, &request);
	return rrc;
}

static void mac_files_finish(MRDPClipDownload *job)
{
	NSArray *urls = [[job->topLevel copy] autorelease];
	MRDPView *view = job->mfc ? (MRDPView *)job->mfc->view : nil;
	if ([urls count] > 0 && view)
		[view publishClipboardFileURLs:urls];
}

/* Двигает загрузку вперёд до очередного запроса к серверу или до конца. Вызывается под @synchronized(job). */
static void mac_files_advance(MRDPClipDownload *job)
{
	while (!job->cancelled && job->index < [job->paths count])
	{
		id pathObj = job->paths[job->index];
		if (![pathObj isKindOfClass:[NSString class]])
		{
			job->index++;
			continue;
		}
		NSString *path = pathObj;
		if ([job->isDirs[job->index] boolValue])
		{
			[[NSFileManager defaultManager] createDirectoryAtPath:path
			                          withIntermediateDirectories:YES
			                                           attributes:nil
			                                                error:nil];
			job->index++;
			continue;
		}

		[[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
		                          withIntermediateDirectories:YES
		                                           attributes:nil
		                                                error:nil];
		if (![job->hasSize[job->index] boolValue])
		{
			job->waitingSize = YES;
			if (mac_files_send_request(job, FILECONTENTS_SIZE, 0, 8) != CHANNEL_RC_OK)
				mac_files_abort(job);
			return;
		}
		const UINT64 size = [job->sizes[job->index] unsignedLongLongValue];
		const int fd = open([path fileSystemRepresentation], O_WRONLY | O_CREAT | O_TRUNC, 0644);
		if (fd < 0)
		{
			mac_files_abort(job);
			return;
		}
		if (size == 0)
		{
			close(fd);
			job->index++;
			continue;
		}
		job->fd = fd;
		job->offset = 0;
		const UINT32 chunk = (UINT32)MIN((UINT64)kDownloadChunk, size);
		if (mac_files_send_request(job, FILECONTENTS_RANGE, 0, chunk) != CHANNEL_RC_OK)
			mac_files_abort(job);
		return;
	}
	if (!job->cancelled)
	{
		job->cancelled = YES; /* завершено */
		mac_files_finish(job);
	}
}

UINT mac_cliprdr_files_begin_download(CliprdrClientContext *cliprdr, const BYTE *data, UINT32 size)
{
	mfContext *mfc = cliprdr ? (mfContext *)cliprdr->custom : NULL;
	MRDPFileClipState *state = mac_files_state(mfc, YES);
	if (!state || !data || size == 0)
		return ERROR_INTERNAL_ERROR;

	FILEDESCRIPTORW *array = NULL;
	UINT32 count = 0;
	const UINT plrc = cliprdr_parse_file_list(data, size, &array, &count);
	if (plrc != CHANNEL_RC_OK || !array || count == 0)
	{
		free(array);
		return ERROR_INTERNAL_ERROR;
	}

	MRDPClipDownload *job = [[MRDPClipDownload alloc] init];
	job->cliprdr = cliprdr;
	job->mfc = mfc;
	job->root = [[mac_files_temp_base() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]] copy];
	[[NSFileManager defaultManager] createDirectoryAtPath:job->root
	                          withIntermediateDirectories:YES
	                                           attributes:nil
	                                                error:nil];

	UINT64 total = 0;
	BOOL tooBig = NO;
	NSString *rootReal = [job->root stringByStandardizingPath];
	for (UINT32 i = 0; i < count; i++)
	{
		const FILEDESCRIPTORW *d = &array[i];
		NSString *path = mac_files_sanitized_path(rootReal, d->cFileName);
		const BOOL dir = (d->dwFlags & FD_ATTRIBUTES) && (d->dwFileAttributes & 0x10);
		const BOOL known = (d->dwFlags & FD_FILESIZE) != 0;
		const UINT64 fsize = ((UINT64)d->nFileSizeHigh << 32) | d->nFileSizeLow;
		[job->paths addObject:path ?: (id)[NSNull null]];
		[job->isDirs addObject:@(dir)];
		[job->sizes addObject:@(fsize)];
		[job->hasSize addObject:@(known)];
		if (!dir)
			total += fsize;
		if (path && [[path stringByDeletingLastPathComponent] isEqualToString:rootReal])
			[job->topLevel addObject:[NSURL fileURLWithPath:path isDirectory:dir]];
	}
	free(array);
	if (total > kMaxDownloadBytes)
		tooBig = YES;

	MRDPClipDownload *previous = nil;
	@synchronized(state)
	{
		previous = state->download;
		state->download = tooBig ? nil : [job retain];
	}
	if (previous)
	{
		@synchronized(previous)
		{
			mac_files_abort(previous);
		}
		[previous release];
	}
	/* Старые временные папки (прошлые сеансы) удаляем при первой загрузке. */
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSFileManager *fm = [NSFileManager defaultManager];
		for (NSString *name in [fm contentsOfDirectoryAtPath:mac_files_temp_base() error:nil])
		{
			NSString *p = [mac_files_temp_base() stringByAppendingPathComponent:name];
			NSDate *date = [[fm attributesOfItemAtPath:p error:nil] fileModificationDate];
			if (![p isEqualToString:job->root] && date && -[date timeIntervalSinceNow] > 24 * 3600)
				mac_files_remove_dir(p);
		}
	});

	if (tooBig)
	{
		mac_files_remove_dir(job->root);
		[job release];
		return CHANNEL_RC_OK;
	}

	@synchronized(job)
	{
		mac_files_advance(job);
	}
	[job release];
	return CHANNEL_RC_OK;
}

UINT mac_cliprdr_files_server_contents_response(CliprdrClientContext *cliprdr,
                                                const CLIPRDR_FILE_CONTENTS_RESPONSE *response)
{
	mfContext *mfc = cliprdr ? (mfContext *)cliprdr->custom : NULL;
	MRDPFileClipState *state = mac_files_state(mfc, NO);
	if (!state || !response)
		return CHANNEL_RC_OK;

	MRDPClipDownload *job = nil;
	@synchronized(state)
	{
		job = [state->download retain];
	}
	if (!job)
		return CHANNEL_RC_OK;

	@synchronized(job)
	{
		if (job->cancelled || response->streamId != job->streamId)
		{
			[job release];
			return CHANNEL_RC_OK;
		}
		if (response->common.msgFlags & CB_RESPONSE_FAIL)
		{
			mac_files_abort(job);
		}
		else if (job->waitingSize)
		{
			job->waitingSize = NO;
			UINT64 size = 0;
			if (response->requestedData && response->cbRequested >= 8)
				for (int i = 0; i < 8; i++)
					size |= (UINT64)response->requestedData[i] << (8 * i);
			job->sizes[job->index] = @(size);
			job->hasSize[job->index] = @YES;
			mac_files_advance(job);
		}
		else if (job->fd >= 0)
		{
			const UINT64 expected = [job->sizes[job->index] unsignedLongLongValue];
			const UINT32 len = response->cbRequested;
			if (len == 0 || !response->requestedData ||
			    pwrite(job->fd, response->requestedData, len, (off_t)job->offset) != (ssize_t)len)
			{
				mac_files_abort(job);
			}
			else
			{
				job->offset += len;
				if (job->offset >= expected)
				{
					close(job->fd);
					job->fd = -1;
					job->index++;
					mac_files_advance(job);
				}
				else
				{
					const UINT32 chunk = (UINT32)MIN((UINT64)kDownloadChunk, expected - job->offset);
					if (mac_files_send_request(job, FILECONTENTS_RANGE, job->offset, chunk) != CHANNEL_RC_OK)
						mac_files_abort(job);
				}
			}
		}
	}
	[job release];
	return CHANNEL_RC_OK;
}

void mac_cliprdr_files_shutdown(mfContext *mfc)
{
	if (!mfc)
		return;
	MRDPFileClipState *state = nil;
	@synchronized(gStateGuard ?: (gStateGuard = [[NSObject alloc] init]))
	{
		state = (MRDPFileClipState *)mfc->fileClip;
		mfc->fileClip = NULL;
	}
	if (!state)
		return;
	MRDPClipDownload *job = nil;
	@synchronized(state)
	{
		job = state->download;
		state->download = nil;
	}
	if (job)
	{
		@synchronized(job)
		{
			job->cancelled = YES;
			if (job->fd >= 0)
			{
				close(job->fd);
				job->fd = -1;
			}
		}
		[job release];
	}
	[state release];
}
