/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * MacFreeRDP
 *
 * Copyright 2012 Thomas Goddard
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

#include <winpr/windows.h>

#include "mf_client.h"
#import "mfreerdp.h"
#import "MRDPView.h"
#import "MRDPCursor.h"
#import "Clipboard.h"
#import "ClipboardFiles.h"
#import "PasswordDialog.h"
#import "CertificateDialog.h"
#import "MacRDPPerf.h"

#include <winpr/crt.h>
#include <winpr/assert.h>
#include <winpr/input.h>
#include <winpr/synch.h>
#include <winpr/sysinfo.h>
#include <math.h>

#include <freerdp/constants.h>

#import "freerdp/freerdp.h"
#import "freerdp/types.h"
#import "freerdp/config.h"
#import "freerdp/channels/channels.h"
#import "freerdp/gdi/gdi.h"
#import "freerdp/gdi/dc.h"
#import "freerdp/gdi/region.h"
#import "freerdp/graphics.h"
#import "freerdp/client/file.h"
#import "freerdp/client/cmdline.h"
#import "freerdp/log.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#define TAG CLIENT_TAG("mac")

static NSString *const MacRDPMetalShaderSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct MacRDPVertex { float2 position; float2 texCoord; };\n"
     "struct MacRDPVertexOut { float4 position [[position]]; float2 texCoord; };\n"
     "vertex MacRDPVertexOut macrdp_vertex(const device MacRDPVertex* vertices [[buffer(0)]], "
     "uint vertexId [[vertex_id]]) {\n"
     "    MacRDPVertexOut output;\n"
     "    output.position = float4(vertices[vertexId].position, 0.0, 1.0);\n"
     "    output.texCoord = vertices[vertexId].texCoord;\n"
     "    return output;\n"
     "}\n"
     "fragment half4 macrdp_fragment(MacRDPVertexOut input [[stage_in]], "
     "texture2d<half> framebuffer [[texture(0)]], sampler framebufferSampler [[sampler(0)]]) {\n"
     "    const half4 color = framebuffer.sample(framebufferSampler, input.texCoord);\n"
     "    return half4(color.rgb, 1.0h);\n"
     "}\n";

static BOOL mf_Pointer_New(rdpContext *context, rdpPointer *pointer);
static void mf_Pointer_Free(rdpContext *context, rdpPointer *pointer);
static BOOL mf_Pointer_Set(rdpContext *context, rdpPointer *pointer);
static BOOL mf_Pointer_SetNull(rdpContext *context);
static BOOL mf_Pointer_SetDefault(rdpContext *context);
static BOOL mf_Pointer_SetPosition(rdpContext *context, UINT32 x, UINT32 y);

static BOOL mac_begin_paint(rdpContext *context);
static BOOL mac_end_paint(rdpContext *context);
static BOOL mac_desktop_resize(rdpContext *context);

static void input_activity_cb(freerdp *instance);

static /* Обрыв без причины от сервера: выход/отключение пользователем и ошибки входа не считаются. */
static BOOL mac_session_dropped(freerdp *instance)
{
	const UINT32 info = freerdp_error_info(instance);
	if (info != ERRINFO_NONE && info != ERRINFO_SUCCESS)
		return FALSE;
	const UINT32 err = freerdp_get_last_error(instance->context);
	switch (err)
	{
		case FREERDP_ERROR_AUTHENTICATION_FAILED:
		case FREERDP_ERROR_INSUFFICIENT_PRIVILEGES:
		case FREERDP_ERROR_CONNECT_CANCELLED:
		case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
		case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
		case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
		case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
		case FREERDP_ERROR_CONNECT_CLIENT_REVOKED:
			return FALSE;
		default:
			break;
	}
	return freerdp_settings_get_bool(instance->context->settings, FreeRDP_AutoReconnectionEnabled);
}

static void mac_reconnect_status(MRDPView *view, NSString *text)
{
	dispatch_async(dispatch_get_main_queue(), ^{
		NSWindow *window = [view window];
		if ([window respondsToSelector:@selector(setSubtitle:)])
			window.subtitle = text ? text : @"";
	});
}

/* Повторяет подключение с паузами, пока не получится, не кончатся попытки или не нажмут «Отключить». */
static BOOL mac_reconnect_session(rdpContext *context, MRDPView *view)
{
	mfContext *mfc = (mfContext *)context;
	freerdp *instance = context->instance;
	UINT32 maxRetries = freerdp_settings_get_uint32(context->settings, FreeRDP_AutoReconnectMaxRetries);
	if (maxRetries == 0)
		maxRetries = 20;

	[view setIs_connected:0];
	for (UINT32 attempt = 1; attempt <= maxRetries; attempt++)
	{
		mac_reconnect_status(view, [NSString stringWithFormat:@"Нет связи. Переподключение… (%u/%u)",
		                                                      attempt, maxRetries]);
		/* Пауза 2 с, прерывается нажатием «Отключить». */
		if (WaitForSingleObject(mfc->stopEvent, 2000) == WAIT_OBJECT_0)
			return FALSE;
		if (freerdp_reconnect(instance))
		{
			mac_reconnect_status(view, nil);
			return TRUE;
		}
		if (!mac_session_dropped(instance))
			break;
	}
	mac_reconnect_status(view, nil);
	return FALSE;
}

DWORD WINAPI mac_client_thread(void *param);
static void windows_to_apple_cords(int viewHeight, NSRect *r);
static CGContextRef mac_create_bitmap_context(rdpContext *context);

static NSData *mac_clipboard_png_data_for_item(NSPasteboardItem *item)
{
	for (NSString *type in [item types])
	{
		if ([type isEqualToString:NSPasteboardTypeString] ||
		    [type isEqualToString:@"public.utf8-plain-text"])
			continue;

		NSData *data = [item dataForType:type];
		if (!data || [data length] == 0)
			continue;

		if ([type isEqualToString:NSPasteboardTypePNG] || [type isEqualToString:@"public.png"])
			return data;

		/* Screenshots copied by macOS are not guaranteed to expose PNG. Decode
		 * any image representation offered by the source and normalize it to
		 * PNG before handing it to the RDP clipboard synthesizers. */
		NSBitmapImageRep *representation = [NSBitmapImageRep imageRepWithData:data];
		if (representation)
		{
			NSData *pngData = [representation representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
			if (pngData && [pngData length] > 0)
				return pngData;
		}
	}

	return nil;
}

@implementation MRDPView

@synthesize is_connected;

- (BOOL)metalFrameIsReady
{
	if (!metalRendererAvailable || !metalFramebufferReady)
		return NO;

	if (!framebufferLock)
		return metalTexture != nil;

	[self lockFramebuffer];
	const BOOL ready = metalTexture != nil;
	[self unlockFramebuffer];
	return ready;
}

- (BOOL)metalFramebufferIsAvailable
{
	if (!metalRendererAvailable)
		return NO;

	if (!framebufferLock)
		return metalTexture != nil;

	[self lockFramebuffer];
	const BOOL available = metalTexture != nil;
	[self unlockFramebuffer];
	return available;
}

- (void)updateMetalDrawableSize
{
	if (!metalRendererAvailable || ![self layer] || ![[self layer] isKindOfClass:[CAMetalLayer class]])
		return;

	CAMetalLayer *layer = (CAMetalLayer *)[self layer];
	CGFloat scale = 1.0;
	if ([self window] && [self.window respondsToSelector:@selector(backingScaleFactor)])
		scale = [self.window backingScaleFactor];
	if (scale <= 0.0)
		scale = 1.0;

	if (fabs(metalContentsScale - scale) > 0.001)
	{
		layer.contentsScale = scale;
		metalContentsScale = scale;
	}
	NSSize size = [self bounds].size;
	const CGSize drawableSize = CGSizeMake(MAX(1.0, size.width * scale), MAX(1.0, size.height * scale));
	if (!CGSizeEqualToSize(metalDrawableSize, drawableSize))
	{
		layer.drawableSize = drawableSize;
		metalDrawableSize = drawableSize;
	}
}

- (BOOL)setupMetalRenderer
{
	if (metalRendererAvailable)
		return YES;

	id device = MTLCreateSystemDefaultDevice();
	if (!device)
		return NO;

	CAMetalLayer *layer = [CAMetalLayer layer];
	layer.device = device;
	layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
	layer.opaque = YES;
	layer.framebufferOnly = YES;
	layer.presentsWithTransaction = NO;
	/* A remote desktop is an interactive surface, not an animation that must
	 * wait for the next v-sync. Let Metal present as soon as the command buffer
	 * is ready; this removes an avoidable display-period from input-to-pixel
	 * latency when the server sends a frame between refreshes. */
	if ([layer respondsToSelector:@selector(setDisplaySyncEnabled:)])
		layer.displaySyncEnabled = NO;
	if ([layer respondsToSelector:@selector(setAllowsNextDrawableTimeout:)])
		layer.allowsNextDrawableTimeout = YES;
	[self setWantsLayer:YES];
	[self setLayer:layer];

	id commandQueue = [device newCommandQueue];
	if (!commandQueue)
	{
		[device release];
		[self setLayer:nil];
		return NO;
	}

	NSError *shaderError = nil;
	id library = [device newLibraryWithSource:MacRDPMetalShaderSource options:nil error:&shaderError];
	if (!library)
	{
		const char *errorDescription = shaderError ? [[shaderError description] UTF8String] : "unknown error";
		WLog_ERR(TAG, "Metal shader compilation failed: %s", errorDescription);
		[commandQueue release];
		[device release];
		[self setLayer:nil];
		return NO;
	}

	id vertexFunction = [library newFunctionWithName:@"macrdp_vertex"];
	id fragmentFunction = [library newFunctionWithName:@"macrdp_fragment"];
	if (!vertexFunction || !fragmentFunction)
	{
		WLog_ERR(TAG, "Metal shader functions are unavailable");
		[vertexFunction release];
		[fragmentFunction release];
		[library release];
		[commandQueue release];
		[device release];
		[self setLayer:nil];
		return NO;
	}

	MTLRenderPipelineDescriptor *pipelineDescriptor = [[MTLRenderPipelineDescriptor alloc] init];
	pipelineDescriptor.vertexFunction = vertexFunction;
	pipelineDescriptor.fragmentFunction = fragmentFunction;
	pipelineDescriptor.colorAttachments[0].pixelFormat = layer.pixelFormat;

	NSError *pipelineError = nil;
	id pipelineState = [device newRenderPipelineStateWithDescriptor:pipelineDescriptor error:&pipelineError];
	[pipelineDescriptor release];
	[vertexFunction release];
	[fragmentFunction release];
	[library release];
	if (!pipelineState)
	{
		const char *errorDescription = pipelineError ? [[pipelineError description] UTF8String] : "unknown error";
		WLog_ERR(TAG, "Metal pipeline creation failed: %s", errorDescription);
		[commandQueue release];
		[device release];
		[self setLayer:nil];
		return NO;
	}

	MTLSamplerDescriptor *samplerDescriptor = [[MTLSamplerDescriptor alloc] init];
	/* The RDP framebuffer contains rasterized text. Linear filtering blends
	 * neighboring source pixels when a Retina drawable scales the desktop and
	 * makes glyphs visibly soft. Nearest filtering keeps 1:1 and integer-scale
	 * output crisp while also avoiding a per-pixel interpolation pass. */
	samplerDescriptor.minFilter = MTLSamplerMinMagFilterNearest;
	samplerDescriptor.magFilter = MTLSamplerMinMagFilterNearest;
	samplerDescriptor.mipFilter = MTLSamplerMipFilterNotMipmapped;
	samplerDescriptor.sAddressMode = MTLSamplerAddressModeClampToEdge;
	samplerDescriptor.tAddressMode = MTLSamplerAddressModeClampToEdge;
	id samplerState = [device newSamplerStateWithDescriptor:samplerDescriptor];
	[samplerDescriptor release];
	if (!samplerState)
	{
		WLog_ERR(TAG, "Metal sampler creation failed");
		[pipelineState release];
		[commandQueue release];
		[device release];
		[self setLayer:nil];
		return NO;
	}

	metalDevice = device;
	metalCommandQueue = commandQueue;
	metalPipelineState = pipelineState;
	metalSamplerState = samplerState;
	metalFramebufferSemaphore = dispatch_semaphore_create(1);
	if (!metalFramebufferSemaphore)
	{
		WLog_ERR(TAG, "Metal framebuffer synchronization is unavailable");
		[samplerState release];
		[pipelineState release];
		[commandQueue release];
		[device release];
		[self setLayer:nil];
		return NO;
	}
	metalRendererAvailable = YES;
	[self updateMetalDrawableSize];
	return YES;
}

- (BOOL)wantsUpdateLayer
{
	return [self metalFrameIsReady];
}

- (void)updateLayer
{
	if (![self metalFrameIsReady])
		[super updateLayer];
}

- (void)lockFramebuffer
{
	[framebufferLock lock];
}

- (void)unlockFramebuffer
{
	[framebufferLock unlock];
}

- (CGImageRef)copyFramebufferSnapshotWithMaxWidth:(size_t)maxWidth
{
	CGImageRef snapshot = NULL;
	/* gdi_free() and gdi_resize() run under the same lock, so the buffer
	 * cannot disappear or change size while it is being copied. */
	[self lockFramebuffer];
	rdpGdi *gdi = context ? context->gdi : NULL;
	if (gdi && gdi->primary_buffer && gdi->width > 0 && gdi->height > 0 && gdi->stride > 0 &&
	    FreeRDPGetBytesPerPixel(gdi->dstFormat) == 4 && maxWidth > 0)
	{
		const size_t width = (size_t)gdi->width;
		const size_t height = (size_t)gdi->height;
		const double scale = MIN(1.0, (double)maxWidth / (double)width);
		const size_t targetWidth = MAX((size_t)1, (size_t)((double)width * scale));
		const size_t targetHeight = MAX((size_t)1, (size_t)((double)height * scale));
		CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
		const CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst;
		CGContextRef source = CGBitmapContextCreate(gdi->primary_buffer, width, height, 8, gdi->stride,
		                                            colorSpace, bitmapInfo);
		CGContextRef target = CGBitmapContextCreate(NULL, targetWidth, targetHeight, 8, 0, colorSpace, bitmapInfo);
		if (source && target)
		{
			CGImageRef full = CGBitmapContextCreateImage(source);
			if (full)
			{
				CGContextSetInterpolationQuality(target, kCGInterpolationHigh);
				CGContextDrawImage(target, CGRectMake(0, 0, targetWidth, targetHeight), full);
				CGImageRelease(full);
				snapshot = CGBitmapContextCreateImage(target);
			}
		}
		if (source)
			CGContextRelease(source);
		if (target)
			CGContextRelease(target);
		CGColorSpaceRelease(colorSpace);
	}
	[self unlockFramebuffer];
	return snapshot;
}

- (void)lockClipboard
{
	[clipboardLock lock];
}

- (void)unlockClipboard
{
	[clipboardLock unlock];
}

- (BOOL)configureFramebufferWithWidth:(NSUInteger)width height:(NSUInteger)height
{
	if (!metalRendererAvailable || width == 0 || height == 0)
		return NO;

	/* Retire the previous GPU command before replacing its texture. This is
	 * required for both IOSurface-backed and private/shared Metal textures. */
	[self waitForMetalWorkToFinish];

	/* A resize can happen while the previous command buffer still samples the
	 * old IOSurface. Retire that command before replacing the backing storage. */
	if (metalFramebufferUsesIOSurface && metalFramebufferSemaphore)
	{
		dispatch_semaphore_wait(metalFramebufferSemaphore, DISPATCH_TIME_FOREVER);
		dispatch_semaphore_signal(metalFramebufferSemaphore);
	}

	id texture = nil;
	BOOL usesIOSurface = NO;
	if (metalFramebufferSurface && (IOSurfaceGetWidth(metalFramebufferSurface) == width) &&
	    (IOSurfaceGetHeight(metalFramebufferSurface) == height))
	{
		MTLTextureDescriptor *sharedDescriptor = [MTLTextureDescriptor
		    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	                                  width:width
	                                 height:height
	                              mipmapped:NO];
		sharedDescriptor.usage = MTLTextureUsageShaderRead;
		sharedDescriptor.storageMode = MTLStorageModeShared;
		texture = [metalDevice newTextureWithDescriptor:sharedDescriptor
		                                         iosurface:metalFramebufferSurface
		                                             plane:0];
		usesIOSurface = (texture != nil);
	}

	if (!texture)
	{
		MTLTextureDescriptor *descriptor = [MTLTextureDescriptor
		    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		                                  width:width
		                                 height:height
		                              mipmapped:NO];
		descriptor.usage = MTLTextureUsageShaderRead;
		descriptor.storageMode = MTLStorageModeShared;
		texture = [metalDevice newTextureWithDescriptor:descriptor];
	}
	if (!texture)
	{
		[self lockFramebuffer];
		[metalTexture release];
		metalTexture = nil;
		metalFramebufferReady = NO;
		metalFramebufferUsesIOSurface = NO;
		[self unlockFramebuffer];
		return NO;
	}

	[self lockFramebuffer];
	[metalTexture release];
	metalTexture = texture;
	metalFramebufferReady = NO;
	metalFramebufferUsesIOSurface = usesIOSurface;
	[self unlockFramebuffer];
	if (usesIOSurface)
	{
		WLog_INFO(TAG, "Using IOSurface-backed Metal framebuffer: %lux%lu stride=%lu",
		          (unsigned long)width, (unsigned long)height,
		          (unsigned long)metalFramebufferStride);
	}
	return YES;
}

- (BOOL)prepareFramebufferStorageWithWidth:(NSUInteger)width
	                                  height:(NSUInteger)height
	                                  buffer:(BYTE **)buffer
	                                  stride:(UINT32 *)stride
{
	if (!metalRendererAvailable || !metalDevice || !buffer || !stride || width == 0 || height == 0)
		return NO;

	[self waitForMetalWorkToFinish];

	const size_t bytesPerPixel = 4;
	if (width > (SIZE_MAX / bytesPerPixel) || height > (SIZE_MAX / (width * bytesPerPixel)))
		return NO;

	const size_t minimumStride = width * bytesPerPixel;
	const size_t alignedStride = (minimumStride + 255u) & ~(size_t)255u;
	if (alignedStride > UINT32_MAX || height > (SIZE_MAX / alignedStride))
		return NO;

	/* The IOSurface is used as the actual FreeRDP primary buffer. Keeping the
	 * storage shared with Metal removes the per-update replaceRegion copy. */
	NSDictionary *properties = @{
		(id)kIOSurfaceWidth : @(width),
		(id)kIOSurfaceHeight : @(height),
		(id)kIOSurfaceBytesPerElement : @(bytesPerPixel),
		(id)kIOSurfaceBytesPerRow : @(alignedStride),
		(id)kIOSurfaceAllocSize : @(alignedStride * height),
	};
	IOSurfaceRef surface = IOSurfaceCreate((CFDictionaryRef)properties);
	if (!surface)
		return NO;

	if (metalFramebufferUsesIOSurface && metalFramebufferSemaphore)
	{
		dispatch_semaphore_wait(metalFramebufferSemaphore, DISPATCH_TIME_FOREVER);
		dispatch_semaphore_signal(metalFramebufferSemaphore);
	}

	IOSurfaceLock(surface, kIOSurfaceLockAvoidSync, nullptr);
	BYTE *surfaceBuffer = (BYTE *)IOSurfaceGetBaseAddress(surface);
	if (!surfaceBuffer)
	{
		IOSurfaceUnlock(surface, kIOSurfaceLockAvoidSync, nullptr);
		CFRelease(surface);
		return NO;
	}
	memset(surfaceBuffer, 0, alignedStride * height);
	IOSurfaceUnlock(surface, kIOSurfaceLockAvoidSync, nullptr);

	[self lockFramebuffer];
	if (metalFramebufferSurface)
		CFRelease(metalFramebufferSurface);
	metalFramebufferSurface = surface;
	metalFramebufferStride = alignedStride;
	metalFramebufferUsesIOSurface = NO;
	*buffer = surfaceBuffer;
	*stride = (UINT32)alignedStride;
	[self unlockFramebuffer];
	return YES;
}

- (void)beginFramebufferWrite
{
	if (!metalFramebufferUsesIOSurface || !metalFramebufferSemaphore || metalFramebufferWriteLocked)
		return;

	const UINT64 waitStart = mac_perf_now_ns();
	dispatch_semaphore_wait(metalFramebufferSemaphore, DISPATCH_TIME_FOREVER);
	mac_perf_add_writer_wait(mac_perf_now_ns() - waitStart);
	if (metalFramebufferSurface)
		IOSurfaceLock(metalFramebufferSurface, kIOSurfaceLockAvoidSync, nullptr);
	metalFramebufferWriteLocked = YES;
}

- (void)endFramebufferWrite
{
	if (!metalFramebufferWriteLocked)
		return;

	if (metalFramebufferSurface)
		IOSurfaceUnlock(metalFramebufferSurface, kIOSurfaceLockAvoidSync, nullptr);
	metalFramebufferWriteLocked = NO;
	if (metalFramebufferSemaphore)
		dispatch_semaphore_signal(metalFramebufferSemaphore);
}

- (void)uploadFramebufferRect:(NSRect)rect
{
	[self lockFramebuffer];

	if (!context || !context->gdi || !metalTexture)
	{
		[self unlockFramebuffer];
		return;
	}

	rdpGdi *gdi = context->gdi;
	const size_t bytesPerPixel = FreeRDPGetBytesPerPixel(gdi->dstFormat);
	if (!gdi->primary_buffer || bytesPerPixel != 4 || gdi->stride <= 0 || gdi->width <= 0 ||
	    gdi->height <= 0)
	{
		[self unlockFramebuffer];
		return;
	}

	const NSInteger minX = MAX(0, (NSInteger)floor(NSMinX(rect)));
	const NSInteger minY = MAX(0, (NSInteger)floor(NSMinY(rect)));
	const NSInteger maxX = MIN((NSInteger)gdi->width, (NSInteger)ceil(NSMaxX(rect)));
	const NSInteger maxY = MIN((NSInteger)gdi->height, (NSInteger)ceil(NSMaxY(rect)));
	if (maxX <= minX || maxY <= minY)
	{
		[self unlockFramebuffer];
		return;
	}

	MTLRegion region = MTLRegionMake2D((NSUInteger)minX, (NSUInteger)minY,
	                                   (NSUInteger)(maxX - minX), (NSUInteger)(maxY - minY));
	const BYTE *source = gdi->primary_buffer + ((size_t)minY * (size_t)gdi->stride) +
	                     ((size_t)minX * bytesPerPixel);
	id<MTLTexture> texture = (id<MTLTexture>)metalTexture;
	if (metalFramebufferUsesIOSurface)
	{
		metalFramebufferReady = YES;
		[self unlockFramebuffer];
		return;
	}
	[texture replaceRegion:region
	          mipmapLevel:0
	             withBytes:source
	           bytesPerRow:(NSUInteger)gdi->stride];
	metalFramebufferReady = YES;
	[self unlockFramebuffer];
}

- (void)renderMetalFrame
{
	if (!metalRendererAvailable || ![NSThread isMainThread] || ![self layer] ||
	    ![[self layer] isKindOfClass:[CAMetalLayer class]] || !metalCommandQueue ||
	    !metalPipelineState || !metalSamplerState)
		return;

	CAMetalLayer *layer = (CAMetalLayer *)[self layer];
	[self updateMetalDrawableSize];

	[self lockFramebuffer];
	id<MTLTexture> texture = [(id<MTLTexture>)metalTexture retain];
	const BOOL framebufferReady = metalFramebufferReady;
	const BOOL sharedFramebuffer = metalFramebufferUsesIOSurface;
	dispatch_semaphore_t framebufferSemaphore = metalFramebufferSemaphore;
	[self unlockFramebuffer];
	BOOL sharedFramebufferTokenHeld = NO;
	if (sharedFramebuffer && framebufferSemaphore)
	{
		/* Serialize CPU writes to the IOSurface with the GPU read. The wait is
		 * normally shorter than a frame and avoids tearing without reintroducing
		 * the full framebuffer upload. */
		const UINT64 waitStart = mac_perf_now_ns();
		dispatch_semaphore_wait(framebufferSemaphore, DISPATCH_TIME_FOREVER);
		mac_perf_add_render_wait(mac_perf_now_ns() - waitStart);
		sharedFramebufferTokenHeld = YES;
	}

	id<MTLCommandBuffer> commandBuffer = [(id<MTLCommandQueue>)metalCommandQueue commandBuffer];
	if (!commandBuffer)
	{
		if (sharedFramebufferTokenHeld)
			dispatch_semaphore_signal(framebufferSemaphore);
		[texture release];
		return;
	}

	/* Do all CPU-side preparation before asking CAMetalLayer for a drawable.
	 * When the drawable pool is full, nextDrawable may wait; keeping the
	 * drawable lifetime as short as possible prevents that wait from extending
	 * the frame's critical path. */
	const UINT64 drawableStart = mac_perf_now_ns();
	id<CAMetalDrawable> drawable = [layer nextDrawable];
	mac_perf_add_drawable_wait(mac_perf_now_ns() - drawableStart);
	if (!drawable)
	{
		if (sharedFramebufferTokenHeld)
			dispatch_semaphore_signal(framebufferSemaphore);
		[texture release];
		return;
	}

	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = drawable.texture;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0.08, 0.08, 0.08, 1.0);

	id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
	if (!encoder)
	{
		if (sharedFramebufferTokenHeld)
			dispatch_semaphore_signal(framebufferSemaphore);
		[texture release];
		return;
	}

	[encoder setRenderPipelineState:(id<MTLRenderPipelineState>)metalPipelineState];
	MTLViewport viewport = { 0.0, 0.0, (double)drawable.texture.width,
	                         (double)drawable.texture.height, 0.0, 1.0 };
	[encoder setViewport:viewport];

	if (framebufferReady && texture)
	{
		/* Metal vertices and the drawable are expressed in backing pixels. Using
		 * NSView points here on a Retina display makes the desktop occupy only
		 * one half of the drawable (the remaining area becomes black). */
		const CGFloat viewWidth = (CGFloat)drawable.texture.width;
		const CGFloat viewHeight = (CGFloat)drawable.texture.height;
		const CGFloat imageWidth = (CGFloat)texture.width;
		const CGFloat imageHeight = (CGFloat)texture.height;
		if (viewWidth > 0.0 && viewHeight > 0.0 && imageWidth > 0.0 && imageHeight > 0.0)
		{
			const double scaleX = viewWidth / imageWidth;
			const double scaleY = viewHeight / imageHeight;
			const double scale = MIN(scaleX, scaleY);
			const double drawWidth = imageWidth * scale;
			const double drawHeight = imageHeight * scale;
			const double drawX = (viewWidth - drawWidth) / 2.0;
			const double drawY = (viewHeight - drawHeight) / 2.0;
			const float left = (float)((drawX / viewWidth) * 2.0 - 1.0);
			const float right = (float)(((drawX + drawWidth) / viewWidth) * 2.0 - 1.0);
			const float bottom = (float)((drawY / viewHeight) * 2.0 - 1.0);
			const float top = (float)(((drawY + drawHeight) / viewHeight) * 2.0 - 1.0);

			struct MacRDPVertex
			{
				float position[2];
				float texCoord[2];
			};
			const struct MacRDPVertex vertices[] = {
			    { { left, bottom }, { 0.0f, 1.0f } },
			    { { right, bottom }, { 1.0f, 1.0f } },
			    { { left, top }, { 0.0f, 0.0f } },
			    { { right, top }, { 1.0f, 0.0f } },
			};

			[encoder setVertexBytes:vertices length:sizeof(vertices) atIndex:0];
			[encoder setFragmentTexture:texture atIndex:0];
			[encoder setFragmentSamplerState:(id<MTLSamplerState>)metalSamplerState atIndex:0];
			[encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
		}
	}

	[encoder endEncoding];
	[commandBuffer presentDrawable:drawable];
	if (sharedFramebufferTokenHeld)
	{
		[commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completedCommandBuffer) {
			(void)completedCommandBuffer;
			dispatch_semaphore_signal(framebufferSemaphore);
		}];
	}
	[commandBuffer commit];
	mac_perf_note_present([self window]);
	[self lockFramebuffer];
	[metalLastCommandBuffer release];
	metalLastCommandBuffer = [commandBuffer retain];
	[self unlockFramebuffer];
	[texture release];
}

- (void)waitForMetalWorkToFinish
{
	id<MTLCommandBuffer> commandBuffer = nil;
	[self lockFramebuffer];
	commandBuffer = [metalLastCommandBuffer retain];
	[self unlockFramebuffer];

	if (commandBuffer)
	{
		[commandBuffer waitUntilCompleted];
		[commandBuffer release];
	}

	[self lockFramebuffer];
	[metalLastCommandBuffer release];
	metalLastCommandBuffer = nil;
	[self unlockFramebuffer];
}

- (void)flushFramebufferUpdate
{
	[self lockFramebuffer];
	const NSRect frameRect = pendingFramebufferRect;
	const NSRect displayRect = pendingDisplayRect;
	pendingFramebufferRect = NSZeroRect;
	pendingDisplayRect = NSZeroRect;
	displayUpdateScheduled = NO;
	const BOOL useMetal = [self metalFramebufferIsAvailable] && context && context->gdi;
	[self unlockFramebuffer];

	if (useMetal)
	{
		if (!NSIsEmptyRect(frameRect))
			[self uploadFramebufferRect:frameRect];
		[self renderMetalFrame];
	}
	else
	{
		const NSRect fallbackRect = NSIsEmptyRect(displayRect) ? [self bounds] : displayRect;
		if (!NSIsEmptyRect(fallbackRect))
			[self setNeedsDisplayInRect:fallbackRect];
	}
}

- (void)scheduleFramebufferUpdate:(NSRect)frameRect displayRect:(NSRect)displayRect
{
	BOOL shouldSchedule = NO;
	[self lockFramebuffer];
	if (!NSIsEmptyRect(frameRect))
		pendingFramebufferRect = NSIsEmptyRect(pendingFramebufferRect) ? frameRect
	                                                                    : NSUnionRect(pendingFramebufferRect, frameRect);
	if (!NSIsEmptyRect(displayRect))
		pendingDisplayRect = NSIsEmptyRect(pendingDisplayRect) ? displayRect
	                                                            : NSUnionRect(pendingDisplayRect, displayRect);
	if (!displayUpdateScheduled)
	{
		displayUpdateScheduled = YES;
		shouldSchedule = YES;
	}
	[self unlockFramebuffer];

	if (shouldSchedule)
	{
		dispatch_async(dispatch_get_main_queue(), ^{
			[self flushFramebufferUpdate];
		});
	}
}

- (void)publishClipboardString:(NSString *)string
{
	if (!string)
		return;

	NSString *value = [string copy];
	dispatch_async(dispatch_get_main_queue(), ^{
		NSPasteboard *pasteboard = self->pasteboard_wr ? self->pasteboard_wr : [NSPasteboard generalPasteboard];
		NSArray *types = [NSArray arrayWithObject:NSPasteboardTypeString];
		[pasteboard declareTypes:types owner:self];
		[pasteboard setString:value forType:NSPasteboardTypeString];
		/* Не отправляем только что полученный текст обратно серверу. */
		self->pasteboard_changecount = (int)[pasteboard changeCount];
	});
	[value release];
}

- (void)publishClipboardFileURLs:(NSArray<NSURL *> *)urls
{
	if ([urls count] == 0)
		return;

	NSArray<NSURL *> *copy = [urls copy];
	dispatch_async(dispatch_get_main_queue(), ^{
		NSPasteboard *pasteboard = self->pasteboard_wr ? self->pasteboard_wr : [NSPasteboard generalPasteboard];
		[pasteboard clearContents];
		[pasteboard writeObjects:copy];
		/* Не отправляем только что полученные файлы обратно серверу. */
		self->pasteboard_changecount = (int)[pasteboard changeCount];
	});
	[copy release];
}

- (void)publishClipboardPNGData:(NSData *)data
{
	if (!data || [data length] == 0)
		return;

	NSData *pngData = [data copy];
	dispatch_async(dispatch_get_main_queue(), ^{
		NSPasteboard *pasteboard = self->pasteboard_wr ? self->pasteboard_wr : [NSPasteboard generalPasteboard];
		NSBitmapImageRep *representation = [[[NSBitmapImageRep alloc] initWithData:pngData] autorelease];
		NSData *tiffData = [representation TIFFRepresentation];
		NSArray *types = tiffData ? [NSArray arrayWithObjects:NSPasteboardTypePNG, NSPasteboardTypeTIFF, nil]
		                          : [NSArray arrayWithObject:NSPasteboardTypePNG];
		[pasteboard declareTypes:types owner:self];
		[pasteboard setData:pngData forType:NSPasteboardTypePNG];
		if (tiffData)
			[pasteboard setData:tiffData forType:NSPasteboardTypeTIFF];
		self->pasteboard_changecount = (int)[pasteboard changeCount];
	});
	[pngData release];
}

- (void)setFrameSize:(NSSize)newSize
{
	[super setFrameSize:newSize];
	if (mfc)
	{
		mfc->client_width = (int)newSize.width;
		mfc->client_height = (int)newSize.height;
	}
	[self updateMetalDrawableSize];
	[self scheduleFramebufferUpdate:NSZeroRect displayRect:[self bounds]];
}

- (void)viewDidMoveToWindow
{
	[super viewDidMoveToWindow];
	[self updateMetalDrawableSize];
	[self scheduleFramebufferUpdate:NSZeroRect displayRect:[self bounds]];
}

- (int)rdpStart:(rdpContext *)rdp_context
{
	rdpSettings *settings;
	EmbedWindowEventArgs e;
	[self initializeView];
	resourcesReleased = NO;

	WINPR_ASSERT(rdp_context);
	context = rdp_context;
	mfc = (mfContext *)rdp_context;

	instance = context->instance;
	WINPR_ASSERT(instance);

	settings = context->settings;
	WINPR_ASSERT(settings);

	EventArgsInit(&e, "mfreerdp");
	e.embed = TRUE;
	e.handle = (void *)self;
	if (PubSub_OnEmbedWindow(context->pubSub, context, &e) < 0)
		return -1;

	NSScreen *screen = [[NSScreen screens] objectAtIndex:0];
	NSRect screenFrame = [screen frame];

	if (freerdp_settings_get_bool(settings, FreeRDP_Fullscreen))
	{
		UINT32 sw = ((UINT32)screenFrame.size.width) & ~1;
		UINT32 sh = (UINT32)screenFrame.size.height;
		if (!freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, sw))
			return -1;
		if (!freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, sh))
			return -1;
	}

	mfc->client_height = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);
	mfc->client_width = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);

	if (!(mfc->common.thread =
	          CreateThread(nullptr, 0, mac_client_thread, (void *)context, 0, &mfc->mainThreadId)))
	{
		WLog_ERR(TAG, "failed to create client thread");
		return -1;
	}

	return 0;
}

DWORD WINAPI mac_client_thread(void *param)
{
	@autoreleasepool
	{
		int status;
		DWORD rc;
		HANDLE events[MAXIMUM_WAIT_OBJECTS] = WINPR_C_ARRAY_INIT;
		HANDLE inputEvent;
		DWORD nCount;
		DWORD nCountTmp;
		DWORD nCountBase;
		rdpContext *context = (rdpContext *)param;
		mfContext *mfc = (mfContext *)context;
		freerdp *instance = context->instance;
		rdpContext *sessionContext = context;
		MRDPView *view = mfc && mfc->view ? [(MRDPView *)mfc->view retain] : nil;
		rdpSettings *settings = context->settings;
		status = freerdp_connect(context->instance);

		if (!status)
		{
			[view setIs_connected:0];
			[view release];
			return 0;
		}

		[view setIs_connected:1];
		/* mac_post_connect queues pasteboard initialization before this point.
		 * Start the timer only after the session is marked connected; otherwise
		 * resume returns early and clipboard polling never starts. */
		dispatch_async(dispatch_get_main_queue(), ^{
			[view resume];
		});
		nCount = 0;
		events[nCount++] = mfc->stopEvent;

		if (!(inputEvent =
		          freerdp_get_message_queue_event_handle(instance, FREERDP_INPUT_MESSAGE_QUEUE)))
		{
			WLog_ERR(TAG, "failed to get input event handle");
			goto disconnect;
		}

		events[nCount++] = inputEvent;

		nCountBase = nCount;

		BOOL stoppedByUser = FALSE;
		for (;;)
		{
		while (!freerdp_shall_disconnect_context(instance->context))
		{
			nCount = nCountBase;
			{
				if (!(nCountTmp = freerdp_get_event_handles(context, &events[nCount], MAXIMUM_WAIT_OBJECTS - nCount)))
				{
					WLog_ERR(TAG, "freerdp_get_event_handles failed");
					break;
				}

				nCount += nCountTmp;
			}
			rc = WaitForMultipleObjects(nCount, events, FALSE, 100);

			/* The finite wait lets termination observe stopEvent promptly. A timeout
			 * is expected while the session is idle and must not disconnect RDP. */
			if (rc != WAIT_TIMEOUT && rc >= (WAIT_OBJECT_0 + nCount))
			{
				WLog_ERR(TAG, "WaitForMultipleObjects failed (0x%08X)", rc);
				break;
			}

			if (rc == WAIT_OBJECT_0)
			{
				/* stop event triggered */
				stoppedByUser = TRUE;
				break;
			}

			if (WaitForSingleObject(inputEvent, 0) == WAIT_OBJECT_0)
			{
				input_activity_cb(instance);
			}

			{
				if (!freerdp_check_event_handles(context))
				{
					WLog_ERR(TAG, "freerdp_check_event_handles failed");
					break;
				}
			}
		}

			/* Обрыв сети (без причины от сервера и без команды пользователя):
			 * пробуем переподключиться, сеанс на сервере обычно сохраняется. */
			NSLog(@"[MacRDP] Цикл сеанса завершён: stopByUser=%d shallDisconnect=%d errorInfo=0x%08X lastError=0x%08X (%{public}s)",
			      stoppedByUser, freerdp_shall_disconnect_context(instance->context),
			      freerdp_error_info(instance), freerdp_get_last_error(instance->context),
			      freerdp_get_last_error_name(freerdp_get_last_error(instance->context)));
			if (stoppedByUser || !mac_session_dropped(instance))
				break;
			if (!mac_reconnect_session(context, view))
				break;
			[view setIs_connected:1];
		}

	disconnect:
		[view setIs_connected:0];
		freerdp_disconnect(instance);

		dispatch_async(dispatch_get_main_queue(), ^{
			id delegate = [NSApp delegate];
			if ([delegate respondsToSelector:@selector(context)] &&
			    (rdpContext *)[delegate context] == sessionContext &&
			    [delegate respondsToSelector:@selector(sessionDidDisconnect)])
			{
				[delegate performSelector:@selector(sessionDidDisconnect)];
			}
		});
		[view release];

		return 0;
	}
}

- (id)initWithFrame:(NSRect)frame
{
	self = [super initWithFrame:frame];

	if (self)
	{
		// Initialization code here.
	}

	return self;
}

- (void)dealloc
{
	[self waitForMetalWorkToFinish];
	if (metalFramebufferUsesIOSurface && metalFramebufferSemaphore)
		dispatch_semaphore_wait(metalFramebufferSemaphore, DISPATCH_TIME_FOREVER);
	[pasteboard_timer invalidate];
	[pasteboard_timer release];
	[cursors release];
	[windows release];
	if (bitmap_context)
		CGContextRelease(bitmap_context);
	[metalTexture release];
	[metalLastCommandBuffer release];
	if (metalFramebufferSurface)
		CFRelease(metalFramebufferSurface);
	[metalSamplerState release];
	[metalPipelineState release];
	[metalCommandQueue release];
	[metalDevice release];
	#if !OS_OBJECT_USE_OBJC
	if (metalFramebufferSemaphore)
		dispatch_release(metalFramebufferSemaphore);
	#endif
	[framebufferLock release];
	[clipboardLock release];
	[super dealloc];
}

- (void)viewDidLoad
{
	[self initializeView];
}

- (void)initializeView
{
	if (!initialized)
	{
		[self setWantsLayer:YES];
		self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawOnSetNeedsDisplay;
		framebufferLock = [[NSRecursiveLock alloc] init];
		clipboardLock = [[NSRecursiveLock alloc] init];
		(void)[self setupMetalRenderer];
		cursors = [[NSMutableArray alloc] initWithCapacity:10];
		// setup a mouse tracking area
		NSTrackingArea *trackingArea = [[NSTrackingArea alloc]
		    initWithRect:[self visibleRect]
		         options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
		                 NSTrackingCursorUpdate | NSTrackingEnabledDuringMouseDrag |
		                 NSTrackingActiveWhenFirstResponder
		           owner:self
		        userInfo:nil];
		[self addTrackingArea:trackingArea];
		// Set the default cursor
		currentCursor = [NSCursor arrowCursor];
		initialized = YES;
	}
}

- (void)setCursor:(NSCursor *)cursor
{
	self->currentCursor = cursor;
	dispatch_async(dispatch_get_main_queue(), ^{
		[[self window] invalidateCursorRectsForView:self];
	});
}

- (void)resetCursorRects
{
	[self addCursorRect:[self visibleRect] cursor:currentCursor];
}

- (BOOL)acceptsFirstResponder
{
	return YES;
}

- (void)mouseMoved:(NSEvent *)event
{
	[super mouseMoved:event];

	if (!self.is_connected)
		return;

	NSPoint loc = [self convertPoint:[event locationInWindow] fromView:nil];
	int x = (int)loc.x;
	int y = (int)loc.y;
	mf_scale_mouse_event(context, PTR_FLAGS_MOVE, x, y);
}

- (void)mouseDown:(NSEvent *)event
{
	[super mouseDown:event];

	if (!self.is_connected)
		return;
	mac_perf_note_input();

	NSPoint loc = [self convertPoint:[event locationInWindow] fromView:nil];
	int x = (int)loc.x;
	int y = (int)loc.y;
	mf_press_mouse_button(context, 0, x, y, TRUE);
}

- (void)mouseUp:(NSEvent *)event
{
	[super mouseUp:event];

	if (!self.is_connected)
		return;

	NSPoint loc = [self convertPoint:[event locationInWindow] fromView:nil];
	int x = (int)loc.x;
	int y = (int)loc.y;
	mf_press_mouse_button(context, 0, x, y, FALSE);
}

- (void)rightMouseDown:(NSEvent *)event
{
	[super rightMouseDown:event];

	if (!self.is_connected)
		return;
	mac_perf_note_input();

	NSPoint loc = [self convertPoint:[event locationInWindow] fromView:nil];
	int x = (int)loc.x;
	int y = (int)loc.y;
	mf_press_mouse_button(context, 1, x, y, TRUE);
}

- (void)rightMouseUp:(NSEvent *)event
{
	[super rightMouseUp:event];

	if (!self.is_connected)
		return;

	NSPoint loc = [self convertPoint:[event locationInWindow] fromView:nil];
	int x = (int)loc.x;
	int y = (int)loc.y;
	mf_press_mouse_button(context, 1, x, y, FALSE);
}

- (void)otherMouseDown:(NSEvent *)event
{
	[super otherMouseDown:event];

	if (!self.is_connected)
		return;
	mac_perf_note_input();

	NSPoint loc = [self convertPoint:[event locationInWindow] fromView:nil];
	int x = (int)loc.x;
	int y = (int)loc.y;
	int pressed = [event buttonNumber];
	mf_press_mouse_button(context, pressed, x, y, TRUE);
}

- (void)otherMouseUp:(NSEvent *)event
{
	[super otherMouseUp:event];

	if (!self.is_connected)
		return;

	NSPoint loc = [self convertPoint:[event locationInWindow] fromView:nil];
	int x = (int)loc.x;
	int y = (int)loc.y;
	int pressed = [event buttonNumber];
	mf_press_mouse_button(context, pressed, x, y, FALSE);
}

/* Отправляет накопленную прокрутку по одной оси пачками по 1..255 единиц
 * (120 единиц = один щелчок колеса), остаток сохраняет. */
static void mac_send_wheel_units(void *context, double *remainder, BOOL horizontal)
{
	static const double kMaxWheelStep = 255.0;

	while (fabs(*remainder) >= 1.0)
	{
		const double chunk = MIN(floor(fabs(*remainder)), kMaxWheelStep);
		const BOOL positive = (*remainder > 0.0);
		UINT16 flags = horizontal ? PTR_FLAGS_HWHEEL : PTR_FLAGS_WHEEL;
		/* Вертикаль: вниз (dy < 0) — отрицательное вращение; горизонталь — наоборот. */
		const BOOL negative = horizontal ? positive : !positive;
		UINT16 step = (UINT16)chunk;

		if (negative)
		{
			flags |= PTR_FLAGS_WHEEL_NEGATIVE;
			/* 9-битное дополнение до двух */
			step = 0x100 - step;
		}

		mf_scale_mouse_event(context, flags | step, 0, 0);
		*remainder += positive ? -chunk : chunk;
	}
}

- (void)scrollWheel:(NSEvent *)event
{
	/* Трекпад/Magic Mouse: пиксели; ~40 точек соответствуют щелчку колеса (3 строки). */
	static const double kWheelUnitsPerPoint = 3.0;
	static const double kWheelUnitsPerLine = 120.0;

	[super scrollWheel:event];

	if (!self.is_connected)
		return;
	mac_perf_note_input();

	const BOOL precise = [event hasPreciseScrollingDeltas];
	const double scale = precise ? kWheelUnitsPerPoint : kWheelUnitsPerLine;
	const double dx = (precise ? [event scrollingDeltaX] : [event deltaX]) * scale;
	const double dy = (precise ? [event scrollingDeltaY] : [event deltaY]) * scale;

	/* Новый жест или смена направления — старый остаток не нужен. */
	if ([event phase] == NSEventPhaseBegan)
	{
		scrollRemainderX = 0.0;
		scrollRemainderY = 0.0;
	}
	if (dy * scrollRemainderY < 0.0)
		scrollRemainderY = 0.0;
	if (dx * scrollRemainderX < 0.0)
		scrollRemainderX = 0.0;

	scrollRemainderY += dy;
	scrollRemainderX += dx;

	mac_send_wheel_units(context, &scrollRemainderY, NO);
	mac_send_wheel_units(context, &scrollRemainderX, YES);
}

- (void)mouseDragged:(NSEvent *)event
{
	[super mouseDragged:event];

	if (!self.is_connected)
		return;

	NSPoint loc = [self convertPoint:[event locationInWindow] fromView:nil];
	int x = (int)loc.x;
	int y = (int)loc.y;
	// send mouse motion event to RDP server
	mf_scale_mouse_event(context, PTR_FLAGS_MOVE, x, y);
}

static DWORD fixKeyCode(DWORD keyCode, unichar keyChar, enum APPLE_KEYBOARD_TYPE type)
{
	/**
	 * In 99% of cases, the given key code is truly keyboard independent.
	 * This function handles the remaining 1% of edge cases.
	 *
	 * Hungarian Keyboard: This is 'QWERTZ' and not 'QWERTY'.
	 * The '0' key is on the left of the '1' key, where '~' is on a US keyboard.
	 * A special 'i' letter key with acute is found on the right of the left shift key.
	 * On the hungarian keyboard, the 'i' key is at the left of the 'Y' key
	 * Some international keyboards have a corresponding key which would be at
	 * the left of the 'Z' key when using a QWERTY layout.
	 *
	 * The Apple Hungarian keyboard sends inverted key codes for the '0' and 'i' keys.
	 * When using the US keyboard layout, key codes are left as-is (inverted).
	 * When using the Hungarian keyboard layout, key codes are swapped (non-inverted).
	 * This means that when using the Hungarian keyboard layout with a US keyboard,
	 * the keys corresponding to '0' and 'i' will effectively be inverted.
	 *
	 * To fix the '0' and 'i' key inversion, we use the corresponding output character
	 * provided by OS X and check for a character to key code mismatch: for instance,
	 * when the output character is '0' for the key code corresponding to the 'i' key.
	 */
#if 0
	switch (keyChar)
	{
		case '0':
		case 0x00A7: /* section sign */
			if (keyCode == APPLE_VK_ISO_Section)
				keyCode = APPLE_VK_ANSI_Grave;

			break;

		case 0x00ED: /* latin small letter i with acute */
		case 0x00CD: /* latin capital letter i with acute */
			if (keyCode == APPLE_VK_ANSI_Grave)
				keyCode = APPLE_VK_ISO_Section;

			break;
	}

#endif

	/* Perform keycode correction for all ISO keyboards */

	if (type == APPLE_KEYBOARD_TYPE_ISO)
	{
		if (keyCode == APPLE_VK_ANSI_Grave)
			keyCode = APPLE_VK_ISO_Section;
		else if (keyCode == APPLE_VK_ISO_Section)
			keyCode = APPLE_VK_ANSI_Grave;
	}

	return keyCode;
}

- (void)flagsChanged:(NSEvent *)event
{
	if (!is_connected)
		return;

	DWORD modFlags = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;

	WINPR_ASSERT(instance);
	WINPR_ASSERT(instance->context);

	rdpInput *input = instance->context->input;

#if defined(WITH_DEBUG_KBD)
	WLog_DBG(TAG, "flagsChanged: modFlags: 0x%04X kbdModFlags: 0x%04X", modFlags, kbdModFlags);
#endif

	updateFlagStates(input, modFlags, kbdModFlags);
	kbdModFlags = modFlags;
}

/* Сочетания с ⌘, которые остаются за macOS и самим MacRDP (коды клавиш Apple). */
static BOOL mac_is_reserved_command_key(unsigned short keyCode)
{
	enum
	{
		kMacKeyH = 0x04,
		kMacKeyQ = 0x0C,
		kMacKeyN = 0x2D,
		kMacKeyM = 0x2E,
		kMacKeyTab = 0x30,
		kMacKeyGrave = 0x32
	};

	switch (keyCode)
	{
		case kMacKeyH:     /* скрыть приложение */
		case kMacKeyQ:     /* выход */
		case kMacKeyN:     /* список подключений */
		case kMacKeyM:     /* свернуть окно */
		case kMacKeyTab:   /* переключение приложений */
		case kMacKeyGrave: /* переключение окон */
			return YES;
		default:
			return NO;
	}
}

- (BOOL)performKeyEquivalent:(NSEvent *)event
{
	const NSEventModifierFlags flags =
	    [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;

	if (!is_connected || ([event type] != NSEventTypeKeyDown) ||
	    !(flags & NSEventModifierFlagCommand) || ([[self window] firstResponder] != self) ||
	    mac_is_reserved_command_key([event keyCode]))
		return [super performKeyEquivalent:event];

	/* macOS не присылает keyUp для сочетаний с ⌘, поэтому отпускание отправляем
	 * сразу, иначе клавиша «залипает» на стороне Windows. */
	[self keyDown:event];
	[self keyUp:event];
	return YES;
}

- (void)keyDown:(NSEvent *)event
{
	DWORD keyCode;
	DWORD keyFlags;
	DWORD vkcode;
	DWORD scancode;
	unichar keyChar;
	NSString *characters;

	if (!is_connected)
		return;

	[self flagsChanged:event];

	keyFlags = KBD_FLAGS_DOWN;
	keyCode = [event keyCode];
	characters = [event charactersIgnoringModifiers];

	if ([characters length] > 0)
	{
		keyChar = [characters characterAtIndex:0];
		keyCode = fixKeyCode(keyCode, keyChar, mfc->appleKeyboardType);
	}

	vkcode = GetVirtualKeyCodeFromKeycode(keyCode, WINPR_KEYCODE_TYPE_APPLE);
	scancode = GetVirtualScanCodeFromVirtualKeyCode(vkcode, 4);
	keyFlags |= (scancode & KBDEXT) ? KBDEXT : 0;
	scancode &= 0xFF;
	vkcode &= 0xFF;

#if defined(WITH_DEBUG_KBD)
	WLog_DBG(TAG, "keyDown: keyCode: 0x%04X scancode: 0x%04X vkcode: 0x%04X keyFlags: %d name: %s",
	         keyCode, scancode, vkcode, keyFlags, GetVirtualKeyName(vkcode));
#endif

	WINPR_ASSERT(instance->context);
	mac_perf_note_input();
	freerdp_input_send_keyboard_event(instance->context->input, keyFlags, scancode);
}

- (void)keyUp:(NSEvent *)event
{
	DWORD keyCode;
	DWORD keyFlags;
	DWORD vkcode;
	DWORD scancode;
	unichar keyChar;
	NSString *characters;

	if (!is_connected)
		return;

	[self flagsChanged:event];

	keyFlags = KBD_FLAGS_RELEASE;
	keyCode = [event keyCode];
	characters = [event charactersIgnoringModifiers];

	if ([characters length] > 0)
	{
		keyChar = [characters characterAtIndex:0];
		keyCode = fixKeyCode(keyCode, keyChar, mfc->appleKeyboardType);
	}

	vkcode = GetVirtualKeyCodeFromKeycode(keyCode, WINPR_KEYCODE_TYPE_APPLE);
	scancode = GetVirtualScanCodeFromVirtualKeyCode(vkcode, 4);
	keyFlags |= (scancode & KBDEXT) ? KBDEXT : 0;
	scancode &= 0xFF;
	vkcode &= 0xFF;
#if defined(WITH_DEBUG_KBD)
	WLog_DBG(TAG, "keyUp: key: 0x%04X scancode: 0x%04X vkcode: 0x%04X keyFlags: %d name: %s",
	         keyCode, scancode, vkcode, keyFlags, GetVirtualKeyName(vkcode));
#endif
	WINPR_ASSERT(instance->context);
	mac_perf_note_input();
	freerdp_input_send_keyboard_event(instance->context->input, keyFlags, scancode);
}

static BOOL updateFlagState(rdpInput *input, DWORD modFlags, DWORD aKbdModFlags, DWORD flag)
{
	BOOL press = ((modFlags & flag) != 0) && ((aKbdModFlags & flag) == 0);
	BOOL release = ((modFlags & flag) == 0) && ((aKbdModFlags & flag) != 0);
	DWORD keyFlags = 0;
	const char *name = nullptr;
	DWORD scancode = 0;

	if ((modFlags & flag) == (aKbdModFlags & flag))
		return TRUE;

	switch (flag)
	{
		case NSEventModifierFlagCapsLock:
			name = "NSEventModifierFlagCapsLock";
			scancode = RDP_SCANCODE_CAPSLOCK;
			release = press = TRUE;
			break;
		case NSEventModifierFlagShift:
			name = "NSEventModifierFlagShift";
			scancode = RDP_SCANCODE_LSHIFT;
			break;

		case NSEventModifierFlagControl:
			name = "NSEventModifierFlagControl";
			scancode = RDP_SCANCODE_LCONTROL;
			break;

		case NSEventModifierFlagOption:
			name = "NSEventModifierFlagOption";
			scancode = RDP_SCANCODE_LMENU;
			break;

		case NSEventModifierFlagCommand:
			/* ⌘ работает как Ctrl (⌘C/⌘V/⌘Z… = Ctrl+C/V/Z… в Windows). Правый Ctrl,
			 * чтобы одновременное нажатие с левым Ctrl не отпускало его раньше времени. */
			name = "NSEventModifierFlagCommand";
			scancode = RDP_SCANCODE_RCONTROL;
			break;

		case NSEventModifierFlagNumericPad:
			name = "NSEventModifierFlagNumericPad";
			scancode = RDP_SCANCODE_NUMLOCK;
			release = press = TRUE;
			break;

		case NSEventModifierFlagHelp:
			name = "NSEventModifierFlagHelp";
			scancode = RDP_SCANCODE_HELP;
			break;

		case NSEventModifierFlagFunction:
			name = "NSEventModifierFlagFunction";
			scancode = RDP_SCANCODE_HELP;
			break;

		default:
			WLog_ERR(TAG, "Invalid flag: 0x%08" PRIx32 ", not supported", flag);
			return FALSE;
	}

	keyFlags = (scancode & KBDEXT);
	scancode &= 0xFF;

#if defined(WITH_DEBUG_KBD)
	if (press || release)
		WLog_DBG(TAG, "changing flag %s[0x%08" PRIx32 "] to %s", name, flag,
		         press ? "DOWN" : "RELEASE");
#endif

	if (press)
	{
		if (!freerdp_input_send_keyboard_event(input, keyFlags | KBD_FLAGS_DOWN, scancode))
			return FALSE;
	}

	if (release)
	{
		if (!freerdp_input_send_keyboard_event(input, keyFlags | KBD_FLAGS_RELEASE, scancode))
			return FALSE;
	}

	return TRUE;
}

static BOOL updateFlagStates(rdpInput *input, UINT32 modFlags, UINT32 aKbdModFlags)
{
	updateFlagState(input, modFlags, aKbdModFlags, NSEventModifierFlagCapsLock);
	updateFlagState(input, modFlags, aKbdModFlags, NSEventModifierFlagShift);
	updateFlagState(input, modFlags, aKbdModFlags, NSEventModifierFlagControl);
	updateFlagState(input, modFlags, aKbdModFlags, NSEventModifierFlagOption);
	updateFlagState(input, modFlags, aKbdModFlags, NSEventModifierFlagCommand);
	updateFlagState(input, modFlags, aKbdModFlags, NSEventModifierFlagNumericPad);
	return TRUE;
}

static BOOL releaseFlagStates(rdpInput *input, UINT32 aKbdModFlags)
{
	return updateFlagStates(input, 0, aKbdModFlags);
}

- (void)releaseResources
{
	if (resourcesReleased)
		return;
	resourcesReleased = YES;

	for (int i = 0; i < argc; i++)
		free(argv[i]);
	free(argv);
	argv = nullptr;
	argc = 0;
	free(pixel_data);
	pixel_data = nullptr;

	if (pasteboard_timer)
	{
		[pasteboard_timer invalidate];
		[pasteboard_timer release];
		pasteboard_timer = nil;
	}

	[self waitForMetalWorkToFinish];
	if (metalFramebufferUsesIOSurface && metalFramebufferSemaphore)
		dispatch_semaphore_wait(metalFramebufferSemaphore, DISPATCH_TIME_FOREVER);

	[self lockFramebuffer];
	if (bitmap_context)
	{
		CGContextRelease(bitmap_context);
		bitmap_context = nullptr;
	}
	[metalTexture release];
	metalTexture = nil;
	if (metalFramebufferSurface)
	{
		CFRelease(metalFramebufferSurface);
		metalFramebufferSurface = nullptr;
	}
	metalFramebufferStride = 0;
	metalFramebufferUsesIOSurface = NO;
	metalFramebufferReady = NO;
	pendingFramebufferRect = NSZeroRect;
	pendingDisplayRect = NSZeroRect;
	displayUpdateScheduled = NO;
	context = nullptr;
	instance = nullptr;
	mfc = nullptr;
	is_connected = 0;
	[self unlockFramebuffer];
}

- (void)drawRect:(NSRect)rect
{
	if ([self metalFrameIsReady] || !context)
		return;

	[self lockFramebuffer];

	if (self->bitmap_context)
	{
		CGContextRef cgContext = [[NSGraphicsContext currentContext] CGContext];
		CGImageRef cgImage = CGBitmapContextCreateImage(self->bitmap_context);
		if (cgImage)
		{
			CGContextSaveGState(cgContext);
			CGContextClipToRect(cgContext, rect);

			size_t imgW = CGImageGetWidth(cgImage);
			size_t imgH = CGImageGetHeight(cgImage);
			CGFloat viewW = [self bounds].size.width;
			CGFloat viewH = [self bounds].size.height;

			if (imgW > 0 && imgH > 0 && viewW > 0 && viewH > 0)
			{
				double scaleX = viewW / (double)imgW;
				double scaleY = viewH / (double)imgH;

				// If aspect ratios match closely, render across entire view bounds
				if (fabs(scaleX - scaleY) < 0.005)
				{
					// Zero-latency pixel blit for 60 FPS video and animations
					CGContextSetInterpolationQuality(cgContext, kCGInterpolationNone);
					CGContextDrawImage(cgContext, CGRectMake(0, 0, viewW, viewH), cgImage);
				}
				else
				{
					// Keep aspect ratio (Aspect Fit) so desktop elements never stretch!
					CGContextSetInterpolationQuality(cgContext, kCGInterpolationNone);
					double scale = (scaleX < scaleY) ? scaleX : scaleY;
					double drawW = (double)imgW * scale;
					double drawH = (double)imgH * scale;
					double drawX = (viewW - drawW) / 2.0;
					double drawY = (viewH - drawH) / 2.0;

					[[NSColor colorWithCalibratedWhite:0.08 alpha:1.0] set];
					NSRectFill(rect);

					CGContextDrawImage(cgContext, CGRectMake(drawX, drawY, drawW, drawH), cgImage);
				}
			}

			CGContextRestoreGState(cgContext);
			CGImageRelease(cgImage);
		}
	}
	else
	{
		/* Fill the screen with black */
		[[NSColor blackColor] set];
		NSRectFill(rect);
	}

	[self unlockFramebuffer];
}

- (void)onPasteboardTimerFired:(NSTimer *)timer
{
	UINT32 formatId;
	BOOL formatMatch;
	int changeCount;
	NSString *formatString;
	NSPasteboardItem *item;
	mfContext *clipboardContext = mfc;
	if (!clipboardContext || !pasteboard_rd)
		return;

	[self lockClipboard];
	if (!clipboardContext->clipboard || !clipboardContext->cliprdr)
	{
		[self unlockClipboard];
		return;
	}

	changeCount = (int)[pasteboard_rd changeCount];

	if (changeCount == pasteboard_changecount)
	{
		[self unlockClipboard];
		return;
	}

	pasteboard_changecount = changeCount;
	NSArray *items = [pasteboard_rd pasteboardItems];

	if ([items count] < 1)
	{
		[self unlockClipboard];
		return;
	}

	/* Файлы, скопированные в Finder, передаются серверу как список файлов. */
	NSArray<NSURL *> *fileURLs = [pasteboard_rd
	    readObjectsForClasses:@[ [NSURL class] ]
	                  options:@{ NSPasteboardURLReadingFileURLsOnlyKey : @YES }];
	if ([fileURLs count] > 0 && mac_cliprdr_files_set_local(clipboardContext, fileURLs))
	{
		ClipboardEmpty(clipboardContext->clipboard);
		if (clipboardContext->clipboardSync && clipboardContext->cliprdr)
			mac_cliprdr_send_client_format_list(clipboardContext->cliprdr);
		[self unlockClipboard];
		return;
	}
	mac_cliprdr_files_clear_local(clipboardContext);

	item = [items objectAtIndex:0];
	/**
	 * System-Declared Uniform Type Identifiers:
	 * https://developer.apple.com/library/ios/documentation/Miscellaneous/Reference/UTIRef/Articles/System-DeclaredUniformTypeIdentifiers.html
	 */
	formatMatch = FALSE;
	formatString = [item stringForType:NSPasteboardTypeString];
	if (!formatString)
		formatString = [item stringForType:@"public.utf8-plain-text"];

	if (formatString)
	{
		const char *data = [formatString cStringUsingEncoding:NSUTF8StringEncoding];
		const size_t dataLen = [formatString lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
		formatId = ClipboardRegisterFormat(clipboardContext->clipboard, "text/plain");
		formatMatch = data && formatId &&
		              ClipboardSetData(clipboardContext->clipboard, formatId, data,
		                               (UINT32)(dataLen + 1));
	}

	if (!formatMatch)
	{
		NSData *pngData = mac_clipboard_png_data_for_item(item);
		if (pngData && [pngData length] > 0)
		{
			formatId = ClipboardRegisterFormat(clipboardContext->clipboard, "image/png");
			formatMatch = formatId && ClipboardSetData(clipboardContext->clipboard, formatId,
			                                           [pngData bytes], (UINT32)[pngData length]);
		}
	}

	if (!formatMatch)
		ClipboardEmpty(clipboardContext->clipboard);

	if (clipboardContext->clipboardSync && clipboardContext->cliprdr)
		mac_cliprdr_send_client_format_list(clipboardContext->cliprdr);

	[self unlockClipboard];
}

- (void)pause
{
	dispatch_block_t cleanup = ^{
		if (self->pasteboard_timer)
		{
			[self->pasteboard_timer invalidate];
			[self->pasteboard_timer release];
			self->pasteboard_timer = nil;
		}
		NSArray *trackingAreas = [self.trackingAreas copy];
		for (NSTrackingArea *ta in trackingAreas)
			[self removeTrackingArea:ta];
		[trackingAreas release];
	};

	if ([NSThread isMainThread])
		cleanup();
	else
		dispatch_async(dispatch_get_main_queue(), cleanup);

	if (instance && instance->context && instance->context->input)
		releaseFlagStates(instance->context->input, kbdModFlags);
	kbdModFlags = 0;
}

- (void)resume
{
	if (!self.is_connected)
		return;

	if (instance && instance->context && instance->context->input)
		releaseFlagStates(instance->context->input, kbdModFlags);
	kbdModFlags = 0;
	if (instance && instance->context && instance->context->input)
		freerdp_input_send_focus_in_event(instance->context->input, 0);

	dispatch_async(dispatch_get_main_queue(), ^{
		if (self->resourcesReleased || !self.is_connected)
			return;
		if (!self->pasteboard_rd)
			self->pasteboard_rd = [NSPasteboard generalPasteboard];
		if (!self->pasteboard_wr)
			self->pasteboard_wr = [NSPasteboard generalPasteboard];
		if (self->pasteboard_timer)
		{
			[self->pasteboard_timer invalidate];
			[self->pasteboard_timer release];
			self->pasteboard_timer = nil;
		}
		self->pasteboard_timer =
		    [[NSTimer scheduledTimerWithTimeInterval:0.5
		                                      target:self
		                                    selector:@selector(onPasteboardTimerFired:)
		                                    userInfo:nil
		                                     repeats:YES] retain];

		NSTrackingArea *trackingArea = [[NSTrackingArea alloc]
		    initWithRect:[self visibleRect]
		         options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
		                 NSTrackingCursorUpdate | NSTrackingEnabledDuringMouseDrag |
		                 NSTrackingActiveWhenFirstResponder
		           owner:self
		        userInfo:nil];
		[self addTrackingArea:trackingArea];
		[trackingArea release];
	});
}

- (void)setScrollOffset:(int)xOffset y:(int)yOffset w:(int)width h:(int)height
{
	WINPR_ASSERT(mfc);

	mfc->yCurrentScroll = yOffset;
	mfc->xCurrentScroll = xOffset;
	mfc->client_height = height;
	mfc->client_width = width;
}

static UINT mac_disp_caps(DispClientContext *disp, UINT32 maxNumMonitors,
                          UINT32 maxMonitorAreaFactorA, UINT32 maxMonitorAreaFactorB)
{
	mfContext *mfc = (mfContext *)disp->custom;
	NSLog(@"[MacRDP] DisplayControlCaps received: maxMonitors=%u, A=%u, B=%u",
	      maxNumMonitors, maxMonitorAreaFactorA, maxMonitorAreaFactorB);
	if (mfc)
	{
		mfc->disp_activated = TRUE;
		if (mfc->view)
		{
			MRDPView *view = (MRDPView *)mfc->view;
			NSWindow *window = [view window];
			if (window)
			{
				NSSize size = [[window contentView] bounds].size;
				/* Keep Display Control in logical RDP pixels. Retina density is
				 * communicated through DesktopScaleFactor/DeviceScaleFactor. */
				mac_disp_send_resize(mfc, (int)size.width, (int)size.height);
			}
		}
	}
	return CHANNEL_RC_OK;
}

static void mac_disp_init(mfContext *mfc, DispClientContext *disp)
{
	NSLog(@"[MacRDP] mac_disp_init: registering disp context %p", disp);
	mfc->disp = disp;
	disp->custom = (void *)mfc;
	disp->DisplayControlCaps = mac_disp_caps;

	if (mfc->view)
	{
		MRDPView *view = (MRDPView *)mfc->view;
		NSWindow *window = [view window];
		if (window)
		{
			NSSize size = [[window contentView] bounds].size;
			/* Keep Display Control in logical RDP pixels. Retina density is
			 * communicated through DesktopScaleFactor/DeviceScaleFactor. */
			int w = (int)size.width;
			int h = (int)size.height;
			if (w >= 320 && h >= 240)
			{
				mac_disp_send_resize(mfc, w, h);
			}
		}
	}
}

static void mac_disp_uninit(mfContext *mfc, DispClientContext *disp)
{
	NSLog(@"[MacRDP] mac_disp_uninit: unregistering disp %p", disp);
	if (mfc->disp == disp)
	{
		mfc->disp = nullptr;
		mfc->disp_activated = FALSE;
	}
}

FREERDP_API BOOL mac_disp_send_resize(mfContext *mfc, int width, int height)
{
	if (!mfc || !mfc->disp)
	{
		NSLog(@"[MacRDP] mac_disp_send_resize: disp channel not ready (disp=%p)", mfc ? mfc->disp : NULL);
		return FALSE;
	}

	rdpSettings *settings = mfc->common.context.settings;
	if (!settings)
		return FALSE;

	// Width must be even in RDP
	width &= ~1;

	if (width < DISPLAY_CONTROL_MIN_MONITOR_WIDTH || height < DISPLAY_CONTROL_MIN_MONITOR_HEIGHT)
		return FALSE;

	UINT32 currentWidth = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
	UINT32 currentHeight = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);

	NSLog(@"[MacRDP] mac_disp_send_resize: sending resize to %dx%d (current: %ux%u)",
	      width, height, currentWidth, currentHeight);

	if ((UINT32)width == currentWidth && (UINT32)height == currentHeight)
		return TRUE;

	DISPLAY_CONTROL_MONITOR_LAYOUT layout = { 0 };
	layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
	layout.Left = 0;
	layout.Top = 0;
	layout.Width = (UINT32)width;
	layout.Height = (UINT32)height;
	layout.PhysicalWidth = (UINT32)width;
	layout.PhysicalHeight = (UINT32)height;
	layout.Orientation = 0; // ORIENTATION_LANDSCAPE

	UINT32 desktopScale = freerdp_settings_get_uint32(settings, FreeRDP_DesktopScaleFactor);
	layout.DesktopScaleFactor = (desktopScale > 0) ? desktopScale : 100;
	UINT32 deviceScale = freerdp_settings_get_uint32(settings, FreeRDP_DeviceScaleFactor);
	layout.DeviceScaleFactor = (deviceScale > 0) ? deviceScale : 100;

	UINT rc = mfc->disp->SendMonitorLayout(mfc->disp, 1, &layout);
	NSLog(@"[MacRDP] mac_disp_send_resize: SendMonitorLayout returned status 0x%08X", rc);
	return (rc == CHANNEL_RC_OK);
}

static void mac_OnChannelConnectedEventHandler(void *context, const ChannelConnectedEventArgs *e)
{
	rdpSettings *settings;
	mfContext *mfc = (mfContext *)context;

	WINPR_ASSERT(mfc);
	WINPR_ASSERT(e);

	settings = mfc->common.context.settings;
	WINPR_ASSERT(settings);

	NSLog(@"[MacRDP] Channel connected: %s", e->name);

	if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0)
	{
		mac_cliprdr_init(mfc, (CliprdrClientContext *)e->pInterface);
	}
	else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0 || strcmp(e->name, DISP_CHANNEL_NAME) == 0)
	{
		mac_disp_init(mfc, (DispClientContext *)e->pInterface);
	}
	else if (strcmp(e->name, ENCOMSP_SVC_CHANNEL_NAME) == 0)
	{
	}
	else
	{
		freerdp_client_OnChannelConnectedEventHandler(context, e);
		if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0)
			mac_perf_hook_gfx((RdpgfxClientContext *)e->pInterface);
	}
}

static void mac_OnChannelDisconnectedEventHandler(void *context,
                                                  const ChannelDisconnectedEventArgs *e)
{
	rdpSettings *settings;
	mfContext *mfc = (mfContext *)context;

	WINPR_ASSERT(mfc);
	WINPR_ASSERT(e);

	settings = mfc->common.context.settings;
	WINPR_ASSERT(settings);

	NSLog(@"[MacRDP] Channel disconnected: %s", e->name);

	if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0)
	{
		mac_cliprdr_uninit(mfc, (CliprdrClientContext *)e->pInterface);
	}
	else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0 || strcmp(e->name, DISP_CHANNEL_NAME) == 0)
	{
		mac_disp_uninit(mfc, (DispClientContext *)e->pInterface);
	}
	else if (strcmp(e->name, ENCOMSP_SVC_CHANNEL_NAME) == 0)
	{
	}
	else
		freerdp_client_OnChannelDisconnectedEventHandler(context, e);
}

BOOL mac_pre_connect(freerdp *instance)
{
	rdpSettings *settings;
	rdpUpdate *update;

	WINPR_ASSERT(instance);
	WINPR_ASSERT(instance->context);

	update = instance->context->update;
	WINPR_ASSERT(update);

	update->BeginPaint = mac_begin_paint;
	update->EndPaint = mac_end_paint;
	mac_perf_hook_transport(instance->context);
	update->DesktopResize = mac_desktop_resize;

	settings = instance->context->settings;
	WINPR_ASSERT(settings);

	if (!freerdp_settings_get_string(settings, FreeRDP_ServerHostname))
	{
		WLog_ERR(TAG, "error: server hostname was not specified with /v:<server>[:port]");
		return FALSE;
	}

	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH))
		return FALSE;
	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_MACINTOSH))
		return FALSE;
	if (PubSub_SubscribeChannelConnected(instance->context->pubSub, mac_OnChannelConnectedEventHandler) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(instance->context->pubSub,
	                                        mac_OnChannelDisconnectedEventHandler) < 0)
	{
		PubSub_UnsubscribeChannelConnected(instance->context->pubSub, mac_OnChannelConnectedEventHandler);
		return FALSE;
	}

	return TRUE;
}

BOOL mac_post_connect(freerdp *instance)
{
	rdpGdi *gdi;
	rdpPointer rdp_pointer = WINPR_C_ARRAY_INIT;
	mfContext *mfc;
	MRDPView *view;

	WINPR_ASSERT(instance);

	mfc = (mfContext *)instance->context;
	WINPR_ASSERT(mfc);

	view = (MRDPView *)mfc->view;
	WINPR_ASSERT(view);

	rdp_pointer.size = sizeof(rdpPointer);
	rdp_pointer.New = mf_Pointer_New;
	rdp_pointer.Free = mf_Pointer_Free;
	rdp_pointer.Set = mf_Pointer_Set;
	rdp_pointer.SetNull = mf_Pointer_SetNull;
	rdp_pointer.SetDefault = mf_Pointer_SetDefault;
	rdp_pointer.SetPosition = mf_Pointer_SetPosition;

	BYTE *framebuffer = nullptr;
	UINT32 framebufferStride = 0;
	const BOOL sharedFramebuffer =
	    [view prepareFramebufferStorageWithWidth:(NSUInteger)freerdp_settings_get_uint32(
	                                                  instance->context->settings, FreeRDP_DesktopWidth)
                                         height:(NSUInteger)freerdp_settings_get_uint32(
                                                  instance->context->settings, FreeRDP_DesktopHeight)
                                         buffer:&framebuffer
                                         stride:&framebufferStride];

	if (sharedFramebuffer ?
	        !gdi_init_ex(instance, PIXEL_FORMAT_BGRX32, framebufferStride, framebuffer, nullptr) :
	        !gdi_init(instance, PIXEL_FORMAT_BGRX32))
		return FALSE;

	gdi = instance->context->gdi;
	if (![view configureFramebufferWithWidth:(NSUInteger)gdi->width height:(NSUInteger)gdi->height])
		view->bitmap_context = mac_create_bitmap_context(instance->context);
	[view scheduleFramebufferUpdate:NSMakeRect(0, 0, gdi->width, gdi->height)
	                     displayRect:NSZeroRect];
	graphics_register_pointer(instance->context->graphics, &rdp_pointer);
	/* setup pasteboard (aka clipboard) on the AppKit thread */
	dispatch_async(dispatch_get_main_queue(), ^{
		view->pasteboard_wr = [NSPasteboard generalPasteboard];
		view->pasteboard_rd = [NSPasteboard generalPasteboard];
		view->pasteboard_changecount = -1;
	});
	mfc->appleKeyboardType = mac_detect_keyboard_type();
	return TRUE;
}

void mac_post_disconnect(freerdp *instance)
{
	mfContext *mfc;
	MRDPView *view;
	if (!instance || !instance->context)
		return;

	mfc = (mfContext *)instance->context;
	view = (MRDPView *)mfc->view;

	[view pause];

	PubSub_UnsubscribeChannelConnected(instance->context->pubSub,
	                                   mac_OnChannelConnectedEventHandler);
	PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub,
	                                      mac_OnChannelDisconnectedEventHandler);
	if (view)
		[view lockFramebuffer];
	if (view)
		[view endFramebufferWrite];
	if (view && view->bitmap_context)
	{
		CGContextRelease(view->bitmap_context);
		view->bitmap_context = nullptr;
	}
	if (view)
		view->metalFramebufferReady = NO;
	gdi_free(instance);
	if (view)
		[view unlockFramebuffer];
}

static void mac_run_on_main_thread(dispatch_block_t block)
{
	if ([NSThread isMainThread])
	{
		block();
	}
	else
	{
		dispatch_sync(dispatch_get_main_queue(), block);
	}
}

static BOOL mac_show_auth_dialog(MRDPView *view, NSString *title, char **username, char **password,
                                 char **domain)
{
	WINPR_ASSERT(view);
	WINPR_ASSERT(title);
	WINPR_ASSERT(username);
	WINPR_ASSERT(password);
	WINPR_ASSERT(domain);

	NSString *initUsername = (*username) ? [NSString stringWithCString:*username encoding:NSUTF8StringEncoding] : nil;
	NSString *initPassword = (*password) ? [NSString stringWithCString:*password encoding:NSUTF8StringEncoding] : nil;
	NSString *initDomain = (*domain) ? [NSString stringWithCString:*domain encoding:NSUTF8StringEncoding] : nil;

	free(*username);
	free(*password);
	free(*domain);
	*username = nullptr;
	*password = nullptr;
	*domain = nullptr;

	__block BOOL ok = NO;
	__block NSString *resUsername = nil;
	__block NSString *resPassword = nil;
	__block NSString *resDomain = nil;

	mac_run_on_main_thread(^{
		PasswordDialog *dialog = [PasswordDialog new];
		dialog.serverHostname = title;
		if (initUsername)
			dialog.username = initUsername;
		if (initPassword)
			dialog.password = initPassword;
		if (initDomain)
			dialog.domain = initDomain;

		ok = [dialog runModal:[view window]];
		if (ok)
		{
			resUsername = [dialog.username retain];
			resPassword = [dialog.password retain];
			resDomain = [dialog.domain retain];
		}
		[dialog release];
	});

	if (ok)
	{
		if (resUsername)
		{
			const char *submittedUsername = [resUsername cStringUsingEncoding:NSUTF8StringEncoding];
			const size_t submittedUsernameLen =
			    [resUsername lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
			if (submittedUsername && (submittedUsernameLen > 0))
				*username = strndup(submittedUsername, submittedUsernameLen);
			[resUsername release];
		}

		if (!(*username))
			return FALSE;

		if (resPassword)
		{
			const char *submittedPassword = [resPassword cStringUsingEncoding:NSUTF8StringEncoding];
			const size_t submittedPasswordLen =
			    [resPassword lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
			if (submittedPassword && (submittedPasswordLen > 0))
				*password = strndup(submittedPassword, submittedPasswordLen);
			[resPassword release];
		}

		if (!(*password))
			return FALSE;

		if (resDomain)
		{
			const char *submittedDomain = [resDomain cStringUsingEncoding:NSUTF8StringEncoding];
			const size_t submittedDomainLen =
			    [resDomain lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
			if (submittedDomain && (submittedDomainLen > 0))
				*domain = strndup(submittedDomain, submittedDomainLen);
			[resDomain release];
		}
	}

	return ok;
}

static BOOL mac_authenticate_raw(freerdp *instance, char **username, char **password, char **domain,
                                 rdp_auth_reason reason)
{
	BOOL pinOnly = FALSE;

	WINPR_ASSERT(instance);
	WINPR_ASSERT(instance->context);
	WINPR_ASSERT(instance->context->settings);

	const rdpSettings *settings = instance->context->settings;
	mfContext *mfc = (mfContext *)instance->context;
	MRDPView *view = (MRDPView *)mfc->view;
	NSString *title = nullptr;

	switch (reason)
	{
		case AUTH_SMARTCARD_PIN:
			pinOnly = TRUE;
			title = [NSString
			    stringWithFormat:@"%@:%u",
			                     [NSString stringWithCString:freerdp_settings_get_string(
			                                                     settings, FreeRDP_ServerHostname)
			                                        encoding:NSUTF8StringEncoding],
			                     freerdp_settings_get_uint32(settings, FreeRDP_ServerPort)];
			break;
		case AUTH_TLS:
		case AUTH_RDP:
		case AUTH_NLA:
			title = [NSString
			    stringWithFormat:@"%@:%u",
			                     [NSString stringWithCString:freerdp_settings_get_string(
			                                                     settings, FreeRDP_ServerHostname)
			                                        encoding:NSUTF8StringEncoding],
			                     freerdp_settings_get_uint32(settings, FreeRDP_ServerPort)];
			break;
		case GW_AUTH_HTTP:
		case GW_AUTH_RDG:
		case GW_AUTH_RPC:
			title = [NSString
			    stringWithFormat:@"%@:%u",
			                     [NSString stringWithCString:freerdp_settings_get_string(
			                                                     settings, FreeRDP_GatewayHostname)
			                                        encoding:NSUTF8StringEncoding],
			                     freerdp_settings_get_uint32(settings, FreeRDP_GatewayPort)];
			break;
		default:
			return FALSE;
	}

	if (!username || !password || !domain)
		return FALSE;

	if (!*username && !pinOnly)
	{
		if (!mac_show_auth_dialog(view, title, username, password, domain))
			goto fail;
	}
	else if (!*domain && !pinOnly)
	{
		if (!mac_show_auth_dialog(view, title, username, password, domain))
			goto fail;
	}
	else if (!*password)
	{
		if (!mac_show_auth_dialog(view, title, username, password, domain))
			goto fail;
	}

	return TRUE;
fail:
	free(*username);
	free(*domain);
	free(*password);
	*username = nullptr;
	*domain = nullptr;
	*password = nullptr;
	return FALSE;
}

BOOL mac_authenticate_ex(freerdp *instance, char **username, char **password, char **domain,
                         rdp_auth_reason reason)
{
	WINPR_ASSERT(instance);
	WINPR_ASSERT(username);
	WINPR_ASSERT(password);
	WINPR_ASSERT(domain);

	NSString *title;
	switch (reason)
	{
		case AUTH_NLA:
			break;

		case AUTH_TLS:
		case AUTH_RDP:
		case AUTH_SMARTCARD_PIN: /* in this case password is pin code */
			if ((*username) && (*password))
				return TRUE;
			break;
		case GW_AUTH_HTTP:
		case GW_AUTH_RDG:
		case GW_AUTH_RPC:
			break;
		default:
			return FALSE;
	}

	return mac_authenticate_raw(instance, username, password, domain, reason);
}

DWORD mac_verify_certificate_ex(freerdp *instance, const char *host, UINT16 port,
                                const char *common_name, const char *subject, const char *issuer,
                                const char *fingerprint, DWORD flags)
{
	mfContext *mfc = (mfContext *)instance->context;
	MRDPView *view = (MRDPView *)mfc->view;
	const char *type = "RDP-Server";
	char hostname[8192] = WINPR_C_ARRAY_INIT;

	if (flags & VERIFY_CERT_FLAG_GATEWAY)
		type = "RDP-Gateway";

	if (flags & VERIFY_CERT_FLAG_REDIRECT)
		type = "RDP-Redirect";

	(void)sprintf_s(hostname, sizeof(hostname), "%s %s:%" PRIu16, type, host, port);

	NSString *nsHostname = [NSString stringWithCString:hostname encoding:NSUTF8StringEncoding];
	NSString *nsCommonName = common_name ? [NSString stringWithCString:common_name encoding:NSUTF8StringEncoding] : @"";
	NSString *nsSubject = subject ? [NSString stringWithCString:subject encoding:NSUTF8StringEncoding] : @"";
	NSString *nsIssuer = issuer ? [NSString stringWithCString:issuer encoding:NSUTF8StringEncoding] : @"";
	NSString *nsFingerprint = fingerprint ? [NSString stringWithCString:fingerprint encoding:NSUTF8StringEncoding] : @"";

	__block DWORD result = 0;
	mac_run_on_main_thread(^{
		CertificateDialog *dialog = [CertificateDialog new];
		dialog.serverHostname = nsHostname;
		dialog.commonName = nsCommonName;
		dialog.subject = nsSubject;
		dialog.issuer = nsIssuer;
		dialog.fingerprint = nsFingerprint;

		if (flags & VERIFY_CERT_FLAG_MISMATCH)
			dialog.hostMismatch = TRUE;

		if (flags & VERIFY_CERT_FLAG_CHANGED)
			dialog.changed = TRUE;

		result = (DWORD)[dialog runModal:[view window]];
		[dialog release];
	});

	return result;
}

DWORD mac_verify_changed_certificate_ex(freerdp *instance, const char *host, UINT16 port,
                                        const char *common_name, const char *subject,
                                        const char *issuer, const char *fingerprint,
                                        const char *old_subject, const char *old_issuer,
                                        const char *old_fingerprint, DWORD flags)
{
	mfContext *mfc = (mfContext *)instance->context;
	MRDPView *view = (MRDPView *)mfc->view;
	const char *type = "RDP-Server";
	char hostname[8192];

	if (flags & VERIFY_CERT_FLAG_GATEWAY)
		type = "RDP-Gateway";

	if (flags & VERIFY_CERT_FLAG_REDIRECT)
		type = "RDP-Redirect";

	(void)sprintf_s(hostname, sizeof(hostname), "%s %s:%" PRIu16, type, host, port);

	NSString *nsHostname = [NSString stringWithCString:hostname encoding:NSUTF8StringEncoding];
	NSString *nsCommonName = common_name ? [NSString stringWithCString:common_name encoding:NSUTF8StringEncoding] : @"";
	NSString *nsSubject = subject ? [NSString stringWithCString:subject encoding:NSUTF8StringEncoding] : @"";
	NSString *nsIssuer = issuer ? [NSString stringWithCString:issuer encoding:NSUTF8StringEncoding] : @"";
	NSString *nsFingerprint = fingerprint ? [NSString stringWithCString:fingerprint encoding:NSUTF8StringEncoding] : @"";

	__block DWORD result = 0;
	mac_run_on_main_thread(^{
		CertificateDialog *dialog = [CertificateDialog new];
		dialog.serverHostname = nsHostname;
		dialog.commonName = nsCommonName;
		dialog.subject = nsSubject;
		dialog.issuer = nsIssuer;
		dialog.fingerprint = nsFingerprint;

		if (flags & VERIFY_CERT_FLAG_MISMATCH)
			dialog.hostMismatch = TRUE;

		if (flags & VERIFY_CERT_FLAG_CHANGED)
			dialog.changed = TRUE;

		result = (DWORD)[dialog runModal:[view window]];
		[dialog release];
	});

	return result;
}

int mac_logon_error_info(freerdp *instance, UINT32 data, UINT32 type)
{
	const char *str_data = freerdp_get_logon_error_info_data(data);
	const char *str_type = freerdp_get_logon_error_info_type(type);
	// TODO: Error message dialog
	WLog_INFO(TAG, "Logon Error Info %s [%s]", str_data, str_type);
	return 1;
}

BOOL mf_Pointer_New(rdpContext *context, rdpPointer *pointer)
{
	rdpGdi *gdi;
	NSRect rect;
	NSImage *image;
	NSPoint hotSpot;
	NSCursor *cursor;
	BYTE *cursor_data;
	NSMutableArray *ma;
	NSBitmapImageRep *bmiRep;
	MRDPCursor *mrdpCursor = [[MRDPCursor alloc] init];
	mfContext *mfc = (mfContext *)context;
	MRDPView *view;
	UINT32 format;

	if (!mfc || !context || !pointer)
		return FALSE;

	view = (MRDPView *)mfc->view;
	gdi = context->gdi;

	if (!gdi || !view)
		return FALSE;

	rect.size.width = pointer->width;
	rect.size.height = pointer->height;
	rect.origin.x = pointer->xPos;
	rect.origin.y = pointer->yPos;
	cursor_data = (BYTE *)malloc(rect.size.width * rect.size.height * 4);

	if (!cursor_data)
		return FALSE;

	mrdpCursor->cursor_data = cursor_data;
	format = PIXEL_FORMAT_RGBA32;

	if (!freerdp_image_copy_from_pointer_data(cursor_data, format, 0, 0, 0, pointer->width,
	                                          pointer->height, pointer->xorMaskData,
	                                          pointer->lengthXorMask, pointer->andMaskData,
	                                          pointer->lengthAndMask, pointer->xorBpp, nullptr))
	{
		free(cursor_data);
		mrdpCursor->cursor_data = nullptr;
		return FALSE;
	}

	/* store cursor bitmap image in representation - required by NSImage */
	bmiRep = [[NSBitmapImageRep alloc]
	    initWithBitmapDataPlanes:(unsigned char **)&cursor_data
	                  pixelsWide:rect.size.width
	                  pixelsHigh:rect.size.height
	               bitsPerSample:8
	             samplesPerPixel:4
	                    hasAlpha:YES
	                    isPlanar:NO
	              colorSpaceName:NSDeviceRGBColorSpace
	                bitmapFormat:0
	                 bytesPerRow:rect.size.width * FreeRDPGetBytesPerPixel(format)
	                bitsPerPixel:0];
	mrdpCursor->bmiRep = bmiRep;
	/* create an image using above representation */
	image = [[NSImage alloc] initWithSize:[bmiRep size]];
	[image addRepresentation:bmiRep];
	mrdpCursor->nsImage = image;
	/* need hotspot to create cursor */
	hotSpot.x = pointer->xPos;
	hotSpot.y = pointer->yPos;
	cursor = [[NSCursor alloc] initWithImage:image hotSpot:hotSpot];
	mrdpCursor->nsCursor = cursor;
	mrdpCursor->pointer = pointer;
	/* save cursor for later use in mf_Pointer_Set() */
	ma = view->cursors;
	[ma addObject:mrdpCursor];
	return TRUE;
}

void mf_Pointer_Free(rdpContext *context, rdpPointer *pointer)
{
	mfContext *mfc = (mfContext *)context;
	MRDPView *view = (MRDPView *)mfc->view;
	NSMutableArray *ma = view->cursors;

	for (MRDPCursor *cursor in ma)
	{
		if (cursor->pointer == pointer)
		{
			cursor->nsImage = nil;
			cursor->nsCursor = nil;
			cursor->bmiRep = nil;
			free(cursor->cursor_data);
			[ma removeObject:cursor];
			return;
		}
	}
}

BOOL mf_Pointer_Set(rdpContext *context, rdpPointer *pointer)
{
	mfContext *mfc = (mfContext *)context;
	MRDPView *view = (MRDPView *)mfc->view;
	NSMutableArray *ma = view->cursors;

	for (MRDPCursor *cursor in ma)
	{
		if (cursor->pointer == pointer)
		{
			[view setCursor:cursor->nsCursor];
			return TRUE;
		}
	}

	NSLog(@"Cursor not found");
	return TRUE;
}

BOOL mf_Pointer_SetNull(rdpContext *context)
{
	return TRUE;
}

BOOL mf_Pointer_SetDefault(rdpContext *context)
{
	mfContext *mfc = (mfContext *)context;
	MRDPView *view = (MRDPView *)mfc->view;
	[view setCursor:[NSCursor arrowCursor]];
	return TRUE;
}

static BOOL mf_Pointer_SetPosition(rdpContext *context, UINT32 x, UINT32 y)
{
	mfContext *mfc = (mfContext *)context;

	if (!mfc)
		return FALSE;

	/* TODO: Set pointer position */
	return TRUE;
}

CGContextRef mac_create_bitmap_context(rdpContext *context)
{
	CGContextRef bitmap_context;
	rdpGdi *gdi = context->gdi;
	UINT32 bpp = FreeRDPGetBytesPerPixel(gdi->dstFormat);
	CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();

	if (bpp == 2)
	{
		bitmap_context = CGBitmapContextCreate(
		    gdi->primary_buffer, gdi->width, gdi->height, 5, gdi->stride, colorSpace,
		    kCGBitmapByteOrder16Little | kCGImageAlphaNoneSkipFirst);
	}
	else
	{
		bitmap_context = CGBitmapContextCreate(
		    gdi->primary_buffer, gdi->width, gdi->height, 8, gdi->stride, colorSpace,
		    kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst);
	}

	CGColorSpaceRelease(colorSpace);
	return bitmap_context;
}

BOOL mac_begin_paint(rdpContext *context)
{
	rdpGdi *gdi = context->gdi;
	mfContext *mfc = (mfContext *)context;
	MRDPView *view = mfc ? (MRDPView *)mfc->view : nil;

	if (!gdi || !view)
		return FALSE;

	[view beginFramebufferWrite];
	[view lockFramebuffer];
	gdi->primary->hdc->hwnd->invalid->null = TRUE;
	return TRUE;
}

BOOL mac_end_paint(rdpContext *context)
{
	NSRect newDrawRect;
	NSRect framebufferRect;

	if ((!context) || (!context->gdi))
		return FALSE;

	mfContext *mfc = (mfContext *)context;
	MRDPView *view = (MRDPView *)mfc->view;
	WINPR_ASSERT(view);

	rdpGdi *gdi = context->gdi;

	if (!gdi)
	{
		[view endFramebufferWrite];
		[view unlockFramebuffer];
		return FALSE;
	}

	const int ww = mfc->client_width;
	const int wh = mfc->client_height;
	const int dw = freerdp_settings_get_uint32(mfc->common.context.settings, FreeRDP_DesktopWidth);
	const int dh = freerdp_settings_get_uint32(mfc->common.context.settings, FreeRDP_DesktopHeight);

	HGDI_DC hdc = gdi->primary->hdc;
	WINPR_ASSERT(hdc);
	if (!hdc->hwnd)
	{
		[view endFramebufferWrite];
		[view unlockFramebuffer];
		return TRUE;
	}

	HGDI_WND hwnd = hdc->hwnd;
	WINPR_ASSERT(hwnd->invalid || (hwnd->ninvalid == 0));

	if (hwnd->invalid->null)
	{
		[view endFramebufferWrite];
		[view unlockFramebuffer];
		return TRUE;
	}

	mac_perf_note_server_frame();
	HGDI_RGN invalid = gdi->primary->hdc->hwnd->invalid;
	framebufferRect = NSMakeRect(invalid->x, invalid->y, invalid->w, invalid->h);
	newDrawRect = framebufferRect;
	if (dw <= 0 || dh <= 0 || ww <= 0 || wh <= 0)
	{
		gdi->primary->hdc->hwnd->ninvalid = 0;
		[view endFramebufferWrite];
		[view unlockFramebuffer];
		return TRUE;
	}

	if (freerdp_settings_get_bool(mfc->common.context.settings, FreeRDP_SmartSizing) &&
	    (ww != dw || wh != dh))
	{
		newDrawRect.origin.y = newDrawRect.origin.y * wh / dh - 1;
		newDrawRect.size.height = newDrawRect.size.height * wh / dh + 1;
		newDrawRect.origin.x = newDrawRect.origin.x * ww / dw - 1;
		newDrawRect.size.width = newDrawRect.size.width * ww / dw + 1;
	}
	else
	{
		newDrawRect.origin.y = newDrawRect.origin.y - 1;
		newDrawRect.size.height = newDrawRect.size.height + 1;
		newDrawRect.origin.x = newDrawRect.origin.x - 1;
		newDrawRect.size.width = newDrawRect.size.width + 1;
	}

	windows_to_apple_cords(wh, &newDrawRect);

	if (newDrawRect.origin.x < 0)
	{
		newDrawRect.size.width += newDrawRect.origin.x;
		newDrawRect.origin.x = 0;
	}
	if (newDrawRect.origin.y < 0)
	{
		newDrawRect.size.height += newDrawRect.origin.y;
		newDrawRect.origin.y = 0;
	}
	if (newDrawRect.size.width > ww)
		newDrawRect.size.width = ww - newDrawRect.origin.x;
	if (newDrawRect.size.height > wh)
		newDrawRect.size.height = wh - newDrawRect.origin.y;

	if ((framebufferRect.size.width > 0) && (framebufferRect.size.height > 0))
		[view scheduleFramebufferUpdate:framebufferRect displayRect:newDrawRect];
	gdi->primary->hdc->hwnd->ninvalid = 0;
	[view endFramebufferWrite];
	[view unlockFramebuffer];
	return TRUE;
}

BOOL mac_desktop_resize(rdpContext *context)
{
	ResizeWindowEventArgs e;
	mfContext *mfc = (mfContext *)context;
	MRDPView *view = (MRDPView *)mfc->view;
	rdpSettings *settings = context->settings;

	if (!context->gdi)
		return TRUE;
	if (!view)
		return FALSE;

	BYTE *framebuffer = nullptr;
	UINT32 framebufferStride = 0;
	const BOOL sharedFramebuffer =
	    [view prepareFramebufferStorageWithWidth:(NSUInteger)freerdp_settings_get_uint32(
                                                  settings, FreeRDP_DesktopWidth)
                                         height:(NSUInteger)freerdp_settings_get_uint32(
                                                  settings, FreeRDP_DesktopHeight)
                                         buffer:&framebuffer
                                         stride:&framebufferStride];

	[view lockFramebuffer];

	/* Синхронизация framebufferLock сериализует resize с отрисовкой и upload. */
	if (view->bitmap_context)
	{
		CGContextRelease(view->bitmap_context);
		view->bitmap_context = nullptr;
	}
	mfc->width = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
	mfc->height = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);

	const BOOL resized = sharedFramebuffer ?
        gdi_resize_ex(context->gdi, mfc->width, mfc->height, framebufferStride,
                      PIXEL_FORMAT_BGRX32, framebuffer, nullptr) :
        gdi_resize(context->gdi, mfc->width, mfc->height);
	if (!resized)
	{
		[view unlockFramebuffer];
		return FALSE;
	}

	const BOOL metalConfigured = [view configureFramebufferWithWidth:(NSUInteger)mfc->width
	                                                           height:(NSUInteger)mfc->height];
	if (!metalConfigured)
		view->bitmap_context = mac_create_bitmap_context(context);

	if (!metalConfigured && !view->bitmap_context)
	{
		[view unlockFramebuffer];
		return FALSE;
	}

	if (view)
	{
		NSSize viewSize = [view bounds].size;
		mfc->client_width = (int)viewSize.width;
		mfc->client_height = (int)viewSize.height;
	}
	else
	{
		mfc->client_width = mfc->width;
		mfc->client_height = mfc->height;
	}
	[view scheduleFramebufferUpdate:NSMakeRect(0, 0, mfc->width, mfc->height)
	                     displayRect:NSZeroRect];
	[view unlockFramebuffer];

	/* Новый буфер после смены размера пуст: просим сервер перерисовать экран целиком,
	 * иначе часть картинки (например, половина) остаётся чёрной до обновления. */
	if (context->update && context->update->RefreshRect &&
	    freerdp_settings_get_bool(settings, FreeRDP_RefreshRect) && mfc->width > 0 &&
	    mfc->height > 0 && mfc->width <= 0xFFFF && mfc->height <= 0xFFFF)
	{
		RECTANGLE_16 full = { 0, 0, (UINT16)mfc->width, (UINT16)mfc->height };
		(void)context->update->RefreshRect(context, 1, &full);
	}
	EventArgsInit(&e, "mfreerdp");
	e.width = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
	e.height = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);
	if (PubSub_OnResizeWindow(context->pubSub, context, &e) < 0)
		return FALSE;
	return TRUE;
}

void input_activity_cb(freerdp *instance)
{
	int status;
	wMessage message;
	wMessageQueue *queue;
	status = 1;
	queue = freerdp_get_message_queue(instance, FREERDP_INPUT_MESSAGE_QUEUE);

	if (queue)
	{
		while (MessageQueue_Peek(queue, &message, TRUE))
		{
			status = freerdp_message_queue_process_message(instance, FREERDP_INPUT_MESSAGE_QUEUE,
			                                               &message);

			if (!status)
				break;
		}
	}
	else
	{
		WLog_ERR(TAG, "input_activity_cb: No queue!");
	}
}

/**
 * given a rect with 0,0 at the top left (windows cords)
 * convert it to a rect with 0,0 at the bottom left (apple cords)
 *
 * Note: the formula works for conversions in both directions.
 *
 */

void windows_to_apple_cords(int viewHeight, NSRect *r)
{
	r->origin.y = viewHeight - (r->origin.y + r->size.height);
}

@end
