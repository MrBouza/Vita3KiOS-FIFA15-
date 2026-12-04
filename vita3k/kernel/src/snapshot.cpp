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

// Save states: the kernel's part. Threads are saved where they stand still (held before their guest
// code, or blocked in a kernel call they make again when restored, the way RPCS3 restarts its system
// calls), the objects with what they hold, and the modules with their export tables.

#include <kernel/state.h>

#include <cpu/functions.h>
#include <mem/state.h>
#include <rtc/rtc.h>
#include <util/log.h>
#include <util/state_stream.h>

#include <algorithm>

namespace {

constexpr uint32_t KERNEL_SNAPSHOT_VERSION = 1;

// A host pointer into guest memory, saved as a guest address
Address guest_address_of(const MemState &mem, const void *host) {
    return static_cast<Address>(static_cast<const uint8_t *>(host) - mem.memory.get());
}

bool is_cond_wait(const WaitTarget &wait) {
    return wait.type == SCE_KERNEL_WAITTYPE_COND_SIGNAL || wait.type == SCE_KERNEL_WAITTYPE_LW_COND_SIGNAL
        || wait.type == SCE_KERNEL_WAITTYPE_COND_MUTEX || wait.type == SCE_KERNEL_WAITTYPE_LW_COND_LW_MUTEX;
}

} // namespace

void KernelState::set_snapshot_hold(bool hold, bool freeze) {
    const std::lock_guard<std::mutex> lock(mutex);
    snapshot_hold_all = hold;
    snapshot_freeze_all = freeze;
    for (auto &[_, thread] : threads)
        thread->set_snapshot_hold(hold, freeze);
}

bool KernelState::snapshot_ready(std::string &why) {
    std::vector<ThreadStatePtr> list;
    {
        const std::lock_guard<std::mutex> lock(mutex);
        for (const auto &[_, thread] : threads)
            list.push_back(thread);
    }
    for (const ThreadStatePtr &thread : list) {
        const ThreadState::SnapshotPoint point = thread->snapshot_point();
        if (!point.settled) {
            why = fmt::format("thread {} (#{}) is busy (status {})", thread->name, thread->id, static_cast<uint32_t>(point.status));
            return false;
        }
    }
    for (const auto &object : objects.all()) {
        const auto *sync = dynamic_cast<const SyncPrimitive *>(object.get());
        if (sync && !sync->snapshot_clean()) {
            why = fmt::format("{} (#{}) is in the middle of a transfer", sync->name, object->uid);
            return false;
        }
    }
    return true;
}

std::map<SceUID, uint64_t> KernelState::snapshot_wakes() {
    std::map<SceUID, uint64_t> wakes;
    const std::lock_guard<std::mutex> lock(mutex);
    for (const auto &[id, thread] : threads)
        wakes[id] = thread->snapshot_point().wakes;
    return wakes;
}

void KernelState::save_snapshot(state::Writer &out, MemState &mem) {
    const size_t section = out.begin_section(state::tag("KERN"), KERNEL_SNAPSHOT_VERSION);

    out.i32(next_uid.load());
    // The process clock goes on from where it was
    out.u64(rtc_get_ticks(base_tick.tick) - start_tick);
    out.u32(tls_address.address());
    out.u32(tls_psize);
    out.u32(tls_msize);
    out.u32(thread_event_start.address());
    out.u32(thread_event_start_arg);
    out.u32(thread_event_end.address());
    out.u32(thread_event_end_arg);
    out.u32(process_param.address());
    out.u32(client_vtable.address());
    out.u32(shellsvc_client.address());
    out.u32(libc_dso_handle_main.address());
    out.u32(halt_instruction.get());
    for (const auto &handler : exception_handlers)
        out.u32(handler.load());

    out.u32(static_cast<uint32_t>(codec_blocks.size()));
    for (const auto &[uid, block] : codec_blocks) {
        out.i32(uid);
        out.u32(block.size);
        out.i32(block.vaddr);
    }

    // Modules
    {
        const std::lock_guard<std::mutex> lock(mutex);
        out.u32(static_cast<uint32_t>(loaded_modules.size()));
        for (const auto &[uid, module] : loaded_modules) {
            out.i32(uid);
            out.pod(module->info);
            out.u32(module->info_segment_address.address());
            out.u32(module->info_offset);
        }
        out.u32(static_cast<uint32_t>(loaded_sysmodules.size()));
        for (const auto &[id, uids] : loaded_sysmodules) {
            out.u32(static_cast<uint32_t>(id));
            out.pods(std::vector<SceUID>(uids.begin(), uids.end()));
        }
        out.u32(static_cast<uint32_t>(loaded_internal_sysmodules.size()));
        for (const auto id : loaded_internal_sysmodules)
            out.u32(static_cast<uint32_t>(id));
    }
    {
        const std::lock_guard<std::mutex> lock(export_nids_mutex);
        out.u32(static_cast<uint32_t>(export_nids.size()));
        for (const auto &[nid, address] : export_nids) {
            out.u32(nid);
            out.u32(address);
        }
        out.u32(static_cast<uint32_t>(export_nids_by_lib.size()));
        for (const auto &[key, address] : export_nids_by_lib) {
            out.u64(key);
            out.u32(address);
        }
        out.u32(static_cast<uint32_t>(export_nid_owners.size()));
        for (const auto &[nid, owner] : export_nid_owners) {
            out.u32(nid);
            out.u32(owner);
        }
        out.u32(static_cast<uint32_t>(func_binding_infos.size()));
        for (const auto &[nid, info] : func_binding_infos) {
            out.u32(nid);
            out.u32(info.entry_address);
            out.u32(info.library_nid);
        }
        out.u32(static_cast<uint32_t>(var_binding_infos.size()));
        for (const auto &[nid, info] : var_binding_infos) {
            out.u32(nid);
            out.u32(guest_address_of(mem, info.entries));
            out.u32(info.size);
            out.u32(info.module_nid);
        }
        out.u32(static_cast<uint32_t>(module_uid_by_nid.size()));
        for (const auto &[nid, uid] : module_uid_by_nid) {
            out.u32(nid);
            out.u32(uid);
        }
    }

    // Threads
    std::vector<ThreadStatePtr> list;
    {
        const std::lock_guard<std::mutex> lock(mutex);
        for (const auto &[_, thread] : threads) {
            // A deleted thread is only waiting for its host thread to end
            if (thread->get_status() != ThreadStatus::deleted)
                list.push_back(thread);
        }
    }
    out.u32(static_cast<uint32_t>(list.size()));
    for (const ThreadStatePtr &thread : list)
        thread->save_snapshot(out);

    // Objects, in UID order: what each is made with, then what it holds
    const auto all = objects.all();
    out.u32(static_cast<uint32_t>(all.size()));
    for (const auto &object : all) {
        out.i32(object->uid);
        const UidClass uid_class = object->get_uid_class();
        out.u32(static_cast<uint32_t>(uid_class));
        if (uid_class == UidClass::callback) {
            const auto &cb = static_cast<const Callback &>(*object);
            out.i32(cb.thread_id);
            out.str(cb.name);
            out.u32(cb.cb_func.address());
            out.u32(cb.userdata.address());
            cb.save_snapshot(out);
            continue;
        }
        const auto &sync = static_cast<const SyncPrimitive &>(*object);
        out.u32(sync.attr);
        out.str(sync.name);
        switch (uid_class) {
        case UidClass::semaphore: {
            const auto &sema = static_cast<const Semaphore &>(sync);
            out.i32(sema.init_val);
            out.i32(sema.max);
            break;
        }
        case UidClass::event_flag:
            out.u32(static_cast<const EventFlag &>(sync).init_pattern);
            break;
        case UidClass::mutex:
        case UidClass::lw_mutex: {
            const auto &mtx = static_cast<const Mutex &>(sync);
            out.i32(mtx.init_count);
            out.u32(mtx.workarea.address());
            break;
        }
        case UidClass::cond:
            out.i32(static_cast<const Condvar &>(sync).associated_mutex->uid);
            break;
        case UidClass::lw_cond: {
            const auto &cond = static_cast<const LwCond &>(sync);
            out.i32(cond.associated_mutex->uid);
            out.u32(cond.workarea.address());
            break;
        }
        case UidClass::msg_pipe:
            out.u64(static_cast<const MsgPipe &>(sync).buffer_size());
            break;
        default:
            break;
        }
        sync.save_snapshot(out);
    }

    out.end_section(section);
}

bool KernelState::load_snapshot(state::Reader &in, MemState &mem) {
    const auto section = in.next_section();
    if (!section || section->tag != state::tag("KERN") || section->version != KERNEL_SNAPSHOT_VERSION) {
        in.fail("the state has no kernel part this version can read");
        return false;
    }
    {
        const std::lock_guard<std::mutex> lock(mutex);
        if (!threads.empty()) {
            in.fail("threads were already running when the state was restored");
            return false;
        }
    }

    const SceUID saved_next_uid = in.i32();
    const uint64_t process_time = in.u64();
    tls_address = Ptr<const void>(in.u32());
    tls_psize = in.u32();
    tls_msize = in.u32();
    thread_event_start = Ptr<const void>(in.u32());
    thread_event_start_arg = in.u32();
    thread_event_end = Ptr<const void>(in.u32());
    thread_event_end_arg = in.u32();
    process_param = Ptr<SceProcessParam>(in.u32());
    client_vtable = Ptr<void>(in.u32());
    shellsvc_client = Ptr<Address>(in.u32());
    libc_dso_handle_main = Ptr<void>(in.u32());
    const Address saved_halt = in.u32();
    if (saved_halt != halt_instruction.get()) {
        in.fail(fmt::format("the kernel's return stub moved ({} -> {})", log_hex(saved_halt), log_hex(halt_instruction.get())));
        return false;
    }
    for (auto &handler : exception_handlers)
        handler.store(in.u32());

    codec_blocks.clear();
    const uint32_t codec_count = static_cast<uint32_t>(in.count(12));
    for (uint32_t i = 0; i < codec_count; i++) {
        const SceUID uid = in.i32();
        CodecEngineBlock block;
        block.size = in.u32();
        block.vaddr = in.i32();
        codec_blocks[uid] = block;
    }

    // Modules
    {
        const std::lock_guard<std::mutex> lock(mutex);
        loaded_modules.clear();
        const uint32_t module_count = static_cast<uint32_t>(in.count(sizeof(SceKernelModuleInfo)));
        for (uint32_t i = 0; i < module_count; i++) {
            const SceUID uid = in.i32();
            auto module = std::make_shared<KernelModule>();
            in.pod(module->info);
            module->info_segment_address = Ptr<const uint8_t>(in.u32());
            module->info_offset = in.u32();
            loaded_modules[uid] = module;
        }
        loaded_sysmodules.clear();
        const uint32_t sysmodule_count = static_cast<uint32_t>(in.count(4));
        for (uint32_t i = 0; i < sysmodule_count; i++) {
            const auto id = static_cast<SceSysmoduleModuleId>(in.u32());
            loaded_sysmodules[id] = in.pods<SceUID>();
        }
        loaded_internal_sysmodules.clear();
        const uint32_t internal_count = static_cast<uint32_t>(in.count(4));
        for (uint32_t i = 0; i < internal_count; i++)
            loaded_internal_sysmodules.push_back(static_cast<SceSysmoduleInternalModuleId>(in.u32()));
    }
    {
        const std::lock_guard<std::mutex> lock(export_nids_mutex);
        export_nids.clear();
        const uint32_t export_count = static_cast<uint32_t>(in.count(8));
        for (uint32_t i = 0; i < export_count; i++) {
            const uint32_t nid = in.u32();
            export_nids[nid] = in.u32();
        }
        export_nids_by_lib.clear();
        const uint32_t by_lib_count = static_cast<uint32_t>(in.count(12));
        for (uint32_t i = 0; i < by_lib_count; i++) {
            const uint64_t key = in.u64();
            export_nids_by_lib[key] = in.u32();
        }
        export_nid_owners.clear();
        const uint32_t owner_count = static_cast<uint32_t>(in.count(8));
        for (uint32_t i = 0; i < owner_count; i++) {
            const uint32_t nid = in.u32();
            export_nid_owners[nid] = in.u32();
        }
        func_binding_infos.clear();
        const uint32_t func_count = static_cast<uint32_t>(in.count(12));
        for (uint32_t i = 0; i < func_count; i++) {
            const uint32_t nid = in.u32();
            FuncBindingInfo info;
            info.entry_address = in.u32();
            info.library_nid = in.u32();
            func_binding_infos.emplace(nid, info);
        }
        var_binding_infos.clear();
        const uint32_t var_count = static_cast<uint32_t>(in.count(16));
        for (uint32_t i = 0; i < var_count; i++) {
            const uint32_t nid = in.u32();
            VarBindingInfo info;
            info.entries = mem.memory.get() + in.u32();
            info.size = in.u32();
            info.module_nid = in.u32();
            var_binding_infos.emplace(nid, info);
        }
        module_uid_by_nid.clear();
        const uint32_t uid_count = static_cast<uint32_t>(in.count(8));
        for (uint32_t i = 0; i < uid_count; i++) {
            const uint32_t nid = in.u32();
            module_uid_by_nid[nid] = in.u32();
        }
    }
    if (!in.ok())
        return false;

    // The objects the boot made are replaced by the saved ones, and every restored thread is held
    objects.clear();
    set_snapshot_hold(true, false);

    // Threads saved inside a kernel call make it again. A condition variable wait carries on where it
    // was: it already gave its mutex back.
    const auto resume_call = [this, &mem](ThreadState &thread, const ThreadState::SnapshotPoint &point) {
        if (point.at_boundary) {
            write_reg(*thread.cpu, 0, point.boundary_result);
            return;
        }
        if (is_cond_wait(point.wait)) {
            const bool relocking = point.wait.type == SCE_KERNEL_WAITTYPE_COND_MUTEX || point.wait.type == SCE_KERNEL_WAITTYPE_LW_COND_LW_MUTEX;
            const ThreadStatePtr self = get_thread(thread.id);
            std::shared_ptr<Condvar> cond;
            if (!relocking) {
                cond = std::dynamic_pointer_cast<Condvar>(objects.find(point.wait.id));
            } else {
                // The relock reports the mutex: any condition variable on it relocks the same way
                for (const auto &object : objects.all()) {
                    const auto candidate = std::dynamic_pointer_cast<Condvar>(object);
                    if (candidate && candidate->associated_mutex && candidate->associated_mutex->uid == point.wait.id) {
                        cond = candidate;
                        break;
                    }
                }
            }
            if (cond && self) {
                write_reg(*thread.cpu, 0, static_cast<uint32_t>(cond->resume_wait(mem, self, relocking, point.wait.callbacks)));
                return;
            }
            LOG_WARN("Restored thread {} waited on a condition variable that is gone, making its call again", thread.id);
        }
        call_import(*thread.cpu, point.kernel_call_nid, thread.id);
    };

    // Threads
    const uint32_t thread_count = static_cast<uint32_t>(in.count(40));
    std::map<SceUID, ThreadStatePtr> restored;
    for (uint32_t i = 0; i < thread_count && in.ok(); i++) {
        const ThreadState::SnapshotIdentity identity = ThreadState::read_snapshot_identity(in);
        if (!in.ok())
            break;
        const ThreadStatePtr thread = restore_thread(mem, identity);
        if (!thread) {
            in.fail(fmt::format("thread {} (#{}) could not be made again", identity.name, identity.id));
            break;
        }
        restored[identity.id] = thread;
        if (!thread->load_snapshot(in, resume_call))
            break;
    }
    if (!in.ok())
        return false;

    // Objects
    const uint32_t object_count = static_cast<uint32_t>(in.count(8));
    for (uint32_t i = 0; i < object_count && in.ok(); i++) {
        const SceUID uid = in.i32();
        const auto uid_class = static_cast<UidClass>(in.u32());
        if (uid_class == UidClass::callback) {
            const SceUID owner_id = in.i32();
            const std::string name = in.str();
            const Address func = in.u32();
            const Address common = in.u32();
            const auto owner = restored.find(owner_id);
            if (owner == restored.end()) {
                in.fail(fmt::format("callback {} belongs to a thread that wasn't saved", uid));
                break;
            }
            const CallbackPtr cb = std::make_shared<Callback>(owner->second, name, Ptr<SceKernelCallbackFunction>(func), Ptr<void>(common));
            cb->load_snapshot(in);
            objects.add(cb, uid);
            owner->second->add_callback(cb);
            continue;
        }
        const SceUInt32 attr = in.u32();
        const std::string name = in.str();
        std::shared_ptr<SyncPrimitive> object;
        switch (uid_class) {
        case UidClass::semaphore: {
            const SceInt32 init_val = in.i32();
            const SceInt32 max = in.i32();
            object = std::make_shared<Semaphore>(attr, name.c_str(), init_val, max);
            break;
        }
        case UidClass::event_flag:
            object = std::make_shared<EventFlag>(attr, name.c_str(), in.u32());
            break;
        case UidClass::mutex:
        case UidClass::lw_mutex: {
            const SceInt32 init_count = in.i32();
            const Ptr<SceKernelLwMutexWork> workarea(in.u32());
            if (uid_class == UidClass::mutex)
                object = std::make_shared<HeavyMutex>(attr, name.c_str(), init_count, nullptr, workarea);
            else
                object = std::make_shared<LwMutex>(attr, name.c_str(), init_count, nullptr, workarea);
            break;
        }
        case UidClass::cond:
        case UidClass::lw_cond: {
            const SceUID mutex_uid = in.i32();
            const auto found = objects.find(mutex_uid);
            const MutexPtr associated = std::dynamic_pointer_cast<Mutex>(found);
            if (!associated) {
                in.fail(fmt::format("condition variable {} has no mutex", uid));
                break;
            }
            if (uid_class == UidClass::cond)
                object = std::make_shared<HeavyCond>(attr, name.c_str(), associated);
            else
                object = std::make_shared<LwCond>(attr, name.c_str(), associated, Ptr<SceKernelLwCondWork>(in.u32()));
            break;
        }
        case UidClass::rw_lock:
            object = std::make_shared<RWLock>(attr, name.c_str());
            break;
        case UidClass::msg_pipe:
            object = std::make_shared<MsgPipe>(attr, name.c_str(), static_cast<std::size_t>(in.u64()));
            break;
        case UidClass::simple_event:
            object = std::make_shared<SimpleEvent>(attr, name.c_str(), 0, 0);
            break;
        case UidClass::timer:
            object = std::make_shared<Timer>(attr, name.c_str(), 0);
            break;
        default:
            in.fail(fmt::format("object {} has an unknown class {}", uid, static_cast<uint32_t>(uid_class)));
            break;
        }
        if (!object || !in.ok())
            break;
        object->load_snapshot(in);
        objects.add(object, uid);
    }
    if (!in.ok())
        return false;

    next_uid = saved_next_uid;
    // The process clock goes on from where it was saved
    start_tick = rtc_get_ticks(base_tick.tick) - process_time;

    return in.finish_section(*section);
}
