#pragma once
#include <metal_stdlib>

// --- [VALUES] --------------------------------------------------------------------------

template <typename... Texture>
constexpr constant bool instantiated = ((sizeof(Texture) > 0) && ...);

template <typename Value, metal::memory_coherence Coherence, metal::access... Access>
constexpr constant bool instantiated_accesses =
    instantiated<metal::texture2d<Value, Access, Coherence>..., metal::texture2d_array<Value, Access, Coherence>..., metal::texture3d<Value, Access, Coherence>...>;

template <metal::memory_coherence Coherence, typename... Value>
constexpr constant bool instantiated_values = (instantiated_accesses<Value, Coherence, metal::access::sample, metal::access::read, metal::access::write, metal::access::read_write> && ...);

static_assert(instantiated_values<metal::memory_coherence_threadgroup, float, half, uint> && instantiated_values<metal::memory_coherence_device, float, half, uint>);
