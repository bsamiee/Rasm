#pragma once

#include <atomic>
#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/pool.hpp"
#include "rhino/interactive/picks/filters.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::picks {

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter;

struct Pick_filters {
    explicit Pick_filters(std::uint32_t serial);

    auto add(const rasm_rhino_pick_filter& described, rasm_rhino_pick_filter_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

    auto close() noexcept -> void;

private:
    std::shared_ptr<std::atomic<bool>> open_;
    data::handles::Pool<std::shared_ptr<Defined_pick_filter>, rasm_rhino_handle, values::Rhino_error> filters_;
};

}
