#pragma once

#include <cstdint>
#include <functional>
#include <memory>

#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/lists.h"

namespace rasm::rhino::ui {

// --- [MODELS] --------------------------------------------------------------------------

struct Child {
    std::shared_ptr<CRhinoUserInterfaceControl> control;
    std::reference_wrapper<Focusable> focusable;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Typed_entry : CRhinoUserInterfaceTextBox, Protected_region::Retire_node {
    explicit Typed_entry(Part part) noexcept
        : target{part} {}

    Typed_entry(Typed_entry&&) = delete("typed entry is a UI object Rhino holds at its address");
    auto operator=(Typed_entry&&) -> Typed_entry& = delete("typed entry is a UI object Rhino holds at its address");
    ~Typed_entry() override;

    Part target;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_of(const std::shared_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell, rasm_rhino_cell_kind kind) -> Child;

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& readout) -> std::shared_ptr<Typed_entry>;

}
