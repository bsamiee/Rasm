#pragma once

#include <concepts>
#include <expected>
#include <memory>
#include <type_traits>

#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Callbacks>
concept Releasing = std::is_trivially_copyable_v<Callbacks> && requires(const Callbacks& callbacks) { callbacks.released(callbacks.context); };

template <typename Callbacks, typename Event>
concept Answering = Releasing<Callbacks> && requires(const Callbacks& callbacks, const Event& event) {
    { callbacks.on(callbacks.context, &event) } -> std::same_as<rasm_rhino_status>;
};

// --- [SERVICES] ------------------------------------------------------------------------

template <Releasing Callbacks>
class Registration {
public:
    explicit Registration(Callbacks callbacks)
        : callbacks_{callbacks}, context_{callbacks.context, callbacks.released} {}

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto ask(const Event& event) const -> std::expected<void, Refusal> {
        const Protected_region region;
        return outcome_of(callbacks_.on(std::shared_ptr{context_}.get(), &event));
    }

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto notify(const Event& event) const -> void {
        const Protected_region region;
        callbacks_.on(std::shared_ptr{context_}.get(), &event);
    }

private:
    Callbacks callbacks_;
    std::shared_ptr<void> context_;
};

template <Releasing Callbacks>
Registration(Callbacks) -> Registration<Callbacks>;

}
