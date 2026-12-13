/*
 * vk-storage.c - the two Vulkan floors metal2vulkan needs that the A630 lacked before
 * patch 0007, checked on the GPU:
 *   1. storageBuffer8BitAccess / storageBuffer16BitAccess: vk-storage.comp reads 8- and
 *      16-bit values and writes them back, neighbouring invocations writing neighbouring
 *      bytes of one dword at once (the emulation's iand+ior atomics). Every value is
 *      checked on the CPU.
 *   2. VK_KHR_calibrated_timestamps: DEVICE and the host clock read together twice,
 *      200 ms apart; the GPU clock must advance at 19.2 MHz against the host's.
 *
 *   vk-storage [path to libvulkan_freedreno.dylib]   (default /usr/lib/bluevk.dylib)
 *
 * Prints "STORAGE ok" and "TIMESTAMPS ok" on success; exit status 0 only if both pass.
 * On the Mac (fake BlueGPU, executes nothing) it checks the call sequence only.
 *
 * Copyright (c) 2026 pixel3-ios. MIT licence.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

#include "vk_storage_spv.h"

/* from vk_icd.h (not in every SDK's vulkan.h) */
typedef VkResult (VKAPI_PTR *PFN_vkNegotiateLoaderICDInterfaceVersion)(uint32_t *pVersion);

#define N 1024u                 /* invocations, 16 workgroups of 64 */
#define REGION 0x4000u          /* each buffer's offset step in the one allocation */
#define SIZE (5 * REGION)

static PFN_vkGetInstanceProcAddr gipa;
static VkInstance inst;

#define CHECK(call) do { VkResult r_ = (call); if (r_ != VK_SUCCESS) { \
	fprintf(stderr, "vk-storage: %s -> %d\n", #call, r_); return 1; } } while (0)
#define FN(name) PFN_##name name = (PFN_##name)gipa(inst, #name)

static uint8_t in8(uint32_t k) { return (uint8_t)(k * 37u + 11u); }
static uint16_t in16(uint32_t k) { return (uint16_t)(k * 0x9e37u + 0x55u); }

int
main(int argc, char **argv)
{
	const char *lib = argc > 1 ? argv[1] : "/usr/lib/bluevk.dylib";
	int fake = getenv("VK_STORAGE_FAKE") != NULL;
	void *h = dlopen(lib, RTLD_NOW | RTLD_LOCAL);
	if (!h) {
		fprintf(stderr, "vk-storage: dlopen %s: %s\n", lib, dlerror());
		return 1;
	}
	PFN_vkNegotiateLoaderICDInterfaceVersion neg =
	    (PFN_vkNegotiateLoaderICDInterfaceVersion)dlsym(h, "vk_icdNegotiateLoaderICDInterfaceVersion");
	gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vk_icdGetInstanceProcAddr");
	if (!neg || !gipa) {
		fprintf(stderr, "vk-storage: no ICD entry points\n");
		return 1;
	}
	uint32_t icd = 5;
	CHECK(neg(&icd));

	PFN_vkCreateInstance vkCreateInstance = (PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance");
	VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "vk-storage",
	                          .apiVersion = VK_API_VERSION_1_3 };
	VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
	CHECK(vkCreateInstance(&ici, NULL, &inst));

	FN(vkEnumeratePhysicalDevices);
	FN(vkGetPhysicalDeviceProperties);
	FN(vkGetPhysicalDeviceFeatures2);
	FN(vkGetPhysicalDeviceMemoryProperties);
	FN(vkEnumerateDeviceExtensionProperties);
	FN(vkGetPhysicalDeviceCalibrateableTimeDomainsKHR);
	FN(vkGetDeviceProcAddr);
	FN(vkCreateDevice);
	uint32_t n = 1;
	VkPhysicalDevice pd;
	CHECK(vkEnumeratePhysicalDevices(inst, &n, &pd));
	VkPhysicalDeviceProperties props;
	vkGetPhysicalDeviceProperties(pd, &props);
	printf("vk-storage: device \"%s\", Vulkan %u.%u.%u, timestampPeriod %.3f ns\n", props.deviceName,
	    VK_API_VERSION_MAJOR(props.apiVersion), VK_API_VERSION_MINOR(props.apiVersion),
	    VK_API_VERSION_PATCH(props.apiVersion), props.limits.timestampPeriod);

	VkPhysicalDeviceVulkan12Features f12 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES };
	VkPhysicalDeviceVulkan11Features f11 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES,
	                                         .pNext = &f12 };
	VkPhysicalDeviceFeatures2 f2 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &f11 };
	vkGetPhysicalDeviceFeatures2(pd, &f2);
	printf("vk-storage: storageBuffer8BitAccess %u, storageBuffer16BitAccess %u, shaderInt8 %u, shaderInt16 %u\n",
	    f12.storageBuffer8BitAccess, f11.storageBuffer16BitAccess, f12.shaderInt8, f2.features.shaderInt16);
	if (!f12.storageBuffer8BitAccess || !f11.storageBuffer16BitAccess || !f12.shaderInt8 || !f2.features.shaderInt16) {
		fprintf(stderr, "vk-storage: a required feature is missing\n");
		return 1;
	}

	uint32_t ne = 0;
	CHECK(vkEnumerateDeviceExtensionProperties(pd, NULL, &ne, NULL));
	VkExtensionProperties *ext = calloc(ne, sizeof *ext);
	CHECK(vkEnumerateDeviceExtensionProperties(pd, NULL, &ne, ext));
	int has_cal = 0;
	for (uint32_t i = 0; i < ne; i++)
		has_cal |= !strcmp(ext[i].extensionName, VK_KHR_CALIBRATED_TIMESTAMPS_EXTENSION_NAME);
	printf("vk-storage: %s %s\n", VK_KHR_CALIBRATED_TIMESTAMPS_EXTENSION_NAME, has_cal ? "offered" : "MISSING");

	VkPhysicalDeviceVulkan12Features e12 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
	                                         .storageBuffer8BitAccess = VK_TRUE, .shaderInt8 = VK_TRUE };
	VkPhysicalDeviceVulkan11Features e11 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES,
	                                         .pNext = &e12, .storageBuffer16BitAccess = VK_TRUE };
	VkPhysicalDeviceFeatures2 e2 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &e11,
	                                 .features = { .shaderInt16 = VK_TRUE } };
	const char *exts[] = { VK_KHR_CALIBRATED_TIMESTAMPS_EXTENSION_NAME };
	float prio = 1.0f;
	VkDeviceQueueCreateInfo qci = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
	                                .queueFamilyIndex = 0, .queueCount = 1, .pQueuePriorities = &prio };
	VkDeviceCreateInfo dci = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &e2,
	                           .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci,
	                           .enabledExtensionCount = has_cal ? 1 : 0, .ppEnabledExtensionNames = exts };
	VkDevice dev;
	CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
#define DFN(name) PFN_##name name = (PFN_##name)vkGetDeviceProcAddr(dev, #name)
	DFN(vkGetDeviceQueue); DFN(vkCreateBuffer); DFN(vkGetBufferMemoryRequirements);
	DFN(vkAllocateMemory); DFN(vkBindBufferMemory); DFN(vkMapMemory); DFN(vkCreateCommandPool);
	DFN(vkAllocateCommandBuffers); DFN(vkBeginCommandBuffer); DFN(vkEndCommandBuffer);
	DFN(vkCreateFence); DFN(vkQueueSubmit); DFN(vkWaitForFences); DFN(vkDestroyDevice);
	DFN(vkCreateShaderModule); DFN(vkCreateDescriptorSetLayout); DFN(vkCreatePipelineLayout);
	DFN(vkCreateComputePipelines); DFN(vkCreateDescriptorPool); DFN(vkAllocateDescriptorSets);
	DFN(vkUpdateDescriptorSets); DFN(vkCmdBindPipeline); DFN(vkCmdBindDescriptorSets);
	DFN(vkCmdDispatch); DFN(vkCmdPipelineBarrier);

	/* ---- 1. 8/16-bit storage ------------------------------------------------------------- */
	VkQueue q;
	vkGetDeviceQueue(dev, 0, 0, &q);
	VkBufferCreateInfo bci = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = SIZE,
	                           .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT };
	VkBuffer buf;
	CHECK(vkCreateBuffer(dev, &bci, NULL, &buf));
	VkMemoryRequirements req;
	vkGetBufferMemoryRequirements(dev, buf, &req);
	VkPhysicalDeviceMemoryProperties mp;
	vkGetPhysicalDeviceMemoryProperties(pd, &mp);
	uint32_t type = UINT32_MAX;
	VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
	for (uint32_t i = 0; i < mp.memoryTypeCount && type == UINT32_MAX; i++)
		if ((req.memoryTypeBits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & want) == want)
			type = i;
	if (type == UINT32_MAX) {
		fprintf(stderr, "vk-storage: no host-visible coherent memory type\n");
		return 1;
	}
	VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
	                             .allocationSize = req.size, .memoryTypeIndex = type };
	VkDeviceMemory mem;
	CHECK(vkAllocateMemory(dev, &mai, NULL, &mem));
	CHECK(vkBindBufferMemory(dev, buf, mem, 0));
	uint8_t *p;
	CHECK(vkMapMemory(dev, mem, 0, SIZE, 0, (void **)&p));
	memset(p, 0xee, SIZE);  /* the out regions' bytes past N must stay 0xee */
	for (uint32_t k = 0; k < N; k++) {
		p[0 * REGION + k] = in8(k);
		memcpy(p + 1 * REGION + 2 * k, &(uint16_t){ in16(k) }, 2);
	}

	VkShaderModuleCreateInfo smi = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
	                                 .codeSize = sizeof vk_storage_spv, .pCode = vk_storage_spv };
	VkShaderModule sm;
	CHECK(vkCreateShaderModule(dev, &smi, NULL, &sm));
	VkDescriptorSetLayoutBinding binds[5];
	for (uint32_t i = 0; i < 5; i++)
		binds[i] = (VkDescriptorSetLayoutBinding){ .binding = i, .descriptorCount = 1,
		    .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT };
	VkDescriptorSetLayoutCreateInfo dli = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
	                                        .bindingCount = 5, .pBindings = binds };
	VkDescriptorSetLayout dsl;
	CHECK(vkCreateDescriptorSetLayout(dev, &dli, NULL, &dsl));
	VkPipelineLayoutCreateInfo pli = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
	                                   .setLayoutCount = 1, .pSetLayouts = &dsl };
	VkPipelineLayout pl;
	CHECK(vkCreatePipelineLayout(dev, &pli, NULL, &pl));
	VkComputePipelineCreateInfo cpi = { .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
	    .stage = { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
	               .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = sm, .pName = "main" },
	    .layout = pl };
	VkPipeline pipe;
	CHECK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &cpi, NULL, &pipe));
	printf("vk-storage: compute pipeline created\n");

	VkDescriptorPoolSize ps = { .type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 5 };
	VkDescriptorPoolCreateInfo dpi = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
	                                   .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &ps };
	VkDescriptorPool dp;
	CHECK(vkCreateDescriptorPool(dev, &dpi, NULL, &dp));
	VkDescriptorSetAllocateInfo dai = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
	                                    .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &dsl };
	VkDescriptorSet ds;
	CHECK(vkAllocateDescriptorSets(dev, &dai, &ds));
	const VkDeviceSize sizes[5] = { N, 2 * N, N, 2 * N, 4 * N };
	VkDescriptorBufferInfo dbi[5];
	VkWriteDescriptorSet wr[5];
	for (uint32_t i = 0; i < 5; i++) {
		dbi[i] = (VkDescriptorBufferInfo){ .buffer = buf, .offset = i * REGION, .range = sizes[i] };
		wr[i] = (VkWriteDescriptorSet){ .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds,
		    .dstBinding = i, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
		    .pBufferInfo = &dbi[i] };
	}
	vkUpdateDescriptorSets(dev, 5, wr, 0, NULL);

	VkCommandPoolCreateInfo pci = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = 0 };
	VkCommandPool pool;
	CHECK(vkCreateCommandPool(dev, &pci, NULL, &pool));
	VkCommandBufferAllocateInfo cai = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
	                                    .commandPool = pool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
	                                    .commandBufferCount = 1 };
	VkCommandBuffer cb;
	CHECK(vkAllocateCommandBuffers(dev, &cai, &cb));
	VkCommandBufferBeginInfo cbi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
	CHECK(vkBeginCommandBuffer(cb, &cbi));
	vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
	vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
	vkCmdDispatch(cb, N / 64, 1, 1);
	VkMemoryBarrier mb = { .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
	                       .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT };
	vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0,
	                     1, &mb, 0, NULL, 0, NULL);
	CHECK(vkEndCommandBuffer(cb));
	VkFenceCreateInfo fci = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
	VkFence fence;
	CHECK(vkCreateFence(dev, &fci, NULL, &fence));
	VkSubmitInfo si = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cb };
	CHECK(vkQueueSubmit(q, 1, &si, fence));
	CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, 2000000000ull));

	uint32_t bad8 = 0, bad16 = 0, bad32 = 0, spill = 0, first = UINT32_MAX;
	for (uint32_t k = 0; k < N; k++) {
		uint8_t a = in8(k);
		uint16_t b = in16(k), o16;
		uint32_t o32;
		memcpy(&o16, p + 3 * REGION + 2 * k, 2);
		memcpy(&o32, p + 4 * REGION + 4 * k, 4);
		int e8 = p[2 * REGION + k] != (uint8_t)((a ^ 0x5au) + k);
		int e16 = o16 != (uint16_t)((b ^ 0xa55au) + k * 3u);
		int e32 = o32 != (a | ((uint32_t)b << 8) | 0xc0000000u);
		bad8 += e8; bad16 += e16; bad32 += e32;
		if ((e8 || e16 || e32) && first == UINT32_MAX)
			first = k;
	}
	for (uint32_t k = N; k < REGION; k++)
		spill += p[2 * REGION + k] != 0xee;
	for (uint32_t k = 2 * N; k < REGION; k++)
		spill += p[3 * REGION + k] != 0xee;
	int storage_ok = !bad8 && !bad16 && !bad32 && !spill;
	if (first != UINT32_MAX)
		printf("vk-storage: first wrong index %u: o8 %02x o16 %02x%02x o32 %08x\n", first,
		    p[2 * REGION + first], p[3 * REGION + 2 * first + 1], p[3 * REGION + 2 * first],
		    *(uint32_t *)(p + 4 * REGION + 4 * first));
	printf("vk-storage: STORAGE %s: wrong 8-bit %u, 16-bit %u, 32-bit %u of %u; bytes past the end touched %u\n",
	    storage_ok ? "ok" : "FAILED", bad8, bad16, bad32, N, spill);

	/* ---- 2. calibrated timestamps --------------------------------------------------------- */
	int ts_ok = 0;
	if (has_cal) {
		uint32_t nd = 8;
		VkTimeDomainKHR doms[8];
		CHECK(vkGetPhysicalDeviceCalibrateableTimeDomainsKHR(pd, &nd, doms));
		printf("vk-storage: %u time domains:", nd);
		VkTimeDomainKHR host = VK_TIME_DOMAIN_MAX_ENUM_KHR;
		for (uint32_t i = 0; i < nd; i++) {
			printf(" %d", doms[i]);
			if (doms[i] == VK_TIME_DOMAIN_CLOCK_MONOTONIC_KHR)
				host = doms[i];
		}
		printf(" (0 device, 1 monotonic, 2 monotonic_raw)\n");
		DFN(vkGetCalibratedTimestampsKHR);
		VkCalibratedTimestampInfoKHR ti[2] = {
			{ .sType = VK_STRUCTURE_TYPE_CALIBRATED_TIMESTAMP_INFO_KHR, .timeDomain = VK_TIME_DOMAIN_DEVICE_KHR },
			{ .sType = VK_STRUCTURE_TYPE_CALIBRATED_TIMESTAMP_INFO_KHR, .timeDomain = host },
		};
		uint64_t t0[2], t1[2], dev0, dev1;
		if (host != VK_TIME_DOMAIN_MAX_ENUM_KHR && vkGetCalibratedTimestampsKHR) {
			CHECK(vkGetCalibratedTimestampsKHR(dev, 2, ti, t0, &dev0));
			usleep(200000);
			CHECK(vkGetCalibratedTimestampsKHR(dev, 2, ti, t1, &dev1));
			double gpu_ns = (double)(t1[0] - t0[0]) * props.limits.timestampPeriod;
			double host_ns = (double)(t1[1] - t0[1]);
			double ratio = host_ns > 0 ? gpu_ns / host_ns : 0;
			ts_ok = fake || (ratio > 0.99 && ratio < 1.01);
			printf("vk-storage: TIMESTAMPS %s: GPU %.3f ms vs host %.3f ms over the sleep (ratio %.4f), "
			       "max deviation %llu / %llu ns\n", ts_ok ? "ok" : "FAILED", gpu_ns / 1e6, host_ns / 1e6,
			       ratio, (unsigned long long)dev0, (unsigned long long)dev1);
		} else {
			printf("vk-storage: TIMESTAMPS FAILED: no CLOCK_MONOTONIC domain or entry point\n");
		}
	} else {
		printf("vk-storage: TIMESTAMPS FAILED: extension not offered\n");
	}

	vkDestroyDevice(dev, NULL);
	printf("vk-storage: all calls succeeded\n");
	return (storage_ok || fake) && ts_ok ? 0 : 2;
}
