#include "views.h"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "displays.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/pixels.h"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;

namespace rhino::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

struct Settings {
    struct Change {
        rhino_viewport_flags field;
        unsigned serial;
        std::function<std::expected<void, values::Rhino_error>()> undo;

        auto matches(const Change& other) const noexcept -> bool { return field == other.field && serial == other.serial; }
    };

    [[clang::no_destroy]] static inline constinit std::vector<Settings*> active{};
    std::vector<Change> changes;
    std::vector<rhino_object> objects;

    Settings() { active.push_back(this); }

    Settings(Settings&&) = delete("the active viewport scopes refer to their original addresses");
    auto operator=(Settings&&) -> Settings& = delete("the active viewport scopes refer to their original addresses");

    ~Settings() {
        values::contain([this] { return restore(); });
    }

    auto restore() noexcept -> std::expected<void, values::Rhino_error> {
        const auto revert = [this](std::expected<void, values::Rhino_error> result, Change& current) {
            const auto following = std::ranges::next(std::ranges::find(active, this), 1, active.end());
            auto later = std::ranges::subrange(following, active.end()) | std::views::transform(&Settings::changes) | std::views::join;
            const auto successor = std::ranges::find_if(later, std::bind_front(&Change::matches, std::cref(current)));
            const auto undone = successor == later.end() ? values::pooled_catch(values::outcome_of, current.undo) : values::all().transform([&] { successor->undo = std::move(current.undo); });
            return result ? undone : result;
        };
        const auto outcome = std::ranges::fold_left(changes | std::views::reverse, values::all(), revert);
        changes.clear();
        std::erase(active, this);
        return outcome;
    }

    auto remember(rhino_viewport_flags field, auto& target, auto revert) -> void {
        const auto serial = target.RuntimeSerialNumber();
        changes.emplace_back(field, serial, [serial, undo = std::move(revert)] {
            return borrowed(std::remove_reference_t<decltype(target)>::FromRuntimeSerialNumber(serial))
                .transform([&](auto& host) { return values::build_from([&] { return std::invoke(undo, host); }); })
                .value_or(values::all());
        });
    }

    auto apply(rhino_viewport_flags field, auto& target, auto saved, auto write, const auto& value) -> std::expected<void, values::Rhino_error> {
        remember(field, target, std::bind_back(write, std::move(saved)));
        return std::invoke(write, target, value);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

auto resolve_viewport(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    const auto find_by_id = [&] {
        const auto wanted = std::bit_cast<ON_UUID>(id);
        return values::require_main_thread()
            .and_then([&] { return values::require(!ON_UuidIsNil(wanted), values::Rhino_error::invalid); })
            .and_then([&] { return values::present(CRhinoViewport::FromViewportId(wanted), values::Rhino_error::missing); })
            .and_then([&](const CRhinoViewport& view) {
                return viewport_at(view.DocumentRuntimeSerialNumber(), id).and_then([&](const CRhinoViewport& live) {
                    return values::present(&live == &view ? &live : nullptr, values::Rhino_error::missing);
                });
            });
    };
    return document == CRhinoDoc::NullRuntimeSerialNumber ? find_by_id() : viewport_at(document, id);
}

auto viewport_in(const CRhinoDoc& document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    const auto wanted = std::bit_cast<ON_UUID>(id);
    const auto find_detail_viewport = [&] {
        CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
        objects.SetObjectFilter(ON::detail_object);
        auto views = values::objects_in(objects) | std::views::transform([](const CRhinoObject& object) static {
            return borrowed(CRhinoDetailViewObject::Cast(&object)).transform([](const CRhinoDetailViewObject& detail) static -> const CRhinoViewport& { return detail.Viewport(); });
        }) | std::views::join;
        const auto found = std::ranges::find(views, wanted, &CRhinoViewport::ViewportId);
        return found == views.end() ? std::nullopt : std::optional<const CRhinoViewport&>{*found};
    };
    return values::require(!ON_UuidIsNil(wanted), values::Rhino_error::invalid).and_then([&] { return values::require(!document.IsClosing(), values::Rhino_error::missing); }).and_then([&] {
        const auto viewport = borrowed(document.ViewportFromId(wanted));
        const bool matches = viewport && viewport->ViewportId() == wanted && viewport->DocumentRuntimeSerialNumber() == document.RuntimeSerialNumber();
        return values::present(matches ? viewport : find_detail_viewport(), values::Rhino_error::missing);
    });
}

auto viewport_at(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    return values::require_main_thread().and_then([document] { return values::document_of(document); }).and_then(std::bind_back(viewport_in, std::cref(id)));
}

auto writable_viewport_at(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<CRhinoViewport>, values::Rhino_error> {
    return viewport_at(document, id).and_then([](const CRhinoViewport& view) static { return values::present(viewport_of(view.RuntimeSerialNumber()), values::Rhino_error::missing); });
}

// --- [EDITS]

auto set_camera(CRhinoViewport& viewport, ON_Viewport camera, const ON_UUID& id, const ON_3dPoint& target, bool record) -> std::expected<void, values::Rhino_error> {
    camera.ChangeViewportId(id);
    return values::require(viewport.SetVP(camera, BOOL32{0}, static_cast<BOOL32>(record)), values::Rhino_error::declined).transform([&] { viewport.SetTarget(target, BOOL32{0}, BOOL32{0}); });
}

namespace {

auto edit_viewport(CRhinoViewport& viewport, const rhino_viewport_edit& edit) -> std::expected<void, values::Rhino_error> {
    const auto restore = [&viewport](const CRhinoViewport& snapshot) {
        return values::require(snapshot.View().m_vp.IsValid(), values::Rhino_error::invalid).and_then([&] {
            const ON_UUID identity = viewport.ViewportId();
            ON_3dmView state{snapshot.View()};
            state.m_vp.ChangeViewportId(identity);
            viewport.SetView(state);
            return values::require(viewport.ViewportId() == identity, values::Rhino_error::mismatched);
        });
    };
    const auto place = [&](const ON_Viewport& camera) {
        return values::require(camera.IsValid() && camera.TargetPoint().IsValid(), values::Rhino_error::invalid).and_then([&] {
            return set_camera(viewport, camera, viewport.ViewportId(), camera.TargetPoint(), edit.records_projection);
        });
    };
    const auto show_z_axis = [&viewport](bool visible) {
        const auto shown = [&] { return viewport.View().m_bShowConstructionZAxis == visible; };
        const auto show = [&] {
            ON_3dmView changed{viewport.View()};
            changed.m_bShowConstructionZAxis = visible;
            viewport.SetView(changed);
            return shown();
        };
        return values::require(shown() || show(), values::Rhino_error::declined);
    };
    const auto apply = [](auto stated, auto change) static { return stated.transform(change).value_or(values::all()); };
    return apply(borrowed(edit.state), restore).and_then([&] { return apply(borrowed(edit.projection), place); }).and_then([&] { return apply(borrowed(edit.construction_z_axis), show_z_axis); });
}

}

extern "C" rhino_status rhino_viewport_edit_apply(uint32_t document, rhino_uuid viewport, const rhino_viewport_edit* edit) noexcept {
    return values::boundary(
        [document, &viewport](
            const rhino_viewport_edit& stated) { return writable_viewport_at(document, viewport).and_then([&stated](CRhinoViewport& found) { return edit_viewport(found, stated); }); },
        borrowed(edit));
}

// --- [SETTINGS]

namespace {

auto draw_list(std::span<const rhino_object> objects) -> std::expected<ObjectArray, values::Rhino_error> {
    return traverse(objects, values::object_of).and_then([](const auto& resolved) static { return values::simple_array_of(resolved, [](const CRhinoObject& object) static { return &object; }); });
}

auto set_objects(Settings& held, CRhinoDisplayPipeline& pipeline, const rhino_viewport_settings& request) -> std::expected<void, values::Rhino_error> {
    constexpr auto field = rhino_viewport_flags_objects;
    return values::elements_of(request.objects, request.object_count).and_then([&](auto objects) {
        return draw_list(objects).transform([&](const ObjectArray& listed) {
            const auto previous = std::ranges::find_last_if(Settings::active, [serial = pipeline.RuntimeSerialNumber()](const Settings* scope) {
                return std::ranges::any_of(scope->changes, [serial](const Settings::Change& change) { return change.field == field && change.serial == serial; });
            });
            held.objects.assign_range(objects);
            held.remember(field, pipeline, [prior = previous.empty() ? std::vector<rhino_object>{} : previous.front()->objects](CRhinoDisplayPipeline& target) {
                const auto resolved = draw_list(prior);
                const ObjectArray empty;
                target.SetCustomDrawList(resolved ? *resolved : empty);
                return values::all(resolved);
            });
            pipeline.SetCustomDrawList(listed);
        });
    });
}

auto change_settings(Settings& held, CRhinoViewport& viewport, const rhino_viewport_settings& request) -> std::expected<void, values::Rhino_error> {
    const auto pipeline = [&](auto operation) { return pipeline_of(viewport).and_then(operation); };
    const auto change = [&](rhino_viewport_flags field) -> std::expected<void, values::Rhino_error> {
        switch (field) {
        case rhino_viewport_flags_objects:
            return pipeline([&](CRhinoDisplayPipeline& target) { return set_objects(held, target, request); });
        case rhino_viewport_flags_level_of_detail:
            return pipeline([&](CRhinoDisplayPipeline& target) {
                held.remember(field, target, [level = target.m_nLOD](CRhinoDisplayPipeline& host) {
                    return values::require(level == 0U ? host.ResetLevelOfDetail() : host.SetLevelOfDetail(level), values::Rhino_error::declined);
                });
                return values::require(target.SetLevelOfDetail(request.level_of_detail), values::Rhino_error::declined);
            });
        case rhino_viewport_flags_samples:
            return pipeline([&](CRhinoDisplayPipeline& target) {
                return values::present(target.Engine(), values::Rhino_error::declined).and_then([&](CRhinoDisplayEngine& engine) {
                    const auto write = [identity = &engine](CRhinoDisplayPipeline& host, int samples) {
                        return values::require(host.Engine() == identity && identity->SetMultiSampleMode(samples), values::Rhino_error::declined);
                    };
                    return held.apply(field, target, engine.GetMultiSampleMode(), write, request.samples);
                });
            });
        case rhino_viewport_flags_model_xform:
            return values::check(std::bit_cast<ON_Xform>(request.model_xform)).transform([&](const ON_Xform& xform) {
                ON_Xform prior;
                viewport.GetModelXform(prior);
                held.remember(field, viewport, [prior](CRhinoViewport& host) { host.SetModelXform(prior); });
                viewport.SetModelXform(xform);
            });
        case rhino_viewport_flags_marked_object_xform:
            return values::check(std::bit_cast<ON_Xform>(request.marked_object_xform)).transform([&](const ON_Xform& xform) {
                ON_Xform prior;
                int mark{};
                viewport.GetMarkedObjectXform(&mark, prior);
                held.remember(field, viewport, [prior, mark](CRhinoViewport& host) { host.SetMarkedObjectXform(mark, prior); });
                viewport.SetMarkedObjectXform(request.mark, xform);
            });
        case rhino_viewport_flags_frame_rate:
            return pipeline([&](CRhinoDisplayPipeline& target) {
                return values::positive(request.frame_rate).and_then([&](double rate) {
                    const auto write = [](CRhinoDisplayPipeline& host, double value) static { return values::require(host.SetDesiredFrameRate(value), values::Rhino_error::declined); };
                    return held.apply(field, target, target.m_dDesiredFrameRate, write, rate);
                });
            });
        case rhino_viewport_flags_downgrade:
            return pipeline([&](CRhinoDisplayPipeline& target) {
                held.remember(field, target, [enabled = target.DynamicDisplayDowngradeEnabled()](CRhinoDisplayPipeline& host) { host.EnableDynamicDisplayDowngrade(enabled); });
                target.EnableDynamicDisplayDowngrade(request.downgrade);
                return values::all();
            });
        case rhino_viewport_flags_none:
            return {};
        }
        return std::unexpected{values::Rhino_error::invalid};
    };
    constexpr auto fields = magic_enum::enum_values<rhino_viewport_flags, magic_enum::as_flags<>>();
    return each(fields | std::views::filter([&](auto field) { return magic_enum::enum_flags_test(request.flags, field); }), change);
}

}

auto restore_settings(const std::shared_ptr<Settings>& held) noexcept -> std::expected<void, values::Rhino_error> { return held->restore(); }

auto apply_settings(Displays& displays, const rhino_viewport_settings& settings) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::flag_set_of(settings.flags).and_then([&](auto) { return writable_viewport_at(settings.document, settings.viewport); }).and_then([&](CRhinoViewport& viewport) {
        return displays.settings.add([&] {
            std::shared_ptr<Settings> held{new Settings{}, values::Release_on_main_thread<Settings>{}};
            return change_settings(*held, viewport, settings).transform([&] { return std::move(held); });
        });
    });
}

// --- [PERSPECTIVE]

namespace {

auto match_perspective(std::uint32_t serial, std::span<const rhino_point> world, std::span<const rhino_screen_point> screen) -> std::expected<ON_Viewport, values::Rhino_error> {
    return values::require(screen.size() >= 6U, values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(
            [](CRhinoView& view, const ON_SimpleArray<POINT>& pixels, const ON_SimpleArray<ON_3dPoint>& points) static -> std::expected<ON_Viewport, values::Rhino_error> {
                return values::require(std::ranges::all_of(points, &ON_3dPoint::IsValid), values::Rhino_error::invalid).and_then([&] {
                    return values::filled(ON_3dmView{}, values::Rhino_error::declined, [&](ON_3dmView& matched) {
                        return RhinoPerspectiveMatch(&view, pixels, points, matched);
                    }).transform([](const ON_3dmView& matched) static { return matched.m_vp; });
                });
            },
            values::view_of(serial),
            values::simple_array_of(screen, [](const rhino_screen_point& point) static { return POINT{.x = point.x, .y = point.y}; }),
            values::simple_array_of(world, [](const rhino_point& point) static { return std::bit_cast<ON_3dPoint>(point); }));
    });
}

}

extern "C" rhino_status rhino_perspective_match(uint32_t view, const rhino_point* world, const rhino_screen_point* screen, size_t count, ON_Viewport* viewport) noexcept {
    return values::boundary(
        [=](ON_Viewport& target) {
            return values::require_main_thread()
                .and_then([=] { return values::build_from(std::bind_front<match_perspective>(view), values::elements_of(world, count), values::elements_of(screen, count)); })
                .transform([&target](const ON_Viewport& matched) { target = matched; });
        },
        borrowed(viewport));
}

// --- [APPLICATION]

extern "C" rhino_status rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content) noexcept {
    return values::boundary(borrowed(content),
        [view] { return values::require_main_thread().and_then([view] { return values::view_of(view); }).transform([](CRhinoView& found) static { return (__bridge void*)found.OSXView(); }); });
}

extern "C" rhino_status rhino_view_aids_exchange(const bool* _Nullable uv_indicators, rhino_view_aids* prior) noexcept {
    return values::boundary(borrowed(prior), [uv_indicators] {
        return values::require_main_thread().transform([uv_indicators] {
            CRhinoAppSettings& settings = RhinoApp().AppSettings();
            const auto& aids = settings.ModelAidSettings();
            const rhino_view_aids held{
                .axes_icon_length = settings.WorldCoordIconAxisSize(), .axes_icon_label_radius = settings.WorldCoordIconLabelSize(), .uv_indicators = aids.ShowUvIndicators(), .reserved = {}
            };
            std::ranges::for_each(borrowed(uv_indicators), [&](bool shown) {
                CRhinoAppModelAidSettings changed{aids};
                changed.SetShowUvIndicators(shown);
                settings.SetModelAidSettings(changed);
            });
            return held;
        });
    });
}

}
