#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <limits>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "bench/ledger.h"
#include "bench/trace.hpp"

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" {
extern void (*malloc_logger)(std::uint32_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uint32_t);

#define BENCH_OBJC_IMPORT(symbol, counter) void import_##symbol() noexcept __asm__("_" #symbol);
BENCH_OBJC_IMPORTS(BENCH_OBJC_IMPORT)
#undef BENCH_OBJC_IMPORT
}

alignas(128) constinit std::atomic<std::uint64_t> bench::Objc_traffic::retain{};
alignas(128) constinit std::atomic<std::uint64_t> bench::Objc_traffic::release{};
alignas(128) constinit std::atomic<std::uint64_t> bench::Objc_traffic::autorelease{};
alignas(128) constinit std::atomic<std::uint64_t> bench::Objc_traffic::msg_send{};

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Configuration {
    pthread_key_t context;
    std::array<bench::Image, 4> allocators;
};

enum class Missing_size : std::uint32_t { allocated = 1U, released = 2U };

struct Malloc_request {
    malloc_zone_t* zone;
    const void* allocated;
    std::uintptr_t released;
    std::optional<std::size_t> resize;

    static auto decode(std::uint32_t type, std::uintptr_t zone, std::uintptr_t old, std::uintptr_t requested, std::uintptr_t result) noexcept -> std::optional<Malloc_request> {
        constexpr std::uint32_t allocation = 2U;
        constexpr std::uint32_t deallocation = 4U;
        constexpr std::uint32_t has_zone = 8U;
        const bool allocates = (type & allocation) != 0U;
        const bool frees = (type & deallocation) != 0U;
        const auto* const allocated = allocates ? std::bit_cast<const void*>(result) : nullptr;
        const auto released = frees ? old : 0U;
        const bool valid = (type & has_zone) != 0U && (allocates ? allocated != nullptr : released != 0U);
        return valid
                   ? std::optional{Malloc_request{
                         .zone = std::bit_cast<malloc_zone_t*>(zone), .allocated = allocated, .released = released, .resize = allocates && frees ? std::optional<std::size_t>{requested} : std::nullopt
                     }}
                   : std::nullopt;
    }
};

struct Objc_binding {
    void (*entry)() noexcept;
    const std::atomic<std::uint64_t>* counter;
};

class Saved_errno final {
public:
    Saved_errno() noexcept = default;
    Saved_errno(Saved_errno&&) = delete;
    auto operator=(Saved_errno&&) -> Saved_errno& = delete;

    ~Saved_errno() { errno = value_; }

private:
    int value_{errno};
};

#define BENCH_OBJC_BINDING(symbol, event) Objc_binding{.entry = &import_##symbol, .counter = &bench::Objc_traffic::event},
constexpr std::array objc_bindings{BENCH_OBJC_IMPORTS(BENCH_OBJC_BINDING)};
#undef BENCH_OBJC_BINDING

constinit std::atomic<const Configuration*> active{};
constinit bool logger_complete{true};
constinit std::atomic<std::uint32_t> missing_sizes{};
constexpr char callback_marker{};
constexpr auto unavailable = std::numeric_limits<double>::quiet_NaN();
static_assert(decltype(active)::is_always_lock_free && decltype(missing_sizes)::is_always_lock_free);
static_assert(std::atomic_ref<decltype(malloc_logger)>::is_always_lock_free && std::atomic_ref<decltype(malloc_logger)>::required_alignment <= alignof(decltype(malloc_logger)));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> bench::Image {
    Dl_info info{};
    unsigned long size{};
    const bool found = dladdr(std::bit_cast<const void*>(symbol), &info) != 0;
    const auto* const text = found ? getsegmentdata(static_cast<const mach_header_64*>(info.dli_fbase), "__TEXT", &size) : nullptr;
    return {.begin = std::bit_cast<std::uintptr_t>(text), .size = size};
}

auto configuration() noexcept -> const std::optional<Configuration>& {
    static const auto prepared = []() static noexcept -> std::optional<Configuration> {
        pthread_key_t context{};
        const auto describe = [&context]() noexcept -> Configuration {
            return {
                .context = context,
                .allocators = {
                    image_of(bench::function_address(&bench_ledger_start)),
                    image_of(bench::function_address(&malloc_size)),
                    image_of(bench::function_address(static_cast<void* (*)(std::size_t)>(&::operator new))),
                    bench::interposer_image(image_of)
                }
            };
        };
        return pthread_key_create(&context, nullptr) == 0 ? std::make_optional(describe()) : std::nullopt;
    }();
    return prepared;
}

auto allocator_bindings() noexcept -> bool {
    return bench::interposer_binds(image_of,
        &system_realloc,
        &reallocf,
        &system_reallocarray,
        &system_reallocarrayf,
        &malloc_zone_realloc,
        &malloc_type_realloc,
        &malloc_type_zone_realloc,
        &pthread_mutex_lock,
        &os_unfair_lock_lock,
        &os_unfair_lock_lock_with_flags);
}

auto exchange_context(pthread_key_t key, const void* value) noexcept -> std::optional<void*> {
    auto* const previous = pthread_getspecific(key);
    return previous != &callback_marker && pthread_setspecific(key, value) == 0 ? std::make_optional(previous) : std::nullopt;
}

class Callback_scope final {
public:
    explicit Callback_scope(const pthread_key_t* context [[clang::lifetimebound]]) noexcept
        : previous{context == nullptr ? std::nullopt : exchange_context(*context, &callback_marker)}, context_{context} {}

    Callback_scope(Callback_scope&&) = delete;
    auto operator=(Callback_scope&&) -> Callback_scope& = delete;

    ~Callback_scope() {
        std::ranges::for_each(previous, [this](const void* value) noexcept { static_cast<void>(pthread_setspecific(*context_, value)); });
    }

    const std::optional<void*> previous;

private:
    const pthread_key_t* context_;
};

auto size_of(const void* block, malloc_zone_t* zone) noexcept -> std::optional<std::size_t> {
    const auto size = block == nullptr ? 0UZ : zone == nullptr ? malloc_size(block) : zone->size == nullptr ? 0UZ : zone->size(zone, block);
    return block == nullptr || size != 0UZ ? std::optional{size} : std::nullopt;
}

auto active_context() noexcept -> const pthread_key_t* {
    const auto* const config = active.load(std::memory_order_acquire);
    return config == nullptr ? nullptr : &config->context;
}

auto old_size(const void* original, malloc_zone_t* zone, const pthread_key_t* context) noexcept -> std::optional<std::size_t> {
    const Callback_scope guarded{context};
    return guarded.previous.and_then([original, zone](const void*) noexcept {
        const Saved_errno saved;
        return size_of(original, zone);
    });
}

auto callers_of(void* frame, std::uint32_t hot, std::span<const bench::Image> allocators) noexcept -> std::array<const void*, bench_stack_depth> {
    std::array<void*, 20> frames{};
    const auto depth = backtrace_from_fp(frame, frames.data(), static_cast<int>(frames.size()));
    auto callers = std::span{frames}.first(static_cast<std::size_t>(std::clamp(depth, 0, static_cast<int>(frames.size()))))
                   | std::views::drop(hot)
                   | std::views::drop_while([allocators](const void* address) noexcept {
                         return std::ranges::any_of(allocators, [address](const bench::Image& image) { return image.holds(std::bit_cast<std::uintptr_t>(address)); });
                     })
                   | std::views::take(bench_stack_depth);
    std::array<const void*, bench_stack_depth> stack{};
    std::ranges::copy(callers, stack.begin());
    return stack;
}

extern "C" {
static void logged(std::uint32_t type, std::uintptr_t zone, std::uintptr_t old, std::uintptr_t requested, std::uintptr_t result, std::uint32_t hot) noexcept {
    const Saved_errno saved;
    const auto request = Malloc_request::decode(type, zone, old, requested, result);
    std::ranges::for_each(request, [&, frame = __builtin_frame_address(0)](const Malloc_request& change) noexcept {
        const bench::Allocation_event event;
        const auto* const config = event ? active.load(std::memory_order_acquire) : nullptr;
        const Callback_scope guarded{config == nullptr ? nullptr : &config->context};
        std::ranges::for_each(guarded.previous, [&](void* previous) noexcept {
            auto* const resize = static_cast<bench::Resize_event*>(previous);
            const auto freed = change.resize && change.released != 0U ? (resize == nullptr ? std::nullopt : resize->released(change.released, *change.resize, change.zone))
                                                                      : size_of(std::bit_cast<const void*>(change.released), change.zone);
            const auto used = size_of(change.allocated, change.zone);
            const auto missing = (used ? 0U : std::to_underlying(Missing_size::allocated)) | (freed ? 0U : std::to_underlying(Missing_size::released));
            std::ranges::for_each(missing == 0U ? std::nullopt : std::make_optional(missing), [](auto mask) static noexcept { missing_sizes.fetch_or(mask, std::memory_order_relaxed); });
            event.moved(used.value_or(0UZ), freed.value_or(0UZ), used.value_or(0UZ) == 0U ? std::array<const void*, bench_stack_depth>{} : callers_of(frame, hot, config->allocators));
        });
    });
}
}

}

// --- [RECORDING] -----------------------------------------------------------------------

auto bench::Resize_event::recording() noexcept -> bool { return active_context() != nullptr; }

bench::Resize_event::Resize_event(const void* original, std::size_t requested, malloc_zone_t* zone) noexcept
    : context_{original == nullptr ? nullptr : active_context()},
      original_{std::bit_cast<std::uintptr_t>(original)},
      requested_{requested},
      zone_{zone},
      size_{old_size(original, zone, context_)},
      previous_{context_ == nullptr ? std::nullopt : exchange_context(*context_, this)} {}

bench::Resize_event::~Resize_event() {
    std::ranges::for_each(previous_, [this](const void* value) noexcept { static_cast<void>(pthread_setspecific(*context_, value)); });
}

auto bench::Resize_event::released(std::uintptr_t original, std::size_t requested, const malloc_zone_t* zone) noexcept -> std::optional<std::size_t> {
    return original_ == original && requested_ == requested && (zone_ == nullptr || zone_ == zone) ? std::exchange(size_, std::nullopt) : std::nullopt;
}

// --- [READING] -------------------------------------------------------------------------

auto bench::interposer_address() noexcept -> const void* _Nullable {
    Dl_info binding{};
    unsigned long extent{};
    return dladdr(std::bit_cast<const void*>(function_address(&system_realloc)), &binding) == 0
               ? nullptr
               : getsectiondata(static_cast<const mach_header_64*>(binding.dli_fbase), "__TEXT", BENCH_INTERPOSER_SECTION, &extent);
}

auto bench::trace_hooked() noexcept -> bool {
    const auto held = std::atomic_ref{malloc_logger}.load(std::memory_order_acquire);
    return (held == nullptr || held == &logged) && allocator_bindings() && configuration().has_value();
}

auto bench::clear_trace() noexcept -> void {
    logger_complete = true;
    missing_sizes.store(0U, std::memory_order_relaxed);
}

auto bench::start_trace() noexcept -> void {
    const auto* const prepared = allocator_bindings() && configuration() ? &*configuration() : nullptr;
    decltype(malloc_logger) expected{};
    logger_complete = prepared != nullptr && std::atomic_ref{malloc_logger}.compare_exchange_strong(expected, &logged, std::memory_order_acq_rel);
    missing_sizes.store(0U, std::memory_order_relaxed);
    active.store(logger_complete ? prepared : nullptr, std::memory_order_release);
}

auto bench::stop_trace() noexcept -> void {
    decltype(malloc_logger) expected = &logged;
    logger_complete = active.exchange(nullptr, std::memory_order_acq_rel) != nullptr && std::atomic_ref{malloc_logger}.compare_exchange_strong(expected, nullptr, std::memory_order_acq_rel);
}

auto bench::traced_events() noexcept -> bench_reading {
    const auto interposer = interposer_image(image_of);
    const auto total = [interposer](const std::atomic<std::uint64_t>& counter) noexcept {
        const bool bound = std::ranges::all_of(objc_bindings, [&](const Objc_binding& hook) noexcept { return hook.counter != &counter || interposer.holds(function_address(hook.entry)); });
        return bound ? static_cast<double>(counter.load(std::memory_order_relaxed)) : unavailable;
    };
    const bool collected = logger_complete && (active.load(std::memory_order_relaxed) == nullptr || std::atomic_ref{malloc_logger}.load(std::memory_order_acquire) == &logged);
    const auto missing = missing_sizes.load(std::memory_order_relaxed);
    const auto allocations = collected && (missing & std::to_underlying(Missing_size::allocated)) == 0U ? 0.0 : unavailable;
    const auto live = collected && missing == 0U ? 0.0 : unavailable;
    return {
        .alloc_count = allocations,
        .alloc_bytes = allocations,
        .live_bytes = live,
        .peak_bytes = live,
        .lock_contention = 0.0,
        .objc_retain = total(Objc_traffic::retain),
        .objc_release = total(Objc_traffic::release),
        .objc_autorelease = total(Objc_traffic::autorelease),
        .objc_msg_send = total(Objc_traffic::msg_send)
    };
}
