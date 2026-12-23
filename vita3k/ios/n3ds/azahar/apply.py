#!/usr/bin/env python3
"""Prepares an Azahar checkout for Hinoki's 3DS core (vita3k/ios/n3ds/azahar).

Usage: apply.py <azahar checkout>

1. Copies the Hinoki frontend (hinoki/) into src/hinoki and adds it to the build.
2. Small source edits, each checked (the build stops if Azahar changed under one):
   - oaknut: JIT code memory from Hinoki's pool on iOS (a read-execute view plus a writable alias of
     the same pages: iOS 26 never lets one mapping be both), the scheme Hinoki's own JIT uses
     (vita3k/ios/patches/0001-oaknut-ios-rwx-jit.patch, from Tsubomi by 125hz)
   - dynarmic: writes through the writable alias; spin lock in plain C (it compiled its own code)
   - ARM_Dynarmic: code cache sizes the pool holds
   - Vulkan: Hinoki's MoltenVK (one Vulkan driver per app)
   - audio: Hinoki's RemoteIO output in the sink list; no sped-up sound after a stall
   - Vulkan: a smaller texture upload ring (phone memory)
Every edit is idempotent: running it twice changes nothing more.
"""
import pathlib
import shutil
import sys

root = pathlib.Path(sys.argv[1]).resolve()
here = pathlib.Path(__file__).resolve().parent
MARK = "HINOKI"


def edit(rel, old, new, count=1):
    path = root / rel
    text = path.read_text()
    if MARK in text and new in text:
        print(f"  {rel}: already done")
        return
    found = text.count(old)
    if found != count:
        sys.exit(f"apply.py: {rel}: expected {count} match(es), found {found}:\n{old}")
    path.write_text(text.replace(old, new))
    print(f"  {rel}: done")


# ---- 1. the frontend ----
dest = root / "src" / "hinoki"
if dest.exists():
    shutil.rmtree(dest)
shutil.copytree(here / "hinoki", dest)
edit("src/CMakeLists.txt", "add_subdirectory(input_common)\n",
     "add_subdirectory(input_common)\n# HINOKI: Hinoki's 3DS core (vita3k/ios/n3ds/azahar)\nadd_subdirectory(hinoki)\n")

# ---- 2a. oaknut code memory ----
OAKNUT_HOST = r'''
#if defined(__APPLE__) && TARGET_OS_IPHONE
// HINOKI: code memory lent by Hinoki (iOS 26: regions StikDebug prepared, read-execute plus a
// writable alias). Set by azh_init; null outside Hinoki.
extern "C" {
extern bool (*hinoki_jit_take)(std::size_t, void**, void**) __attribute__((weak));
extern void (*hinoki_jit_return)(void*, void*, std::size_t) __attribute__((weak));
}
#endif

class CodeBlock {'''

for code_block in sorted(root.glob("externals/**/oaknut/include/oaknut/code_block.hpp")):
    rel = code_block.relative_to(root)
    edit(rel, "\nclass CodeBlock {", OAKNUT_HOST)
    edit(rel, """#    if TARGET_OS_IPHONE
        m_memory = (std::uint32_t*)mmap(nullptr, size, PROT_READ | PROT_EXEC, MAP_ANON | MAP_PRIVATE, -1, 0);
#    else""", """#    if TARGET_OS_IPHONE
        // HINOKI: Hinoki's pool first; otherwise one mapping that flips between writable and
        // executable (the debugger JIT of iOS 17/18)
        void* rx = nullptr;
        void* rw = nullptr;
        if (&hinoki_jit_take != nullptr && hinoki_jit_take != nullptr && hinoki_jit_take(size, &rx, &rw)) {
            m_memory = static_cast<std::uint32_t*>(rx);
            m_write_memory = static_cast<std::uint32_t*>(rw);
            m_lent = true;
        } else {
            m_memory = (std::uint32_t*)mmap(nullptr, size, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_ANON | MAP_PRIVATE, -1, 0);
            if (m_memory == MAP_FAILED)
                throw std::bad_alloc{};
            m_write_memory = m_memory;
        }
#    else""")
    edit(rel, """#if defined(_WIN32)
        VirtualFree((void*)m_memory, 0, MEM_RELEASE);
#else
        munmap(m_memory, m_size);""", """#if defined(_WIN32)
        VirtualFree((void*)m_memory, 0, MEM_RELEASE);
#else
#    if defined(__APPLE__) && TARGET_OS_IPHONE
        // HINOKI: lent memory goes back to Hinoki's pool
        if (m_lent) {
            if (&hinoki_jit_return != nullptr && hinoki_jit_return != nullptr)
                hinoki_jit_return(m_memory, m_write_memory, m_size);
            m_memory = nullptr;
            return;
        }
#    endif
        munmap(m_memory, m_size);""")
    edit(rel, """    std::uint32_t* ptr() const
    {
        return m_memory;
    }
""", """    std::uint32_t* ptr() const
    {
        return m_memory;
    }

    // HINOKI: where to execute and where to write (the same, except with Hinoki's iOS pool)
    std::uint32_t* xptr() const
    {
        return m_memory;
    }

    std::uint32_t* wptr() const
    {
#if defined(__APPLE__) && TARGET_OS_IPHONE
        return m_write_memory;
#else
        return m_memory;
#endif
    }
""")
    edit(rel, """#if defined(__APPLE__) && !TARGET_OS_IPHONE
        pthread_jit_write_protect_np(1);
#elif""", """#if defined(__APPLE__) && !TARGET_OS_IPHONE
        pthread_jit_write_protect_np(1);
#elif defined(__APPLE__) && TARGET_OS_IPHONE
        if (m_write_memory == m_memory)  // HINOKI
            mprotect(m_memory, m_size, PROT_READ | PROT_EXEC);
#elif""")
    edit(rel, """#if defined(__APPLE__) && !TARGET_OS_IPHONE
        pthread_jit_write_protect_np(0);
#elif""", """#if defined(__APPLE__) && !TARGET_OS_IPHONE
        pthread_jit_write_protect_np(0);
#elif defined(__APPLE__) && TARGET_OS_IPHONE
        if (m_write_memory == m_memory)  // HINOKI
            mprotect(m_memory, m_size, PROT_READ | PROT_WRITE);
#elif""")
    edit(rel, """protected:
    std::uint32_t* m_memory;
""", """protected:
    std::uint32_t* m_memory;
#if defined(__APPLE__) && TARGET_OS_IPHONE
    std::uint32_t* m_write_memory = nullptr;  // HINOKI
    bool m_lent = false;
#endif
""")

# ---- 2b. dynarmic: emit through the writable alias ----
edit("externals/dynarmic/src/dynarmic/backend/arm64/address_space.cpp",
     "        , code(mem.ptr(), mem.ptr())",
     "        , code(mem.wptr(), mem.xptr())  // HINOKI")
edit("externals/dynarmic/src/dynarmic/backend/arm64/address_space.cpp",
     "        CodeGenerator c{mem.ptr(), mem.ptr()};",
     "        CodeGenerator c{mem.wptr(), mem.xptr()};  // HINOKI", count=2)

SPIN = "externals/dynarmic/src/dynarmic/common/spin_lock_arm64.cpp"
edit(SPIN, "#include <mutex>\n", "#include <mutex>\n#if defined(__APPLE__)\n#    include <TargetConditionals.h>\n#endif\n")
edit(SPIN, "\nnamespace {\n\nstruct SpinLockImpl {",
     "\n// HINOKI: on iOS the lock is plain C (it used to compile itself into JIT memory)\n#if !defined(__APPLE__) || !TARGET_OS_IPHONE\nnamespace {\n\nstruct SpinLockImpl {")
edit(SPIN, """void SpinLock::Lock() {
    std::call_once(flag, &SpinLockImpl::Initialize, impl);
    impl.lock(&storage);
}

void SpinLock::Unlock() {
    std::call_once(flag, &SpinLockImpl::Initialize, impl);
    impl.unlock(&storage);
}""", """#endif

void SpinLock::Lock() {
#if defined(__APPLE__) && TARGET_OS_IPHONE
    while (__atomic_exchange_n(&storage, 1, __ATOMIC_ACQUIRE) != 0) {
        while (__atomic_load_n(&storage, __ATOMIC_RELAXED) != 0) {
            __asm__ volatile("yield");
        }
    }
#else
    std::call_once(flag, &SpinLockImpl::Initialize, impl);
    impl.lock(&storage);
#endif
}

void SpinLock::Unlock() {
#if defined(__APPLE__) && TARGET_OS_IPHONE
    __atomic_store_n(&storage, 0, __ATOMIC_RELEASE);
#else
    std::call_once(flag, &SpinLockImpl::Initialize, impl);
    impl.unlock(&storage);
#endif
}""")

# ---- 2c. code cache sizes from Hinoki's pool ----
ARM = "src/core/arm/dynarmic/arm_dynarmic.cpp"
edit(ARM, "\nnamespace Core {\n", """
// HINOKI: the code cache size Hinoki's JIT pool holds next (set by azh_init, null elsewhere)
extern "C" std::size_t (*hinoki_jit_cache_size)(void) __attribute__((weak));

namespace Core {
""")
edit(ARM, "    config.define_unpredictable_behaviour = true;\n",
     """    config.define_unpredictable_behaviour = true;
    if (&hinoki_jit_cache_size != nullptr && hinoki_jit_cache_size != nullptr) {
        if (const std::size_t size = hinoki_jit_cache_size(); size != 0)
            config.code_cache_size = size;  // HINOKI
    }
""")

# ---- 2d. Vulkan through Hinoki's MoltenVK ----
VKP = "src/video_core/renderer_vulkan/vk_platform.cpp"
edit(VKP, "\nnamespace Vulkan {\n", """
// HINOKI: vkGetInstanceProcAddr of the MoltenVK in Hinoki (set by azh_init, null elsewhere)
extern "C" void* hinoki_vk_get_instance_proc_addr __attribute__((weak));

namespace Vulkan {
""")
edit(VKP, """    if (!library.IsLoaded()) {
        throw std::runtime_error("Failed to load Vulkan driver library");
    }

    const auto vkGetInstanceProcAddr =
        library.GetSymbol<PFN_vkGetInstanceProcAddr>("vkGetInstanceProcAddr");
    if (!vkGetInstanceProcAddr) {""", """    PFN_vkGetInstanceProcAddr vkGetInstanceProcAddr = nullptr;
    if (&hinoki_vk_get_instance_proc_addr != nullptr && hinoki_vk_get_instance_proc_addr) {
        vkGetInstanceProcAddr =  // HINOKI
            reinterpret_cast<PFN_vkGetInstanceProcAddr>(hinoki_vk_get_instance_proc_addr);
    } else {
        if (!library.IsLoaded()) {
            throw std::runtime_error("Failed to load Vulkan driver library");
        }
        vkGetInstanceProcAddr =
            library.GetSymbol<PFN_vkGetInstanceProcAddr>("vkGetInstanceProcAddr");
    }
    if (!vkGetInstanceProcAddr) {""")

# ---- 2e. audio out ----
SINK = "src/audio_core/sink_details.cpp"
edit(SINK, "namespace AudioCore {\nnamespace {\n", """namespace AudioCore {
#ifdef HAVE_HINOKI_SINK
// HINOKI: iOS RemoteIO output (src/hinoki/hinoki_sink.cpp), listed in the Cubeb slot (no cubeb on iOS)
std::unique_ptr<Sink> CreateHinokiSink(std::string_view device_id);
std::vector<std::string> ListHinokiSinkDevices();
#endif
namespace {
""")
edit(SINK, "constexpr std::array sink_details = {\n", """constexpr std::array sink_details = {
#ifdef HAVE_HINOKI_SINK
    SinkDetails{SinkType::Cubeb, "Hinoki", &CreateHinokiSink, &ListHinokiSinkDevices},
#endif
""")

# ---- 2e2. microphone: Hinoki's (src/hinoki/mic_ios.mm) in the Cubeb slot, like the audio out ----
INP = "src/audio_core/input_details.cpp"
edit(INP, "namespace AudioCore {\nnamespace {\n", """namespace AudioCore {
#ifdef HAVE_HINOKI_SINK
// HINOKI: the iPhone's microphone (src/hinoki/mic_ios.mm), listed in the Cubeb slot
std::unique_ptr<Input> CreateHinokiInput(Core::System& system, std::string_view device_id);
#endif
namespace {
""")
edit(INP, "constexpr std::array input_details = {\n", """constexpr std::array input_details = {
#ifdef HAVE_HINOKI_SINK
    InputDetails{InputType::Cubeb, "Hinoki microphone", true, &CreateHinokiInput,
                 [] { return std::vector<std::string>{"iPhone microphone"}; }},
#endif
""")

# ---- 2f. common/apple_utils.mm is macOS only (Cocoa, NSScreen): iOS takes the refresh rate from UIScreen ----
edit("src/common/apple_utils.mm", """#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

namespace AppleUtils {

float GetRefreshRate() {""", """#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h> // HINOKI
#else
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#endif
#import <Foundation/Foundation.h>

namespace AppleUtils {

#if TARGET_OS_IPHONE
float GetRefreshRate() {
    const NSInteger fps = [UIScreen mainScreen].maximumFramesPerSecond;
    return fps > 0 ? static_cast<float>(fps) : 60.f;
}
#else
float GetRefreshRate() {""")
edit("src/common/apple_utils.mm", """    return 60; // Something went wrong, so just return a generic value
}
""", """    return 60; // Something went wrong, so just return a generic value
}
#endif // HINOKI
""")

# ---- 2g. audio stretching: no sped-up sound after a stall ----
# A stall (a game loading, a level starting) left a backlog that the stretcher then played back fast
# until it drained: the music and effects raced for a second each time something new loaded. Hold the
# tempo through a stall, never play faster than the emulation runs, and drop a backlog past ~0.4 s.
TS = "src/audio_core/time_stretch.cpp"
edit(TS, '#include "common/logging/log.h"\n', '#include "common/logging/log.h"\n#include "common/settings.h" // HINOKI\n')
edit(TS, """    const double backlog_fullness = sound_touch->numSamples() / max_backlog;
    if (backlog_fullness > 4.0) {""", """    double backlog_fullness = sound_touch->numSamples() / max_backlog;
    // HINOKI: a backlog this long would be heard sped up: skip it once instead
    if (backlog_fullness > 1.5) {
        sound_touch->receiveSamples(
            static_cast<unsigned int>(sound_touch->numSamples() - max_backlog * 0.5));
        backlog_fullness = sound_touch->numSamples() / max_backlog;
    }
    // HINOKI: no samples for a while is a stall (loading), not slow emulation: keep the tempo
    static thread_local double hinoki_starved = 0.0;
    hinoki_starved = num_in == 0 ? hinoki_starved + time_delta : 0.0;
    const bool hinoki_stalled = hinoki_starved > 0.1;
    if (backlog_fullness > 4.0) {""")
edit(TS, """    stretch_ratio += lpf_gain * (current_ratio - stretch_ratio);

    // Place a lower limit of 5% speed. When a game boots up, there will be
    // many silence samples. These do not need to be timestretched.
    stretch_ratio = std::max(stretch_ratio, 0.05);""", """    if (!hinoki_stalled) { // HINOKI
        stretch_ratio += lpf_gain * (current_ratio - stretch_ratio);
    }

    // Place a lower limit of 5% speed. When a game boots up, there will be
    // many silence samples. These do not need to be timestretched.
    stretch_ratio = std::max(stretch_ratio, 0.05);
    // HINOKI: never faster than the emulation may run (full speed, or the fast forward speed)
    const double hinoki_limit = Settings::GetFrameLimit();
    stretch_ratio = std::min(stretch_ratio,
                             hinoki_limit <= 0 ? 4.0 : std::max(1.02, hinoki_limit / 100.0));""")

# ---- 2h. memory: the texture upload ring is shared memory on a phone ----
# 512 MiB of host-visible memory counts against the app's limit on iOS (unified memory); 128 MiB
# still holds the largest custom texture with its mipmaps
edit("src/video_core/renderer_vulkan/vk_texture_runtime.cpp",
     "constexpr u64 UPLOAD_BUFFER_SIZE = 512_MiB;",
     "constexpr u64 UPLOAD_BUFFER_SIZE = 128_MiB; // HINOKI: 512 MiB on desktop")

# ---- 2i. performance cores: iOS places threads by their quality of service ----
# Azahar's threads ran at the default QoS, so iOS was free to run the Vulkan worker (it records and
# submits every frame's GPU work) and the presentation thread on the efficiency cores. Named threads
# that pace the game get user-interactive (performance cores); shader builders user-initiated.
TH = "src/common/thread.cpp"
edit(TH, """#if !defined(_WIN32) || defined(_MSC_VER)
void SetCurrentThreadName(const char* name) {
#ifdef __APPLE__
    pthread_setname_np(name);""", """#if !defined(_WIN32) || defined(_MSC_VER)
void SetCurrentThreadName(const char* name) {
#ifdef __APPLE__
    pthread_setname_np(name);
    // HINOKI: the threads that pace the game on the performance cores
    {
        const std::string_view thread_name{name};
        if (thread_name == "VulkanWorker" || thread_name == "VulkanPresent" || thread_name == "Azahar") {
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        } else if (thread_name.find("Shader") != std::string_view::npos ||
                   thread_name.find("Pipeline") != std::string_view::npos ||
                   thread_name.find("Worker") != std::string_view::npos) {
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
        }
    }""")
edit(TH, """void SetCurrentThreadPriority(ThreadPriority new_priority) {
    pthread_t this_thread = pthread_self();
""", """void SetCurrentThreadPriority(ThreadPriority new_priority) {
#ifdef __APPLE__
    // HINOKI: on Apple platforms the QoS class decides the cores (and the priority)
    pthread_set_qos_class_self_np(new_priority >= ThreadPriority::High ? QOS_CLASS_USER_INTERACTIVE
                                  : new_priority == ThreadPriority::Normal ? QOS_CLASS_USER_INITIATED
                                                                           : QOS_CLASS_UTILITY,
                                  0);
    return;
#endif
    pthread_t this_thread = pthread_self();
""")
edit(TH, "#include <mach/mach.h>\n", "#include <mach/mach.h>\n#include <pthread.h>\n#include <pthread/qos.h> // HINOKI\n#include <string_view>\n")

# ---- 2j. triangle fans on the GPU ----
# Metal has no triangle fans, so MoltenVK reports none and every fan draw used to skip the GPU path:
# the CPU then ran the game's vertex shader for each vertex in the PICA interpreter, the slowest path
# Azahar has. Draw a fan as a triangle list instead (0,i,i+1), with an index buffer built here.
VKR = "src/video_core/renderer_vulkan/vk_rasterizer.cpp"
VKRH = "src/video_core/renderer_vulkan/vk_rasterizer.h"
edit(VKRH, """    /// Setup index array for AccelerateDrawBatch
    void SetupIndexArray();
""", """    /// Setup index array for AccelerateDrawBatch
    void SetupIndexArray();

    /// HINOKI: a triangle fan as a triangle list (no fans in Metal); returns the index count
    u32 HinokiSetupFanIndices(bool is_indexed);
    bool hinoki_fan_as_list = false;
""")
edit(VKR, """    pipeline_info.state.rasterization.topology.Assign(regs.pipeline.triangle_topology);
    if (regs.pipeline.triangle_topology == TriangleTopology::Fan &&
        !instance.IsTriangleFanSupported()) {
        LOG_DEBUG(Render_Vulkan,
                  "Skipping accelerated draw with unsupported triangle fan topology");
        return false;
    }
""", """    pipeline_info.state.rasterization.topology.Assign(regs.pipeline.triangle_topology);
    // HINOKI: no fans in Metal: the fan is drawn as a triangle list (HinokiSetupFanIndices)
    hinoki_fan_as_list = false;
    if (regs.pipeline.triangle_topology == TriangleTopology::Fan &&
        !instance.IsTriangleFanSupported()) {
        if (regs.pipeline.num_vertices < 3) {
            return true; // not a single triangle
        }
        hinoki_fan_as_list = true;
        pipeline_info.state.rasterization.topology.Assign(TriangleTopology::List);
    }
""")
edit(VKR, """bool RasterizerVulkan::AccelerateDrawBatchInternal(bool is_indexed) {
    if (is_indexed) {
        SetupIndexArray();
    }
""", """bool RasterizerVulkan::AccelerateDrawBatchInternal(bool is_indexed) {
    // HINOKI: a fan becomes an indexed triangle list
    u32 hinoki_count = regs.pipeline.num_vertices;
    s32 hinoki_vertex_offset = -static_cast<s32>(vertex_info.vs_input_index_min);
    if (hinoki_fan_as_list) {
        hinoki_count = HinokiSetupFanIndices(is_indexed);
        if (!is_indexed) {
            hinoki_vertex_offset = 0; // the vertex buffer starts at the fan's first vertex
        }
        is_indexed = true;
    } else if (is_indexed) {
        SetupIndexArray();
    }
""")
edit(VKR, """    const DrawParams params = {
        .vertex_count = regs.pipeline.num_vertices,
        .vertex_offset = -static_cast<s32>(vertex_info.vs_input_index_min),""", """    const DrawParams params = {
        .vertex_count = hinoki_count, // HINOKI
        .vertex_offset = hinoki_vertex_offset,""")
edit(VKR, """void RasterizerVulkan::SetupIndexArray() {
    const bool index_u8""", """u32 RasterizerVulkan::HinokiSetupFanIndices(bool is_indexed) {
    // HINOKI: fan (v0, v1, ..., vn-1) -> list (v0,v1,v2) (v0,v2,v3) ... in 32-bit indices
    const u32 count = regs.pipeline.num_vertices;
    const u32 triangles = count - 2;
    const u32 out_count = triangles * 3;
    const u32 out_size = out_count * sizeof(u32);

    const u8* index_data = nullptr;
    const bool index_u16 = regs.pipeline.index_array.format != 0;
    if (is_indexed) {
        index_data =
            memory.GetPhysicalPointer(regs.pipeline.vertex_attributes.GetPhysicalBaseAddress() +
                                      regs.pipeline.index_array.offset);
    }
    const auto source = [&](u32 i) -> u32 {
        if (!index_data) {
            return i;
        }
        if (index_u16) {
            u16 value;
            std::memcpy(&value, index_data + i * 2, sizeof(value));
            return value;
        }
        return index_data[i];
    };

    auto [index_ptr, index_offset, _] = stream_buffer.Map(out_size, 4);
    u32* out = reinterpret_cast<u32*>(index_ptr);
    const u32 first = source(0);
    for (u32 i = 0; i < triangles; i++) {
        out[i * 3 + 0] = first;
        out[i * 3 + 1] = source(i + 1);
        out[i * 3 + 2] = source(i + 2);
    }
    stream_buffer.Commit(out_size);

    scheduler.Record([this, index_offset = index_offset](vk::CommandBuffer cmdbuf) {
        cmdbuf.bindIndexBuffer(stream_buffer.Handle(), index_offset, vk::IndexType::eUint32);
    });
    return out_count;
}

void RasterizerVulkan::SetupIndexArray() {
    const bool index_u8""")

# ---- 2k. PICA shader JIT on iOS ----
# Vertex shaders the GPU can't run (geometry shader draws, immediate-mode draws) run on the CPU. On iOS
# that was always the interpreter: the shader JIT wanted memory that is writable and executable at
# once. Its code now goes into Hinoki's JIT pool (read-execute view plus a writable alias), many
# shaders to a region; if the pool can't lend any, that one shader falls back to the interpreter.
SJA = "src/video_core/shader/shader_jit_a64_compiler.cpp"
SJAH = "src/video_core/shader/shader_jit_a64_compiler.h"
edit(SJAH, """                reinterpret_cast<const std::byte*>(code_mem->ptr()) +
                    instruction_labels[offset].offset());""", """                hinoki_exec_base + instruction_labels[offset].offset()); // HINOKI""")
edit(SJAH, """    std::vector<u32> code_vec;
    std::unique_ptr<oaknut::CodeBlock> code_mem;
""", """    std::vector<u32> code_vec;
    std::unique_ptr<oaknut::CodeBlock> code_mem;
    // HINOKI: where the compiled code runs from (Hinoki's JIT pool on iOS, else code_mem)
    const std::byte* hinoki_exec_base = nullptr;
    std::shared_ptr<void> hinoki_pool_ref;
""")
edit(SJAH, "#include <optional>\n", "#include <memory> // HINOKI\n#include <optional>\n")
edit(SJA, "\nnamespace Pica::Shader {\n", r"""
// HINOKI: code memory lent by Hinoki (set by azh_init; null elsewhere)
extern "C" {
extern bool (*hinoki_jit_take)(std::size_t, void**, void**) __attribute__((weak));
extern void (*hinoki_jit_return)(void*, void*, std::size_t) __attribute__((weak));
}
#if defined(__APPLE__)
#include <libkern/OSCacheControl.h>
#endif
#include <mutex>

namespace {
// HINOKI: many compiled shaders share one 4 MiB region of Hinoki's JIT pool; the regions go back
// when the last shader using them is gone (the game ended)
struct HinokiShaderPool {
    struct Chunk {
        std::byte* rx;
        std::byte* rw;
        std::size_t size;
        std::size_t used;
    };
    std::mutex mutex;
    std::vector<Chunk> chunks;
    std::size_t live = 0;

    static bool Available() {
        return &hinoki_jit_take != nullptr && hinoki_jit_take != nullptr;
    }

    bool Take(std::size_t size, std::byte** rx, std::byte** rw) {
        std::scoped_lock lock{mutex};
        size = (size + 63) & ~std::size_t{63};
        for (auto& chunk : chunks) {
            if (chunk.size - chunk.used >= size) {
                *rx = chunk.rx + chunk.used;
                *rw = chunk.rw + chunk.used;
                chunk.used += size;
                live++;
                return true;
            }
        }
        const std::size_t chunk_size = std::max<std::size_t>(size, 4 * 1024 * 1024);
        void* x = nullptr;
        void* w = nullptr;
        if (!hinoki_jit_take(chunk_size, &x, &w)) {
            return false;
        }
        chunks.push_back({static_cast<std::byte*>(x), static_cast<std::byte*>(w), chunk_size, size});
        *rx = chunks.back().rx;
        *rw = chunks.back().rw;
        live++;
        return true;
    }

    void Release() {
        std::scoped_lock lock{mutex};
        if (live == 0 || --live != 0) {
            return;
        }
        for (const auto& chunk : chunks) {
            if (&hinoki_jit_return != nullptr && hinoki_jit_return != nullptr) {
                hinoki_jit_return(chunk.rx, chunk.rw, chunk.size);
            }
        }
        chunks.clear();
    }
};

HinokiShaderPool& GetHinokiShaderPool() {
    static HinokiShaderPool pool;
    return pool;
}
} // namespace

namespace Pica::Shader {
""")
edit(SJA, """    code_mem = std::make_unique<oaknut::CodeBlock>(code_size);
    code_mem->unprotect();

    program = reinterpret_cast<CompiledShader*>(reinterpret_cast<std::byte*>(code_mem->ptr()) +
                                                program_offset);

    // Copy to executable memory
    std::memcpy(code_mem->ptr(), code_vec.data(), code_vec.size() * sizeof(u32));

    // Memory is ready to execute
    code_mem->protect();
    code_mem->invalidate_all();
""", """    std::byte* rx = nullptr;
    std::byte* rw = nullptr;
    if (HinokiShaderPool::Available() && GetHinokiShaderPool().Take(code_size, &rx, &rw)) {
        // HINOKI: into Hinoki's JIT pool (write through the alias, run from the read-execute view)
        hinoki_pool_ref = std::shared_ptr<void>(reinterpret_cast<void*>(1),
                                                [](void*) { GetHinokiShaderPool().Release(); });
        std::memcpy(rw, code_vec.data(), code_size);
#if defined(__APPLE__)
        sys_icache_invalidate(rx, code_size);
#endif
        hinoki_exec_base = rx;
        program = reinterpret_cast<CompiledShader*>(rx + program_offset);
    } else {
    code_mem = std::make_unique<oaknut::CodeBlock>(code_size);
    code_mem->unprotect();

    program = reinterpret_cast<CompiledShader*>(reinterpret_cast<std::byte*>(code_mem->ptr()) +
                                                program_offset);

    // Copy to executable memory (HINOKI: through the writable view)
    std::memcpy(code_mem->wptr(), code_vec.data(), code_vec.size() * sizeof(u32));

    // Memory is ready to execute
    code_mem->protect();
    code_mem->invalidate_all();
    hinoki_exec_base = reinterpret_cast<const std::byte*>(code_mem->ptr()); // HINOKI
    }
""")
SJ = "src/video_core/shader/shader_jit.cpp"
edit(SJ, '#include "video_core/shader/shader_jit.h"\n', '#include "video_core/shader/shader_jit.h"\n#include "video_core/shader/shader_interpreter.h" // HINOKI\n')
edit(SJ, """        auto shader = std::make_unique<JitShader>();
        shader->Compile(&setup.GetProgramCode(), &setup.GetSwizzleData());
        setup.cached_shader = shader.get();
        cache.emplace_hint(iter, cache_key, std::move(shader));""", """        auto shader = std::make_unique<JitShader>();
        try {
            shader->Compile(&setup.GetProgramCode(), &setup.GetSwizzleData());
        } catch (const std::bad_alloc&) {
            // HINOKI: no code memory for it: this shader runs in the interpreter
            LOG_WARNING(HW_GPU, "Shader JIT: no code memory, using the interpreter for a shader");
            shader.reset();
        }
        setup.cached_shader = shader.get();
        cache.emplace_hint(iter, cache_key, std::move(shader));""")
edit(SJ, """    ASSERT(setup.cached_shader != nullptr);

    MICROPROFILE_SCOPE(GPU_Shader);
""", """    if (setup.cached_shader == nullptr) { // HINOKI: compiled without code memory
        static const InterpreterEngine interpreter;
        interpreter.Run(setup, state);
        return;
    }

    MICROPROFILE_SCOPE(GPU_Shader);
""")

# ---- 2k2. audio stretching never goes NaN ----
# RemoteIO sometimes asks for 0 frames. Process() then divided by zero: the stretch ratio became NaN
# (0 * inf in the low-pass filter) and stayed NaN, and SoundTouch looped forever on the audio thread.
# The next AudioOutputUnitStop (pause, quit, the game menu) waited for that thread on the main thread
# until iOS killed the app (0x8BADF00D). An empty request returns at once, and a ratio that isn't
# finite starts again from 1.
TS = "src/audio_core/time_stretch.cpp"
edit(TS, """                                   std::size_t num_out) {
    const double time_delta = static_cast<double>(num_out) / native_sample_rate; // seconds""", """                                   std::size_t num_out) {
    if (num_out == 0) { // HINOKI: nothing asked for (and no division by zero below)
        return 0;
    }
    const double time_delta = static_cast<double>(num_out) / native_sample_rate; // seconds""")
edit(TS, """                             hinoki_limit <= 0 ? 4.0 : std::max(1.02, hinoki_limit / 100.0));
    sound_touch->setTempo(stretch_ratio);""", """                             hinoki_limit <= 0 ? 4.0 : std::max(1.02, hinoki_limit / 100.0));
    if (!std::isfinite(stretch_ratio)) { // HINOKI: SoundTouch loops forever on a NaN tempo
        stretch_ratio = 1.0;
    }
    sound_touch->setTempo(stretch_ratio);""")

# ---- 2l. frame pacing that matches the screen ----
# The 3DS draws 59.83 frames a second and the phone's screen refreshes 60 (or 120) times. The 0.3%
# difference made a frame show twice every ~6 seconds: a small, regular hitch. Running 0.28% faster
# (inaudible; audio stretching absorbs it) gives every refresh a new frame. Hinoki turns it on and off.
PS = "src/core/perf_stats.cpp"
edit(PS, "\nnamespace Core {\n", """
// HINOKI: speed factor that matches the screen's refresh (set by Hinoki; null elsewhere)
extern "C" double (*hinoki_pace_scale)(void) __attribute__((weak));

namespace Core {
""")
edit(PS, """    double sleep_scale = Settings::GetFrameLimit() / 100.0;
""", """    double sleep_scale = Settings::GetFrameLimit() / 100.0;
    if (Settings::GetFrameLimit() == 100 && &hinoki_pace_scale != nullptr && hinoki_pace_scale) {
        sleep_scale *= hinoki_pace_scale(); // HINOKI
    }
""")

# ---- 2l2. the frame limiter wakes up in step with the display (display sync, Metal renderer) ----
# With the renderer's display link running, each frame's deadline is moved to just after the
# nearest refresh (Metal::SnapDeadlineToDisplay), so a frame is made right after a refresh and is
# ready well before the next one, instead of drifting through the refresh and missing it now and then.
edit(PS, """// HINOKI: speed factor that matches the screen's refresh (set by Hinoki; null elsewhere)
""", """// HINOKI: speed factor that matches the screen's refresh (set by Hinoki; null elsewhere)
namespace Hinoki {
extern std::chrono::steady_clock::time_point (*snap_deadline)(std::chrono::steady_clock::time_point) __attribute__((weak));
}
""")
edit(PS, """    if (frame_limiting_delta_err > microseconds::zero()) {
        if (wait_callback) {
            wait_callback(std::chrono::steady_clock::now() + frame_limiting_delta_err);
        } else {
            std::this_thread::sleep_for(frame_limiting_delta_err);
        }""", """    if (frame_limiting_delta_err > microseconds::zero()) {
        auto deadline = std::chrono::steady_clock::now() + frame_limiting_delta_err;
        if (&Hinoki::snap_deadline != nullptr && Hinoki::snap_deadline) { // HINOKI: display sync
            deadline = Hinoki::snap_deadline(deadline);
        }
        if (wait_callback) {
            wait_callback(deadline);
        } else {
            std::this_thread::sleep_until(deadline);
        }""")

# ---- 2m. MoltenVK settings are 32-bit booleans ----
# The settings were passed as pointers to C++ bools (1 byte) where MoltenVK reads 4: the other three
# bytes were whatever followed on the stack
VKP2 = "src/video_core/renderer_vulkan/vk_platform.cpp"
edit(VKP2, """    const auto synchronous_queue_submits = Settings::values.async_presentation.GetValue();
    // If the device is lost, make an attempt to resume if possible to avoid crashes.
    constexpr auto resume_lost_device = true;
    // Maximize concurrency to improve shader compilation performance.
    constexpr auto maximize_concurrent_compilation = true;""", """    const VkBool32 synchronous_queue_submits =
        Settings::values.async_presentation.GetValue() ? VK_TRUE : VK_FALSE; // HINOKI: VkBool32
    // If the device is lost, make an attempt to resume if possible to avoid crashes.
    const VkBool32 resume_lost_device = VK_TRUE;
    // Maximize concurrency to improve shader compilation performance.
    const VkBool32 maximize_concurrent_compilation = VK_TRUE;""")


# ---- 2n. caches and logs that survive iOS closing the app ----
# Azahar saves the driver pipeline cache only when a game shuts down cleanly, and writes its log
# file only on errors or at exit. On a phone the app is usually swiped away or killed in the
# background instead: every session compiled its pipelines again (hitches in the first minutes),
# and the last minutes of the log (the Perf lines) were lost.
BH = "src/common/logging/backend.h"
edit(BH, """/// Explictily stops the logger thread and flushes the buffers
void Stop();
""", """/// Explictily stops the logger thread and flushes the buffers
void Stop();

/// HINOKI: writes what the backends hold to disk now (the app may be killed without Stop)
void Flush();
""")
# HINOKI rewind: a save state in two halves, so the emulation thread only pays for copying the state
# out between two frames, and the compression runs on another thread
edit("src/core/core.h", """    bool LoadStateBuffer(std::vector<u8> buffer);
""", """    bool LoadStateBuffer(std::vector<u8> buffer);

    /// HINOKI: the state, not compressed (between two frames, like SaveState). size_hint: about how big
    /// the last one was, to grow the buffer once
    std::vector<u8> SaveStateRaw(std::size_t size_hint = 0) const;

    /// HINOKI: a state from SaveStateRaw made into what LoadStateBuffer takes. Any thread.
    std::vector<u8> PackStateBuffer(const std::vector<u8>& raw, int compression_level) const;
""")
edit("src/core/savestate.cpp", """bool System::LoadStateBuffer(std::vector<u8> buffer) {
""", """namespace {
// HINOKI: an output stream straight into a vector (an ostringstream keeps a second copy of the state)
class VectorStreamBuf final : public std::streambuf {
public:
    explicit VectorStreamBuf(std::vector<u8>& out_) : out{out_} {}

protected:
    int_type overflow(int_type c) override {
        if (c != traits_type::eof())
            out.push_back(static_cast<u8>(c));
        return c;
    }
    std::streamsize xsputn(const char* s, std::streamsize n) override {
        out.insert(out.end(), reinterpret_cast<const u8*>(s), reinterpret_cast<const u8*>(s) + n);
        return n;
    }

private:
    std::vector<u8>& out;
};
} // namespace

std::vector<u8> System::SaveStateRaw(std::size_t size_hint) const { // HINOKI
    if (app_loader && !app_loader->SupportsSaveStates()) {
        throw std::runtime_error("Savestates are not supported by the current application loader.");
    }
    std::vector<u8> raw;
    raw.reserve(size_hint + size_hint / 8);
    {
        VectorStreamBuf buffer{raw};
        std::ostream stream{&buffer};
        oarchive oa{stream};
        oa&* this;
    }
    return raw;
}

std::vector<u8> System::PackStateBuffer(const std::vector<u8>& raw, int compression_level) const { // HINOKI
    const auto data = std::span<const u8>{raw.data(), raw.size()};
    auto buffer = Common::Compression::CompressDataZSTD(data, compression_level);

    CSTHeader header{};
    header.filetype = header_magic_bytes;
    header.program_id = title_id;
    std::string rev_bytes;
    CryptoPP::StringSource ss(Common::g_scm_rev, true,
                              new CryptoPP::HexDecoder(new CryptoPP::StringSink(rev_bytes)));
    std::memcpy(header.revision.data(), rev_bytes.data(), sizeof(header.revision));
    header.time = std::chrono::duration_cast<std::chrono::seconds>(
                      std::chrono::system_clock::now().time_since_epoch())
                      .count();
    const std::string build_fullname = Common::g_build_fullname;
    std::memset(header.build_name.data(), 0, sizeof(header.build_name));
    std::memcpy(header.build_name.data(), build_fullname.c_str(),
                std::min(build_fullname.length(), sizeof(header.build_name) - 1));
    const std::string build_version = Common::g_build_version;
    std::memset(header.build_version.data(), 0, sizeof(header.build_version));
    std::memcpy(header.build_version.data(), build_version.c_str(),
                std::min(build_version.length(), sizeof(header.build_version) - 1));

    std::vector<u8> result(sizeof(header) + buffer.size());
    std::memcpy(result.data(), &header, sizeof(header));
    std::memcpy(result.data() + sizeof(header), buffer.data(), buffer.size());
    return result;
}

bool System::LoadStateBuffer(std::vector<u8> buffer) {
""")

# HINOKI TV mode: the second window (a TV) exists from the start but has no layer until a TV connects,
# so it is made at the first frame that needs it, and made anew when its layer changes
RV = "src/video_core/renderer_vulkan/renderer_vulkan.cpp"
edit(RV, """    if (secondary_window) {
        secondary_present_window_ptr = std::make_unique<PresentWindow>(
            *secondary_window, instance, scheduler, IsLowRefreshRate());
    }
}
""", """    if (secondary_window && secondary_window->GetWindowInfo().render_surface) { // HINOKI
        secondary_present_window_ptr = std::make_unique<PresentWindow>(
            *secondary_window, instance, scheduler, IsLowRefreshRate());
    }
}
""")
edit(RV, """    if (is_second_window) {
        if (secondary_present_window_ptr) {
            secondary_present_window_ptr->NotifySurfaceChanged();
        }
    } else {""", """    if (is_second_window) {
        if (secondary_present_window_ptr) {
#ifdef ANDROID
            secondary_present_window_ptr->NotifySurfaceChanged();
#else
            // HINOKI: a TV connected again (or went away): its window is made anew at the next frame
            // that shows it, once the last frame given to the old one has been presented
            secondary_present_window_ptr->WaitPresent();
            secondary_present_window_ptr.reset();
#endif
        }
    } else {""")
edit(RV, """    if (Settings::values.layout_option.GetValue() == Settings::LayoutOption::SeparateWindows) {
        ASSERT(secondary_window);
        const auto& secondary_layout = secondary_window->GetFramebufferLayout();
        if (!secondary_present_window_ptr) {""", """    if (Settings::values.layout_option.GetValue() == Settings::LayoutOption::SeparateWindows &&
        secondary_window->GetWindowInfo().render_surface) { // HINOKI: no TV layer, nothing to show it on
        ASSERT(secondary_window);
        const auto& secondary_layout = secondary_window->GetFramebufferLayout();
        if (!secondary_present_window_ptr) {""")
BC = "src/common/logging/backend.cpp"
# HINOKI: the 3DS log stops at 32 MiB (Azahar's own limit is 100 MiB): on a phone the log is for
# reports, and a flood that size only fills the storage
edit(BC, """        const auto write_limit = 100_MiB;
""", """        const auto write_limit = 32_MiB; // HINOKI
""")
edit(BC, """    static void Stop() {
        instance->StopBackendThread();
    }
""", """    static void Stop() {
        instance->StopBackendThread();
    }

    static void FlushBackends() { // HINOKI
        if (instance) {
            instance->ForEachBackend([](Backend& backend) { backend.Flush(); });
        }
    }
""")
edit(BC, """void Stop() {
    if (logging_initialized) {
        Impl::Stop();
    }
}
""", """void Stop() {
    if (logging_initialized) {
        Impl::Stop();
    }
}

void Flush() { // HINOKI
    if (logging_initialized) {
        Impl::FlushBackends();
    }
}
""")
RI = "src/video_core/rasterizer_interface.h"
edit(RI, """    virtual void SwitchDiskResources([[maybe_unused]] u64 title_id) {}
""", """    virtual void SwitchDiskResources([[maybe_unused]] u64 title_id) {}

    /// HINOKI: saves what is only written at shutdown (the Vulkan driver's pipeline cache)
    virtual void SaveDiskResources() {}
""")
VRH = "src/video_core/renderer_vulkan/vk_rasterizer.h"
edit(VRH, """    void SwitchDiskResources(u64 title_id) override;
""", """    void SwitchDiskResources(u64 title_id) override;
    void SaveDiskResources() override { pipeline_cache.HinokiSaveDriverCache(); } // HINOKI
""")
VPH = "src/video_core/renderer_vulkan/vk_pipeline_cache.h"
edit(VPH, """    void SaveDriverPipelineDiskCache();
""", """    void SaveDriverPipelineDiskCache();

public:
    /// HINOKI: once the compiles in flight are done (called while the game is paused)
    void HinokiSaveDriverCache() {
        pipeline_workers.WaitForRequests();
        shader_workers.WaitForRequests();
        SaveDriverPipelineDiskCache();
    }

private:
""")

print("Azahar prepared for Hinoki")

# ---- 2o. no IR self-check on every compiled block ----
# Dynarmic checks every IR block it compiles (argument types, use counts through a std::map) even in
# release builds: pure overhead on each compile, felt as hitches when a game reaches new code (a
# course loading, a menu opening). Debug builds keep it; Hinoki's own Dynarmic skips it the same way
# (vita3k/ios/patches/0008-dynarmic-no-ir-verification-in-release.patch)
edit("externals/dynarmic/src/dynarmic/ir/opt/verification_pass.cpp",
     "void VerificationPass(const IR::Block& block) {\n",
     "void VerificationPass(const IR::Block& block) {\n#ifdef NDEBUG\n    // HINOKI: release builds skip the self-check\n    (void)block;\n    return;\n#endif\n")

# ---- compressed 3DS files: a stronger zstd level when Hinoki's Compress button packs a game ----
# (zstd unpacks every level at the same speed; only packing takes longer, so CIA installs keep the
# default and the game page's Compress raises it while it runs)
edit("src/common/file_derived.cpp", "namespace FileUtil {\n",
     "namespace FileUtil {\n\n// HINOKI: the zstd level new compressed files get (Hinoki raises it for its Compress button)\n"
     "extern \"C\" int hinoki_z3ds_level;\nint hinoki_z3ds_level = ZSTD_CLEVEL_DEFAULT;\n", count=1)
edit("src/common/file_derived.cpp",
     "size_t init_result = ZSTD_seekable_initCStream(cstream, ZSTD_CLEVEL_DEFAULT, 0,",
     "size_t init_result = ZSTD_seekable_initCStream(cstream, hinoki_z3ds_level /* HINOKI */, 0,")

# ---- 3. the native Metal renderer (Neroli by JMillz269, GPLv3+; see metal/README.md) ----
# Built with -DENABLE_METAL=ON next to the Vulkan renderer; the 3DS setting graphics_api picks it.
metal = here / "metal" / "src"
for source in metal.rglob("*"):
    if source.is_file():
        target = root / "src" / source.relative_to(metal)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, target)
print("  Metal renderer: copied")

edit("src/CMakeLists.txt", "if(ENABLE_VULKAN)\n    add_compile_definitions(ENABLE_VULKAN)\nendif()\n",
     "if(ENABLE_VULKAN)\n    add_compile_definitions(ENABLE_VULKAN)\nendif()\n"
     "# HINOKI: the native Metal renderer (from Neroli)\nif(ENABLE_METAL)\n    add_compile_definitions(ENABLE_METAL)\nendif()\n")

edit("src/common/settings.h", "    Vulkan = 2,\n", "    Vulkan = 2,\n    Metal = 3, // HINOKI\n")
edit("src/common/settings.h", "        GraphicsAPI::Software, GraphicsAPI::Vulkan, Keys::graphics_api};",
     "        GraphicsAPI::Software, GraphicsAPI::Metal /* HINOKI */, Keys::graphics_api};")
edit("src/common/settings.cpp", "    case GraphicsAPI::Vulkan:\n        return \"Vulkan\";\n",
     "    case GraphicsAPI::Vulkan:\n        return \"Vulkan\";\n    case GraphicsAPI::Metal: // HINOKI\n        return \"Metal\";\n")

edit("src/video_core/shader/generator/profile.h", "    u8 is_vulkan{};\n",
     "    u8 is_vulkan{};\n    u8 is_metal{}; // HINOKI\n")
edit("src/video_core/shader/generator/pica_fs_config.cpp", "    } else if (profile.is_vulkan) {\n",
     "    } else if (profile.is_vulkan || profile.is_metal) { // HINOKI: Metal's min/max ignore factors too\n")

edit("src/video_core/video_core.cpp",
     "#include \"video_core/renderer_vulkan/renderer_vulkan.h\"\n#endif\n",
     "#include \"video_core/renderer_vulkan/renderer_vulkan.h\"\n#endif\n"
     "#ifdef ENABLE_METAL // HINOKI\n#include \"video_core/renderer_metal/renderer_metal.h\"\n#endif\n")
edit("src/video_core/video_core.cpp",
     "    case Settings::GraphicsAPI::OpenGL:\n        return std::make_unique<OpenGL::RendererOpenGL>(system, pica, emu_window, secondary_window);\n#endif\n",
     "    case Settings::GraphicsAPI::OpenGL:\n        return std::make_unique<OpenGL::RendererOpenGL>(system, pica, emu_window, secondary_window);\n#endif\n"
     "#ifdef ENABLE_METAL // HINOKI\n    case Settings::GraphicsAPI::Metal:\n"
     "        return Metal::CreateRenderer(system, pica, emu_window, secondary_window);\n#endif\n")

edit("src/video_core/CMakeLists.txt", "    shader/generator/glsl_shader_decompiler.h\n",
     "    shader/generator/glsl_shader_decompiler.h\n"
     "    # HINOKI: the Metal Shading Language generators (Neroli)\n"
     "    shader/generator/msl_shader_decompiler.cpp\n    shader/generator/msl_shader_decompiler.h\n"
     "    shader/generator/msl_shader_gen.cpp\n    shader/generator/msl_shader_gen.h\n")
METAL_CMAKE = r'''# HINOKI: the native Metal renderer (Neroli, GPLv3+)
if (ENABLE_METAL)
    set(METAL_OBJCXX_SOURCES
        renderer_metal/mtl_instance.mm
        renderer_metal/mtl_pipeline_cache.mm
        renderer_metal/mtl_rasterizer.mm
        renderer_metal/mtl_rasterizer_cache.mm
        renderer_metal/mtl_scheduler.mm
        renderer_metal/mtl_stream_buffer.mm
        renderer_metal/mtl_texture_runtime.mm
        renderer_metal/renderer_metal.mm
    )
    target_sources(video_core PRIVATE
        ${METAL_OBJCXX_SOURCES}
        renderer_metal/mtl_common.h
        renderer_metal/mtl_instance.h
        renderer_metal/mtl_pipeline_cache.h
        renderer_metal/mtl_rasterizer.h
        renderer_metal/mtl_scheduler.h
        renderer_metal/mtl_stream_buffer.h
        renderer_metal/mtl_texture_runtime.h
        renderer_metal/mtl_utility_shaders.h
        renderer_metal/pica_to_mtl.h
        renderer_metal/renderer_metal.h
    )
    # The shader cache keeps generated MSL: a hash of what generates it marks the cache, so a build
    # that doesn't change the generators keeps every game's shaders
    file(GLOB METAL_SHADER_CACHE_INPUTS
        ${CMAKE_CURRENT_SOURCE_DIR}/shader/generator/*.cpp
        ${CMAKE_CURRENT_SOURCE_DIR}/shader/generator/*.h
        ${CMAKE_CURRENT_SOURCE_DIR}/shader/shader.h
        ${CMAKE_CURRENT_SOURCE_DIR}/pica/regs_*.h
        ${CMAKE_CURRENT_SOURCE_DIR}/pica/shader_setup.cpp
        ${CMAKE_CURRENT_SOURCE_DIR}/pica/shader_setup.h)
    # (mtl_pipeline_cache.* used to be in the list: every edit there threw all caches away. When the
    # layout of the records or PipelineKey changes, change CACHE_LAYOUT in mtl_pipeline_cache.mm.)
    list(SORT METAL_SHADER_CACHE_INPUTS)
    set(METAL_SHADER_INPUT_HASHES "")
    foreach(METAL_SHADER_INPUT IN LISTS METAL_SHADER_CACHE_INPUTS)
        file(SHA256 ${METAL_SHADER_INPUT} METAL_SHADER_INPUT_HASH)
        string(APPEND METAL_SHADER_INPUT_HASHES ${METAL_SHADER_INPUT_HASH})
    endforeach()
    string(SHA256 METAL_SHADER_SOURCE_HASH "${METAL_SHADER_INPUT_HASHES}")
    string(SUBSTRING ${METAL_SHADER_SOURCE_HASH} 0 16 METAL_SHADER_SOURCE_HASH)
    # The same generators as in the test build of 2026-12-21: its caches stay good
    if(METAL_SHADER_SOURCE_HASH STREQUAL "e906606695e2565e")
        set(METAL_SHADER_SOURCE_HASH "fe78d5ce474347ce")
    endif()
    set_property(SOURCE renderer_metal/mtl_pipeline_cache.mm APPEND PROPERTY
        COMPILE_DEFINITIONS METAL_SHADER_SOURCE_HASH=0x${METAL_SHADER_SOURCE_HASH}ULL)
    # Objective-C++ with ARC; precompiled headers are C++ only
    set_source_files_properties(${METAL_OBJCXX_SOURCES} PROPERTIES
        COMPILE_OPTIONS "-fobjc-arc"
        SKIP_PRECOMPILE_HEADERS ON)
    # MetalFX is weakly linked: it exists from iOS 16
    target_link_libraries(video_core PRIVATE "-framework Metal" "-framework QuartzCore"
                                             "-framework Foundation" "-weak_framework MetalFX")
endif()

if(ENABLE_SDL2)
'''
edit("src/video_core/CMakeLists.txt", "if(ENABLE_SDL2)\n", METAL_CMAKE)
print("Metal renderer ready")

# Recheck descriptor retirement using the refreshed GPU tick before allocating more pools.
RP = "src/video_core/renderer_vulkan/vk_resource_pool.cpp"
edit(RP, "#include <optional>\n", "#include <optional>\n#include <stdexcept> // HINOKI\n")
edit(RP, "[this, gpu_tick](std::size_t begin,", "[this, &gpu_tick](std::size_t begin, // HINOKI")
old = """    u32 current_pool = 0;
    vk::DescriptorSetAllocateInfo alloc_info = {
        .descriptorPool = *pools[current_pool],"""
new = """    // HINOKI: used descriptor sets are recycled; completed pools won't have space for a new batch.
    bool appended = false;
    vk::DescriptorSetAllocateInfo alloc_info = {
        .descriptorPool = *pools.back(),"""
edit(RP, old, new)
edit(RP, """        if (result == vk::Result::eErrorOutOfPoolMemory ||
            result == vk::Result::eErrorFragmentedPool) {
            current_pool++;
            if (current_pool == pools.size()) {
                LOG_INFO(Render_Vulkan, "Run out of pools, creating new one!");
                AppendDescriptorPool();
            }
            alloc_info.descriptorPool = *pools[current_pool];
        }""", """        // HINOKI: avoid spinning if the driver refuses a batch even in a fresh pool.
        if (appended || (result != vk::Result::eErrorOutOfPoolMemory &&
                         result != vk::Result::eErrorFragmentedPool)) {
            throw std::runtime_error("Descriptor allocation failed: " + vk::to_string(result));
        }
        LOG_INFO(Render_Vulkan, "Allocating another descriptor pool");
        AppendDescriptorPool();
        alloc_info.descriptorPool = *pools.back();
        appended = true;""")

# ---- 2p. vertices shaded on the CPU, on several cores, and measured ----
# Draws the GPU can't take (geometry shaders, immediate-mode vertices, a primitive assembler with
# vertices left over) run the PICA vertex shader on the CPU, one vertex after another on the
# emulation thread. Pilotwings Resort spent about 16 ms of every frame in the 3DS GPU's commands with
# nothing else to show for it (speed 58%). The vertex shader is the same function for every vertex
# of a draw, so the distinct vertices of a big draw are shaded on worker threads first, then handed
# to the primitive assembler / geometry shader in the draw's order, exactly as before (the results
# are the same: the old 64-entry cache only saved re-running it). Small draws keep the old loop.
# The time and the draws on this path are counted for the Perf line (Pica::hinoki_cpu_draws...).
PC = "src/video_core/pica/pica_core.cpp"
edit(PC, '#include "video_core/shader/shader.h"\n', r'''#include "video_core/shader/shader.h"
// HINOKI: parallel CPU vertex shading
#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <thread>
#include <vector>
#if defined(__APPLE__)
#include <pthread.h>
#include <sys/qos.h>
#endif
''')
edit(PC, "\nnamespace Pica {\n", r'''
namespace Pica {

// HINOKI: what the CPU vertex path cost, read (and reset) by Hinoki's Perf line
std::atomic<uint64_t> hinoki_cpu_draws{0};
std::atomic<bool> hinoki_drawn{false}; // the game has drawn something
std::atomic<uint64_t> hinoki_cpu_vertices{0};
std::atomic<uint64_t> hinoki_cpu_ns{0};
std::atomic<uint64_t> hinoki_cpu_shade_ns{0}; // of that, the vertex programs
std::atomic<uint64_t> hinoki_cpu_gs_draws{0};
std::atomic<uint64_t> hinoki_cpu_parallel_draws{0};

namespace {
// HINOKI: a few long-lived workers for CPU vertex shading. Run() hands out the items in chunks to
// the workers and the calling thread, and returns once every item is done. 3D scenes are hundreds of
// draws of about 100 vertices, each worth some 70 microseconds: too short to wake a thread for. So a
// worker stays awake for a moment after a draw (the next one follows at once), and the caller never
// waits for one that slept: it only waits for those that took a share.
class HinokiVertexPool {
public:
    static HinokiVertexPool& Get() {
        static HinokiVertexPool* pool = new HinokiVertexPool; // never destroyed: workers sleep at exit
        return *pool;
    }
    std::size_t Workers() const {
        return workers;
    }
    void Run(u32 count, const std::function<void(u32, u32)>& fn) {
        job = &fn;
        total = count;
        chunk = std::clamp(count / 8, 8u, 64u);
        next.store(0, std::memory_order_relaxed);
        open.store(true, std::memory_order_seq_cst);
        generation.fetch_add(1, std::memory_order_seq_cst);
        if (sleepers.load(std::memory_order_seq_cst) != 0) {
            {
                std::scoped_lock lock{mutex};
            }
            wake.notify_all();
        }
        Work();
        // Nobody new comes in from here; those inside finish what they took
        open.store(false, std::memory_order_seq_cst);
        while (inside.load(std::memory_order_seq_cst) != 0) {
            Pause();
        }
    }

private:
    HinokiVertexPool() {
        const unsigned cores = std::max(2u, std::thread::hardware_concurrency());
        workers = std::min<std::size_t>(3, cores - 1);
        for (std::size_t i = 0; i < workers; i++) {
            std::thread([this] { Loop(); }).detach();
        }
    }
    static void Pause() {
#if defined(__aarch64__)
        __asm__ __volatile__("isb");
#else
        std::this_thread::yield();
#endif
    }
    void Work() {
        for (;;) {
            const u32 begin = next.fetch_add(chunk, std::memory_order_relaxed);
            if (begin >= total) {
                return;
            }
            (*job)(begin, std::min(begin + chunk, total));
        }
    }
    void Loop() {
#if defined(__APPLE__)
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        pthread_setname_np("Hinoki PICA vertices");
#endif
        u64 seen = 0;
        for (;;) {
            const auto until = std::chrono::steady_clock::now() + std::chrono::microseconds(80);
            bool more = false;
            for (u32 i = 1; !(more = generation.load(std::memory_order_seq_cst) != seen); ++i) {
                if (i % 32 == 0 && std::chrono::steady_clock::now() > until) {
                    break;
                }
                Pause();
            }
            if (!more) {
                std::unique_lock lock{mutex};
                sleepers.fetch_add(1, std::memory_order_seq_cst);
                wake.wait(lock, [&] {
                    return generation.load(std::memory_order_seq_cst) != seen;
                });
                sleepers.fetch_sub(1, std::memory_order_seq_cst);
            }
            seen = generation.load(std::memory_order_seq_cst);
            inside.fetch_add(1, std::memory_order_seq_cst);
            if (open.load(std::memory_order_seq_cst)) {
                Work();
            }
            inside.fetch_sub(1, std::memory_order_seq_cst);
        }
    }
    std::mutex mutex;
    std::condition_variable wake;
    // Written by the caller only while nobody is inside
    const std::function<void(u32, u32)>* job = nullptr;
    u32 total = 0;
    u32 chunk = 8;
    std::atomic<u32> next{0};
    std::atomic<bool> open{false};
    std::atomic<u32> inside{0};
    std::atomic<u32> sleepers{0};
    std::atomic<u64> generation{0};
    std::size_t workers = 0;
};

struct HinokiVertexScratch {
    std::vector<u32> stamp = std::vector<u32>(65536, 0);
    std::vector<u32> slot = std::vector<u32>(65536, 0);
    u32 stamp_now = 0;
    std::vector<u32> vertex_ids;
    std::vector<u32> first_index;
    std::vector<AttributeBuffer> outputs;
};
} // namespace
''')
edit(PC, """    // We cannot accelerate the draw, so load and execute the vertex shader for each vertex.
    LoadVertices(is_indexed);

    // Draw emitted triangles.
    rasterizer->DrawTriangles();
""", """    // We cannot accelerate the draw, so load and execute the vertex shader for each vertex.
    const auto hinoki_start = std::chrono::steady_clock::now(); // HINOKI: measured
    LoadVertices(is_indexed);

    // Draw emitted triangles.
    rasterizer->DrawTriangles();
    hinoki_cpu_ns.fetch_add(static_cast<u64>(std::chrono::duration_cast<std::chrono::nanoseconds>(
                                                 std::chrono::steady_clock::now() - hinoki_start)
                                                 .count()),
                            std::memory_order_relaxed);
    hinoki_cpu_draws.fetch_add(1, std::memory_order_relaxed);
    hinoki_cpu_vertices.fetch_add(regs.internal.pipeline.num_vertices, std::memory_order_relaxed);
    if (regs.internal.pipeline.use_gs == PipelineRegs::UseGS::Yes) {
        hinoki_cpu_gs_draws.fetch_add(1, std::memory_order_relaxed);
    }
""")
edit(PC, """    geometry_pipeline.Reconfigure();
    geometry_pipeline.Setup(shader_engine.get());
    ASSERT(!geometry_pipeline.NeedIndexInput() || is_indexed);
""", """    geometry_pipeline.Reconfigure();
    geometry_pipeline.Setup(shader_engine.get());
    ASSERT(!geometry_pipeline.NeedIndexInput() || is_indexed);

    // HINOKI: a draw's distinct vertices are shaded on several cores first, then handed on in the
    // draw's order (same results as the loop below, which keeps the quads)
    if (!debug_context && pipeline.num_vertices >= 24 && !geometry_pipeline.NeedIndexInput() &&
        HinokiVertexPool::Get().Workers() > 0) {
        static HinokiVertexScratch scratch;
        const u32 count = pipeline.num_vertices;
        scratch.vertex_ids.clear();
        scratch.first_index.clear();
        if (++scratch.stamp_now == 0) {
            std::fill(scratch.stamp.begin(), scratch.stamp.end(), 0u);
            scratch.stamp_now = 1;
        }
        for (u32 index = 0; index < count; ++index) {
            const u32 vertex = is_indexed
                                   ? (index_u16 ? index_address_16[index] : index_address_8[index])
                                   : (index + pipeline.vertex_offset);
            if (is_indexed) {
                if (scratch.stamp[vertex] == scratch.stamp_now) {
                    continue;
                }
                scratch.stamp[vertex] = scratch.stamp_now;
                scratch.slot[vertex] = static_cast<u32>(scratch.vertex_ids.size());
            }
            scratch.vertex_ids.push_back(vertex);
            scratch.first_index.push_back(index);
        }
        const u32 unique = static_cast<u32>(scratch.vertex_ids.size());
        if (scratch.outputs.size() < unique) {
            scratch.outputs.resize(unique);
        }
        const std::function<void(u32, u32)> shade = [&](u32 begin, u32 end) {
            ShaderUnit unit;
            AttributeBuffer input;
            for (u32 k = begin; k < end; ++k) {
                loader.LoadVertex(base_address, scratch.first_index[k], scratch.vertex_ids[k], input,
                                  input_default_attributes);
                unit.LoadInput(regs.internal.vs, input);
                shader_engine->Run(vs_setup, unit);
                unit.WriteOutput(regs.internal.vs, scratch.outputs[k]);
            }
        };
        const auto hinoki_shade = std::chrono::steady_clock::now();
        if (unique >= 16) {
            HinokiVertexPool::Get().Run(unique, shade);
        } else {
            shade(0, unique);
        }
        hinoki_cpu_shade_ns.fetch_add(
            static_cast<u64>(std::chrono::duration_cast<std::chrono::nanoseconds>(
                                 std::chrono::steady_clock::now() - hinoki_shade)
                                 .count()),
            std::memory_order_relaxed);
        hinoki_cpu_parallel_draws.fetch_add(1, std::memory_order_relaxed);
        for (u32 index = 0; index < count; ++index) {
            u32 k = index;
            if (is_indexed) {
                const u32 vertex = index_u16 ? index_address_16[index] : index_address_8[index];
                k = scratch.slot[vertex];
            }
            geometry_pipeline.SubmitVertex(scratch.outputs[k]);
        }
        return;
    }
""")

# HINOKI: where a hitch comes from: compiling game code, reading the game's files, new textures
DAS = "externals/dynarmic/src/dynarmic/backend/arm64/address_space.cpp"
edit(DAS, """    IR::Block ir_block = GenerateIR(descriptor);
    const EmittedBlockInfo block_info = Emit(std::move(ir_block));
    return block_info.entry_point;
""", """    const auto hinoki_start = std::chrono::steady_clock::now();  // HINOKI
    IR::Block ir_block = GenerateIR(descriptor);
    const EmittedBlockInfo block_info = Emit(std::move(ir_block));
    hinoki_jit_ns.fetch_add(static_cast<u64>(std::chrono::duration_cast<std::chrono::nanoseconds>(
                                                 std::chrono::steady_clock::now() - hinoki_start)
                                                 .count()),
                            std::memory_order_relaxed);
    return block_info.entry_point;
""")
edit(DAS, "\nnamespace Dynarmic::Backend::Arm64 {\n", """
#include <atomic>
#include <chrono>

std::atomic<unsigned long long> hinoki_jit_ns{0};  // HINOKI: read by Hinoki's run loop

namespace Dynarmic::Backend::Arm64 {
""")
# HINOKI: when the code cache was full and was emptied in the middle of a run, the return stack still
# held addresses in it: the next return jumped into whatever was compiled there since. And indirect
# jumps left the compiled code for a hash lookup in C++: a table of recent targets answers most now.
DARM = "externals/dynarmic/src/dynarmic/backend/arm64/"
edit(DARM + "address_space.h", """    size_t GetRemainingSize();
""", """public:
    // HINOKI: recent targets of indirect jumps, looked up by the dispatcher's own code
    struct FastEntry {
        u64 location;
        CodePtr entry_point;
    };
    static_assert(sizeof(FastEntry) == 16);
    static constexpr size_t FastBits = 14;
    static constexpr size_t FastIndex(u64 location) {
        return ((location >> 2) ^ (location >> 16)) & ((size_t{1} << FastBits) - 1);
    }

protected:
    /// For the dispatcher: the block at this location. When making it emptied the code cache, the
    /// addresses in the return stack are gone too.
    template<typename Stack>
    CodePtr Dispatch(IR::LocationDescriptor descriptor, Stack& stack) {
        const size_t before = clear_count;
        const CodePtr entry_point = GetOrEmit(descriptor);
        if (before != clear_count) {
            for (auto& entry : stack.rsb) {
                entry.code_ptr = mcl::bit_cast<u64>(prelude_info.return_to_dispatcher);
            }
        }
        if (fast_table) {
            fast_table[FastIndex(descriptor.Value())] = {descriptor.Value(), entry_point};
        }
        return entry_point;
    }
    std::unique_ptr<FastEntry[]> fast_table;
    size_t clear_count = 0;

    size_t GetRemainingSize();
""")
edit(DARM + "address_space.h", "#pragma once\n", "#pragma once\n\n#include <memory> // HINOKI\n\n#include <mcl/bit_cast.hpp>\n")
edit(DARM + "address_space.cpp", """        block_entries.erase(iter);
""", """        block_entries.erase(iter);
        if (fast_table) {  // HINOKI
            auto& fast = fast_table[FastIndex(descriptor.Value())];
            if (fast.location == descriptor.Value()) {
                fast = {~u64{0}, nullptr};
            }
        }
""")
edit(DARM + "address_space.cpp", """void AddressSpace::ClearCache() {
""", """void AddressSpace::ClearCache() {
    ++clear_count;  // HINOKI
    if (fast_table) {
        std::fill_n(fast_table.get(), size_t{1} << FastBits, FastEntry{~u64{0}, nullptr});
    }
""")
edit(DARM + "address_space.cpp", "#include <cstdio>\n", "#include <algorithm> // HINOKI\n#include <cstdio>\n")
edit(DARM + "a32_address_space.cpp", """        const auto fn = [](A32AddressSpace& self, A32JitState& context) -> CodePtr {
            return self.GetOrEmit(context.GetLocationDescriptor());
        };
""", """        // HINOKI
        const auto fn = [](A32AddressSpace& self, A32JitState& context, StackLayout& stack) -> CodePtr {
            return self.Dispatch(context.GetLocationDescriptor(), stack);
        };
""")
edit(DARM + "a32_address_space.cpp", """        code.LDR(X0, l_this);
        code.MOV(X1, Xstate);
        code.LDR(Xscratch0, l_addr);
        code.BLR(Xscratch0);
        code.BR(X0);
""", """        // HINOKI: the same value as A32JitState::GetLocationDescriptor, then FastIndex of it
        oaknut::Label l_slow, l_table;
        static_assert(offsetof(A32JitState, regs) + 16 * sizeof(u32) == offsetof(A32JitState, upper_location_descriptor));
        code.LDUR(X0, Xstate, offsetof(A32JitState, regs) + 15 * sizeof(u32));
        code.UBFX(X2, X0, 2, FastBits);
        code.UBFX(X3, X0, 16, FastBits);
        code.EOR(X2, X2, X3);
        code.LDR(X3, l_table);
        code.ADD(X2, X3, X2, LSL, 4);
        code.LDP(X4, X5, X2);
        code.CMP(X4, X0);
        code.B(NE, l_slow);
        code.BR(X5);
        code.l(l_slow);
        code.LDR(X0, l_this);
        code.MOV(X1, Xstate);
        code.MOV(X2, SP);
        code.LDR(Xscratch0, l_addr);
        code.BLR(Xscratch0);
        code.BR(X0);
""")
edit(DARM + "a32_address_space.cpp", """        code.l(l_addr);
        code.dx(mcl::bit_cast<u64>(Common::FptrCast(fn)));
    }

    prelude_info.return_from_run_code""", """        code.l(l_addr);
        code.dx(mcl::bit_cast<u64>(Common::FptrCast(fn)));
        code.l(l_table);
        code.dx(mcl::bit_cast<u64>(fast_table.get()));
    }

    prelude_info.return_from_run_code""")
edit(DARM + "a32_address_space.cpp", """    using namespace oaknut::util;

    UnprotectCodeMemory();

    prelude_info.read_memory_8 =""", """    using namespace oaknut::util;

    // HINOKI
    fast_table = std::make_unique<FastEntry[]>(size_t{1} << FastBits);
    std::fill_n(fast_table.get(), size_t{1} << FastBits, FastEntry{~u64{0}, nullptr});

    UnprotectCodeMemory();

    prelude_info.read_memory_8 =""")

# HINOKI: the recompiler's notes about its blocks. Per block they were a tree node for its address, a
# map and vectors for its jumps, a set per target and nodes of an interval map: many times the size of
# the game's code in small allocations, and about half the time to compile a block. Flat lists now.
def flat_notes(base, exec_ptr):
    back = base + "src/dynarmic/backend/"
    header, source = back + "block_range_information.h", back + "block_range_information.cpp"
    edit(header, "    boost::icl::interval_map<ProgramCounterType, std::set<IR::LocationDescriptor>> block_ranges;\n",
         """    // HINOKI: by 4 KiB page of the guest's code; a block across pages is in each of them
    struct Entry {
        ProgramCounterType first;
        ProgramCounterType last;
        u64 location;
    };
    static constexpr int PageBits = 12;
    tsl::robin_map<ProgramCounterType, std::vector<Entry>> pages;
""")
    edit(header, "#include <tsl/robin_set.h>\n", "#include <tsl/robin_map.h>\n#include <tsl/robin_set.h>\n")
    edit(header, "#include <set>\n", "#include <set>\n#include <vector>\n")
    edit(source, "    block_ranges.add(std::make_pair(range, std::set<IR::LocationDescriptor>{location}));\n",
         """    if (boost::icl::is_empty(range)) {
        return;
    }
    const ProgramCounterType first = boost::icl::first(range), last = boost::icl::last(range);
    for (ProgramCounterType page = first >> PageBits;; ++page) {
        pages[page].push_back({first, last, location.Value()});
        if (page == last >> PageBits) {
            break;
        }
    }
""")
    edit(source, "    block_ranges.clear();\n", "    pages.clear();\n")
    edit(source, """        auto pair = block_ranges.equal_range(invalidate_interval);
        for (auto it = pair.first; it != pair.second; ++it) {
            for (const auto& descriptor : it->second) {
                erase_locations.insert(descriptor);
            }
        }
    }
    // TODO: EFFICIENCY: Remove ranges that are to be erased.
""", """        if (boost::icl::is_empty(invalidate_interval)) {
            continue;
        }
        const ProgramCounterType first = boost::icl::first(invalidate_interval), last = boost::icl::last(invalidate_interval);
        const auto take = [&](std::vector<Entry>& list) {
            std::erase_if(list, [&](const Entry& entry) {
                if (entry.last < first || entry.first > last) {
                    return false;
                }
                erase_locations.insert(IR::LocationDescriptor{entry.location});
                return true;
            });
        };
        const ProgramCounterType first_page = first >> PageBits, last_page = last >> PageBits;
        if (last_page - first_page >= pages.size()) {
            for (auto it = pages.begin(); it != pages.end(); ++it) {
                take(it.value());
            }
        } else {
            for (ProgramCounterType page = first_page;; ++page) {
                if (const auto it = pages.find(page); it != pages.end()) {
                    take(it.value());
                }
                if (page == last_page) {
                    break;
                }
            }
        }
    }
""")
    header, source = back + "arm64/address_space.h", back + "arm64/address_space.cpp"
    edit(header, "    tsl::robin_map<IR::LocationDescriptor, tsl::robin_set<CodePtr>> block_references;\n",
         """    // HINOKI: every place that jumps to a block (made or not yet made): a list per target
    struct LinkSite {
        u32 place;  // offset in the code memory / 4, and the kind of jump in the top bit
        u32 next;
    };
    static constexpr u32 NoSite = ~u32{0};
    std::vector<LinkSite> link_sites;
    tsl::robin_map<IR::LocationDescriptor, u32> link_heads;
""")
    edit(header, "#pragma once\n", "#pragma once\n\n#include <vector>  // HINOKI\n")
    edit(source, "    block_references.clear();\n", "    link_sites.clear();\n    link_heads.clear();\n")
    edit(source, """    ASSERT(reverse_block_entries.insert({block_info.entry_point, block.Location()}).second);
    ASSERT(block_infos.insert({block_info.entry_point, block_info}).second);
""", """    // HINOKI: only a fault in the block asks for these
    if (!block_info.fastmem_patch_info.empty()) {
        ASSERT(reverse_block_entries.insert({block_info.entry_point, block.Location()}).second);
        EmittedBlockInfo kept = block_info;
        kept.relocations = {};
        kept.block_relocations = {};
        ASSERT(block_infos.insert({block_info.entry_point, std::move(kept)}).second);
    }
""")
    edit(source, "        block_references[target_descriptor].insert(block_info.entry_point);\n",
         f"""        // HINOKI
        u32 head = NoSite;
        if (const auto known = link_heads.find(target_descriptor); known != link_heads.end()) {{
            head = known->second;
        }}
        for (const auto& [ptr_offset, type] : list) {{
            const auto place = static_cast<u32>((block_info.entry_point + ptr_offset - reinterpret_cast<CodePtr>({exec_ptr})) / 4);
            link_sites.push_back({{place | (type == BlockRelocationType::Branch ? 0 : u32{{1}} << 31), head}});
            head = static_cast<u32>(link_sites.size() - 1);
        }}
        link_heads[target_descriptor] = head;
""")
    edit(source, """    for (auto code_ptr : block_references[target_descriptor]) {
        if (auto block_iter = block_infos.find(code_ptr); block_iter != block_infos.end()) {
            const EmittedBlockInfo& block_info = block_iter->second;

            if (auto relocation_iter = block_info.block_relocations.find(target_descriptor); relocation_iter != block_info.block_relocations.end()) {
                LinkBlockLinks(block_info.entry_point, target_ptr, relocation_iter->second);
            }

            mem.invalidate(reinterpret_cast<u32*>(block_info.entry_point), block_info.size);
        }
    }
""", f"""    const auto head = link_heads.find(target_descriptor);  // HINOKI
    if (head == link_heads.end()) {{
        return;
    }}
    std::vector<BlockRelocation> one(1);
    for (u32 index = head->second; index != NoSite; index = link_sites[index].next) {{
        const u32 place = link_sites[index].place;
        const bool address = (place >> 31) != 0;
        const auto site = reinterpret_cast<CodePtr>({exec_ptr}) + static_cast<size_t>(place & 0x7FFFFFFF) * 4;
        one[0] = {{0, address ? BlockRelocationType::MoveToScratch1 : BlockRelocationType::Branch}};
        LinkBlockLinks(site, target_ptr, one);
        mem.invalidate(reinterpret_cast<u32*>(site), address ? 8 : 4);
    }}
""")
    # A halt is noticed a moment later or earlier, it makes no difference: no need to order every jump
    # between blocks after all memory accesses before it. (The dispatcher still looks properly.)
    for bits in ["32", "64"]:
        edit(back + f"arm64/emit_arm64_a{bits}.cpp", "code.LDAR(Wscratch0, Xhalt);", "code.LDR(Wscratch0, Xhalt);", 2)


flat_notes("externals/dynarmic/", "mem.xptr()")

# HINOKI: float instructions that don't make the processor wait (the same as PS Vita's patch 0011)
sys.path.insert(0, str(here))
import quick_floats
quick_floats.apply(root / "externals/dynarmic")
print("  dynarmic: quick floats")

RFS = "src/core/file_sys/romfs_reader.cpp"
edit(RFS, """std::size_t DirectRomFSReader::ReadFile(std::size_t offset, std::size_t length, u8* buffer) {
""", """std::size_t DirectRomFSReader::ReadFile(std::size_t offset, std::size_t length, u8* buffer) {
    Common::FrameCost::Scope hinoki_cost{Common::FrameCost::Kind::FileRead}; // HINOKI
""")
edit(RFS, '#include "common/archives.h"\n', '#include "common/archives.h"\n#include "common/frame_cost.h" // HINOKI\n')
RCH = "src/video_core/rasterizer_cache/rasterizer_cache.h"
edit(RCH, """void RasterizerCache<T>::UploadSurface(Surface& surface, SurfaceInterval interval) {
""", """void RasterizerCache<T>::UploadSurface(Surface& surface, SurfaceInterval interval) {
    Common::FrameCost::Scope hinoki_cost{Common::FrameCost::Kind::TextureUpload}; // HINOKI
""")
edit(RCH, '#include "common/alignment.h"\n', '#include "common/alignment.h"\n#include "common/frame_cost.h" // HINOKI\n')
# The cache never let go of a texture the game still had in its memory: at a high resolution it grew
# until iOS closed the app. Everything is loaded again from the game's memory now, once it gets close.
edit(RCH, '#include "core/memory.h"\n', '#include "core/memory.h"\n#include "hinoki/low_memory.h" // HINOKI\n')
edit(RCH, """    RunGarbageCollector();

    const auto new_filter""", """    RunGarbageCollector();

    if (hinoki_rest != 0) { // HINOKI
        --hinoki_rest;
    } else if (++hinoki_frames % 30 == 0 && ::Hinoki::MemoryBelow(::Hinoki::LOW_MEMORY)) {
        LOG_WARNING(HW_GPU, "Memory is running out: letting go of the textures and loading them again");
        UnregisterAll();
        hinoki_rest = 900;
    }

    const auto new_filter""")
edit("src/video_core/rasterizer_cache/rasterizer_cache_base.h", "    static constexpr u64 RECYCLE_FRAMES = 9;\n",
     "    static constexpr u64 RECYCLE_FRAMES = 9;\n    u32 hinoki_frames = 0, hinoki_rest = 0; // HINOKI\n")

# HINOKI: extracted system titles do not include the console's account data.
# The ACT firmware process can throw F8A14D5F at startup in this environment.
# Let Service::Init install Azahar's ACT implementation instead for HOME only.
edit("src/core/hle/service/service.cpp", '#include "common/hacks/hack_manager.h"',
     '#include "common/hacks/hack_manager.h"\n#include "hinoki/home_menu.h" // HINOKI')
home_attempt = "static bool AttemptLLE(const ServiceModuleInfo& service_module, u64 loading_titleid) {"
edit("src/core/hle/service/service.cpp", home_attempt, home_attempt + """
    if (::Hinoki::UseHomeAccountService(loading_titleid, service_module.title_id)) {
        LOG_INFO(Service, "HINOKI: using the built-in ACT service for HOME Menu");
        return false;
    }""")

# HINOKI: HOME can enumerate library games as SD applications. Only serve
# icon/banner reads. Never remap AM content paths or SD writes to a ROM.
am_src = "src/core/hle/service/am/am.cpp"
ncch_src = "src/core/file_sys/archive_ncch.cpp"
apt_src = "src/core/hle/service/apt/applet_manager.cpp"
for source in (am_src, ncch_src, apt_src):
    edit(source, '#include "core/core.h"',
         '#include "core/core.h"\n#include "hinoki/home_catalog.h" // HINOKI')

scan_end = '    LOG_DEBUG(Service_AM, "Finished title scan for media_type={}", static_cast<int>(media_type));'
edit(am_src, scan_end, """    if (media_type == Service::FS::MediaType::SDMC) {
        ::Hinoki::home_catalog.Append(am_title_list[static_cast<u32>(media_type)]);
    }
""" + scan_end)
info_start = """    title_info_out.reserve(title_id_list.size());
    for (u32 i = 0; i < title_id_list.size(); i++) {"""
edit(am_src, info_start, info_start + """
        if (media_type == Service::FS::MediaType::SDMC) {
            if (auto item = ::Hinoki::home_catalog.Find(title_id_list[i]); item && !item->installed) {
                TitleInfo info{};
                info.tid = title_id_list[i];
                info.type = 0x40;
                title_info_out.push_back(info);
                continue;
            }
        }""")

read_path = "    std::memcpy(&openfile_path, binary.data(), sizeof(NCCHFilePath));"
edit(ncch_src, read_path, read_path + """
    if (media_type == Service::FS::MediaType::SDMC && openfile_path.content_index == 0 &&
        (openfile_path.filepath_type == NCCHFilePathType::ExeFS ||
         openfile_path.filepath_type == NCCHFilePathType::Code)) {
        if (auto item = ::Hinoki::home_catalog.Find(title_id); item && !item->installed) {
            const auto name = openfile_path.exefs_filepath.data();
            const bool icon = std::memcmp(name, "icon", 4) == 0;
            const bool logo = std::memcmp(name, "logo", 4) == 0; // the splash while a game starts
            if (!icon && !logo && std::memcmp(name, "banner", 6) != 0)
                return ResultNotFound;
            std::vector<u8> bytes;
            if (!item->file.empty()) {
                if (auto loader = Loader::GetLoader(item->file)) {
                    auto status = icon   ? loader->ReadIcon(bytes, true)
                                  : logo ? loader->ReadLogo(bytes)
                                         : loader->ReadBanner(bytes);
                    if (status != Loader::ResultStatus::Success)
                        bytes.clear();
                }
            }
            if (icon) {
                Loader::SMDH data{};
                if (Loader::IsValidSMDH(bytes) && bytes.size() >= sizeof(data)) {
                    std::memcpy(&data, bytes.data(), sizeof(data));
                } else {
                    // Homebrew and Artic Base may have no embedded icon.
                    std::memcpy(&data.magic, "SMDH", 4);
                    data.small_icon.fill(0x39);
                    data.large_icon.fill(0x39);
                    data.region_lockout = 0x7FFFFFFF;
                    const auto label = Common::UTF8ToUTF16(item->name);
                    for (auto& lang : data.titles) {
                        std::copy_n(label.begin(), std::min(label.size(), lang.short_title.size()-1),
                                    lang.short_title.begin());
                        std::copy_n(label.begin(), std::min(label.size(), lang.long_title.size()-1),
                                    lang.long_title.begin());
                    }
                }
                data.flags.raw = static_cast<u32>(data.flags.raw) | 1u;
                if (Settings::values.apply_region_free_patch)
                    data.region_lockout = 0x7FFFFFFF;
                bytes.resize(sizeof(data));
                std::memcpy(bytes.data(), &data, sizeof(data));
            }
            if (bytes.empty())
                return ResultNotFound;
            std::unique_ptr<FileBackend> art = std::make_unique<NCCHFile>(
                std::move(bytes), std::make_unique<ExeFSDelayGenerator>());
            return art;
        }
    }""")

# Let Hinoki resolve the library ID and boot a fresh session with that
# game's own settings, save location and model after HOME has exited. HOME asks for the game to be
# prepared but held (paused), shows the 3DS's own splash, and wakes it when that is over: it keeps
# running until then (the emulation loop asks HomeCatalog::LaunchDue).
prepare = "    title_id = ConvertTitleID(system, title_id);"
edit(apt_src, prepare, prepare + """
    if (media_type == FS::MediaType::SDMC && ::Hinoki::home_catalog.Find(title_id)) {
        next_app_mediatype = media_type;
        app_start_parameters.emplace();
        app_start_parameters->next_title_id = title_id;
        app_start_parameters->next_media_type = media_type;
        capture_info.reset();
        app_jump_parameters.Invalidate();
        return ResultSuccess;
    }""")
start = """    active_slot = AppletSlot::Application;

    // Launch the title directly."""
edit(apt_src, start, """    if (app_start_parameters && app_start_parameters->next_media_type == FS::MediaType::SDMC &&
        ::Hinoki::home_catalog.Select(app_start_parameters->next_title_id)) {
        app_start_parameters.reset();
        if (!paused) {
            ::Hinoki::home_catalog.Wake();
        }
        return ResultSuccess;
    }

""" + start)
wakeup = """    // Send a Wakeup signal via the apt parameter to the application once it registers itself.
"""
edit(apt_src, wakeup, """    if (::Hinoki::home_catalog.Wake()) { // HINOKI: the splash is over, the game can start
        return ResultSuccess;
    }

""" + wakeup)

# HINOKI: the HOME Menu on Vulkan: check its textures' memory (hinoki/home_textures.h) at the one
# place all draws pass. On Metal the menu is drawn from memory by the reference rasterizer (2r).
edit(PC, """// HINOKI: parallel CPU vertex shading
""", """// HINOKI: parallel CPU vertex shading
#include "hinoki/home_textures.h"
""")
edit(PC, """    // Attempt to use hardware vertex shaders if possible.
""", """    hinoki_drawn.store(true, std::memory_order_relaxed); // HINOKI

    // HINOKI: the HOME Menu's textures are checked
    if (::Hinoki::home_textures.armed.load(std::memory_order_relaxed)) [[unlikely]] {
        ::Hinoki::home_textures.Check(regs.internal, memory, *rasterizer);
    }

    // Attempt to use hardware vertex shaders if possible.
""")

# ---- 2q. from Azahar after the pinned 2127.1 ----
# The last physical region looked up was kept in a plain struct that several threads read and wrote
# at once (Hinoki shades vertices on worker threads): a torn copy pairs one region's memory with
# another's range (Azahar 1aa7f85, #2802, keeps it in a 16 byte atomic). Nothing needs to be shared:
# the two regions nearly every lookup is in are compared directly.
MEM = "src/core/memory.cpp"
MEMH = "src/core/memory.h"
edit(MEMH, "    PhysMemRegionInfo phys_mem_region_info_cache{};\n", "")
edit(MEM, """    if (address >= phys_mem_region_info_cache.region_start &&
        address < phys_mem_region_info_cache.region_end) {
        return phys_mem_region_info_cache;
    }
""", """    // HINOKI: no cache for the threads to share
    if (address >= FCRAM_PADDR && address < FCRAM_PADDR + FCRAM_N3DS_SIZE) [[likely]] {
        return {&impl->fcram_mem, FCRAM_PADDR, FCRAM_N3DS_SIZE};
    }
    if (address >= VRAM_PADDR && address < VRAM_PADDR + VRAM_SIZE) {
        return {&impl->vram_mem, VRAM_PADDR, VRAM_SIZE};
    }
""")
edit(MEM, """        phys_mem_region_info_cache = PhysMemRegionInfo();
        return phys_mem_region_info_cache;
""", """        return PhysMemRegionInfo(); // HINOKI
""")
for region in ("vram_mem", "dsp_mem", "fcram_mem", "n3ds_extra_ram_mem"):
    edit(MEM, f"        phys_mem_region_info_cache = {{&impl->{region}, area->first, area->second}};\n        break;",
         f"        return {{&impl->{region}, area->first, area->second}}; // HINOKI")
edit(MEM, """        UNREACHABLE();
    }

    return phys_mem_region_info_cache;
}
""", """        UNREACHABLE();
    }

    return {}; // HINOKI
}
""")

# Every slice of every core set its process and page table again, copying shared pointers and saving
# and loading the whole CPU context into the same JIT. (Azahar 27a51b7, #3013)
KER = "src/core/hle/kernel/kernel.cpp"
KERH = "src/core/hle/kernel/kernel.h"
edit(ARM, "    current_page_table = page_table;\n    ThreadContext ctx{};\n", """    // HINOKI: nothing to do for the page table that is active already
    if (jit && page_table == current_page_table) {
        return;
    }
    current_page_table = page_table;
    ThreadContext ctx{};
""")
for path in (KER, KERH):
    scope = "KernelSystem::" if path == KER else ""
    end = " {" if path == KER else ";"
    for name, args, old, new in (
            ("SetCurrentProcess", "process)", "std::shared_ptr<Process>", "const std::shared_ptr<Process>&"),
            ("SetCurrentProcessForCPU", "process, u32 core_id)", "std::shared_ptr<Process>", "const std::shared_ptr<Process>&"),
            ("SetCurrentMemoryPageTable", "page_table)", "std::shared_ptr<Memory::PageTable>",
             "const std::shared_ptr<Memory::PageTable>&")):
        edit(path, f"void {scope}{name}({old} {args}{end}", f"void {scope}{name}({new} {args}{end}")
edit(KER, "    current_process = process;\n    SetCurrentMemoryPageTable(process->vm_manager.page_table);\n}\n\nvoid KernelSystem::SetCurrentProcessForCPU",
     "    if (current_process != process) { // HINOKI\n        current_process = process;\n    }\n    SetCurrentMemoryPageTable(process->vm_manager.page_table);\n}\n\nvoid KernelSystem::SetCurrentProcessForCPU")
edit(KER, """    if (current_process) {
        stored_processes[current_cpu->GetID()] = current_process;
    }
""", """    if (current_process && stored_processes[current_cpu->GetID()] != current_process) { // HINOKI
        stored_processes[current_cpu->GetID()] = current_process;
    }
""")
edit(KER, """    if (stored_processes[current_cpu->GetID()]) {
        SetCurrentProcess(stored_processes[current_cpu->GetID()]);
    }
""", """    if (const auto& process = stored_processes[current_cpu->GetID()]) { // HINOKI
        SetCurrentProcess(process);
    }
""")
edit(MEMH, "    void SetCurrentPageTable(std::shared_ptr<PageTable> page_table);",
     "    void SetCurrentPageTable(const std::shared_ptr<PageTable>& page_table);")
edit(MEM, """void MemorySystem::SetCurrentPageTable(std::shared_ptr<PageTable> page_table) {
    impl->current_page_table = page_table;
}
""", """void MemorySystem::SetCurrentPageTable(const std::shared_ptr<PageTable>& page_table) {
    if (impl->current_page_table != page_table) { // HINOKI
        impl->current_page_table = page_table;
    }
}
""")

# ---- 2r. the reference (software) rasterizer, for the HOME Menu on Metal ----
# The menu came out with wrong pictures in every shape through the surface cache, whatever the
# vertex path and the LCD path, while the same draws replayed through this rasterizer are right. It
# reads and writes the 3DS's memory itself, so nothing can be stale (renderer_metal.mm picks it).
# These edits only make it faster: the output is the same to the last bit. Nearly everything goes
# through hinoki/home_raster.h; the edits to the reference itself are for what that does not take.
SW = "src/video_core/renderer_software/sw_rasterizer.cpp"
SWH = "src/video_core/renderer_software/sw_rasterizer.h"
edit(SWH, """    void DrawTriangles() override {}
""", """    void DrawTriangles() override; // HINOKI
    void FinishCommandList() override; // HINOKI
""")
edit(SWH, """class RasterizerSoftware : public""", """class RasterizerSoftware final : public""")
edit(SWH, """    Framebuffer fb;
};
""", """    Framebuffer fb;
    std::unique_ptr<::Hinoki::HomeRaster> home; // HINOKI
};
""")
edit(SWH, """namespace SwRenderer {
""", """namespace Hinoki { // HINOKI
class HomeRaster;
}

namespace SwRenderer {
""")
edit(SWH, """    explicit RasterizerSoftware(Memory::MemorySystem& memory, Pica::PicaCore& pica);
""", """    explicit RasterizerSoftware(Memory::MemorySystem& memory, Pica::PicaCore& pica);
    ~RasterizerSoftware() override; // HINOKI
""")
edit(SWH, "#include <span>\n", "#include <memory>\n#include <span>\n")
edit("src/video_core/rasterizer_interface.h", """    /// Notify rasterizer that all caches should be flushed to 3DS memory
""", """    /// HINOKI: a whole command list was handed over (the software rasterizer draws it now)
    virtual void FinishCommandList() {}

    /// Notify rasterizer that all caches should be flushed to 3DS memory
""")
edit(SW, """      sw_workers{num_sw_threads, "SwRenderer workers"}, fb{memory, regs.framebuffer} {}
""", """      sw_workers{num_sw_threads, "SwRenderer workers"}, fb{memory, regs.framebuffer},
      home{std::make_unique<::Hinoki::HomeRaster>(memory, pica)} {}

// HINOKI
RasterizerSoftware::~RasterizerSoftware() = default;

void RasterizerSoftware::DrawTriangles() {
    home->NextDraw();
}

void RasterizerSoftware::FinishCommandList() {
    home->Finish();
}
""")
edit(SW, """    for (const ClippingEdge& edge : clipping_edges) {
        clip(edge);
        if (output_list->size() < 3) {
            return;
        }
    }
""", """    // HINOKI: a triangle that is inside altogether comes out of the clipping as it went in
    const bool hinoki_inside =
        std::all_of(clipping_edges.begin(), clipping_edges.end(), [&](const ClippingEdge& edge) {
            return edge.IsInside(buffer_a[0]) && edge.IsInside(buffer_a[1]) &&
                   edge.IsInside(buffer_a[2]);
        });
    for (const ClippingEdge& edge : clipping_edges) {
        if (hinoki_inside) {
            break;
        }
        clip(edge);
        if (output_list->size() < 3) {
            return;
        }
    }
""")
edit(SW, """    const auto w_inverse = Common::MakeVec(v0.pos.w, v1.pos.w, v2.pos.w);
""", """    // HINOKI: the fast path takes nearly everything
    if (home->Add(v0, v1, v2,
                  std::array{vtxpos[0].xy(), vtxpos[1].xy(), vtxpos[2].xy()},
                  {bias0, bias1, bias2}, min_x, min_y, max_x, max_y)) {
        return;
    }

    const auto w_inverse = Common::MakeVec(v0.pos.w, v1.pos.w, v2.pos.w);
""")
edit(SW, '#include "common/quaternion.h"\n', '#include "common/quaternion.h"\n#include "hinoki/home_raster.h" // HINOKI\n')
# the end of a command list
edit("src/video_core/pica/pica_core.cpp", """                WriteInternalRegSequential(header.cmd_id + 1, extra, count, header.parameter_mask,
                                           stop_requested);
            }
        }
    }
}
""", """                WriteInternalRegSequential(header.cmd_id + 1, extra, count, header.parameter_mask,
                                           stop_requested);
            }
        }
    }
    rasterizer->FinishCommandList(); // HINOKI
}
""")
edit(SW, '#include "common/microprofile.h"\n', '''#include "common/microprofile.h"
#ifdef __APPLE__ // HINOKI
#include <pthread.h>
#endif
''')
edit(SW, """    // Enter rasterization loop, starting at the center of the topleft bounding box corner.
    // TODO: Not sure if looping through x first might be faster
    for (u16 y = min_y + 8; y < max_y; y += 0x10) {
        const auto process_scanline = [&, y] {
""", """    // HINOKI: attributes nothing reads are not interpolated
    const auto& hinoki_units = regs.texturing.main_config;
    const bool hinoki_more_uv = !regs.lighting.disable || hinoki_units.texture1_enable ||
                                hinoki_units.texture2_enable || hinoki_units.texture3_enable;

    // HINOKI: the lines are shared out in a few bands, and small triangles stay on this thread. A
    // queue entry and a wake-up for every line cost more than drawing it.
    {
        const auto process_scanline = [&](u16 y) {
""")
edit(SW, """                uv[1].u() = get_interpolated_attribute(v0.tc1.u(), v1.tc1.u(), v2.tc1.u());
                uv[1].v() = get_interpolated_attribute(v0.tc1.v(), v1.tc1.v(), v2.tc1.v());
                uv[2].u() = get_interpolated_attribute(v0.tc2.u(), v1.tc2.u(), v2.tc2.u());
                uv[2].v() = get_interpolated_attribute(v0.tc2.v(), v1.tc2.v(), v2.tc2.v());
""", """                if (hinoki_more_uv) { // HINOKI
                    uv[1].u() = get_interpolated_attribute(v0.tc1.u(), v1.tc1.u(), v2.tc1.u());
                    uv[1].v() = get_interpolated_attribute(v0.tc1.v(), v1.tc1.v(), v2.tc1.v());
                    uv[2].u() = get_interpolated_attribute(v0.tc2.u(), v1.tc2.u(), v2.tc2.u());
                    uv[2].v() = get_interpolated_attribute(v0.tc2.v(), v1.tc2.v(), v2.tc2.v());
                }
""")
edit(SW, """        sw_workers.QueueWork(std::move(process_scanline));
    }
    sw_workers.WaitForRequests();
}
""", """        // HINOKI
        const u32 first = min_y + 8u;
        const u32 lines = max_y > first ? (max_y - first + 15u) / 16u : 0u;
        const u32 columns = max_x > min_x ? static_cast<u32>(max_x - min_x) / 16u : 0u;
        const auto band = [&process_scanline, first](u32 from, u32 to) {
            for (u32 line = from; line < to; ++line) {
                process_scanline(static_cast<u16>(first + line * 16u));
            }
        };
        const u32 bands = lines * columns < 1536u
                              ? 1u
                              : std::min({static_cast<u32>(num_sw_threads), lines, 6u});
        for (u32 i = 1; i < bands; ++i) {
            const u32 from = lines * i / bands;
            const u32 to = lines * (i + 1) / bands;
            sw_workers.QueueWork([&band, from, to] {
#ifdef __APPLE__
                // The emulation thread waits for this: not on the slow cores
                static thread_local const int qos =
                    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
                static_cast<void>(qos);
#endif
                band(from, to);
            });
        }
        band(0, lines / std::max(bands, 1u));
        if (bands > 1) {
            sw_workers.WaitForRequests();
        }
    }
}
""")
edit(SW, """    const auto dest = fb.GetPixel(x >> 4, y >> 4);
    Common::Vec4<u8> blend_output = combiner_output;

    const auto& output_merger = regs.framebuffer.output_merger;
""", """    const auto dest = fb.GetPixel(x >> 4, y >> 4);
    Common::Vec4<u8> blend_output = combiner_output;

    const auto& output_merger = regs.framebuffer.output_merger;
    // HINOKI: ordinary transparency where the pixel is fully clear changes nothing
    if (output_merger.alphablend_enable && combiner_output.a() == 0) {
        const auto& blend = output_merger.alpha_blending;
        using Factor = FramebufferRegs::BlendFactor;
        using Equation = FramebufferRegs::BlendEquation;
        if (blend.factor_source_rgb == Factor::SourceAlpha &&
            blend.factor_source_a == Factor::SourceAlpha &&
            blend.factor_dest_rgb == Factor::OneMinusSourceAlpha &&
            blend.factor_dest_a == Factor::OneMinusSourceAlpha &&
            blend.blend_equation_rgb == Equation::Add && blend.blend_equation_a == Equation::Add) {
            return dest;
        }
    }
""")
edit(SW, """        const auto& tev_stage = tev_stages[tev_stage_index];
        using Source = TexturingRegs::TevStageConfig::Source;
""", """        const auto& tev_stage = tev_stages[tev_stage_index];
        using Source = TexturingRegs::TevStageConfig::Source;

        // HINOKI: a stage that hands on the previous color as it is (most unused ones)
        if (tev_stage_index != 0 && (tev_stage.sources_raw & 0x000F000Fu) == 0x000F000Fu &&
            (tev_stage.modifiers_raw & 0x0000700Fu) == 0 && tev_stage.ops_raw == 0 &&
            (tev_stage.scales_raw & 0x00030003u) == 0) {
            combiner_buffer = next_combiner_buffer;
            const auto& input = regs.texturing.tev_combiner_buffer_input;
            if (input.TevStageUpdatesCombinerBufferColor(tev_stage_index)) {
                next_combiner_buffer.r() = combiner_output.r();
                next_combiner_buffer.g() = combiner_output.g();
                next_combiner_buffer.b() = combiner_output.b();
            }
            if (input.TevStageUpdatesCombinerBufferAlpha(tev_stage_index)) {
                next_combiner_buffer.a() = combiner_output.a();
            }
            continue;
        }
""")
edit(SW, """    const bool hinoki_more_uv =""", """    // HINOKI: one color for the whole triangle (2D menus) is worked out once
    const bool hinoki_flat = v0.pos.w == v1.pos.w && v0.pos.w == v2.pos.w &&
                             v0.color == v1.color && v0.color == v2.color;
    Common::Vec4<u8> hinoki_color{};
    if (hinoki_flat) {
        for (u32 i = 0; i < 4; ++i) {
            hinoki_color[i] =
                static_cast<u8>(round((v0.color[i] / v0.pos.w).ToFloat32() * 255));
        }
    }
    const bool hinoki_more_uv =""")
edit(SW, """                const Common::Vec4<u8> primary_color{
""", """                const Common::Vec4<u8> primary_color = hinoki_flat ? hinoki_color : Common::Vec4<u8>{
""")
# Showing the picture: the menu's three copies per frame (tiled RGBA8 to a plain LCD) went through
# the general code, which decides everything again for every pixel
edit("src/video_core/renderer_software/sw_blitter.cpp", """    for (u32 y = 0; y < output_height; ++y) {
        for (u32 x = 0; x < output_width; ++x) {
            Common::Vec4<u8> src_color;
""", """    // HINOKI: tiled RGBA8 to linear RGB8 or RGBA8, without scaling
    if (!config.input_linear && !config.dont_swizzle && config.scaling == config.NoScale &&
        config.input_format == Pica::PixelFormat::RGBA8 && output_width <= config.input_width &&
        (config.output_format == Pica::PixelFormat::RGB8 ||
         config.output_format == Pica::PixelFormat::RGBA8)) {
        const bool rgb = config.output_format == Pica::PixelFormat::RGB8;
        for (u32 y = 0; y < output_height; ++y) {
            const u32 out_y = config.flip_vertically ? output_height - y - 1 : y;
            const u8* line = src_pointer + (y & ~7u) * config.input_width * 4;
            u8* out = dst_pointer + out_y * output_width * (rgb ? 3 : 4);
            for (u32 x = 0; x < output_width; ++x) {
                const u8* in = line + VideoCore::GetMortonOffset(x, y, 4);
                if (rgb) { // A B G R in memory, B G R out
                    out[0] = in[1];
                    out[1] = in[2];
                    out[2] = in[3];
                    out += 3;
                } else {
                    std::memcpy(out, in, 4);
                    out += 4;
                }
            }
        }
        return;
    }

    for (u32 y = 0; y < output_height; ++y) {
        for (u32 x = 0; x < output_width; ++x) {
            Common::Vec4<u8> src_color;
""")
