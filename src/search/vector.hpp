#pragma once

#include "models/model.hpp"
#include <stdexcept>
#include <usearch/index_dense.hpp>
#if defined(__aarch64__)
#include <arm_neon.h>
#elif defined(__F16C__) && defined(__FMA__)
#include <immintrin.h>
#endif

namespace lumen {
namespace us = unum::usearch;
using Graph = us::index_dense_t;
constexpr size_t dimensions = std::tuple_size_v<Vector>;
constexpr size_t exactLimit = 4096;

// MiniLM vectors are unit length. Accumulate half-precision products in
// float32 without recomputing the two norms for every graph edge.
inline float distance(size_t a, size_t b) {
#if defined(__aarch64__)
    auto x = reinterpret_cast<const float16_t*>(a);
    auto y = reinterpret_cast<const float16_t*>(b);
    float32x4_t lo = vdupq_n_f32(0), hi = lo;
    for (size_t i = 0; i < dimensions; i += 8) {
        float16x8_t u = vld1q_f16(x + i), v = vld1q_f16(y + i);
        lo = vfmaq_f32(lo, vcvt_f32_f16(vget_low_f16(u)), vcvt_f32_f16(vget_low_f16(v)));
        hi = vfmaq_f32(hi, vcvt_f32_f16(vget_high_f16(u)), vcvt_f32_f16(vget_high_f16(v)));
    }
    return 1.f - vaddvq_f32(vaddq_f32(lo, hi));
#elif defined(__F16C__) && defined(__FMA__)
    auto load = [](size_t ptr) {
        return _mm256_cvtph_ps(_mm_loadu_si128(reinterpret_cast<const __m128i*>(ptr)));
    };
    __m256 lo = _mm256_setzero_ps(), hi = lo;
    for (size_t i = 0; i < dimensions * 2; i += 32) {
        lo = _mm256_fmadd_ps(load(a+i), load(b+i), lo);
        hi = _mm256_fmadd_ps(load(a+i+16), load(b+i+16), hi);
    }
    __m256 sum = _mm256_add_ps(lo, hi);
    __m128 h = _mm_add_ps(_mm256_castps256_ps128(sum), _mm256_extractf128_ps(sum, 1));
    h = _mm_hadd_ps(h, h);
    return 1.f - _mm_cvtss_f32(_mm_hadd_ps(h, h));
#else
    auto x = reinterpret_cast<const us::f16_t*>(a);
    auto y = reinterpret_cast<const us::f16_t*>(b);
    float sum = 0;
    for (size_t i = 0; i < dimensions; ++i)
        sum += float(x[i]) * float(y[i]);
    return 1.f - sum;
#endif
}

inline us::metric_punned_t metric() {
    return us::metric_punned_t::stateless(dimensions, reinterpret_cast<uintptr_t>(&distance),
        us::metric_punned_signature_t::array_array_k, us::metric_kind_t::ip_k, us::scalar_kind_t::f16_k);
}

inline Graph makeGraph(size_t capacity) {
    return Graph::make(metric(), {16, 128, 128}, UINT64_MAX, {capacity, 1});
}

inline Graph loadGraph(const fs::path& path, bool view) {
    Graph graph = Graph::make(path.c_str(), view);
    if (graph.dimensions() != dimensions || graph.scalar_kind() != us::scalar_kind_t::f16_k)
        throw std::runtime_error("Incompatible vector cache: " + path.string());
    graph.change_metric(metric());
    graph.change_expansion_search(128);
    return graph;
}
} // namespace lumen
