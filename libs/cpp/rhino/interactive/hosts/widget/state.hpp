#pragma once

#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/widgets.h"

namespace rasm::rhino::grips {

class State;

}

namespace rasm::rhino::scene {

struct State;

}

namespace rasm::rhino::widgets {

// --- [MODELS] --------------------------------------------------------------------------

struct Object_binding;

struct Pending_edit {
    std::shared_ptr<Object_binding> binding;
    std::uint32_t part;
};

// --- [SERVICES] ------------------------------------------------------------------------

class State : public std::enable_shared_from_this<State> {
public:
    explicit State(const ON_UUID& product);
    State(State&&) = delete("document objects read interned names by address");
    auto operator=(State&&) -> State& = delete("document objects read interned names by address");
    ~State() = default;

    auto widget() const noexcept -> const ON_ClassId& { return widget_; }

    auto geometry() const noexcept -> const ON_ClassId& { return geometry_; }

    auto phantom() const noexcept -> const ON_ClassId& { return phantom_; }

    auto intern(const ON_wString& name) [[clang::lifetimebound]] -> const ON_wString&;

    auto edit(std::shared_ptr<Object_binding> binding, std::uint32_t part) -> ON_wString;

    auto take() noexcept -> std::optional<Pending_edit> { return std::exchange(pending_edit_, std::nullopt); }

private:
    ON_UUID product_;
    std::reference_wrapper<const ON_ClassId> widget_;
    std::reference_wrapper<const ON_ClassId> geometry_;
    std::reference_wrapper<const ON_ClassId> phantom_;
    std::deque<ON_wString> names_;
    std::optional<ON_wString> macro_;
    std::optional<Pending_edit> pending_edit_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_object(scene::State& scene_state, State& widgets, const grips::State& grips, rasm_rhino_handle list, const rasm_rhino_object_host& object_host) -> std::expected<rasm_rhino_handle, Refusal>;

auto add_phantom(scene::State& scene_state, State& widgets, const grips::State& grips, rasm_rhino_handle list, std::uint32_t document) -> std::expected<rasm_rhino_handle, Refusal>;

}
