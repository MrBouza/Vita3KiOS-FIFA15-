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

#ifdef __APPLE__
#include <TargetConditionals.h>
#endif
#include <util/log.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <Windows.h>
#endif

#include <spdlog/async.h>
#include <spdlog/details/file_helper.h>
#include <spdlog/sinks/base_sink.h>
#include <spdlog/sinks/basic_file_sink.h>
#include <spdlog/sinks/dup_filter_sink.h>
#include <spdlog/sinks/msvc_sink.h>
#ifdef __ANDROID__
#include <spdlog/sinks/android_sink.h>
#else
#include <spdlog/sinks/stdout_color_sinks.h>
#endif

#include <chrono>
#include <cstdlib>
#include <functional>
#include <iostream>
#include <mutex>
#include <vector>

namespace logging {

static const fs::path &LOG_FILE_NAME = "vita3k.log";
static const char *LOG_PATTERN = "%^[%H:%M:%S.%e] |%L| [%!]: %v%$";
static constexpr size_t ASYNC_LOG_QUEUE_SIZE = 65536;
static std::vector<spdlog::sink_ptr> sinks;
static std::once_flag s_async_logging_once;
static std::once_flag s_terminate_handler_once;
static std::terminate_handler s_previous_terminate = nullptr;

static std::function<void(std::string, int)> s_log_callback;
static std::mutex s_log_callback_mutex;

static void register_log_exception_handler();
static void rebuild_default_logger();

static void flush() {
    spdlog::details::registry::instance().flush_all();
}

static void terminate_handler() {
    try {
        auto eptr = std::current_exception();
        if (eptr) {
            std::rethrow_exception(eptr);
        } else {
            LOG_CRITICAL("Unhandled 'std::terminate()' call");
        }
    } catch (const std::exception &e) {
        LOG_CRITICAL("Unhandled C++ exception. {}", e.what());
    } catch (...) {
        LOG_CRITICAL("Unhandled C++ exception. UNKNOWN");
    }
    flush();
    if (s_previous_terminate)
        s_previous_terminate();
    std::abort();
}

// The log file, with a ceiling: a game or a bug that logs in a loop once grew a player's log to 7 GB.
// - At most LOG_LINES_PER_SECOND lines a second (beyond that a flood, not information): the rest is
//   counted and one line says how many were left out
// - At LOG_FILE_LIMIT the file stops growing: one line says so, and from then on only critical lines
//   (crashes) are written, into a small reserve so the lines that explain a crash still get in
// Identical lines in a row were already folded by the duplicate filter in front of it.
static constexpr size_t LOG_FILE_LIMIT = 64ull * 1024 * 1024;
static constexpr size_t LOG_CRITICAL_RESERVE = 1ull * 1024 * 1024;
static constexpr unsigned LOG_LINES_PER_SECOND = 2000;

template <typename Mutex>
class capped_file_sink final : public spdlog::sinks::base_sink<Mutex> {
public:
    explicit capped_file_sink(const spdlog::filename_t &path) {
        file.open(path, true);
    }

protected:
    void sink_it_(const spdlog::details::log_msg &msg) override {
        const bool critical = msg.level >= spdlog::level::critical;
        if (full && (!critical || written >= LOG_FILE_LIMIT + LOG_CRITICAL_RESERVE))
            return;
        // lines per second, critical ones always pass
        const auto second = std::chrono::duration_cast<std::chrono::seconds>(msg.time.time_since_epoch()).count();
        if (second != current_second) {
            if (dropped > 0)
                write_note(fmt::format("[log] {} lines left out in one second (a flood of messages)\n", dropped));
            current_second = second;
            lines_this_second = 0;
            dropped = 0;
        }
        if (!critical && ++lines_this_second > LOG_LINES_PER_SECOND) {
            dropped++;
            return;
        }
        spdlog::memory_buf_t formatted;
        spdlog::sinks::base_sink<Mutex>::formatter_->format(msg, formatted);
        if (!full && written + formatted.size() > LOG_FILE_LIMIT) {
            full = true;
            write_note(fmt::format("[log] the log reached its limit of {} MiB: from here on only crash lines are written\n", LOG_FILE_LIMIT >> 20));
            if (!critical)
                return;
        }
        file.write(formatted);
        written += formatted.size();
    }

    void flush_() override {
        if (dropped > 0) { // say so now: the app may be closed before the next second's first line
            write_note(fmt::format("[log] {} lines left out in one second (a flood of messages)\n", dropped));
            dropped = 0;
        }
        file.flush();
    }

private:
    void write_note(const std::string &text) {
        spdlog::memory_buf_t note;
        note.append(text.data(), text.data() + text.size());
        file.write(note);
        written += note.size();
    }

    spdlog::details::file_helper file;
    size_t written = 0;
    bool full = false;
    long long current_second = -1;
    unsigned lines_this_second = 0;
    unsigned dropped = 0;
};

template <typename Mutex>
class callback_sink final : public spdlog::sinks::base_sink<Mutex> {
protected:
    void sink_it_(const spdlog::details::log_msg &msg) override {
        std::function<void(std::string, int)> callback;
        {
            const std::lock_guard<std::mutex> lock(s_log_callback_mutex);
            callback = s_log_callback;
        }

        if (!callback)
            return;

        spdlog::memory_buf_t formatted;
        spdlog::sinks::base_sink<Mutex>::formatter_->format(msg, formatted);
        callback(fmt::to_string(formatted), static_cast<int>(msg.level));
    }

    void flush_() override {};
};

using callback_sink_mt = callback_sink<std::mutex>;

void set_log_callback(std::function<void(std::string, int)> cb) {
    const std::lock_guard<std::mutex> lock(s_log_callback_mutex);
    s_log_callback = std::move(cb);
}

ExitCode init(const Root &root_paths, bool use_stdout) {
    sinks.clear();
    if (use_stdout)
#ifdef __ANDROID__
        sinks.push_back(std::make_shared<spdlog::sinks::android_sink_mt>("Vita3K"));
#else
        sinks.push_back(std::make_shared<spdlog::sinks::stdout_color_sink_mt>());
#endif

#ifndef __ANDROID__
    sinks.push_back(std::make_shared<callback_sink_mt>());
#endif

    if (add_sink(root_paths.get_log_path() / LOG_FILE_NAME) != Success)
        return InitConfigFailed;

    spdlog::set_error_handler([](const std::string &msg) {
        std::cerr << "spdlog error: " << msg << std::endl;
        assert(0);
    });

#ifdef _WIN32
    // set console codepage to UTF-8
    SetConsoleOutputCP(65001);
    SetConsoleTitle("Vita3K PSVita Emulator");
#endif

#ifdef __ANDROID__
    // needed, otherwise the log file contains nothing
    spdlog::flush_on(spdlog::level::trace);
#elif defined(__APPLE__) && TARGET_OS_IPHONE
    // iOS: write critical lines at once, everything else at least every second. Errors were written
    // at once too, but games log them in bursts during normal play (FIFA 15: dozens of missing files
    // and audio decode errors while streaming), and each one stopped a game thread for a disk write.
    // Crashes log critical lines and the crash handlers flush, so the lines before a crash still
    // reach the file.
    spdlog::flush_on(spdlog::level::critical);
    spdlog::flush_every(std::chrono::seconds(1));
#endif

    std::call_once(s_terminate_handler_once, []() {
        register_log_exception_handler();
        // Publish the predecessor before making our handler callable.
        s_previous_terminate = std::get_terminate();
        std::set_terminate(terminate_handler);
    });
    return Success;
}

void set_level(spdlog::level::level_enum log_level) {
    spdlog::set_level(log_level);
}

ExitCode add_sink(const fs::path &log_path) {
    try {
        sinks.push_back(std::make_shared<capped_file_sink<std::mutex>>(log_path.native()));
    } catch (const spdlog::spdlog_ex &ex) {
        std::cerr << "File log initialization failed: " << ex.what() << std::endl;
        return InitConfigFailed;
    }

#ifdef _MSC_VER
    sinks.push_back(std::make_shared<spdlog::sinks::msvc_sink_mt>());
#endif

    rebuild_default_logger();
    return Success;
}

void rebuild_default_logger() {
    std::call_once(s_async_logging_once, []() {
        spdlog::init_thread_pool(ASYNC_LOG_QUEUE_SIZE, 1);
    });

    auto duplicate_filter = std::make_shared<spdlog::sinks::dup_filter_sink_mt>(std::chrono::seconds(2));
    for (const auto &sink : sinks)
        duplicate_filter->add_sink(sink);

#if defined(__APPLE__) && TARGET_OS_IPHONE
    // iOS: log synchronously, so the lines leading up to a crash reach the file
    auto logger = std::make_shared<spdlog::logger>("vita3k logger", duplicate_filter);
#else
    auto logger = std::make_shared<spdlog::async_logger>(
        "vita3k logger",
        duplicate_filter,
        spdlog::thread_pool(),
        spdlog::async_overflow_policy::overrun_oldest);
#endif
    spdlog::set_default_logger(std::move(logger));
    spdlog::set_pattern(LOG_PATTERN);
}

// log exceptions and flush log file on exceptions
#ifdef _WIN32
static LONG WINAPI exception_handler(PEXCEPTION_POINTERS pExp) noexcept {
    const unsigned ec = pExp->ExceptionRecord->ExceptionCode;
    switch (ec) {
    case EXCEPTION_ACCESS_VIOLATION:
        LOG_CRITICAL("Exception EXCEPTION_ACCESS_VIOLATION ({}). ", log_hex(ec));
        switch (pExp->ExceptionRecord->ExceptionInformation[0]) {
        case 0:
            LOG_CRITICAL("Read violation at address {}.", log_hex(pExp->ExceptionRecord->ExceptionInformation[1]));
            break;
        case 1:
            LOG_CRITICAL("Write violation at address {}.", log_hex(pExp->ExceptionRecord->ExceptionInformation[1]));
            break;
        case 8:
            LOG_CRITICAL("DEP violation at address {}.", log_hex(pExp->ExceptionRecord->ExceptionInformation[1]));
            break;
        default:
            break;
        }
        break;
    case EXCEPTION_ARRAY_BOUNDS_EXCEEDED:
        LOG_CRITICAL("Exception EXCEPTION_ARRAY_BOUNDS_EXCEEDED ({}). ", log_hex(ec));
        break;
    case EXCEPTION_DATATYPE_MISALIGNMENT:
        LOG_CRITICAL("Exception EXCEPTION_DATATYPE_MISALIGNMENT ({}). ", log_hex(ec));
        break;
    case EXCEPTION_FLT_DIVIDE_BY_ZERO:
        LOG_CRITICAL("Exception EXCEPTION_FLT_DIVIDE_BY_ZERO ({}). ", log_hex(ec));
        break;
    case EXCEPTION_ILLEGAL_INSTRUCTION:
        LOG_CRITICAL("Exception EXCEPTION_ILLEGAL_INSTRUCTION ({}). ", log_hex(ec));
        break;
    case EXCEPTION_IN_PAGE_ERROR:
        LOG_CRITICAL("Exception EXCEPTION_IN_PAGE_ERROR ({}). ", log_hex(ec));
        break;
    case EXCEPTION_INT_DIVIDE_BY_ZERO:
        LOG_CRITICAL("Exception EXCEPTION_INT_DIVIDE_BY_ZERO ({}). ", log_hex(ec));
        break;
    case EXCEPTION_PRIV_INSTRUCTION:
        LOG_CRITICAL("Exception EXCEPTION_PRIV_INSTRUCTION ({}). ", log_hex(ec));
        break;
    case EXCEPTION_STACK_OVERFLOW:
        LOG_CRITICAL("Exception EXCEPTION_STACK_OVERFLOW ({}). ", log_hex(ec));
        break;
    default:
        return EXCEPTION_CONTINUE_SEARCH;
    }
    flush();
    return EXCEPTION_CONTINUE_SEARCH;
}

void register_log_exception_handler() {
    if (!AddVectoredExceptionHandler(0, exception_handler)) {
        LOG_CRITICAL("Failed to register an exception handler");
    }
}

#else
void register_log_exception_handler() {}
#endif
} // namespace logging
