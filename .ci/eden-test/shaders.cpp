// New shaders on several threads: all in one pipeline cache, as before, and as hk_shader_lanes.h does it.
// Also whether MoltenVK really only looks when it is told not to compile, and whether a merge makes a shader known.
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <mutex>
#include <shared_mutex>
#include <string>
#include <thread>
#include <vector>
#include <dlfcn.h>
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
static VkInstance instance; static PFN_vkGetInstanceProcAddr get;
#define F(n) static PFN_##n n
F(vkCreateInstance); F(vkEnumeratePhysicalDevices); F(vkCreateDevice); F(vkCreateShaderModule); F(vkCreatePipelineLayout); F(vkCreateDescriptorSetLayout);
F(vkCreatePipelineCache); F(vkDestroyPipelineCache); F(vkMergePipelineCaches); F(vkCreateComputePipelines); F(vkDestroyPipeline);
static VkDevice device; static VkPipelineLayout layout;
static std::vector<VkShaderModule> Load(int first, int count) {
    std::vector<VkShaderModule> out;
    for (int k = first; k < first + count; k++) {
        std::ifstream file("spv/" + std::to_string(k) + ".spv", std::ios::binary); std::vector<char> code((std::istreambuf_iterator<char>(file)), {});
        VkShaderModuleCreateInfo ci{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, nullptr, 0, code.size(), (const uint32_t*)code.data()}; VkShaderModule m{};
        if (code.empty() || vkCreateShaderModule(device, &ci, nullptr, &m)) { printf("no shader %d\n", k); exit(1); } out.push_back(m);
    }
    return out;
}
static VkPipelineCache Cache() { VkPipelineCacheCreateInfo ci{VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO}; VkPipelineCache c{}; if (vkCreatePipelineCache(device, &ci, nullptr, &c)) exit(2); return c; }
static VkResult Make(VkPipelineCache cache, VkShaderModule m, VkPipelineCreateFlags flags, VkPipeline& p) {
    VkComputePipelineCreateInfo ci{VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO}; ci.flags = flags; ci.layout = layout; ci.basePipelineIndex = -1;
    ci.stage = {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, nullptr, 0, VK_SHADER_STAGE_COMPUTE_BIT, m, "main", nullptr}; p = VK_NULL_HANDLE;
    return vkCreateComputePipelines(device, cache, 1, &ci, nullptr, &p);
}
template <class T> static double All(const std::vector<VkShaderModule>& modules, unsigned threads, T work) {
    std::atomic<size_t> next{0}; std::vector<std::thread> t; const auto since = std::chrono::steady_clock::now();
    for (unsigned k = 0; k < threads; k++) t.emplace_back([&] { for (size_t i; (i = next++) < modules.size();) work(modules[i]); });
    for (auto& x : t) x.join(); return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - since).count();
}
int main(int argc, char** argv) {
    const int count = argc > 1 ? atoi(argv[1]) : 48;
    void* h = dlopen("./libMoltenVK.dylib", RTLD_NOW); get = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr"); if (!get) return 1;
#define G(n) n = (PFN_##n)get(instance, #n)
    G(vkCreateInstance); VkApplicationInfo app{VK_STRUCTURE_TYPE_APPLICATION_INFO}; app.apiVersion = VK_API_VERSION_1_3; VkInstanceCreateInfo ic{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO}; ic.pApplicationInfo = &app; if (vkCreateInstance(&ic, nullptr, &instance)) return 1;
    G(vkEnumeratePhysicalDevices); G(vkCreateDevice); G(vkCreateShaderModule); G(vkCreatePipelineLayout); G(vkCreateDescriptorSetLayout); G(vkCreatePipelineCache); G(vkDestroyPipelineCache); G(vkMergePipelineCaches); G(vkCreateComputePipelines); G(vkDestroyPipeline);
    uint32_t n = 1; VkPhysicalDevice p; vkEnumeratePhysicalDevices(instance, &n, &p); float one = 1; VkDeviceQueueCreateInfo q{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, nullptr, 0, 0, 1, &one};
    VkPhysicalDevicePipelineCreationCacheControlFeatures f{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PIPELINE_CREATION_CACHE_CONTROL_FEATURES, nullptr, VK_TRUE}; VkDeviceCreateInfo dc{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f}; dc.queueCreateInfoCount = 1; dc.pQueueCreateInfos = &q;
    if (vkCreateDevice(p, &dc, nullptr, &device)) return 1;
    VkDescriptorSetLayoutBinding b{0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr}; VkDescriptorSetLayoutCreateInfo sl{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, nullptr, 0, 1, &b}; VkDescriptorSetLayout set; vkCreateDescriptorSetLayout(device, &sl, nullptr, &set);
    VkPipelineLayoutCreateInfo pl{VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, nullptr, 0, 1, &set, 0, nullptr}; vkCreatePipelineLayout(device, &pl, nullptr, &layout);
    const auto a = Load(0, count), c = Load(count, count); std::atomic<int> bad{0}, known{0}, missed{0};
    const VkPipelineCache old = Cache(), shared = Cache();
    const double before = All(a, 4, [&](VkShaderModule m) { VkPipeline x; bad += Make(old, m, 0, x) != VK_SUCCESS; });
    std::shared_mutex use; std::mutex list; std::vector<VkPipelineCache> fresh;
    const auto add = [&](bool wait) { std::unique_lock l{use, std::defer_lock}; if (wait) l.lock(); else if (!l.try_lock()) return; std::vector<VkPipelineCache> made; { std::scoped_lock s{list}; made.swap(fresh); } if (made.empty()) return; bad += vkMergePipelineCaches(device, shared, (uint32_t)made.size(), made.data()) != VK_SUCCESS; for (auto x : made) vkDestroyPipelineCache(device, x, nullptr); };
    const auto lanes = [&](VkShaderModule m) {
        VkPipeline x; { std::shared_lock l{use}; const VkResult r = Make(shared, m, VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT, x); if (r == VK_SUCCESS && x) { known++; return; } if (r != VK_PIPELINE_COMPILE_REQUIRED) { printf("looking gave %d\n", r); bad++; } missed++; }
        const VkPipelineCache own = Cache(); bad += Make(own, m, 0, x) != VK_SUCCESS; { std::scoped_lock s{list}; fresh.push_back(own); } add(false); };
    const double after = All(c, 4, lanes); add(true); const int first_missed = missed, first_known = known; known = missed = 0;
    const double again = All(c, 4, lanes);
    const bool ok = !bad && first_missed == count && first_known == 0 && known == count && missed == 0;
    { // how it grows with threads (each time with shaders nobody has seen)
        int from = 2 * count; for (const unsigned threads : {1u, 2u, 4u, 8u}) { const auto more = Load(from, count); from += count;
            const double t = All(more, threads, [&](VkShaderModule m) { VkPipeline x; const VkPipelineCache own = Cache(); bad += Make(own, m, 0, x) != VK_SUCCESS; }); printf("%u threads, caches of their own: %.1f ms for each\n", threads, t / count); } }
    printf("%u processors\n", std::thread::hardware_concurrency());
    printf("%d new shaders on 4 threads: one cache %.0f ms, caches of their own %.0f ms (%.1f times as fast); then all known: %d of %d in %.0f ms: %s\n", count, before, after, before / after, known.load(), count, again, ok ? "ok" : "BAD");
    return ok ? 0 : 1;
}
