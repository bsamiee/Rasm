#pragma once

#include <bit>
#include <functional>
#include <future>
#include <memory>
#include <thread>
#include <type_traits>
#include <utility>

#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

namespace test {

// --- [SERVICES] ------------------------------------------------------------------------

struct Library_session {
    rhino_uuid product = std::bit_cast<rhino_uuid>(ON_CreateId());
    std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>> ownership{};
    rhino_status opened = rhino_open(product, std::out_ptr(ownership));
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Work, typename... Arguments>
auto off_main_thread(Work work, Arguments... arguments) -> std::invoke_result_t<Work&, Arguments&...> {
    std::packaged_task<std::invoke_result_t<Work&, Arguments&...>()> task{[&] { return std::invoke(work, arguments...); }};
    auto outcome = task.get_future();
    std::jthread{std::move(task)}.join();
    return outcome.get();
}

}
