#pragma once

#include <algorithm>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "morphs.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct rhino_morph {
    std::vector<std::shared_ptr<const ON_SpaceMorph>> steps;
};

namespace rhino::modeling {

struct Configured_morph final : ON_SpaceMorph {
    std::span<const std::shared_ptr<const ON_SpaceMorph>> steps;

    Configured_morph(const rhino_morph& morph [[clang::lifetimebound]], rhino_morph_settings settings)
        : steps{morph.steps} {
        SetTolerance(settings.tolerance);
        SetPreserveStructure(settings.preserve_structure);
        SetQuickPreview(settings.quick_preview);
    }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override {
        return std::ranges::fold_left(steps, point, [](ON_3dPoint at, const auto& step) static { return at.IsValid() ? step->MorphPoint(at) : ON_3dPoint::UnsetPoint; });
    }

    auto MorphVector(ON_3dPoint tail, ON_3dVector vector) const -> ON_3dVector override {
        const auto carried = [&] {
            const auto [at, direction] = std::ranges::fold_left(steps.first(steps.size() - 1U), std::pair{tail, vector}, [](const auto& held, const auto& step) static {
                const auto& [origin, offset] = held;
                return origin.IsValid() && offset.IsValid() ? std::pair{step->MorphPoint(origin), step->MorphVector(origin, offset)} : held;
            });
            return at.IsValid() && direction.IsValid() ? steps.back()->MorphVector(at, direction) : ON_3dVector::UnsetVector;
        };
        return steps.empty() ? vector : carried();
    }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override {
        return std::ranges::all_of(steps, [&box](const auto& step) { return step->IsIdentity(box); });
    }
};

}
