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

static bool restored(void* input) {
    graphics_stream* const stream = graphics_stream_create();
    const graphics_kept frame = {.object = input, .role = scheduling_sum_role_values};
    const graphics_kept missing = {};
    const bool resumed = stream != nullptr && graphics_stream_kept_write(stream, &frame, 1U, nullptr) == scheduling_status_done
                         && graphics_stream_kept_write(stream, nullptr, 1U, nullptr) == scheduling_status_invalid
                         && graphics_stream_kept_write(stream, &missing, 1U, nullptr) == scheduling_status_invalid && graphics_stream_resource_read(stream, frame.role) == input
                         && graphics_stream_kept_write(stream, nullptr, 0U, nullptr) == scheduling_status_done && graphics_stream_kept_read(stream, nullptr, 0U) == 0U;
    graphics_stream_destroy(stream);
    return resumed;
}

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
    const bool summed = ran && output != nullptr && memcmp(output, expected, sizeof expected) == 0;
    graphics_session_destroy(session);
    const uint64_t digest = graphics_interface_digest;
    const bool paired = graphics_interface_verify(digest) == scheduling_status_done && graphics_interface_verify(digest ^ UINT64_C(1)) == scheduling_status_unsupported;
    const bool resumed = input != nullptr && restored(input);
    return summed && paired && resumed
               ? EXIT_SUCCESS
               : ((void)fprintf(stderr, "ran: %d, right sums: %d, matching headers: %d, resumed: %d\n", ran ? 1 : 0, summed ? 1 : 0, paired ? 1 : 0, resumed ? 1 : 0), EXIT_FAILURE);
}
