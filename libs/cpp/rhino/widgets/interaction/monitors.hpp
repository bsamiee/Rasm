#pragma once

#import <AppKit/NSEvent.h>
#include <boost/scope/unique_resource.hpp>

#include <cstdint>
#include <functional>
#include <memory>

#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "solvers.hpp"

namespace rhino::widgets::interaction {

// --- [TYPES] ---------------------------------------------------------------------------

struct Remove_monitor {
    auto operator()(id monitor) const noexcept -> void { [NSEvent removeMonitor:monitor]; }
};

struct Gesture;

class Gestures {
public:
    Gestures(std::weak_ptr<drawing::List> list,
        std::function<bool(const CRhinoViewport&)> shows,
        std::function<bool(std::uint32_t part, const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point now)> entered,
        std::function<void(Hold held, drawing::Clock::time_point now)> ended);
    Gestures(Gestures&&) = delete("one event monitor serves one owner");
    auto operator=(Gestures&&) -> Gestures& = delete("one event monitor serves one owner");
    ~Gestures();

    auto interrupt(std::uint64_t hold) -> void;

private:
    std::shared_ptr<Gesture> gesture_;
    boost::scope::unique_resource<id, Remove_monitor> monitor_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto monitor_of(NSEventMask mask, std::function<bool(NSEvent* event, drawing::Clock::time_point now)> consumes) -> boost::scope::unique_resource<id, Remove_monitor>;

}
