#pragma once

#include <stdint.h>

#include "graphics/shading/parameter.h"
#include "pace.h"

#ifdef __OBJC__
@protocol MTL4CommandQueue;
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

#define SCHEDULING_CLOCK "schedulingClock"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct scheduling_clock {
    int64_t committed MEANING("When a command was last committed to the queue, 0 for never. All three are nanoseconds of CLOCK_MONOTONIC_RAW, the steady clock of C++");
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

static_assert(sizeof(scheduling_clock) == 24U && alignof(scheduling_clock) == 8U && sizeof(scheduling_cost) == 40U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TURNS]

[[gnu::nothrow]] scheduling_pace scheduling_pace_resolve(scheduling_pace pace);

#ifdef __OBJC__
[[gnu::nothrow]] MEANING("The record every library on the queue shares. It lives as long as the queue") scheduling_clock* scheduling_clock_of(id<MTL4CommandQueue> queue);
#endif

[[gnu::nothrow]] double scheduling_clock_enter(scheduling_clock* clock, scheduling_pace pace, int64_t now, int64_t* claim);

[[gnu::nothrow]] uint32_t scheduling_clock_commit(scheduling_clock* clock, scheduling_pace pace, int64_t now, int64_t* claim);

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
