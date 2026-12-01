#pragma once

#include <concepts>
#include <memory>
#include <type_traits>

#include "rhino/runtime/runtime.h"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Callbacks>
concept Releasing = std::is_trivially_copyable_v<Callbacks> && requires(const Callbacks& callbacks) { callbacks.released(callbacks.context); };

template <typename Callbacks, typename Event>
concept Answering = Releasing<Callbacks> && requires(const Callbacks& callbacks, const Event& event) {
    { callbacks.on(callbacks.context, &event) } -> std::same_as<RasmRhinoStatus>;
};

// --- [SERVICES] ------------------------------------------------------------------------

template <Releasing Callbacks>
class Registration {
public:
    explicit Registration(Callbacks callbacks)
        : callbacks_{callbacks}, context_{callbacks.context, callbacks.released} {}

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto ask(const Event& event) const -> RasmRhinoStatus {
        return callbacks_.on(std::shared_ptr{context_}.get(), &event);
    }

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto tell(const Event& event) const -> void {
        callbacks_.on(std::shared_ptr{context_}.get(), &event);
    }

private:
    Callbacks callbacks_;
    std::shared_ptr<void> context_;
};

}
