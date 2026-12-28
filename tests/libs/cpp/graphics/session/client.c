#include <objc/runtime.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/status.h"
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

// --- [METAL]

void* default_device(void) __asm__("_MTLCreateSystemDefaultDevice");
void* make_queue(void* device, SEL selector) __asm__("_objc_msgSend");
void* make_buffer(void* device, SEL selector, const counts* bytes, size_t length, size_t options) __asm__("_objc_msgSend");
const counts* buffer_contents(void* buffer, SEL selector) __asm__("_objc_msgSend");

// --- [SUMS]

static bool failed(const char* step, scheduling_status status) { return ((void)fprintf(stderr, "%s returned %u\n", step, +status), false); }

static bool summed(void* sums) {
    const counts* const found = buffer_contents(sums, sel_registerName("contents"));
    const uint32_t* const at = found->values;
    return (at[0] == 0U && at[1] == 1U && at[2] == 3U && at[3] == 6U && at[4] == 10U) || ((void)fprintf(stderr, "sums of 1 2 3 4 are %u %u %u %u %u\n", at[0], at[1], at[2], at[3], at[4]), false);
}

static bool run(graphics_session* session, void* values, void* sums) {
    static plan_storage storage;
    const scheduling_sum sum = {.capacity = 4U};
    const scheduling_request request = {.held = UINT64_C(1) << scheduling_sum_role_values};
    graphics_resource resources[scheduling_sum_role_places] = {};
    resources[scheduling_sum_role_values].object = values;
    resources[scheduling_sum_role_sums].object = sums;
    const size_t size = scheduling_sum_plan(&sum, &request, storage.bytes, sizeof storage, NULL);
    const graphics_operation operation = {.record = &storage, .request = request, .resources = resources, .resource_count = scheduling_sum_role_places};
    const scheduling_status status = size == 0U || size > sizeof storage ? scheduling_status_invalid : graphics_session_run(session, &operation, 1U, NULL, NULL);
    return status == scheduling_status_done ? summed(sums) : failed("graphics_session_run", status);
}

static bool open_and_run(void* device) {
    const counts values = {.values = {1U, 2U, 3U, 4U}};
    const SEL with_bytes = sel_registerName("newBufferWithBytes:length:options:");
    void* const queue = make_queue(device, sel_registerName("newMTL4CommandQueue"));
    void* const input = make_buffer(device, with_bytes, &values, sizeof values, 0U);
    void* const output = make_buffer(device, with_bytes, &values, sizeof values, 0U);
    graphics_session* session = NULL;
    const scheduling_status status = graphics_session_open(queue, NULL, &session, NULL);
    const bool done = status == scheduling_status_done ? run(session, input, output) : failed("graphics_session_open", status);
    graphics_session_close(session);
    return done;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    const uint64_t digest = graphics_interface_digest;
    const bool known = graphics_interface_verify(digest) == scheduling_status_done && graphics_interface_verify(digest ^ 1U) == scheduling_status_unsupported;
    void* const device = default_device();
    return known && device != NULL && open_and_run(device) ? EXIT_SUCCESS : EXIT_FAILURE;
}
