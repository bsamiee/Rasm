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
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "bench/ledger.h"
#include "bench/trace.hpp"

// --- [LINKAGE] -------------------------------------------------------------------------

#ifdef __arm64e__
#define BENCH_OBJC_IMPORT_ALIASES
#endif
extern "C" {
extern void (*malloc_logger)(std::uint32_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uint32_t);

#define BENCH_OBJC_HOOK(symbol, counter) void import_##symbol() noexcept __asm__("_" #symbol);
#include "objc_hooks.def"
#undef BENCH_OBJC_HOOK
}

alignas(128) constinit std::atomic<std::uint64_t> bench::Objc_traffic::retain{};
alignas(128) constinit std::atomic<std::uint64_t> bench::Objc_traffic::release{};
alignas(128) constinit std::atomic<std::uint64_t> bench::Objc_traffic::autorelease{};
alignas(128) constinit std::atomic<std::uint64_t> bench::Objc_traffic::msg_send{};

struct bench::Trace_configuration {
    pthread_key_t key;
    std::array<bench::Image, 4> allocators;
};

namespace {

// --- [MODELS] --------------------------------------------------------------------------

enum class Missing_size : std::uint8_t { allocated = 1U, released = 2U };

struct Malloc_request {
    std::optional<malloc_zone_t&> zone;
    std::uintptr_t allocated;
    std::uintptr_t released;
    std::optional<std::size_t> resize;

    static auto decode(std::uint32_t type, std::uintptr_t zone, std::uintptr_t old, std::uintptr_t requested, std::uintptr_t result) noexcept -> std::optional<Malloc_request> {
        constexpr std::uint32_t allocation = 2U;
        constexpr std::uint32_t deallocation = 4U;
        constexpr std::uint32_t has_zone = 8U;
        const bool allocates = (type & allocation) != 0U;
        const bool frees = (type & deallocation) != 0U;
        const auto allocated = allocates ? result : 0U;
        const auto released = frees ? old : 0U;
        const bool valid = (type & has_zone) != 0U && (allocates ? allocated != 0U : released != 0U);
        auto* const owner = std::bit_cast<malloc_zone_t*>(zone);
        return valid ? std::optional{Malloc_request{
                           .zone = owner == nullptr ? std::nullopt : std::optional<malloc_zone_t&>{*owner},
                           .allocated = allocated,
                           .released = released,
                           .resize = allocates && frees ? std::optional<std::size_t>{requested} : std::nullopt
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

#define BENCH_OBJC_HOOK(symbol, event) Objc_binding{.entry = &import_##symbol, .counter = &bench::Objc_traffic::event},
constexpr std::array objc_bindings{
#include "objc_hooks.def"
};
#undef BENCH_OBJC_HOOK
#undef BENCH_OBJC_IMPORT_ALIASES

struct Recording {
    static inline constinit pthread_once_t initialized = PTHREAD_ONCE_INIT;
    static inline constinit std::optional<bench::Trace_configuration> prepared;
    static inline constinit std::atomic<const bench::Trace_configuration*> active{};
    static inline constinit std::atomic<std::uint8_t> missing_sizes{};
    static inline constinit bool logger_complete{true};
};

static_assert(decltype(Recording::active)::is_always_lock_free && decltype(Recording::missing_sizes)::is_always_lock_free);
constexpr char callback_marker{};
constexpr auto unavailable = std::numeric_limits<double>::quiet_NaN();
static_assert(std::atomic_ref<decltype(malloc_logger)>::is_always_lock_free && std::atomic_ref<decltype(malloc_logger)>::required_alignment <= alignof(decltype(malloc_logger)));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> bench::Image {
    Dl_info info{};
    unsigned long size{};
    const bool found = dladdr(std::bit_cast<const void*>(symbol), &info) != 0;
    const auto* const text = found ? getsegmentdata(static_cast<const mach_header_64*>(info.dli_fbase), "__TEXT", &size) : nullptr;
    return {.begin = std::bit_cast<std::uintptr_t>(text), .size = size};
}

auto configuration() noexcept -> std::optional<const bench::Trace_configuration&> {
    static_cast<void>(pthread_once(&Recording::initialized, [] static noexcept {
        pthread_key_t key{};
        const auto describe = [&key] noexcept -> bench::Trace_configuration {
            return {
                .key = key,
                .allocators = {
                    image_of(bench::function_address(&bench_ledger_start)),
                    image_of(bench::function_address(&malloc_size)),
                    image_of(bench::function_address(static_cast<void* (*)(std::size_t)>(&::operator new))),
                    bench::interposer_image(image_of)
                }
            };
        };
        Recording::prepared = pthread_key_create(&key, nullptr) == 0 ? std::optional{describe()} : std::nullopt;
    }));
    return Recording::prepared ? std::optional<const bench::Trace_configuration&>{*Recording::prepared} : std::nullopt;
}

auto active_configuration() noexcept -> std::optional<const bench::Trace_configuration&> {
    const auto* const config = Recording::active.load(std::memory_order_acquire);
    return config == nullptr ? std::nullopt : std::optional<const bench::Trace_configuration&>{*config};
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

auto exchange_context(pthread_key_t key, std::uintptr_t address) noexcept -> std::optional<void*> {
    auto* const previous = pthread_getspecific(key);
    return previous != &callback_marker && pthread_setspecific(key, std::bit_cast<const void*>(address)) == 0 ? std::make_optional(previous) : std::nullopt;
}

class Callback_scope final {
public:
    explicit Callback_scope(pthread_key_t context) noexcept
        : context_{context}, previous_{exchange_context(context, std::bit_cast<std::uintptr_t>(&callback_marker))} {}

    Callback_scope(Callback_scope&&) = delete;
    auto operator=(Callback_scope&&) -> Callback_scope& = delete;

    ~Callback_scope() {
        std::ranges::for_each(previous_, [this](const auto previous) noexcept { static_cast<void>(pthread_setspecific(context_, previous)); });
    }

    auto previous() const noexcept -> std::optional<void*> { return previous_; }

private:
    pthread_key_t context_;
    std::optional<void*> previous_;
};

auto size_of(std::uintptr_t address, std::optional<malloc_zone_t&> zone) noexcept -> std::optional<std::size_t> {
    const auto* const block = std::bit_cast<const void*>(address);
    const auto size = address == 0U ? 0UZ : !zone ? malloc_size(block) : zone->size == nullptr ? 0UZ : zone->size(&*zone, block);
    return address == 0U || size != 0UZ ? std::optional{size} : std::nullopt;
}

auto old_size(std::uintptr_t original, std::optional<malloc_zone_t&> zone, pthread_key_t context) noexcept -> std::optional<std::size_t> {
    const Callback_scope guarded{context};
    const Saved_errno saved;
    return guarded.previous() ? size_of(original, zone) : std::nullopt;
}

auto callers_of(std::uintptr_t frame, std::uint32_t hot, std::span<const bench::Image> allocators) noexcept -> std::array<const void*, bench_stack_depth> {
    std::array<void*, 20> frames{};
    const auto depth = backtrace_from_fp(std::bit_cast<void*>(frame), frames.data(), static_cast<int>(frames.size()));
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
    std::ranges::for_each(request, [hot, frame = std::bit_cast<std::uintptr_t>(__builtin_frame_address(0))](const Malloc_request& change) noexcept {
        const bench::Allocation_event event;
        const auto config = event ? active_configuration() : std::nullopt;
        std::ranges::for_each(config, [&](const bench::Trace_configuration& active) noexcept {
            const Callback_scope guarded{active.key};
            std::ranges::for_each(guarded.previous(), [&](void* const previous) noexcept {
                auto* const resize = static_cast<bench::Resize_event*>(previous);
                const auto freed = change.resize && change.released != 0U ? (resize == nullptr ? std::nullopt : resize->released(change.released, *change.resize, change.zone))
                                                                          : size_of(change.released, change.zone);
                const auto used = size_of(change.allocated, change.zone);
                const auto missing = static_cast<std::uint8_t>((used ? 0U : std::to_underlying(Missing_size::allocated)) | (freed ? 0U : std::to_underlying(Missing_size::released)));
                const auto lose_sizes = [](std::uint8_t mask) static noexcept { Recording::missing_sizes.fetch_or(mask, std::memory_order_relaxed); };
                (missing == 0U ? +[](std::uint8_t) static noexcept {} : +lose_sizes)(missing);
                const auto taken = used.value_or(0UZ);
                event.moved(taken, freed.value_or(0UZ), taken == 0U ? std::array<const void*, bench_stack_depth>{} : callers_of(frame, hot, active.allocators));
            });
        });
    });
}
}

}

// --- [RECORDING] -----------------------------------------------------------------------

auto bench::Resize_event::recording(std::optional<std::size_t> requested) noexcept -> bool { return requested != 0UZ && active_configuration().has_value(); }

bench::Resize_event::Resize_event(std::uintptr_t original, std::size_t requested, std::optional<malloc_zone_t&> zone) noexcept
    : context_{original == 0U ? std::nullopt : active_configuration()},
      original_{original},
      requested_{requested},
      zone_{zone},
      size_{context_.and_then([original, zone](const Trace_configuration& context) noexcept { return old_size(original, zone, context.key); })},
      previous_{context_.and_then([this](const Trace_configuration& context) noexcept { return exchange_context(context.key, std::bit_cast<std::uintptr_t>(this)); })} {}

bench::Resize_event::~Resize_event() {
    std::ranges::for_each(context_, [this](const Trace_configuration& context) noexcept {
        std::ranges::for_each(previous_, [&context](const auto previous) noexcept { static_cast<void>(pthread_setspecific(context.key, previous)); });
    });
}

auto bench::Resize_event::released(std::uintptr_t original, std::size_t requested, std::optional<malloc_zone_t&> zone) noexcept -> std::optional<std::size_t> {
    return original_ == original && requested_ == requested && (!zone_ || (zone && &*zone_ == &*zone)) ? std::exchange(size_, std::nullopt) : std::nullopt;
}

// --- [READING] -------------------------------------------------------------------------

auto bench::interposer_address() noexcept -> std::uintptr_t {
    Dl_info binding{};
    unsigned long extent{};
    return dladdr(std::bit_cast<const void*>(function_address(&system_realloc)), &binding) == 0
               ? 0U
               : std::bit_cast<std::uintptr_t>(getsectiondata(static_cast<const mach_header_64*>(binding.dli_fbase), "__TEXT", "__bench_hooks", &extent));
}

auto bench::trace_hooked() noexcept -> bool {
    const auto held = std::atomic_ref{malloc_logger}.load(std::memory_order_acquire);
    return (held == nullptr || held == &logged) && allocator_bindings() && configuration().has_value();
}

auto bench::clear_trace() noexcept -> void {
    Recording::logger_complete = true;
    Recording::missing_sizes.store(0U, std::memory_order_relaxed);
}

auto bench::start_trace() noexcept -> void {
    const auto config = allocator_bindings() ? configuration() : std::nullopt;
    decltype(malloc_logger) expected{};
    Recording::logger_complete = config && std::atomic_ref{malloc_logger}.compare_exchange_strong(expected, &logged, std::memory_order_acq_rel);
    Recording::missing_sizes.store(0U, std::memory_order_relaxed);
    Recording::active.store(Recording::logger_complete && config ? &*config : nullptr, std::memory_order_release);
}

auto bench::stop_trace() noexcept -> void {
    decltype(malloc_logger) expected = &logged;
    Recording::logger_complete =
        Recording::active.exchange(nullptr, std::memory_order_acq_rel) != nullptr && std::atomic_ref{malloc_logger}.compare_exchange_strong(expected, nullptr, std::memory_order_acq_rel);
}

auto bench::traced_events() noexcept -> bench_reading {
    const auto interposer = interposer_image(image_of);
    const auto total = [interposer](const std::atomic<std::uint64_t>& counter) noexcept {
        const bool bound = std::ranges::all_of(objc_bindings, [&](const Objc_binding& hook) noexcept { return hook.counter != &counter || interposer.holds(function_address(hook.entry)); });
        return bound ? static_cast<double>(counter.load(std::memory_order_relaxed)) : unavailable;
    };
    const bool collected = Recording::logger_complete && (Recording::active.load(std::memory_order_relaxed) == nullptr || std::atomic_ref{malloc_logger}.load(std::memory_order_acquire) == &logged);
    const auto missing = Recording::missing_sizes.load(std::memory_order_relaxed);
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
