#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE SENDABLE simulation_library simulation_library;

typedef struct simulation_clock {
    double frame PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time from one state to the next") USUAL(0.004F, 0.042F);
    uint64_t history MEANING("Bytes kept for earlier states and for what earlier scenes name. 0 keeps the present frame and the one before it, for a world that only runs forward");
} simulation_clock;

typedef struct REFERENCE SENDABLE simulation_world simulation_world;
typedef struct REFERENCE SENDABLE simulation_frame simulation_frame;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARY]

[[gnu::nothrow]] MEANING("Done where the digest is that of the headers this library was built from") scheduling_status simulation_interface_verify(uint64_t digest);

typedef __typeof__(&simulation_interface_verify) simulation_interface_verifier;

[[gnu::nothrow]] MEANING("Opens on the caller's queue. Each call waits for all earlier work on that queue and holds back all later work, so a texture or buffer needs no event between the caller and "
                         "a solver. Work on another queue does") scheduling_status
simulation_library_open(METAL_OBJECT(MTL4CommandQueue) queue,
    const scheduling_shaders* COUNTED_BY(count) shaders,
    size_t count,
    const scheduling_opening* _Nullable opening MEANING("Null for no folder of pipelines and the memory the device recommends"),
    simulation_library* _Nullable* _Nonnull library,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] scheduling_usage simulation_library_usage_read(const simulation_library* library);

[[gnu::nothrow]] void simulation_library_destroy(simulation_library* _Nullable library);

// --- [WORLD]

[[gnu::nothrow]] scheduling_status simulation_world_create(simulation_library* library, const simulation_clock* clock, simulation_world* _Nullable* _Nonnull world, void* _Nullable* _Nullable error);

[[gnu::nothrow]]
MEANING("Brings every solver to the frame nearest to a time, earlier or later, and gives the same result on every way there. An edit made before it holds from the first new frame, or "
        "from the present one where the time stays. Refuses a time it can no longer solve, with the earliest one it can as the least value of the error. A cancelled or failed call "
        "leaves the world where it stood and keeps the frames it solved") scheduling_status
simulation_world_advance(simulation_world* world,
    double time,
    scheduling_pace pace,
    const uint32_t* _Nullable cancelled MEANING("Set to anything but 0 by any thread to stop"),
    double* _Nullable share MEANING("Receives the share of the work done, for any thread to read"),
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Earliest time from which every later one can be solved again") double simulation_world_earliest_read(const simulation_world* world);

[[gnu::nothrow]]
MEANING("Every solver at the time last reached, null before the first advance. Nothing it holds is written while the caller keeps it, so it is destroyed once the GPU has read it. A scene that "
        "names one of its textures keeps that texture as it is, and is stated before the frame is destroyed. Any thread may ask while the world advances")
simulation_frame* _Nullable simulation_world_frame_read(const simulation_world* world);

[[gnu::nothrow]] MEANING("Solvers made in it stay valid and are destroyed in any order. One that others follow goes on until none does") void simulation_world_destroy(
    simulation_world* _Nullable world);

// --- [FRAME]

[[gnu::nothrow]] double simulation_frame_time_read(const simulation_frame* frame);

[[gnu::nothrow]] void simulation_frame_destroy(simulation_frame* _Nullable frame);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
