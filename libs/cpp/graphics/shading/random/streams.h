#pragma once

#include "hash.h"

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang assume_nonnull begin
#pragma clang unsafe_buffer_usage begin
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline uint32_t metal_seed_turned(const uint32_t word, const uint32_t bits) { return word << bits | word >> (32U - bits); }

static inline uint32_t metal_seed_scaled(const uint32_t word, const uint32_t factor) { return (uint32_t)((uint64_t)word * factor & 0xFFFFFFFFU); }

static inline uint32_t metal_seed_joined(const uint32_t held, const uint32_t word) { return (uint32_t)((uint64_t)held + word & 0xFFFFFFFFU); }

static inline uint32_t metal_seed_word(const uint8_t* const bytes) { return (uint32_t)bytes[0] | (uint32_t)bytes[1] << 8U | (uint32_t)bytes[2] << 16U | (uint32_t)bytes[3] << 24U; }

static inline uint32_t metal_seed_after_word(const uint32_t held, const uint32_t word) {
    return metal_seed_scaled(metal_seed_turned(metal_seed_joined(held, metal_seed_scaled(word, 3266489917U)), 17U), 668265263U);
}

static inline uint32_t metal_seed_after_byte(const uint32_t held, const uint8_t byte) {
    return metal_seed_scaled(metal_seed_turned(metal_seed_joined(held, metal_seed_scaled(byte, 374761393U)), 11U), 2654435761U);
}

static inline uint32_t metal_seed_lane(const uint8_t* const bytes, const uint32_t stripes, const uint32_t held) {
    return stripes == 0U
               ? held
               : metal_seed_lane(bytes + 16, stripes - 1U, metal_seed_scaled(metal_seed_turned(metal_seed_joined(held, metal_seed_scaled(metal_seed_word(bytes), 2246822519U)), 13U), 2654435761U));
}

static inline uint32_t metal_seed_lanes(const uint8_t* const bytes, const uint32_t stripes) {
    const uint32_t first = metal_seed_turned(metal_seed_lane(bytes, stripes, 606290984U), 1U);
    const uint32_t second = metal_seed_turned(metal_seed_lane(bytes + 4, stripes, 2246822519U), 7U);
    const uint32_t third = metal_seed_turned(metal_seed_lane(bytes + 8, stripes, 0U), 12U);
    const uint32_t fourth = metal_seed_turned(metal_seed_lane(bytes + 12, stripes, 1640531535U), 18U);
    return metal_seed_joined(metal_seed_joined(first, second), metal_seed_joined(third, fourth));
}

static inline uint32_t metal_seed_mixed(const uint32_t held) {
    const uint32_t first = metal_seed_scaled(held ^ held >> 15U, 2246822519U);
    const uint32_t second = metal_seed_scaled(first ^ first >> 13U, 3266489917U);
    return second ^ second >> 16U;
}

static inline uint32_t metal_seed_rest(const uint8_t* const bytes, const uint32_t count, const uint32_t held) {
    return count >= 4U  ? metal_seed_rest(bytes + 4, count - 4U, metal_seed_after_word(held, metal_seed_word(bytes)))
           : count > 0U ? metal_seed_rest(bytes + 1, count - 1U, metal_seed_after_byte(held, bytes[0]))
                        : metal_seed_mixed(held);
}

static inline uint32_t metal_seed_stream(const char* const name) {
    const uint8_t* const bytes = (const uint8_t*)name;
    const uint32_t count = (uint32_t)__builtin_strlen(name);
    const uint32_t stripes = count / 16U;
    return metal_seed_rest(bytes + 16U * stripes, count % 16U, metal_seed_joined(stripes > 0U ? metal_seed_lanes(bytes, stripes) : 374761393U, count));
}

static inline uint32_t metal_seed_use(const uint32_t stream, const uint32_t use) { return metal_seed_mixed(metal_seed_after_word(metal_seed_after_word(374761393U + 8U, stream), use)); }

static inline uint32_t metal_seed_hashed(const metal_seed_parameters seed) {
    return metal_seed_mixed(metal_seed_after_word(metal_seed_after_word(metal_seed_after_word(374761393U + 12U, (uint32_t)seed.seed), seed.draw), seed.stream));
}

#pragma clang diagnostic pop
#pragma clang unsafe_buffer_usage end
#pragma clang assume_nonnull end

#endif
