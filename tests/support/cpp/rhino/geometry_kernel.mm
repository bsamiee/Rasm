#include "rhino/geometry_kernel.hpp"

#include <catch2/catch_test_case_info.hpp>
#include <catch2/internal/catch_enforce.hpp>
#include <catch2/reporters/catch_reporter_event_listener.hpp>
#include <catch2/reporters/catch_reporter_registrars.hpp>

#include <format>
#include <optional>
#include <utility>

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

class Geometry_kernel_run final : public Catch::EventListenerBase {
public:
    using Catch::EventListenerBase::EventListenerBase;

    auto testCaseStarting(const Catch::TestCaseInfo&) -> void override {
        const auto begin = [&] {
            auto started = test::Geometry_kernel::open();
            const auto hold = [&] { kernel_.emplace(std::move(*started)); };
            started ? hold() : Catch::throw_runtime_error(std::format("TL_Begin returned {}", started.error()));
        };
        kernel_ ? void() : begin();
    }

private:
    std::optional<test::Geometry_kernel> kernel_;
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

CATCH_REGISTER_LISTENER(Geometry_kernel_run)
