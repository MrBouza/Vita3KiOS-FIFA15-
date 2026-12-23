#pragma once
#include <cstdio>
#include <filesystem>
#include <fmt/format.h>
#include <fmt/std.h>
#define LOG_INFO(...) (printf("display: %s\n", fmt::format(__VA_ARGS__).c_str()))
#define LOG_WARN(...) (printf("display WARNING: %s\n", fmt::format(__VA_ARGS__).c_str()))
#define LOG_ERROR(...) (printf("display ERROR: %s\n", fmt::format(__VA_ARGS__).c_str()))
