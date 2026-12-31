#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <set>
#include <vector>

#include "rhino/errors.hxx"
#include "rhino/identities.h"

#include "scenes.h"
#include "scenes.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Held_part;
struct Object_binding;
struct State;

struct Widgets : std::enable_shared_from_this<Widgets> {
    explicit Widgets(const ON_UUID& product);
    Widgets(Widgets&&) = delete("document objects read interned names by address");
    auto operator=(Widgets&&) -> Widgets& = delete("document objects read interned names by address");
    ~Widgets() = default;

    auto widget() const noexcept -> const ON_ClassId& { return widget_; }

    auto geometry() const noexcept -> const ON_ClassId& { return geometry_; }

    auto phantom() const noexcept -> const ON_ClassId& { return phantom_; }

    auto intern(const ON_wString& name) [[clang::lifetimebound]] -> const ON_wString&;

    auto edit(const std::shared_ptr<Object_binding>& binding, const Held_part& target, unsigned int viewport) -> ON_wString;

private:
    ON_UUID product_;
    std::reference_wrapper<const ON_ClassId> widget_;
    std::reference_wrapper<const ON_ClassId> geometry_;
    std::reference_wrapper<const ON_ClassId> phantom_;
    std::set<ON_wString> names_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_object(const State& state, rhino_handle list, const rhino_host& host) -> std::expected<rhino_handle, values::Rhino_error>;

auto widgets_of(const State& state, const CRhinoObject& object) -> std::vector<rhino_handle>;

}
