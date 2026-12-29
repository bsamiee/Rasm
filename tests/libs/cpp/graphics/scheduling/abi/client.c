#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    static struct {
        alignas(16) scheduling_plan plan;
        unsigned char payload[4096U - sizeof(scheduling_plan)];
    } storage;

    const scheduling_sum sum = {.capacity = 4U};
    const scheduling_request counts = {.held = UINT64_C(1) << scheduling_sum_role_values};
    const size_t size = scheduling_sum_plan(&sum, &counts, &storage, sizeof storage, NULL);
    const bool stated = size > 0U && size <= sizeof storage && storage.plan.pass_count == 1U;
    const scheduling_sort sort = {.capacity = 4U, .first = 40U, .last = 41U};
    const scheduling_request pairs = {.held = UINT64_C(1) << scheduling_sort_role_pairs};
    scheduling_refusal refusal = {};
    const bool refused = scheduling_sort_plan(&sort, &pairs, NULL, 0U, &refusal) == 0U && refusal.control != NULL && strcmp(refusal.control, "first") == 0 && refusal.value > refusal.most;
    return stated && refused ? EXIT_SUCCESS : ((void)fprintf(stderr, "one pass: %d, named refusal: %d\n", stated, refused), EXIT_FAILURE);
}
