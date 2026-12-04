// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License along
// with this program; if not, write to the Free Software Foundation, Inc.,
// 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

// The MetalFX screen filter (Apple's spatial upscaler). The Metal calls are in metalfx_metal.mm.
//
// Order of the GPU work for one frame, on two queues:
//   Vulkan (MoltenVK's queue): copy the frame into `input`, signal the timeline semaphore to N
//   Metal (a queue of our own):  wait for N, MetalFX `input` -> `output`, signal N + 1
//   Vulkan:                      the present's submit waits for N + 1, blits `output` to the screen
// MoltenVK encodes Vulkan submits on a thread of its own (MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS off), so
// committing Metal work right after a vkQueueSubmit would not put it after that submit: the shared
// event behind the timeline semaphore orders it on the GPU instead.

#ifdef __APPLE__

#include "renderer/display_layout.h"
#include "renderer/vulkan/device_lost.h"
#include "renderer/vulkan/screen_filters.h"
#include "renderer/vulkan/screen_renderer.h"
#include "renderer/vulkan/state.h"
#include "util/log.h"
#include "vkutil/vkutil.h"

#include <vulkan/vulkan_metal.h>

// after the Vulkan headers vkutil sets up (with the beta extensions)
#include "metalfx_metal.h"

#include <cmath>
#include <mutex>

namespace renderer::vulkan {

bool MetalFXScreenFilter::supported(ScreenRenderer &screen_renderer) {
    return screen_renderer.state.support_metal_objects && metalfx::available();
}

MetalFXScreenFilter::MetalFXScreenFilter(ScreenRenderer &screen_renderer)
    : ScreenFilter(screen_renderer) {}

MetalFXScreenFilter::~MetalFXScreenFilter() {
    vk::Device device = screen.state.device;
    tolerate_device_lost("a GPU idle wait", [&] { device.waitIdle(); });
    // the Metal queue too
    metalfx::destroy(mtl);
    input.destroy();
    output.destroy();
    if (!after_buffers.empty())
        device.freeCommandBuffers(screen.state.general_command_pool, after_buffers);
    if (timeline)
        device.destroy(timeline);
    if (copy_pipeline)
        device.destroy(copy_pipeline);
    if (pipeline_layout)
        device.destroy(pipeline_layout);
    if (descriptor_pool)
        device.destroy(descriptor_pool);
    if (descriptor_set_layout)
        device.destroy(descriptor_set_layout);
    if (copy_shader)
        device.destroy(copy_shader);
    if (sampler)
        device.destroy(sampler);
}

void MetalFXScreenFilter::init() {
    vk::Device device = screen.state.device;

    copy_shader = vkutil::load_shader(device, screen.state.static_assets / "shaders-builtin/vulkan/fg_prepare.comp.spv");
    if (!copy_shader) {
        LOG_ERROR("MetalFX: the copy shader is missing, the picture is shown without upscaling");
        return;
    }

    sampler = device.createSampler(vk::SamplerCreateInfo{
        .magFilter = vk::Filter::eLinear,
        .minFilter = vk::Filter::eLinear,
        .addressModeU = vk::SamplerAddressMode::eClampToEdge,
        .addressModeV = vk::SamplerAddressMode::eClampToEdge,
        .addressModeW = vk::SamplerAddressMode::eClampToEdge,
    });

    // the copy shader's bindings (it is frame generation's: binding 0 the frame, 3 the image written)
    const std::array<vk::DescriptorSetLayoutBinding, 2> bindings{
        vk::DescriptorSetLayoutBinding{
            .binding = 0,
            .descriptorType = vk::DescriptorType::eCombinedImageSampler,
            .descriptorCount = 1,
            .stageFlags = vk::ShaderStageFlagBits::eCompute,
            .pImmutableSamplers = &sampler },
        vk::DescriptorSetLayoutBinding{
            .binding = 3,
            .descriptorType = vk::DescriptorType::eStorageImage,
            .descriptorCount = 1,
            .stageFlags = vk::ShaderStageFlagBits::eCompute },
    };
    vk::DescriptorSetLayoutCreateInfo layout_info{};
    layout_info.setBindings(bindings);
    descriptor_set_layout = device.createDescriptorSetLayout(layout_info);

    const std::array<vk::DescriptorPoolSize, 2> pool_sizes{
        vk::DescriptorPoolSize{ .type = vk::DescriptorType::eCombinedImageSampler, .descriptorCount = screen.swapchain_size },
        vk::DescriptorPoolSize{ .type = vk::DescriptorType::eStorageImage, .descriptorCount = screen.swapchain_size },
    };
    vk::DescriptorPoolCreateInfo pool_info{ .maxSets = screen.swapchain_size };
    pool_info.setPoolSizes(pool_sizes);
    descriptor_pool = device.createDescriptorPool(pool_info);
    std::vector<vk::DescriptorSetLayout> layouts(screen.swapchain_size, descriptor_set_layout);
    vk::DescriptorSetAllocateInfo alloc_info{ .descriptorPool = descriptor_pool };
    alloc_info.setSetLayouts(layouts);
    descriptor_sets = device.allocateDescriptorSets(alloc_info);

    const vk::PushConstantRange push{ .stageFlags = vk::ShaderStageFlagBits::eCompute, .offset = 0, .size = 48 };
    vk::PipelineLayoutCreateInfo pipeline_layout_info{};
    pipeline_layout_info.setSetLayouts(descriptor_set_layout);
    pipeline_layout_info.setPushConstantRanges(push);
    pipeline_layout = device.createPipelineLayout(pipeline_layout_info);
    const auto pipeline = device.createComputePipeline(nullptr, vk::ComputePipelineCreateInfo{
                                                                    .stage = { .stage = vk::ShaderStageFlagBits::eCompute, .module = copy_shader, .pName = "main" },
                                                                    .layout = pipeline_layout,
                                                                });
    if (pipeline.result != vk::Result::eSuccess) {
        LOG_ERROR("MetalFX: the copy pipeline failed");
        return;
    }
    copy_pipeline = pipeline.value;

    after_buffers = device.allocateCommandBuffers(vk::CommandBufferAllocateInfo{
        .commandPool = screen.state.general_command_pool,
        .level = vk::CommandBufferLevel::ePrimary,
        .commandBufferCount = screen.swapchain_size,
    });

    // the timeline semaphore and the Metal event behind it
    vk::SemaphoreTypeCreateInfo type_info{ .semaphoreType = vk::SemaphoreType::eTimeline, .initialValue = 0 };
    VkExportMetalObjectCreateInfoEXT export_event{
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT,
        .pNext = nullptr,
        .exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_SHARED_EVENT_BIT_EXT,
    };
    type_info.pNext = &export_event;
    timeline = device.createSemaphore(vk::SemaphoreCreateInfo{ .pNext = &type_info });
    const char *error = "";
    mtl = metalfx::create(static_cast<VkDevice>(device), VULKAN_HPP_DEFAULT_DISPATCHER.vkGetDeviceProcAddr, static_cast<VkSemaphore>(timeline), &error);
    if (!mtl) {
        LOG_ERROR("MetalFX: {}, the picture is shown without upscaling", error);
        return;
    }

    usable = true;
    on_resize();
}

void MetalFXScreenFilter::on_resize() {
    const float window_aspect = static_cast<float>(screen.extent.width) / screen.extent.height;
    const float vita_aspect = static_cast<float>(DEFAULT_RES_WIDTH) / DEFAULT_RES_HEIGHT;
    const bool pixel_perfect = screen.state.fullscreen_hd_res_pixel_perfect & screen.state.fullscreen & !(screen.extent.width % DEFAULT_RES_WIDTH) & !(screen.extent.height % (DEFAULT_RES_HEIGHT - 4));
    if ((screen.state.stretch_the_display_area || screen.state.widescreen_hack) && !pixel_perfect && can_stretch(static_cast<float>(screen.extent.width), static_cast<float>(screen.extent.height))) {
        output_size = screen.extent;
        output_offset = vk::Extent2D{ 0, 0 };
    } else if (window_aspect > vita_aspect && !pixel_perfect) {
        output_size.width = static_cast<uint32_t>(std::round(screen.extent.height * vita_aspect));
        output_size.height = screen.extent.height;
        output_offset.width = static_cast<uint32_t>(std::round((screen.extent.width - output_size.width) / 2.0f));
        output_offset.height = 0;
    } else {
        output_size.width = screen.extent.width;
        output_size.height = static_cast<uint32_t>(std::round(screen.extent.width / vita_aspect));
        output_offset.width = 0;
        output_offset.height = static_cast<uint32_t>(std::round(tall_window_y(static_cast<float>(screen.extent.height), static_cast<float>(output_size.height))));
    }
    if (!usable)
        return;

    tolerate_device_lost("a GPU idle wait", [&] { screen.state.device.waitIdle(); });
    VkExportMetalObjectCreateInfoEXT export_texture{
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT,
        .pNext = nullptr,
        .exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_TEXTURE_BIT_EXT,
    };
    output.destroy();
    output = vkutil::Image(output_size.width, output_size.height, vk::Format::eR8G8B8A8Unorm);
    output.init_image(vk::ImageUsageFlagBits::eStorage | vk::ImageUsageFlagBits::eSampled | vk::ImageUsageFlagBits::eTransferSrc | vk::ImageUsageFlagBits::eColorAttachment,
        vkutil::default_comp_mapping, vk::ImageCreateFlags(), &export_texture);
    output_exported = metalfx::set_output(mtl, static_cast<VkImage>(output.image));
    // the scaler is made for a size: again with the next frame
    input_width = input_height = 0;
}

bool MetalFXScreenFilter::make_scaler() {
    if (!metalfx::make_scaler(mtl, input_width, input_height, output_size.width, output_size.height)) {
        LOG_WARN("MetalFX: no scaler for {}x{} -> {}x{}, shown without upscaling", input_width, input_height, output_size.width, output_size.height);
        return false;
    }
    LOG_INFO("MetalFX: {}x{} -> {}x{}", input_width, input_height, output_size.width, output_size.height);
    return true;
}

void MetalFXScreenFilter::render(bool is_pre_renderpass, vk::ImageView src_img, vk::ImageLayout src_layout, const Viewport &viewport) {
    if (!is_pre_renderpass)
        return;
    vk::Device device = screen.state.device;
    const uint32_t idx = screen.swapchain_image_idx;
    vk::CommandBuffer cmd = screen.current_cmd_buffer;
    if (!usable || !output_exported || viewport.width == 0 || viewport.height == 0)
        return;

    // the frame's own copy, at its size
    if (viewport.width != input_width || viewport.height != input_height) {
        tolerate_device_lost("a GPU idle wait", [&] { device.waitIdle(); });
        input_width = viewport.width;
        input_height = viewport.height;
        VkExportMetalObjectCreateInfoEXT export_texture{
            .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT,
            .pNext = nullptr,
            .exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_TEXTURE_BIT_EXT,
        };
        input.destroy();
        input = vkutil::Image(input_width, input_height, vk::Format::eR8G8B8A8Unorm);
        input.init_image(vk::ImageUsageFlagBits::eStorage | vk::ImageUsageFlagBits::eSampled, vkutil::default_comp_mapping, vk::ImageCreateFlags(), &export_texture);
        if (metalfx::set_input(mtl, static_cast<VkImage>(input.image)))
            make_scaler();
        input.transition_to_discard(cmd, vkutil::ImageLayout::StorageImage);
        output.transition_to_discard(cmd, vkutil::ImageLayout::StorageImage);
    }

    const vk::DescriptorImageInfo src_info{ .imageView = src_img, .imageLayout = src_layout };
    const vk::DescriptorImageInfo dst_info{ .imageView = input.view, .imageLayout = vk::ImageLayout::eGeneral };
    const std::array<vk::WriteDescriptorSet, 2> writes{
        vk::WriteDescriptorSet{ .dstSet = descriptor_sets[idx], .dstBinding = 0, .descriptorCount = 1, .descriptorType = vk::DescriptorType::eCombinedImageSampler, .pImageInfo = &src_info },
        vk::WriteDescriptorSet{ .dstSet = descriptor_sets[idx], .dstBinding = 3, .descriptorCount = 1, .descriptorType = vk::DescriptorType::eStorageImage, .pImageInfo = &dst_info },
    };
    device.updateDescriptorSets(writes, {});

    struct {
        int32_t src_offset[2];
        int32_t src_size[2];
        int32_t tex_size[2];
        int32_t dst_size[2];
        float p[4];
    } params{
        { static_cast<int32_t>(viewport.offset_x), static_cast<int32_t>(viewport.offset_y) },
        { static_cast<int32_t>(viewport.width), static_cast<int32_t>(viewport.height) },
        { static_cast<int32_t>(viewport.texture_width), static_cast<int32_t>(viewport.texture_height) },
        { static_cast<int32_t>(input_width), static_cast<int32_t>(input_height) },
        { 0, 0, 0, 0 },
    };
    cmd.bindPipeline(vk::PipelineBindPoint::eCompute, copy_pipeline);
    cmd.bindDescriptorSets(vk::PipelineBindPoint::eCompute, pipeline_layout, 0, descriptor_sets[idx], {});
    cmd.pushConstants(pipeline_layout, vk::ShaderStageFlagBits::eCompute, 0, sizeof(params), &params);
    cmd.dispatch((input_width + 7) / 8, (input_height + 7) / 8, 1);
    const vk::MemoryBarrier written{
        .srcAccessMask = vk::AccessFlagBits::eShaderWrite,
        .dstAccessMask = vk::AccessFlagBits::eShaderRead | vk::AccessFlagBits::eTransferRead,
    };
    cmd.pipelineBarrier(vk::PipelineStageFlagBits::eComputeShader, vk::PipelineStageFlagBits::eAllCommands, vk::DependencyFlags(), written, {}, {});

    const bool scale = metalfx::has_scaler(mtl);
    vkutil::Image &shown = scale ? output : input;
    if (scale) {
        // hand the copy over: Vulkan signals the event, MetalFX waits for it and signals the next value
        cmd.end();
        const uint64_t ready = ++timeline_value;
        const uint64_t scaled = ++timeline_value;
        const uint64_t wait_value = 0;
        vk::TimelineSemaphoreSubmitInfo timeline{};
        timeline.setSignalSemaphoreValues(ready);
        timeline.setWaitSemaphoreValues(wait_value);
        vk::SubmitInfo submit{ .pNext = &timeline };
        submit.setCommandBuffers(cmd);
        submit.setSignalSemaphores(timeline);
        {
            std::lock_guard<std::mutex> lock(screen.state.queue_mutex);
            tolerate_device_lost("the MetalFX hand-over", [&] { screen.state.general_queue.submit(submit); });
        }
        metalfx::encode(mtl, ready, scaled, input_width, input_height);
        // the rest of the frame (the blit, the overlays) in a command buffer of its own, whose submit
        // waits for MetalFX
        cmd = after_buffers[idx];
        cmd.reset();
        cmd.begin(vk::CommandBufferBeginInfo{ .flags = vk::CommandBufferUsageFlagBits::eOneTimeSubmit });
        screen.current_cmd_buffer = cmd;
        screen.extra_wait_semaphore = timeline;
        screen.extra_wait_value = scaled;
    }

    // clear the screen image (black bars), then blit the picture into it (it converts rgba8 to the
    // screen's BGRA8, and scales when MetalFX couldn't)
    const vk::Image swapchain_image = screen.swapchain_images[idx];
    vk::ImageMemoryBarrier barrier{
        .srcAccessMask = vk::AccessFlagBits::eColorAttachmentWrite,
        .dstAccessMask = vk::AccessFlagBits::eTransferWrite,
        .oldLayout = vk::ImageLayout::eUndefined,
        .newLayout = vk::ImageLayout::eTransferDstOptimal,
        .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .image = swapchain_image,
        .subresourceRange = vkutil::color_subresource_range
    };
    cmd.pipelineBarrier(vk::PipelineStageFlagBits::eColorAttachmentOutput, vk::PipelineStageFlagBits::eTransfer, vk::DependencyFlags(), {}, {}, barrier);
    const vk::ClearColorValue black{ std::array<float, 4>({ 0.0f, 0.0f, 0.0f, 0.0f }) };
    cmd.clearColorImage(swapchain_image, vk::ImageLayout::eTransferDstOptimal, black, vkutil::color_subresource_range);
    barrier.srcAccessMask = vk::AccessFlagBits::eTransferWrite;
    barrier.oldLayout = vk::ImageLayout::eTransferDstOptimal;
    cmd.pipelineBarrier(vk::PipelineStageFlagBits::eTransfer, vk::PipelineStageFlagBits::eTransfer, vk::DependencyFlags(), {}, {}, barrier);

    const std::array<vk::Offset3D, 2> src_area{ vk::Offset3D{ 0, 0, 0 },
        vk::Offset3D{ static_cast<int32_t>(shown.width), static_cast<int32_t>(shown.height), 1 } };
    const std::array<vk::Offset3D, 2> dst_area{ vk::Offset3D{ static_cast<int32_t>(output_offset.width), static_cast<int32_t>(output_offset.height), 0 },
        vk::Offset3D{ static_cast<int32_t>(output_offset.width + output_size.width), static_cast<int32_t>(output_offset.height + output_size.height), 1 } };
    const vk::ImageBlit blit{
        .srcSubresource = vkutil::color_subresource_layer,
        .srcOffsets = src_area,
        .dstSubresource = vkutil::color_subresource_layer,
        .dstOffsets = dst_area,
    };
    cmd.blitImage(shown.image, vk::ImageLayout::eGeneral, swapchain_image, vk::ImageLayout::eTransferDstOptimal, blit, vk::Filter::eLinear);

    // the post-processing render pass loads the swapchain image in the general layout
    vkutil::transition_image_layout(cmd, swapchain_image, vkutil::ImageLayout::TransferDst, vkutil::ImageLayout::ColorAttachmentReadWrite);
}

} // namespace renderer::vulkan

#endif
