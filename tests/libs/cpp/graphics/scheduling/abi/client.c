#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    struct {
        alignas(16) scheduling_plan plan;
        unsigned char payload[4096U - sizeof(scheduling_plan)];
    } storage = {};

    constexpr scheduling_sum sum = {.capacity = 4U};
    constexpr scheduling_request counts = {.held = UINT64_C(1) << scheduling_sum_role_values};
    const size_t size = scheduling_sum_plan(&sum, &counts, &storage, sizeof storage, nullptr);
    const bool stated = size > 0U && size <= sizeof storage && storage.plan.pass_count == 1U;

    constexpr scheduling_sort sort = {.capacity = 4U, .first = 40U, .last = 41U};
    constexpr scheduling_request pairs = {.held = UINT64_C(1) << scheduling_sort_role_pairs};
    scheduling_refusal refusal = {};
    const bool refused = scheduling_sort_plan(&sort, &pairs, nullptr, 0U, &refusal) == 0U && refusal.control != nullptr && strcmp(refusal.control, "first") == 0 && refusal.value > refusal.most;

    return stated && refused ? EXIT_SUCCESS : ((void)fprintf(stderr, "one pass: %d, named refusal: %d\n", stated ? 1 : 0, refused ? 1 : 0), EXIT_FAILURE);
}
