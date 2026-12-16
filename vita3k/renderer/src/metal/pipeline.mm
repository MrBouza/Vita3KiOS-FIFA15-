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

#include "metal_impl.h"
#include "msl_translate.h"

#include <gxm/functions.h>
#include <renderer/shaders.h>
#include <shader/spirv_recompiler.h>
#include <util/align.h>
#include <util/fs.h>
#include <util/log.h>

#include <xxh3.h>

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdlib>
#include <fstream>
#include <iterator>

namespace renderer::metal {

static bool precise_math_asked() {
    const char *env = getenv("V3K_PRECISE_SHADER_MATH");
    return env && env[0] == '1';
}

// The translated MSL of each shader is kept on disk (the SPIR-V cache's sibling): a game's second
// boot skips the GXP -> SPIR-V -> MSL work. The compiled pipelines are cached by iOS itself (Metal's
// own shader cache). MTLBinaryArchive was tried for that and removed: it was the likely cause of a
// crash inside Metal (a null read on its background queue right after a pipeline was made).
void PipelineCache::init_archive() {
    if (archive_initialized || !disk_cache_enabled || impl->state.shaders_path.empty())
        return;
    archive_initialized = true;
    msl_cache_path = impl->state.shaders_path / fmt::format("metal-1-{}-{}", shader::CURRENT_VERSION, impl->state.get_features_mask());
    std::error_code ec;
    fs::create_directories(msl_cache_path, ec);
    if (ec)
        msl_cache_path.clear();
    else
        start_warmup();
}

void PipelineCache::save_archive() {
}

id<MTLRenderPipelineState> PipelineCache::make_pipeline(MTLRenderPipelineDescriptor *descriptor, NSError **error) {
    return [impl->device newRenderPipelineStateWithDescriptor:descriptor error:error];
}

static MslShader read_msl(const fs::path &path) {
    if (path.empty())
        return {};
    std::error_code ec;
    const auto size = fs::file_size(path, ec);
    if (ec || size > (4u << 20))
        return {};
    std::ifstream file(path, std::ios::binary);
    MslShader shader;
    char precise{}, invariant{};
    if (!file.get(precise) || !file.get(invariant) || !std::getline(file, shader.entry) || shader.entry.empty()
        || precise > 1 || invariant > 1)
        return {};
    shader.needs_precise_math = precise != 0;
    shader.uses_invariance = invariant != 0;
    shader.source.assign(std::istreambuf_iterator<char>(file), {});
    return shader;
}

static void write_msl(const fs::path &path, const MslShader &shader) {
    auto temporary = path;
    temporary += ".tmp";
    std::ofstream file(temporary, std::ios::binary | std::ios::trunc);
    file.put(shader.needs_precise_math).put(shader.uses_invariance);
    file << shader.entry << '\n' << shader.source;
    file.close();
    if (file) {
        std::error_code ec;
        fs::rename(temporary, path, ec);
    }
}

// ---------------------------------------------------------------- vertex input

// Bytes a vertex format reads
static uint32_t vertex_format_size(MTLVertexFormat format) {
    switch (format) {
    case MTLVertexFormatUChar:
    case MTLVertexFormatChar:
    case MTLVertexFormatUCharNormalized:
    case MTLVertexFormatCharNormalized:
        return 1;
    case MTLVertexFormatUChar2:
    case MTLVertexFormatChar2:
    case MTLVertexFormatUChar2Normalized:
    case MTLVertexFormatChar2Normalized:
    case MTLVertexFormatUShort:
    case MTLVertexFormatShort:
    case MTLVertexFormatUShortNormalized:
    case MTLVertexFormatShortNormalized:
    case MTLVertexFormatHalf:
        return 2;
    case MTLVertexFormatUChar3:
    case MTLVertexFormatChar3:
    case MTLVertexFormatUChar3Normalized:
    case MTLVertexFormatChar3Normalized:
        return 3;
    case MTLVertexFormatUChar4:
    case MTLVertexFormatChar4:
    case MTLVertexFormatUChar4Normalized:
    case MTLVertexFormatChar4Normalized:
    case MTLVertexFormatUShort2:
    case MTLVertexFormatShort2:
    case MTLVertexFormatUShort2Normalized:
    case MTLVertexFormatShort2Normalized:
    case MTLVertexFormatHalf2:
    case MTLVertexFormatFloat:
    case MTLVertexFormatUInt:
    case MTLVertexFormatInt:
        return 4;
    case MTLVertexFormatUShort3:
    case MTLVertexFormatShort3:
    case MTLVertexFormatUShort3Normalized:
    case MTLVertexFormatShort3Normalized:
    case MTLVertexFormatHalf3:
        return 6;
    case MTLVertexFormatUShort4:
    case MTLVertexFormatShort4:
    case MTLVertexFormatUShort4Normalized:
    case MTLVertexFormatShort4Normalized:
    case MTLVertexFormatHalf4:
    case MTLVertexFormatFloat2:
    case MTLVertexFormatUInt2:
    case MTLVertexFormatInt2:
        return 8;
    case MTLVertexFormatFloat3:
    case MTLVertexFormatUInt3:
    case MTLVertexFormatInt3:
        return 12;
    case MTLVertexFormatFloat4:
    case MTLVertexFormatUInt4:
    case MTLVertexFormatInt4:
        return 16;
    default:
        return 4;
    }
}

// The vertex input of a vertex program, as the Vulkan renderer describes it
// (PipelineCache::get_vertex_input_state), in Metal's terms
const VertexLayout &PipelineCache::vertex_layout(const SceGxmVertexProgram &vertex_program) {
    const uint64_t key = (vertex_program.key_hash ^ (static_cast<uint64_t>(vertex_program.program.address()) * 0x9E3779B97F4A7C15ULL)) * 2
        + (vulkan::metal_realign_aligned_streams() ? 1 : 0);
    auto found = vertex_layouts.find(key);
    if (found != vertex_layouts.end())
        return found->second;
    if (vertex_layouts.size() > 4096)
        vertex_layouts.clear();

    VertexLayout &layout = vertex_layouts[key];
    MTLVertexDescriptor *descriptor = [MTLVertexDescriptor vertexDescriptor];
    const VertexProgram *program_data = vertex_program.renderer_data.get();

    // What each attribute reads: its Metal format, size and locations (the Vulkan renderer's formats)
    struct Input {
        uint32_t attribute_index;
        uint32_t stream;
        uint32_t location;
        MTLVertexFormat format;
        uint32_t size; // bytes of one element
        uint32_t array_size;
        uint32_t array_element_size;
        uint32_t read; // bytes the whole attribute reads
    };
    std::vector<Input> inputs;
    for (uint32_t attribute_index = 0; attribute_index < vertex_program.attributes.size(); attribute_index++) {
        const SceGxmVertexAttribute &attribute = vertex_program.attributes[attribute_index];
        if (!program_data->attribute_infos.contains(attribute.regIndex))
            continue;
        if (attribute.streamIndex >= SCE_GXM_MAX_VERTEX_STREAMS)
            continue;

        SceGxmAttributeFormat attribute_format = static_cast<SceGxmAttributeFormat>(attribute.format);
        shader::usse::AttributeInformation info = program_data->attribute_infos.at(attribute.regIndex);

        uint8_t component_count = attribute.componentCount;
        uint32_t array_size = 1;
        uint32_t array_element_size = 0;
        vk::Format format;
        if (info.regformat) {
            component_count = info.component_count;
            switch (info.gxm_type) {
            case SCE_GXM_PARAMETER_TYPE_U8:
            case SCE_GXM_PARAMETER_TYPE_S8:
            case SCE_GXM_PARAMETER_TYPE_C10:
                attribute_format = SCE_GXM_ATTRIBUTE_FORMAT_U8;
                break;
            case SCE_GXM_PARAMETER_TYPE_U16:
            case SCE_GXM_PARAMETER_TYPE_S16:
            case SCE_GXM_PARAMETER_TYPE_F16:
                attribute_format = SCE_GXM_ATTRIBUTE_FORMAT_U16;
                break;
            default:
                attribute_format = SCE_GXM_ATTRIBUTE_FORMAT_UNTYPED;
                break;
            }
            if (info.gxm_type == SCE_GXM_PARAMETER_TYPE_C10)
                component_count = (component_count * 10 + 7) / 8;
            if (component_count > 4) {
                array_size = (component_count + 3) / 4;
                array_element_size = 4 * gxm::attribute_format_size(attribute_format);
                component_count = 4;
            }
            format = vulkan::translate_attribute_format(attribute_format, component_count, true, false);
        } else {
            // Metal has no scaled formats: integers go to the shader as integers (see init(): no
            // support_scaled_attribute_formats), the recompiler converts them
            info.is_integer = true;
            format = vulkan::translate_attribute_format(attribute_format, component_count, info.is_integer, info.is_signed);
        }

        const MTLVertexFormat mtl_format = to_vertex_format(format);
        if (mtl_format == MTLVertexFormatInvalid) {
            LOG_ERROR("Metal: no vertex format for {}", vk::to_string(format));
            continue;
        }
        const uint32_t size = vertex_format_size(mtl_format);
        inputs.push_back({ attribute_index, attribute.streamIndex, info.location, mtl_format, size, array_size, array_element_size,
            (array_size - 1) * array_element_size + size });
        layout.used_streams |= 1u << attribute.streamIndex;
    }

    // How each stream is bound. Metal reads an attribute only inside its vertex (offset + size <=
    // stride), with strides and offsets up to 2048 bytes: anything else aborts the app inside Apple's
    // pipeline compiler (PlayStation All-Stars Battle Royale, right after its first attribute past its
    // stride). Such streams are copied with each attribute in a slot of its own, as the shared layout
    // does for unaligned attributes; reading through extra bindings at an offset is no longer done.
    constexpr uint32_t METAL_MAX_VERTEX_STRIDE = 2048;
    for (uint32_t stream = 0; stream < SCE_GXM_MAX_VERTEX_STREAMS; stream++) {
        if (!(layout.used_streams & (1u << stream)))
            continue;
        vulkan::MetalStreamLayout stream_layout = vulkan::metal_stream_layout(vertex_program, stream);
        bool fits = stream_layout.stride <= METAL_MAX_VERTEX_STRIDE;
        for (const Input &input : inputs) {
            if (input.stream != stream)
                continue;
            const uint32_t offset = vulkan::metal_attribute_offset(stream_layout, input.attribute_index, vertex_program.attributes[input.attribute_index].offset);
            if (offset + input.read > METAL_MAX_VERTEX_STRIDE || (stream_layout.stride != 0 && offset + input.read > stream_layout.stride))
                fits = false;
        }
        if (!fits) {
            vulkan::MetalStreamLayout own;
            own.repack = true;
            own.src_stride = vertex_program.streams[stream].stride;
            uint32_t cursor = 0;
            for (const Input &input : inputs) {
                if (input.stream != stream)
                    continue;
                own.slots.push_back({ input.attribute_index, vertex_program.attributes[input.attribute_index].offset, input.read, cursor });
                cursor += align(input.read, 4u);
            }
            own.stride = own.src_stride == 0 ? 0 : std::max(cursor, 4u);
            if (cursor > METAL_MAX_VERTEX_STRIDE) {
                LOG_WARN_ONCE("Metal: a vertex of {} bytes is more than Metal reads, its draws are skipped", cursor);
                layout.descriptor = nil;
                return layout;
            }
            LOG_INFO_ONCE("Metal: vertices past Metal's limits (stride {}) are repacked", own.src_stride);
            stream_layout = std::move(own);
        }
        layout.streams[stream] = std::move(stream_layout);
    }

    // highest offset + size each stream's attributes read (for zero strides)
    std::array<uint32_t, SCE_GXM_MAX_VERTEX_STREAMS> stream_extent{};

    for (const Input &input : inputs) {
        const vulkan::MetalStreamLayout &stream = layout.streams[input.stream];
        const uint32_t attribute_offset = vulkan::metal_attribute_offset(stream, input.attribute_index, vertex_program.attributes[input.attribute_index].offset);
        for (uint32_t i = 0; i < input.array_size; i++) {
            const uint32_t location = input.location + i;
            const uint32_t offset = attribute_offset + i * input.array_element_size;
            const uint32_t buffer_index = input.stream;
            const uint32_t stride = stream.stride;
            // Invalid descriptors abort inside Metal instead of returning an NSError
            if (location >= 31 || offset + input.size > METAL_MAX_VERTEX_STRIDE || stride > METAL_MAX_VERTEX_STRIDE || (stride && offset + input.size > stride)) {
                LOG_WARN_ONCE("Metal: rejected vertex input at location {}, offset {}, stride {}, size {}", location, offset, stride, input.size);
                layout.descriptor = nil;
                return layout;
            }
            MTLVertexAttributeDescriptor *attr = descriptor.attributes[location];
            attr.format = input.format;
            attr.offset = offset;
            attr.bufferIndex = buffer_index;
            stream_extent[input.stream] = std::max(stream_extent[input.stream], offset + input.size);
        }
    }

    const auto describe_buffer = [&](uint32_t buffer_index, uint32_t stream_index) {
        const SceGxmVertexStream &stream = vertex_program.streams[stream_index];
        const bool instanced = gxm::is_stream_instancing(static_cast<SceGxmIndexSource>(stream.indexSource));
        MTLVertexBufferLayoutDescriptor *buffer = descriptor.layouts[buffer_index];
        const uint32_t stride = layout.streams[stream_index].stride;
        if (stride == 0) {
            // the same vertex for every vertex (constant attributes)
            buffer.stepFunction = MTLVertexStepFunctionConstant;
            buffer.stepRate = 0;
            buffer.stride = align(std::max(stream_extent[stream_index], 4u), 4);
        } else {
            buffer.stepFunction = instanced ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionPerVertex;
            buffer.stepRate = 1;
            buffer.stride = stride;
        }
    };

    for (uint32_t stream_index = 0; stream_index < SCE_GXM_MAX_VERTEX_STREAMS; stream_index++) {
        if (layout.used_streams & (1u << stream_index))
            describe_buffer(stream_index, stream_index);
    }

    layout.descriptor = descriptor;
    return layout;
}

// ---------------------------------------------------------------- shaders

static id<MTLFunction> compile_function(id<MTLDevice> device, const MslShader &msl, NSError **error) {
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion2_4;
    options.fastMathEnabled = !(msl.needs_precise_math || precise_math_asked());
    options.preserveInvariance = msl.uses_invariance;
    NSString *source = [NSString stringWithUTF8String:msl.source.c_str()];
    id<MTLLibrary> library = source ? [device newLibraryWithSource:source options:options error:error] : nil;
    return [library newFunctionWithName:[NSString stringWithUTF8String:msl.entry.c_str()]];
}

// Shader warm-up: the shaders this game used before (the MSL disk cache, newest first) are compiled
// in the background while it starts, so the first time a scene needs them they are ready (no
// missing draws while a pipeline is made, no hitch). Only functions: pipelines still need the draw.
void PipelineCache::start_warmup() {
    if (msl_cache_path.empty() || getenv("V3K_METAL_NO_WARMUP"))
        return;
    id<MTLDevice> device = impl->device;
    std::shared_ptr<AsyncPipelines> results = async_results;
    const fs::path folder = msl_cache_path;
    dispatch_queue_t queue = dispatch_queue_create("Vita Metal shader warm-up", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    dispatch_async(queue, ^{
        constexpr size_t max_shaders = 1024;
        std::vector<std::pair<fs::file_time_type, fs::path>> files;
        std::error_code ec;
        for (auto it = fs::directory_iterator(folder, ec); !ec && it != fs::directory_iterator(); it.increment(ec)) {
            if (it->path().extension() != ".msl")
                continue;
            std::error_code time_ec;
            const auto time = it->last_write_time(time_ec);
            files.emplace_back(time_ec ? fs::file_time_type{} : time, it->path());
        }
        if (files.empty())
            return;
        std::sort(files.begin(), files.end(), [](const auto &a, const auto &b) { return a.first > b.first; });
        if (files.size() > max_shaders)
            files.resize(max_shaders);
        const auto start = std::chrono::steady_clock::now();
        size_t warmed = 0;
        for (const auto &file : files) {
            if (results->cancelled.load(std::memory_order_relaxed))
                return;
            @autoreleasepool {
                const std::string stem = file.second.stem().string();
                char *end = nullptr;
                const uint64_t key = strtoull(stem.c_str(), &end, 16);
                if (stem.size() != 16 || !end || *end != '\0')
                    continue;
                const MslShader msl = read_msl(file.second);
                if (msl.source.empty())
                    continue;
                NSError *error = nil;
                id<MTLFunction> function = compile_function(device, msl, &error);
                if (!function)
                    continue;
                AsyncPipelines::Done done;
                done.warm = true;
                if (key & 2) {
                    done.vertex_key = key;
                    done.vertex = function;
                } else {
                    done.fragment_key = key;
                    done.fragment = function;
                }
                {
                    const std::lock_guard lock(results->mutex);
                    results->done.push_back(std::move(done));
                    results->has_done.store(true, std::memory_order_release);
                }
                warmed++;
            }
        }
        const auto took = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
        LOG_INFO("Metal: shader warm-up compiled {} of {} cached shaders in {} ms", warmed, files.size(), took);
    });
}

static uint64_t function_key(const Sha256Hash &hash, bool is_vertex, bool point_size) {
    const uint64_t key = XXH3_64bits(hash.data(), hash.size());
    return key * 4 + (is_vertex ? 2 : 0) + (point_size ? 1 : 0);
}

bool PipelineCache::shader_source(const SceGxmProgram &program, const Sha256Hash &hash, bool is_vertex, bool point_size,
    const shader::Hints &hints, MslShader &msl, uint64_t &key) {
    key = function_key(hash, is_vertex, point_size);
    MetalState &state = impl->state;
    init_archive();
    const auto path = msl_cache_path.empty() ? fs::path{} : msl_cache_path / fmt::format("{:016x}.msl", key);
    msl = read_msl(path);
    if (!msl.source.empty())
        return true;
    const std::string version = fmt::format("mtl{}", shader::CURRENT_VERSION);
    const std::vector<uint32_t> spirv = load_spirv_shader(program, state.features, true, hints, false,
        state.shaders_path, state.shaders_log_path, version, disk_cache_enabled);
    msl = translate_to_msl(spirv, is_vertex, point_size);
    if (!msl.error.empty()) {
        LOG_ERROR("Metal: could not translate {} shader {}: {}", is_vertex ? "vertex" : "fragment", hex_string(hash), msl.error);
        return false;
    }
    if (!path.empty())
        write_msl(path, msl);
    return true;
}

id<MTLFunction> PipelineCache::retrieve_function(const SceGxmProgram &program, const Sha256Hash &hash, bool is_vertex, bool point_size,
    const shader::Hints &hints) {
    const uint64_t key = function_key(hash, is_vertex, point_size);
    if (const auto found = functions.find(key); found != functions.end())
        return found->second;
    if (failed_functions.contains(key))
        return nil;

    MetalState &state = impl->state;
    const auto start = std::chrono::steady_clock::now();

    init_archive();
    const auto path = msl_cache_path.empty() ? fs::path{} : msl_cache_path / fmt::format("{:016x}.msl", key);
    const auto translate = [&]() {
        const std::string version = fmt::format("mtl{}", shader::CURRENT_VERSION);
        const std::vector<uint32_t> spirv = load_spirv_shader(program, state.features, true, hints, false,
            state.shaders_path, state.shaders_log_path, version, disk_cache_enabled);
        return translate_to_msl(spirv, is_vertex, point_size);
    };
    MslShader msl = read_msl(path);
    const bool from_disk = !msl.source.empty();
    if (!from_disk)
        msl = translate();
    if (!msl.error.empty()) {
        LOG_ERROR("Metal: could not translate {} shader {}: {}", is_vertex ? "vertex" : "fragment", hex_string(hash), msl.error);
        failed_functions[key] = true;
        return nil;
    }

    NSError *error = nil;
    id<MTLFunction> function = compile_function(impl->device, msl, &error);
    bool refreshed = !from_disk;
    if (!function && from_disk) {
        msl = translate();
        if (msl.error.empty())
            function = compile_function(impl->device, msl, &error);
        refreshed = true;
    }
    if (!function) {
        const char *message = error ? error.localizedDescription.UTF8String : "unknown error";
        LOG_ERROR("Metal: could not compile {} shader {}: {}", is_vertex ? "vertex" : "fragment", hex_string(hash), message ? message : "");
        static int dumped = 0;
        if (dumped++ < 3)
            LOG_DEBUG("Metal shader source:\n{}", msl.source);
        failed_functions[key] = true;
        return nil;
    }

    const auto took = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
    if (took > 50)
        LOG_INFO("Metal: {} shader {} took {} ms", is_vertex ? "vertex" : "fragment", hex_string(hash), took);

    functions[key] = function;
    if (refreshed && !path.empty())
        write_msl(path, msl);
    state.shaders_count_compiled++;
    return function;
}

// What the compile queues finished: into the caches (render thread only)
void PipelineCache::take_finished() {
    // (every draw asks: nothing finished is the usual answer, and needs no lock)
    if (!async_results->has_done.load(std::memory_order_acquire))
        return;
    std::vector<AsyncPipelines::Done> done;
    {
        const std::lock_guard lock(async_results->mutex);
        async_results->has_done.store(false, std::memory_order_relaxed);
        if (async_results->done.empty())
            return;
        done.swap(async_results->done);
    }
    for (auto &entry : done) {
        if (entry.warm) {
            // ahead of time: never replaces a function the game already made
            if (entry.vertex)
                functions.try_emplace(entry.vertex_key, entry.vertex);
            if (entry.fragment)
                functions.try_emplace(entry.fragment_key, entry.fragment);
            continue;
        }
        pending_pipelines.erase(entry.key);
        if (entry.vertex)
            functions[entry.vertex_key] = entry.vertex;
        if (entry.fragment)
            functions[entry.fragment_key] = entry.fragment;
        if (entry.pipeline)
            pipelines[entry.key] = entry.pipeline;
        else
            failed_pipelines[entry.key] = true;
    }
}

// ---------------------------------------------------------------- pipelines

static MTLPrimitiveTopologyClass topology_class(SceGxmPrimitiveType type) {
    switch (type) {
    case SCE_GXM_PRIMITIVE_POINTS:
        return MTLPrimitiveTopologyClassPoint;
    case SCE_GXM_PRIMITIVE_LINES:
        return MTLPrimitiveTopologyClassLine;
    default:
        return MTLPrimitiveTopologyClassTriangle;
    }
}

// A pipeline still being made: wait a little for it (bounded per 16 ms), else skip the draw
id<MTLRenderPipelineState> PipelineCache::wait_for_pipeline(uint64_t key) {
    using namespace std::chrono;
    const auto now = steady_clock::now();
    if (now - wait_window_start > milliseconds(16)) {
        wait_window_start = now;
        waited_in_window = microseconds(0);
    }
    constexpr auto budget = microseconds(4000);
    if (waited_in_window < budget) {
        const auto deadline = now + std::min(microseconds(2000), budget - waited_in_window);
        std::unique_lock lock(async_results->mutex);
        async_results->finished.wait_until(lock, deadline, [&] {
            for (const auto &entry : async_results->done)
                if (entry.key == key)
                    return true;
            return false;
        });
        lock.unlock();
        waited_in_window += duration_cast<microseconds>(steady_clock::now() - now);
        take_finished();
    }
    if (const auto found = pipelines.find(key); found != pipelines.end())
        return found->second;
    return nil;
}

id<MTLRenderPipelineState> PipelineCache::retrieve(MetalContext &context, SceGxmPrimitiveType type, MemState &mem) {
    MetalContextImpl &ctx = *context.impl;
    const GxmRecordState &record = context.record;
    SceGxmVertexProgram &vertex_program_gxm = *record.vertex_program.get(mem);
    SceGxmFragmentProgram &fragment_program_gxm = *record.fragment_program.get(mem);
    const MetalFragmentProgram &fragment_program = *static_cast<const MetalFragmentProgram *>(fragment_program_gxm.renderer_data.get());
    const bool points = type == SCE_GXM_PRIMITIVE_POINTS;

    // only what the Metal pipeline is made of: cull mode, depth, stencil and the like are set per draw
    struct {
        Sha256Hash vertex, fragment;
        uint32_t fragment_mode;
        uint32_t skip_color;
        uint32_t maskupdate;
    } key_data;
    memset(&key_data, 0, sizeof(key_data));
    key_data.vertex = record.vertex_program_hash;
    key_data.fragment = record.fragment_program_hash;
    key_data.fragment_mode = record.front_side_fragment_program_mode;
    key_data.skip_color = record.skip_color_output;
    key_data.maskupdate = fragment_program_gxm.is_maskupdate;
    uint64_t key = XXH3_64bits(&key_data, sizeof(key_data));
    key ^= fragment_program.blending_hash;
    key ^= vertex_program_gxm.key_hash * 0x9E3779B97F4A7C15ULL;
    key ^= (static_cast<uint64_t>(topology_class(type)) + 1) * 0xC2B2AE3D27D4EB4FULL;
    key ^= static_cast<uint64_t>(ctx.color_format) << 40;
    key ^= vulkan::metal_realign_aligned_streams() ? 0x5bd1e995ULL : 0;

    // read once: the setting may change from another thread
    const bool async = async_compilation.load(std::memory_order_relaxed);
    // (also the warm-up's shaders when compiling on this thread)
    take_finished();
    if (const auto found = pipelines.find(key); found != pipelines.end())
        return found->second;
    if (failed_pipelines.contains(key))
        return nil;
    if (pending_pipelines.contains(key))
        return wait_for_pipeline(key);

    // the hints the shaders are made with (see the Vulkan renderer's retrieve_pipeline)
    context.shader_hints.color_format = record.color_surface.colorFormat;
    context.shader_hints.attributes = &vertex_program_gxm.attributes;
    context.shader_hints.vertex_store_pass = false;
    context.shader_hints.masked_framebuffer_fetch = false;

    const SceGxmProgram *vertex_gxp = vertex_program_gxm.program.get(mem);
    const SceGxmProgram *fragment_gxp = fragment_program_gxm.program.get(mem);

    // the vertex input first, in case symbols are stripped (as the Vulkan renderer does)
    const VertexLayout &input = vertex_layout(vertex_program_gxm);
    if (!input.descriptor) {
        failed_pipelines[key] = true;
        return nil;
    }

    const bool maskupdate = fragment_program_gxm.is_maskupdate;
    const bool fragment_disabled = !maskupdate && (record.front_side_fragment_program_mode == SCE_GXM_FRAGMENT_PROGRAM_DISABLED || fragment_gxp->has_no_effect());

    // Async: the shaders' MSL is made here (guest memory is only read on this thread), the compile
    // and the pipeline on a compile queue
    id<MTLFunction> vertex_function = nil;
    id<MTLFunction> fragment_function = nil;
    MslShader vertex_msl, fragment_msl;
    uint64_t vertex_key = 0, fragment_key = 0;
    if (async) {
        vertex_key = function_key(vertex_program_gxm.renderer_data->hash, true, points);
        if (const auto found = functions.find(vertex_key); found != functions.end())
            vertex_function = found->second;
        else if (failed_functions.contains(vertex_key)
            || !shader_source(*vertex_gxp, vertex_program_gxm.renderer_data->hash, true, points, context.shader_hints, vertex_msl, vertex_key)) {
            failed_functions[vertex_key] = true;
            failed_pipelines[key] = true;
            return nil;
        }
        if (!fragment_disabled) {
            fragment_key = function_key(fragment_program.hash, false, false);
            if (const auto found = functions.find(fragment_key); found != functions.end())
                fragment_function = found->second;
            else if (failed_functions.contains(fragment_key)
                || !shader_source(*fragment_gxp, fragment_program.hash, false, false, context.shader_hints, fragment_msl, fragment_key)) {
                failed_functions[fragment_key] = true;
                failed_pipelines[key] = true;
                return nil;
            }
        } else if (impl->state.features.use_mask_bit) {
            fragment_function = mask_test_function();
        }
    } else {
        vertex_function = retrieve_function(*vertex_gxp, vertex_program_gxm.renderer_data->hash, true, points, context.shader_hints);
        if (!fragment_disabled)
            fragment_function = retrieve_function(*fragment_gxp, fragment_program.hash, false, false, context.shader_hints);
        else if (impl->state.features.use_mask_bit)
            // depth-only draws still need the mask test before depth/stencil updates (as on Vulkan)
            fragment_function = mask_test_function();

        if (!vertex_function || (!fragment_disabled && !fragment_function)) {
            failed_pipelines[key] = true;
            return nil;
        }
    }

    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = vertex_function;
    descriptor.fragmentFunction = fragment_function;
    descriptor.vertexDescriptor = input.descriptor;
    descriptor.inputPrimitiveTopology = topology_class(type);
    descriptor.rasterSampleCount = 1;

    MTLRenderPipelineColorAttachmentDescriptor *color = descriptor.colorAttachments[0];
    color.pixelFormat = maskupdate ? MTLPixelFormatRGBA8Unorm : ctx.color_format;
    const bool frag_has_no_output = (fragment_gxp->program_flags & SCE_GXM_PROGRAM_FLAG_OUTPUT_UNDEFINED) != 0;
    if (maskupdate) {
        // the mask itself, written whole
        color.writeMask = MTLColorWriteMaskAll;
        color.blendingEnabled = NO;
    } else if (fragment_disabled || frag_has_no_output || record.skip_color_output) {
        // nothing (or nothing that can be seen) is written
        color.writeMask = MTLColorWriteMaskNone;
        color.blendingEnabled = NO;
    } else {
        MTLColorWriteMask mask = MTLColorWriteMaskNone;
        if (fragment_program.write_mask & 1)
            mask |= MTLColorWriteMaskRed;
        if (fragment_program.write_mask & 2)
            mask |= MTLColorWriteMaskGreen;
        if (fragment_program.write_mask & 4)
            mask |= MTLColorWriteMaskBlue;
        if (fragment_program.write_mask & 8)
            mask |= MTLColorWriteMaskAlpha;
        color.writeMask = mask;
        color.blendingEnabled = fragment_program.blend_enable;
        if (fragment_program.blend_enable) {
            color.sourceRGBBlendFactor = to_blend_factor(static_cast<vk::BlendFactor>(fragment_program.src_color));
            color.destinationRGBBlendFactor = to_blend_factor(static_cast<vk::BlendFactor>(fragment_program.dst_color));
            color.rgbBlendOperation = to_blend_op(static_cast<vk::BlendOp>(fragment_program.color_op));
            color.sourceAlphaBlendFactor = to_blend_factor(static_cast<vk::BlendFactor>(fragment_program.src_alpha));
            color.destinationAlphaBlendFactor = to_blend_factor(static_cast<vk::BlendFactor>(fragment_program.dst_alpha));
            color.alphaBlendOperation = to_blend_op(static_cast<vk::BlendOp>(fragment_program.alpha_op));
        }
    }
    // mask updates draw into the mask alone, without depth
    descriptor.depthAttachmentPixelFormat = maskupdate ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8;
    descriptor.stencilAttachmentPixelFormat = maskupdate ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8;

    if (async) {
        if (!compile_queues[0]) {
            for (auto &queue : compile_queues)
                queue = dispatch_queue_create("Vita Metal shaders", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        }
        dispatch_queue_t queue = compile_queues[next_compile_queue++ % compile_queues.size()];
        id<MTLDevice> device = impl->device;
        std::shared_ptr<AsyncPipelines> results = async_results;
        const bool need_vertex = !vertex_function, need_fragment = !fragment_disabled && !fragment_function;
        const Sha256Hash vertex_hash = vertex_program_gxm.renderer_data->hash, fragment_hash = fragment_program.hash;
        pending_pipelines[key] = true;
        dispatch_async(queue, ^{
            @autoreleasepool {
                const auto start = std::chrono::steady_clock::now();
                AsyncPipelines::Done done;
                done.key = key;
                NSError *error = nil;
                if (need_vertex) {
                    done.vertex = compile_function(device, vertex_msl, &error);
                    done.vertex_key = vertex_key;
                    if (done.vertex)
                        descriptor.vertexFunction = done.vertex;
                    else
                        LOG_ERROR("Metal: could not compile vertex shader {}: {}", hex_string(vertex_hash), error ? error.localizedDescription.UTF8String : "unknown error");
                }
                if (need_fragment) {
                    done.fragment = compile_function(device, fragment_msl, &error);
                    done.fragment_key = fragment_key;
                    if (done.fragment)
                        descriptor.fragmentFunction = done.fragment;
                    else
                        LOG_ERROR("Metal: could not compile fragment shader {}: {}", hex_string(fragment_hash), error ? error.localizedDescription.UTF8String : "unknown error");
                }
                if (descriptor.vertexFunction && (!need_fragment || done.fragment)) {
                    done.pipeline = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
                    if (!done.pipeline)
                        LOG_ERROR("Metal: could not make a pipeline (vertex shader {}, fragment shader {}): {}",
                            hex_string(vertex_hash), hex_string(fragment_hash), error ? error.localizedDescription.UTF8String : "unknown error");
                }
                const auto took = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
                if (took > 150)
                    LOG_INFO("Metal: a pipeline took {} ms (made in the background)", took);
                {
                    const std::lock_guard lock(results->mutex);
                    results->done.push_back(std::move(done));
                    results->has_done.store(true, std::memory_order_release);
                }
                results->finished.notify_all();
            }
        });
        impl->state.shaders_count_compiled++;
        return wait_for_pipeline(key);
    }

    const auto start = std::chrono::steady_clock::now();
    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline = make_pipeline(descriptor, &error);
    if (!pipeline) {
        const char *message = error ? error.localizedDescription.UTF8String : "unknown error";
        LOG_ERROR("Metal: could not make a pipeline (vertex shader {}, fragment shader {}): {}",
            hex_string(vertex_program_gxm.renderer_data->hash), hex_string(fragment_program.hash), message ? message : "");
        failed_pipelines[key] = true;
        return nil;
    }
    const auto took = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
    if (took > 50)
        LOG_INFO("Metal: a pipeline took {} ms", took);

    pipelines[key] = pipeline;
    return pipeline;
}

// ---------------------------------------------------------------- depth and stencil

static void fill_stencil(MTLStencilDescriptor *stencil, const GxmStencilStateOp &op, const GxmStencilStateValues &values) {
    stencil.stencilCompareFunction = to_compare(vulkan::translate_stencil_func(op.func));
    stencil.stencilFailureOperation = to_stencil_op(vulkan::translate_stencil_op(op.stencil_fail));
    stencil.depthFailureOperation = to_stencil_op(vulkan::translate_stencil_op(op.depth_fail));
    stencil.depthStencilPassOperation = to_stencil_op(vulkan::translate_stencil_op(op.depth_pass));
    stencil.readMask = values.compare_mask;
    stencil.writeMask = values.write_mask;
}

id<MTLDepthStencilState> PipelineCache::retrieve_depth_stencil(const GxmRecordState &record) {
    struct Key {
        GxmStencilStateOp front_op, back_op;
        uint8_t front_read, front_write, back_read, back_write;
        SceGxmDepthFunc depth_func;
        SceGxmDepthWriteMode depth_write;
        uint8_t two_sided;
        uint8_t pad[3];
    } key_data;
    memset(&key_data, 0, sizeof(key_data));
    key_data.front_op = record.front_stencil_state_op;
    key_data.back_op = record.back_stencil_state_op;
    key_data.front_read = record.front_stencil_state_values.compare_mask;
    key_data.front_write = record.front_stencil_state_values.write_mask;
    key_data.back_read = record.back_stencil_state_values.compare_mask;
    key_data.back_write = record.back_stencil_state_values.write_mask;
    key_data.depth_func = record.front_depth_func;
    key_data.depth_write = record.front_depth_write_mode;
    key_data.two_sided = record.two_sided == SCE_GXM_TWO_SIDED_ENABLED;
    const uint64_t key = XXH3_64bits(&key_data, sizeof(key_data));

    if (const auto found = depth_stencils.find(key); found != depth_stencils.end())
        return found->second;

    // depth and stencil tests are always on on the PS Vita (see the Vulkan renderer's compile_pipeline)
    MTLDepthStencilDescriptor *descriptor = [MTLDepthStencilDescriptor new];
    descriptor.depthCompareFunction = to_compare(vulkan::translate_depth_func(record.front_depth_func));
    descriptor.depthWriteEnabled = record.front_depth_write_mode == SCE_GXM_DEPTH_WRITE_ENABLED;

    MTLStencilDescriptor *front = [MTLStencilDescriptor new];
    MTLStencilDescriptor *back = [MTLStencilDescriptor new];
    if (key_data.two_sided) {
        // GXM gives its front two-sided state to clockwise triangles (from Vita3K-Plus)
        fill_stencil(front, record.back_stencil_state_op, record.back_stencil_state_values);
        fill_stencil(back, record.front_stencil_state_op, record.front_stencil_state_values);
    } else {
        fill_stencil(front, record.front_stencil_state_op, record.front_stencil_state_values);
        fill_stencil(back, record.front_stencil_state_op, record.front_stencil_state_values);
    }
    descriptor.frontFaceStencil = front;
    descriptor.backFaceStencil = back;

    id<MTLDepthStencilState> result = [impl->device newDepthStencilStateWithDescriptor:descriptor];
    depth_stencils[key] = result;
    return result;
}

id<MTLFunction> PipelineCache::mask_test_function() {
    if (mask_test || mask_test_failed)
        return mask_test;
    const MslShader msl = translate_to_msl(shader::create_mask_test_shader(), false, false);
    if (msl.error.empty()) {
        NSError *error = nil;
        id<MTLLibrary> library = [impl->device newLibraryWithSource:[NSString stringWithUTF8String:msl.source.c_str()] options:nil error:&error];
        if (library)
            mask_test = [library newFunctionWithName:[NSString stringWithUTF8String:msl.entry.c_str()]];
        else
            LOG_ERROR("Metal: the mask test shader does not compile: {}", error ? error.localizedDescription.UTF8String : "");
    } else {
        LOG_ERROR("Metal: could not translate the mask test shader: {}", msl.error);
    }
    mask_test_failed = mask_test == nil;
    return mask_test;
}

id<MTLDepthStencilState> PipelineCache::no_depth_stencil() {
    if (!disabled_depth_stencil) {
        MTLDepthStencilDescriptor *descriptor = [MTLDepthStencilDescriptor new];
        descriptor.depthCompareFunction = MTLCompareFunctionAlways;
        descriptor.depthWriteEnabled = NO;
        disabled_depth_stencil = [impl->device newDepthStencilStateWithDescriptor:descriptor];
    }
    return disabled_depth_stencil;
}

void PipelineCache::cleanup() {
    // what the compile queues still make goes nowhere (a new result list for the next game)
    async_results->cancelled = true;
    for (auto &queue : compile_queues) {
        if (queue)
            dispatch_sync(queue, ^{});
        queue = nil;
    }
    async_results = std::make_shared<AsyncPipelines>();
    pending_pipelines.clear();
    archive_initialized = false;
    msl_cache_path.clear();
    pipelines.clear();
    failed_pipelines.clear();
    depth_stencils.clear();
    functions.clear();
    failed_functions.clear();
    vertex_layouts.clear();
    mask_test = nil;
    mask_test_failed = false;
    disabled_depth_stencil = nil;
}

} // namespace renderer::metal
