/**
 * sse2neon_min.hpp — 让 ART 的 N16 节点能在 aarch64 (ARM NEON) 上编译
 *
 * 背景:
 *   third-party/art/N16_impl.hpp 用 SSE2 intrinsics 在 16 字节的 key 数组上做
 *   并行比较。这段代码是 x86 专用的,在 aarch64 上会因为找不到 <emmintrin.h>
 *   而整个构建失败 —— 即使我们要跑的 4 个 PMA 算法根本不用 ART,
 *   它也和主程序编进同一个二进制。
 *
 * 这个头文件只实现 N16_impl.hpp 实际用到的那 5 个 intrinsic,用 NEON 等价实现。
 * 语义与 x86 完全一致(包括 _mm_movemask_epi8 的位序)。
 *
 * 不是通用的 sse2neon 移植 —— 只覆盖此处所需,刻意保持小而可审阅。
 * 需要更全的移植请用 https://github.com/DLTcollab/sse2neon
 */
#ifndef RMA_SSE2NEON_MIN_HPP
#define RMA_SSE2NEON_MIN_HPP

#if defined(__aarch64__) || defined(__ARM_NEON) || defined(_M_ARM64)

#include <arm_neon.h>
#include <cstdint>

typedef int8x16_t __m128i_arm;
#define __m128i __m128i_arm

/** 把同一个 int8 广播到 16 个通道 */
static inline __m128i _mm_set1_epi8(int8_t v) {
    return vdupq_n_s8(v);
}

/** 非对齐加载 16 字节 */
static inline __m128i _mm_loadu_si128(const __m128i *p) {
    return vld1q_s8(reinterpret_cast<const int8_t *>(p));
}

/** 逐通道有符号小于比较,结果为 0x00 / 0xFF */
static inline __m128i _mm_cmplt_epi8(__m128i a, __m128i b) {
    return vreinterpretq_s8_u8(vcltq_s8(a, b));
}

/** 逐通道相等比较,结果为 0x00 / 0xFF */
static inline __m128i _mm_cmpeq_epi8(__m128i a, __m128i b) {
    return vreinterpretq_s8_u8(vceqq_s8(a, b));
}

/**
 * 取每个字节的最高位,拼成一个 16 位掩码(通道 i -> bit i)。
 *
 * NEON 没有直接对应的指令。做法:先把每字节右移 7 位只留符号位,
 * 再用一个每字节权重为 1,2,4,...,128 的常量向量做加权求和,
 * 低 8 通道得到低字节、高 8 通道得到高字节,最后拼起来。
 */
static inline int _mm_movemask_epi8(__m128i a) {
    const uint8x16_t signbits = vshrq_n_u8(vreinterpretq_u8_s8(a), 7);
    const uint8x16_t weights  = { 1, 2, 4, 8, 16, 32, 64, 128,
                                  1, 2, 4, 8, 16, 32, 64, 128 };
    const uint8x16_t weighted = vandq_u8(signbits, weights);
    // 各 8 字节半区分别横向求和 -> 低字节 / 高字节
    const uint8_t lo = vaddv_u8(vget_low_u8(weighted));
    const uint8_t hi = vaddv_u8(vget_high_u8(weighted));
    return static_cast<int>(lo) | (static_cast<int>(hi) << 8);
}

#endif /* aarch64 */
#endif /* RMA_SSE2NEON_MIN_HPP */
