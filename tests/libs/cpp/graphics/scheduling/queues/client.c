#include <objc/runtime.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/session/interface_digest.h"
#include "graphics/session/session.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct counts {
    uint32_t values[8];
} counts;

typedef struct plan_storage {
    alignas(16) unsigned char bytes[65536];
} plan_storage;

// --- [OPERATIONS] ----------------------------------------------------------------------

void* default_device(void) __asm__("_MTLCreateSystemDefaultDevice");
void* make_queue(void* device, SEL selector) __asm__("_objc_msgSend");
void* make_buffer(void* device, SEL selector, const counts* bytes, size_t length, size_t options) __asm__("_objc_msgSend");
const counts* buffer_contents(void* buffer, SEL selector) __asm__("_objc_msgSend");

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    static plan_storage storage;
    const counts values = {.values = {1U, 2U, 3U, 4U}};
    const uint32_t expected[] = {0U, 1U, 3U, 6U, 10U};
    const SEL with_bytes = sel_registerName("newBufferWithBytes:length:options:");
    void* const device = default_device();
    void* const queue = make_queue(device, sel_registerName("newMTL4CommandQueue"));
    void* const sums = make_buffer(device, with_bytes, &values, sizeof values, 0U);
    graphics_resource resources[scheduling_sum_role_places] = {};
    resources[scheduling_sum_role_values].object = make_buffer(device, with_bytes, &values, sizeof values, 0U);
    resources[scheduling_sum_role_sums].object = sums;
    const scheduling_sum sum = {.capacity = 4U};
    const scheduling_request request = {.held = UINT64_C(1) << scheduling_sum_role_values};
    const size_t size = scheduling_sum_plan(&sum, &request, storage.bytes, sizeof storage, NULL);
    const graphics_operation operation = {.record = &storage, .request = request, .resources = resources, .resource_count = scheduling_sum_role_places};
    graphics_session* session = NULL;
    const bool ran = queue != NULL && size > 0U && size <= sizeof storage && graphics_session_open(queue, NULL, &session, NULL) == scheduling_status_done
                     && graphics_session_run(session, &operation, 1U, NULL, NULL) == scheduling_status_done;
    const bool summed = ran && memcmp(buffer_contents(sums, sel_registerName("contents"))->values, expected, sizeof expected) == 0;
    graphics_session_destroy(session);
    const uint64_t digest = graphics_interface_digest;
    const bool paired = graphics_interface_verify(digest) == scheduling_status_done && graphics_interface_verify(digest ^ 1U) == scheduling_status_unsupported;
    return summed && paired ? EXIT_SUCCESS : ((void)fprintf(stderr, "ran: %d, right sums: %d, headers of this library alone: %d\n", ran, summed, paired), EXIT_FAILURE);
}
