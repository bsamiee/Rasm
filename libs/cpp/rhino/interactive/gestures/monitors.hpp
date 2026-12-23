#pragma once

#import <AppKit/NSEvent.h>
#include <boost/scope/unique_resource.hpp>

#include <cstdint>
#include <functional>
#include <memory>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rhino::interactive::gestures {

// --- [TYPES] ---------------------------------------------------------------------------

struct Remove_monitor {
    auto operator()(id monitor) const noexcept -> void { [NSEvent removeMonitor:monitor]; }
};

struct Gesture;

class Gestures {
public:
    Gestures(std::weak_ptr<scene::List> list,
        std::function<bool(const CRhinoViewport&)> shows,
        std::function<bool(std::uint32_t part, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)> entered,
        std::function<void(Hold held, scene::Clock::time_point now)> ended);
    Gestures(Gestures&&) = delete("one event monitor serves one owner");
    auto operator=(Gestures&&) -> Gestures& = delete("one event monitor serves one owner");
    ~Gestures();

    auto interrupt(std::uint64_t hold) -> void;

private:
    std::shared_ptr<Gesture> gesture_;
    boost::scope::unique_resource<id, Remove_monitor> monitor_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto monitor_of(NSEventMask mask, std::function<bool(NSEvent* event, scene::Clock::time_point now)> consumes) -> boost::scope::unique_resource<id, Remove_monitor>;

}
