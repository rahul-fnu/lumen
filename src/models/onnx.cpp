#include "model.hpp"
#include "tokenizer.hpp"
#include <onnxruntime_cxx_api.h>
#include <cmath>

namespace lumen {
namespace {
Ort::SessionOptions options(bool optimized) {
    Ort::SessionOptions opts;
    opts.SetIntraOpNumThreads(1);
    opts.SetInterOpNumThreads(1);
    opts.SetGraphOptimizationLevel(optimized ? ORT_DISABLE_ALL : ORT_ENABLE_ALL);
    return opts;
}
} // namespace

struct Model::Impl {
    Tokenizer tokenizer;
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR, "Lumen"};
    Ort::Session session;
    Ort::MemoryInfo cpu = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);

    explicit Impl(const fs::path& file)
        : tokenizer(file.parent_path()), session(env, file.c_str(), options(file.extension() == ".ort")) {}
};

fs::path Model::artifact(const fs::path& directory) {
    auto optimized = directory / "minilm-int8-v1.ort";
    return fs::exists(optimized) ? optimized : directory / "model_quantized.onnx";
}

const char* Model::indexFile() { return "minilm-native-v1.usearch"; }
Model::Model(const fs::path& file) : impl(std::make_unique<Impl>(file)) {}
Model::~Model() = default;

std::vector<Vector> Model::encode(const std::vector<std::string>& texts) const {
    if (texts.empty()) return {};
    std::vector<Tokens> tokens;
    tokens.reserve(texts.size());
    size_t width = 0;
    for (auto& text : texts) {
        tokens.push_back(impl->tokenizer.tokenize(text));
        width = std::max(width, tokens.back().size());
    }
    size_t cells = texts.size() * width;
    std::vector<int64_t> data(cells * 3);
    for (size_t i = 0; i < tokens.size(); ++i) {
        std::copy(tokens[i].begin(), tokens[i].end(), data.data() + i * width);
        std::fill_n(data.data() + cells + i * width, tokens[i].size(), 1);
    }
    int64_t shape[]{int64_t(texts.size()), int64_t(width)};
    auto tensor = [&](size_t offset) {
        return Ort::Value::CreateTensor<int64_t>(impl->cpu, data.data() + offset, cells, shape, 2);
    };
    Ort::Value inputs[]{tensor(0), tensor(cells), tensor(2 * cells)};
    const char* names[]{"input_ids", "attention_mask", "token_type_ids"};
    const char* outputs[]{"last_hidden_state"};
    auto output = impl->session.Run(Ort::RunOptions{nullptr}, names, inputs, 3, outputs, 1);
    const float* hidden = output[0].GetTensorData<float>();
    std::vector<Vector> vectors(texts.size());
    if (output[0].GetTensorTypeAndShapeInfo().GetElementCount() != cells * vectors[0].size())
        throw std::runtime_error("Unexpected MiniLM output shape");
    for (size_t i = 0; i < vectors.size(); ++i) {
        auto& row = vectors[i];
        for (size_t t = 0; t < tokens[i].size(); ++t) {
            auto token = hidden + (i * width + t) * row.size();
            for (size_t j = 0; j < row.size(); ++j) row[j] += token[j];
        }
        float sum = 0;
        for (float v : row) sum += v * v;
        if (!(sum > 0) || !std::isfinite(sum)) throw std::runtime_error("Invalid MiniLM output");
        float scale = 1.f / std::sqrt(sum);
        for (float& v : row) v *= scale;
    }
    return vectors;
}
} // namespace lumen
