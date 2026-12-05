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

#pragma once

#include <blockingconcurrentqueue.h>
#include <util/containers.h>
#include <util/hash.h>
#include <vkutil/vkutil.h>

#include <array>
#include <atomic>
#include <chrono>
#include <limits>
#include <map>
#include <mutex>
#include <set>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

struct SceGxmProgram;
struct SceGxmFragmentProgram;
struct SceGxmVertexProgram;
enum SceGxmPrimitiveType : uint32_t;
struct MemState;

using Sha256Hash = std::array<uint8_t, 32>;

namespace shader {
struct Hints;
}

namespace renderer {

struct GxmRecordState;

namespace vulkan {
struct VKState;
struct VKContext;
struct CompileRequest;

using PipelineCompileQueue = moodycamel::BlockingConcurrentQueue<CompileRequest *>;

// Everything needed to build a pipeline again without the game: saved per game, the pipelines of earlier
// sessions are built in the background at the next boot (see PipelineCache::start_warmup). Plain bytes:
// zeroed first, compared and hashed as a whole.
struct PipelineWarmDesc {
    Sha256Hash vert;
    Sha256Hash frag;
    // fragment stage: 0 none, 1 the program's shader, 2 the mask test shader
    uint8_t frag_kind;
    // sRGB specialization constant: 0 none, 1 false, 2 true
    uint8_t srgb_spec;
    // render pass: 0 colour + depth-stencil, 1 the mask pass, 2 depth-stencil only
    uint8_t rp_kind;
    uint8_t stage_count;
    uint32_t rp_format;
    uint32_t topology;
    uint32_t polygon_mode;
    uint32_t cull_mode;
    uint32_t depth_compare;
    uint8_t rasterizer_discard;
    uint8_t depth_bias;
    uint8_t depth_test;
    uint8_t depth_write;
    uint8_t stencil_test;
    uint8_t vertex_textures;
    uint8_t fragment_textures;
    uint8_t binding_count;
    uint32_t attribute_count;
    uint32_t blend_flags;
    VkStencilOpState front;
    VkStencilOpState back;
    VkPipelineColorBlendAttachmentState blend;
    VkVertexInputBindingDescription bindings[16];
    VkVertexInputAttributeDescription attributes[64];
};

class PipelineCache {
    friend struct VKState;

private:
    VKState &state;

    // are we performing pipeline compilation on a parallel thread?
    bool use_async_compilation = false;
    // how many threads are used in case async compilation is enabled
    int nb_worker_threads = 0;

    // does the GPU support vertex attributes with 3 components (like R16G16B16_UNORM), some (like AMD GPUs) don't
    // this is needed when creating the input state
    std::set<vk::Format> unsupported_rgb_vertex_attribute_formats{};
    // does the GPU support SCALED vertex attribute formats (like R8G8_USCALED), some Android GPUs don't
    // we need this information both while creating the pipeline and generating the shader
    bool support_scaled_vertex_attribute;
    // does the GPU support rasterized color attachment (i.e coherent texture fetch)
    // this is needed to properly emulate frag color access in a way similar to opengl framebuffer fetch
    bool support_coherent_framebuffer_fetch;

    // how much time should we wait after the last shader compilation
    // to update the disk-saved shader cache (in seconds)
#ifdef VITA3K_PLATFORM_IOS
    // iOS can kill the app without warning (memory, background): save soon after new pipelines appear
    static constexpr int pipeline_cache_save_delay = 5;
#else
    static constexpr int pipeline_cache_save_delay = 15;
#endif

    vk::PipelineCache pipeline_cache;
    // The saved pipeline cache, loaded on a thread of its own: MoltenVK spends many seconds turning a
    // big cache back into shader libraries, and the game used to wait for that on a black screen
    // (Madden: 7-13 s). Pipelines built before it is ready use pipeline_cache (empty).
    vk::PipelineCache loaded_cache;
    std::atomic<bool> loaded_cache_ready{ false };
    std::thread cache_loader;
    vk::PipelineCache active_cache() const {
        return loaded_cache_ready.load(std::memory_order_acquire) ? loaded_cache : pipeline_cache;
    }

    // first index: 0 if color is backed by memory, 1 otherwise
    // second index: 1 if depth-stencil is force loaded, 0 otherwise
    // third index: 1 if depth-stencil is force stored, 0 otherwise
    std::map<vk::Format, vk::RenderPass> render_passes[2][2][2];
    // render passes used along shader interlock
    std::map<vk::Format, vk::RenderPass> shader_interlock_pass;
    vk::RenderPass mask_render_pass;
    vk::ShaderModule mask_test_shader;

    // only used when accessing the shaders map
    std::mutex shaders_mutex;
    // because of multithreading, we want the pointers to remain stable
    unordered_map_stable<Sha256Hash, vk::ShaderModule> shaders;
    unordered_map_stable<Sha256Hash, vk::ShaderModule> masked_fetch_shaders;
    unordered_map_stable<uint64_t, vk::Pipeline> pipelines;

    vk::PipelineShaderStageCreateInfo retrieve_shader(const SceGxmProgram *program, const Sha256Hash &hash, bool is_vertex, bool maskupdate, MemState &mem, const shader::Hints &hints, bool is_srgb = false);
    vk::PipelineVertexInputStateCreateInfo get_vertex_input_state(const SceGxmVertexProgram &vertex_program, MemState &mem);

    // queue containing request sent by the main thread to the compile threads
    PipelineCompileQueue pipeline_compile_queue;
    moodycamel::ProducerToken pipeline_compile_queue_token;
    // Requests the render thread is about to wait for (an object of the frame being drawn): workers take
    // these before the backlog, so the first draws of a new scene (a menu's text, a fade) are not queued
    // behind dozens of shaders for objects further away. Each comes with a wake-up in the main queue.
    moodycamel::ConcurrentQueue<CompileRequest *> pipeline_urgent_queue;
    // set when the cache is torn down: workers drop the pipelines still queued instead of compiling them
    std::atomic<bool> abandon_compiles{ false };
    std::vector<std::thread> worker_threads;

    // each pipeline compiler thread uses this function as its entrypoint
    void compiler_thread(MemState &mem);

    vk::Pipeline compile_pipeline(SceGxmPrimitiveType type, vk::RenderPass render_pass, const SceGxmVertexProgram &vertex_program_gxm, const SceGxmFragmentProgram &fragment_program_gxm, const GxmRecordState &record, const shader::Hints &hints, MemState &mem);

    // Pipeline warm-up (pipelines of earlier sessions built again in the background at boot)
    struct WarmEntry {
        // null while it is being built, or when it could not be
        vk::Pipeline pipeline;
        // handed to the game: from then on the pipelines map owns it
        bool adopted = false;
    };
    std::mutex warm_mutex;
    std::unordered_map<uint64_t, WarmEntry> warm_pipelines;
    // every description known (earlier sessions and this one), saved with the pipeline cache
    std::vector<PipelineWarmDesc> warm_descs;
    std::unordered_set<uint64_t> warm_desc_keys;
    // descriptions the game had built by itself this session
    std::unordered_set<uint64_t> built_keys;
    // what each render pass is (filled where they are created, read by the compile threads)
    std::mutex render_pass_info_mutex;
    std::unordered_map<VkRenderPass, std::pair<uint8_t, uint32_t>> render_pass_info;
    // built once on the render thread before the warm-up threads start, read-only for them
    std::vector<PipelineWarmDesc> warm_list;
    std::unordered_map<uint64_t, vk::RenderPass> warm_render_passes;
    std::vector<std::thread> warm_threads;
    std::atomic<bool> stop_warm{ false };
    std::atomic<size_t> warm_next{ 0 };
    std::atomic<int> warm_running{ 0 };
    std::atomic<uint32_t> warm_built{ 0 };
    std::atomic<uint32_t> warm_failed{ 0 };
    std::atomic<uint32_t> warm_adopted{ 0 };
    std::chrono::steady_clock::time_point warm_start;

    void note_render_pass(vk::RenderPass pass, uint8_t kind, uint32_t format);
    vk::ShaderModule warm_shader(const Sha256Hash &hash);
    vk::Pipeline build_from_desc(const PipelineWarmDesc &desc);
    void warm_thread_main();
    void stop_warmup();

public:
    // if not 0, next time the pipeline cache should be saved (in seconds since epoch)
    uint64_t next_pipeline_cache_save = std::numeric_limits<uint64_t>::max();
    std::thread cache_save_thread;
    std::atomic<bool> cache_saving{ false };

    // modified by the surface cache, estimates if it is safe to use async pipeline compilation
    // (i.e that it does not causes permanent graphical issues)
    bool can_use_deferred_compilation;

    vk::DescriptorSetLayout uniforms_layout;
    // used for the mask, color attachment
    vk::DescriptorSetLayout attachments_layout;
    std::array<vk::DescriptorSetLayout, 17> vertex_textures_layout;
    std::array<vk::DescriptorSetLayout, 17> fragment_textures_layout;

    // there are at most 16 different textures in the fragment shader, and 16 in the vertex shader
    // first index is vertex, second is fragment
    vk::PipelineLayout pipeline_layouts[17][17] = {};

    PipelineCache(VKState &state);
    ~PipelineCache() {
        wait_for_cache_save();
    }
    void init(bool support_rasterized_order_access);
    void cleanup();

    void read_pipeline_cache();
    // in_background: the file is written on a thread of its own (no hitch); otherwise right away,
    // after any background save still running
    void save_pipeline_cache(bool in_background = false);
    void wait_for_cache_save();

    vk::RenderPass retrieve_render_pass(vk::Format format, bool force_load, bool force_store, bool is_color_transient, bool no_color = false);
    vk::RenderPass retrieve_mask_render_pass();
    vk::Pipeline retrieve_pipeline(VKContext &context, SceGxmPrimitiveType &type, bool consider_for_async, MemState &mem, bool vertex_store_pass = false);

    vk::ShaderModule precompile_shader(const Sha256Hash &hash, bool search_first = true);

    void set_async_compilation(bool enable);

    // Builds the pipelines of earlier sessions in the background (render thread, after the shader precompile)
    void start_warmup();
};
} // namespace vulkan
} // namespace renderer
