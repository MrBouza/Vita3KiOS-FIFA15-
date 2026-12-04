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

#include <codec/state.h>

#include <util/log.h>
#include <util/state_stream.h>

extern "C" {
#include <libavcodec/avcodec.h>
}

#include <algorithm>
#include <cassert>
#include <limits>

void copy_yuv_data_from_frame(AVFrame *frame, uint8_t *dest, const uint32_t width, const uint32_t height, bool is_p3) {
    // The buffer can be larger than the picture (games pass their maximum size until a picture reports
    // its own): copy only what the picture has, so rows past its end are never read (from Vita3K-Plus)
    const uint32_t copy_width = std::min(width, static_cast<uint32_t>(std::max(frame->width, 0)));
    const uint32_t copy_height = std::min(height, static_cast<uint32_t>(std::max(frame->height, 0)));
    for (size_t i = 0; i < copy_height; i++)
        memcpy(dest + i * width, &frame->data[0][frame->linesize[0] * i], copy_width);

    uint8_t *const chroma = dest + static_cast<size_t>(width) * height;
    if (is_p3) {
        const size_t uv_pitch = width / 2;
        uint8_t *const v_plane = chroma + uv_pitch * (height / 2);
        for (size_t i = 0; i < copy_height / 2; i++) {
            memcpy(chroma + i * uv_pitch, &frame->data[1][frame->linesize[1] * i], copy_width / 2);
            memcpy(v_plane + i * uv_pitch, &frame->data[2][frame->linesize[2] * i], copy_width / 2);
        }
    } else {
        // p2 format, U and V are interleaved
        const size_t uv_pitch = 2 * (width / 2);
        for (size_t i = 0; i < copy_height / 2; i++) {
            const uint8_t *src_u = &frame->data[1][frame->linesize[1] * i];
            const uint8_t *src_v = &frame->data[2][frame->linesize[2] * i];
            uint8_t *row = chroma + i * uv_pitch;
            for (size_t j = 0; j < copy_width / 2; j++) {
                row[0] = src_u[j];
                row[1] = src_v[j];
                row += 2;
            }
        }
    }
}

uint32_t H264DecoderState::buffer_size(DecoderSize size) {
    return size.width * size.height * 3 / 2;
}

uint32_t H264DecoderState::get(DecoderQuery query) {
    switch (query) {
    case DecoderQuery::WIDTH: return context->width;
    case DecoderQuery::HEIGHT: return context->height;
    default: return 0;
    }
}

namespace {

constexpr size_t max_replay_size = 8 * 1024 * 1024;
constexpr size_t replay_entry_size = 3 * sizeof(uint64_t);

} // namespace

void H264DecoderState::remember(const uint8_t *data, uint32_t size) {
    if (!replay_available)
        return;
    const size_t cost = replay_entry_size + size;
    if (cost > max_replay_size - replay_size) {
        replay_available = false;
        replay.clear();
        return;
    }
    auto &entry = replay.emplace_back(AccessUnit{ {}, pts, dts });
    if (size)
        entry.bytes.assign(data, data + size);
    replay_size += cost;
}

void H264DecoderState::save_snapshot(state::Writer &out) const {
    out.count(replay.size());
    for (const auto &entry : replay) {
        out.u64(entry.pts);
        out.u64(entry.dts);
        out.bytes(entry.bytes);
    }
    out.u32(width_in);
    out.u32(height_in);
    out.u32(width_out);
    out.u32(height_out);
    out.u64(pts_out);
    out.b(output_yuvp3);
    out.b(is_stopped);
}

bool H264DecoderState::load_snapshot(state::Reader &in) {
    const uint64_t count = in.count(replay_entry_size);
    if (count > max_replay_size / replay_entry_size) {
        in.fail("the video decoder has too many saved access units");
        return false;
    }
    for (uint64_t i = 0; i < count && in.ok(); ++i) {
        pts = in.u64();
        dts = in.u64();
        const auto bytes = in.bytes();
        if (!in.ok())
            break;
        const size_t cost = replay_entry_size + bytes.size();
        if (cost > max_replay_size - replay_size) {
            in.fail("the video decoder history is too large");
            return false;
        }
        if (bytes.empty())
            flush();
        else if (send(bytes.data(), static_cast<uint32_t>(bytes.size())))
            receive(nullptr);
    }
    width_in = in.u32();
    height_in = in.u32();
    width_out = in.u32();
    height_out = in.u32();
    pts_out = in.u64();
    output_yuvp3 = in.b();
    is_stopped = in.b();
    return in.ok();
}

void H264DecoderState::flush() {
    std::lock_guard<std::mutex> lock(codec_mutex);
    avcodec_flush_buffers(context);
    // FFmpeg retains parameter sets over a flush. Keep the earlier access units
    // and replay the flush in order so later frames still see those parameter sets.
    remember(nullptr, 0);
}

bool H264DecoderState::send(const uint8_t *data, uint32_t size) {
    std::lock_guard<std::mutex> lock(codec_mutex);
    if (!data || size == 0 || size > std::numeric_limits<int>::max() - AV_INPUT_BUFFER_PADDING_SIZE)
        return false;

    remember(data, size);
    int error = 0;

    std::vector<uint8_t> au_frame(size + AV_INPUT_BUFFER_PADDING_SIZE);
    memcpy(au_frame.data(), data, size);

    AVPacket *packet = av_packet_alloc();
    if (!packet) {
        LOG_ERROR("Error allocating H264 packet.");
        return false;
    }
    error = av_parser_parse2(
        parser, // AVCodecParserContext *s,
        context, // AVCodecContext *avctx,
        &packet->data, // uint8_t **poutbuf,
        &packet->size, // int *poutbuf_size,
        au_frame.data(), // const uint8_t *buf,
        size, // int buf_size,
        pts == ~0ull ? AV_NOPTS_VALUE : pts, // int64_t pts,
        dts == ~0ull ? AV_NOPTS_VALUE : dts, // int64_t dts,
        0 // int64_t pos
    );
    if (error < 0) {
        LOG_WARN("Error parsing H264 packet: {}.", codec_error_name(error));
        av_packet_free(&packet);
        return false;
    }

    packet->pts = parser->pts;
    packet->dts = parser->dts;

    error = avcodec_send_packet(context, packet);
    av_packet_free(&packet);
    if (error < 0) {
        LOG_WARN("Error sending H264 packet: {}.", codec_error_name(error));
        return false;
    }

    return true;
}

bool H264DecoderState::receive(uint8_t *data, DecoderSize *size) {
    std::lock_guard<std::mutex> lock(codec_mutex);
    AVFrame *frame = av_frame_alloc();
    if (!frame)
        return false;

    const int error = avcodec_receive_frame(context, frame);
    if (error < 0) {
        if (error != AVERROR(EAGAIN) && error != AVERROR_EOF)
            LOG_WARN("Error receiving H264 frame: {}.", codec_error_name(error));
        av_frame_free(&frame);
        return false;
    }

    if (data) {
        copy_yuv_data_from_frame(frame, data, width_in, height_in, output_yuvp3);
    }

    if (size) {
        *size = { { static_cast<uint32_t>(context->width), static_cast<uint32_t>(context->height) } };
    }

    width_out = frame->width;
    height_out = frame->height;

    pts_out = frame->pts;

    av_frame_free(&frame);
    return true;
}

void H264DecoderState::configure(void *options) {
    auto *opt = static_cast<H264DecoderOptions *>(options);

    pts = static_cast<uint64_t>(opt->pts_upper) << 32u | static_cast<uint64_t>(opt->pts_lower);
    dts = static_cast<uint64_t>(opt->dts_upper) << 32u | static_cast<uint64_t>(opt->dts_lower);
}

void H264DecoderState::set_res(const uint32_t width, const uint32_t height) {
    width_in = width;
    height_in = height;
}

void H264DecoderState::get_res(uint32_t &width, uint32_t &height) {
    width = width_out;
    height = height_out;
}

void H264DecoderState::get_pts(uint32_t &upper, uint32_t &lower) {
    upper = pts_out >> 32u;
    lower = pts_out & 0xFFFFFFFF;
}

void H264DecoderState::set_output_format(bool is_yuv_p3) {
    this->output_yuvp3 = is_yuv_p3;
}

H264DecoderState::H264DecoderState(uint32_t width, uint32_t height) {
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_H264);
    assert(codec);

    parser = av_parser_init(codec->id);
    assert(parser);
    parser->flags |= PARSER_FLAG_COMPLETE_FRAMES;

    context = avcodec_alloc_context3(codec);
    assert(context);
    context->width = width;
    context->height = height;

    int result = avcodec_open2(context, codec, nullptr);
    assert(result == 0);
}

H264DecoderState::~H264DecoderState() {
    av_parser_close(parser);
}
