#include "rhino/geometry_kernel.hpp"

#include <catch2/catch_test_run_info.hpp>
#include <catch2/interfaces/catch_interfaces_reporter.hpp>
#include <catch2/reporters/catch_reporter_event_listener.hpp>
#include <catch2/reporters/catch_reporter_registrars.hpp>

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

class Geometry_kernel_run final : public Catch::EventListenerBase {
public:
    using Catch::EventListenerBase::EventListenerBase;

    auto testRunStarting(const Catch::TestRunInfo&) -> void override { geometry_kernel_begin(); }

    auto testRunEnded(const Catch::TestRunStats&) -> void override { geometry_kernel_end(); }
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

CATCH_REGISTER_LISTENER(Geometry_kernel_run)
