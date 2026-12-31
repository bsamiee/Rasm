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

#include "client_host.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] int scheduling_client_run(void* queue, void* input, void* sums, const void* output) {
    alignas(16) unsigned char storage[65536] = {};
    constexpr uint32_t expected[] = {0U, 1U, 3U, 6U, 10U};
    graphics_resource resources[scheduling_sum_role_sums + 1U] = {};
    resources[scheduling_sum_role_values].object = input;
    resources[scheduling_sum_role_sums].object = sums;
    constexpr scheduling_sum sum = {.capacity = sizeof expected / sizeof *expected - 1U};
    constexpr scheduling_request request = {.held = UINT64_C(1) << scheduling_sum_role_values};
    const size_t size = scheduling_sum_plan(&sum, &request, storage, sizeof storage, nullptr);
    const graphics_operation operation = {.record = storage, .request = request, .resources = resources, .resource_count = sizeof resources / sizeof *resources};
    graphics_session* session = nullptr;
    const bool ran = size > 0U && size <= sizeof storage && graphics_session_open(queue, nullptr, &session, nullptr) == scheduling_status_done
                     && graphics_session_run(session, &operation, 1U, nullptr, nullptr) == scheduling_status_done;
    const bool summed = ran && memcmp(output, expected, sizeof expected) == 0;
    graphics_session_destroy(session);
    const uint64_t digest = graphics_interface_digest;
    const bool paired = graphics_interface_verify(digest) == scheduling_status_done && graphics_interface_verify(digest ^ UINT64_C(1)) == scheduling_status_unsupported;
    return summed && paired ? EXIT_SUCCESS : ((void)fprintf(stderr, "ran: %d, right sums: %d, headers of this library alone: %d\n", ran ? 1 : 0, summed ? 1 : 0, paired ? 1 : 0), EXIT_FAILURE);
}
