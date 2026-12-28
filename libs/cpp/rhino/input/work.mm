#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "guides.h"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.hpp"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"

using data::outcomes::each;

namespace rhino::input {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

class Work final : public CRhinoGetCancel::Task {
public:
    explicit Work(rhino_work job) noexcept
        : job_{job} {}

    auto outcome() const noexcept -> rhino_status { return outcome_; }

    auto Run(ON_Terminator* terminator) -> bool override {
        outcome_ = values::contain(rhino_status_failed, [&] {
            return job_.run(
                job_.context, {.context = terminator, .requested = [](void* _Nullable context) static { return ON_Terminator::TerminationRequested(static_cast<ON_Terminator*>(context)); }});
        });
        return outcome_ == rhino_status_done;
    }

private:
    rhino_work job_;
    rhino_status outcome_{rhino_status_failed};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto run(std::optional<std::int32_t> limit, const CRhinoDoc& document, const ON_wString& prompt, std::span<const rhino_work> tasks) -> std::expected<void, values::Rhino_error> {
    return values::require(!tasks.empty() && std::ranges::none_of(tasks, [](const rhino_work& job) static { return job.run == nullptr; }), values::Rhino_error::invalid).and_then([&] {
        const auto jobs = tasks | std::views::transform([](rhino_work job) static { return std::make_shared<Work>(job); }) | std::ranges::to<std::vector>();
        const auto native = jobs | std::ranges::to<std::vector<std::shared_ptr<CRhinoGetCancel::Task>>>();
        CRhinoGetCancel getter;
        std::ranges::for_each(limit, [&](std::int32_t ceiling) { getter.SetMaxConcurrentTasks(static_cast<int>(std::min(tasks.size(), static_cast<std::size_t>(ceiling)))); });
        return values::require(getter.Run(prompt.Array(), native, &document), values::Rhino_error::declined).and_then([&] {
            return each(jobs, [](const std::shared_ptr<Work>& job) static { return values::outcome_of(job->outcome()); });
        });
    });
}

}

extern "C" rhino_status rhino_work_run(uint32_t document, rhino_text prompt, int32_t concurrent_tasks, const rhino_work* tasks, size_t count) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] {
            const auto concurrency =
                values::require(concurrent_tasks >= 0, values::Rhino_error::out_of_range).transform([=] { return concurrent_tasks == 0 ? std::nullopt : std::optional{concurrent_tasks}; });
            return values::build_from(run, concurrency, values::document_of(document), values::terminated_text(prompt), values::elements_of(tasks, count));
        });
    });
}

}
