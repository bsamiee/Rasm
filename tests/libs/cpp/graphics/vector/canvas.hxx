#pragma once

#include <memory>
#include <span>
#include <utility>

#include "graphics/vector/drawings.h"
#include "graphics/vector/picture.h"
#include "metal/drawing.hxx"
#include "metal/operation.hxx"

namespace test::vector {

// --- [FIXTURES] ------------------------------------------------------------------------

struct Canvas : metal::Operation_stage {
    using Operation_stage::Operation_stage;

    auto picture(const Drawing& drawing) const {
        std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> held{};
        const auto stated = drawing.stated();
        metal::done(vector_picture_create, session.get(), &stated, std::out_ptr(held));
        return held;
    }

    static auto prepare(vector_picture& picture, std::span<const vector_view> views) -> void {
        const vector_preparation preparation{.picture = &picture, .views = views.data(), .view_count = views.size()};
        metal::done(vector_picture_prepare, &preparation, 1UZ);
    }

    auto prepared(const Drawing& drawing) const {
        auto held = picture(drawing);
        prepare(*held, std::span{&drawing.view, 1UZ});
        return held;
    }

    static auto draw(vector_picture& picture, const vector_results& results) -> void { metal::done(vector_picture_draw, &picture, &results, nullptr, nullptr); }
};

}
