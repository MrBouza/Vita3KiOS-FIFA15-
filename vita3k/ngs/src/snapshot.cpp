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

// Save states: the NGS audio engine (see ngs/snapshot.h)

#include <ngs/snapshot.h>

#include <ngs/modules/atrac9.h>
#include <ngs/modules/envelope.h>
#include <ngs/modules/player.h>
#include <ngs/state.h>
#include <ngs/system.h>

#include <mem/state.h>
#include <util/log.h>
#include <util/state_stream.h>

#include <map>
#include <mutex>

namespace ngs {

namespace {

constexpr uint32_t NGS_SNAPSHOT_VERSION = 1;

// The kinds of logical state a module can keep
enum class LogicalKind : uint8_t {
    None = 0,
    Atrac9 = 1,
    Player = 2,
    Envelope = 3,
};

template <typename T>
Address guest_address(T *host, const MemState &mem) {
    return host ? Ptr<T>(host, mem).address() : 0;
}

template <typename T>
T *host_pointer(Address address, const MemState &mem) {
    return address ? Ptr<T>(address).get(mem) : nullptr;
}

void save_blocks(const MemspaceBlockAllocator &allocator, state::Writer &out) {
    out.u32(static_cast<uint32_t>(allocator.blocks.size()));
    for (const auto &block : allocator.blocks) {
        out.u32(block.size);
        out.u32(block.offset);
        out.b(block.free);
    }
}

bool load_blocks(MemspaceBlockAllocator &allocator, state::Reader &in) {
    const uint32_t count = static_cast<uint32_t>(in.count(9));
    allocator.blocks.clear();
    allocator.blocks.reserve(count);
    for (uint32_t i = 0; i < count && in.ok(); i++) {
        MemspaceBlockAllocator::Block block{};
        block.size = in.u32();
        block.offset = in.u32();
        block.free = in.b();
        allocator.blocks.push_back(block);
    }
    return in.ok();
}

void save_queue(const PCMFrameQueue &queue, state::Writer &out) {
    out.pods(queue.samples);
    out.u32(queue.read_offset_frames);
}

void load_queue(PCMFrameQueue &queue, state::Reader &in) {
    queue.samples = in.pods<float>();
    queue.read_offset_frames = in.u32();
    if (queue.read_offset_frames > queue.total_frames())
        queue.read_offset_frames = queue.total_frames();
}

void save_resampler(const StereoRateResamplerLogicalState &resampler, state::Writer &out) {
    save_queue(resampler.input_history, out);
    out.b(resampler.needs_reset);
}

void load_resampler(StereoRateResamplerLogicalState &resampler, state::Reader &in) {
    load_queue(resampler.input_history, in);
    resampler.needs_reset = in.b();
}

void save_logical(const ModuleData &data, state::Writer &out) {
    if (const auto *at9 = dynamic_cast<const Atrac9LogicalState *>(data.logical_state.get())) {
        out.u8(static_cast<uint8_t>(LogicalKind::Atrac9));
        save_queue(at9->decoded_pcm, out);
        save_resampler(at9->rate_resampler, out);
        out.bytes(at9->superframe_staging);
        out.pod(at9->current_loop_count);
        out.u32(at9->decoder_config);
        out.pod(at9->saved_state);
    } else if (const auto *player = dynamic_cast<const PlayerLogicalState *>(data.logical_state.get())) {
        out.u8(static_cast<uint8_t>(LogicalKind::Player));
        save_queue(player->decoded_pcm, out);
        save_resampler(player->rate_resampler, out);
        out.bytes(player->adpcm_buffer);
        out.pod(player->current_loop_count);
        out.pod(player->adpcm_history);
    } else if (const auto *envelope = dynamic_cast<const EnvelopeLogicalState *>(data.logical_state.get())) {
        out.u8(static_cast<uint8_t>(LogicalKind::Envelope));
        out.i32(envelope->current_point);
        out.pod(envelope->position_in_segment_ms);
        out.pod(envelope->total_position_ms);
    } else {
        out.u8(static_cast<uint8_t>(LogicalKind::None));
    }
}

bool load_logical(ModuleData &data, state::Reader &in) {
    const auto kind = static_cast<LogicalKind>(in.u8());
    if (!in.ok())
        return false;
    // The module made its logical state of the right kind already (initialize_voice_data)
    switch (kind) {
    case LogicalKind::None:
        return true;
    case LogicalKind::Atrac9: {
        auto *at9 = dynamic_cast<Atrac9LogicalState *>(data.logical_state.get());
        if (!at9) {
            in.fail("an NGS voice of the state holds other modules than this version makes");
            return false;
        }
        load_queue(at9->decoded_pcm, in);
        load_resampler(at9->rate_resampler, in);
        at9->superframe_staging = in.bytes();
        in.pod(at9->current_loop_count);
        at9->decoder_config = in.u32();
        in.pod(at9->saved_state);
        return in.ok();
    }
    case LogicalKind::Player: {
        auto *player = dynamic_cast<PlayerLogicalState *>(data.logical_state.get());
        if (!player) {
            in.fail("an NGS voice of the state holds other modules than this version makes");
            return false;
        }
        load_queue(player->decoded_pcm, in);
        load_resampler(player->rate_resampler, in);
        player->adpcm_buffer = in.bytes();
        in.pod(player->current_loop_count);
        in.pod(player->adpcm_history);
        return in.ok();
    }
    case LogicalKind::Envelope: {
        auto *envelope = dynamic_cast<EnvelopeLogicalState *>(data.logical_state.get());
        if (!envelope) {
            in.fail("an NGS voice of the state holds other modules than this version makes");
            return false;
        }
        envelope->current_point = in.i32();
        in.pod(envelope->position_in_segment_ms);
        in.pod(envelope->total_position_ms);
        return in.ok();
    }
    }
    in.fail("an NGS module of the state is of a kind this version doesn't know");
    return false;
}

void save_voice(const Voice &voice, const MemState &mem, state::Writer &out) {
    out.u32(static_cast<uint32_t>(voice.state));
    out.b(voice.is_pending);
    out.b(voice.is_paused);
    out.b(voice.is_keyed_off);
    out.u32(voice.frame_count);
    for (const auto &port : voice.patches) {
        out.u32(static_cast<uint32_t>(port.size()));
        for (const Ptr<Patch> &patch : port)
            out.u32(patch.address());
    }
    out.u32(static_cast<uint32_t>(voice.inputs.inputs.size()));
    for (const auto &input : voice.inputs.inputs)
        out.bytes(input);
    out.u32(voice.finished_callback.address());
    out.u32(voice.finished_callback_user_data.address());

    out.u32(static_cast<uint32_t>(voice.datas.size()));
    for (const ModuleData &data : voice.datas) {
        out.u32(data.callback.address());
        out.u32(data.user_data.address());
        out.b(data.is_bypassed);
        out.bytes(data.guest_state_data);
        out.u32(data.info.data.address());
        out.u32(data.info.size);
        out.bytes(data.last_info);
        out.u8(data.flags);
        save_logical(data, out);
    }
}

bool load_voice(Voice &voice, Rack &rack, state::Reader &in) {
    voice.state = static_cast<VoiceState>(in.u32());
    voice.is_pending = in.b();
    voice.is_paused = in.b();
    voice.is_keyed_off = in.b();
    voice.frame_count = in.u32();
    for (auto &port : voice.patches) {
        const uint32_t count = static_cast<uint32_t>(in.count(4));
        port.assign(count, Ptr<Patch>());
        for (uint32_t i = 0; i < count && in.ok(); i++)
            port[i] = Ptr<Patch>(in.u32());
    }
    const uint32_t input_count = static_cast<uint32_t>(in.count(8));
    voice.inputs.inputs.resize(input_count);
    for (uint32_t i = 0; i < input_count && in.ok(); i++)
        voice.inputs.inputs[i] = in.bytes();
    voice.finished_callback = Ptr<void>(in.u32());
    voice.finished_callback_user_data = Ptr<void>(in.u32());
    for (auto &product : voice.products)
        product = {};

    const uint32_t data_count = static_cast<uint32_t>(in.count(16));
    if (!in.ok())
        return false;
    if (data_count != voice.datas.size() || data_count != rack.modules.size()) {
        in.fail("an NGS voice of the state holds other modules than this version makes");
        return false;
    }
    for (uint32_t i = 0; i < data_count && in.ok(); i++) {
        ModuleData &data = voice.datas[i];
        data.parent = &voice;
        data.index = i;
        rack.modules[i]->initialize_voice_data(data);
        data.callback = Ptr<void>(in.u32());
        data.user_data = Ptr<void>(in.u32());
        data.is_bypassed = in.b();
        data.guest_state_data = in.bytes();
        data.info.data = Ptr<void>(in.u32());
        data.info.size = in.u32();
        data.last_info = in.bytes();
        data.flags = in.u8();
        if (!load_logical(data, in))
            return false;
    }
    return in.ok();
}

} // namespace

bool snapshot_ready(State &ngs, std::string &why) {
    for (System *system : ngs.systems) {
        std::unique_lock<std::recursive_mutex> lock(system->voice_scheduler.mutex, std::try_to_lock);
        if (!lock.owns_lock() || system->voice_scheduler.is_updating) {
            why = "the game's audio is updating";
            return false;
        }
        if (!system->voice_scheduler.operations_pending.empty()) {
            why = "the game is releasing audio voices";
            return false;
        }
    }
    return true;
}

void save_snapshot(State &ngs, const MemState &mem, state::Writer &out) {
    const size_t section = out.begin_section(state::tag("NGS "), NGS_SNAPSHOT_VERSION);
    // The objects keep their place in the guest's memory pools: they must keep their size too
    out.u32(sizeof(System));
    out.u32(sizeof(Rack));
    out.u32(sizeof(Voice));
    out.u32(sizeof(Patch));
    out.u32(ngs.definitions.address());

    out.u32(static_cast<uint32_t>(ngs.systems.size()));
    for (System *system : ngs.systems) {
        const std::lock_guard<std::recursive_mutex> lock(system->voice_scheduler.mutex);
        out.u32(guest_address(system, mem));
        out.u32(system->memspace.address());
        save_blocks(system->allocator, out);
        out.i32(system->max_voices);
        out.i32(system->granularity);
        out.i32(system->sample_rate);

        // Racks (some slots are empty)
        out.u32(static_cast<uint32_t>(system->racks.size()));
        for (Rack *rack : system->racks) {
            out.u32(guest_address(rack, mem));
            if (!rack)
                continue;
            out.u32(rack->memspace.address());
            save_blocks(rack->allocator, out);
            out.u32(guest_address(rack->vdef, mem));
            out.i32(rack->channels_per_voice);
            out.i32(rack->max_patches_per_input);
            out.i32(rack->patches_per_output);
            out.u32(static_cast<uint32_t>(rack->voices.size()));
            for (const Ptr<Voice> &voice : rack->voices) {
                out.u32(voice.address());
                save_voice(*voice.get(mem), mem, out);
            }
        }

        // The voices queued to play, in their order
        out.u32(static_cast<uint32_t>(system->voice_scheduler.queue.size()));
        for (Voice *voice : system->voice_scheduler.queue)
            out.u32(guest_address(voice, mem));
    }
    out.end_section(section);
}

bool load_snapshot(State &ngs, const MemState &mem, state::Reader &in, bool ngs_enabled) {
    const auto section = in.next_section();
    if (!section || section->tag != state::tag("NGS ") || section->version != NGS_SNAPSHOT_VERSION) {
        in.fail("the state has no audio engine part this version can read");
        return false;
    }
    const uint32_t system_size = in.u32();
    const uint32_t rack_size = in.u32();
    const uint32_t voice_size = in.u32();
    const uint32_t patch_size = in.u32();
    const Address definitions = in.u32();
    const uint32_t system_count = static_cast<uint32_t>(in.count(4));
    if (!in.ok())
        return false;
    if (system_count == 0)
        return in.finish_section(*section);
    if (!ngs_enabled) {
        in.fail("the game's audio engine is turned off in the settings, and the state uses it");
        return false;
    }
    if (system_size != sizeof(System) || rack_size != sizeof(Rack) || voice_size != sizeof(Voice) || patch_size != sizeof(Patch)) {
        in.fail("the state was made by another version of the audio engine");
        return false;
    }
    if (definitions)
        ngs.definitions = Ptr<VoiceDefinition>(definitions);

    ngs.systems.clear();
    for (uint32_t s = 0; s < system_count && in.ok(); s++) {
        const Address system_address = in.u32();
        const Address system_memspace = in.u32();
        if (!system_address) {
            in.fail("an NGS system of the state has no place in memory");
            return false;
        }
        // The guest bytes hold the system's old host parts: they are built again, not destroyed
        System *system = new (host_pointer<System>(system_address, mem)) System(Ptr<void>(system_memspace), 0);
        ngs.systems.push_back(system);
        if (!load_blocks(system->allocator, in))
            return false;
        system->max_voices = in.i32();
        system->granularity = in.i32();
        system->sample_rate = in.i32();

        const uint32_t rack_count = static_cast<uint32_t>(in.count(4));
        system->racks.assign(rack_count, nullptr);
        std::map<Address, Voice *> voices;
        for (uint32_t r = 0; r < rack_count && in.ok(); r++) {
            const Address rack_address = in.u32();
            if (!rack_address)
                continue;
            const Address rack_memspace = in.u32();
            Rack *rack = new (host_pointer<Rack>(rack_address, mem)) Rack(system, Ptr<void>(rack_memspace), 0);
            system->racks[r] = rack;
            if (!load_blocks(rack->allocator, in))
                return false;
            rack->vdef = host_pointer<VoiceDefinition>(in.u32(), mem);
            rack->channels_per_voice = in.i32();
            rack->max_patches_per_input = in.i32();
            rack->patches_per_output = in.i32();
            if (!in.ok())
                return false;
            if (rack->vdef)
                apply_voice_definition(rack->vdef, rack->modules);
            else
                rack->modules.clear();

            const uint32_t voice_count = static_cast<uint32_t>(in.count(4));
            rack->voices.assign(voice_count, Ptr<Voice>());
            for (uint32_t v = 0; v < voice_count && in.ok(); v++) {
                const Address voice_address = in.u32();
                if (!voice_address) {
                    in.fail("an NGS voice of the state has no place in memory");
                    return false;
                }
                rack->voices[v] = Ptr<Voice>(voice_address);
                Voice *voice = new (host_pointer<Voice>(voice_address, mem)) Voice();
                voice->init(rack);
                if (!load_voice(*voice, *rack, in))
                    return false;
                voices[voice_address] = voice;
            }
        }

        const uint32_t queued = static_cast<uint32_t>(in.count(4));
        system->voice_scheduler.queue.clear();
        for (uint32_t q = 0; q < queued && in.ok(); q++) {
            const auto found = voices.find(in.u32());
            if (found == voices.end()) {
                in.fail("the audio engine's play queue names a voice the state doesn't have");
                return false;
            }
            system->voice_scheduler.queue.push_back(found->second);
        }
    }
    return in.ok() && in.finish_section(*section);
}

} // namespace ngs
