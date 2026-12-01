/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * X11 Client Interface
 *
 * Copyright 2013 Marc-Andre Moreau <marcandre.moreau@gmail.com>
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

#include <freerdp/config.h>

#include "mfreerdp.h"

#include <winpr/assert.h>

#include <freerdp/constants.h>
#include <freerdp/utils/signal.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/aad_helper.h>

#include "MRDPView.h"

/**
 * Client Interface
 */

static BOOL mfreerdp_client_global_init(void)
{
	freerdp_handle_signals();
	return TRUE;
}

static void mfreerdp_client_global_uninit(void)
{
}

static int mfreerdp_client_start(rdpContext *context)
{
	MRDPView *view;
	mfContext *mfc = (mfContext *)context;

	if (mfc->view == nullptr)
	{
		// view not specified beforehand. Create view dynamically
		mfc->view = [[MRDPView alloc]
		    initWithFrame:NSMakeRect(
		                      0, 0,
		                      freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth),
		                      freerdp_settings_get_uint32(context->settings,
		                                                  FreeRDP_DesktopHeight))];
		mfc->view_ownership = TRUE;
	}

	view = (MRDPView *)mfc->view;
	return [view rdpStart:context];
}

static int mfreerdp_client_stop(rdpContext *context)
{
	mfContext *mfc = (mfContext *)context;
	MRDPView *view = nullptr;
	BOOL viewOwnership = FALSE;
	if (mfc && mfc->view)
		[(MRDPView *)mfc->view waitForMetalWorkToFinish];
	freerdp_client_common_stop(context);

	if (mfc->view_ownership && mfc->view)
	{
		view = (MRDPView *)mfc->view;
		viewOwnership = TRUE;
	}

	/* Detach the raw context pointer before releasing an owned view. This
	 * prevents shutdown callbacks from observing a half-destroyed view. */
	mfc->view = nil;
	mfc->view_ownership = FALSE;

	if (viewOwnership)
	{
		[view releaseResources];
		[view release];
	}

	return 0;
}

static BOOL mfreerdp_client_new(freerdp *instance, rdpContext *context)
{
	mfContext *mfc;

	WINPR_ASSERT(instance);

	mfc = (mfContext *)instance->context;
	WINPR_ASSERT(mfc);

	mfc->stopEvent = CreateEvent(nullptr, TRUE, FALSE, nullptr);
	if (!mfc->stopEvent)
		return FALSE;
	context->instance->PreConnect = mac_pre_connect;
	context->instance->PostConnect = mac_post_connect;
	context->instance->PostDisconnect = mac_post_disconnect;
	context->instance->AuthenticateEx = mac_authenticate_ex;
	context->instance->VerifyCertificateEx = mac_verify_certificate_ex;
	context->instance->VerifyChangedCertificateEx = mac_verify_changed_certificate_ex;
	context->instance->LogonErrorInfo = mac_logon_error_info;
	instance->GetAccessToken = client_failsafe_get_access_token;
	return TRUE;
}

static void mfreerdp_client_free(freerdp *instance, rdpContext *context)
{
	mfContext *mfc;

	if (!instance || !context)
		return;

	mfc = (mfContext *)instance->context;
	(void)CloseHandle(mfc->stopEvent);
}

static void mf_scale_mouse_coordinates(mfContext *mfc, UINT16 *px, UINT16 *py)
{
	if (!mfc || !px || !py)
		return;

	UINT16 x = *px;
	UINT16 y = *py;
	MRDPView *view = (MRDPView *)mfc->view;
	double ww = view ? [view bounds].size.width : (double)mfc->client_width;
	double wh = view ? [view bounds].size.height : (double)mfc->client_height;
	double dw = (double)freerdp_settings_get_uint32(mfc->common.context.settings, FreeRDP_DesktopWidth);
	double dh = (double)freerdp_settings_get_uint32(mfc->common.context.settings, FreeRDP_DesktopHeight);

	if (dw <= 0 || dh <= 0 || ww <= 0 || wh <= 0)
		return;

	if (!freerdp_settings_get_bool(mfc->common.context.settings, FreeRDP_SmartSizing))
	{
		y = y + mfc->yCurrentScroll;
		x = x + mfc->xCurrentScroll;

		y -= (dh - wh);
		x -= (dw - ww);
	}
	else
	{
		double scaleX = ww / dw;
		double scaleY = wh / dh;

		if (fabs(scaleX - scaleY) < 0.005)
		{
			double mappedX = (double)x / scaleX;
			double mappedY = (double)y / scaleY;

			if (mappedX < 0)
				mappedX = 0;
			if (mappedX >= dw)
				mappedX = dw - 1;
			if (mappedY < 0)
				mappedY = 0;
			if (mappedY >= dh)
				mappedY = dh - 1;

			x = (UINT16)mappedX;
			y = (UINT16)mappedY;
		}
		else
		{
			// Aspect Fit mapping matching drawRect:
			double scale = (scaleX < scaleY) ? scaleX : scaleY;
			double drawW = dw * scale;
			double drawH = dh * scale;
			double drawX = (ww - drawW) / 2.0;
			double drawY = (wh - drawH) / 2.0;

			double localX = (double)x - drawX;
			double localY = (double)y - drawY;

			double mappedX = localX / scale;
			double mappedY = localY / scale;

			if (mappedX < 0)
				mappedX = 0;
			if (mappedX >= dw)
				mappedX = dw - 1;
			if (mappedY < 0)
				mappedY = 0;
			if (mappedY >= dh)
				mappedY = dh - 1;

			x = (UINT16)mappedX;
			y = (UINT16)mappedY;
		}
	}

	*px = x;
	*py = y;
}

void mf_scale_mouse_event(void *context, UINT16 flags, UINT16 x, UINT16 y)
{
	mfContext *mfc = (mfContext *)context;
	MRDPView *view = (MRDPView *)mfc->view;
	// Convert to windows coordinates
	y = [view frame].size.height - y;

	if ((flags & (PTR_FLAGS_WHEEL | PTR_FLAGS_HWHEEL)) == 0)
		mf_scale_mouse_coordinates(mfc, &x, &y);
	freerdp_client_send_button_event(&mfc->common, FALSE, flags, x, y);
}

void mf_scale_mouse_event_ex(void *context, UINT16 flags, UINT16 x, UINT16 y)
{
	mfContext *mfc = (mfContext *)context;
	MRDPView *view = (MRDPView *)mfc->view;
	// Convert to windows coordinates
	y = [view frame].size.height - y;

	mf_scale_mouse_coordinates(mfc, &x, &y);
	freerdp_client_send_extended_button_event(&mfc->common, FALSE, flags, x, y);
}

void mf_press_mouse_button(void *context, int button, int x, int y, BOOL down)
{
	UINT16 flags = 0;
	UINT16 xflags = 0;

	if (down)
	{
		flags |= PTR_FLAGS_DOWN;
		xflags |= PTR_XFLAGS_DOWN;
	}

	switch (button)
	{
		case 0:
			mf_scale_mouse_event(context, flags | PTR_FLAGS_BUTTON1, x, y);
			break;

		case 1:
			mf_scale_mouse_event(context, flags | PTR_FLAGS_BUTTON2, x, y);
			break;

		case 2:
			mf_scale_mouse_event(context, flags | PTR_FLAGS_BUTTON3, x, y);
			break;

		case 3:
			mf_scale_mouse_event_ex(context, xflags | PTR_XFLAGS_BUTTON1, x, y);
			break;

		case 4:
			mf_scale_mouse_event_ex(context, xflags | PTR_XFLAGS_BUTTON2, x, y);
			break;

		default:
			break;
	}
}

int RdpClientEntry(RDP_CLIENT_ENTRY_POINTS *pEntryPoints)
{
	WINPR_ASSERT(pEntryPoints);

	pEntryPoints->Version = 1;
	pEntryPoints->Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	pEntryPoints->GlobalInit = mfreerdp_client_global_init;
	pEntryPoints->GlobalUninit = mfreerdp_client_global_uninit;
	pEntryPoints->ContextSize = sizeof(mfContext);
	pEntryPoints->ClientNew = mfreerdp_client_new;
	pEntryPoints->ClientFree = mfreerdp_client_free;
	pEntryPoints->ClientStart = mfreerdp_client_start;
	pEntryPoints->ClientStop = mfreerdp_client_stop;
	return 0;
}
