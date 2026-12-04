/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 *
 * Copyright 2014 Marc-Andre Moreau <marcandre.moreau@gmail.com>
 * Copyright 2015 Thincast Technologies GmbH
 * Copyright 2015 DI (FH) Martin Haimberger <martin.haimberger@thincast.com>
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

#import "Clipboard.h"
#import "MRDPView.h"
#import "ClipboardFiles.h"

static void mac_clipboard_lock(mfContext *mfc)
{
	MRDPView *view = mfc ? (MRDPView *)mfc->view : nil;
	if (view)
		[view lockClipboard];
}

static void mac_clipboard_unlock(mfContext *mfc)
{
	MRDPView *view = mfc ? (MRDPView *)mfc->view : nil;
	if (view)
		[view unlockClipboard];
}

static BOOL mac_clipboard_is_image_format(const char *formatName)
{
	return formatName && (strncmp(formatName, "image/", 6) == 0);
}

int mac_cliprdr_send_client_format_list(CliprdrClientContext *cliprdr)
{
	UINT32 formatId;
	UINT32 numFormats;
	UINT32 *pFormatIds;
	const char *formatName;
	CLIPRDR_FORMAT *formats;
	UINT32 advertisedFormats = 0;
	CLIPRDR_FORMAT_LIST formatList = WINPR_C_ARRAY_INIT;

	WINPR_ASSERT(cliprdr);
	mfContext *mfc = (mfContext *)cliprdr->custom;
	WINPR_ASSERT(mfc);
	mac_clipboard_lock(mfc);
	if (!mfc->clipboard || !mfc->cliprdr)
	{
		mac_clipboard_unlock(mfc);
		return -1;
	}

	if (mac_cliprdr_files_local_active(mfc))
	{
		/* В буфере Mac лежат файлы: объявляем серверу список файлов и их содержимое. */
		UINT32 groupId = 0;
		UINT32 contentsId = 0;
		const UINT32 idCount = mac_cliprdr_files_format_ids(mfc, &groupId, &contentsId);
		if (idCount == 2)
		{
			CLIPRDR_FORMAT fileFormats[2] = WINPR_C_ARRAY_INIT;
			fileFormats[0].formatId = groupId;
			fileFormats[0].formatName = (char *)MAC_CLIP_FORMAT_FILE_GROUP;
			fileFormats[1].formatId = contentsId;
			fileFormats[1].formatName = (char *)MAC_CLIP_FORMAT_FILE_CONTENTS;
			CLIPRDR_FORMAT_LIST fileList = WINPR_C_ARRAY_INIT;
			fileList.common.msgType = CB_FORMAT_LIST;
			fileList.numFormats = 2;
			fileList.formats = fileFormats;
			mfc->cliprdr->ClientFormatList(mfc->cliprdr, &fileList);
			mac_clipboard_unlock(mfc);
			return 1;
		}
	}

	pFormatIds = nullptr;
	numFormats = ClipboardGetFormatIds(mfc->clipboard, &pFormatIds);
	if (numFormats > 0 && !pFormatIds)
	{
		mac_clipboard_unlock(mfc);
		return -1;
	}

	formats = numFormats > 0 ? (CLIPRDR_FORMAT *)calloc(numFormats, sizeof(CLIPRDR_FORMAT)) : nullptr;

	if (numFormats > 0 && !formats)
	{
		free(pFormatIds);
		mac_clipboard_unlock(mfc);
		return -1;
	}

	for (UINT32 index = 0; index < numFormats; index++)
	{
		formatId = pFormatIds[index];
		formatName = ClipboardGetFormatName(mfc->clipboard, formatId);
		/* FreeRDP's current CF_DIBV5 synthesizer does not produce a valid
		 * DIBV5 from the macOS PNG representation. Advertise CF_DIB instead;
		 * Windows clients accept it and the conversion path is well-tested. */
		if (numFormats > 0 && mac_clipboard_is_image_format(ClipboardGetFormatName(mfc->clipboard, pFormatIds[0])) &&
		    formatId == CF_DIBV5)
			continue;

		formats[advertisedFormats].formatId = formatId;
		formats[advertisedFormats].formatName = nullptr;

		if ((formatId > CF_MAX) && formatName)
			formats[advertisedFormats].formatName = _strdup(formatName);

		advertisedFormats++;
	}

	formatList.common.msgFlags = 0;
	formatList.numFormats = advertisedFormats;
	formatList.formats = formats;
	formatList.common.msgType = CB_FORMAT_LIST;

	mfc->cliprdr->ClientFormatList(mfc->cliprdr, &formatList);

	for (UINT32 index = 0; index < advertisedFormats; index++)
	{
		free(formats[index].formatName);
	}

	free(pFormatIds);
	free(formats);
	mac_clipboard_unlock(mfc);

	return 1;
}

static int mac_cliprdr_send_client_format_list_response(CliprdrClientContext *cliprdr, BOOL status)
{
	CLIPRDR_FORMAT_LIST_RESPONSE formatListResponse;

	formatListResponse.common.msgType = CB_FORMAT_LIST_RESPONSE;
	formatListResponse.common.msgFlags = status ? CB_RESPONSE_OK : CB_RESPONSE_FAIL;
	formatListResponse.common.dataLen = 0;

	cliprdr->ClientFormatListResponse(cliprdr, &formatListResponse);

	return 1;
}

static UINT mac_cliprdr_send_client_format_data_request(CliprdrClientContext *cliprdr,
                                                        UINT32 formatId)
{
	CLIPRDR_FORMAT_DATA_REQUEST formatDataRequest = WINPR_C_ARRAY_INIT;
	WINPR_ASSERT(cliprdr);

	if (formatId == 0)
		return CHANNEL_RC_OK;

	mfContext *mfc = (mfContext *)cliprdr->custom;
	WINPR_ASSERT(mfc);
	mac_clipboard_lock(mfc);
	if (!mfc->clipboardRequestEvent || !mfc->cliprdr)
	{
		mac_clipboard_unlock(mfc);
		return ERROR_INTERNAL_ERROR;
	}

	formatDataRequest.common.msgType = CB_FORMAT_DATA_REQUEST;
	formatDataRequest.common.msgFlags = 0;

	formatDataRequest.requestedFormatId = formatId;
	mfc->requestedFormatId = formatId;
	(void)ResetEvent(mfc->clipboardRequestEvent);

	const UINT rc = cliprdr->ClientFormatDataRequest(cliprdr, &formatDataRequest);
	mac_clipboard_unlock(mfc);
	return rc;
}

static int mac_cliprdr_send_client_capabilities(CliprdrClientContext *cliprdr)
{
	CLIPRDR_CAPABILITIES capabilities;
	CLIPRDR_GENERAL_CAPABILITY_SET generalCapabilitySet;

	capabilities.cCapabilitiesSets = 1;
	capabilities.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&(generalCapabilitySet);

	generalCapabilitySet.capabilitySetType = CB_CAPSTYPE_GENERAL;
	generalCapabilitySet.capabilitySetLength = 12;

	generalCapabilitySet.version = CB_CAPS_VERSION_2;
	generalCapabilitySet.generalFlags =
	    CB_USE_LONG_FORMAT_NAMES | CB_STREAM_FILECLIP_ENABLED | CB_FILECLIP_NO_FILE_PATHS;

	cliprdr->ClientCapabilities(cliprdr, &capabilities);

	return 1;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT mac_cliprdr_monitor_ready(CliprdrClientContext *cliprdr,
                                      const CLIPRDR_MONITOR_READY *monitorReady)
{
	mfContext *mfc = (mfContext *)cliprdr->custom;
	WINPR_ASSERT(mfc);
	mac_clipboard_lock(mfc);

	mfc->clipboardSync = TRUE;
	mac_cliprdr_send_client_capabilities(cliprdr);
	mac_cliprdr_send_client_format_list(cliprdr);
	mac_clipboard_unlock(mfc);

	return CHANNEL_RC_OK;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT mac_cliprdr_server_capabilities(CliprdrClientContext *cliprdr,
                                            const CLIPRDR_CAPABILITIES *capabilities)
{
	CLIPRDR_CAPABILITY_SET *capabilitySet;
	mfContext *mfc = (mfContext *)cliprdr->custom;
	WINPR_ASSERT(mfc);
	mac_clipboard_lock(mfc);

	for (UINT32 index = 0; index < capabilities->cCapabilitiesSets; index++)
	{
		capabilitySet = &(capabilities->capabilitySets[index]);

		if ((capabilitySet->capabilitySetType == CB_CAPSTYPE_GENERAL) &&
		    (capabilitySet->capabilitySetLength >= CB_CAPSTYPE_GENERAL_LEN))
		{
			CLIPRDR_GENERAL_CAPABILITY_SET *generalCapabilitySet =
			    (CLIPRDR_GENERAL_CAPABILITY_SET *)capabilitySet;

			mfc->clipboardCapabilities = generalCapabilitySet->generalFlags;
			break;
		}
	}

	mac_clipboard_unlock(mfc);
	return CHANNEL_RC_OK;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT mac_cliprdr_server_format_list(CliprdrClientContext *cliprdr,
                                           const CLIPRDR_FORMAT_LIST *formatList)
{
	WINPR_ASSERT(cliprdr);

	mfContext *mfc = (mfContext *)cliprdr->custom;
	WINPR_ASSERT(mfc);
	mac_clipboard_lock(mfc);
	if (!mfc->clipboard)
	{
		mac_clipboard_unlock(mfc);
		return ERROR_INTERNAL_ERROR;
	}

	if (mfc->serverFormats)
	{
		for (UINT32 index = 0; index < mfc->numServerFormats; index++)
		{
			free(mfc->serverFormats[index].formatName);
		}

		free(mfc->serverFormats);
		mfc->serverFormats = nullptr;
		mfc->numServerFormats = 0;
	}

	if (formatList->numFormats < 1)
	{
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_OK;
	}

	mfc->numServerFormats = formatList->numFormats;
	mfc->serverFormats = (CLIPRDR_FORMAT *)calloc(mfc->numServerFormats, sizeof(CLIPRDR_FORMAT));

	if (!mfc->serverFormats)
	{
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_NO_MEMORY;
	}

	for (UINT32 index = 0; index < mfc->numServerFormats; index++)
	{
		mfc->serverFormats[index].formatId = formatList->formats[index].formatId;
		mfc->serverFormats[index].formatName = nullptr;

		if (formatList->formats[index].formatName)
			mfc->serverFormats[index].formatName = _strdup(formatList->formats[index].formatName);
	}

	mac_cliprdr_send_client_format_list_response(cliprdr, TRUE);

	for (UINT32 index = 0; index < mfc->numServerFormats; index++)
	{
		if (mac_cliprdr_files_is_group_format(&mfc->serverFormats[index]))
		{
			/* На сервере скопированы файлы: запрашиваем их список, дальше загрузка. */
			const UINT fileRc = mac_cliprdr_send_client_format_data_request(
			    cliprdr, mfc->serverFormats[index].formatId);
			mac_clipboard_unlock(mfc);
			return fileRc;
		}
	}

	uint32_t unicodeFormatId = 0;
	uint32_t legacyTextFormatId = 0;
	uint32_t dibFormatId = 0;
	uint32_t dibV5FormatId = 0;
	uint32_t pngFormatId = 0;
	for (UINT32 index = 0; index < mfc->numServerFormats; index++)
	{
		const CLIPRDR_FORMAT *format = &(mfc->serverFormats[index]);

		if (format->formatId == CF_UNICODETEXT)
			unicodeFormatId = format->formatId;
		else if (format->formatId == CF_OEMTEXT)
		{
			if (legacyTextFormatId == 0)
				legacyTextFormatId = CF_OEMTEXT;
		}
		else if (format->formatId == CF_TEXT)
		{
			if (legacyTextFormatId == 0)
				legacyTextFormatId = CF_TEXT;
		}
		else if (format->formatId == CF_DIB)
		{
			if (dibFormatId == 0)
				dibFormatId = format->formatId;
		}
		else if (format->formatId == CF_DIBV5)
		{
			if (dibV5FormatId == 0)
				dibV5FormatId = format->formatId;
		}
		else if (format->formatName && (strcmp(format->formatName, "image/png") == 0 || strcmp(format->formatName, "PNG") == 0))
		{
			if (pngFormatId == 0)
				pngFormatId = format->formatId;
		}
	}

	const uint32_t formatId = unicodeFormatId ? unicodeFormatId
	                                          : (legacyTextFormatId ? legacyTextFormatId
                                                                 : (dibFormatId ? dibFormatId
                                                                                : (pngFormatId ? pngFormatId
                                                                                               : dibV5FormatId)));
	const UINT rc = mac_cliprdr_send_client_format_data_request(cliprdr, formatId);
	mac_clipboard_unlock(mfc);
	return rc;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT
mac_cliprdr_server_format_list_response(CliprdrClientContext *cliprdr,
                                        const CLIPRDR_FORMAT_LIST_RESPONSE *formatListResponse)
{
	return CHANNEL_RC_OK;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT
mac_cliprdr_server_lock_clipboard_data(CliprdrClientContext *cliprdr,
                                       const CLIPRDR_LOCK_CLIPBOARD_DATA *lockClipboardData)
{
	return CHANNEL_RC_OK;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT
mac_cliprdr_server_unlock_clipboard_data(CliprdrClientContext *cliprdr,
                                         const CLIPRDR_UNLOCK_CLIPBOARD_DATA *unlockClipboardData)
{
	return CHANNEL_RC_OK;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT
mac_cliprdr_server_format_data_request(CliprdrClientContext *cliprdr,
                                       const CLIPRDR_FORMAT_DATA_REQUEST *formatDataRequest)
{
	BYTE *data;
	UINT32 size;
	UINT32 formatId;
	CLIPRDR_FORMAT_DATA_RESPONSE response = WINPR_C_ARRAY_INIT;

	WINPR_ASSERT(cliprdr);

	mfContext *mfc = (mfContext *)cliprdr->custom;
	WINPR_ASSERT(mfc);
	mac_clipboard_lock(mfc);
	if (!mfc->clipboard)
	{
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_OK;
	}

	formatId = formatDataRequest->requestedFormatId;
	if (mac_cliprdr_files_answer_format_request(cliprdr, formatId))
	{
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_OK;
	}
	data = (BYTE *)ClipboardGetData(mfc->clipboard, formatId, &size);

	response.common.msgFlags = CB_RESPONSE_OK;
	response.common.dataLen = size;
	response.requestedFormatData = data;

	if (!data)
	{
		response.common.msgFlags = CB_RESPONSE_FAIL;
		response.common.dataLen = 0;
		response.requestedFormatData = nullptr;
	}

	cliprdr->ClientFormatDataResponse(cliprdr, &response);

	free(data);
	mac_clipboard_unlock(mfc);

	return CHANNEL_RC_OK;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT
mac_cliprdr_server_format_data_response(CliprdrClientContext *cliprdr,
                                        const CLIPRDR_FORMAT_DATA_RESPONSE *formatDataResponse)
{
	UINT32 formatId;
	CLIPRDR_FORMAT *format = nullptr;
	mfContext *mfc = (mfContext *)cliprdr->custom;
	if (!mfc)
		return CHANNEL_RC_OK; /* не рвём сеанс из-за сбоя буфера */
	mac_clipboard_lock(mfc);
	MRDPView *view = (MRDPView *)mfc->view;
	if (!view)
	{
		if (mfc->clipboardRequestEvent)
			(void)SetEvent(mfc->clipboardRequestEvent);
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_OK; /* не рвём сеанс из-за сбоя буфера */
	}

	if (formatDataResponse->common.msgFlags & CB_RESPONSE_FAIL)
	{
		if (mfc->clipboardRequestEvent)
			(void)SetEvent(mfc->clipboardRequestEvent);
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_OK; /* не рвём сеанс из-за сбоя буфера */
	}

	for (UINT32 index = 0; index < mfc->numServerFormats; index++)
	{
		if (mfc->serverFormats && mfc->requestedFormatId == mfc->serverFormats[index].formatId)
			format = &(mfc->serverFormats[index]);
	}

	if (!format)
	{
		if (mfc->clipboardRequestEvent)
			(void)SetEvent(mfc->clipboardRequestEvent);
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_OK; /* не рвём сеанс из-за сбоя буфера */
	}

	if (!mfc->clipboard)
	{
		if (mfc->clipboardRequestEvent)
			(void)SetEvent(mfc->clipboardRequestEvent);
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_OK; /* не рвём сеанс из-за сбоя буфера */
	}

	if (mac_cliprdr_files_is_group_format(format))
	{
		const UINT fileRc = mac_cliprdr_files_begin_download(
		    cliprdr, formatDataResponse->requestedFormatData, formatDataResponse->common.dataLen);
		if (mfc->clipboardRequestEvent)
			(void)SetEvent(mfc->clipboardRequestEvent);
		mac_clipboard_unlock(mfc);
		return fileRc;
	}

	if (format->formatName)
		formatId = ClipboardRegisterFormat(mfc->clipboard, format->formatName);
	else
		formatId = format->formatId;

	const size_t size = formatDataResponse->common.dataLen;

	if (!ClipboardSetData(mfc->clipboard, formatId, formatDataResponse->requestedFormatData,
	                     (UINT32)size))
	{
		if (mfc->clipboardRequestEvent)
			(void)SetEvent(mfc->clipboardRequestEvent);
		mac_clipboard_unlock(mfc);
		return CHANNEL_RC_OK; /* не рвём сеанс из-за сбоя буфера */
	}

	if (mfc->clipboardRequestEvent)
		(void)SetEvent(mfc->clipboardRequestEvent);

	if ((formatId == CF_TEXT) || (formatId == CF_OEMTEXT) || (formatId == CF_UNICODETEXT))
	{
		formatId = ClipboardRegisterFormat(mfc->clipboard, "text/plain");

		UINT32 dstSize = 0;
		char *data = ClipboardGetData(mfc->clipboard, formatId, &dstSize);
		if (data && dstSize > 0)
		{
			dstSize = strnlen(data, dstSize); /* we need the size without the null terminator */
			NSString *str = [[[NSString alloc] initWithBytes:data
		                                             length:dstSize
		                                           encoding:NSUTF8StringEncoding] autorelease];
			[view publishClipboardString:str];
		}
		free(data);
	}
	else if ((formatId == CF_DIB) || (formatId == CF_DIBV5) ||
	         (format->formatName && (strcmp(format->formatName, "image/png") == 0 || strcmp(format->formatName, "PNG") == 0)))
	{
		UINT32 pngFormatId = ClipboardRegisterFormat(mfc->clipboard, "image/png");
		UINT32 dstSize = 0;
		char *data = (char *)ClipboardGetData(mfc->clipboard, pngFormatId, &dstSize);
		if (data && dstSize > 0)
		{
			NSData *nsData = [NSData dataWithBytes:data length:dstSize];
			free(data);
			[view publishClipboardPNGData:nsData];
		}
		else
			free(data);
	}

	mac_clipboard_unlock(mfc);
	return CHANNEL_RC_OK;
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT
mac_cliprdr_server_file_contents_request(CliprdrClientContext *cliprdr,
                                         const CLIPRDR_FILE_CONTENTS_REQUEST *fileContentsRequest)
{
	return mac_cliprdr_files_server_contents_request(cliprdr, fileContentsRequest);
}

/**
 * Function description
 *
 * @return 0 on success, otherwise a Win32 error code
 */
static UINT mac_cliprdr_server_file_contents_response(
    CliprdrClientContext *cliprdr, const CLIPRDR_FILE_CONTENTS_RESPONSE *fileContentsResponse)
{
	return mac_cliprdr_files_server_contents_response(cliprdr, fileContentsResponse);
}

void mac_cliprdr_init(mfContext *mfc, CliprdrClientContext *cliprdr)
{
	if (!mfc || !cliprdr)
		return;

	mac_clipboard_lock(mfc);
	cliprdr->custom = (void *)mfc;
	mfc->cliprdr = cliprdr;

	mfc->clipboard = ClipboardCreate();
	if (!mfc->clipboard)
	{
		cliprdr->custom = nullptr;
		mfc->cliprdr = nullptr;
		mac_clipboard_unlock(mfc);
		return;
	}

	mfc->clipboardRequestEvent = CreateEvent(nullptr, TRUE, FALSE, nullptr);
	if (!mfc->clipboardRequestEvent)
	{
		ClipboardDestroy(mfc->clipboard);
		mfc->clipboard = nullptr;
		cliprdr->custom = nullptr;
		mfc->cliprdr = nullptr;
		mac_clipboard_unlock(mfc);
		return;
	}

	cliprdr->MonitorReady = mac_cliprdr_monitor_ready;
	cliprdr->ServerCapabilities = mac_cliprdr_server_capabilities;
	cliprdr->ServerFormatList = mac_cliprdr_server_format_list;
	cliprdr->ServerFormatListResponse = mac_cliprdr_server_format_list_response;
	cliprdr->ServerLockClipboardData = mac_cliprdr_server_lock_clipboard_data;
	cliprdr->ServerUnlockClipboardData = mac_cliprdr_server_unlock_clipboard_data;
	cliprdr->ServerFormatDataRequest = mac_cliprdr_server_format_data_request;
	cliprdr->ServerFormatDataResponse = mac_cliprdr_server_format_data_response;
	cliprdr->ServerFileContentsRequest = mac_cliprdr_server_file_contents_request;
	cliprdr->ServerFileContentsResponse = mac_cliprdr_server_file_contents_response;
	mac_clipboard_unlock(mfc);
}

void mac_cliprdr_uninit(mfContext *mfc, CliprdrClientContext *cliprdr)
{
	if (!mfc)
		return;

	mac_cliprdr_files_shutdown(mfc);
	mac_clipboard_lock(mfc);
	mfc->clipboardSync = FALSE;
	mfc->requestedFormatId = 0;
	if (cliprdr)
		cliprdr->custom = nullptr;
	if (mfc->cliprdr == cliprdr)
		mfc->cliprdr = nullptr;

	if (mfc->clipboard)
	{
		ClipboardDestroy(mfc->clipboard);
		mfc->clipboard = nullptr;
	}
	if (mfc->clipboardRequestEvent)
	{
		(void)CloseHandle(mfc->clipboardRequestEvent);
		mfc->clipboardRequestEvent = nullptr;
	}
	if (mfc->serverFormats)
	{
		for (UINT32 index = 0; index < mfc->numServerFormats; index++)
			free(mfc->serverFormats[index].formatName);
		free(mfc->serverFormats);
		mfc->serverFormats = nullptr;
		mfc->numServerFormats = 0;
	}
	mac_clipboard_unlock(mfc);
}
