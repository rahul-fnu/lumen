#include "search/engine.hpp"
#include "search/vector.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <fstream>
#include <iostream>
#include <numeric>
#include <random>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>

using namespace lumen;
using Clock = std::chrono::steady_clock;

static void check(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

static void testNames() {
    Index names({{"Visual Studio Code.app", true}, {"Google Chrome.app", true}, {"Spotify.app", true},
        {"System Settings.app", true}, {"2026_Resume_final.pdf", false}, {"tax-return-2025.pdf", false},
        {"QuickTimePlayer.app", true}, {"Deck2024Final.md", false}, {"Café.app", true}});
    auto first = [&](const std::string& query, Id id) {
        auto hits = names.preview(query);
        check(hits.size && hits.ids[0] == id, query.c_str());
    };
    first("vscode", 0);
    first("VSCode", 0);
    first("chrme", 1);
    first("spotfy", 2);
    first("settings system", 3);
    first("resume 2026", 4);
    first("tax return", 5);
    first("visstcode", 0);
    first("chroome", 1);
    first("chrame", 1);
    first("chorme", 1);
    first("chrme goo", 1);
    first("time quick", 6);
    first("final 2024 deck", 7);
    first("caf界", 8);
    first("cafe\u0301", 8);
    check(names.preview("2026").size == 1 && names.preview("2026").ids[0] == 4, "Digit substitution");
    for (auto q : {"tax 2026", "resume 2027", "return 205", "20245 deck", "txa", "cfx",
                   "code cod", "studio studio", "zzzz", "spxfy", "xqzv jkwr", "not a real item"})
        check(!names.preview(q).size, q);
    check(names.preview(" \t").size == limit && names.preview(" \t").ids[0] == 0, "Empty query");
    check(!names.preview(std::string("spot\0fy", 7)).size, "Loose embedded NUL");

    std::vector<Item> variants;
    for (int i = 100; i < 230; ++i)
        variants.push_back({"memo_" + std::to_string(i) + (i % 2 ? "_blue" : "_gold"), false});
    variants.push_back({"Stable_230_Green", false});
    variants.push_back({"Stable_231_Green", false});
    variants.push_back({"Stable_232_Green", false});
    Index runs(std::move(variants));
    auto tail = runs.preview("green stabel");
    check(tail.size == 3 && tail.ids[0] == 130 && tail.ids[1] == 131 && tail.ids[2] == 132,
          "Typo postings across rank blocks and numbered variants");
    auto joined = runs.preview("stagre");
    check(joined.size == 3 && joined.ids[0] == 130, "Joined prefixes across numbers");

    auto usage = std::make_shared<Usage>();
    Index tiers({{"Vscode.app", true}, {"Vscode Tools.app", true}, {"Very Smart Cool Orange Dog Editor.app", true},
        {"MyVscode.txt", false}, {"Visual Studio Code.app", true}, {"Vscade.app", true}}, usage);
    for (size_t i = 0; i < tiers.items.size(); ++i)
        for (size_t j = 0; j <= i; ++j) usage->record(tiers.items[i].path, Usage::Clock::time_point{});
    auto ranked = tiers.preview("vscode");
    check(ranked.size == 6, "Missing match tier");
    for (Id i = 0; i < ranked.size; ++i) check(ranked.ids[i] == i, "Use crossed match classes");
    Index words({{"a red blue note", false}, {"Blue-Red.app", true}, {"Blux Red.app", true},
                 {"cat-cape", false}}, usage);
    usage->record("Blux Red.app");
    auto colors = words.preview("red blue");
    check(colors.size == 3 && colors.ids[0] == 0 && colors.ids[1] == 1 && colors.ids[2] == 2,
          "Strict substring before reordered words before typos");
    check(words.preview("ca cat").size == 1, "Distinct prefixes must allow reassignment");
    Index guesses({{"Nxtxbook.app", true}, {"Nxtxboox.app", true}, {"Notebokk.txt", false},
                   {"Notebock.txt", false}, {"Natebook.txt", false}, {"Nitebook.txt", false},
                   {"Nutebook.txt", false}}, usage);
    usage->record("Notebock.txt");
    auto capped = guesses.preview("notebook");
    check(capped.size == 4 && capped.ids[0] == 3 && capped.ids[1] == 2, "Typo cap and use");
    Index edits({{"Nxtxbook.app", true}, {"Notebokk.txt", false}}, usage);
    usage->record("Nxtxbook.app");
    auto fewer = edits.preview("notebook");
    check(fewer.size == 2 && fewer.ids[0] == 1 && fewer.ids[1] == 0, "Prefer fewer edits");
}

static void testPaths() {
    for (auto path : {".private", "x/.y/z.md", "node_modules/a", "one/__pycache__/b",
                      "two/venv", "A.app/Contents/file.md", "Tools/A.APP/Contents"})
        check(!Scan::relevant(path, true, true) && !Scan::relevant(path, false, true), path);
    for (auto path : {"Tools/X.APP", "notes.md", "node_modules-old/foo", "a.appdata/file", "nested/folder"})
        check(Scan::relevant(path, true, false), path);
    check(Scan::relevant("Tools/X.app", false, false), "App replacement");
    check(!Scan::relevant("a.md", false, false) && Scan::relevant("a.MD", false, true) &&
          Scan::relevant("folder/a.TxT", false, true) && !Scan::relevant("a.pdf", false, true),
          "Note content event filter");
}

static void testUsage() {
    using namespace std::chrono;
    auto now = Usage::Clock::time_point{} + days(100);
    auto within = [&](const char* q, const char* a, const char* b) {
        auto history = std::make_shared<Usage>();
        Index pair({{a, true}, {b, true}}, history);
        auto before = pair.preview(q);
        history->record(b, now);
        auto after = pair.preview(q);
        check(before.size == 2 && before.ids[0] == 0 && after.size == 2 && after.ids[0] == 1, q);
    };
    within("ab", "Alpha Beta.app", "Amber Blossom.app");
    within("node", "Xnode.app", "Longnode.app");
    within("green room", "Room Green.app", "Rooms Greenery.app");
    within("vscode", "Visual Studio Code.app", "Virtual Studio Code.app");
    auto equivalent = [&](const char* indexed, const char* opened) {
        auto history = std::make_shared<Usage>();
        Index files({{"Cat.pdf", false}, {"café.pdf", false}, {indexed, false}}, history);
        history->record(opened, now);
        auto hits = files.preview("ca");
        check(hits.size == 3 && hits.ids[0] == 2 && hits.ids[1] == 0, "Case-sensitive canonical usage");
        history->record(indexed, now);
        check(history->snapshot().size() == 1 && history->snapshot()[0].score == 2, "Combined usage");
    };
    equivalent("Café.pdf", "Cafe\u0301.pdf");
    equivalent("Cafe\u0301.pdf", "Café.pdf");
    equivalent("\xff/Cat.pdf", "\xff/Cat.pdf");
    equivalent("Cat\xff.pdf", "Cat\xff.pdf");
    auto usage = std::make_shared<Usage>();
    std::vector<Item> items;
    for (int i = 0; i < 5000; ++i) items.push_back({"report_" + std::to_string(i), false});
    Index index(items, usage);
    check(index.preview("report").ids[0] == 0, "Default prefix rank");
    usage->record("report_4999", now);
    check(index.preview("report").ids[0] == 4999, "Used prefix beyond top eight");
    usage->record("report_4999", now);
    usage->record("report_4999", now);
    usage->record("report_1", now + days(14));
    check(index.preview("report").ids[0] == 4999, "Frequency");
    check(std::abs(usage->snapshot()[0].score - 1.5) < 1e-10, "Half life");
    usage->record("report_2", now - days(1));
    check(usage->snapshot()[0].score == 1.5, "Backwards clock");
    usage->record("report_3", now + days(28));
    check(index.preview("report").ids[0] == 3, "Recency");
    std::reverse(items.begin(), items.end());
    Index refreshed(std::move(items), usage);
    check(refreshed.preview("report").ids[0] == 4996, "Use follows paths across refreshes");

    char pattern[] = ".build/usage.XXXXXX";
    check(mkdtemp(pattern), "Cannot create usage test directory");
    fs::path file = fs::path(pattern)/"usage.bin";
    Usage loaded;
    check(!loaded.load(file), "Missing history");
    fs::path odd("folder with spaces/\tline\n\xff");
    usage->record(odd, now + days(28));
    check(usage->save(file) && loaded.load(file), "Save/load history");
    struct stat info{};
    check(stat(file.c_str(), &info) == 0 && (info.st_mode & 0777) == 0600, "Private history");
    check(loaded.snapshot().back().path.native() == odd.native(), "Raw path bytes");
    loaded.record(odd, now + days(42));
    check(loaded.snapshot().back().score == 1.5, "Persisted score and timestamp");
    fs::resize_file(file, fs::file_size(file)-1);
    check(!loaded.load(file) && loaded.snapshot().back().score == 1.5, "Truncated history");
    check(usage->save(file), "Atomic replacement");
    std::fstream(file, std::ios::in | std::ios::out | std::ios::binary).seekp(30).put('!');
    check(!loaded.load(file), "Corrupt history");
    Usage bounded;
    bounded.record("old", now);
    bounded.record("old", now);
    for (size_t i = 0; i < Usage::capacity; ++i) bounded.record(std::to_string(i), now + days(42));
    auto kept = bounded.snapshot();
    check(kept.size() == Usage::capacity && std::none_of(kept.begin(), kept.end(),
        [](auto& e) { return e.path == "old"; }), "Evict lowest decayed score");

    std::thread writer([&] {
        for (int i = 0; i < 200; ++i) usage->record("report_4999", now + days(42));
    });
    std::thread reader([&] {
        for (int i = 0; i < 200; ++i) index.preview("report");
    });
    bool saved = true;
    for (int i = 0; i < 50; ++i) {
        index.preview("report");
        refreshed.preview("report");
        if (i % 10 == 0) saved &= usage->save(file);
    }
    reader.join();
    writer.join();
    check(saved && index.preview("report").ids[0] == 4999, "Concurrent save and update");
    fs::remove_all(pattern);
}

static void test(const std::shared_ptr<Model>& model) {
    testNames();
    testPaths();
    testUsage();
    char pattern[] = ".build/test.XXXXXX";
    check(mkdtemp(pattern), "Cannot create test directory");
    fs::path dir(pattern);
    auto note = dir / "untitled.md";
    auto app = dir / "Activity Monitor.app";
    fs::create_directory(app);
    std::ofstream(app / "internal").put('x');
    std::ofstream(dir / ".private").put('x');
    fs::create_directory_symlink("..", dir / "link");
    std::ofstream(note) << "We booked a cabin in the mountains for our family ski trip to Colorado in December.";
    Scan scan;
    scan.append({dir}, false);
    check(scan.items.size() == 2 && scan.items[0].path == app, "Scan pruning failed");
    fs::create_directory(dir / "Drafts");
    Scan folders;
    folders.append({dir}, false);
    check(folders.items.size() == 3 && folders.items[1].folder && !folders.items[2].folder,
          "Folder and file presentation types");
    scan.items.push_back({"Cafe\u0301.txt", false});
    scan.items.push_back({"Mail.app", true});
    scan.items.push_back({"Gmail.app", true});
    scan.items.push_back({"Mailbox.app", true});
    Index index(scan.items);
    auto names = index.preview(" MAIL ");
    check(names.size == 3 && names.ids[0] == 3 && names.ids[1] == 5 && names.ids[2] == 4, "Name ranking");
    check(index.preview("am").size == 1 && index.preview("am").ids[0] == 0, "Initials");
    check(index.preview("café").size == 1, "Unicode normalization");
    check(index.preview(std::string("mail\0box", 8)).size == 0, "Embedded NUL");
    std::vector<Item> many;
    for (int i = 0; i < 512; ++i) many.push_back({"report_" + std::to_string(i), false});
    many.push_back({"Report.app", true});
    Index large(std::move(many));
    auto common = large.preview("report");
    check(common.size == limit && common.ids[0] == 512 && common.ids[1] == 0, "Broad prefix ordering");
    auto rare = large.preview("ort_417");
    check(rare.size == 1 && rare.ids[0] == 417, "Rare substring anchor");
    check(index.embed(model, dir, false) > 0, "Cold graph");
    auto battery = index.search("what is draining my battery");
    check(battery.size && battery.ids[0] == 0, "Intent retrieval");
    check(!index.preview("what is draining my battery").pending, "Warm query");
    check(!index.search("winter vacation").size, "Notes must be opt-in");
    check(index.embed(model, dir, true) == 1, "Incremental note addition");
    auto winter = index.search("winter vacation");
    check(winter.size && winter.ids[0] == 1, "Note retrieval");
    std::reverse(scan.items.begin(), scan.items.end());
    Index warm(scan.items);
    check(warm.embed(model, dir, true) == 0, "Warm index re-encoded unchanged labels");
    auto moved = warm.search("winter vacation");
    check(moved.size && warm.items[moved.ids[0]].path == note, "Mapped graph after reorder");
    std::ofstream(note) << "The finance team signed off on the next quarter hiring plan for engineers.";
    check(warm.embed(model, dir, true) == 1, "Incremental edit");
    check(!warm.search("winter vacation").size, "Retired label or stale result");
    check(warm.search("engineering hiring plans").size, "Edited note not searchable");
    check(warm.embed(model, dir, false) == 0, "Unexpected work disabling notes");
    check(!warm.search("engineering hiring plans").size, "Opt-out failed");
    auto usage = std::make_shared<Usage>();
    Index cached({{"Mailbox.app", true}, {"Mail Client.app", true}}, usage);
    cached.embed(model, dir/"cached", false);
    auto initial = cached.search("mail");
    check(initial.size == 2 && initial.ids[0] == 0 && !cached.preview("mail").pending, "Cached names");
    usage->record("Mail Client.app");
    auto current = cached.preview("mail");
    check(!current.pending && current.size == 2 && current.ids[0] == 1, "Usage after semantic cache hit");
    fs::remove_all(dir);
    std::cout << "Native search checks passed\n";
}

template<class Query>
static void measure(const char* label, Query query) {
    std::array<double, 100> samples{};
    size_t checksum = query();
    for (double& time : samples) {
        auto start = Clock::now();
        checksum += query();
        time = std::chrono::duration<double, std::micro>(Clock::now() - start).count();
    }
    std::sort(samples.begin(), samples.end());
    std::cout << label << " median " << samples[49] << " us, p95 " << samples[94]
              << " us (" << checksum << ")\n";
}

static void benchNames() {
    constexpr size_t n = 50000;
    const char* projects[] = {"Atlas", "Horizon", "Café", "Redwood", "Orchard", "Mercury", "Zephyr",
        "Evergreen", "Northwind", "Pacific", "Nimbus", "Juniper", "Summit", "Aurora", "Riverside"};
    const char* topics[] = {"Budget", "roadmap", "release notes", "design review", "meeting", "Invoices",
        "Screenshot", "Research", "marketing", "trip photos", "user guide", "backup", "report", "archive"};
    const char* suffixes[] = {".pdf", ".docx", ".zip", ".md", ".txt", ".png", ".csv", ".xlsx", ".json"};
    for (bool similar : {false, true}) {
        std::mt19937 rng(42);
        std::vector<Item> items;
        items.reserve(n);
        if (!similar) {
            items = {{"Visual Studio Code.app", true}, {"Google Chrome.app", true}, {"Spotify.app", true},
                     {"2026_Resume_final.pdf", false}, {"System Settings.app", true}};
        }
        while (items.size() < n) {
            auto number = std::to_string(items.size());
            if (similar) {
                items.push_back({"report_" + number + ".txt", false});
                continue;
            }
            std::string project = projects[rng() % std::size(projects)];
            std::string topic = topics[rng() % std::size(topics)];
            std::string suffix = suffixes[rng() % std::size(suffixes)];
            std::string folder = "Documents/" + project + "/";
            switch (rng() % 5) {
                case 0: items.push_back({folder + topic + "-" + number + suffix, false}); break;
                case 1: items.push_back({folder + project + "_" + topic + "_" + number + suffix, false}); break;
                case 2: items.push_back({"Downloads/" + topic + " (" + number + ")" + suffix, false}); break;
                case 3: items.push_back({folder + "2026 " + project + " " + topic + " final " + number + suffix, false}); break;
                default: items.push_back({folder + project + " " + topic + " " + number, false, true}); break;
            }
        }
        for (bool history : {false, true}) {
            auto usage = history ? std::make_shared<Usage>() : nullptr;
            if (usage) {
                for (size_t i = 0; i < 64; ++i) usage->record(items[n-1-i*701].path);
            }
            auto entries = items;
            auto start = Clock::now();
            Index index(std::move(entries), usage);
            std::cout << "50k " << (similar ? "similar" : "varied") << (history ? " + usage" : "")
                      << " build " << std::chrono::duration<double, std::milli>(Clock::now()-start).count()
                      << " ms\n";
            auto run = [&](const char* label, const std::string& text) {
                measure(label, [&] {
                    auto hits = index.preview(text);
                    return hits.size + hits.ids[0];
                });
            };
            run("prefix", "report");
            run("exact", similar ? "report_43210.txt" : items[43210].name());
            run("substring", similar ? "ort_43210" : "esume_final");
            run("words", similar ? "txt report" : "settings system");
            run("abbreviation", similar ? "reptxt" : "vscode");
            run("typo", similar ? "repotr" : "chrme");
            run("mixed", similar ? "txt repotr" : "google chrme");
            run("long hit", similar ? "txt 43210 report" : "final review design 2026 atlas");
            run("long miss", "quarterly marketing plan for the upcoming conference");
            run("miss", similar ? "repottx" : "unfindable");
        }
    }
}

static void normalize(Vector& v) {
    float scale = 1.f / std::sqrt(std::inner_product(v.begin(), v.end(), v.begin(), 0.f));
    for (auto& x : v) x *= scale;
}

static void bench(const Model& model) {
    constexpr size_t n = 50000;
    std::vector<Item> items;
    for (size_t i = 0; i < n; ++i)
        items.push_back({"report_" + std::to_string(i) + ".txt", false});
    Index index(std::move(items));
    measure("prefix", [&] { return index.preview("report").size; });
    measure("exact", [&] { return index.preview("report_43210.txt").size; });
    std::mt19937 rng(42);
    std::normal_distribution<float> gaussian;
    std::vector<Vector> matrix(n), centers((n + 31) / 32);
    for (auto& c : centers) for (float& value : c) value = gaussian(rng);
    auto sample = [&](Vector c) {
        for (float& x : c) x += gaussian(rng);
        normalize(c);
        return c;
    };
    for (size_t i = 0; i < n; ++i) matrix[i] = sample(centers[i / 32]);
    auto start = Clock::now();
    auto graph = makeGraph(n);
    for (size_t i = 0; i < n; ++i) graph.add(i, matrix[i].data(), 0).error.raise();
    std::cout << "50k graph build " << std::chrono::duration<double>(Clock::now()-start).count()
              << " s, " << graph.serialized_length() / 1048576.0 << " MiB\n";
    measure("name miss + query inference + graph (uncached)", [&] {
        auto names = index.preview("a vacation plan");
        auto row = model.encode({"a vacation plan"});
        auto hits = graph.search(row[0].data(), 40, 0);
        hits.error.raise();
        return names.size + hits.size();
    });
    size_t correct = 0;
    std::vector<std::pair<float, size_t>> scores(n);
    for (size_t i = 0; i < 100; ++i) {
        auto q = sample(centers[i]);
        for (size_t j = 0; j < n; ++j)
            scores[j] = {-std::inner_product(q.begin(), q.end(), matrix[j].begin(), 0.f), j};
        std::partial_sort(scores.begin(), scores.begin()+8, scores.end());
        auto hits = graph.search(q.data(), 40, 0);
        hits.error.raise();
        for (size_t j = 0; j < 8; ++j)
            for (size_t k = 0; k < 8; ++k)
                correct += size_t(hits[j].member.key) == scores[k].second;
    }
    std::cout << "Clustered recall@8 vs float32 exhaustive: " << correct / 8.0 << "%\n";
}

int main(int argc, char** argv) try {
    if (argc != 2) throw std::runtime_error("Usage: .build/lumen test|test-usage|bench|bench-names");
    std::string command(argv[1]);
    if (command == "bench-names") { benchNames(); return 0; }
    if (command == "test-usage") { testUsage(); return 0; }
    auto model = std::make_shared<Model>(Model::artifact(".build/model"));
    if (command == "test") test(model);
    else if (command == "bench") bench(*model);
    else throw std::runtime_error("Unknown command");
    return 0;
} catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
}
