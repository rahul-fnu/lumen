#include "engine.hpp"
#include "vector.hpp"
#include <utf8proc.h>
#include <algorithm>
#include <bit>
#include <cctype>
#include <climits>
#include <fstream>
#include <iostream>
#include <mutex>
#include <numeric>
#include <span>
#include <sstream>
#include <string_view>
#include <unordered_map>
#include <unistd.h>
#include <sys/stat.h>

namespace lumen {
namespace {
std::string foldAscii(std::string out) {
    for (char& c : out) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    return out;
}

std::string fold(const std::string& text) {
    if (std::all_of(text.begin(), text.end(), [](unsigned char c) { return c < 128; }))
        return foldAscii(text);
    uint8_t* bytes = nullptr;
    auto size = utf8proc_map(reinterpret_cast<const uint8_t*>(text.data()), text.size(), &bytes,
        utf8proc_option_t(UTF8PROC_STABLE | UTF8PROC_COMPOSE | UTF8PROC_CASEFOLD));
    if (size == UTF8PROC_ERROR_INVALIDUTF8) return foldAscii(text);
    if (size < 0) throw std::runtime_error(utf8proc_errmsg(size));
    std::string out(reinterpret_cast<char*>(bytes), size);
    std::free(bytes);
    return out;
}

std::string trimmed(const std::string& text) {
    size_t start = text.find_first_not_of(" \r\n\t");
    if (start == std::string::npos) return {};
    return text.substr(start, text.find_last_not_of(" \r\n\t") - start + 1);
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

static bool extensionIs(const fs::path& path, std::string_view ext) {
    auto value = path.extension().string();
    return value.size() == ext.size() && std::equal(value.begin(), value.end(), ext.begin(),
        [](unsigned char a, char b) { return std::tolower(a) == b; });
}

bool Scan::includes(const fs::path& relative) {
    bool bundle = false;
    for (const auto& part : relative) {
        if (part.empty()) continue;
        if (bundle || part.native().front() == '.' || part == "node_modules" ||
            part == "__pycache__" || part == "venv") return false;
        bundle = extensionIs(part, ".app");
    }
    return true;
}

bool Scan::relevant(const fs::path& relative, bool structural, bool notes) {
    if (!includes(relative)) return false;
    if (structural || extensionIs(relative, ".app")) return true;
    return notes && (extensionIs(relative, ".txt") || extensionIs(relative, ".md"));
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
            if (!includes(path.filename())) continue;
            std::error_code statusError;
            auto type = entry->symlink_status(statusError).type();
            if (statusError) { ++errors; continue; }
            if (type == fs::file_type::directory) {
                if (extensionIs(path, ".app")) {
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

namespace {
using Word = std::u32string;

bool digit(char32_t c) {
    return c < 128 ? c >= '0' && c <= '9' : utf8proc_category(c) == UTF8PROC_CATEGORY_ND;
}

char32_t take(std::string_view& text) {
    unsigned char c = text.front();
    if (c < 128) { text.remove_prefix(1); return c; }
    utf8proc_int32_t cp;
    auto n = utf8proc_iterate(reinterpret_cast<const uint8_t*>(text.data()), text.size(), &cp);
    if (n == UTF8PROC_ERROR_INVALIDUTF8) { text.remove_prefix(1); return 0xfffd; }
    if (n < 0) throw std::runtime_error(utf8proc_errmsg(n));
    text.remove_prefix(n);
    return cp;
}

// Split before folding so HTTPServer and QuickTime retain their boundaries.
std::vector<Word> words(std::string_view text, bool* joined = nullptr) {
    std::vector<Word> out;
    auto start = text;
    auto flush = [&](std::string_view end) {
        if (start.size() == end.size()) return;
        auto lower = fold(std::string(start.substr(0, start.size() - end.size())));
        std::string_view rest(lower);
        auto& word = out.emplace_back();
        word.reserve(rest.size());
        while (!rest.empty()) word += take(rest);
    };
    enum Kind { separator, lower, upper, number };
    Kind previous = separator;
    while (!text.empty()) {
        auto before = text;
        auto c = take(text);
        Kind kind = separator;
        if (c < 128) {
            if (c >= 'A' && c <= 'Z') kind = upper;
            else if (c >= 'a' && c <= 'z') kind = lower;
            else if (digit(c)) kind = number;
        } else {
            auto category = utf8proc_category(c);
            if (category == UTF8PROC_CATEGORY_LU) kind = upper;
            else if (category >= UTF8PROC_CATEGORY_LL && category <= UTF8PROC_CATEGORY_LO) kind = lower;
            else if (category == UTF8PROC_CATEGORY_ND) kind = number;
            else if (category >= UTF8PROC_CATEGORY_MN && category <= UTF8PROC_CATEGORY_ME) kind = previous;
        }
        auto next = text;
        bool capital = kind == upper && (previous == lower || (previous == upper &&
            !next.empty() && utf8proc_category(take(next)) == UTF8PROC_CATEGORY_LL));
        if (kind == separator || capital || (kind == number) != (previous == number)) {
            if (joined && kind == separator) *joined = false;
            flush(before);
            start = kind == separator ? text : before;
        }
        previous = kind;
    }
    flush(text);
    return out;
}

uint64_t letters(const Word& word) {
    uint64_t mask = 0;
    for (char32_t c : word) mask |= uint64_t(1) << (c % 64);
    return mask;
}

struct Dictionary {
    Word packed;
    std::vector<Id> offsets{0};

    void add(const Word& word) {
        packed += word;
        offsets.push_back(packed.size());
    }

    std::u32string_view operator[](Id id) const {
        return {packed.data() + offsets[id], offsets[id+1] - offsets[id]};
    }
};

constexpr int miss = 3;
int edits(std::u32string_view a, std::u32string_view b, int budget) {
    if (a.size() > b.size() + budget || b.size() > a.size() + budget) return miss;
    while (!a.empty() && !b.empty() && a.front() == b.front()) {
        a.remove_prefix(1);
        b.remove_prefix(1);
    }
    if (a.empty() || b.empty()) return int(a.size() + b.size());
    if (!budget) return miss;
    int best = edits(a.substr(1), b.substr(1), budget - 1);
    if (a.size() >= 2 && b.size() >= 2 && a[0] == b[1] && a[1] == b[0])
        best = std::min(best, edits(a.substr(2), b.substr(2), budget - 1));
    best = std::min(best, edits(a.substr(1), b, budget - 1));
    best = std::min(best, edits(a, b.substr(1), budget - 1));
    return best < budget ? best + 1 : miss;
}

struct Term {
    const Word& word;
    bool numeric = digit(word.front());
    int budget = numeric || word.size() < 4 ? 0 : word.size() < 8 ? 1 : 2;
    // Repeated words (e.g. "report" and "txt") need only one comparison.
    struct Slot { Id key = UINT32_MAX; int cost = miss; };
    std::array<Slot, 64> cache{};

    int cost(Id id, std::u32string_view other) {
        auto& slot = cache[id % cache.size()];
        if (slot.key != id) {
            slot.key = id;
            slot.cost = miss;
            if (numeric) slot.cost = other == word ? 0 : miss;
            else if (other.starts_with(word)) slot.cost = 0;
            else if (budget && !digit(other.front()) && other.size() >= 3)
                slot.cost = edits(word, other, budget);
        }
        return slot.cost;
    }
};

struct Matcher {
    const Dictionary& dictionary;
    std::vector<Term> terms;
    uint64_t mask = 0;
    size_t length = 0;
    int budget = 0;
    Word joined;
    std::vector<unsigned char> reachable;
    std::vector<int> costs, owner, previous, distance, potential, rowPotential;
    std::vector<unsigned char> seen;

    Matcher(const Dictionary& dictionary, const std::vector<Word>& query, bool contiguous)
        : dictionary(dictionary) {
        terms.reserve(query.size());
        for (auto& word : query) {
            terms.push_back(Term{word});
            mask |= letters(word);
            length += word.size();
            budget = std::min(2, budget + terms.back().budget);
            if (contiguous) joined += word;
        }
        if (joined.size() >= 3) reachable.resize(joined.size() + 1);
    }

    bool abbreviation(std::span<const Id> ids) {
        if (reachable.empty() || ids.size() < 2) return false;
        auto& q = joined;
        std::fill(reachable.begin(), reachable.end(), 0);
        reachable[0] = 1;
        for (Id id : ids) {
            auto word = dictionary[id];
            if (digit(word.front())) continue;
            for (size_t i = q.size(); i-- > 0;) {
                if (!reachable[i]) continue;
                if (i) reachable[i] = 0;
                for (size_t j = 0; j < word.size() && i+j < q.size() && word[j] == q[i+j]; ++j)
                    reachable[i+j+1] = 1;
            }
            if (reachable.back()) return true;
        }
        return false;
    }

    // Minimum-cost distinct assignment for overlapping prefixes and typos.
    // Only needed when two terms prefer the same name word.
    int assignment(int rows, int cols) {
        owner.assign(cols+1, 0);
        previous.resize(cols+1);
        potential.assign(cols+1, 0);
        rowPotential.assign(rows+1, 0);
        for (int row = 1; row <= rows; ++row) {
            owner[0] = row;
            int col = 0;
            distance.assign(cols+1, INT_MAX);
            seen.assign(cols+1, 0);
            do {
                seen[col] = 1;
                int r = owner[col], next = 0, delta = INT_MAX;
                for (int j = 1; j <= cols; ++j) {
                    if (seen[j]) continue;
                    int d = costs[(r-1)*cols+j-1] - rowPotential[r] - potential[j];
                    if (d < distance[j]) { distance[j] = d; previous[j] = col; }
                    if (distance[j] < delta) { delta = distance[j]; next = j; }
                }
                for (int j = 0; j <= cols; ++j) {
                    if (seen[j]) { rowPotential[owner[j]] += delta; potential[j] -= delta; }
                    else distance[j] -= delta;
                }
                col = next;
            } while (owner[col]);
            do {
                int from = previous[col];
                owner[col] = owner[from];
                col = from;
            } while (col);
            if (-potential[0] >= miss) return miss;
        }
        return -potential[0];
    }

    int match(std::span<const Id> ids) {
        if (terms.size() == 1) {
            int best = miss;
            for (Id id : ids) {
                best = std::min(best, terms[0].cost(id, dictionary[id]));
                if (!best) break;
            }
            return best;
        }
        costs.resize(terms.size() * ids.size());
        size_t offset = 0;
        int sum = 0;
        uint64_t taken = 0;
        bool conflict = false;
        for (auto& term : terms) {
            int best = miss;
            size_t pos = 0;
            for (size_t j = 0; j < ids.size(); ++j) {
                int cost = term.cost(ids[j], dictionary[ids[j]]);
                costs[offset++] = cost;
                if (cost < best) { best = cost; pos = j; }
            }
            sum += best;
            if (sum >= miss) return miss;
            uint64_t bit = uint64_t(1) << (pos % 64);
            conflict |= (taken & bit) != 0;
            taken |= bit;
        }
        return conflict ? assignment(terms.size(), ids.size()) : sum;
    }
};
} // namespace

struct Index::Impl {
    std::vector<Id> order, sorted;
    std::vector<size_t> offsets;
    std::string packed;
    std::array<size_t, 256> frequency{};
    // Zero means absent, rank+1 means unique, UINT32_MAX means scan.
    std::array<Id, 16384> pairs{};
    size_t longest = 0;
    std::unordered_map<std::string, std::vector<Id>> aliases;
    std::shared_ptr<Semantic> semantic;
    struct NameWords { uint64_t mask; Id start, runEnd; };
    std::vector<NameWords> ranges;
    std::vector<Id> tokens;
    Dictionary dictionary;
    struct Posting { Id word, start, end; };
    std::vector<Posting> postings;
    std::vector<Id> runs;
    std::vector<std::pair<uint32_t, Id>> numbers;
    size_t maxWords = 0;
    std::shared_ptr<Usage> usage;
    std::vector<std::pair<size_t, Id>> paths;
    mutable std::mutex usageMutex;
    mutable uint64_t version = 0;
    mutable std::shared_ptr<const std::vector<Id>> used;

    static uint32_t numberKey(std::u32string_view word) {
        uint32_t key = 0;
        for (auto c : word) key = key * 31 + c;
        return key;
    }

    std::span<const Id> partsAt(Id rank) const {
        auto start = ranges[rank].start;
        return std::span(tokens).subspan(start, ranges[rank+1].start - start);
    }

    void indexWords() {
        // Posting lists refer to the first rank in each numbered run. Numeric
        // queries use the separate exact-number index instead.
        std::vector<Id> cursor(dictionary.offsets.size());
        for (Id rank = 0; rank < order.size(); rank = ranges[rank].runEnd)
            for (Id id : partsAt(rank))
                if (!digit(dictionary[id].front())) ++cursor[id+1];
        std::partial_sum(cursor.begin(), cursor.end(), cursor.begin());
        runs.resize(cursor.back());
        for (Id id = 0; id+1 < cursor.size(); ++id)
            if (cursor[id] != cursor[id+1]) postings.push_back({id, cursor[id], cursor[id+1]});
        for (Id rank = 0; rank < order.size(); rank = ranges[rank].runEnd)
            for (Id id : partsAt(rank))
                if (!digit(dictionary[id].front())) runs[cursor[id]++] = rank;
    }

    static size_t bytePair(std::string_view text, size_t i) {
        return (text[i-1] & 127) * 128u + (text[i] & 127);
    }

    Impl(const std::vector<Item>& items, std::shared_ptr<Usage> history) : usage(std::move(history)) {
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
        ranges.reserve(order.size()+1);
        if (usage) paths.reserve(order.size());
        std::unordered_map<Word, Id> intern;
        for (Id id : order) {
            Id rank = ranges.size();
            if (usage) paths.emplace_back(std::hash<std::string>{}(Usage::key(items[id].path)), rank);
            auto parts = words(items[id].name());
            NameWords range{0, Id(tokens.size()), rank+1};
            maxWords = std::max(maxWords, parts.size());
            for (auto& word : parts) {
                if (digit(word.front())) numbers.emplace_back(numberKey(word), rank);
                range.mask |= letters(word);
                auto [it, inserted] = intern.try_emplace(std::move(word), intern.size());
                if (inserted) dictionary.add(it->first);
                tokens.push_back(it->second);
            }
            ranges.push_back(range);
            offsets.push_back(packed.size());
            packed += names[id];
            packed += '\0';
            longest = std::max(longest, names[id].size());
            for (unsigned char c : names[id]) ++frequency[c];
            for (size_t i = 1; i < names[id].size(); ++i) {
                auto& owner = pairs[bytePair(names[id], i)];
                if (!owner) owner = rank+1;
                else if (owner != rank+1) owner = UINT32_MAX;
            }
            if (items[id].app) {
                auto key = initials(items[id].name());
                if (key.size() > 1) aliases[key].push_back(rank);
            }
        }
        offsets.push_back(packed.size());
        ranges.push_back({0, Id(tokens.size()), Id(order.size())});
        // Consecutive numbered variants have the same loose match class
        // for a query with no digits. Compare once, then emit in rank order.
        for (size_t i = order.size(); i > 1; --i) {
            auto a = partsAt(i-2), b = partsAt(i-1);
            if (std::equal(a.begin(), a.end(), b.begin(), b.end(), [&](Id x, Id y) {
                    return x == y || (digit(dictionary[x].front()) && digit(dictionary[y].front()));
                })) ranges[i-2].runEnd = ranges[i-1].runEnd;
        }
        indexWords();
        std::sort(numbers.begin(), numbers.end());
        std::sort(paths.begin(), paths.end());
        sorted.resize(items.size());
        std::iota(sorted.begin(), sorted.end(), 0);
        std::sort(sorted.begin(), sorted.end(), [&](Id a, Id b) {
            return name(a) == name(b) ? a < b : name(a) < name(b);
        });
    }

    std::string_view name(Id rank) const {
        return {packed.data() + offsets[rank], offsets[rank+1] - offsets[rank] - 1};
    }

    std::shared_ptr<const std::vector<Id>> usageOrder(const std::vector<Item>& items) const {
        if (!usage) return {};
        std::lock_guard guard(usageMutex);
        auto current = usage->version();
        if (current == version) return used;
        std::vector<std::pair<double, Id>> scores;
        for (auto& entry : usage->snapshot()) {
            if (!entry.score) continue;
            auto hash = std::hash<std::string>{}(entry.path.native());
            auto it = std::lower_bound(paths.begin(), paths.end(), std::pair{hash, Id(0)});
            for (; it != paths.end() && it->first == hash; ++it)
                if (Usage::key(items[order[it->second]].path) == entry.path.native())
                    scores.emplace_back(-entry.score, it->second);
        }
        std::sort(scores.begin(), scores.end());
        auto ranks = std::make_shared<std::vector<Id>>();
        for (auto [score, rank] : scores) ranks->push_back(rank);
        version = current;
        return used = ranks;
    }

    void loose(Results& out, const std::string& raw, std::span<const Id> preferred) const {
        bool contiguous = true;
        auto parts = words(raw, &contiguous);
        if (parts.empty() || !maxWords || (!contiguous && parts.size() > maxWords)) return;
        auto first = numbers.begin(), last = numbers.end();
        bool numbered = false;
        for (auto& part : parts) {
            if (!digit(part.front())) continue;
            auto key = numberKey(part);
            auto lo = std::lower_bound(numbers.begin(), numbers.end(), std::pair{key, Id(0)});
            auto hi = std::upper_bound(lo, numbers.end(), std::pair{key, UINT32_MAX});
            if (lo == hi) return;
            if (!numbered || hi - lo < last - first) { first = lo; last = hi; }
            numbered = true;
        }
        auto strict = [&](Id id) {
            return std::find(out.ids.begin(), out.ids.begin()+out.size, id) != out.ids.begin()+out.size;
        };
        if (numbered && last - first == 1 && strict(order[first->second])) return;
        Matcher matcher(dictionary, parts, contiguous && !numbered);
        Results reordered, joined, one, two;
        auto consider = [&](Id rank, Id end) {
            auto range = ranges[rank];
            auto ids = partsAt(rank);
            if (ids.size() < parts.size() && matcher.reachable.empty()) return;
            if (matcher.length > name(rank).size() + 2) return;
            auto missing = matcher.mask & ~range.mask;
            if (std::popcount(missing) > matcher.budget) return;
            int cost = ids.size() < parts.size() ? miss : matcher.match(ids);
            Results* bucket;
            if (!cost) bucket = &reordered;
            else if (!missing && matcher.abbreviation(ids)) bucket = &joined;
            else if (cost == 1) bucket = &one;
            else if (cost == 2) bucket = &two;
            else return;
            for (; rank < end && bucket->size < limit; ++rank)
                if (!strict(order[rank])) bucket->add(order[rank]);
        };
        for (Id rank : preferred) consider(rank, rank+1);
        auto full = [&] { return reordered.size + out.size >= limit; };
        if (numbered) {
            for (auto it = first; it != last && !full(); ++it) consider(it->second, it->second+1);
        } else if (ranges[0].runEnd == order.size()) {
            consider(0, ranges[0].runEnd);
        } else {
            // Every word match needs the longest term. Joined abbreviations
            // instead need a word starting with the query's first character.
            auto& anchor = *std::max_element(matcher.terms.begin(), matcher.terms.end(),
                [](auto& a, auto& b) { return a.word.size() < b.word.size(); });
            std::vector<uint64_t> candidates((order.size()+63)/64);
            for (auto [id, start, end] : postings) {
                auto word = dictionary[id];
                if (anchor.cost(id, word) == miss &&
                    (matcher.reachable.empty() || word.front() != matcher.joined.front())) continue;
                for (Id i = start; i < end; ++i) {
                    Id rank = runs[i];
                    candidates[rank/64] |= uint64_t(1) << (rank%64);
                }
            }
            for (size_t i = 0; i < candidates.size() && !full(); ++i) {
                for (auto bits = candidates[i]; bits && !full(); bits &= bits-1) {
                    Id rank = i*64 + std::countr_zero(bits);
                    consider(rank, ranges[rank].runEnd);
                }
            }
        }
        auto append = [&](const Results& matches) {
            for (size_t i = 0; i < matches.size; ++i) out.add(matches.ids[i]);
        };
        append(reordered);
        append(joined);
        size_t cap = std::min(limit - 1, out.size + 4);
        for (auto guesses : {one, two})
            for (size_t i = 0; i < guesses.size && out.size < cap; ++i) out.add(guesses.ids[i]);
    }

    Results lookup(const std::string& q, const std::string& raw, const std::vector<Item>& items) const {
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
        // A longest exact name cannot have longer prefix or substring hits.
        // If it owns the only occurrence of a required number, loose hits
        // cannot add another item either.
        if (out.size && q.size() == longest && aliases.find(q) == aliases.end()) {
            auto pos = q.find_first_of("0123456789");
            if (pos != std::string::npos) {
                uint32_t key = 0;
                while (pos < q.size() && q[pos] >= '0' && q[pos] <= '9') key = key * 31 + q[pos++];
                auto it = std::lower_bound(numbers.begin(), numbers.end(), std::pair{key, Id(0)});
                if (it != numbers.end() && it->first == key && order[it->second] == out.ids[0] &&
                    (it+1 == numbers.end() || (it+1)->first != key)) return out;
            }
        }
        auto ranks = usageOrder(items);
        std::span<const Id> preferred;
        if (ranks) preferred = *ranks;
        for (Id rank : preferred) {
            if (name(rank).starts_with(q)) out.add(order[rank]);
            if (out.size == limit) return out;
        }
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
        if (auto it = aliases.find(q); it != aliases.end()) {
            for (Id rank : preferred)
                if (std::binary_search(it->second.begin(), it->second.end(), rank)) out.add(order[rank]);
            for (Id rank : it->second) {
                out.add(order[rank]);
                if (out.size == limit) return out;
            }
        }
        if (q.size() < longest) substrings(out, q, preferred);
        if (out.size < limit) loose(out, raw, preferred);
        return out;
    }

    void substrings(Results& out, const std::string& q, std::span<const Id> preferred) const {
        // Anchor substring scans on the rarest byte rather than repeatedly
        // comparing a common prefix such as "report_" in every filename.
        size_t anchor = 0;
        for (size_t i = 1; i < q.size(); ++i) {
            Id owner = pairs[bytePair(q, i)];
            if (!owner) return;
            if (owner != UINT32_MAX) {
                if (name(owner-1).find(q) != std::string_view::npos) out.add(order[owner-1]);
                return;
            }
            if (frequency[uint8_t(q[i])] < frequency[uint8_t(q[anchor])]) anchor = i;
        }
        if (!frequency[uint8_t(q[anchor])]) return;
        for (Id rank : preferred)
            if (name(rank).find(q) != std::string_view::npos) out.add(order[rank]);
        for (size_t pos = 0; out.size < limit && pos + q.size() <= packed.size();) {
            auto hit = packed.find(q[anchor], pos + anchor);
            if (hit == std::string::npos) break;
            pos = hit - anchor;
            if (packed.compare(pos, q.size(), q) != 0) { ++pos; continue; }
            auto next = std::upper_bound(offsets.begin(), offsets.end(), pos);
            out.add(order[next - offsets.begin() - 1]);
            pos = *next;
        }
    }
};

Index::Index(std::vector<Item> entries, std::shared_ptr<Usage> usage)
    : impl(std::make_unique<Impl>(entries, std::move(usage))), items(std::move(entries)) {}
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
    auto raw = trimmed(text);
    auto q = fold(raw);
    auto out = impl->lookup(q, raw, items);
    if (out.size == limit) return out;
    auto state = std::atomic_load(&impl->semantic);
    if (state) {
        std::lock_guard guard(state->mutex);
        if (auto it = state->cache.find(q); it != state->cache.end()) {
            for (size_t i = 0; i < it->second.size; ++i) out.add(it->second.ids[i]);
            return out;
        }
    }
    out.pending = state && out.size < limit && q.find('\0') == std::string::npos &&
        std::count_if(q.begin(), q.end(), [](unsigned char c) { return (c & 0xc0) != 0x80; }) >= 3;
    return out;
}

Results Index::search(const std::string& text) const {
    auto out = preview(text);
    if (!out.pending) return out;
    auto state = std::atomic_load(&impl->semantic);
    auto q = fold(trimmed(text));
    auto row = state->model->encode({q});
    auto& graph = state->graph;
    Results semantic;
    {
        // USearch returns views into the scratch slot until the next search.
        std::lock_guard slot(state->graphSlot);
        auto hits = graph.search(row.front().data(), limit * 5, 0, graph.size() <= exactLimit);
        hits.error.raise();
        for (size_t i = 0; i < hits.size() && semantic.size < limit; ++i) {
            auto hit = hits[i];
            if (hit.distance > 0.58f) break;
            for (Id id : state->owners.at(hit.member.key)) {
                semantic.add(id);
                if (semantic.size == limit) break;
            }
        }
    }
    for (size_t i = 0; i < semantic.size; ++i) out.add(semantic.ids[i]);
    out.pending = false;
    std::lock_guard guard(state->mutex);
    auto& evict = state->recent[state->cursor++ % state->recent.size()];
    state->cache.erase(evict);
    evict = q;
    state->cache.emplace(q, semantic);
    return out;
}
} // namespace lumen
