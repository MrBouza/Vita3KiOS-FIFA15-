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

#include "renderer/vulkan/screen_renderer.h"

#include "renderer/vulkan/state.h"
#include "util/log.h"
#include "util/presentation.h"
#include "vkutil/vkutil.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <exception>
#include <thread>

#ifdef _WIN32
#include <vulkan/vulkan_win32.h>
#elif defined(__APPLE__)
#include <vkutil/native_surface.h>
#include <vulkan/vulkan_metal.h>
#elif defined(__linux__) && !defined(__ANDROID__)
#if defined(HAVE_X11)
#include <vulkan/vulkan_xlib.h>
#if defined(VK_USE_PLATFORM_XCB_KHR)
#include <vulkan/vulkan_xcb.h>
#endif
#endif
#if defined(HAVE_WAYLAND)
#include <vulkan/vulkan_wayland.h>
#endif
#endif

#ifdef __ANDROID__
#include <jni.h>

static std::atomic<bool> has_surface{ false };

extern "C" JNIEXPORT void JNICALL
Java_org_vita3k_emulator_EmuSurface_setSurfaceStatus(JNIEnv *, jobject, jboolean surface_present) {
    has_surface.store(surface_present, std::memory_order_release);
}
#endif

namespace renderer::vulkan {

namespace {

bool window_has_drawable_size(const VKState &state) {
    const auto *frame_host = static_cast<const renderer::State &>(state).frame;
    return frame_host->drawable_width() > 0 && frame_host->drawable_height() > 0;
}

} // namespace

#ifdef __ANDROID__
bool has_android_surface() {
    return has_surface.load(std::memory_order_acquire);
}
#endif

ScreenRenderer::ScreenRenderer(VKState &state)
    : state(state) {
}

bool ScreenRenderer::create() {
    if (this->surface)
        destroy_surface();

    auto *frame_host = static_cast<renderer::State &>(state).frame;

    const renderer::DisplayHandle display_handle = frame_host->handle();
    bool surface_created = false;

    if (const auto *provider = frame_host->vulkan_surface_provider()) {
        this->surface = vk::SurfaceKHR(provider->create_surface(static_cast<VkInstance>(state.instance)));
        if (!this->surface)
            return false;
        surface_created = true;
    } else if (const auto *handle = std::get_if<renderer::Win32DisplayHandle>(&display_handle)) {
#ifdef _WIN32
        vk::Win32SurfaceCreateInfoKHR create_info{};
        create_info.hinstance = GetModuleHandle(nullptr);
        create_info.hwnd = reinterpret_cast<HWND>(handle->hwnd);
        this->surface = state.instance.createWin32SurfaceKHR(create_info);
        surface_created = true;
#endif
    } else if (const auto *handle = std::get_if<renderer::MacOSDisplayHandle>(&display_handle)) {
#ifdef __APPLE__
        void *metal_layer = get_metal_layer_from_view(handle->view);
        if (!metal_layer) {
            LOG_ERROR("Failed to get CAMetalLayer from NSView");
            return false;
        }

        vk::MetalSurfaceCreateInfoEXT create_info{};
        create_info.pLayer = static_cast<const CAMetalLayer *>(metal_layer);
        this->surface = state.instance.createMetalSurfaceEXT(create_info);
        surface_created = true;
#endif
    } else if (const auto *handle = std::get_if<renderer::WaylandDisplayHandle>(&display_handle)) {
#if defined(HAVE_WAYLAND)
        vk::WaylandSurfaceCreateInfoKHR create_info{};
        create_info.display = static_cast<struct wl_display *>(handle->display);
        create_info.surface = static_cast<struct wl_surface *>(handle->surface);
        this->surface = state.instance.createWaylandSurfaceKHR(create_info);
        surface_created = true;
#endif
    } else if (const auto *handle = std::get_if<renderer::X11DisplayHandle>(&display_handle)) {
#if defined(HAVE_X11)
        if (state.linux_surface_type == LinuxSurfaceType::Xlib && handle->display) {
            vk::XlibSurfaceCreateInfoKHR create_info{};
            create_info.dpy = static_cast<Display *>(handle->display);
            create_info.window = static_cast<Window>(handle->window);
            this->surface = state.instance.createXlibSurfaceKHR(create_info);
            surface_created = true;
        }
#if defined(VK_USE_PLATFORM_XCB_KHR)
        else if (state.linux_surface_type == LinuxSurfaceType::Xcb && handle->connection) {
            vk::XcbSurfaceCreateInfoKHR create_info{};
            create_info.connection = static_cast<xcb_connection_t *>(handle->connection);
            create_info.window = static_cast<xcb_window_t>(handle->window);
            this->surface = state.instance.createXcbSurfaceKHR(create_info);
            surface_created = true;
        }
#endif
#endif
    }

    if (!surface_created) {
        LOG_ERROR("Failed to create Vulkan surface from frame host");
        return false;
    }

    if (!this->surface) {
        LOG_ERROR("Failed to create Vulkan surface from native window handle");
        return false;
    }

    return true;
}

bool ScreenRenderer::setup() {
    const auto surface_formats = state.physical_device.getSurfaceFormatsKHR(surface);

    bool surface_format_found = false;

    // check for linear filtering on depth support
    // usefull because some device crashed if it's not supported
    const vk::FormatProperties d24u8_support = state.physical_device.getFormatProperties(vk::Format::eD24UnormS8Uint);
    const vk::FormatProperties d32u8_support = state.physical_device.getFormatProperties(vk::Format::eD32SfloatS8Uint);

    bool support_d24u8 = static_cast<bool>(d24u8_support.optimalTilingFeatures & vk::FormatFeatureFlagBits::eDepthStencilAttachment);
    bool support_d32u8 = static_cast<bool>(d32u8_support.optimalTilingFeatures & vk::FormatFeatureFlagBits::eDepthStencilAttachment);

    for (const auto &format : surface_formats) {
        // actually we don't care that much because we will just be copying what the game rendered
        if (format.format == vk::Format::eR8G8B8A8Unorm
            && format.colorSpace == vk::ColorSpaceKHR::eSrgbNonlinear) {
            surface_format = format;
            surface_format_found = true;
            break;
        }

        // Keep BGRA8 as a fallback for devices without an RGBA8 surface format.
        if (!surface_format_found && format.format == vk::Format::eB8G8R8A8Unorm
            && format.colorSpace == vk::ColorSpaceKHR::eSrgbNonlinear) {
            surface_format = format;
            surface_format_found = true;
        }
    }
    if (!surface_format_found)
        surface_format = surface_formats[0];

    if (support_d32u8) {
        LOG_INFO_ONCE("Your device support high deep stencil quality");
        state.deep_stencil_use = vk::Format::eD32SfloatS8Uint;
    } else if (support_d24u8) {
        state.deep_stencil_use = vk::Format::eD24UnormS8Uint;
    } else {
        LOG_WARN_ONCE("Your device doesn't support standard deep stencil ");
        // vk::Format::eD16UnormS8Uint didn't support in Android
        state.deep_stencil_use = vk::Format::eD16Unorm;
    }

    // preferred order : mailbox > fifo_relaxed > fifo > whatever
    // the only drawback for mailbox is that it draws more power, so maybe on a portable device use something else
    // this one should always be available
    present_mode = vk::PresentModeKHR::eImmediate;
    const auto present_modes = state.physical_device.getSurfacePresentModesKHR(surface);
    for (const auto &mode : present_modes) {
        if (mode == vk::PresentModeKHR::eMailbox) {
            present_mode = mode;
            break;
        }

        if (mode == vk::PresentModeKHR::eFifoRelaxed) {
            present_mode = mode;
        }
        if (present_mode == vk::PresentModeKHR::eFifoRelaxed)
            continue;

        if (mode == vk::PresentModeKHR::eFifo) {
            present_mode = mode;
        }
    }
    vsync_on_mode = present_mode;
    // V-Sync off: no waiting for the screen (Immediate, else Mailbox, else the same mode with frames
    // skipped rather than waited for, see acquire_swapchain_image)
    vsync_off_mode = present_mode;
    for (const auto &mode : present_modes) {
        if (mode == vk::PresentModeKHR::eImmediate) {
            vsync_off_mode = mode;
            break;
        }
        if (mode == vk::PresentModeKHR::eMailbox)
            vsync_off_mode = mode;
    }
    if (ordered_presentation)
        present_mode = vk::PresentModeKHR::eFifo;
    else if (!vsync)
        present_mode = vsync_off_mode;
    LOG_INFO("Present mode: {} (V-Sync off: {})", vk::to_string(present_mode), vk::to_string(vsync_off_mode));

    create_render_pass();

    create_swapchain();

    filter = std::make_unique<BilinearScreenFilter>(*this);
    filter->init();

    return true;
}

void ScreenRenderer::create_swapchain() {
    surface_capabilities = state.physical_device.getSurfaceCapabilitiesKHR(surface);

    if (surface_capabilities.currentExtent.width != std::numeric_limits<uint32_t>::max()) {
        extent = surface_capabilities.currentExtent;
    } else {
        auto *frame_host = static_cast<renderer::State &>(state).frame;
        extent.width = std::clamp<uint32_t>(static_cast<uint32_t>(frame_host->drawable_width()), surface_capabilities.minImageExtent.width, surface_capabilities.maxImageExtent.width);
        extent.height = std::clamp<uint32_t>(static_cast<uint32_t>(frame_host->drawable_height()), surface_capabilities.minImageExtent.height, surface_capabilities.maxImageExtent.height);
    }

    if (extent.width == 0 || extent.height == 0)
        return;

    swapchain_size = surface_capabilities.minImageCount + 1;
    if (surface_capabilities.maxImageCount != 0)
        swapchain_size = std::min(swapchain_size, surface_capabilities.maxImageCount);

    // Create Swapchain
    {
        vk::ImageUsageFlags surface_usage = vk::ImageUsageFlagBits::eColorAttachment;
        // FSR clears the swapchain image and blits its result into it (it no longer writes the
        // swapchain as a storage image, which Metal cannot do)
        if (surface_capabilities.supportedUsageFlags & vk::ImageUsageFlagBits::eTransferDst)
            surface_usage |= vk::ImageUsageFlagBits::eTransferDst;

        vk::CompositeAlphaFlagBitsKHR comp_alpha = vk::CompositeAlphaFlagBitsKHR::eOpaque;
        if (!(surface_capabilities.supportedCompositeAlpha & comp_alpha))
            comp_alpha = vk::CompositeAlphaFlagBitsKHR::eInherit;

        vk::SwapchainCreateInfoKHR swapchain_info{
            .surface = surface,
            .minImageCount = swapchain_size,
            .imageFormat = surface_format.format,
            .imageColorSpace = surface_format.colorSpace,
            .imageExtent = extent,
            .imageArrayLayers = 1,
            .imageUsage = surface_usage,
            .imageSharingMode = vk::SharingMode::eExclusive,
            .preTransform = vk::SurfaceTransformFlagBitsKHR::eIdentity,
            .compositeAlpha = comp_alpha,
            .presentMode = present_mode,
            .clipped = true,
        };

#ifdef __APPLE__
        // A swapchain rebuilt after the GPU failed (turning the phone, coming back to the app) threw
        // vk::DeviceLostError out of the render thread and ended the whole app (Killzone Mercenary).
        // Count it like any other GPU error and try again on the next frame: repeated errors close the
        // game cleanly instead.
        swapchain_images.clear();
        try {
            swapchain = state.device.createSwapchainKHR(swapchain_info);
            swapchain_images = state.device.getSwapchainImagesKHR(swapchain);
        } catch (const vk::DeviceLostError &) {
            count_device_lost("creating the screen swapchain");
        } catch (const vk::SystemError &error) {
            LOG_ERROR("Could not create the screen swapchain: {}", error.what());
        }
        if (swapchain_images.empty()) {
            if (swapchain) {
                state.device.destroySwapchainKHR(swapchain);
                swapchain = nullptr;
            }
            return;
        }
#else
        swapchain = state.device.createSwapchainKHR(swapchain_info);
#endif
    }

    // Get Swapchain Images
#ifndef __APPLE__
    swapchain_images = state.device.getSwapchainImagesKHR(swapchain);
#endif
    swapchain_size = swapchain_images.size();

    // Get Image views
    swapchain_views.resize(swapchain_size);
    for (uint32_t i = 0; i < swapchain_size; i++) {
        vk::ImageViewCreateInfo view_info{
            .image = swapchain_images[i],
            .viewType = vk::ImageViewType::e2D,
            .format = surface_format.format,
            .components = vkutil::default_comp_mapping,
            .subresourceRange = vkutil::color_subresource_range
        };

        swapchain_views[i] = state.device.createImageView(view_info);
    }

    swapchain_framebuffers.resize(swapchain_size);
    for (uint32_t i = 0; i < swapchain_size; i++) {
        vk::FramebufferCreateInfo fb_info{
            .renderPass = default_render_pass,
            .width = extent.width,
            .height = extent.height,
            .layers = 1
        };
        fb_info.setAttachments(swapchain_views[i]);

        swapchain_framebuffers[i] = state.device.createFramebuffer(fb_info);
    }

    if (filter) {
        if (command_buffers.size() < swapchain_size) {
            // if the swapchain size increased, we need to reset the filter
            std::string filter_name{ filter->get_name() };
            filter.reset();
            set_filter(filter_name);
        } else {
            filter->on_resize();
        }
    }

    create_layout_sync();
    if (vita_surface.size() < swapchain_size) {
        vita_surface.resize(swapchain_size);
        vita_surface_staging.resize(swapchain_size);
    }
}

void ScreenRenderer::destroy_present_markers() {
    // a fence must not be destroyed while its submit is pending (callers wait for the GPU first; this
    // also covers a path that doesn't)
    for (size_t i = 0; i < present_markers.size(); i++) {
        if (i < present_marker_pending.size() && present_marker_pending[i])
            (void)tolerate_device_lost("a present wait", [&] { return state.device.waitForFences(present_markers[i], VK_TRUE, 500'000'000ULL); });
    }
    for (vk::Fence marker : present_markers)
        state.device.destroy(marker);
    present_markers.clear();
    present_marker_pending.clear();
    presents_marked = 0;
}

// MoltenVK hands submits and presents to a thread of its own (MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS off),
// but vkAcquireNextImageKHR runs here, at once, and picks an image even when none is free: the one
// acquired longest ago, whose present can still be waiting on that thread. Acquiring releases the image's
// CAMetalDrawable right away, while that thread is fetching or presenting it, and the drawable ended up
// released twice. Core Animation then crashed on it a little later, in its own threads (Madden NFL 13,
// mid-game, with frame generation's extra presents, both times right after a slowdown).
// So: after each present, an empty submit with a fence (it runs after the present on that thread); before
// acquiring, wait for the one of the present swapchain_size presents ago, the oldest an acquire can pick.
// At full speed this is the same frame the image's own fence waits for just after, so it costs nothing.
void ScreenRenderer::mark_present_processed() {
    if (swapchain_size < 2)
        return;
    if (present_markers.size() != swapchain_size) {
        destroy_present_markers();
        present_markers.resize(swapchain_size);
        for (auto &marker : present_markers)
            marker = state.device.createFence(vk::FenceCreateInfo{ .flags = vk::FenceCreateFlagBits::eSignaled });
        present_marker_pending.assign(swapchain_size, false);
    }
    const size_t slot = presents_marked % present_markers.size();
    if (present_marker_pending[slot]) {
        // normally already waited for before the acquire
        (void)tolerate_device_lost("a present wait", [&] { return state.device.waitForFences(present_markers[slot], VK_TRUE, 1'000'000'000ULL); });
    }
    state.device.resetFences(present_markers[slot]);
    tolerate_device_lost("a present marker", [&] { state.general_queue.submit(vk::SubmitInfo{}, present_markers[slot]); });
    present_marker_pending[slot] = true;
    presents_marked++;
}

void ScreenRenderer::wait_for_present_processed() {
    if (present_markers.empty())
        return;
    const size_t slot = presents_marked % present_markers.size();
    if (!present_marker_pending[slot])
        return;
    const auto result = tolerate_device_lost("a present wait", [&] { return state.device.waitForFences(present_markers[slot], VK_TRUE, 1'000'000'000ULL); });
    if (result == vk::Result::eTimeout)
        LOG_WARN_ONCE("A frame handed to the screen a while ago is still not processed");
    present_marker_pending[slot] = false;
}

void ScreenRenderer::destroy_swapchain() {
    destroy_present_markers();
    for (vk::Framebuffer framebuffer : swapchain_framebuffers)
        state.device.destroy(framebuffer);
    swapchain_framebuffers.clear();

    for (vk::ImageView view : swapchain_views)
        state.device.destroy(view);
    swapchain_views.clear();

    if (swapchain) {
        state.device.destroySwapchainKHR(swapchain);
        swapchain = nullptr;
    }
}

void ScreenRenderer::cleanup() {
    tolerate_device_lost("a GPU idle wait", [&] { state.device.waitIdle(); });

    filter.reset();
    frame_gen.reset();

    for (auto &img : vita_surface)
        img.destroy();
    vita_surface.clear();

    vita_surface_staging.clear();

    for (vk::Framebuffer fb : swapchain_framebuffers)
        state.device.destroy(fb);
    swapchain_framebuffers.clear();

    state.device.destroy(default_render_pass);
    default_render_pass = nullptr;
    state.device.destroy(post_filter_render_pass);
    post_filter_render_pass = nullptr;

#ifdef __ANDROID__
    state.device.destroy(stock_adreno_pass);
    stock_adreno_pass = nullptr;
#endif

    for (vk::ImageView view : swapchain_views)
        state.device.destroy(view);
    swapchain_views.clear();

    state.device.destroy(swapchain);
    swapchain = nullptr;
    destroy_present_markers();

    for (uint32_t i = 0; i <= swapchain_size; i++) {
        if (i != swapchain_size)
            state.device.destroy(fences[i]);

        state.device.destroy(image_acquired_semaphores[i]);
        state.device.destroy(image_ready_semaphores[i]);
    }
    fences.clear();
    image_acquired_semaphores.clear();
    image_ready_semaphores.clear();

    command_buffers.clear();

    destroy_surface();
}

void ScreenRenderer::destroy_surface() {
    const auto *frame_host = static_cast<renderer::State &>(state).frame;
    if (const auto *provider = frame_host->vulkan_surface_provider())
        provider->destroy_surface(static_cast<VkInstance>(state.instance), static_cast<VkSurfaceKHR>(surface));
    else
        state.instance.destroySurfaceKHR(surface);
    surface = nullptr;
}

#ifdef __APPLE__
// Never wait forever for the screen: while iOS rotates or resizes the window, Metal can hold on to its
// drawables, and an endless wait here froze the game (and kept Quit from finishing). After a second
// the frame is skipped and the swapchain rebuilt.
static constexpr uint64_t next_image_timeout = 1'000'000'000ULL;
#else
static constexpr uint64_t next_image_timeout = std::numeric_limits<uint64_t>::max();
#endif

void ScreenRenderer::set_vsync(bool enabled, bool ordered) {
    if (vsync == enabled && ordered_presentation == ordered)
        return;
    vsync = enabled;
    ordered_presentation = ordered;
    // before create() the modes are not known yet: create() applies the choice
    if (vsync_on_mode == vsync_off_mode && present_mode == vsync_on_mode && !swapchain) {
        LOG_INFO("V-Sync: {}", enabled ? "on" : "off");
        return;
    }
    const vk::PresentModeKHR wanted = ordered ? vk::PresentModeKHR::eFifo : (enabled ? vsync_on_mode : vsync_off_mode);
    if (wanted != present_mode) {
        present_mode = wanted;
        need_rebuild = true;
    }
    LOG_INFO("V-Sync {}: present mode {}{}", enabled ? "on" : "off", vk::to_string(present_mode),
        enabled || vsync_off_mode != vsync_on_mode ? "" : ", frames the screen can't take at once are skipped");
}

bool ScreenRenderer::screen_has_queued(uint32_t frames) {
    if (state.support_present_wait && present_id_swapchain == static_cast<VkSwapchainKHR>(swapchain)) {
        // Frame number last_present_id - frames + 1 not yet on the screen: `frames` frames are still waiting
        if (last_present_id < frames)
            return false;
        const uint64_t id = last_present_id - frames + 1;
        const VkResult result = VULKAN_HPP_DEFAULT_DISPATCHER.vkWaitForPresentKHR(static_cast<VkDevice>(state.device), static_cast<VkSwapchainKHR>(swapchain), id, 0);
        return result == VK_TIMEOUT; // errors (out of date, lost): not a reason to skip
    }
    // Without it: the screen takes one image per refresh (60 Hz assumed: a faster screen only empties
    // the queue sooner)
    constexpr auto refresh = std::chrono::nanoseconds(16'666'667);
    return screen_busy_until - std::chrono::steady_clock::now() >= refresh * frames;
}

bool ScreenRenderer::acquire_swapchain_image() {
    if (!window_has_drawable_size(state)) {
        need_rebuild = true;
        current_cmd_buffer = nullptr;
        swapchain_image_idx = 0xDEADBEAF;
        return false;
    }

    vk::Result acquire_result = vk::Result::eErrorOutOfDateKHR;

    current_frame++;
    if (current_frame == swapchain_size + 1)
        current_frame = 0;

    if (!ensure_swapchain()) {
        current_cmd_buffer = nullptr;
        swapchain_image_idx = 0xDEADBEAF;
        return false;
    }

    // V-Sync off: if the screen already has every image but one queued, this frame would wait for it
    // (on iOS inside Metal's nextDrawable, which ignores the acquire timeout): skip it instead. The
    // screen takes one image per refresh (60 Hz assumed: a faster screen only empties the queue sooner).
    // On a TV (presentation::low_latency) at most one frame waits for the display, whatever V-Sync says:
    // each queued frame was one more refresh of lag behind the phone's controls
    const bool low_latency = presentation::low_latency().load(std::memory_order_relaxed)
        && !continuous_frame_generation_enabled();
    if ((!vsync || low_latency) && swapchain && swapchain_size > 1) {
        // TV: one frame waiting for the display (counted from real presentation when the driver tells us,
        // where a frame the TV is still being sent counts too, so allow one more)
        const uint32_t may_queue = low_latency ? (state.support_present_wait ? 2 : 1) : swapchain_size - 1;
        const auto now = std::chrono::steady_clock::now();
        if (!screen_has_queued(may_queue))
            skipping_since = {};
        else if (skipping_since == std::chrono::steady_clock::time_point{})
            skipping_since = now;
        if (skipping_since != std::chrono::steady_clock::time_point{} && now - skipping_since < std::chrono::milliseconds(250)) {
            presentation::counters().skipped++;
            current_cmd_buffer = nullptr;
            swapchain_image_idx = 0xDEADBEAF;
            return false;
        }
        // shown: a new skip window starts with the next full queue
        skipping_since = {};
    }

    const auto acquire_start = std::chrono::steady_clock::now();
#ifdef __APPLE__
    if (swapchain)
        wait_for_present_processed();
#endif
    if (swapchain)
        acquire_result = state.device.acquireNextImageKHR(swapchain,
            vsync ? next_image_timeout : 0, image_acquired_semaphores[current_frame], vk::Fence(), &swapchain_image_idx);
    presentation::counters().wait_ns += std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - acquire_start).count();

    const bool has_acquired_image = acquire_result == vk::Result::eSuccess || acquire_result == vk::Result::eSuboptimalKHR;
    if (!has_acquired_image) {
        if (!vsync && (acquire_result == vk::Result::eTimeout || acquire_result == vk::Result::eNotReady)) {
            // V-Sync off: every image is still on its way to the screen; skip this frame, don't wait
            current_cmd_buffer = nullptr;
            swapchain_image_idx = 0xDEADBEAF;
            return false;
        }
        if (acquire_result == vk::Result::eTimeout || acquire_result == vk::Result::eNotReady) {
#ifdef __APPLE__
            LOG_WARN_ONCE("The screen did not give an image within a second: skipping the frame and rebuilding the swapchain");
            need_rebuild = true;
#endif
            current_cmd_buffer = nullptr;
            swapchain_image_idx = 0xDEADBEAF;
            return false;
        }
        if (acquire_result == vk::Result::eErrorOutOfDateKHR
            || acquire_result == vk::Result::eErrorSurfaceLostKHR) {
            need_rebuild = true;
            need_surface_recreate = acquire_result == vk::Result::eErrorSurfaceLostKHR;
        } else if (acquire_result == vk::Result::eErrorDeviceLost) {
            count_device_lost("acquiring the next screen image");
        } else {
            LOG_WARN("Failed to get next image. Error: {}", vk::to_string(acquire_result));
        }

        current_cmd_buffer = nullptr;
        swapchain_image_idx = 0xDEADBEAF;
        return false;
    }

    if (acquire_result == vk::Result::eSuboptimalKHR)
        need_rebuild = !surface_matches_window_size();

    // wait for the previous frame using this image to finish
    auto result = tolerate_device_lost("the swapchain fence wait", [&] { return state.device.waitForFences(fences[swapchain_image_idx], VK_TRUE, next_image_timeout); });
    if (result != vk::Result::eSuccess) {
        LOG_ERROR("Could not wait for fences.");
        // the image was acquired but will not be drawn: rebuild, which also renews the semaphores
        need_rebuild = true;
        current_cmd_buffer = nullptr;
        swapchain_image_idx = 0xDEADBEAF;
        return false;
    }
    state.device.resetFences(fences[swapchain_image_idx]);

    // begin the render command
    current_cmd_buffer = command_buffers[swapchain_image_idx];
    current_cmd_buffer.reset();

    {
        vk::CommandBufferBeginInfo begin_info{
            .flags = vk::CommandBufferUsageFlagBits::eOneTimeSubmit
        };
        current_cmd_buffer.begin(begin_info);
    }

    return true;
}

void ScreenRenderer::begin_default_render_pass() {
    vk::RenderPassBeginInfo pass_info{
        .renderPass = default_render_pass,
        .framebuffer = swapchain_framebuffers[swapchain_image_idx],
        .renderArea = {
            .offset = { 0, 0 },
            .extent = extent }
    };
    vk::ClearValue clear_color{
        .color = { std::array<float, 4>{ 0.0f, 0.0f, 0.0f, 1.0f } }
    };
    pass_info.setClearValues(clear_color);
    current_cmd_buffer.beginRenderPass(pass_info, vk::SubpassContents::eInline);
}

void ScreenRenderer::render(vk::ImageView image_view, vk::ImageLayout layout, const Viewport &viewport, const std::function<void(bool)> &overlay) {
    if (swapchain_image_idx == ~0 && !acquire_swapchain_image())
        return;

    const auto source_time = frame_gen_source_time;
    frame_gen_source_time = {};
    const bool allowed = source_time > last_frame_gen_source_time;
    const bool continuous = continuous_frame_generation_enabled();
    const bool enabled = frame_generation_enabled().load(std::memory_order_relaxed);
    const auto draw = [&](vk::ImageView view, vk::ImageLayout image_layout, const Viewport &area) {
        if (overlay)
            overlay(true);
        draw_through_filter(view, image_layout, area);
        if (overlay)
            overlay(false);
    };

    if (allowed && enabled && (continuous || (vsync && !presentation::low_latency().load(std::memory_order_relaxed)))) {
        if (!frame_gen)
            frame_gen = std::make_unique<FrameGenerator>(state);
        if (frame_gen->ready()) {
            const unsigned refresh_hz = presentation::low_latency().load(std::memory_order_relaxed)
                ? 60
                : std::clamp(presentation::refresh_hz().load(std::memory_order_relaxed), 60u, 120u);
            last_frame_gen_source_time = source_time;
            const unsigned count = frame_gen->new_frame(source_time, refresh_hz);
            const auto between = frame_gen->record(current_cmd_buffer, image_view, layout, viewport, count);
            const unsigned available = between[1] ? 2 : (between[0] ? 1 : 0);
            // A slot whose frame couldn't be made this time (the last one's work ran over, a pair too far
            // apart) shows the game's frame instead: the screen keeps its rhythm and the counter stays at
            // 60 (59 at worst) instead of dipping to 56 for every missed frame
            const unsigned slots = count;
            const auto spacing = frame_gen->presentation_interval(slots + 1, refresh_hz);
            for (unsigned i = 0; i < slots; ++i) {
                const Viewport whole{
                    .offset_x = 0,
                    .offset_y = 0,
                    .width = frame_gen->width(),
                    .height = frame_gen->height(),
                    .texture_width = frame_gen->width(),
                    .texture_height = frame_gen->height(),
                };
                if (i < available)
                    draw(between[i], vk::ImageLayout::eGeneral, whole);
                else
                    draw(image_view, layout, viewport);
                const auto scheduled = present_not_before;
                const auto start = std::chrono::steady_clock::now();
                if (swap_window(false)) {
                    frame_generation_count().fetch_add(1, std::memory_order_relaxed);
                    // Acquisition and submission already spend part of the interval.
                    present_not_before = std::max(scheduled, start) + spacing;
                }
                if (!acquire_swapchain_image()) {
                    present_not_before = {};
                    std::lock_guard<std::mutex> lock(state.queue_mutex);
                    fence_frame_generation();
                    return;
                }
            }
        }
    } else if (frame_gen && (!enabled || allowed)) {
        frame_gen->reset();
    }

    draw(image_view, layout, viewport);
}

void ScreenRenderer::draw_through_filter(vk::ImageView image_view, vk::ImageLayout layout, const Viewport &viewport) {
    // we need to apply the screen filter at the right moment (before or after we start the render pass depending on it)
    filter->render(true, image_view, layout, viewport);

    const auto render_pass = filter->need_post_processing_render_pass() ? post_filter_render_pass : default_render_pass;
    vk::RenderPassBeginInfo pass_info{
        .renderPass = render_pass,
        .framebuffer = swapchain_framebuffers[swapchain_image_idx],
        .renderArea = {
            .offset = { 0, 0 },
            .extent = extent }
    };
    vk::ClearValue clear_color{
        .color = { std::array<float, 4>{ 0.0f, 0.0f, 0.0f, 1.0f } }
    };
    pass_info.setClearValues(clear_color);
    current_cmd_buffer.beginRenderPass(pass_info, vk::SubpassContents::eInline);

    filter->render(false, image_view, layout, viewport);

#ifdef __ANDROID__
    // stock adreno driver bug
    // if there is too much load on the GPU, it just drops any render pass with ImGui graphics in it....
    // I still don't know exactly why
    // so as a partial fix, render the gui and screen in different render passes
    if (state.is_adreno_stock) {
        current_cmd_buffer.endRenderPass();
        pass_info.renderPass = stock_adreno_pass;
        current_cmd_buffer.beginRenderPass(pass_info, vk::SubpassContents::eInline);
    }
#endif
}

// Caller holds the queue mutex. One fence covers all the generated images and their consumers.
void ScreenRenderer::fence_frame_generation() {
    if (!frame_gen || !frame_gen->touched)
        return;
    frame_gen->touched = false;
    const bool submitted = tolerate_device_lost("the frame generation fence", [&] {
        state.general_queue.submit(vk::SubmitInfo{}, frame_gen->fence());
        return true;
    });
    if (submitted)
        frame_gen->fence_submitted();
}

bool ScreenRenderer::swap_window(bool last_in_group) {
    if (!current_cmd_buffer) {
        swapchain_image_idx = ~0;
        return false;
    }

    // first submit the command buffer
    current_cmd_buffer.endRenderPass();
    current_cmd_buffer.end();
    vk::SubmitInfo submit_info{};
    std::array<vk::Semaphore, 2> wait_semaphores = { image_acquired_semaphores[current_frame], extra_wait_semaphore };
    std::array<vk::PipelineStageFlags, 2> dst_masks
        = { vk::PipelineStageFlagBits::eColorAttachmentOutput | vk::PipelineStageFlagBits::eTransfer,
              vk::PipelineStageFlagBits::eTransfer | vk::PipelineStageFlagBits::eFragmentShader | vk::PipelineStageFlagBits::eComputeShader };
    // (the first value is ignored: a binary semaphore)
    const std::array<uint64_t, 2> wait_values = { 0, extra_wait_value };
    const std::array<uint64_t, 1> signal_values = { 0 };
    vk::TimelineSemaphoreSubmitInfo timeline_info{};
    if (extra_wait_semaphore) {
        submit_info.setWaitSemaphores(wait_semaphores);
        submit_info.setWaitDstStageMask(dst_masks);
        timeline_info.setWaitSemaphoreValues(wait_values);
        timeline_info.setSignalSemaphoreValues(signal_values);
        submit_info.pNext = &timeline_info;
        extra_wait_semaphore = nullptr;
    } else {
        submit_info.waitSemaphoreCount = 1;
        submit_info.pWaitSemaphores = wait_semaphores.data();
        submit_info.pWaitDstStageMask = dst_masks.data();
    }

    // Presentation may still be waiting on this semaphore after the submit fence signals.
    // Reuse it only when the same swapchain image is acquired again.
    submit_info.setSignalSemaphores(image_ready_semaphores[swapchain_image_idx]);
    submit_info.setCommandBuffers(current_cmd_buffer);

    // then present the surface
    vk::PresentInfoKHR present_info{
        .waitSemaphoreCount = 1,
        .pWaitSemaphores = &image_ready_semaphores[swapchain_image_idx],
        .swapchainCount = 1,
        .pSwapchains = &swapchain,
        .pImageIndices = &swapchain_image_idx,
    };
    // Numbered frames, so screen_has_queued can ask which ones reached the screen (ids restart with
    // each swapchain)
    if (present_id_swapchain != static_cast<VkSwapchainKHR>(swapchain)) {
        present_id_swapchain = static_cast<VkSwapchainKHR>(swapchain);
        last_present_id = 0;
        next_present_id = 1;
    }
    const uint64_t present_id = next_present_id++;
    vk::PresentIdKHR present_id_info{
        .swapchainCount = 1,
        .pPresentIds = &present_id,
    };
    if (state.support_present_wait)
        present_info.pNext = &present_id_info;

    // After an in-between frame (frame generation): the real one goes to the screen half a game frame later
    if (present_not_before != std::chrono::steady_clock::time_point{}) {
        const auto now = std::chrono::steady_clock::now();
        if (present_not_before > now)
            std::this_thread::sleep_until(std::min(present_not_before, now + std::chrono::milliseconds(25)));
        present_not_before = {};
    }

    vk::Result result;
    {
        // (with MoltenVK, a frame waits for a free drawable from the screen here, not at acquire)
        const auto present_start = std::chrono::steady_clock::now();
        std::lock_guard<std::mutex> lock(state.queue_mutex);
        tolerate_device_lost("the screen submit", [&] { state.general_queue.submit(submit_info, fences[swapchain_image_idx]); });
        // frame generation's images were used by this work: its fence tells when they are free again
        if (last_in_group)
            fence_frame_generation();
        result = state.general_queue.presentKHR(&present_info);
#ifdef __APPLE__
        mark_present_processed();
#endif
        presentation::counters().wait_ns += std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - present_start).count();
    }
    if (result == vk::Result::eSuboptimalKHR) {
        need_rebuild = !surface_matches_window_size();
    } else if (result == vk::Result::eErrorOutOfDateKHR || result == vk::Result::eErrorSurfaceLostKHR) {
        need_rebuild = true;
        need_surface_recreate = result == vk::Result::eErrorSurfaceLostKHR;
    } else if (result != vk::Result::eSuccess) {
        if (result == vk::Result::eErrorDeviceLost)
            count_device_lost("presenting");
        LOG_ERROR("Could not present KHR.");
        swapchain_image_idx = ~0;
        current_cmd_buffer = nullptr;
        return false;
    }

    if (result == vk::Result::eSuccess || result == vk::Result::eSuboptimalKHR) {
        auto &stats = presentation::counters();
        const auto now = std::chrono::steady_clock::now();
        if (last_present_time != std::chrono::steady_clock::time_point{}) {
            const auto gap = std::chrono::duration_cast<std::chrono::microseconds>(now - last_present_time).count();
            // Long gaps include pauses and app switches. Start a new baseline after them.
            if (gap >= 1000 && gap < 250'000) {
                if (average_present_gap_us > 0 && gap > std::max(1.5 * average_present_gap_us, average_present_gap_us + 5000))
                    stats.uneven.fetch_add(1, std::memory_order_relaxed);
                if (gap < 2 * average_present_gap_us || average_present_gap_us == 0)
                    average_present_gap_us = average_present_gap_us > 0 ? average_present_gap_us * 0.85 + gap * 0.15 : gap;
                auto peak = stats.longest_gap_us.load(std::memory_order_relaxed);
                while (static_cast<uint64_t>(gap) > peak
                    && !stats.longest_gap_us.compare_exchange_weak(peak, gap, std::memory_order_relaxed)) {
                }
            } else if (gap >= 250'000) {
                average_present_gap_us = 0;
            }
        }
        last_present_time = now;
        stats.shown.fetch_add(1, std::memory_order_relaxed);
    }
    if (state.support_present_wait && (result == vk::Result::eSuccess || result == vk::Result::eSuboptimalKHR))
        last_present_id = present_id;
    if (!vsync || (presentation::low_latency().load(std::memory_order_relaxed) && !continuous_frame_generation_enabled())) {
        constexpr auto refresh = std::chrono::nanoseconds(16'666'667);
        screen_busy_until = std::max(screen_busy_until, std::chrono::steady_clock::now()) + refresh;
    }

    swapchain_image_idx = ~0;
    current_cmd_buffer = nullptr;
    return result == vk::Result::eSuccess || result == vk::Result::eSuboptimalKHR;
}

void ScreenRenderer::follow_thermal_filter(bool warm, bool hot) {
    if (!filter)
        return;
    // How long the phone stays cool before the filter comes back: it moves between "nominal" and
    // "fair" every few seconds, and the picture went sharp / soft / sharp with it
    constexpr auto settle = std::chrono::seconds(45);
    const auto now = std::chrono::steady_clock::now();
    if (filter_before_cooling.empty()) {
        const std::string name{ filter->get_name() };
        const bool heavy = name == "FSR" || name == "Bicubic" || name == "FXAA" || name == "SMAA";
        if ((heavy && warm) || (name == "MetalFX" && hot)) {
            LOG_INFO("The phone is warming up: screen filter {} -> Bilinear until it cools down", name);
            set_filter("Bilinear");
            filter_before_cooling = name;
            cool_since = {};
        }
        return;
    }
    const bool still_hot = filter_before_cooling == "MetalFX" ? hot : warm;
    if (still_hot) {
        cool_since = {};
        return;
    }
    if (cool_since == std::chrono::steady_clock::time_point{})
        cool_since = now;
    if (now - cool_since < settle)
        return;
    LOG_INFO("The phone has cooled down: screen filter back to {}", filter_before_cooling);
    const std::string name = filter_before_cooling;
    filter_before_cooling.clear();
    set_filter(name);
}

void ScreenRenderer::set_filter(const std::string_view &filter) {
    if (this->filter && filter == this->filter->get_name())
        return;

    this->filter.reset();
    if (filter == "FSR") {
        if (!state.support_fsr) {
            LOG_WARN("FSR is not supported here, falling back to bilinear filtering.");
            this->filter = std::make_unique<BilinearScreenFilter>(*this);
        } else
            this->filter = std::make_unique<FSRScreenFilter>(*this);
    }
#ifdef __APPLE__
    else if (filter == "MetalFX") {
        if (MetalFXScreenFilter::supported(*this))
            this->filter = std::make_unique<MetalFXScreenFilter>(*this);
        else if (state.support_fsr) {
            LOG_WARN("MetalFX is not available here, using FSR instead.");
            this->filter = std::make_unique<FSRScreenFilter>(*this);
        } else
            this->filter = std::make_unique<BilinearScreenFilter>(*this);
    }
#endif
    else if (filter == "SMAA")
        this->filter = std::make_unique<SMAAScreenFilter>(*this);
    else if (filter == "FXAA")
        this->filter = std::make_unique<FXAAScreenFilter>(*this);
    else if (filter == "Bicubic")
        this->filter = std::make_unique<BicubicScreenFilter>(*this);
    else if (filter == "Nearest")
        this->filter = std::make_unique<NearestScreenFilter>(*this);
    else
        this->filter = std::make_unique<BilinearScreenFilter>(*this);

    this->filter->init();
}

// A semaphore an acquire signalled but no submit waited on (a skipped frame, a rotation in between)
// must not be reused: on Metal the next wait on it can stall the GPU until iOS reports device lost.
// The swapchain is rebuilt after the GPU went idle, so fresh ones are safe to swap in.
void ScreenRenderer::renew_semaphores() {
    for (auto *list : { &image_acquired_semaphores, &image_ready_semaphores }) {
        for (vk::Semaphore &semaphore : *list) {
            if (semaphore)
                state.device.destroy(semaphore);
            semaphore = state.device.createSemaphore({});
        }
    }
    current_frame = 0;
}

void ScreenRenderer::create_layout_sync() {
    if (command_buffers.size() >= swapchain_size)
        return;

    const uint32_t previous_size = command_buffers.size();
    const uint32_t to_add = swapchain_size - previous_size;

    vk::CommandBufferAllocateInfo cmd_buffer_info{
        .commandPool = state.general_command_pool,
        .level = vk::CommandBufferLevel::ePrimary,
        .commandBufferCount = to_add
    };
    auto new_cmd_buffers = state.device.allocateCommandBuffers(cmd_buffer_info);
    command_buffers.insert(command_buffers.end(), new_cmd_buffers.begin(), new_cmd_buffers.end());

    // create fences (in signaled state) and semaphores
    vk::FenceCreateInfo fence_info{
        .flags = vk::FenceCreateFlagBits::eSignaled
    };
    fences.resize(swapchain_size);

    // add one more semaphore for synchronisation reasons
    image_acquired_semaphores.resize(swapchain_size + 1);
    image_ready_semaphores.resize(swapchain_size + 1);
    for (uint32_t i = previous_size; i <= swapchain_size; i++) {
        if (i != swapchain_size)
            fences[i] = state.device.createFence(fence_info);

        image_acquired_semaphores[i] = state.device.createSemaphore({});
        image_ready_semaphores[i] = state.device.createSemaphore({});
    }
}

void ScreenRenderer::create_render_pass() {
    vk::AttachmentDescription color_attachment{
        .format = surface_format.format,
        .samples = vk::SampleCountFlagBits::e1,
        .loadOp = vk::AttachmentLoadOp::eClear,
        .storeOp = vk::AttachmentStoreOp::eStore,
        .stencilLoadOp = vk::AttachmentLoadOp::eDontCare,
        .stencilStoreOp = vk::AttachmentStoreOp::eDontCare,
        .initialLayout = vk::ImageLayout::eUndefined,
        .finalLayout = vk::ImageLayout::ePresentSrcKHR
    };
    vk::AttachmentReference attachment_ref{
        .attachment = 0,
        .layout = vk::ImageLayout::eColorAttachmentOptimal
    };
    vk::SubpassDescription subpass{
        .pipelineBindPoint = vk::PipelineBindPoint::eGraphics
    };
    subpass.setColorAttachments(attachment_ref);

    vk::SubpassDependency dependency{
        .srcSubpass = VK_SUBPASS_EXTERNAL,
        .dstSubpass = 0,
        .srcStageMask = vk::PipelineStageFlagBits::eColorAttachmentOutput | vk::PipelineStageFlagBits::eComputeShader,
        .dstStageMask = vk::PipelineStageFlagBits::eColorAttachmentOutput,
        .srcAccessMask = vk::AccessFlags(),
        // don't forget blending
        .dstAccessMask = vk::AccessFlagBits::eColorAttachmentRead | vk::AccessFlagBits::eColorAttachmentWrite
    };

    vk::RenderPassCreateInfo pass_info{};
    pass_info.setAttachments(color_attachment);
    pass_info.setSubpasses(subpass);
    pass_info.setDependencies(dependency);

    default_render_pass = state.device.createRenderPass(pass_info);

    // renderpass after post processing filter
    color_attachment
        .setLoadOp(vk::AttachmentLoadOp::eLoad)
        .setInitialLayout(vk::ImageLayout::eGeneral);
    post_filter_render_pass = state.device.createRenderPass(pass_info);

#ifdef __ANDROID__
    if (state.is_adreno_stock) {
        // used to fix an adreno driver bug
        color_attachment.setInitialLayout(vk::ImageLayout::ePresentSrcKHR);
        stock_adreno_pass = state.device.createRenderPass(pass_info);
    }
#endif
}

bool ScreenRenderer::ensure_swapchain() {
    if (!window_has_drawable_size(state))
        return false;

    if (!need_rebuild && !need_surface_recreate && swapchain && surface_matches_window_size())
        return true;

    if (!rebuild_swapchain_if_visible()) {
        need_rebuild = true;
        return false;
    }

    need_rebuild = false;
    need_surface_recreate = false;
    return true;
}

bool ScreenRenderer::rebuild_swapchain_if_visible() {
    if (!window_has_drawable_size(state))
        return false;

    tolerate_device_lost("a GPU idle wait", [&] { state.device.waitIdle(); });
    destroy_swapchain();
    renew_semaphores();

#ifdef __ANDROID__
    if (!create())
        return false;
#else
    if (need_surface_recreate && !create())
        return false;
#endif

    create_swapchain();
    return static_cast<bool>(swapchain);
}

bool ScreenRenderer::surface_matches_window_size() {
    auto *frame_host = static_cast<renderer::State &>(state).frame;
    if (frame_host->drawable_width() == 0 || frame_host->drawable_height() == 0)
        return true;

    return extent.width == static_cast<uint32_t>(frame_host->drawable_width())
        && extent.height == static_cast<uint32_t>(frame_host->drawable_height());
}

} // namespace renderer::vulkan
