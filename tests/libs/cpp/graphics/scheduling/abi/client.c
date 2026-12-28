#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct plan_storage {
    alignas(16) unsigned char bytes[4096];
} plan_storage;

// --- [OPERATIONS] ----------------------------------------------------------------------

static bool states_one_scan(void) {
    static plan_storage storage;
    const scheduling_sum sum = {.capacity = 4U};
    const scheduling_request request = {.held = UINT64_C(1) << scheduling_sum_role_values};
    const size_t size = scheduling_sum_plan(&sum, &request, storage.bytes, sizeof storage, NULL);
    const scheduling_plan* const plan = (const scheduling_plan*)(const void*)&storage;
    return size > 0U && size <= sizeof storage && plan->pass_count == 1U && strcmp(plan->passes->function, "scheduling_sum_scan") == 0 && plan->passes->grid[0] == 1U;
}

static bool names_what_it_refuses(void) {
    const scheduling_sort sort = {.capacity = 4U, .first = 40U, .last = 41U};
    const scheduling_request request = {.held = UINT64_C(1) << scheduling_sort_role_pairs};
    scheduling_refusal refusal = {};
    return scheduling_sort_plan(&sort, &request, NULL, 0U, &refusal) == 0U && refusal.control != NULL && strcmp(refusal.control, "first") == 0 && refusal.value > refusal.most;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    const bool scans = states_one_scan();
    const bool refuses = names_what_it_refuses();
    return scans && refuses ? EXIT_SUCCESS : ((void)fprintf(stderr, "one scan: %d, named refusal: %d\n", scans, refuses), EXIT_FAILURE);
}
