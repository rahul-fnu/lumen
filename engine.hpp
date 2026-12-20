#pragma once

#include <array>
#include <atomic>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>

namespace lumen {
namespace fs = std::filesystem;
using Id = uint32_t;
using Vector = std::array<float, 384>;
constexpr size_t limit = 8;

struct Item {
    fs::path path;
    bool app;
    bool folder = false;
    std::string name() const;
};

struct Results {
    std::array<Id, limit> ids{};
    size_t size = 0;
    bool pending = false;
    void add(Id id);
};

struct Scan {
    std::vector<Item> items;
    size_t errors = 0;
    void append(const std::vector<fs::path>& roots, bool appsOnly);
};

class Model {
    struct Impl;
    std::unique_ptr<Impl> impl;
public:
    static fs::path artifact(const fs::path& directory);
    static const char* indexFile();
    explicit Model(const fs::path& artifact);
    ~Model();
    std::vector<Vector> encode(const std::vector<std::string>& texts) const;
};

class Index {
    struct Impl;
    std::unique_ptr<Impl> impl;
public:
    const std::vector<Item> items;
    explicit Index(std::vector<Item> entries);
    ~Index();
    // Publish the immutable graph only after all labels have been indexed.
    size_t embed(std::shared_ptr<Model> model, const fs::path& cache, bool notes,
                 const std::atomic_bool* stop = nullptr);
    Results preview(const std::string& text) const;
    Results search(const std::string& text) const;
};
} // namespace lumen
