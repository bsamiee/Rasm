#pragma once

#include <memory>
#include <optional>

#include "rhino/input/input.h"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/handles.hpp"

namespace rasm::rhino::input {

// --- [SERVICES] ------------------------------------------------------------------------

struct State;

class DefinedPickFilter final : public CRhinoPickFilter {
public:
    DefinedPickFilter(std::weak_ptr<State> state, RasmRhinoHandle handle, RasmRhinoPickRules rules);

    DefinedPickFilter(const DefinedPickFilter&) = delete("Rhino's pick filter list holds the address Register gave it");
    DefinedPickFilter(DefinedPickFilter&&) = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(const DefinedPickFilter&) -> DefinedPickFilter& = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(DefinedPickFilter&&) -> DefinedPickFilter& = delete("Rhino's pick filter list holds the address Register gave it");

    ~DefinedPickFilter() override = default;

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection_state, bool ignore_locking, bool ignore_visibility) -> bool override;

private:
    std::weak_ptr<State> state_;
    RasmRhinoHandle handle_;
    CRhinoGetObject filter_;
};

struct PickFilter {
    std::optional<Registration<RasmRhinoPickFilterCallbacks>> registration;
    std::unique_ptr<DefinedPickFilter> filter;
};

struct State {
    State() = default;

    State(const State&) = delete("pick filters hold a weak pointer to the state their session holds");
    State(State&&) = delete("pick filters hold a weak pointer to the state their session holds");
    auto operator=(const State&) -> State& = delete("pick filters hold a weak pointer to the state their session holds");
    auto operator=(State&&) -> State& = delete("pick filters hold a weak pointer to the state their session holds");

    ~State() = default;

    Pool<PickFilter> pick_filters;
};

}
