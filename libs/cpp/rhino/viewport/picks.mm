#include "picks.h"

#include <ankerl/unordered_dense.h>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "displays.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/callbacks.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/pixels.h"
#include "rhino/registrations.hpp"
#include "rhino/slot_map.hpp"
#include "rhino/threads.hpp"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::filled;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::viewport {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr values::Correspondence answers{
    values::Row{.encoded = rhino_choice_kind_one, .decoded = 1},
    values::Row{.encoded = rhino_choice_kind_only, .decoded = 3},
    values::Row{.encoded = rhino_choice_kind_all, .decoded = 4},
    values::Row{.encoded = rhino_choice_kind_other_selection, .decoded = 5}
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Pick_rule {
    std::unique_ptr<CRhinoGetObject> attributes;
    rhino_object_type types;
    std::uint32_t styles;
    ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher> ids;
};

constexpr auto style_bit(std::uint32_t style) noexcept -> std::uint32_t { return style <= std::uint32_t{CRhinoPickContext::crossing_pick} ? 1U << style : 0U; }

}

class Registered_pick_filter final : public values::Protected_region::Retire_node {
public:
    Registered_pick_filter(Pick_rule rule, rhino_pick_filter_callbacks callbacks, std::stop_token closing)
        : rule_{std::move(rule)}, registration_{callbacks.on != nullptr ? std::optional{values::Registration{callbacks, closing}} : std::nullopt}, closing_{std::move(closing)} {}

    auto adopt() noexcept -> void {
        std::ranges::for_each(registration_, &values::Registration<rhino_pick_filter_callbacks>::adopt);
        enabled_.store(true, std::memory_order_release);
    }

    auto disable() noexcept -> void {
        enabled_.store(false, std::memory_order_release);
        std::ranges::for_each(registration_, &values::Registration<rhino_pick_filter_callbacks>::retire);
    }

    auto allows(const CRhinoObject& object, const rhino_pick_filter_event& event) const -> bool {
        const auto attributes_match = [&] {
            const auto* const geometry = object.Geometry();
            return geometry && rule_.attributes->PassesGeometryAttributeFilter(&object, geometry, ON_COMPONENT_INDEX::UnsetComponentIndex);
        };
        const auto accepted = [&] {
            *event.accepted = 0U;
            const auto response = registration_->ask(event);
            return !enabled() || (response && *event.accepted != 0U);
        };
        return !enabled()
               || ((rule_.styles == 0U || (rule_.styles & style_bit(event.style)) != 0U) && (rule_.types == 0U || (rule_.types & event.object_type) != 0U)
                   && (rule_.ids.empty() || rule_.ids.contains(object.ModelObjectId())) && (!rule_.attributes || attributes_match()) && (!registration_ || accepted()));
    }

    auto enabled() const noexcept -> bool { return enabled_.load(std::memory_order_acquire) && !closing_.stop_requested(); }

private:
    Pick_rule rule_;
    std::optional<values::Registration<rhino_pick_filter_callbacks>> registration_;
    const std::stop_token closing_;
    std::atomic<bool> enabled_{};
};

namespace {

class Pick_dispatcher final : public CRhinoPickFilter {
public:
    Pick_dispatcher() { Register(); }

    auto attach(const std::shared_ptr<Registered_pick_filter>& filter, values::Slot_map<std::shared_ptr<Registered_pick_filter>>& handles) -> std::expected<rhino_handle, values::Rhino_error> {
        return gate_.run([&] {
            auto next = retained_besides(filter);
            next->push_back(filter);
            return handles.emplace(filter).transform([&](rhino_handle handle) {
                filter->adopt();
                publish(std::move(next));
                return handle;
            });
        });
    }

    auto detach(const std::shared_ptr<Registered_pick_filter>& filter) -> void {
        gate_.run([&] { publish(retained_besides(filter)); });
    }

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection, bool ignore_locking, bool ignore_visibility) -> bool override {
        return !attached_.load(std::memory_order_acquire) || values::contain(false, [&] {
            const values::Protected_region region;
            const auto filters = gate_.run([this] { return current_; });
            const auto flags = values::held_flags(std::array{
                values::Row{.encoded = rhino_pick_flags_sub_object_selection, .decoded = context.m_bSubSelect},
                values::Row{.encoded = rhino_pick_flags_pick_groups, .decoded = context.m_bPickGroups},
                values::Row{.encoded = rhino_pick_flags_ignore_selection, .decoded = ignore_selection},
                values::Row{.encoded = rhino_pick_flags_ignore_layer_locking, .decoded = ignore_locking},
                values::Row{.encoded = rhino_pick_flags_ignore_layer_visibility, .decoded = ignore_visibility}
            });
            std::uint32_t accepted{};
            const rhino_pick_filter_event event{
                .accepted = &accepted,
                .object = object == nullptr ? 0U : object->RuntimeSerialNumber(),
                .object_type = object == nullptr ? 0U : std::to_underlying(object->ObjectType()),
                .view = CRhinoView::RuntimeSerialNumber(context.m_view),
                .style = std::to_underlying(context.m_pick_style),
                .mode = std::to_underlying(context.m_pick_mode),
                .flags = flags
            };
            return std::ranges::all_of(*filters, [&](const auto& entry) {
                const auto filter = entry.lock();
                return !filter || (object == nullptr ? !filter->enabled() : filter->allows(*object, event));
            });
        });
    }

private:
    auto retained_besides(const std::shared_ptr<Registered_pick_filter>& excluded) const -> std::shared_ptr<std::vector<std::weak_ptr<Registered_pick_filter>>> {
        auto next = std::make_shared<std::vector<std::weak_ptr<Registered_pick_filter>>>();
        next->reserve(current_->size() + 1U);
        std::ranges::copy_if(*current_, std::back_inserter(*next), [&excluded](const auto& entry) { return !entry.expired() && (entry.owner_before(excluded) || excluded.owner_before(entry)); });
        return next;
    }

    auto publish(std::shared_ptr<const std::vector<std::weak_ptr<Registered_pick_filter>>> next) noexcept -> void {
        current_ = std::move(next);
        attached_.store(!current_->empty(), std::memory_order_release);
    }

    values::Unfair_lock gate_;
    std::shared_ptr<const std::vector<std::weak_ptr<Registered_pick_filter>>> current_{std::make_shared<const std::vector<std::weak_ptr<Registered_pick_filter>>>()};
    std::atomic<bool> attached_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILTERS]

auto decode_styles(std::span<const rhino_pick_style> styles) -> std::expected<std::uint32_t, values::Rhino_error> {
    return require(std::ranges::all_of(styles, style_bit), values::Rhino_error::invalid).transform([&] {
        return std::ranges::fold_left(styles | std::views::transform(style_bit), 0U, std::bit_or{});
    });
}

auto decode_rule(const rhino_pick_filter& description) -> std::expected<Pick_rule, values::Rhino_error> {
    using enum CRhinoGetObject::GEOMETRY_ATTRIBUTE_FILTER;
    constexpr std::uint32_t parent_attributes = wire_curve
                                                | closed_curve
                                                | open_curve
                                                | closed_surface
                                                | open_surface
                                                | trimmed_surface
                                                | untrimmed_surface
                                                | top_surface
                                                | manifold_polysrf
                                                | nonmanifold_polysrf
                                                | closed_polysrf
                                                | open_polysrf
                                                | closed_mesh
                                                | open_mesh;
    const std::uint32_t attributes = description.attributes == accept_all_attributes ? 0U : description.attributes;
    return build_from(
        [&](std::span<const rhino_uuid> ids, std::uint32_t styles) {
            auto getter = attributes == 0U ? nullptr : std::make_unique<CRhinoGetObject>();
            std::ranges::for_each(borrowed(getter.get()), [&](CRhinoGetObject& target) { target.SetGeometryAttributeFilter(attributes); });
            return Pick_rule{
                .attributes = std::move(getter),
                .types = description.types,
                .styles = styles,
                .ids = ids | std::views::transform(&std::bit_cast<ON_UUID, rhino_uuid>) | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>()
            };
        },
        require((attributes & ~parent_attributes) == 0U, values::Rhino_error::invalid).and_then([&] { return values::elements_of(description.ids, description.id_count); }),
        values::elements_of(description.styles, description.style_count).and_then(decode_styles));
}

auto dispatcher() -> Pick_dispatcher& {
    [[clang::no_destroy]] static Pick_dispatcher installed;
    return installed;
}

}

Pick_filters::Pick_filters(std::uint32_t serial, std::stop_token closing)
    : closing_{std::move(closing)}, filters_{serial} {}

auto Pick_filters::add(const rhino_pick_filter& described, rhino_pick_filter_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    return decode_rule(described).and_then([this, callbacks](Pick_rule rule) {
        return dispatcher().attach(
            std::shared_ptr<Registered_pick_filter>{new Registered_pick_filter{std::move(rule), callbacks, closing_}, values::Release_on_main_thread<Registered_pick_filter>{}}, filters_);
    });
}

auto Pick_filters::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    return filters_.take(handle).transform([](std::shared_ptr<Registered_pick_filter> filter) static noexcept {
        filter->disable();
        values::contain([&filter] { dispatcher().detach(filter); });
        values::Protected_region::end(std::move(filter));
    });
}

// --- [PIXELS]

auto rectangle_of(const rhino_region& area) -> std::expected<ON_4iRect, values::Rhino_error> {
    return filled(ON_4iRect{area.x, area.y, 0, 0}, values::Rhino_error::invalid, [&](ON_4iRect& rect) {
        return area.width > 0 && area.height > 0 && !ckd_add(&rect.right, area.x, area.width) && !ckd_add(&rect.bottom, area.y, area.height);
    });
}

namespace {

auto visible_objects(CRhinoView& view, std::optional<const rhino_region&> region) -> std::expected<std::vector<rhino_uuid>, values::Rhino_error> {
    ON_4iRect client = ON_4iRect::Zero;
    view.GetClientRect(client);
    return decode_optional(region, rectangle_of).transform([&](const std::optional<ON_4iRect>& requested) {
        ON_4iRect clipped = client;
        ON_SimpleArray<const CRhinoObject*> objects{};
        const bool search = !client.IsRectEmpty() && (!requested || clipped.IntersectRect(client, *requested));
        const int appended = search ? view.GetVisibleObjects(clipped, objects) : 0;
        return objects | std::views::take(std::max(appended, 0)) | std::views::transform(borrowed<const CRhinoObject>) | std::views::join | std::views::transform([](const CRhinoObject& found) static {
            return values::identity_of(found).id;
        }) | std::ranges::to<std::vector>();
    });
}

auto read_hits(CRhinoView& view, std::span<const rhino_screen_point> locations, std::span<rhino_object_component> output) -> std::expected<void, values::Rhino_error> {
    const auto missed = rhino_object_component{.object = {}, .component = std::bit_cast<rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)};
    const auto read = [&](CRhinoDisplayPipeline& pipeline) -> std::expected<void, values::Rhino_error> {
        ON_4iRect client = ON_4iRect::Zero;
        view.GetClientRect(client);
        const auto in_client = [&](rhino_screen_point point) { return client.PtInRect({point.x, point.y}); };
        const auto sample = [&](const CRhinoDib& map) {
            const auto width = map.Width();
            const auto height = map.Height();
            return require(width > 0 && height > 0 && std::in_range<int>(width) && std::in_range<int>(height), values::Rhino_error::declined).transform([&] {
                const ON_2iSize logical{client.Width(), client.Height()};
                const ON_2iSize frame{static_cast<int>(width), static_cast<int>(height)};
                const auto saved = values::disjoint(locations, output) ? std::vector<rhino_screen_point>{} : std::vector{std::from_range, locations};
                std::ranges::transform(saved.empty() ? locations : std::span{saved}, output.begin(), [&](rhino_screen_point point) {
                    ON_COMPONENT_INDEX component = ON_COMPONENT_INDEX::UnsetComponentIndex;
                    const auto pixel = in_client(point) ? mapped_pixel({point.x - client.left, point.y - client.top}, logical, frame) : std::nullopt;
                    return pixel.and_then([&](ON_2iPoint at) { return borrowed(pipeline.GetObjectAt(at.x, at.y, component)); })
                        .transform(
                            [&](const CRhinoObject& object) { return rhino_object_component{.object = values::identity_of(object), .component = std::bit_cast<rhino_component_index>(component)}; })
                        .value_or(missed);
                });
            });
        };
        return std::ranges::none_of(locations, in_client) ? all<values::Rhino_error>().transform([&] { std::ranges::fill(output, missed); })
                                                          : require(!pipeline.GeneratingSelectionMap(), values::Rhino_error::declined)
                                                                .and_then([&] { return present(pipeline.GetSelectionMap(), values::Rhino_error::declined); })
                                                                .and_then(sample);
    };
    return require(view.RhinoViewType() == CRhinoView::rhino_view_type, values::Rhino_error::unsupported)
        .and_then([&] { return present(view.DisplayPipeline(), values::Rhino_error::missing); })
        .and_then(read);
}

}

extern "C" rhino_status rhino_visible_objects_read(uint32_t view, const rhino_region* _Nullable region, rhino_rows ids) noexcept {
    return values::boundary(
        [view, region](const rhino_rows& receiver) {
            return values::require_main_thread()
                .and_then([view] { return values::view_of(view); })
                .and_then([region](CRhinoView& found) { return visible_objects(found, borrowed(region)); })
                .transform([&receiver](const std::vector<rhino_uuid>& found) { values::deliver(receiver, found); });
        },
        values::receiver_of(ids));
}

extern "C" rhino_status rhino_screen_hits_read(uint32_t view, const rhino_screen_point* points, rhino_object_component* hits, size_t count) noexcept {
    return values::boundary(
        [=] { return values::require_main_thread().and_then([=] { return build_from(read_hits, values::view_of(view), values::elements_of(points, count), values::elements_of(hits, count)); }); });
}

// --- [CLIPPING]

auto set_clipping(CRhinoPickContext& context, const CRhinoViewport& viewport) -> void {
    const auto clip = [&] {
        CRhinoSnapContext snap;
        snap.UpdateClippingPlanes(&viewport);
        const ON_ClippingRegion& source = snap.m_snap_region;
        const auto planes = std::span{source.m_clip_plane}.first(static_cast<std::size_t>(source.m_clip_plane_count));
        const auto inverse = context.m_bModelXformIsIdentity || planes.empty() ? std::nullopt : std::optional{context.m_model_xform.Inverse()};
        ON_ClippingRegion aperture = context.m_pick_region;
        std::ranges::transform(planes, std::ranges::begin(aperture.m_clip_plane), [&](ON_PlaneEquation plane) {
            std::ranges::for_each(inverse, [&](const ON_Xform& model) { plane.Transform(model); });
            return plane;
        });
        aperture.m_clip_plane_count = source.m_clip_plane_count;
        aperture.SetClipPlaneTolerance(source.ClipPlaneTolerance());
        return aperture;
    };
    const auto clipped = context.m_bSetClippingPlanes ? std::optional{clip()} : std::nullopt;
    std::ranges::for_each(clipped, [&context](const ON_ClippingRegion& region) {
        context.m_pick_region = region;
        context.m_bSetClippingPlanes = false;
    });
}

// --- [CHOICES]

namespace {

auto choose(const rhino_choice_request& request) -> std::expected<rhino_choice, values::Rhino_error> {
    return values::require_main_thread().and_then([&] { return values::view_of(request.view); }).and_then([&](CRhinoView& view) {
        const auto count = static_cast<int>(request.count);
        const auto contains = [count](int index) { return index >= 0 && index < count; };
        const auto candidate = [document = view.DocumentRuntimeSerialNumber()](const rhino_object_component& row) {
            return require(row.object.document == document, values::Rhino_error::mismatched).and_then([&] { return values::reference_of(row); }).and_then([](std::optional<CRhinoObjRef> named) static {
                return present(std::move(named), values::Rhino_error::invalid);
            });
        };
        return require(request.count != 0U && std::in_range<int>(request.count), values::Rhino_error::invalid)
            .and_then([&] { return values::elements_of(request.candidates, request.count); })
            .and_then([&](auto inputs) { return traverse(inputs, candidate); })
            .and_then([&](const std::vector<CRhinoObjRef>& candidates) {
                int selected = -1;
                const int answer = RhinoChooseOneObject(
                    &view, POINT{.x = request.at.x, .y = request.at.y}, count, candidates.data(), &selected, contains(request.preferred) ? request.preferred : -1, nullptr, request.offers_all);
                return present(answers.encode(answer), values::Rhino_error::declined).and_then([&](rhino_choice_kind kind) {
                    const bool selected_one = kind == rhino_choice_kind_one || kind == rhino_choice_kind_only;
                    const bool indexed = contains(selected);
                    return require(!selected_one || indexed, values::Rhino_error::failed).transform([&] {
                        return rhino_choice{.kind = kind, .index = indexed && kind != rhino_choice_kind_all ? selected : -1};
                    });
                });
            });
    });
}

}

extern "C" rhino_status rhino_object_choose(const rhino_choice_request* request, rhino_choice* choice) noexcept { return values::boundary(borrowed(choice), choose, borrowed(request)); }

}
