#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/interactive/gestures/inputs.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"

namespace rhino::interactive::gestures {

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

class Work final : public CRhinoGetCancel::Task {
public:
    explicit Work(rhino_work job) noexcept
        : job_{job} {}

    auto Run(ON_Terminator* terminator) -> bool override {
        outcome_ = values::contain(rhino_status_failed, [&] {
            return job_.run(
                job_.context, {.context = terminator, .requested = [](void* _Nullable context) static { return ON_Terminator::TerminationRequested(static_cast<ON_Terminator*>(context)); }});
        });
        return outcome_ == rhino_status_done;
    }

    auto result() const noexcept -> std::expected<void, values::Rhino_error> { return values::outcome_of(outcome_); }

private:
    rhino_work job_;
    rhino_status outcome_{rhino_status_declined};
};

auto run(const CRhinoDoc& document, const ON_wString& prompt, std::int32_t concurrent, std::span<const rhino_work> tasks) -> std::expected<void, values::Rhino_error> {
    return values::require(!tasks.empty() && std::ranges::none_of(tasks, [](const rhino_work& job) static { return job.run == nullptr; }), values::Rhino_error::invalid).and_then([&] {
        CRhinoGetCancel getter;
        std::ranges::for_each(concurrent > 0 ? std::optional{concurrent} : std::nullopt, [&getter](std::int32_t limit) { getter.SetMaxConcurrentTasks(limit); });
        const auto jobs = tasks | std::views::transform([](rhino_work job) static { return std::make_shared<Work>(job); }) | std::ranges::to<std::vector>();
        const auto queued = jobs | std::ranges::to<std::vector<std::shared_ptr<CRhinoGetCancel::Task>>>();
        return values::require(getter.Run(prompt.Array(), queued, &document), values::Rhino_error::declined).and_then([&] {
            return values::each(jobs, [](const auto& job) static { return job->result(); });
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_work_run(uint32_t document, rhino_text prompt, int32_t concurrent_tasks, const rhino_work* tasks, size_t count) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] { return values::require(concurrent_tasks >= 0, values::Rhino_error::out_of_range); }).and_then([=] {
            return values::build_from([=](const CRhinoDoc& doc, const ON_wString& text, std::span<const rhino_work> jobs) { return run(doc, text, concurrent_tasks, jobs); },
                values::document_of(document),
                values::wide_text(prompt),
                values::elements_of(tasks, count));
        });
    });
}

}
