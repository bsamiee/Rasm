#pragma once

#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_resource.hpp>
#include <dispatch/dispatch.h>

#include <cstdint>
#include <flat_set>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto no_part = std::numeric_limits<std::uint32_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

struct Authority;

struct Edit_sample {
    std::vector<std::uint32_t> components;
    std::vector<double> requested;
    std::vector<double> values;
    std::optional<rhino_display_contact> contact;
};

struct Cancel_source {
    auto operator()(dispatch_source_t source) const noexcept -> void { dispatch_source_cancel(source); }
};

class Lowering {
public:
    Lowering(const std::shared_ptr<List>& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part);

    Lowering(Lowering&&) noexcept = default;
    auto operator=(Lowering&&) -> Lowering& = delete;
    ~Lowering();

    auto components() const noexcept [[clang::lifetimebound]] -> const std::flat_set<std::uint32_t>&;

    auto mark(Clock::time_point at, const Edit_sample& sample, const std::shared_ptr<Authority>& authority) -> void;

    auto stop() noexcept -> void;

private:
    struct Loop;
    std::shared_ptr<Loop> loop_;
    boost::scope::unique_resource<dispatch_source_t, Cancel_source> source_;
};

struct Authority final {
    Clock::time_point at;
    std::optional<CRhinoGet&> getter{};
    std::uint64_t getter_generation{};
    std::uint64_t sample_version{};
    std::uint64_t editing{};
    std::weak_ptr<List> list;
    std::vector<std::uint32_t> claimed{};
    std::flat_set<std::uint32_t> superseded_columns{};
    rhino_display_contact contact;
    std::uint32_t document;
    bool revoked{};
    bool finished{};
    bool announced{};
    bool superseded_press{};

    auto active() const -> bool;
    auto retarget(std::uint32_t part) -> void;
    auto announce() -> void;
    auto claim(std::span<const std::uint32_t> columns) -> void;
    auto finish() noexcept -> bool;
    auto revoke() -> void;
};

struct Unbind_getter {
    std::shared_ptr<Authority> authority;
    std::reference_wrapper<CRhinoGet> getter;

    auto operator()() const noexcept -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto acquire(const std::shared_ptr<List>& list, std::optional<std::uint32_t> part, std::uint32_t document, Clock::time_point now, rhino_display_pointer origin = {}) -> std::shared_ptr<Authority>;

auto authority_for(const std::shared_ptr<List>& list, std::uint64_t hold) -> std::optional<std::shared_ptr<Authority>>;

auto bind_getter(const std::shared_ptr<Authority>& authority, CRhinoGet& getter) -> boost::scope::scope_exit<Unbind_getter>;

}
