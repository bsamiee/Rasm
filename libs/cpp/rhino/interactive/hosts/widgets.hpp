#pragma once

#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <memory>

#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::hosts {

// --- [MODELS] --------------------------------------------------------------------------

struct Object_binding;

// --- [SERVICES] ------------------------------------------------------------------------

struct Widgets : std::enable_shared_from_this<Widgets> {
    explicit Widgets(const ON_UUID& product);
    Widgets(Widgets&&) = delete("document objects read interned names by address");
    auto operator=(Widgets&&) -> Widgets& = delete("document objects read interned names by address");
    ~Widgets() = default;

    auto widget() const noexcept -> const ON_ClassId& { return widget_; }

    auto geometry() const noexcept -> const ON_ClassId& { return geometry_; }

    auto phantom() const noexcept -> const ON_ClassId& { return phantom_; }

    auto intern(const ON_wString& name) [[clang::lifetimebound]] -> const ON_wString&;

    auto edit(const std::shared_ptr<Object_binding>& binding, std::uint32_t part, std::uint64_t defined) -> ON_wString;

private:
    ON_UUID product_;
    std::reference_wrapper<const ON_ClassId> widget_;
    std::reference_wrapper<const ON_ClassId> geometry_;
    std::reference_wrapper<const ON_ClassId> phantom_;
    std::deque<ON_wString> names_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_object(scene::Scene& display, Widgets& widgets, const Grips& grips, rasm_rhino_handle list, const rasm_rhino_object_host& object_host)
    -> std::expected<rasm_rhino_handle, values::Rhino_error>;

auto add_phantom(scene::Scene& display, Widgets& widgets, const Grips& grips, rasm_rhino_handle list, std::uint32_t document) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

}
