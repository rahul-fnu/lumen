#pragma once

#include "models/model.hpp"
#include "usage.hpp"
#include <array>
#include <atomic>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace lumen {
using Id = uint32_t;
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
    static bool includes(const fs::path& relative);
    static bool relevant(const fs::path& relative, bool structural, bool notes);
};

class Index {
    struct Impl;
    std::unique_ptr<Impl> impl;
public:
    const std::vector<Item> items;
    explicit Index(std::vector<Item> entries, std::shared_ptr<Usage> usage = nullptr);
    ~Index();
    // Publish the immutable graph only after all labels have been indexed.
    size_t embed(std::shared_ptr<Model> model, const fs::path& cache, bool notes,
                 const std::atomic_bool* stop = nullptr);
    Results preview(const std::string& text) const;
    Results search(const std::string& text) const;
};
} // namespace lumen
