#pragma once

#include <array>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>

namespace lumen {
namespace fs = std::filesystem;
using Vector = std::array<float, 384>;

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
} // namespace lumen
