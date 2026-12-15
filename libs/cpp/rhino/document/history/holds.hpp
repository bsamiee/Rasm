#pragma once

#include <cstdint>
#include <expected>
#include <memory>

#include "rhino/values/errors.hpp"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class History_pause {
public:
    History_pause(std::uint32_t document, bool record_next) noexcept;

    History_pause(History_pause&&) = delete("the history stack owns one saved value");
    auto operator=(History_pause&&) -> History_pause& = delete("the history stack owns one saved value");

    ~History_pause();

    static auto acquire(CRhinoHistoryManager& manager, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, values::Rhino_error>;

private:
    static auto push(CRhinoHistoryManager& manager, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, values::Rhino_error>;

    std::uint32_t document_;
    bool record_next_;
    bool pushed_{};
};

}
