#pragma once

#include <stdint.h>

#include "data/parameters/parameter.h"

#ifdef __OBJC__
@protocol MTL4CommandQueue;
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct scheduling_pace {
    float command PARAMETER(parameter_unit_second, 0.0F, 0.1F, "Longest a command should hold the GPU. Work is cut to it by what the same kernel took before. 0 takes the shared pace")
        USUAL(0.002F, 0.016F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the GPU's time this work may take. 0 takes the shared pace") USUAL(0.05F, 1.0F);
    float timeout PARAMETER(parameter_unit_second, 0.0F, 60.0F, "Wait for the oldest command before it is reported. 0 takes the shared pace") USUAL(0.1F, 60.0F);
} scheduling_pace;

typedef struct scheduling_clock {
    int64_t committed MEANING("When a command was last committed to the queue, 0 for never. All three are nanoseconds of CLOCK_UPTIME_RAW on Apple platforms");
    int64_t completed MEANING("When a command of the queue last ended. Earlier than committed while the GPU holds one");
    int64_t next MEANING("When the next command that leaves the display its share may be committed. Exchanging a time that has passed for a later one claims that command. Until the later one passes, "
                         "its claimant alone may change it, so a claimant that stops costs the others no more than the time it claimed");
} scheduling_clock;

typedef struct scheduling_cost {
    double work MEANING("Threads, times their weight, of the run last measured. 0 for a kernel nobody has measured");
    double seconds MEANING("GPU time of that run");
    double rate MEANING("Seconds one more unit of work takes. What the run took beyond that is the same for every size");
    double largest MEANING("Most work measured at once");
    double proven MEANING("Most work seen to end in time. A larger run starts at no more than twice this");
} scheduling_cost;

static_assert(sizeof(scheduling_pace) == 12U && alignof(scheduling_pace) == 4U && sizeof(scheduling_clock) == 24U && alignof(scheduling_clock) == 8U && sizeof(scheduling_cost) == 40U);

// --- [PRESETS]

PRESET(scheduling_pace, shared) = {.command = 0.004F, .share = 0.5F, .timeout = 3.0F};
PRESET(scheduling_pace, frame) = {.command = 0.008F, .share = 1.0F, .timeout = 1.0F};
PRESET(scheduling_pace, least) = {.command = 0.0F, .share = 0.05F, .timeout = 0.1F};
PRESET(scheduling_pace, most) = {.command = 0.1F, .share = 1.0F, .timeout = 60.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TURNS]

[[gnu::nothrow]] scheduling_pace scheduling_pace_resolve(scheduling_pace pace);

#ifdef __OBJC__
[[gnu::nothrow]] MEANING("The record every library on the queue shares. It lives as long as the queue") scheduling_clock* scheduling_clock_of(id<MTL4CommandQueue> queue);
#endif

[[gnu::nothrow]] MEANING("Seconds left waiting for a turn since entry or the last progress, allowing the queue its rest") double scheduling_clock_remaining(
    scheduling_clock* clock, scheduling_pace pace, int64_t entered, int64_t now);

[[gnu::nothrow]] double scheduling_clock_enter(scheduling_clock* clock, scheduling_pace pace, int64_t now, int64_t* claim);

[[gnu::nothrow]] uint32_t scheduling_clock_commit(scheduling_clock* clock, scheduling_pace pace, int64_t now, int64_t* claim);

[[gnu::nothrow]] MEANING("Seconds the command occupied, estimated from the queue if the GPU gave no plausible duration. An implausible measurement becomes 0") double scheduling_clock_occupied(
    scheduling_clock* clock, int64_t committed, int64_t ended, double* measured);

[[gnu::nothrow]] void scheduling_clock_land(scheduling_clock* clock, scheduling_pace pace, int64_t ended, int64_t claim, double seconds);

// --- [COSTS]

[[gnu::nothrow]] double scheduling_cost_estimate(scheduling_cost cost, double work);

[[gnu::nothrow]] uint32_t scheduling_cost_permits(scheduling_cost cost, double work, double seconds);

[[gnu::nothrow]] scheduling_cost scheduling_cost_observe(scheduling_cost cost, double work, double seconds);

[[gnu::nothrow]] scheduling_cost scheduling_cost_scale(scheduling_cost cost, double change, double work);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
