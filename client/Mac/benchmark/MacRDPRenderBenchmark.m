/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * Native macOS render benchmark for MacRDP
 *
 * Licensed under the Apache License, Version 2.0.
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <errno.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum
{
	DefaultWidth = 1920,
	DefaultHeight = 1080,
	DefaultIterations = 120,
	WarmupIterations = 10,
	BytesPerPixel = 4
};

typedef struct
{
	float position[2];
	float texCoord[2];
} MacRDPVertex;

static uint64_t macrdp_time_ns(void)
{
	static mach_timebase_info_data_t timebase;
	if (timebase.denom == 0)
		(void)mach_timebase_info(&timebase);

	return (uint64_t)((long double)mach_absolute_time() * (long double)timebase.numer /
	                  (long double)timebase.denom);
}

static int compare_double(const void* lhs, const void* rhs)
{
	const double left = *(const double*)lhs;
	const double right = *(const double*)rhs;
	return (left > right) - (left < right);
}

static double percentile(const double* sortedSamples, size_t count, double fraction)
{
	if (count == 0)
		return 0.0;

	const size_t index = (size_t)ceil(fraction * (double)(count - 1));
	return sortedSamples[index < count ? index : count - 1];
}

static void print_statistics(const char* name, double* samples, size_t count, size_t bytes)
{
	qsort(samples, count, sizeof(samples[0]), compare_double);
	const double median = percentile(samples, count, 0.5);
	const double p95 = percentile(samples, count, 0.95);
	const double throughput = median > 0.0 ? (double)bytes / (median * 1000.0) : 0.0;
	const double fps = median > 0.0 ? 1000.0 / median : 0.0;

	printf("%-24s median=%8.3f ms p95=%8.3f ms throughput=%8.1f MB/s fps=%8.1f\n", name,
	       median, p95, throughput, fps);
}

static id<MTLTexture> create_texture(id<MTLDevice> device, NSUInteger width, NSUInteger height,
                                      MTLTextureUsage usage, MTLStorageMode storageMode)
{
	MTLTextureDescriptor* descriptor =
	    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                        width:width
                                                       height:height
                                                    mipmapped:NO];
	descriptor.usage = usage;
	descriptor.storageMode = storageMode;
	id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
	return texture;
}

static uint8_t* create_frame(NSUInteger width, NSUInteger height, size_t stride)
{
	if (height != 0 && stride > SIZE_MAX / height)
		return NULL;

	uint8_t* frame = calloc(1, stride * height);
	if (!frame)
		return NULL;

	for (NSUInteger y = 0; y < height; y++)
	{
		uint32_t* row = (uint32_t*)(frame + y * stride);
		for (NSUInteger x = 0; x < width; x++)
			row[x] = 0xFF000000u | ((uint32_t)(x * 13u) & 0xFFu) |
		             (((uint32_t)(y * 7u) & 0xFFu) << 8) |
		             (((uint32_t)(x + y) & 0xFFu) << 16);
	}

	return frame;
}

static BOOL benchmark_upload(id<MTLTexture> texture, const uint8_t* frame, NSUInteger width,
                             NSUInteger height, NSUInteger iterations, BOOL dirty, const char* name)
{
	const size_t stride = width * BytesPerPixel;
	const NSUInteger regionWidth = dirty ? MAX((NSUInteger)1, width / 2) : width;
	const NSUInteger regionHeight = dirty ? MAX((NSUInteger)1, height / 2) : height;
	const NSUInteger originX = dirty ? width / 4 : 0;
	const NSUInteger originY = dirty ? height / 4 : 0;
	const MTLRegion region = MTLRegionMake2D(originX, originY, regionWidth, regionHeight);
	const uint8_t* source = frame + originY * stride + originX * BytesPerPixel;
	double* samples = calloc(iterations, sizeof(samples[0]));
	if (!samples)
		return NO;

	for (NSUInteger i = 0; i < WarmupIterations; i++)
		[texture replaceRegion:region mipmapLevel:0 withBytes:source bytesPerRow:stride];

	for (NSUInteger i = 0; i < iterations; i++)
	{
		const uint64_t start = macrdp_time_ns();
		[texture replaceRegion:region mipmapLevel:0 withBytes:source bytesPerRow:stride];
		samples[i] = (double)(macrdp_time_ns() - start) / 1000000.0;
	}

	print_statistics(name, samples, iterations, regionWidth * regionHeight * BytesPerPixel);
	free(samples);
	return YES;
}

static BOOL render_frame(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline,
                         id<MTLTexture> source, id<MTLTexture> target, id<MTLSamplerState> sampler)
{
	id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
	if (!commandBuffer)
		return NO;

	MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0.08, 0.08, 0.08, 1.0);

	id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
	if (!encoder)
		return NO;

	const MacRDPVertex vertices[] = {
	    { { -1.0f, -1.0f }, { 0.0f, 1.0f } },
	    { { 1.0f, -1.0f }, { 1.0f, 1.0f } },
	    { { -1.0f, 1.0f }, { 0.0f, 0.0f } },
	    { { 1.0f, 1.0f }, { 1.0f, 0.0f } },
	};
	[encoder setRenderPipelineState:pipeline];
	[encoder setVertexBytes:vertices length:sizeof(vertices) atIndex:0];
	[encoder setFragmentTexture:source atIndex:0];
	[encoder setFragmentSamplerState:sampler atIndex:0];
	[encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
	[encoder endEncoding];
	[commandBuffer commit];
	[commandBuffer waitUntilCompleted];

	return [commandBuffer status] == MTLCommandBufferStatusCompleted;
}

static BOOL benchmark_render(id<MTLDevice> device, id<MTLTexture> source, NSUInteger width,
                             NSUInteger height, NSUInteger iterations)
{
	static NSString* const shaderSource =
	    @"#include <metal_stdlib>\n"
	     "using namespace metal;\n"
	     "struct Vertex { float2 position; float2 texCoord; };\n"
	     "struct VertexOut { float4 position [[position]]; float2 texCoord; };\n"
	     "vertex VertexOut vertex_main(const device Vertex* vertices [[buffer(0)]], uint id [[vertex_id]]) {\n"
	     "  VertexOut output; output.position = float4(vertices[id].position, 0.0, 1.0);\n"
	     "  output.texCoord = vertices[id].texCoord; return output;\n"
	     "}\n"
	     "fragment half4 fragment_main(VertexOut input [[stage_in]], texture2d<half> source [[texture(0)]],\n"
	     " sampler samplerState [[sampler(0)]]) { return source.sample(samplerState, input.texCoord); }\n";
	NSError* error = nil;
	id<MTLLibrary> library = [device newLibraryWithSource:shaderSource options:nil error:&error];
	if (!library)
	{
		fprintf(stderr, "Metal shader compilation failed: %s\n",
		        error ? [[error description] UTF8String] : "unknown error");
		return NO;
	}

	id<MTLFunction> vertexFunction = [library newFunctionWithName:@"vertex_main"];
	id<MTLFunction> fragmentFunction = [library newFunctionWithName:@"fragment_main"];
	MTLRenderPipelineDescriptor* pipelineDescriptor = [[MTLRenderPipelineDescriptor alloc] init];
	pipelineDescriptor.vertexFunction = vertexFunction;
	pipelineDescriptor.fragmentFunction = fragmentFunction;
	pipelineDescriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:pipelineDescriptor
	                                                                                error:&error];
	[pipelineDescriptor release];
	[vertexFunction release];
	[fragmentFunction release];
	[library release];
	if (!pipeline)
	{
		fprintf(stderr, "Metal pipeline creation failed: %s\n",
		        error ? [[error description] UTF8String] : "unknown error");
		return NO;
	}

	MTLSamplerDescriptor* samplerDescriptor = [[MTLSamplerDescriptor alloc] init];
	samplerDescriptor.minFilter = MTLSamplerMinMagFilterLinear;
	samplerDescriptor.magFilter = MTLSamplerMinMagFilterLinear;
	samplerDescriptor.mipFilter = MTLSamplerMipFilterNotMipmapped;
	samplerDescriptor.sAddressMode = MTLSamplerAddressModeClampToEdge;
	samplerDescriptor.tAddressMode = MTLSamplerAddressModeClampToEdge;
	samplerDescriptor.rAddressMode = MTLSamplerAddressModeClampToEdge;
	id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:samplerDescriptor];
	[samplerDescriptor release];
	if (!sampler)
	{
		[pipeline release];
		return NO;
	}

	id<MTLTexture> target = create_texture(device, width, height, MTLTextureUsageRenderTarget,
	                                       MTLStorageModePrivate);
	id<MTLCommandQueue> queue = [device newCommandQueue];
	if (!target || !queue)
	{
		[target release];
		[queue release];
		[sampler release];
		[pipeline release];
		return NO;
	}

	for (NSUInteger i = 0; i < WarmupIterations; i++)
	{
		if (!render_frame(queue, pipeline, source, target, sampler))
		{
			[target release];
			[queue release];
			[sampler release];
			[pipeline release];
			return NO;
		}
	}

	double* samples = calloc(iterations, sizeof(samples[0]));
	BOOL success = samples != NULL;
	for (NSUInteger i = 0; success && i < iterations; i++)
	{
		const uint64_t start = macrdp_time_ns();
		success = render_frame(queue, pipeline, source, target, sampler);
		samples[i] = (double)(macrdp_time_ns() - start) / 1000000.0;
	}

	if (success)
		print_statistics("gpu.compose", samples, iterations, width * height * BytesPerPixel);
	free(samples);
	[target release];
	[queue release];
	[sampler release];
	[pipeline release];
	return success;
}

static BOOL parse_positive_value(const char* value, NSUInteger* result)
{
	char* end = NULL;
	errno = 0;
	const unsigned long long parsed = strtoull(value, &end, 10);
	if (errno != 0 || end == value || *end != '\0' || parsed == 0 || parsed > SIZE_MAX)
		return NO;

	*result = (NSUInteger)parsed;
	return YES;
}

static BOOL parse_arguments(int argc, char* argv[], NSUInteger* width, NSUInteger* height,
                            NSUInteger* iterations)
{
	for (int i = 1; i < argc; i++)
	{
		NSUInteger* destination = NULL;
		if (strcmp(argv[i], "--width") == 0)
			destination = width;
		else if (strcmp(argv[i], "--height") == 0)
			destination = height;
		else if (strcmp(argv[i], "--iterations") == 0)
			destination = iterations;
		else
		{
			fprintf(stderr, "Usage: %s [--width N] [--height N] [--iterations N]\n", argv[0]);
			return NO;
		}

		if (++i >= argc || !parse_positive_value(argv[i], destination))
		{
			fprintf(stderr, "Invalid value for %s\n", argv[i - 1]);
			return NO;
		}
	}

	return *width <= 16384 && *height <= 16384 && *iterations >= 10 && *iterations <= 10000;
}

int main(int argc, char* argv[])
{
	@autoreleasepool
	{
		NSUInteger width = DefaultWidth;
		NSUInteger height = DefaultHeight;
		NSUInteger iterations = DefaultIterations;
		if (!parse_arguments(argc, argv, &width, &height, &iterations))
			return EXIT_FAILURE;

		const size_t stride = width * BytesPerPixel;
		if (width != 0 && stride / BytesPerPixel != width)
			return EXIT_FAILURE;

		uint8_t* frame = create_frame(width, height, stride);
		if (!frame)
		{
			fprintf(stderr, "Unable to allocate the synthetic framebuffer\n");
			return EXIT_FAILURE;
		}

		id<MTLDevice> device = MTLCreateSystemDefaultDevice();
		if (!device)
		{
			fprintf(stderr, "Metal device is unavailable\n");
			free(frame);
			return EXIT_FAILURE;
		}

		id<MTLTexture> source = create_texture(device, width, height, MTLTextureUsageShaderRead,
		                                       MTLStorageModeShared);
		if (!source)
		{
			fprintf(stderr, "Unable to allocate the source texture\n");
			[device release];
			free(frame);
			return EXIT_FAILURE;
		}

		printf("MacRDP Metal benchmark\n");
		printf("device=%s frame=%lux%lu iterations=%lu\n", [[device name] UTF8String],
		       (unsigned long)width, (unsigned long)height, (unsigned long)iterations);

		const BOOL uploadSucceeded =
		    benchmark_upload(source, frame, width, height, iterations, NO, "upload.full");
		const BOOL dirtyUploadSucceeded =
		    benchmark_upload(source, frame, width, height, iterations, YES, "dirty.upload.50pct");
		const BOOL renderSucceeded = benchmark_render(device, source, width, height, iterations);

		[source release];
		[device release];
		free(frame);
		return uploadSucceeded && dirtyUploadSucceeded && renderSucceeded ? EXIT_SUCCESS : EXIT_FAILURE;
	}
}
