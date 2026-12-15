#include "rhino/viewport/indicators.h"

#include <algorithm>
#include <expected>
#include <optional>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto set_surface_indicators(std::optional<const bool&> shown) -> bool {
    CRhinoAppSettings& settings = RhinoApp().AppSettings();
    const bool prior = settings.ModelAidSettings().ShowUvIndicators();
    std::ranges::for_each(shown, [&settings](bool show) {
        CRhinoAppModelAidSettings changed{settings.ModelAidSettings()};
        changed.SetShowUvIndicators(show);
        settings.SetModelAidSettings(changed);
    });
    return prior;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_surface_indicators_set(const bool* _Nullable shown, bool* prior) noexcept {
    return values::boundary(values::borrowed(prior), [shown] { return std::expected<bool, values::Rhino_error>{set_surface_indicators(values::borrowed(shown))}; });
}

}
