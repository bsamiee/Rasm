#include <catch2/catch_test_spec.hpp>
#include <catch2/interfaces/catch_interfaces_tag_alias_registry.hpp>
#include <catch2/internal/catch_enforce.hpp>
#include <catch2/internal/catch_stdstreams.hpp>
#include <catch2/internal/catch_test_spec_parser.hpp>
#include <catch2/reporters/catch_reporter_event_listener.hpp>
#include <catch2/reporters/catch_reporter_registrars.hpp>

#include <algorithm>
#include <expected>
#include <format>
#include <optional>
#include <ostream>
#include <utility>

#include "rhino_host/geometry_kernel.hpp"
#include "rhino_host/headless_document.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

class Geometry_kernel_run final : public Catch::EventListenerBase {
public:
    using Catch::EventListenerBase::EventListenerBase;

    auto testRunStarting(const Catch::TestRunInfo&) -> void override { Catch::cout() << (test::claim_rhino() ? "Rhino is free\n" : "Rhino could not be claimed\n") << std::flush; }

    auto testCaseStarting(const Catch::TestCaseInfo& info) -> void override { documents_.matches(info) ? kernel_.reset() : acquire(); }

private:
    auto acquire() -> void {
        const auto started =
            kernel_ || RhinoApp().IsHeadless() ? std::expected<void, int>{} : test::Geometry_kernel::open().transform([this](test::Geometry_kernel&& kernel) { kernel_.emplace(std::move(kernel)); });
        const auto failure = started ? std::nullopt : std::optional{started.error()};
        std::ranges::for_each(failure, [](int status) static { Catch::throw_runtime_error(std::format("TL_Begin returned {}", status)); });
    }

    Catch::TestSpec documents_ = Catch::TestSpecParser{Catch::ITagAliasRegistry::get()}.parse(test::Headless_document::tags).testSpec();
    std::optional<test::Geometry_kernel> kernel_;
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

CATCH_REGISTER_LISTENER(Geometry_kernel_run)
