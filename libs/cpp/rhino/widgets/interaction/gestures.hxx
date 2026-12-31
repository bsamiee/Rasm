#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>

#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_resource.hpp>

#include "rhino/errors.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.hxx"

#include "events.hxx"
#include "holds.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Remove_monitor {
    auto operator()(id monitor) const noexcept -> void { [NSEvent removeMonitor:monitor]; }
};

struct Trackpad;

class Gestures {
public:
    Gestures(std::weak_ptr<List> list,
        std::function<bool(const CRhinoViewport&)> shows,
        std::function<bool(std::uint32_t part, const CRhinoMouseEventArgs& mouse, Clock::time_point now)> entered,
        std::function<void(Hold held, Clock::time_point now)> ended);
    Gestures(Gestures&&) = delete("one event monitor serves one owner");
    auto operator=(Gestures&&) -> Gestures& = delete("one event monitor serves one owner");
    ~Gestures();

    auto interrupt(std::uint64_t hold) -> void;

private:
    std::shared_ptr<Trackpad> gesture_;
    boost::scope::unique_resource<id, Remove_monitor> monitor_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RUNS]

auto gizmo(Scene& state, std::shared_ptr<List> list, const CRhinoDoc& document, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto drag(Scene& state,
    const std::shared_ptr<List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    Clock::time_point now,
    const std::shared_ptr<Authority>& authority = {}) -> std::optional<CRhinoCommand::result>;

// --- [TRACKPAD]

auto monitor_of(NSEventMask mask, std::function<bool(NSEvent* event, Clock::time_point now)> consumes) -> boost::scope::unique_resource<id, Remove_monitor>;

}
