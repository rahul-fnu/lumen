#include "models/model.hpp"
#include <onnxruntime_cxx_api.h>
#include <algorithm>
#include <cmath>
#include <iostream>
#include <unistd.h>

using namespace lumen;

static void optimize(const fs::path& input, const fs::path& output) {
    Ort::Env env(ORT_LOGGING_LEVEL_ERROR, "Lumen");
    Ort::SessionOptions opts;
    opts.SetIntraOpNumThreads(1);
    opts.SetInterOpNumThreads(1);
    opts.SetGraphOptimizationLevel(ORT_ENABLE_ALL);
    opts.SetOptimizedModelFilePath(output.c_str());
    opts.AddConfigEntry("session.save_model_format", "ORT");
    Ort::Session session(env, input.c_str(), opts);
}

int main() try {
    const fs::path dir = ".build/model";
    const auto input = dir / "model_quantized.onnx";
    const auto tmp = dir / ("stage-" + std::to_string(getpid()) + ".ort");
    const auto output = dir / "minilm-int8-v1.ort";
    struct Cleanup {
        fs::path path;
        ~Cleanup() { std::error_code ec; fs::remove(path, ec); }
    } cleanup{tmp};
    optimize(input, tmp);
    Model source(input), optimized(tmp);
    float worst = 0;
    for (const auto& texts : std::vector<std::vector<std::string>>{
             {"winter vacation"}, {"Calendar", "what is draining my battery", "café notes"}}) {
        auto expected = source.encode(texts);
        auto actual = optimized.encode(texts);
        for (size_t i = 0; i < expected.size(); ++i)
            for (size_t j = 0; j < expected[i].size(); ++j)
                worst = std::max(worst, std::abs(expected[i][j] - actual[i][j]));
    }
    if (worst > 0.00001f) throw std::runtime_error("Optimized model changed MiniLM embeddings");
    fs::rename(tmp, output);
    std::cout << "Optimized " << output << " (maximum embedding difference " << worst << ")\n";
    return 0;
} catch (const std::exception& error) {
    std::cerr << "Model optimization failed: " << error.what() << '\n';
    return 1;
}
