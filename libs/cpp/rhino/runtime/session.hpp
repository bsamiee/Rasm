#pragma once

#import <AppKit/NSApplication.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSUUID.h>
#import <objc/runtime.h>

#include <array>
#include <atomic>
#include <bit>
#include <memory>

#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::display {

struct State;

}

namespace rasm::rhino::events {

class State;

}

namespace rasm::rhino::grips {

class State;

}

namespace rasm::rhino::input {

struct State;

}

namespace rasm::rhino::ui {

struct State;

}

namespace rasm::rhino::widgets {

class State;

}

struct rasm_rhino_session : rasm::rhino::Protected_region::Retire_node {
    std::shared_ptr<rasm::rhino::widgets::State> widgets;
    std::shared_ptr<rasm::rhino::grips::State> grips;
    std::unique_ptr<rasm::rhino::input::State> input;
    std::shared_ptr<rasm::rhino::ui::State> ui;
    std::unique_ptr<rasm::rhino::events::State> events;
    std::shared_ptr<rasm::rhino::display::State> display;
    std::shared_ptr<rasm_rhino_session> self;
    std::atomic<bool> closing{false};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

template <typename Slot>
auto slot_for(const ON_UUID& uuid) -> Slot* {
    static constexpr char key{};
    NSMutableDictionary<NSUUID*, Slot*>* const held = objc_getAssociatedObject(NSApplication.class, &key);
    NSMutableDictionary<NSUUID*, Slot*>* const table = held == nil ? [NSMutableDictionary dictionary] : held;
    NSUUID* const name = [[NSUUID alloc] initWithUUIDBytes:std::bit_cast<std::array<unsigned char, sizeof(ON_UUID)>>(uuid).data()];
    Slot* const found = table[name];
    Slot* const slot = found == nil ? [Slot new] : found;
    if (found == nil) {
        table[name] = slot;
        objc_setAssociatedObject(NSApplication.class, &key, table, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return slot;
}

}
