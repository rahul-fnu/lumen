#import <CoreML/CoreML.h>
#include "model.hpp"
#include "tokenizer.hpp"
#include <cmath>

namespace lumen {
namespace {
constexpr size_t width = 256;
static_assert(maxTokens <= width);

[[noreturn]] void failed(NSError *error) {
    throw std::runtime_error(error ? error.localizedDescription.UTF8String : "Core ML prediction failed");
}

MLMultiArray *input(const int32_t* values) {
    NSError *error = nil;
    MLMultiArray *array = [[MLMultiArray alloc] initWithShape:@[@1, @(width)]
        dataType:MLMultiArrayDataTypeInt32 error:&error];
    if (!array) failed(error);
    [array getMutableBytesWithHandler:^(void *bytes, NSInteger, NSArray<NSNumber *> *strides) {
        auto dst = static_cast<int32_t*>(bytes);
        size_t stride = strides[1].unsignedIntegerValue;
        for (size_t i = 0; i < width; ++i) dst[i * stride] = values[i];
    }];
    return array;
}

id<MLFeatureProvider> features(const Tokens& tokens) {
    std::array<int32_t, width> ids{}, mask{}, segments{};
    std::copy(tokens.begin(), tokens.end(), ids.begin());
    std::fill_n(mask.begin(), tokens.size(), 1);
    NSError *error = nil;
    auto provider = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{
        @"input_ids": input(ids.data()), @"attention_mask": input(mask.data()),
        @"token_type_ids": input(segments.data())
    } error:&error];
    if (!provider) failed(error);
    return provider;
}

void readEmbedding(id<MLFeatureProvider> prediction, Vector& row) {
    MLMultiArray *output = [prediction featureValueForName:@"div_1"].multiArrayValue;
    if (output.dataType != MLMultiArrayDataTypeFloat16 || output.shape.count != 2 ||
        output.shape[0].integerValue != 1 || output.shape[1].unsignedIntegerValue != row.size())
        throw std::runtime_error("Unexpected Core ML MiniLM output");
    float *dst = row.data();
    size_t stride = output.strides[1].unsignedIntegerValue;
    [output getBytesWithHandler:^(const void *bytes, NSInteger) {
        auto values = static_cast<const __fp16*>(bytes);
        for (size_t i = 0; i < std::tuple_size_v<Vector>; ++i) dst[i] = values[i * stride];
    }];
    // The package includes masked pooling and normalization; correct FP16 rounding.
    float sum = 0;
    for (float v : row) sum += v * v;
    if (!(sum > 0) || !std::isfinite(sum)) throw std::runtime_error("Invalid Core ML embedding");
    float scale = 1.f / std::sqrt(sum);
    for (float& v : row) v *= scale;
}
} // namespace

struct Model::Impl {
    Tokenizer tokenizer;
    MLModel *session;

    explicit Impl(const fs::path& path) : tokenizer(path.parent_path()) {
        @autoreleasepool {
            NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
            MLModelConfiguration *config = [MLModelConfiguration new];
            config.computeUnits = MLComputeUnitsAll;
            NSError *error = nil;
            session = [MLModel modelWithContentsOfURL:url configuration:config error:&error];
            if (!session) failed(error);
        }
    }
};

fs::path Model::artifact(const fs::path& directory) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        if ([bundle.bundlePath.pathExtension isEqualToString:@"app"])
            return fs::path(bundle.resourcePath.fileSystemRepresentation) / "MiniLM.mlmodelc";
    }
    return directory / "MiniLM.mlmodelc";
}

const char* Model::indexFile() { return "minilm-coreml-fp16-v1.usearch"; }
Model::Model(const fs::path& file) : impl(std::make_unique<Impl>(file)) {}
Model::~Model() = default;

std::vector<Vector> Model::encode(const std::vector<std::string>& texts) const {
    std::vector<Vector> rows(texts.size());
    if (texts.empty()) return rows;
    @autoreleasepool {
        NSError *error = nil;
        if (texts.size() == 1) {
            auto inputs = features(impl->tokenizer.tokenize(texts.front()));
            auto prediction = [impl->session predictionFromFeatures:inputs error:&error];
            if (!prediction) failed(error);
            readEmbedding(prediction, rows.front());
        } else {
            NSMutableArray<id<MLFeatureProvider>> *inputs = [NSMutableArray arrayWithCapacity:texts.size()];
            for (auto& text : texts) [inputs addObject:features(impl->tokenizer.tokenize(text))];
            auto batch = [[MLArrayBatchProvider alloc] initWithFeatureProviderArray:inputs];
            auto output = [impl->session predictionsFromBatch:batch options:[MLPredictionOptions new] error:&error];
            if (!output) failed(error);
            if (size_t(output.count) != texts.size()) throw std::runtime_error("Incomplete Core ML batch");
            for (size_t i = 0; i < rows.size(); ++i) readEmbedding([output featuresAtIndex:i], rows[i]);
        }
    }
    return rows;
}
} // namespace lumen
