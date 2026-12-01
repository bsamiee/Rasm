#pragma once

#include <concepts>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Callbacks>
concept Releasing = std::is_trivially_copyable_v<Callbacks> && requires(const Callbacks& callbacks) { callbacks.released(callbacks.context); };

template <typename Callbacks, typename Event>
concept Answering = Releasing<Callbacks> && requires(const Callbacks& callbacks, const Event& event) {
    { callbacks.on(callbacks.context, &event) } -> std::same_as<RasmRhinoStatus>;
};

template <typename Read, typename Owner, typename Event>
concept Reading = std::invocable<Read&, Owner&, RasmRhinoHandle> && requires(const std::invoke_result_t<Read&, Owner&, RasmRhinoHandle>& registration, const Event& event) {
    { registration->ask(event) } -> std::same_as<RasmRhinoStatus>;
};

// --- [SERVICES] ------------------------------------------------------------------------

template <Releasing Callbacks>
class Registration {
public:
    explicit Registration(Callbacks callbacks)
        : callbacks_{callbacks}, context_{callbacks.context, callbacks.released} {}

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto ask(this Registration self, const Event& event) -> RasmRhinoStatus {
        return self.callbacks_.on(self.context_.get(), &event);
    }

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto tell(this Registration self, const Event& event) -> void {
        self.callbacks_.on(self.context_.get(), &event);
    }

private:
    Callbacks callbacks_;
    std::shared_ptr<void> context_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value, std::regular_invocable<const Value&> Projection>
auto registration_of(const Pool<Value>& pool, RasmRhinoHandle handle, Projection projection) {
    return pool.find(handle).transform([&projection](const Value& value) { return std::optional{std::invoke(projection, value)}; }).value_or(std::nullopt);
}

template <typename Owner, typename Read, typename Event>
    requires Reading<Read, Owner, Event>
auto ask(const std::weak_ptr<Owner>& owner, Read read, RasmRhinoHandle handle, const Event& event) -> RasmRhinoStatus {
    const std::shared_ptr<Owner> held = owner.lock();
    const auto registration = held == nullptr ? std::nullopt : std::invoke(read, *held, handle);
    const RasmRhinoStatus status = registration ? registration->ask(event) : RasmRhinoStatusMissing;
    return registration && std::invoke(read, *held, handle) ? status : RasmRhinoStatusMissing;
}

template <typename Owner, typename Read, typename Event>
    requires Reading<Read, Owner, Event>
auto tell(const std::weak_ptr<Owner>& owner, Read read, RasmRhinoHandle handle, const Event& event) -> void {
    const std::shared_ptr<Owner> held = owner.lock();
    if (const auto registration = held == nullptr ? std::nullopt : std::invoke(read, *held, handle)) {
        registration->tell(event);
    }
}

template <typename Owner, typename Read, typename Event>
    requires Reading<Read, Owner, Event>
auto tell(const std::weak_ptr<Owner>& owner, Read read, RasmRhinoHandle handle, const Event& event) -> void {
    const std::shared_ptr<Owner> held = owner.lock();
    if (const auto registration = held == nullptr ? std::nullopt : std::invoke(read, *held, handle)) {
        registration->tell(event);
    }
}

}
