#include "engine.hpp"
#include "vector.hpp"
#include <utf8proc.h>
#include <algorithm>
#include <cctype>
#include <fstream>
#include <iostream>
#include <mutex>
#include <numeric>
#include <sstream>
#include <unordered_map>
#include <unistd.h>
#include <sys/stat.h>

namespace lumen {
namespace {
std::string fold(const std::string& text) {
    if (std::all_of(text.begin(), text.end(), [](unsigned char c) { return c < 128; })) {
        std::string out = text;
        for (char& c : out) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        return out;
    }
    uint8_t* bytes = nullptr;
    auto size = utf8proc_map(reinterpret_cast<const uint8_t*>(text.data()), text.size(), &bytes,
        utf8proc_option_t(UTF8PROC_STABLE | UTF8PROC_COMPOSE | UTF8PROC_CASEFOLD));
    if (size < 0) throw std::runtime_error(utf8proc_errmsg(size));
    std::string out(reinterpret_cast<char*>(bytes), size);
    std::free(bytes);
    return out;
}

std::string queryKey(const std::string& text) {
    size_t start = text.find_first_not_of(" \r\n\t");
    if (start == std::string::npos) return {};
    return fold(text.substr(start, text.find_last_not_of(" \r\n\t") - start + 1));
}

std::string initials(const std::string& name) {
    std::string out;
    for (size_t i = 0; i < name.size(); ++i) {
        unsigned char c = name[i];
        unsigned char prev = i ? name[i-1] : 0;
        unsigned char next = name[i+1];
        if (std::isalnum(c) && (!std::isalnum(prev) ||
            (std::isupper(c) && (std::islower(prev) || std::islower(next)))))
            out += char(std::tolower(c));
    }
    return out;
}

const std::unordered_map<std::string, std::vector<std::string>> intents{
    {"Activity Monitor", {"Which apps are draining my battery? Check energy use and CPU usage.",
                          "Force quit a frozen application. Find out why my computer is slow.",
                          "Inspect RAM usage and memory pressure."}},
    {"Calendar", {"Schedule a meeting, manage appointments and events."}},
    {"Disk Utility", {"Format or repair a drive and manage partitions."}},
    {"Finder", {"Browse files and folders on this Mac."}},
    {"Mail", {"Read my inbox and send email messages."}},
    {"Notes", {"Write a quick note and organize ideas."}},
    {"Passwords", {"Find saved passwords and passkeys."}},
    {"Photos", {"Browse and edit pictures, photos and albums."}},
    {"Preview", {"Read, sign and annotate PDF documents. Resize images."}},
    {"QuickTime Player", {"Record my screen or play a video."}},
    {"Reminders", {"Create a to-do list and set a reminder."}},
    {"Safari", {"Browse the internet, open websites and search the web."}},
    {"Screenshot", {"Take a screenshot or capture part of the screen."}},
    {"System Settings", {"Change Mac preferences for hardware, network, privacy and displays."}},
    {"Terminal", {"Open a command line shell and run commands."}},
};

template<class Emit>
void labels(const Item& item, bool notes, Emit emit) {
    auto title = item.path.stem().string();
    for (char& c : title) if (c == '-' || c == '_') c = ' ';
    if (item.app) {
        emit(title + " application");
        auto found = intents.find(item.name());
        if (found != intents.end())
            for (auto& intent : found->second) emit(item.name() + ". " + intent);
        return;
    }
    emit(title + " in " + item.path.parent_path().filename().string());
    if (!notes) return;
    auto ext = fold(item.path.extension().string());
    if (ext != ".txt" && ext != ".md") return;
    struct stat info{};
    if (lstat(item.path.c_str(), &info) != 0 || !S_ISREG(info.st_mode)) return;
#ifdef __APPLE__
    if (info.st_flags & 0x40000000) return; // SF_DATALESS: do not trigger iCloud downloads.
#endif
    std::ifstream file(item.path, std::ios::binary);
    if (!file) {
        std::cerr << "Cannot read note: " << item.path << '\n';
        return;
    }
    std::string data(8192, '\0');
    file.read(data.data(), data.size());
    data.resize(file.gcount());
    if (data.find('\0') != std::string::npos) return;
    std::istringstream words(std::move(data));
    for (int i = 0; i < 4; ++i) {
        std::string passage, word;
        for (int j = 0; j < 80 && words >> word; ++j) {
            if (j) passage += ' ';
            passage += word;
        }
        if (passage.empty()) break;
        emit(std::move(passage));
    }
}

struct Semantic {
    Graph graph;
    std::shared_ptr<Model> model;
    std::unordered_map<uint64_t, std::vector<Id>> owners;
    mutable std::mutex mutex;
    mutable std::mutex graphSlot;
    mutable std::unordered_map<std::string, Results> cache;
    mutable std::array<std::string, 64> recent;
    mutable size_t cursor = 0;
};
} // namespace

std::string Item::name() const {
    return (app ? path.stem() : path.filename()).string();
}

void Scan::append(const std::vector<fs::path>& roots, bool appsOnly) {
    auto pending = roots;
    size_t start = items.size();
    while (!pending.empty()) {
        auto dir = std::move(pending.back());
        pending.pop_back();
        std::error_code ec;
        fs::directory_iterator entry(dir, ec), end;
        for (; !ec && entry != end; entry.increment(ec)) {
            auto& path = entry->path();
            auto name = path.filename().string();
            if (name.empty() || name.front() == '.') continue;
            std::error_code statusError;
            auto type = entry->symlink_status(statusError).type();
            if (statusError) { ++errors; continue; }
            if (type == fs::file_type::directory) {
                if (name == "node_modules" || name == "__pycache__" || name == "venv") continue;
                if (fold(path.extension().string()) == ".app") {
                    items.push_back({path, true});
                    continue;
                }
                pending.push_back(path);
            } else if (type != fs::file_type::regular) continue;
            if (!appsOnly) items.push_back({path, false, type == fs::file_type::directory});
        }
        if (ec && ec != std::errc::no_such_file_or_directory) {
            ++errors;
            std::cerr << dir << ": " << ec.message() << '\n';
        }
    }
    std::sort(items.begin() + start, items.end(), [](const Item& a, const Item& b) {
        if (a.app != b.app) return a.app;
        return a.path.native() < b.path.native();
    });
}

void Results::add(Id id) {
    if (size < limit && std::find(ids.begin(), ids.begin() + size, id) == ids.begin() + size)
        ids[size++] = id;
}

struct Index::Impl {
    std::vector<Id> order, sorted;
    std::vector<size_t> offsets;
    std::string packed;
    std::array<size_t, 256> frequency{};
    size_t longest = 0;
    std::unordered_map<std::string, std::vector<Id>> aliases;
    std::shared_ptr<Semantic> semantic;

    explicit Impl(const std::vector<Item>& items) {
        std::vector<std::string> names;
        names.reserve(items.size());
        for (auto& item : items) names.push_back(fold(item.name()));
        order.resize(items.size());
        std::iota(order.begin(), order.end(), 0);
        std::sort(order.begin(), order.end(), [&](Id a, Id b) {
            if (items[a].app != items[b].app) return items[a].app;
            if (names[a].size() != names[b].size()) return names[a].size() < names[b].size();
            return a < b;
        });
        offsets.reserve(items.size() + 1);
        for (Id id : order) {
            offsets.push_back(packed.size());
            packed += names[id];
            packed += '\0';
            longest = std::max(longest, names[id].size());
            for (unsigned char c : names[id]) ++frequency[c];
            if (items[id].app) {
                auto key = initials(items[id].name());
                if (key.size() > 1) aliases[key].push_back(id);
            }
        }
        offsets.push_back(packed.size());
        sorted.resize(items.size());
        std::iota(sorted.begin(), sorted.end(), 0);
        std::sort(sorted.begin(), sorted.end(), [&](Id a, Id b) {
            return name(a) == name(b) ? a < b : name(a) < name(b);
        });
    }

    std::string_view name(Id rank) const {
        return {packed.data() + offsets[rank], offsets[rank+1] - offsets[rank] - 1};
    }

    Results lookup(const std::string& q) const {
        Results out;
        if (q.empty()) {
            for (Id i = 0; i < std::min(limit, order.size()); ++i) out.add(i);
            return out;
        }
        if (q.find('\0') != std::string::npos) return out;
        auto lower = [&](const std::string& value) {
            return std::lower_bound(sorted.begin(), sorted.end(), value,
                [&](Id rank, std::string_view v) { return name(rank) < v; });
        };
        auto first = lower(q);
        while (first != sorted.end() && name(*first) == q && out.size < limit)
            out.add(order[*first++]);
        if (out.size == limit) return out;
        // Sorted UTF-8 names with this prefix occupy a contiguous range.
        auto last = lower(q + '\xff');
        // Common prefixes often fill the list in the first few ranked names.
        if (last - first > 256) {
            for (Id rank = 0; rank < std::min<size_t>(128, order.size()); ++rank) {
                if (name(rank).starts_with(q)) out.add(order[rank]);
                if (out.size == limit) return out;
            }
        }
        std::array<Id, limit> best;
        auto end = std::partial_sort_copy(first, last, best.begin(), best.end());
        for (auto i = best.begin(); i != end; ++i) out.add(order[*i]);
        if (out.size == limit) return out;
        if (auto it = aliases.find(q); it != aliases.end())
            for (Id id : it->second) out.add(id);
        if (q.size() >= longest) return out;
        // Anchor substring scans on the rarest byte rather than repeatedly
        // comparing a common prefix such as "report_" in every filename.
        size_t anchor = 0;
        for (size_t i = 1; i < q.size(); ++i)
            if (frequency[uint8_t(q[i])] < frequency[uint8_t(q[anchor])]) anchor = i;
        if (!frequency[uint8_t(q[anchor])]) return out;
        for (size_t pos = 0; out.size < limit && pos + q.size() <= packed.size();) {
            auto hit = packed.find(q[anchor], pos + anchor);
            if (hit == std::string::npos) break;
            pos = hit - anchor;
            if (packed.compare(pos, q.size(), q) != 0) { ++pos; continue; }
            auto next = std::upper_bound(offsets.begin(), offsets.end(), pos);
            out.add(order[next - offsets.begin() - 1]);
            pos = *next;
        }
        return out;
    }
};

Index::Index(std::vector<Item> entries)
    : impl(std::make_unique<Impl>(entries)), items(std::move(entries)) {}
Index::~Index() = default;

size_t Index::embed(std::shared_ptr<Model> model, const fs::path& cache, bool notes,
                    const std::atomic_bool* stop) {
    auto state = std::make_shared<Semantic>();
    state->model = std::move(model);
    auto& graph = state->graph;
    auto& owners = state->owners;
    owners.reserve(items.size());
    fs::create_directories(cache);
    auto path = cache / Model::indexFile();
    bool exists = fs::exists(path);
    if (exists) graph = loadGraph(path, true);
    std::vector<std::pair<uint64_t, std::string>> missing;
    for (Id i = 0; i < items.size(); ++i) {
        if (stop && stop->load()) return 0;
        labels(items[i], notes, [&](std::string text) {
            uint64_t key = 14695981039346656037ULL;
            for (unsigned char c : text) key = (key ^ c) * 1099511628211ULL;
            key &= INT64_MAX;
            auto& ids = owners[key];
            if (ids.empty() && (!exists || !graph.contains(key)))
                missing.emplace_back(key, std::move(text));
            if (ids.empty() || ids.back() != i) ids.push_back(i);
        });
    }
    if (!exists || !missing.empty() || graph.size() != owners.size()) {
        if (exists && owners.size() > missing.size()) {
            graph = loadGraph(path, false);
            std::vector<uint64_t> keys(graph.size());
            graph.export_keys(keys.data(), 0, keys.size());
            for (auto key : keys) if (!owners.contains(key)) graph.remove(key).error.raise();
            graph.reserve({std::max(graph.capacity(), owners.size()), 1});
        } else graph = makeGraph(owners.size());
        std::sort(missing.begin(), missing.end(), [](auto& a, auto& b) {
            return a.second.size() < b.second.size();
        });
        for (size_t start = 0; start < missing.size(); start += 32) {
            if (stop && stop->load()) break;
            std::vector<std::string> texts;
            for (size_t i = start; i < std::min(start + 32, missing.size()); ++i)
                texts.push_back(std::move(missing[i].second));
            auto rows = state->model->encode(texts);
            for (size_t i = 0; i < rows.size(); ++i)
                graph.add(missing[start+i].first, rows[i].data(), 0).error.raise();
        }
        auto tmp = cache / ("index-" + std::to_string(getpid()) + ".tmp");
        graph.save(tmp.c_str()).error.raise();
        fs::rename(tmp, path);
    }
    if (!stop || !stop->load()) std::atomic_store(&impl->semantic, std::move(state));
    return missing.size();
}

Results Index::preview(const std::string& text) const {
    auto q = queryKey(text);
    auto state = std::atomic_load(&impl->semantic);
    if (state) {
        std::lock_guard guard(state->mutex);
        if (auto it = state->cache.find(q); it != state->cache.end()) return it->second;
    }
    auto out = impl->lookup(q);
    out.pending = state && out.size < limit && q.find('\0') == std::string::npos &&
        std::count_if(q.begin(), q.end(), [](unsigned char c) { return (c & 0xc0) != 0x80; }) >= 3;
    return out;
}

Results Index::search(const std::string& text) const {
    auto out = preview(text);
    if (!out.pending) return out;
    auto state = std::atomic_load(&impl->semantic);
    auto q = queryKey(text);
    auto row = state->model->encode({q});
    auto& graph = state->graph;
    {
        // USearch returns views into the scratch slot until the next search.
        std::lock_guard slot(state->graphSlot);
        auto hits = graph.search(row.front().data(), limit * 5, 0, graph.size() <= exactLimit);
        hits.error.raise();
        for (size_t i = 0; i < hits.size() && out.size < limit; ++i) {
            auto hit = hits[i];
            if (hit.distance > 0.58f) break;
            for (Id id : state->owners.at(hit.member.key)) {
                out.add(id);
                if (out.size == limit) break;
            }
        }
    }
    out.pending = false;
    std::lock_guard guard(state->mutex);
    auto& evict = state->recent[state->cursor++ % state->recent.size()];
    state->cache.erase(evict);
    evict = q;
    state->cache.emplace(q, out);
    return out;
}
} // namespace lumen
