#include "usage.hpp"
#include <utf8proc.h>
#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <stdexcept>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>

namespace lumen {
namespace {
constexpr size_t maxPath = 65536;
constexpr double halfLife = 14 * 86400;

uint64_t checksum(std::string_view bytes) {
    uint64_t hash = 14695981039346656037ULL;
    for (unsigned char c : bytes) hash = (hash ^ c) * 1099511628211ULL;
    return hash;
}
} // namespace

std::string Usage::key(const std::filesystem::path& path) {
    const auto& raw = path.native();
    if (std::all_of(raw.begin(), raw.end(), [](unsigned char c) { return c < 128; })) return raw;
    uint8_t* bytes = nullptr;
    auto size = utf8proc_map(reinterpret_cast<const uint8_t*>(raw.data()), raw.size(), &bytes,
        utf8proc_option_t(UTF8PROC_STABLE | UTF8PROC_COMPOSE));
    if (size == UTF8PROC_ERROR_INVALIDUTF8) return raw;
    if (size < 0) throw std::runtime_error(utf8proc_errmsg(size));
    std::string normalized(reinterpret_cast<char*>(bytes), size);
    std::free(bytes);
    return normalized;
}

void Usage::record(const std::filesystem::path& path, Clock::time_point now) {
    if (path.empty() || path.native().size() > maxPath || path.native().find('\0') != std::string::npos)
        return;
    auto normalized = key(path);
    if (normalized.size() > maxPath) return;
    std::lock_guard guard(mutex);
    auto seconds = std::chrono::duration_cast<std::chrono::seconds>(now.time_since_epoch()).count();
    int64_t time = std::max<int64_t>(updated, seconds);
    // Between opens every score decays by the same factor, so order cannot change.
    double factor = std::exp2(-(time - updated) / halfLife);
    updated = time;
    Entry* found = nullptr;
    for (auto& entry : entries) {
        entry.score *= factor;
        if (entry.path.native() == normalized) found = &entry;
    }
    if (found) found->score += 1;
    else entries.push_back({std::move(normalized), 1});
    if (entries.size() > capacity)
        entries.erase(std::min_element(entries.begin(), entries.end(),
            [](auto& a, auto& b) { return a.score < b.score; }));
    ++revision;
}

std::vector<Usage::Entry> Usage::snapshot() const {
    std::lock_guard guard(mutex);
    return entries;
}

bool Usage::save(const std::filesystem::path& file) const {
    std::string data = "LMU1";
    auto put = [&](auto value) { data.append(reinterpret_cast<const char*>(&value), sizeof(value)); };
    {
        std::lock_guard guard(mutex);
        put(updated);
        put(uint32_t(entries.size()));
        for (auto& entry : entries) {
            put(entry.score);
            put(uint32_t(entry.path.native().size()));
            data += entry.path.native();
        }
    }
    put(checksum(data));
    std::error_code ec;
    if (file.has_parent_path()) std::filesystem::create_directories(file.parent_path(), ec);
    if (ec) return false;
    std::string temp = file.string() + ".XXXXXX";
    int fd = mkstemp(temp.data());
    if (fd < 0) return false;
    bool ok = fchmod(fd, 0600) == 0;
    for (size_t offset = 0; ok && offset < data.size();) {
        auto n = write(fd, data.data() + offset, data.size() - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) ok = false;
        else offset += n;
    }
    if (ok) ok = fsync(fd) == 0;
    if (close(fd) != 0) ok = false;
    if (ok && rename(temp.c_str(), file.c_str()) == 0) return true;
    unlink(temp.c_str());
    return false;
}

bool Usage::load(const std::filesystem::path& file) {
    std::ifstream input(file, std::ios::binary | std::ios::ate);
    std::streamoff length = input.tellg();
    if (length < 24 || length > std::streamoff(24 + capacity * (12 + maxPath))) return false;
    std::string data(size_t(length), '\0');
    if (!input.seekg(0).read(data.data(), length) || !data.starts_with("LMU1")) return false;
    std::string_view bytes(data);
    uint64_t digest;
    bytes.remove_suffix(sizeof(digest));
    std::memcpy(&digest, bytes.data() + bytes.size(), sizeof(digest));
    if (checksum(bytes) != digest) return false;
    bytes.remove_prefix(4);
    auto get = [&](auto& value) {
        if (bytes.size() < sizeof(value)) return false;
        std::memcpy(&value, bytes.data(), sizeof(value));
        bytes.remove_prefix(sizeof(value));
        return true;
    };
    int64_t time;
    uint32_t count;
    if (!get(time) || time < 0 || !get(count) || count > capacity) return false;
    std::vector<Entry> loaded;
    for (uint32_t i = 0; i < count; ++i) {
        double score;
        uint32_t size;
        if (!get(score) || !std::isfinite(score) || score < 0 || !get(size) ||
            !size || size > maxPath || size > bytes.size()) return false;
        auto path = bytes.substr(0, size);
        if (path.find('\0') != std::string_view::npos) return false;
        auto normalized = key(std::string(path));
        if (normalized.size() > maxPath) return false;
        auto found = std::find_if(loaded.begin(), loaded.end(),
            [&](auto& entry) { return entry.path.native() == normalized; });
        if (found == loaded.end()) loaded.push_back({std::move(normalized), score});
        else found->score += score;
        bytes.remove_prefix(size);
    }
    if (!bytes.empty()) return false;
    std::lock_guard guard(mutex);
    entries = std::move(loaded);
    updated = time;
    ++revision;
    return true;
}
} // namespace lumen
