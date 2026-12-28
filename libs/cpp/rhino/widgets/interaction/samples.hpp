#pragma once

#include <boost/scope/unique_resource.hpp>
#include <dispatch/dispatch.h>

#include <cstdint>
#include <flat_set>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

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

}
