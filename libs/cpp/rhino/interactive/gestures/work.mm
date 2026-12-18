#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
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

    auto outcome() const noexcept -> rhino_status { return outcome_; }

private:
    rhino_work job_;
    rhino_status outcome_{rhino_status_declined};
};

auto run(std::optional<std::int32_t> limit, const CRhinoDoc& document, const ON_wString& prompt, std::span<const rhino_work> tasks) -> std::expected<void, values::Rhino_error> {
    return values::require(!tasks.empty() && std::ranges::none_of(tasks, [](const rhino_work& job) static { return job.run == nullptr; }), values::Rhino_error::invalid).and_then([&] {
        CRhinoGetCancel getter;
        std::ranges::for_each(limit, std::bind_front(&CRhinoGetCancel::SetMaxConcurrentTasks, &getter));
        const auto works = tasks | std::views::transform([](rhino_work job) static { return std::make_shared<Work>(job); }) | std::ranges::to<std::vector>();
        return values::require(getter.Run(prompt.Array(), works | std::ranges::to<std::vector<std::shared_ptr<CRhinoGetCancel::Task>>>(), &document), values::Rhino_error::declined).and_then([&] {
            return values::each(works | std::views::transform([](const std::shared_ptr<Work>& work) static { return work->outcome(); }), values::outcome_of);
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_work_run(uint32_t document, rhino_text prompt, int32_t concurrent_tasks, const rhino_work* tasks, size_t count) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] { return values::require(concurrent_tasks >= 0, values::Rhino_error::out_of_range); }).and_then([=] {
            const auto limit = concurrent_tasks == 0 ? std::nullopt : std::optional{concurrent_tasks};
            return values::build_from(std::bind_front(run, limit), values::document_of(document), values::terminated_text(prompt), values::elements_of(tasks, count));
        });
    });
}

}
