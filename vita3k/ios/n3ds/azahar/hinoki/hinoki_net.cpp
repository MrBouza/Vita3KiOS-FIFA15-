// Hinoki: 3DS online play through Azahar's multiplayer rooms.
//
// A 3DS game's local wireless (download play, local multiplayer) goes through a room: one player hosts
// it (Azahar's room server runs inside Hinoki) and the others join it by address. Players on the same
// Wi-Fi join with the host's local address; over the internet the host's router has to forward the
// port. The same rooms as Azahar and Citra on other devices: a phone can join a room a PC hosts.
//
// Based on Azahar's Android frontend (src/android/app/src/main/jni/multiplayer.cpp).

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <deque>
#include <mutex>
#include <random>
#include <string>
#include <thread>

#include <fmt/format.h>

#include "common/file_util.h"
#include "common/logging/log.h"
#include "network/network.h"
#include "network/room.h"
#include "network/room_member.h"
#include "network/verify_user.h"

#include "hinoki_azahar.h"

namespace {

// init, host, join and leave. Held while Azahar's network thread is joined (Leave), so the callbacks
// that thread runs must never take it: they use g_event_mutex only
std::mutex g_net_mutex;
bool g_net_ready = false;
std::mutex g_event_mutex; // g_events, g_next_event, g_last_error

// What happened in the room, for the app to show: joins, leaves, chat, errors. Numbered so the app
// shows each one once.
struct NetEvent {
    unsigned id;
    std::string kind; // "join", "leave", "kicked", "banned", "chat", "error", "joined"
    std::string text;
};
std::deque<NetEvent> g_events;
unsigned g_next_event = 1;
std::string g_last_error;

void add_event(std::string kind, std::string text) {
    std::scoped_lock lock{g_event_mutex};
    g_events.push_back({g_next_event++, std::move(kind), std::move(text)});
    while (g_events.size() > 40)
        g_events.pop_front();
}

void clear_error() {
    std::scoped_lock lock{g_event_mutex};
    g_last_error.clear();
}

std::string last_error() {
    std::scoped_lock lock{g_event_mutex};
    return g_last_error;
}

const char* error_key(Network::RoomMember::Error error) {
    using E = Network::RoomMember::Error;
    switch (error) {
    case E::LostConnection:
        return "lost_connection";
    case E::HostKicked:
        return "kicked";
    case E::NameCollision:
        return "name_taken";
    case E::MacCollision:
    case E::ConsoleIdCollision:
        return "console_taken";
    case E::WrongVersion:
        return "wrong_version";
    case E::WrongPassword:
        return "wrong_password";
    case E::CouldNotConnect:
        return "could_not_connect";
    case E::RoomIsFull:
        return "room_full";
    case E::HostBanned:
        return "banned";
    case E::PermissionDenied:
        return "permission_denied";
    case E::NoSuchUser:
        return "no_such_user";
    case E::UnknownError:
    default:
        return "unknown";
    }
}

// This install's console ID for rooms (a room refuses two players with the same one): random, kept in
// the core's folder. Not the emulated console's own ID, which needs a running game.
std::string console_id_hash() {
    const std::string path = FileUtil::GetUserPath(FileUtil::UserPath::UserDir) + "hinoki_room_id.txt";
    std::string id;
    FileUtil::ReadFileToString(true, path, id);
    id.erase(std::remove_if(id.begin(), id.end(), [](char c) { return !std::isxdigit(static_cast<unsigned char>(c)); }),
             id.end());
    if (id.size() != 32) {
        std::random_device device;
        std::mt19937_64 random{(static_cast<u64>(device()) << 32) ^ device()};
        id = fmt::format("{:016x}{:016x}", random(), random());
        FileUtil::WriteStringToFile(true, path, id);
    }
    return id;
}

// Called with g_net_mutex held
bool init_locked() {
    if (g_net_ready)
        return true;
    if (!Network::Init()) {
        LOG_ERROR(Network, "Online play: the network could not start");
        return false;
    }
    g_net_ready = true;
    if (auto member = Network::GetRoomMember().lock()) {
        // (callbacks come on the network thread; add_event takes the lock itself)
        member->BindOnStateChanged([](const Network::RoomMember::State& state) {
            if (state == Network::RoomMember::State::Joined || state == Network::RoomMember::State::Moderator)
                add_event("joined", "");
        });
        member->BindOnError([](const Network::RoomMember::Error& error) {
            const char* key = error_key(error);
            {
                std::scoped_lock lock{g_event_mutex};
                g_last_error = key;
            }
            LOG_WARNING(Network, "Online play: {}", key);
            add_event("error", key);
        });
        member->BindOnStatusMessageReceived([](const Network::StatusMessageEntry& status) {
            switch (status.type) {
            case Network::IdMemberJoin:
                add_event("join", status.nickname);
                break;
            case Network::IdMemberLeave:
                add_event("leave", status.nickname);
                break;
            case Network::IdMemberKicked:
                add_event("kicked", status.nickname);
                break;
            case Network::IdMemberBanned:
                add_event("banned", status.nickname);
                break;
            default:
                break;
            }
        });
        member->BindOnChatMessageRecieved([](const Network::ChatEntry& chat) {
            add_event("chat", chat.nickname + ": " + chat.message);
        });
    }
    return true;
}

bool in_room(const Network::RoomMember& member) {
    const auto state = member.GetState();
    return state == Network::RoomMember::State::Joined || state == Network::RoomMember::State::Moderator;
}

char* copy(const std::string& text) {
    char* out = static_cast<char*>(std::malloc(text.size() + 1));
    if (out)
        std::memcpy(out, text.c_str(), text.size() + 1);
    return out;
}

std::string json_escape(const std::string& text) {
    std::string out;
    out.reserve(text.size() + 8);
    for (const char c : text) {
        switch (c) {
        case '"':
            out += "\\\"";
            break;
        case '\\':
            out += "\\\\";
            break;
        case '\n':
            out += "\\n";
            break;
        case '\r':
        case '\t':
            out += ' ';
            break;
        default:
            if (static_cast<unsigned char>(c) < 0x20)
                out += ' ';
            else
                out += c;
        }
    }
    return out;
}

// Waits up to `tenths` tenths of a second for the member to be in the room or to have failed
bool wait_joined(Network::RoomMember& member, int tenths) {
    for (int i = 0; i < tenths; i++) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        if (in_room(member))
            return true;
        const auto state = member.GetState();
        if (state != Network::RoomMember::State::Joining && i >= 2)
            return false; // refused: the error callback has the reason
    }
    return in_room(member);
}

} // namespace

extern "C" {

char* azh_net_host(const char* nickname, int port, const char* password, const char* room_name, int max_players,
                   const char* game_name, unsigned long long game_id) {
    std::unique_lock lock{g_net_mutex};
    if (!init_locked())
        return copy("network");
    auto member = Network::GetRoomMember().lock();
    auto room = Network::GetRoom().lock();
    if (!member || !room)
        return copy("network");
    if (member->GetState() == Network::RoomMember::State::Joining || member->IsConnected())
        return copy("already_in_room");
    const std::string nick = nickname ? nickname : "";
    std::string name = room_name && *room_name ? room_name : nick + "'s room";
    if (name.size() < 3)
        name += " room";
    if (name.size() > 20)
        name.resize(20);
    const u16 room_port = static_cast<u16>(std::clamp(port, 1024, 65535));
    clear_error();
    if (!room->Create(name, "", "", room_port, password ? password : "",
                      static_cast<u32>(std::clamp(max_players, 2, 16)), nick, game_name ? game_name : "", game_id,
                      std::make_unique<Network::VerifyUser::NullBackend>(), {})) {
        LOG_ERROR(Network, "Online play: could not open a room on port {}", room_port);
        return copy("create_failed");
    }
    LOG_INFO(Network, "Online play: hosting \"{}\" on port {}", name, room_port);
    // the room's own thread needs a moment before it answers
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    const std::string id = console_id_hash();
    lock.unlock(); // (other calls can go on while we wait)
    member->Join(nick, id, "127.0.0.1", room_port, 0, Network::NoPreferredMac, password ? password : "");
    if (wait_joined(*member, 20))
        return nullptr;
    lock.lock();
    room->Destroy();
    const std::string error = last_error();
    return copy(error.empty() ? "create_failed" : error);
}

char* azh_net_join(const char* nickname, const char* address, int port, const char* password) {
    std::unique_lock lock{g_net_mutex};
    if (!init_locked())
        return copy("network");
    auto member = Network::GetRoomMember().lock();
    if (!member)
        return copy("network");
    if (member->GetState() == Network::RoomMember::State::Joining || member->IsConnected())
        return copy("already_in_room");
    if (!address || !*address)
        return copy("could_not_connect");
    clear_error();
    const std::string id = console_id_hash();
    lock.unlock();
    LOG_INFO(Network, "Online play: joining {}:{}", address, port);
    member->Join(nickname ? nickname : "", id, address, static_cast<u16>(std::clamp(port, 1, 65535)), 0,
                 Network::NoPreferredMac, password ? password : "");
    // (a room across the internet can take a few seconds to answer)
    if (wait_joined(*member, 60))
        return nullptr;
    lock.lock();
    if (member->GetState() == Network::RoomMember::State::Joining)
        member->Leave();
    const std::string error = last_error();
    return copy(error.empty() ? "could_not_connect" : error);
}

void azh_net_leave(void) {
    std::scoped_lock lock{g_net_mutex};
    if (!g_net_ready)
        return;
    if (auto member = Network::GetRoomMember().lock()) {
        if (member->IsConnected() || member->GetState() == Network::RoomMember::State::Joining)
            member->Leave();
    }
    if (auto room = Network::GetRoom().lock()) {
        if (room->GetState() == Network::Room::State::Open)
            room->Destroy();
    }
    {
        std::scoped_lock events_lock{g_event_mutex};
        g_events.clear();
    }
    LOG_INFO(Network, "Online play: left the room");
}

void azh_net_chat(const char* message) {
    if (!message || !*message)
        return;
    std::scoped_lock lock{g_net_mutex};
    if (!g_net_ready)
        return;
    if (auto member = Network::GetRoomMember().lock()) {
        if (in_room(*member))
            member->SendChatMessage(std::string(message).substr(0, 500));
    }
}

void azh_net_game(const char* game_name, unsigned long long game_id) {
    std::scoped_lock lock{g_net_mutex};
    if (!g_net_ready)
        return;
    if (auto member = Network::GetRoomMember().lock()) {
        if (in_room(*member))
            member->SendGameInfo(Network::GameInfo{game_name ? game_name : "", game_id});
    }
}

char* azh_net_status_json(unsigned after_event) {
    std::scoped_lock lock{g_net_mutex};
    std::string state = "idle";
    bool hosting = false;
    std::string room_name;
    unsigned slots = 0;
    std::string members;
    if (g_net_ready) {
        if (auto member = Network::GetRoomMember().lock()) {
            switch (member->GetState()) {
            case Network::RoomMember::State::Joining:
                state = "joining";
                break;
            case Network::RoomMember::State::Joined:
                state = "joined";
                break;
            case Network::RoomMember::State::Moderator:
                state = "moderator";
                break;
            default:
                break;
            }
            if (in_room(*member)) {
                const auto info = member->GetRoomInformation();
                room_name = info.name;
                slots = info.member_slots;
                const auto list = member->GetMemberInformation(); // a copy
                for (const auto& m : list) {
                    if (!members.empty())
                        members += ',';
                    members += fmt::format("{{\"name\":\"{}\",\"game\":\"{}\"}}", json_escape(m.nickname),
                                           json_escape(m.game_info.name));
                }
            }
        }
        if (auto room = Network::GetRoom().lock())
            hosting = room->GetState() == Network::Room::State::Open;
    }
    std::string events;
    std::scoped_lock events_lock{g_event_mutex};
    const std::string error = g_last_error;
    for (const auto& e : g_events) {
        if (e.id <= after_event)
            continue;
        if (!events.empty())
            events += ',';
        events += fmt::format("{{\"id\":{},\"kind\":\"{}\",\"text\":\"{}\"}}", e.id, e.kind, json_escape(e.text));
    }
    return copy(fmt::format("{{\"state\":\"{}\",\"hosting\":{},\"room\":\"{}\",\"slots\":{},\"members\":[{}],"
                            "\"error\":\"{}\",\"events\":[{}]}}",
                            state, hosting ? "true" : "false", json_escape(room_name), slots, members,
                            json_escape(error), events));
}

} // extern "C"
