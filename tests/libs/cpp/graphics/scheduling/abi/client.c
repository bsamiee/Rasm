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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    static plan_storage storage;
    const scheduling_sum sum = {.capacity = 4U};
    const scheduling_request counts = {.held = UINT64_C(1) << scheduling_sum_role_values};
    const size_t size = scheduling_sum_plan(&sum, &counts, storage.bytes, sizeof storage, NULL);
    const scheduling_plan* const plan = (const scheduling_plan*)(const void*)&storage;
    const bool stated = size > 0U && size <= sizeof storage && plan->pass_count == 1U;
    const scheduling_sort sort = {.capacity = 4U, .first = 40U, .last = 41U};
    const scheduling_request pairs = {.held = UINT64_C(1) << scheduling_sort_role_pairs};
    scheduling_refusal refusal = {};
    const bool refused = scheduling_sort_plan(&sort, &pairs, NULL, 0U, &refusal) == 0U && refusal.control != NULL && strcmp(refusal.control, "first") == 0 && refusal.value > refusal.most;
    return stated && refused ? EXIT_SUCCESS : ((void)fprintf(stderr, "one pass: %d, named refusal: %d\n", stated, refused), EXIT_FAILURE);
}
