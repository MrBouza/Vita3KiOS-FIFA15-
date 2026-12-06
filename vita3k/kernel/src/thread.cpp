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

#include <cpu/functions.h>
#include <cpu/state.h>
#include <kernel/thread/thread_state.h>

#include <kernel/state.h>
#include <kernel/sync_primitives.h>
#include <mem/ptr.h>
#include <util/align.h>

#include <util/log.h>
#include <util/state_stream.h>

#include <algorithm>
#include <cassert>
#include <cstring>
#include <memory>
#include <utility>

// Set in the wait type of a wait that runs callbacks
constexpr SceUInt32 WAITTYPE_CB_BIT = 0x80000000U;
// What a thread waiting for a thread signal reports as its wait UID on a Vita, which isn't a UID
constexpr SceUID SIGNAL_WAIT_ID = 0x00010221;

// The priority a thread created with priority runs at. The default range stands for the game's own.
static int created_priority(int priority) {
    if (priority > SCE_KERNEL_LOWEST_PRIORITY_USER) {
        assert(SCE_KERNEL_HIGHEST_DEFAULT_PRIORITY <= priority && priority <= SCE_KERNEL_LOWEST_DEFAULT_PRIORITY);
        return priority - SCE_KERNEL_DEFAULT_PRIORITY + SCE_KERNEL_GAME_DEFAULT_PRIORITY_ACTUAL;
    }
    return priority;
}

// The size of the kernel's part of a thread's TLS, below the part the guest sees
constexpr size_t KERNEL_TLS_SIZE = 0x800;

// The registers each run of a thread starts with
static CPUContext initial_context(Address stack_top) {
    CPUContext ctx;
    // A Vita starts every thread with these in r2 to r12, and some games rely on r9 not being 0
    std::fill(ctx.cpu_registers.begin() + 2, ctx.cpu_registers.begin() + 13, 0xDEADBEEF);
    ctx.set_sp(stack_top);
    ctx.fpscr = INITIAL_FPSCR;
    return ctx;
}

ThreadState::ThreadState(SceUID id, KernelState &kernel, MemState &mem, CPUStatePtr cpu, const char *name, Address entry_point, int init_priority, SceInt32 affinity_mask, int stack_size, SceUInt32 attr)
    : id(id)
    , name(name)
    , entry_point(entry_point)
    , attr(attr | THREAD_ATTR_USER)
    , stack_size(align(stack_size, KiB(4)))
    , stack(alloc_block(mem, this->stack_size, fmt::format("Stack for thread {} (#{})", name, id).c_str()))
    , tls(alloc_block(mem, KERNEL_TLS_SIZE + kernel.tls_msize, fmt::format("TLS for thread {} (#{})", name, id).c_str()))
    , cpu(std::move(cpu))
    , init_priority(created_priority(init_priority))
    , init_affinity_mask(affinity_mask)
    , kernel(kernel)
    , mem(mem)
    , priority(this->init_priority)
    , affinity_mask(affinity_mask) {
    memset(stack.get_ptr<void>().get(mem), 0xff, this->stack_size);
    memset(tls.get_ptr<void>().get(mem), 0, KERNEL_TLS_SIZE + kernel.tls_msize);

    tls_slot(TLS_THREAD_ID) = id;
    tls_slot(TLS_SP_TOP) = stack.get() + this->stack_size;
    tls_slot(TLS_SP_BOTTOM) = stack.get();
    // A Vita starts every thread with a different random value in each of these. These are the
    // values one thread had on a PS Vita TV, the same for every thread so runs repeat.
    tls_slot(TLS_RESERVED_6) = static_cast<int>(0xFEFA7314);
    tls_slot(TLS_STACK_CHECK_GUARD) = static_cast<int>(0xC325C2A7);
    tls_slot(TLS_CURRENT_PRIORITY) = priority;
    tls_slot(TLS_CPU_AFFINITY_MASK) = affinity_mask;

    const Ptr<uint8_t> user_tls_ptr = tls.get_ptr<uint8_t>() + KERNEL_TLS_SIZE;
    write_tpidruro(*this->cpu, user_tls_ptr.address());
    if (kernel.tls_address) {
        assert(kernel.tls_psize <= kernel.tls_msize);
        memcpy(user_tls_ptr.get(mem), kernel.tls_address.get(mem), kernel.tls_psize);
    }
}

ThreadState::ThreadState(RestoreTag, SceUID id, KernelState &kernel, MemState &mem, CPUStatePtr cpu, const std::string &name, Address entry_point, int init_priority, SceInt32 affinity_mask, int stack_size, SceUInt32 attr, Address stack_address, Address tls_address)
    : id(id)
    , name(name)
    , entry_point(entry_point)
    , attr(attr)
    , stack_size(stack_size)
    , stack(stack_address, [&mem](Address address) { free(mem, address); })
    , tls(tls_address, [&mem](Address address) { free(mem, address); })
    , cpu(std::move(cpu))
    , init_priority(init_priority)
    , init_affinity_mask(affinity_mask)
    , kernel(kernel)
    , mem(mem)
    , priority(init_priority)
    , affinity_mask(affinity_mask) {
    // The stack and the TLS already hold what the thread left in them
    write_tpidruro(*this->cpu, tls_address + KERNEL_TLS_SIZE);
}

int ThreadState::start(SceSize arglen, const Ptr<void> argp, bool run_entry_callback) {
    const std::lock_guard<std::mutex> thread_lock(mutex);
    if (status != ThreadStatus::dormant)
        return SCE_KERNEL_ERROR_NOT_DORMANT;
    run_start_callback = run_entry_callback;
    returned_value = SCE_KERNEL_ERROR_NOT_DORMANT;
    // Each run starts at the priority and on the cores the thread was created with, and its TLS
    // shows them
    priority = init_priority;
    affinity_mask = init_affinity_mask;
    tls_slot(TLS_CURRENT_PRIORITY) = priority;
    tls_slot(TLS_CPU_AFFINITY_MASK) = affinity_mask;
    load_context(*cpu, initial_context(stack.get() + stack_size));
    // A thread starts with TPIDRURW at 0, also when it starts again
    write_tpidrurw(*cpu, 0);
    // The entry gets the size of the argument data and its copy on the stack, or null for none
    Address data_addr = 0;
    if (argp && arglen > 0) {
        data_addr = stack_alloc(*cpu, align(arglen, 8));
        memcpy(Ptr<uint8_t>(data_addr).get(mem), argp.get(mem), arglen);
    }
    place_call(*cpu, entry_point, { arglen, data_addr });

    update_status(ThreadStatus::running);
    return SCE_KERNEL_OK;
}

void ThreadState::exit(SceInt32 status) {
    const std::lock_guard<std::mutex> lock(mutex);
    request_ending(Ending::exit);
    returned_value = static_cast<uint32_t>(status);
}

void ThreadState::exit_delete(SceInt32 status) {
    const std::lock_guard<std::mutex> lock(mutex);
    request_ending(Ending::exit_delete);
    returned_value = static_cast<uint32_t>(status);
}

void ThreadState::remove() {
    const std::lock_guard<std::mutex> lock(mutex);
    request_ending(Ending::remove);
    // A dormant thread is gone at once
    if (status == ThreadStatus::dormant)
        update_status(ThreadStatus::deleted);
    else if (status == ThreadStatus::running)
        stop(*cpu);

    // Wake the thread if it is parked dormant, held at its gate or blocked in a wait
    cv.notify_all();
}

SceInt32 ThreadState::remove_dormant() {
    const std::lock_guard<std::mutex> lock(mutex);
    if (status != ThreadStatus::dormant)
        return SCE_KERNEL_ERROR_NOT_DORMANT;
    // A dormant thread is gone at once, and the status change wakes its parked host thread to end
    request_ending(Ending::remove);
    update_status(ThreadStatus::deleted);
    return SCE_KERNEL_OK;
}

namespace {
// Sets the current CPU state of the host thread for signal handlers, and puts the previous one
// back at the end of the scope
struct CurrentCpuState {
    CPUState *const previous = get_current_cpu_state();
    explicit CurrentCpuState(CPUState &state) { set_current_cpu_state(&state); }
    ~CurrentCpuState() { set_current_cpu_state(previous); }
};
} // namespace

void ThreadState::run_loop() {
    // Signal handlers find the thread's CPU for the whole host thread, also while the thread ends
    // outside run_guest
    const CurrentCpuState current_cpu(*cpu);

    std::unique_lock<std::mutex> lock(mutex);
    while (true) {
        // A thread that returns from its entry ends like one that exits, end handler included
        if (const std::optional<uint32_t> returned = run_guest(lock, false)) {
            returned_value = *returned;
            request_ending(Ending::exit);
        }

        // The thread is ending. One that ran ends here: an exit leaves it dormant, while a delete
        // makes it gone for guest calls before its end waiters wake.
        if (status != ThreadStatus::dormant && status != ThreadStatus::deleted) {
            if (ending != Ending::remove && kernel.thread_event_end) {
                // The thread is RUNNING here, since the hold gate and wait() put it back to RUNNING.
                // The handler runs guest code on it, which a pending ending would end at once, and
                // an exit in the handler must not change the exit status.
                const uint32_t old_returned_value = returned_value;
                const Ending old_ending = std::exchange(ending, Ending::none);
                lock.unlock();
                // A thread event handler starts with the VFP state of a new thread, like a callback
                const int ret = run_callback(kernel.thread_event_end.address(), { SCE_KERNEL_THREAD_EVENT_TYPE_END, static_cast<uint32_t>(id), 0, kernel.thread_event_end_arg }, true);
                if (ret != 0)
                    LOG_WARN("Thread end event handler returned {}", log_hex(ret));
                lock.lock();
                returned_value = old_returned_value;
                // Keep a stronger request made while the handler ran, like a teardown's remove
                request_ending(old_ending);
            }

            lock.unlock();
            // A mutex or a write lock the thread still holds goes to its next waiter, and the
            // event flags it holds are free again
            kernel.objects.for_each<HeavyMutex>([&](Mutex &mutex) { mutex.release_ended_owner(*this); });
            kernel.objects.for_each<RWLock>([&](RWLock &rwlock) { rwlock.release_ended_writer(*this); });
            kernel.objects.for_each<EventFlag>([&](EventFlag &flag) { flag.release_ended_holder(*this); });
            // The callbacks the thread created end with it, with their pending notifications
            for (const auto &weak_cb : callbacks) {
                if (const CallbackPtr cb = weak_cb.lock())
                    kernel.delete_callback(cb->uid, id);
            }
            callbacks.clear();
            lock.lock();
            update_status(ending == Ending::exit ? ThreadStatus::dormant : ThreadStatus::deleted);
        }
        if (ending != Ending::exit)
            break;
        // The thread is dormant now, and the next run_guest parks it until a start or a delete
        ending = Ending::none;
    }
}

std::optional<uint32_t> ThreadState::run_guest(std::unique_lock<std::mutex> &lock, bool from_kernel_call) {
    // Guest code runs with this CPU as the current CPU state, and a nested call puts the outer one
    // back when it returns
    const CurrentCpuState current_cpu(*cpu);
    // The level, for save states (with mutex held on the way in and out)
    struct DepthScope {
        int &depth;
        explicit DepthScope(int &depth)
            : depth(depth) { ++depth; }
        ~DepthScope() { --depth; }
    } depth_scope(guest_depth);
    while (true) {
        // Park until the thread runs: dormant between starts, or busy elsewhere for a call that
        // another host thread makes
        cv.wait(lock, [&] { return status == ThreadStatus::running || exiting(); });
        if (exiting())
            return std::nullopt;

        // The thread start event runs once per start, with the VFP state of a new thread
        if (std::exchange(run_start_callback, false) && kernel.thread_event_start) {
            lock.unlock();
            const int ret = run_callback(kernel.thread_event_start.address(), { SCE_KERNEL_THREAD_EVENT_TYPE_START, static_cast<uint32_t>(id), 0, kernel.thread_event_start_arg }, true);
            if (ret != 0)
                LOG_WARN("Thread start event handler returned {}", log_hex(ret));
            lock.lock();
        }

        // The hold gate checks the thread before each run or step of guest code
        bool after_kernel_call = from_kernel_call;
        while (!exiting() && status == ThreadStatus::running) {
            stopped_after_kernel_call = after_kernel_call;
            // The holds can change while the thread waits, and with them what its status shows
            while (!exiting()) {
                // The guest sees the debugger's hold and a ForVM suspend as SUSPENDED, not a pause
                const bool shown = holds.debugger || holds.vm > 0;
                // While a snapshot settles, a pause doesn't hold a callback: it goes back to the wait
                // or the level it was called from, where the thread can be saved
                const bool paused = holds.pause && !(snapshot_hold && guest_depth > 1);
                if (!shown && !paused && !snapshot_holds_gate())
                    break;
                const ThreadStatus held_status = shown ? ThreadStatus::suspended : ThreadStatus::running;
                if (status != held_status)
                    update_status(held_status);
                held_for_snapshot = !shown && guest_depth == 1;
                cv.wait(lock);
            }
            held_for_snapshot = false;
            if (status != ThreadStatus::running)
                update_status(ThreadStatus::running);
            if (exiting())
                return std::nullopt;

            // A restored thread first makes the kernel call it was saved in
            if (resume) {
                std::function<void(ThreadState &)> call = std::move(resume);
                resume = nullptr;
                // It is inside that call again, like any kernel call: without this a restored thread
                // waiting in it (an I/O thread waiting for work, most of the time) never counted as
                // settled, and every save after a load failed with "thread ... is busy (status 8)"
                const uint32_t outer_nid = std::exchange(kernel_call_nid, resume_nid);
                const int outer_depth = std::exchange(kernel_call_depth, guest_depth);
                lock.unlock();
                call(*this);
                clear_exclusive(*cpu);
                lock.lock();
                kernel_call_nid = outer_nid;
                kernel_call_depth = outer_depth;
                after_kernel_call = true;
                continue;
            }

            const bool stepped = std::exchange(step_requested, false);
            lock.unlock();
            const CPUStop stop = stepped ? ::step(*cpu) : ::run(*cpu);
            after_kernel_call = stop.kernel_call;
            if (stop.kernel_call) {
                // Which call the thread is in, for save states. A callback inside it makes calls of
                // its own, then puts the outer one back.
                lock.lock();
                const uint32_t outer_nid = std::exchange(kernel_call_nid, stop.nid);
                const int outer_depth = std::exchange(kernel_call_depth, guest_depth);
                lock.unlock();
                kernel.call_import(*cpu, stop.nid, id);
                clear_exclusive(*cpu);
                lock.lock();
                kernel_call_nid = outer_nid;
                kernel_call_depth = outer_depth;
                // (kept locked for what follows: one lock and unlock less per kernel call, the most
                // frequent thing a game does)
            } else {
                lock.lock();
            }
            if (cpu->abort_pending.exchange(false)) {
                lock.unlock();
                dispatch_abort();
                lock.lock();
            }
            // A finished step or a breakpoint holds the thread for the debugger
            if (stepped || hit_breakpoint(*cpu))
                holds.debugger = true;
            if (stop.returned)
                return read_reg(*cpu, 0);
        }
    }
}

uint32_t ThreadState::run_callback(Address callback_address, std::initializer_list<uint32_t> args, bool fresh_vfp_state) {
    std::unique_lock<std::mutex> thread_lock(mutex);

    // Save the thread's context before the call overwrites PC and LR
    const CPUContext previous_ctx = save_context(*cpu);
    const uint32_t previous_tpidruro = read_tpidruro(*cpu);
    // A callback sees the thread's TPIDRURW, and the thread gets its own value back after it
    const uint32_t previous_tpidrurw = read_tpidrurw(*cpu);
    int &vfp_exception = tls_slot(TLS_VFP_EXCEPTION);
    const int previous_vfp_exception = vfp_exception;
    if (fresh_vfp_state) {
        write_fpscr(*cpu, INITIAL_FPSCR);
        vfp_exception = 0;
    }

    place_call(*cpu, callback_address, args);

    // A callback runs inside a kernel call, so a hold before its first instruction finds the
    // thread there
    const std::optional<uint32_t> returned = run_guest(thread_lock, true);

    // The caller and the callback should keep to the calling convention, but put everything back
    load_context(*cpu, previous_ctx);
    write_tpidruro(*cpu, previous_tpidruro);
    write_tpidrurw(*cpu, previous_tpidrurw);
    if (fresh_vfp_state)
        vfp_exception = previous_vfp_exception;

    // A callback the thread's end cut short returns the exit status
    return returned.value_or(returned_value);
}

void ThreadState::dispatch_abort() {
    CPUState &cpu = *this->cpu;
    const uint32_t fault_addr = cpu.abort_fault_addr.load();
    // DABT = type 0
    const Address handler = kernel.exception_handlers[0].load();
    if (!handler)
        return;

    // The handler reads a KuKernelAbortContext on the stack: r0 to r12, sp, lr, pc and the fault
    // address. protect_tree already unprotected the page and the CPU may have run past the faulting
    // instruction, so the call is only a notification and nothing is restored from the context.
    const uint32_t ctx_size = 17 * 4;
    const uint32_t sp_orig = read_sp(cpu);
    const uint32_t sp_aligned = align_down(sp_orig - ctx_size, 8);

    auto *ctx = Ptr<uint32_t>(sp_aligned).get(*cpu.mem);
    for (int i = 0; i < 13; i++)
        ctx[i] = read_reg(cpu, i);
    ctx[13] = sp_aligned + ctx_size;
    ctx[14] = read_lr(cpu);
    ctx[15] = read_pc(cpu);
    ctx[16] = fault_addr;

    LOG_DEBUG("DABT handler=0x{:08X} FAR=0x{:08X} PC=0x{:08X} SP=0x{:08X} sp_aligned=0x{:08X}",
        handler, fault_addr, ctx[15], sp_orig, sp_aligned);

    run_callback(handler, { sp_aligned });
}

uint32_t ThreadState::run_guest_function(SceSize args, const Ptr<void> argp) {
    start(args, argp);
    std::unique_lock<std::mutex> lock(mutex);
    cv.wait(lock, [&] { return status == ThreadStatus::dormant || status == ThreadStatus::deleted; });
    return returned_value;
}

void ThreadState::update_status(ThreadStatus status) {
    this->status = status;
    cv.notify_all();

    if (status == ThreadStatus::dormant || status == ThreadStatus::deleted) {
        const std::lock_guard<std::mutex> end_lock(end_waiters_mutex);
        end_waiters.wake_if([&](auto &waiter) {
            if (waiter.entry.exit_status)
                *waiter.entry.exit_status = static_cast<SceInt32>(returned_value);
            return true;
        });
    }
}

WaitResult ThreadState::delay_until(Deadline deadline, bool callbacks) {
    while (true) {
        WaitResult r = wait({ .type = SCE_KERNEL_WAITTYPE_DELAY, .callbacks = callbacks }, deadline);
        if (r && *r == SCE_KERNEL_ERROR_NOTIFY_CALLBACK)
            r = run_callbacks();
        if (!r)
            return r;
        // Reaching the deadline is the expected outcome of a delay
        if (*r == SCE_KERNEL_ERROR_WAIT_TIMEOUT)
            return SCE_KERNEL_OK;
    }
}

WaitResult ThreadState::wait_for_signal(SceUInt32 *timeout, bool callbacks) {
    const auto take_signal = [this] {
        const std::lock_guard<std::mutex> lock(mutex);
        return std::exchange(signal_pending, false);
    };
    // A signal sent before ends the wait at once, with the timeout untouched
    if (take_signal())
        return SCE_KERNEL_OK;
    const Deadline deadline = deadline_from(timeout);
    WaitResult r = SCE_KERNEL_OK;
    while (!take_signal()) {
        r = wait({ SCE_KERNEL_WAITTYPE_SIGNAL, SIGNAL_WAIT_ID, callbacks }, deadline);
        if (r && *r == SCE_KERNEL_ERROR_NOTIFY_CALLBACK)
            r = run_callbacks();
        if (!r || *r != SCE_KERNEL_OK)
            break;
    }
    writeback_timeout(timeout, deadline);
    return r;
}

SceInt32 ThreadState::send_signal() {
    {
        const std::lock_guard<std::mutex> lock(mutex);
        if (signal_pending)
            return SCE_KERNEL_ERROR_ALREADY_SENT;
        signal_pending = true;
    }
    wake();
    return SCE_KERNEL_OK;
}

ThreadStatus ThreadState::get_status() const {
    const std::lock_guard<std::mutex> lock(mutex);
    return status;
}

int ThreadState::stack_free_size() const {
    const std::lock_guard<std::mutex> lock(mutex);
    // A dormant thread's whole stack is free, a started one's is free below its stack pointer
    if (status == ThreadStatus::dormant)
        return stack_size;
    return static_cast<int>(read_sp(*cpu) - stack.get());
}

ThreadState::HostWait::HostWait(ThreadState &thread)
    : thread(thread) {
    const std::lock_guard<std::mutex> lock(thread.mutex);
    thread.update_status(ThreadStatus::waiting);
}

ThreadState::HostWait::~HostWait() {
    std::unique_lock<std::mutex> lock(thread.mutex);
    // A frozen thread stays in the host call: a state taken now makes it again
    thread.cv.wait(lock, [&] { return !thread.snapshot_freeze || thread.exiting(); });
    thread.update_status(ThreadStatus::running);
}

uint64_t ThreadState::next_display_wait(uint64_t next_vblank, int vcount) {
    const std::lock_guard<std::mutex> lock(mutex);
    last_vblank_waited = std::max(next_vblank, last_vblank_waited + vcount);
    return last_vblank_waited;
}

WaitResult ThreadState::wait_for_thread_end(const ThreadStatePtr &waiter, SceInt32 *exit_status, Deadline deadline, bool callbacks) {
    std::unique_lock<std::mutex> lock(mutex);
    if (status == ThreadStatus::dormant || status == ThreadStatus::deleted) {
        if (exit_status)
            *exit_status = static_cast<SceInt32>(returned_value);
        return SCE_KERNEL_OK;
    }
    std::unique_lock<std::mutex> end_lock(end_waiters_mutex);
    lock.unlock();
    return end_waiters.wait(end_lock, waiter, { SCE_KERNEL_WAITTYPE_WAITTHEND, id, callbacks }, { exit_status }, deadline);
}

WaitResult ThreadState::wait(WaitTarget target, Deadline deadline) {
    std::unique_lock<std::mutex> lock(mutex);
    const auto woken = [&] { return wait_over(); };
    wait_target = target;
    update_status(ThreadStatus::waiting);
    bool satisfied = true;
    // A snapshot keeps a wait nobody woke waiting, its deadline included, and a frozen thread keeps
    // waiting even once woken: what it did next wouldn't be in the state
    while (!exiting()) {
        if (woken() && !snapshot_freeze)
            break;
        if (snapshot_hold || snapshot_freeze || deadline == Deadline::max()) {
            cv.wait(lock);
            continue;
        }
        if (cv.wait_until(lock, deadline) == std::cv_status::timeout && !woken() && !snapshot_hold && !snapshot_freeze) {
            satisfied = false;
            break;
        }
    }
    // A thread something holds goes on to its gate, which keeps it from its callbacks and its code
    update_status(ThreadStatus::running);
    const bool callbacks_due = callback_ends_wait();
    wait_target = {};
    if (exiting())
        return std::unexpected{ ThreadExiting{} };
    wake_pending = false;
    if (callbacks_due)
        return SCE_KERNEL_ERROR_NOTIFY_CALLBACK;
    return satisfied ? SCE_KERNEL_OK : SCE_KERNEL_ERROR_WAIT_TIMEOUT;
}

WaitResult ThreadState::run_callbacks() {
    process_callbacks();
    const std::lock_guard<std::mutex> lock(mutex);
    // The thread exited or was deleted during the callbacks, so the wait must not complete
    if (exiting())
        return std::unexpected{ ThreadExiting{} };
    // The callbacks may have changed what the caller waits for, so it rechecks before waiting again
    return SCE_KERNEL_OK;
}

void ThreadState::wake() {
    const std::lock_guard<std::mutex> lock(mutex);
    wake_pending = true;
    ++wake_count;
    cv.notify_all();
}

bool ThreadState::has_pending_callbacks() {
    const std::lock_guard<std::mutex> lock(mutex);
    return !is_processing_callbacks && callbacks_notified();
}

SceUInt32 ThreadState::process_callbacks() {
    {
        // Thread info reads the flag too, through wait_over()
        const std::lock_guard<std::mutex> lock(mutex);
        if (is_processing_callbacks)
            return 0;
        is_processing_callbacks = true;
    }
    SceUInt32 processed = 0;
    for (auto it = callbacks.begin(); it != callbacks.end();) {
        const CallbackPtr cb = it->lock();
        // Deleted since it was added
        if (!cb) {
            it = callbacks.erase(it);
            continue;
        }
        ++it;
        const std::optional<Callback::Notification> notification = cb->take_notification();
        if (!notification)
            continue;
        // A callback starts with the VFP state of a new thread, and the thread gets its own back after it
        const uint32_t ret = run_callback(cb->cb_func.address(),
            { static_cast<uint32_t>(notification->notifier_id), notification->count, static_cast<uint32_t>(notification->arg), cb->userdata.address() }, true);
        ++processed;
        // A callback that exits the thread also ends the wait it runs in
        {
            const std::lock_guard<std::mutex> lock(mutex);
            // The thread's other callbacks are deleted when it ends, with their notifications
            if (exiting())
                break;
        }
        // A callback that returns nonzero deletes itself
        if (ret != 0)
            kernel.delete_callback(cb->uid, id);
    }
    const std::lock_guard<std::mutex> lock(mutex);
    is_processing_callbacks = false;
    return processed;
}

void ThreadState::add_notified_callback() {
    const std::lock_guard<std::mutex> lock(mutex);
    ++notified_callbacks;
    ++wake_count;
    cv.notify_all();
}

void ThreadState::remove_notified_callback() {
    const std::lock_guard<std::mutex> lock(mutex);
    if (notified_callbacks > 0)
        --notified_callbacks;
}

SceKernelThreadInfo ThreadState::info() {
    const std::lock_guard<std::mutex> lock(mutex);
    SceKernelThreadInfo info{};
    strncpy(info.name, name.c_str(), KERNELOBJECT_MAX_NAME_LENGTH);
    info.attr = attr;
    info.stack = Ptr<void>(stack.get());
    info.stackSize = stack_size;
    info.initPriority = init_priority;
    info.currentPriority = priority;
    info.initCpuAffinityMask = init_affinity_mask;
    info.currentCpuAffinityMask = affinity_mask;
    // filled in like a Vita does (Vita3K-Plus: Dragon Quest Heroes II crashed reading them)
    info.size = sizeof(info);
    info.processId = 1;
    const uint32_t user_cpus = (static_cast<uint32_t>(affinity_mask) >> 16) & 0x7;
    info.currentCpuId = (user_cpus & 1) ? 0 : (user_cpus & 2) ? 1
        : (user_cpus & 4)                                     ? 2
                                                              : 0;
    info.lastExecutedCpuId = info.currentCpuId;
    info.entry = SceKernelThreadEntry(entry_point);
    // A thread whose kernel wait is over is READY until it goes on, and waits on nothing, like on a
    // Vita, where the waker ends the wait. A host wait, like an audio output, has no target and
    // stays WAITING.
    const bool ready = status == ThreadStatus::waiting && wait_target.type != 0 && wait_over();
    const WaitTarget reported = ready ? WaitTarget{} : wait_target;
    info.status = ready ? SCE_KERNEL_THREAD_STATUS_READY : std::to_underlying(status);
    info.waitType = reported.callbacks ? reported.type | WAITTYPE_CB_BIT : reported.type;
    info.waitId = reported.id;
    info.exitStatus = returned_value;
    info.fNotifyCallback = callbacks_notified() ? 1 : 0;
    return info;
}

int ThreadState::get_priority() const {
    const std::lock_guard<std::mutex> lock(mutex);
    return priority;
}

int ThreadState::change_priority(int new_priority) {
    const std::lock_guard<std::mutex> lock(mutex);
    tls_slot(TLS_CURRENT_PRIORITY) = new_priority;
    return std::exchange(priority, new_priority);
}

SceInt32 ThreadState::change_affinity_mask(SceInt32 new_affinity_mask) {
    const std::lock_guard<std::mutex> lock(mutex);
    tls_slot(TLS_CPU_AFFINITY_MASK) = new_affinity_mask;
    return std::exchange(affinity_mask, new_affinity_mask);
}

void ThreadState::set_suspended(bool suspended) {
    const std::lock_guard<std::mutex> lock(mutex);
    holds.debugger = suspended;
    step_requested = false;
    if (suspended && status == ThreadStatus::running)
        stop(*cpu);
    // The gate checks the holds again, and with them what the status shows
    cv.notify_all();
}

bool ThreadState::step() {
    std::unique_lock<std::mutex> lock(mutex);
    // A step happens now or not at all, and a pause or a ForVM suspend still holds the thread
    if (holds.pause || holds.vm > 0)
        return false;
    holds.debugger = false;
    step_requested = true;
    cv.notify_all();
    // The thread holds for the debugger again after the instruction
    cv.wait(lock, [&] { return (holds.debugger && status == ThreadStatus::suspended) || status == ThreadStatus::dormant || status == ThreadStatus::deleted; });
    return true;
}

void ThreadState::set_paused(bool paused) {
    const std::lock_guard<std::mutex> lock(mutex);
    holds.pause = paused;
    if (paused && status == ThreadStatus::running)
        stop(*cpu);
    cv.notify_all();
}

int ThreadState::vm_suspend() {
    std::unique_lock<std::mutex> lock(mutex);
    if (status == ThreadStatus::dormant)
        return SCE_KERNEL_ERROR_DORMANT;
    const int count = ++holds.vm;
    // A thread a pause already holds at its gate shows as suspended now
    cv.notify_all();
    if (status == ThreadStatus::running)
        stop(*cpu);
    // Like on a Vita, return once the thread has stopped, so its context holds still
    cv.wait(lock, [&] { return status != ThreadStatus::running || holds.vm == 0 || exiting(); });
    return count;
}

int ThreadState::vm_resume() {
    const std::lock_guard<std::mutex> lock(mutex);
    // Like on a Vita, a dormant thread fails before the count does
    if (status == ThreadStatus::dormant)
        return SCE_KERNEL_ERROR_DORMANT;
    if (holds.vm == 0)
        return SCE_KERNEL_ERROR_VM_NOT_SUSPENDED;
    // The gate waits for the last resume, and so may a suspend that waits for the thread to stop
    if (--holds.vm == 0)
        cv.notify_all();
    return holds.vm;
}

SceInt32 ThreadState::get_vm_context(CPUContext &context, uint32_t &tpidrurw, bool &in_kernel_call) {
    std::unique_lock<std::mutex> lock(mutex);
    // A thread whose wait timed out while suspended stops on its way back to its code
    cv.wait(lock, [&] { return status != ThreadStatus::running || holds.vm == 0 || exiting(); });
    if (holds.vm == 0)
        return SCE_KERNEL_ERROR_NOT_SUSPENDED;
    context = save_context(*cpu);
    tpidrurw = read_tpidrurw(*cpu);
    // Inside a kernel call means waiting, or held on the way back from one
    in_kernel_call = status == ThreadStatus::waiting || (status == ThreadStatus::suspended && stopped_after_kernel_call);
    return SCE_KERNEL_OK;
}

void ThreadState::wait_until_not_running() {
    std::unique_lock<std::mutex> lock(mutex);
    cv.wait(lock, [&] { return status != ThreadStatus::running; });
}

bool ThreadState::stopped_at_breakpoint() const {
    const std::lock_guard<std::mutex> lock(mutex);
    return holds.debugger && status == ThreadStatus::suspended && hit_breakpoint(*cpu);
}

// Save states

void ThreadState::set_snapshot_hold(bool hold, bool freeze) {
    const std::lock_guard<std::mutex> lock(mutex);
    snapshot_hold = hold;
    snapshot_freeze = freeze;
    // Guest code stops at once while running, like for a pause
    if ((hold || freeze) && status == ThreadStatus::running)
        stop(*cpu);
    if (!hold && !freeze)
        parked_at_boundary = false;
    cv.notify_all();
}

ThreadState::SnapshotPoint ThreadState::snapshot_point() const {
    const std::lock_guard<std::mutex> lock(mutex);
    SnapshotPoint point;
    point.status = status;
    point.wakes = wake_count;
    switch (status) {
    case ThreadStatus::dormant:
    case ThreadStatus::deleted:
        point.settled = true;
        return point;
    case ThreadStatus::suspended:
        // The debugger or a ForVM suspend holds it, wherever that is
        return point;
    case ThreadStatus::running:
        if (parked_at_boundary && kernel_call_depth == 1 && guest_depth == 1) {
            point.settled = true;
            point.in_kernel_call = true;
            point.kernel_call_nid = kernel_call_nid;
            point.at_boundary = true;
            point.boundary_result = boundary_result;
            return point;
        }
        // Held before its guest code, at its own level and in no kernel call
        point.settled = held_for_snapshot && guest_depth == 1 && kernel_call_depth == 0 && !resume;
        return point;
    case ThreadStatus::waiting:
        // Blocked in a kernel call made from its own level, by a wait nobody woke yet, or in a host
        // wait (the call is made again on restore)
        if (guest_depth != 1 || kernel_call_depth != 1)
            return point;
        if (wait_target.type != 0 && (wake_pending || callback_ends_wait() || exiting()))
            return point;
        point.settled = true;
        point.in_kernel_call = true;
        point.kernel_call_nid = kernel_call_nid;
        point.wait = wait_target;
        return point;
    }
    return point;
}

void ThreadState::park_for_snapshot(uint32_t result) {
    std::unique_lock<std::mutex> lock(mutex);
    if (!kernel.snapshot_boundary_armed.load())
        return;
    parked_at_boundary = true;
    boundary_result = result;
    kernel.snapshot_boundary_parked.fetch_add(1);
    // Until the snapshot ends (set_snapshot_hold(false, false) clears it) or the thread ends
    cv.wait(lock, [&] { return !parked_at_boundary || exiting(); });
    parked_at_boundary = false;
}

void ThreadState::set_resume(std::function<void(ThreadState &)> call) {
    const std::lock_guard<std::mutex> lock(mutex);
    resume = std::move(call);
}

ThreadState::SnapshotIdentity ThreadState::read_snapshot_identity(state::Reader &in) {
    SnapshotIdentity identity;
    identity.id = in.i32();
    identity.name = in.str();
    identity.entry_point = in.u32();
    identity.attr = in.u32();
    identity.stack_size = in.i32();
    identity.stack_address = in.u32();
    identity.tls_address = in.u32();
    identity.init_priority = in.i32();
    identity.init_affinity_mask = in.i32();
    return identity;
}

void ThreadState::save_snapshot(state::Writer &out) const {
    const SnapshotPoint point = snapshot_point();
    const std::lock_guard<std::mutex> lock(mutex);
    // Identity
    out.i32(id);
    out.str(name);
    out.u32(entry_point);
    out.u32(attr);
    out.i32(stack_size);
    out.u32(stack.get());
    out.u32(tls.get());
    out.i32(init_priority);
    out.i32(init_affinity_mask);
    // State
    out.u32(std::to_underlying(status));
    out.i32(priority);
    out.i32(affinity_mask);
    out.u32(returned_value);
    out.b(signal_pending);
    out.u64(last_vblank_waited);
    out.u32(notified_callbacks);
    // Registers
    const CPUContext context = save_context(*cpu);
    for (const uint32_t reg : context.cpu_registers)
        out.u32(reg);
    for (const float reg : context.fpu_registers)
        out.f32(reg);
    out.u32(context.cpsr);
    out.u32(context.fpscr);
    out.u32(read_tpidruro(*cpu));
    out.u32(read_tpidrurw(*cpu));
    // Where it stopped
    out.b(point.in_kernel_call);
    out.u32(point.kernel_call_nid);
    out.u32(point.wait.type);
    out.i32(point.wait.id);
    out.b(point.wait.callbacks);
    out.b(point.at_boundary);
    out.u32(point.boundary_result);
    // The callbacks it created, in creation order
    std::vector<SceUID> callback_ids;
    for (const auto &weak_cb : callbacks) {
        if (const CallbackPtr cb = weak_cb.lock())
            callback_ids.push_back(cb->uid);
    }
    out.count(callback_ids.size());
    for (const SceUID uid : callback_ids)
        out.i32(uid);
}

bool ThreadState::load_snapshot(state::Reader &in, const std::function<void(ThreadState &, const SnapshotPoint &)> &resume_call) {
    const uint32_t saved_status = in.u32();
    const int saved_priority = in.i32();
    const SceInt32 saved_affinity = in.i32();
    const uint32_t saved_returned_value = in.u32();
    const bool saved_signal_pending = in.b();
    const uint64_t saved_last_vblank = in.u64();
    const uint32_t saved_notified_callbacks = in.u32();
    CPUContext context;
    for (uint32_t &reg : context.cpu_registers)
        reg = in.u32();
    for (float &reg : context.fpu_registers)
        reg = in.f32();
    context.cpsr = in.u32();
    context.fpscr = in.u32();
    const uint32_t tpidruro = in.u32();
    const uint32_t tpidrurw = in.u32();
    SnapshotPoint point;
    point.in_kernel_call = in.b();
    point.kernel_call_nid = in.u32();
    point.wait.type = in.u32();
    point.wait.id = in.i32();
    point.wait.callbacks = in.b();
    point.at_boundary = in.b();
    point.boundary_result = in.u32();
    const uint32_t callback_count = static_cast<uint32_t>(in.count(sizeof(SceUID)));
    for (uint32_t i = 0; i < callback_count; i++)
        static_cast<void>(in.i32()); // the kernel adds the callbacks themselves
    if (!in.ok())
        return false;

    ThreadStatus restored_status;
    switch (static_cast<ThreadStatus>(saved_status)) {
    case ThreadStatus::dormant:
        restored_status = ThreadStatus::dormant;
        break;
    case ThreadStatus::running:
    case ThreadStatus::waiting:
        restored_status = ThreadStatus::running;
        break;
    default:
        in.fail(fmt::format("thread {} was saved in status {}", id, saved_status));
        return false;
    }

    const std::lock_guard<std::mutex> lock(mutex);
    load_context(*cpu, context);
    write_tpidruro(*cpu, tpidruro);
    write_tpidrurw(*cpu, tpidrurw);
    priority = saved_priority;
    affinity_mask = saved_affinity;
    returned_value = saved_returned_value;
    signal_pending = saved_signal_pending;
    last_vblank_waited = saved_last_vblank;
    notified_callbacks = saved_notified_callbacks;
    // Held until the whole state is back
    snapshot_hold = true;
    if (restored_status == ThreadStatus::running && point.in_kernel_call) {
        resume = [resume_call, point](ThreadState &thread) { resume_call(thread, point); };
        resume_nid = point.kernel_call_nid;
    }
    update_status(restored_status);
    return true;
}
