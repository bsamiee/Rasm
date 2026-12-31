#pragma once

#include <array>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>

#include "counters.hxx"

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

struct Call_stack : std::array<const void*, 5> {};

struct Allocation_site {
    Call_stack stack{};
    std::uint64_t count{};
    std::uint64_t bytes{};
};

struct Heap_recording {
    Counters counters{};
    std::span<const Allocation_site> sites{};
    std::uint64_t unsized{};
};

struct Heap_recorder {
    void (*clear)() noexcept;
    void (*start)() noexcept;
    auto (*stop)() noexcept -> Heap_recording;
};

struct Heap_change {
    std::size_t taken{};
    std::size_t released{};
    bool sized{true};
};

class Saved_errno {
public:
    Saved_errno() noexcept = default;
    Saved_errno(Saved_errno&&) = delete;
    auto operator=(Saved_errno&&) -> Saved_errno& = delete;

    ~Saved_errno() { errno = value_; }

private:
    int value_{errno};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_interval() noexcept -> std::optional<std::uint64_t>;
auto record(std::uint64_t interval, Heap_change change, const Call_stack& stack) noexcept -> void;

auto attach() noexcept -> void;
auto events() noexcept -> Counters;

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" [[gnu::visibility("default")]] const bench::Heap_recorder bench_heap_recorder;
