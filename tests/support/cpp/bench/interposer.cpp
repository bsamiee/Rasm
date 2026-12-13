#include "bench/interposer.h"

#if defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)

#include <malloc/_malloc.h>
#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <span>
#include <tuple>

namespace {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Function>
struct Interposition {
    decltype(Function) replacement;
    decltype(Function) original{Function};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto Record>
constexpr auto record_block = [](const void* const block, std::uint64_t epoch) static noexcept {
    if (epoch != 0U && block != nullptr) {
        Record(malloc_size(block), epoch);
    }
};

auto batch_view(void** const blocks, std::size_t count) noexcept -> std::span<void* const> {
#pragma clang unsafe_buffer_usage begin
    return blocks != nullptr ? std::span<void* const>{blocks, count} : std::span<void* const>{};
#pragma clang unsafe_buffer_usage end
}

template <auto Record>
auto record_batch(std::span<void* const> batch) noexcept -> void {
    const auto epoch = batch.empty() ? 0U : rasm_bench_tracking_epoch();
    const auto tracked = epoch != 0U ? batch : std::span<void* const>{};
    std::ranges::for_each(tracked, std::bind_back(record_block<Record>, epoch));
}

template <auto Function>
constexpr Interposition<Function> allocates{
    .replacement =
        [](auto... arguments) static {
            auto* const block = allocates<Function>.original(arguments...);
            record_block<rasm_bench_record_alloc>(block, rasm_bench_tracking_epoch());
            return block;
        },
};

template <auto Function>
constexpr Interposition<Function> writes{
    .replacement =
        [](void** const block, auto... arguments) static {
            const int status = writes<Function>.original(block, arguments...);
            if (status == 0 && block != nullptr) {
                record_block<rasm_bench_record_alloc>(*block, rasm_bench_tracking_epoch());
            }
            return status;
        },
};

template <auto Function, std::size_t PointerIndex = 0U>
constexpr Interposition<Function> frees{
    .replacement =
        [](auto... arguments) static {
            record_block<rasm_bench_record_free>(arguments...[PointerIndex], rasm_bench_tracking_epoch());
            frees<Function, PointerIndex>.original(arguments...);
        },
};

template <auto Function, std::size_t PointerIndex = 0U, bool ReleasesOnFailure = false>
constexpr Interposition<Function> reallocates{
    .replacement =
        [](auto... arguments) static {
            const auto epoch = rasm_bench_tracking_epoch();
            const bool had_input = arguments...[PointerIndex] != nullptr;
            const auto prior_bytes = epoch != 0U && had_input ? malloc_size(arguments...[PointerIndex]) : 0U;
            auto* const block = reallocates<Function, PointerIndex, ReleasesOnFailure>.original(arguments...);
            const bool allocated = block != nullptr;
            const bool released = had_input && (allocated || ReleasesOnFailure);
            if (epoch != 0U && (allocated || released)) {
                rasm_bench_record_realloc(allocated ? malloc_size(block) : 0U, released ? prior_bytes : 0U, allocated, released, epoch);
            }
            return block;
        },
};

constexpr Interposition<malloc_zone_batch_malloc> allocates_batch{
    .replacement =
        [](malloc_zone_t* const zone, std::size_t size, void** const blocks, unsigned requested) static {
            const auto count = allocates_batch.original(zone, size, blocks, requested);
            record_batch<rasm_bench_record_alloc>(batch_view(blocks, count));
            return count;
        },
};

constexpr Interposition<malloc_zone_batch_free> frees_batch{
    .replacement =
        [](malloc_zone_t* const zone, void** const blocks, unsigned count) static {
            record_batch<rasm_bench_record_free>(batch_view(blocks, count));
            frees_batch.original(zone, blocks, count);
        },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[gnu::used, gnu::section("__DATA,__interpose")]] constinit const std::tuple interpositions{
    allocates<malloc>,
    allocates<calloc>,
    allocates<valloc>,
    reallocates<realloc>,
    reallocates<reallocf, 0U, true>,
    allocates<aligned_alloc>,
    writes<posix_memalign>,
    frees<free>,
    allocates<malloc_zone_malloc>,
    allocates<malloc_zone_calloc>,
    allocates<malloc_zone_valloc>,
    reallocates<malloc_zone_realloc, 1U>,
    allocates<malloc_zone_memalign>,
    frees<malloc_zone_free, 1U>,
    allocates_batch,
    frees_batch,
    allocates<malloc_zone_malloc_with_options>,
    allocates<malloc_type_zone_malloc_with_options>,
    allocates<malloc_type_malloc>,
    allocates<malloc_type_calloc>,
    allocates<malloc_type_valloc>,
    frees<malloc_type_free>,
    reallocates<malloc_type_realloc>,
    allocates<malloc_type_aligned_alloc>,
    writes<malloc_type_posix_memalign>,
    allocates<malloc_type_zone_malloc>,
    allocates<malloc_type_zone_calloc>,
    allocates<malloc_type_zone_valloc>,
    reallocates<malloc_type_zone_realloc, 1U>,
    allocates<malloc_type_zone_memalign>,
    frees<malloc_type_zone_free, 1U>,
};
static_assert(sizeof(interpositions) == std::tuple_size_v<decltype(interpositions)> * 2U * sizeof(decltype(&malloc)));

}

#endif
