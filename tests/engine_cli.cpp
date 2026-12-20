#include "search/engine.hpp"
#include "search/vector.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <fstream>
#include <iostream>
#include <numeric>
#include <random>
#include <unistd.h>

using namespace lumen;
using Clock = std::chrono::steady_clock;

static void check(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

static void test(const std::shared_ptr<Model>& model) {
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
    if (argc != 2) throw std::runtime_error("Usage: .build/lumen test|bench");
    auto model = std::make_shared<Model>(Model::artifact(".build/model"));
    std::string command(argv[1]);
    if (command == "test") test(model);
    else if (command == "bench") bench(*model);
    else throw std::runtime_error("Unknown command");
    return 0;
} catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
}
