#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <string>
#include <vector>

namespace lumen {
class Usage {
public:
    using Clock = std::chrono::system_clock;
    struct Entry {
        std::filesystem::path path;
        double score;
    };
    static constexpr size_t capacity = 256;

    static std::string key(const std::filesystem::path& path);
    void record(const std::filesystem::path& path, Clock::time_point now = Clock::now());
    std::vector<Entry> snapshot() const;
    uint64_t version() const { return revision.load(); }
    bool load(const std::filesystem::path& file);
    bool save(const std::filesystem::path& file) const;

private:
    mutable std::mutex mutex;
    std::vector<Entry> entries;
    int64_t updated = 0;
    std::atomic<uint64_t> revision{0};
};
} // namespace lumen
