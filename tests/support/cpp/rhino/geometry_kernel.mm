#include "rhino/geometry_kernel.hpp"

#include <catch2/catch_test_case_info.hpp>
#include <catch2/reporters/catch_reporter_event_listener.hpp>
#include <catch2/reporters/catch_reporter_registrars.hpp>

#include <optional>

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

class Geometry_kernel_run final : public Catch::EventListenerBase {
public:
    using Catch::EventListenerBase::EventListenerBase;

    auto testCaseStarting(const Catch::TestCaseInfo&) -> void override {
        if (!kernel_) {
            kernel_.emplace();
        }
    }

private:
    std::optional<test::Geometry_kernel> kernel_;
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

CATCH_REGISTER_LISTENER(Geometry_kernel_run)
