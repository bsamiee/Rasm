#include "bench/interposer.h"

#if defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)

#include <malloc/_malloc.h>
#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <objc/message.h>
#include <os/lock.h>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <system_error>
#include <tuple>

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" {
auto objc_retain(id object) -> id;
auto objc_release(id object) -> void;
auto objc_autorelease(id object) -> id;
}

namespace {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Function>
struct Interposition {
    decltype(Function) replacement;
    decltype(Function) original{Function};
};

class Allocation_call final {
public:
    explicit Allocation_call() noexcept
        : Allocation_call{rasm_bench_tracking_epoch()} {}

    Allocation_call(Allocation_call&&) = delete;
    auto operator=(Allocation_call&&) -> Allocation_call& = delete;

    ~Allocation_call() noexcept {
        std::ranges::for_each(owner_, [](auto) { return pthread_setspecific(key(), nullptr); });
    }

    auto epoch() const noexcept -> std::uint64_t { return owner_.value_or(0U); }

private:
    static auto key() noexcept -> pthread_key_t {
        static const auto slot = [] {
            pthread_key_t created{};
            const auto status = pthread_key_create(&created, nullptr);
            return status == 0 ? created : throw std::system_error{status, std::generic_category()};
        }();
        return slot;
    }

    explicit Allocation_call(std::uint64_t ticket) noexcept
        : owner_{ticket != 0U && pthread_getspecific(key()) == nullptr && pthread_setspecific(key(), this) == 0 ? std::optional{ticket} : std::nullopt} {}

    std::optional<std::uint64_t> owner_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto Record>
auto record_blocks(std::span<void* const> blocks, std::uint64_t epoch, const void* caller) noexcept -> void {
    const auto active = epoch != 0U ? blocks : std::span<void* const>{};
    std::ranges::for_each(active | std::views::filter([](const void* block) { return block != nullptr; }), [=](const void* block) { Record(malloc_size(block), epoch, caller); });
}

template <auto Function>
constexpr Interposition<Function> allocates{
    .replacement =
        [](auto... args) static {
            const Allocation_call call;
            auto* const block = allocates<Function>.original(args...);
            record_blocks<rasm_bench_record_alloc>(std::array{block}, call.epoch(), __builtin_return_address(0));
            return block;
        },
};

template <auto Function>
constexpr Interposition<Function> writes{
    .replacement =
        [](void** block, auto... args) static {
            const Allocation_call call;
            const int status = writes<Function>.original(block, args...);
            record_blocks<rasm_bench_record_alloc>(std::array{status == 0 && block != nullptr ? *block : nullptr}, call.epoch(), __builtin_return_address(0));
            return status;
        },
};

template <auto Function, std::size_t Index = 0U>
constexpr Interposition<Function> frees{
    .replacement =
        [](auto... args) static {
            const Allocation_call call;
            record_blocks<rasm_bench_record_free>(std::array{args...[Index]}, call.epoch(), nullptr);
            frees<Function, Index>.original(args...);
        },
};

template <auto Function, std::size_t Index = 0U, bool ReleasesOnFailure = false>
constexpr Interposition<Function> reallocates{
    .replacement =
        [](auto... args) static {
            const Allocation_call call;
            const auto epoch = call.epoch();
            const void* const input = args...[Index];
            const auto prior = epoch != 0U && input != nullptr ? std::optional{malloc_size(input)} : std::nullopt;
            auto* const block = reallocates<Function, Index, ReleasesOnFailure>.original(args...);
            std::ranges::for_each(block != nullptr || ReleasesOnFailure ? prior : std::nullopt, [epoch](auto bytes) { rasm_bench_record_free(bytes, epoch, nullptr); });
            record_blocks<rasm_bench_record_alloc>(std::array{block}, epoch, __builtin_return_address(0));
            return block;
        },
};

constexpr Interposition<malloc_zone_batch_malloc> allocates_batch{
    .replacement =
        [](malloc_zone_t* zone, std::size_t size, void** blocks, unsigned requested) static {
            const Allocation_call call;
            const auto count = allocates_batch.original(zone, size, blocks, requested);
            record_blocks<rasm_bench_record_alloc>(std::views::counted(blocks, count), call.epoch(), __builtin_return_address(0));
            return count;
        },
};

constexpr Interposition<malloc_zone_batch_free> frees_batch{
    .replacement =
        [](malloc_zone_t* zone, void** blocks, unsigned count) static {
            const Allocation_call call;
            record_blocks<rasm_bench_record_free>(std::views::counted(blocks, count), call.epoch(), nullptr);
            frees_batch.original(zone, blocks, count);
        },
};

auto record_event(rasm_bench_event event, std::uint64_t epoch) noexcept -> void {
    std::ranges::for_each(epoch == 0U ? std::nullopt : std::optional{epoch}, [event](auto ticket) { rasm_bench_record_event(event, ticket); });
}

template <auto Function, rasm_bench_event Event>
constexpr Interposition<Function> ownership{
    .replacement =
        [](id object) static {
            record_event(Event, rasm_bench_tracking_epoch());
            return ownership<Function, Event>.original(object);
        },
};

constexpr Interposition<pthread_mutex_lock> mutex_lock{
    .replacement =
        [](pthread_mutex_t* mutex) static {
            const auto epoch = rasm_bench_tracking_epoch();
            const auto status = epoch == 0U ? EBUSY : pthread_mutex_trylock(mutex);
            record_event(rasm_bench_lock_contention, status == EBUSY ? epoch : 0U);
            return status == EBUSY ? mutex_lock.original(mutex) : status;
        },
};

constexpr Interposition<os_unfair_lock_lock> unfair_lock{
    .replacement =
        [](os_unfair_lock_t lock) static noexcept {
            const auto epoch = rasm_bench_tracking_epoch();
            const bool acquired = epoch != 0U && os_unfair_lock_trylock(lock);
            std::ranges::for_each(acquired ? std::nullopt : std::optional{lock}, [epoch](auto* pending) {
                record_event(rasm_bench_lock_contention, epoch);
                unfair_lock.original(pending);
            });
        },
};

#ifdef __aarch64__
extern "C" void count_message() noexcept;

extern "C" [[gnu::used]] void count_message() noexcept { record_event(rasm_bench_message_send, rasm_bench_tracking_epoch()); }

[[gnu::naked]] auto send_message() -> void {
    __asm__ volatile("stp x29, x30, [sp, #-224]!\n"
                     "mov x29, sp\n"
                     "stp x0, x1, [sp, #16]\n"
                     "stp x2, x3, [sp, #32]\n"
                     "stp x4, x5, [sp, #48]\n"
                     "stp x6, x7, [sp, #64]\n"
                     "str x8, [sp, #80]\n"
                     "stp q0, q1, [sp, #96]\n"
                     "stp q2, q3, [sp, #128]\n"
                     "stp q4, q5, [sp, #160]\n"
                     "stp q6, q7, [sp, #192]\n"
                     "bl _count_message\n"
                     "ldp q6, q7, [sp, #192]\n"
                     "ldp q4, q5, [sp, #160]\n"
                     "ldp q2, q3, [sp, #128]\n"
                     "ldp q0, q1, [sp, #96]\n"
                     "ldr x8, [sp, #80]\n"
                     "ldp x6, x7, [sp, #64]\n"
                     "ldp x4, x5, [sp, #48]\n"
                     "ldp x2, x3, [sp, #32]\n"
                     "ldp x0, x1, [sp, #16]\n"
                     "ldp x29, x30, [sp], #224\n"
                     "b _objc_msgSend\n");
}
#endif

// --- [COMPOSITION] ---------------------------------------------------------------------

[[gnu::used, gnu::section("__DATA,__interpose")]] constinit const std::tuple interpositions{
    ownership<objc_retain, rasm_bench_retain>,
    ownership<objc_release, rasm_bench_release>,
    ownership<objc_autorelease, rasm_bench_autorelease>,
#ifdef __aarch64__
    Interposition<objc_msgSend>{.replacement = send_message},
#endif
    mutex_lock,
    unfair_lock,
    allocates<static_cast<void* (*)(std::size_t)>(&::operator new)>,
    allocates<static_cast<void* (*)(std::size_t)>(&::operator new[])>,
    allocates<static_cast<void* (*)(std::size_t, std::align_val_t)>(&::operator new)>,
    allocates<static_cast<void* (*)(std::size_t, std::align_val_t)>(&::operator new[])>,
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
