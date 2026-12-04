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

// Save states: the HLE modules' host state other than GXM (see modules/snapshot.h)

#include <modules/snapshot.h>

#include <audio/state.h>
#include <config/state.h>
#include <ctrl/state.h>
#include <dialog/state.h>
#include <display/state.h>
#include <emuenv/state.h>
#include <ime/state.h>
#include <io/functions.h>
#include <io/state.h>
#include <kernel/state.h>
#include <net/state.h>
#include <ngs/snapshot.h>
#include <ngs/state.h>
#include <touch/state.h>
#include <util/log.h>
#include <util/state_stream.h>

namespace modules_snapshot {

namespace {

constexpr uint32_t MODULES_SNAPSHOT_VERSION = 3;

void save_audio(EmuEnvState &emuenv, state::Writer &out) {
    AudioState &audio = emuenv.audio;
    const std::lock_guard<std::mutex> lock(audio.mutex);
    out.i32(audio.next_port_id);
    out.count(audio.out_ports.size());
    for (const auto &[id, port] : audio.out_ports) {
        out.i32(id);
        out.i32(port->type);
        out.i32(port->len);
        out.i32(port->freq);
        out.i32(port->mode);
        out.i32(port->left_channel_volume);
        out.i32(port->right_channel_volume);
        out.f32(port->volume);
    }
}

bool load_audio(EmuEnvState &emuenv, state::Reader &in) {
    AudioState &audio = emuenv.audio;
    const int next_port_id = in.i32();
    const uint32_t count = static_cast<uint32_t>(in.count(32));
    std::map<int, AudioOutPortPtr> ports;
    for (uint32_t i = 0; i < count && in.ok(); i++) {
        const int id = in.i32();
        const int type = in.i32();
        const int len = in.i32();
        const int freq = in.i32();
        const int mode = in.i32();
        const int left = in.i32();
        const int right = in.i32();
        const float volume = in.f32();
        if (!in.ok())
            break;
        // The port opens again (its queued sound is gone: a short silence at most)
        AudioOutPortPtr port = audio.open_port(mode == 0 ? 1 : 2, freq, len);
        if (!port) {
            LOG_WARN("Save state: audio port {} could not be opened again", id);
            continue;
        }
        port->type = type;
        port->len = len;
        port->freq = freq;
        port->mode = mode;
        port->left_channel_volume = left;
        port->right_channel_volume = right;
        audio.set_volume(*port, volume);
        ports[id] = port;
    }
    const std::lock_guard<std::mutex> lock(audio.mutex);
    audio.next_port_id = next_port_id;
    audio.out_ports = std::move(ports);
    return in.ok();
}

void save_display(EmuEnvState &emuenv, state::Writer &out) {
    DisplayState &display = emuenv.display;
    out.u64(display.vblank_count.load());
    out.u64(display.last_setframe_vblank_count.load());
    {
        const std::lock_guard<std::mutex> lock(display.display_info_mutex);
        out.pod(display.sce_frame);
        out.pod(display.next_rendered_frame);
    }
    out.u32(display.current_sync_object.load());
    out.count(display.vblank_callbacks.size());
    for (const auto &[uid, cb] : display.vblank_callbacks)
        out.i32(uid);
}

bool load_display(EmuEnvState &emuenv, state::Reader &in) {
    DisplayState &display = emuenv.display;
    display.vblank_count = in.u64();
    display.last_setframe_vblank_count = in.u64();
    {
        const std::lock_guard<std::mutex> lock(display.display_info_mutex);
        in.pod(display.sce_frame);
        in.pod(display.next_rendered_frame);
    }
    display.current_sync_object = in.u32();
    const uint32_t count = static_cast<uint32_t>(in.count(4));
    const std::lock_guard<std::mutex> lock(display.mutex);
    display.vblank_callbacks.clear();
    for (uint32_t i = 0; i < count && in.ok(); i++) {
        const SceUID uid = in.i32();
        if (const CallbackPtr cb = emuenv.kernel.objects.find<Callback>(uid))
            display.vblank_callbacks[uid] = cb;
    }
    return in.ok();
}

void save_input(EmuEnvState &emuenv, state::Writer &out) {
    CtrlState &ctrl = emuenv.ctrl;
    {
        const std::lock_guard<std::mutex> lock(ctrl.mutex);
        out.u32(static_cast<uint32_t>(ctrl.input_mode));
        out.u32(static_cast<uint32_t>(ctrl.input_mode_ext));
        for (const uint64_t vcount : ctrl.last_vcount)
            out.u64(vcount);
    }
    TouchState &touch = emuenv.touch;
    for (const auto mode : touch.touch_mode)
        out.u32(static_cast<uint32_t>(mode));
    for (const uint64_t vcount : touch.last_vcount)
        out.u64(vcount);
}

bool load_input(EmuEnvState &emuenv, state::Reader &in) {
    CtrlState &ctrl = emuenv.ctrl;
    {
        const std::lock_guard<std::mutex> lock(ctrl.mutex);
        ctrl.input_mode = static_cast<SceCtrlPadInputMode>(in.u32());
        ctrl.input_mode_ext = static_cast<SceCtrlPadInputMode>(in.u32());
        for (uint64_t &vcount : ctrl.last_vcount)
            vcount = in.u64();
    }
    TouchState &touch = emuenv.touch;
    for (auto &mode : touch.touch_mode)
        mode = static_cast<SceTouchSamplingState>(in.u32());
    for (uint64_t &vcount : touch.last_vcount)
        vcount = in.u64();
    return in.ok();
}

void save_net(EmuEnvState &emuenv, state::Writer &out) {
    out.b(emuenv.net.inited);
    out.i32(emuenv.net.state);
    out.b(emuenv.netctl.inited);
    for (const auto &callback : emuenv.netctl.callbacks)
        out.pod(callback);
}

bool load_net(EmuEnvState &emuenv, state::Reader &in) {
    emuenv.net.inited = in.b();
    emuenv.net.state = in.i32();
    emuenv.netctl.inited = in.b();
    for (auto &callback : emuenv.netctl.callbacks)
        in.pod(callback);
    if (in.ok() && emuenv.netctl.inited)
        parts::netctl_restart(emuenv, emuenv.main_thread_id);
    return in.ok();
}

} // namespace

bool modules_ready(EmuEnvState &emuenv, std::string &why) {
    if (parts::avplayer_in_use(emuenv)) {
        why = "a video is playing";
        return false;
    }
    if (!parts::videodec_ready(emuenv)) {
        why = "the video decoder history is too large to save";
        return false;
    }
    if (!emuenv.net.socks.empty() || !emuenv.net.epolls.empty()) {
        why = "the game has a network connection open";
        return false;
    }
    // sceNetCtlInit starts the ad hoc thread in every game that uses netctl; it only matters once a
    // session was started (it then waits on nothing and has peers)
    if (emuenv.netctl.adhocCondVarReady || emuenv.netctl.adhocState != SCE_NET_CTL_STATE_DISCONNECTED) {
        why = "the game is in an ad hoc session";
        return false;
    }
    {
        const std::lock_guard<std::recursive_mutex> lock(emuenv.common_dialog.mutex);
        if (emuenv.common_dialog.status != SCE_COMMON_DIALOG_STATUS_NONE) {
            why = "a system dialog is open";
            return false;
        }
    }
    if (emuenv.ime.state) {
        why = "the on-screen keyboard is open";
        return false;
    }
    return ngs::snapshot_ready(emuenv.ngs, why);
}

void modules_save(EmuEnvState &emuenv, state::Writer &out) {
    const size_t section = out.begin_section(state::tag("MODS"), MODULES_SNAPSHOT_VERSION);
    parts::sysmem_save(emuenv, out);
    parts::fiber_save(emuenv, out);
    parts::audiodec_save(emuenv, out);
    parts::videodec_save(emuenv, out);
    parts::sharedfb_save(emuenv, out);
    parts::mjpeg_save(emuenv, out);
    io_snapshot_save(emuenv.io, out);
    save_audio(emuenv, out);
    save_display(emuenv, out);
    save_input(emuenv, out);
    save_net(emuenv, out);
    ngs::save_snapshot(emuenv.ngs, emuenv.mem, out);
    out.end_section(section);
}

bool modules_load(EmuEnvState &emuenv, state::Reader &in) {
    const auto section = in.next_section();
    if (!section || section->tag != state::tag("MODS") || (section->version != 2 && section->version != MODULES_SNAPSHOT_VERSION)) {
        in.fail("the state has no module part this version can read");
        return false;
    }
    const bool ok = parts::sysmem_load(emuenv, in)
        && parts::fiber_load(emuenv, in)
        && parts::audiodec_load(emuenv, in)
        && parts::videodec_load(emuenv, in, section->version >= 3)
        && parts::sharedfb_load(emuenv, in)
        && parts::mjpeg_load(emuenv, in)
        && io_snapshot_load(emuenv.io, in, section->version >= 3)
        && load_audio(emuenv, in)
        && load_display(emuenv, in)
        && load_input(emuenv, in)
        && load_net(emuenv, in)
        && ngs::load_snapshot(emuenv.ngs, emuenv.mem, in, emuenv.cfg.current_config.ngs_enable);
    return ok && in.finish_section(*section);
}

} // namespace modules_snapshot
