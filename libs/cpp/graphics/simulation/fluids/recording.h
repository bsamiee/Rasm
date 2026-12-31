#pragma once

#ifndef __METAL_VERSION__
#include "data/parameters/parameter.h"
#include "graphics/scheduling/queue.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/world.h"

#include "flow.h"
#endif

#ifdef __OBJC__
#include <stdint.h>

#import <Metal/Metal.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_recording {
    simulation_domain domain;
    double seconds;
    float temperature MEANING("Reference temperature of the matter in K");
    float density MEANING("Ambient density in kg per cubic meter");
    double step MEANING("Seconds per pressure impulse");
    float heat MEANING("J released by each kg burned");
} simulation_recording;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Write one state of the flow to an OpenVDB file, including the fields needed to play it back") scheduling_status simulation_fluid_keep(
    const simulation_fluid* fluid, const simulation_frame* frame, const char* path, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Open a kept frame on this flow without advancing the world") scheduling_status simulation_fluid_open(
    const simulation_fluid* fluid, const char* path, simulation_frame* _Nullable* _Nonnull frame, void* _Nullable* _Nullable error);

#ifdef __OBJC__
[[gnu::nothrow]]
MEANING("Transfer the textures of a caller who runs the plan. One slot for each role below measures. Reading returns retained textures") scheduling_status simulation_recording_transfer(
    METAL_OBJECT(MTL4CommandQueue) queue, const char* path, simulation_recording* record, void* _Nullable* _Nonnull textures, uint32_t reading, void* _Nullable* _Nullable error);

typedef __typeof__(&simulation_recording_transfer) simulation_recording_transfer_function;
#endif

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
