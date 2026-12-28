#pragma once

#include <concepts>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <utility>
#include <vector>

#include "domain.hpp"
#include "graphics/materials/library.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Progress {
    std::uint32_t parts{};
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
};

struct Forming_task {
    std::function<void()> run{};
    std::function<void()> settled{};
    std::function<void()> undone{};
    std::function<std::expected<bool, scheduling::Failure>(Progress)> alone{};
    double work{};
    bool expands{};
    bool lasts{};
    bool waits{};
};

struct Forming_owner {
    std::function<void()> settle;
    std::function<void()> stop;
    std::function<void()> forget;
};

class Forming_queue {
public:
    Forming_queue(Recorder& into, scheduling_pace paced, Forming_owner holder)
        : recorder_{into}, pace_{paced}, owner_{std::move(holder)} {}

    auto empty() const -> bool { return tasks_.empty(); }

    auto clear() -> void;

    auto restart(std::vector<Forming_task> tasks) -> void;

    auto add(std::vector<Forming_task> tasks) -> void;

    auto advance(const Program& program, double piece, Progress progress) -> std::expected<void, scheduling::Failure>;

    auto gather() -> std::expected<bool, scheduling::Failure>;

private:
    auto tell(const Progress& progress, double work, double most) const -> void;
    auto batch(const Program& program, double piece, const Progress& progress) -> std::expected<void, scheduling::Failure>;
    auto lone(const Progress& progress) -> std::expected<void, scheduling::Failure>;

    Recorder& recorder_;
    scheduling_pace pace_;
    Forming_owner owner_;
    std::deque<Forming_task> tasks_{};
    double queued_{};
    double done_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::predicate Remains, std::invocable Advance>
auto repeated(Remains remains, Advance advance) -> std::expected<void, scheduling::Failure> {
    std::expected<void, scheduling::Failure> outcome{};
    while (outcome && std::invoke(remains)) {
        outcome = std::invoke(advance);
    }
    return outcome;
}

}

#pragma clang assume_nonnull end
