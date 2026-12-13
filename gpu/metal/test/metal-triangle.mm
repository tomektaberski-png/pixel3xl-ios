/*
 * metal-triangle.mm - first Metal on the Pixel 3: the AdrenoMetal frontend
 * (/usr/lib/bluemetal.dylib) over metal2vulkan and Turnip (/usr/lib/bluevk.dylib).
 *
 *   metal-triangle [path to bluevk.dylib] [out.ppm]
 *
 * 1. opens the Metal device and loads the built-in metallib (metal-triangle.metal);
 * 2. COMPUTE: 1024 threads compute out[i] = in[i] * 3 + 1, checked on the CPU;
 * 3. DRAW: one orange triangle into a 256x256 BGRA8 texture cleared to black, copied
 *    to a buffer by a blit, its pixels checked and written as a PPM.
 * Exit 0 only if both pass. Copyright (c) 2026 pixel3-ios. MIT licence.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <sys/stat.h>

#include "metal_triangle_lib.h"

extern "C" id native_bridge_metal_open(const char *loader, const char *cache, uint64_t registryID,
                                       void (*missing)(const char *, const char *));
extern "C" uint64_t native_bridge_metal_first_problem(char *out, size_t size);
extern "C" size_t native_bridge_metal_status(char *out, size_t size);

static void
missing(const char *cls, const char *sel)
{
	printf("metal-triangle: not implemented: [%s %s]\n", cls, sel);
}

static void
problems(void)
{
	char text[1024] = "";
	uint64_t n = native_bridge_metal_first_problem(text, sizeof text);
	if (n)
		printf("metal-triangle: %llu problem(s), first: %s\n", (unsigned long long)n, text);
	native_bridge_metal_status(text, sizeof text);
	printf("metal-triangle: status: %s\n", text);
}

#define W 256
#define H 256

int
main(int argc, char **argv)
{
	@autoreleasepool {
		const char *vk = argc > 1 ? argv[1] : "/usr/lib/bluevk.dylib";
		const char *ppm = argc > 2 ? argv[2] : "/var/mobile/metal-triangle.ppm";
		const char *cache = "/var/mobile/Library/Caches/bluemetal";
		mkdir("/var/mobile/Library/Caches", 0755);
		mkdir(cache, 0755);

		id<MTLDevice> dev = native_bridge_metal_open(vk, cache, 0, missing);
		if (!dev) {
			printf("metal-triangle: no device\n");
			problems();
			return 1;
		}
		printf("metal-triangle: device \"%s\"\n", dev.name.UTF8String);

		NSError *err = nil;
		dispatch_data_t data = dispatch_data_create(shaders_metallib, shaders_metallib_len, NULL,
		                                            DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&err];
		if (!lib) {
			printf("metal-triangle: library refused: %s\n", err.description.UTF8String);
			problems();
			return 1;
		}
		printf("metal-triangle: library with %lu functions\n", (unsigned long)lib.functionNames.count);
		id<MTLCommandQueue> q = [dev newCommandQueue];

		/* ---- COMPUTE ----------------------------------------------------------------- */
		int compute_ok = 0;
		{
			id<MTLFunction> fn = [lib newFunctionWithName:@"add"];
			id<MTLComputePipelineState> ps = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
			if (!ps) {
				printf("metal-triangle: compute pipeline refused: %s\n", err.description.UTF8String);
			} else {
				const NSUInteger n = 1024;
				id<MTLBuffer> in = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
				id<MTLBuffer> out = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
				uint32_t *pi = (uint32_t *)in.contents, *po = (uint32_t *)out.contents;
				for (NSUInteger i = 0; i < n; i++) {
					pi[i] = (uint32_t)(i * 2654435761u);
					po[i] = 0xdeadbeef;
				}
				id<MTLCommandBuffer> cb = [q commandBuffer];
				id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
				[ce setComputePipelineState:ps];
				[ce setBuffer:in offset:0 atIndex:0];
				[ce setBuffer:out offset:0 atIndex:1];
				[ce dispatchThreadgroups:MTLSizeMake(n / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
				[ce endEncoding];
				[cb commit];
				[cb waitUntilCompleted];
				NSUInteger bad = 0;
				for (NSUInteger i = 0; i < n; i++)
					bad += po[i] != pi[i] * 3u + 1u;
				compute_ok = cb.status == MTLCommandBufferStatusCompleted && bad == 0;
				printf("metal-triangle: COMPUTE %s: status %ld, wrong %lu of %lu (out[1] %08x, want %08x)%s%s\n",
				       compute_ok ? "ok" : "FAILED", (long)cb.status, (unsigned long)bad, (unsigned long)n,
				       po[1], pi[1] * 3u + 1u, cb.error ? ", error " : "",
				       cb.error ? cb.error.description.UTF8String : "");
			}
		}

		/* ---- DRAW -------------------------------------------------------------------- */
		int draw_ok = 0;
		{
			MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
			rd.vertexFunction = [lib newFunctionWithName:@"tri_vert"];
			rd.fragmentFunction = [lib newFunctionWithName:@"tri_frag"];
			rd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
			id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:rd error:&err];
			if (!ps) {
				printf("metal-triangle: render pipeline refused: %s\n", err.description.UTF8String);
			} else {
				MTLTextureDescriptor *td = [MTLTextureDescriptor
				    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
				td.usage = MTLTextureUsageRenderTarget;
				td.storageMode = MTLStorageModePrivate;
				id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
				id<MTLBuffer> px = [dev newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];
				memset(px.contents, 0x55, W * H * 4);

				MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
				rp.colorAttachments[0].texture = tex;
				rp.colorAttachments[0].loadAction = MTLLoadActionClear;
				rp.colorAttachments[0].storeAction = MTLStoreActionStore;
				rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
				id<MTLCommandBuffer> cb = [q commandBuffer];
				id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
				[re setRenderPipelineState:ps];
				[re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
				[re endEncoding];
				id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
				[be copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
				         sourceSize:MTLSizeMake(W, H, 1) toBuffer:px destinationOffset:0
				    destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
				[be endEncoding];
				[cb commit];
				[cb waitUntilCompleted];

				const uint32_t *p = (const uint32_t *)px.contents;
				NSUInteger lit = 0, orange = 0, black = 0, other = 0;
				for (NSUInteger i = 0; i < W * H; i++) {
					uint32_t v = p[i];
					/* BGRA8 little endian: 0xAARRGGBB; orange is ff ff 7f/80 00 */
					if (v == 0xff000000u)
						black++;
					else if ((v & 0xffff0000u) == 0xffff0000u && ((v >> 8 & 0xff) == 0x7f || (v >> 8 & 0xff) == 0x80) &&
					         (v & 0xff) == 0)
						orange++;
					else
						other++;
				}
				lit = W * H - black;
				uint32_t centre = p[(H / 2) * W + W / 2], corner = p[5 * W + 5];
				/* the triangle covers 0.5 * 1.6 * 1.6 / 4 = 32% of the target: ~20972 pixels */
				draw_ok = cb.status == MTLCommandBufferStatusCompleted && orange > 19500 && orange < 22500 &&
				          other == 0 && corner == 0xff000000u && (centre & 0xffff0000u) == 0xffff0000u;
				printf("metal-triangle: DRAW %s: status %ld, centre %08x, corner %08x, orange %lu, black %lu, "
				       "other %lu, lit %lu (want ~20972)%s%s\n",
				       draw_ok ? "ok" : "FAILED", (long)cb.status, centre, corner, (unsigned long)orange,
				       (unsigned long)black, (unsigned long)other, (unsigned long)lit,
				       cb.error ? ", error " : "", cb.error ? cb.error.description.UTF8String : "");
				if (FILE *f = fopen(ppm, "wb")) {
					fprintf(f, "P6\n%d %d\n255\n", W, H);
					for (NSUInteger i = 0; i < W * H; i++) {
						uint8_t rgb[3] = { (uint8_t)(p[i] >> 16), (uint8_t)(p[i] >> 8), (uint8_t)p[i] };
						fwrite(rgb, 1, 3, f);
					}
					fclose(f);
					printf("metal-triangle: wrote %s\n", ppm);
				}
			}
		}
		problems();
		return compute_ok && draw_ok ? 0 : 2;
	}
}
