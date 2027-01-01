#include "picks.h"

#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <bitset>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <utility>
#include <vector>

#include <ankerl/unordered_dense.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.h"
#include "rhino/registrations.hxx"
#include "rhino/slot_map.hxx"
#include "rhino/threads.hxx"

#include "displays.hxx"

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
    std::bitset<CRhinoPickContext::crossing_pick + 1UZ> styles;
    ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher> ids;
};

}

struct Registered_pick_filter final : values::Live_registration {
    values::Registration<rhino_pick_filter_callbacks> callbacks;
    Pick_rule rule;

    Registered_pick_filter(Pick_rule filter, rhino_pick_filter_callbacks registered, std::stop_token closing)
        : callbacks{registered.on != nullptr ? registered : rhino_pick_filter_callbacks{}, std::move(closing)}, rule{std::move(filter)} {}

    auto allows(const CRhinoObject& object, const rhino_pick_filter_event& event) const -> bool;
};

namespace {

class Pick_dispatcher final : public CRhinoPickFilter {
public:
    Pick_dispatcher() { Register(); }

    auto attach(const std::shared_ptr<Registered_pick_filter>& filter, values::Slot_map<std::shared_ptr<Registered_pick_filter>>& handles) -> std::expected<rhino_handle, values::Rhino_error> {
        return gate_.run([&] {
            auto entries = std::make_shared<std::vector<std::weak_ptr<Registered_pick_filter>>>();
            entries->reserve(current_->size() + 1UZ);
            const auto alive = [](const auto& entry) static { return !entry.expired(); };
            entries->append_range(*current_ | std::views::filter(alive));
            entries->emplace_back(filter);
            return handles.emplace(filter).transform([&](rhino_handle handle) {
                filter->callbacks.adopt();
                current_ = std::move(entries);
                attached_.store(true, std::memory_order_release);
                return handle;
            });
        });
    }

    auto detach(const std::shared_ptr<Registered_pick_filter>& filter) -> void {
        gate_.run([&] {
            const auto active = [&filter](const auto& entry) { return !entry.expired() && (entry.owner_before(filter) || filter.owner_before(entry)); };
            current_ = std::make_shared<const std::vector<std::weak_ptr<Registered_pick_filter>>>(std::from_range, *current_ | std::views::filter(active));
            attached_.store(!current_->empty(), std::memory_order_release);
        });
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
                return !filter || !filter->active() || (object != nullptr && filter->allows(*object, event));
            });
        });
    }

private:
    values::Unfair_lock gate_;
    std::shared_ptr<const std::vector<std::weak_ptr<Registered_pick_filter>>> current_{std::make_shared<const std::vector<std::weak_ptr<Registered_pick_filter>>>()};
    std::atomic<bool> attached_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILTERS]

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
    const auto selected = [](std::span<const rhino_pick_style> styles) static {
        return data::outcomes::fold(styles, decltype(Pick_rule::styles){}, [](auto held, rhino_pick_style style) static {
            const auto selected_style = decltype(Pick_rule::styles){1U} << style;
            return require(selected_style.any(), values::Rhino_error::invalid).transform([&] { return held | selected_style; });
        });
    };
    return build_from(
        [&](std::span<const rhino_uuid> ids, decltype(Pick_rule::styles) styles) {
            auto getter = attributes == 0U ? nullptr : std::make_unique<CRhinoGetObject>();
            const auto object_id = [](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); };
            std::ranges::for_each(borrowed(getter.get()), [&](CRhinoGetObject& target) { target.SetGeometryAttributeFilter(attributes); });
            return Pick_rule{
                .attributes = std::move(getter),
                .types = description.types,
                .styles = styles,
                .ids = ids | std::views::transform(object_id) | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>()
            };
        },
        require((attributes & ~parent_attributes) == 0U, values::Rhino_error::invalid).and_then([&] { return values::elements_of(description.ids, description.id_count); }),
        values::elements_of(description.styles, description.style_count).and_then(selected));
}

auto dispatcher() -> Pick_dispatcher& {
    [[clang::no_destroy]] static Pick_dispatcher installed;
    return installed;
}

}

auto Registered_pick_filter::allows(const CRhinoObject& object, const rhino_pick_filter_event& event) const -> bool {
    const auto attributes_match = [&] {
        const auto* const geometry = object.Geometry();
        return geometry && rule.attributes->PassesGeometryAttributeFilter(&object, geometry, ON_COMPONENT_INDEX::UnsetComponentIndex);
    };
    const auto accepted = [&] {
        *event.accepted = 0U;
        const auto response = callbacks.ask(event);
        return !active() || (response && *event.accepted != 0U);
    };
    return (rule.styles.none() || (event.style < rule.styles.size() && rule.styles[event.style])) && (rule.types == 0U || (rule.types & event.object_type) != 0U)
           && (rule.ids.empty() || rule.ids.contains(object.ModelObjectId())) && (!rule.attributes || attributes_match()) && (!callbacks.has_handler() || accepted());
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
        values::Live_registration::retire(filter);
        values::contain([&filter] { dispatcher().detach(filter); });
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
        return objects | std::views::take(std::max(appended, 0)) | values::present_objects | std::views::transform([](const CRhinoObject& found) static {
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
        return std::ranges::none_of(locations, in_client) ? all<values::Rhino_error>().transform([&] { std::ranges::fill(output, missed); }) : selection_map_of(pipeline).and_then(sample);
    };
    return require(view.RhinoViewType() == CRhinoView::rhino_view_type, values::Rhino_error::unsupported)
        .and_then([&] { return present(view.DisplayPipeline(), values::Rhino_error::missing); })
        .and_then(read);
}

}

extern "C" rhino_status rhino_visible_objects_read(uint32_t view, const rhino_region* _Nullable region, rhino_rows ids) noexcept {
    return values::boundary(ids, [view, region] { return values::view_of(view).and_then([region](CRhinoView& found) { return visible_objects(found, borrowed(region)); }); });
}

extern "C" rhino_status rhino_screen_hits_read(uint32_t view, const rhino_screen_point* points, rhino_object_component* hits, size_t count) noexcept {
    return values::boundary([=] { return build_from(read_hits, values::view_of(view), values::elements_of(points, count), values::elements_of(hits, count)); });
}

// --- [CLIPPING]

auto set_clipping(CRhinoPickContext& context, const CRhinoViewport& viewport) -> void {
    const auto clip = [&] {
        CRhinoSnapContext snap;
        snap.m_view = context.m_view;
        snap.UpdateClippingPlanes(&viewport);
        return snap.m_snap_region;
    };
    const auto clipping = context.m_bSetClippingPlanes ? std::optional{clip()} : std::nullopt;
    std::ranges::for_each(clipping, [&](const ON_ClippingRegion& source) {
        auto& aperture = context.m_pick_region;
        const auto planes = std::span{source.m_clip_plane}.first(static_cast<std::size_t>(source.m_clip_plane_count));
        const auto inverse = context.m_bModelXformIsIdentity || planes.empty() ? std::nullopt : std::optional{context.m_model_xform.Inverse()};
        std::ranges::transform(planes, std::ranges::begin(aperture.m_clip_plane), [&](ON_PlaneEquation plane) {
            std::ranges::for_each(inverse, [&](const ON_Xform& model) { plane.Transform(model); });
            return plane;
        });
        aperture.m_clip_plane_count = source.m_clip_plane_count;
        aperture.SetClipPlaneTolerance(source.ClipPlaneTolerance());
        context.m_bSetClippingPlanes = false;
    });
}

// --- [PICK_LOCATIONS]

namespace {

auto location_of(const CRhinoObjRef& reference) -> rhino_pick_location {
    enum class Parameter : std::uint8_t { absent, curve, surface, edge };
    const auto& saved = reference.m_evp;
    const auto type = reference.m_point.IsValid() && std::in_range<std::uint8_t>(saved.m_t_type) ? static_cast<Parameter>(saved.m_t_type) : Parameter::absent;
    const bool edge = type == Parameter::edge;
    const auto coordinates = [&] {
        ON_2dPoint uv = ON_2dPoint::UnsetPoint;
        return edge && reference.SurfaceParameter(&uv.x, &uv.y) != nullptr && uv.IsValid() ? uv : ON_2dPoint::UnsetPoint;
    };
    const auto uv = type == Parameter::surface ? ON_2dPoint{saved.m_t[0], saved.m_t[1]} : coordinates();
    return {
        .point = std::bit_cast<rhino_point>(reference.m_point.IsValid() ? reference.m_point : ON_3dPoint::UnsetPoint),
        .curve_parameter = (type == Parameter::curve || edge) && ON_IsValid(saved.m_t[0]) ? saved.m_t[0] : ON_UNSET_VALUE,
        .surface_parameter = std::bit_cast<rhino_point2d>(uv.IsValid() ? uv : ON_2dPoint::UnsetPoint),
        .trim_index = edge && saved.m_t_ci.m_type == ON_COMPONENT_INDEX::brep_trim ? saved.m_t_ci.m_index : -1,
        .reserved = 0U
    };
}

auto set_location(CRhinoObjRef& reference, const rhino_pick_location& location, const rhino_uuid& viewport) -> std::expected<void, values::Rhino_error> {
    const auto mark = [&](const ON_3dPoint& point) {
        const auto parameter = location.curve_parameter;
        const bool curve = ON_IsValid(parameter);
        const auto uv = std::bit_cast<ON_2dPoint>(location.surface_parameter);
        const auto edge_point = [&] {
            return present(reference.Edge(true), values::Rhino_error::mismatched).and_then([&](const ON_BrepEdge& edge) {
                const auto* const brep = edge.Brep();
                const auto* const trim = brep != nullptr ? brep->Trim(location.trim_index) : nullptr;
                return require(trim != nullptr && trim->Edge() == &edge, values::Rhino_error::mismatched).transform([&] { reference.SetEdgeSelectionPoint(parameter, point, edge, *trim); });
            });
        };
        const auto plain = [&] {
            curve ? reference.SetCurveSelectionPoint(parameter, point) : uv.IsValid() ? reference.SetSurfaceSelectionPoint(uv.x, uv.y, point) : reference.SetSelectionPoint(point);
        };
        return require(location.trim_index >= -1 && (curve || std::equal_to{}(parameter, ON_UNSET_VALUE)) && (uv.IsValid() || uv == ON_2dPoint::UnsetPoint), values::Rhino_error::invalid)
            .and_then([&] { return curve && location.trim_index >= 0 ? edge_point() : build_from<values::Rhino_error>(plain); });
    };
    const auto located = [&](CRhinoViewport& port) {
        const auto* const detail = CRhinoDetailViewObject::FromViewport(&port);
        return present(detail != nullptr ? detail->ParentPageView() : port.ParentView(), values::Rhino_error::missing).and_then([&](CRhinoView& parent) {
            return values::point_of(location.point).and_then(mark).transform([&] {
                detail != nullptr ? reference.SetSelectionDetailView(&parent, detail->RuntimeSerialNumber()) : reference.SetSelectionView(&parent);
            });
        });
    };
    return ON_UuidIsNil(std::bit_cast<ON_UUID>(viewport)) ? values::point_of(location.point).and_then(mark) : viewport_in(reference.DocumentRuntimeSerialNumber(), viewport).and_then(located);
}

}

extern "C" rhino_status rhino_pick_location_read(const CRhinoObjRef* reference, rhino_pick_location* location) noexcept {
    return values::boundary(borrowed(location), values::main_thread_only(location_of), borrowed(reference));
}

extern "C" rhino_status rhino_pick_location_set(CRhinoObjRef* reference, const rhino_pick_location* location, rhino_uuid viewport) noexcept {
    return values::boundary(values::main_thread_only(std::bind_back(set_location, viewport)), borrowed(reference), borrowed(location));
}

// --- [CHOICES]

namespace {

auto choose(const rhino_choice_request& request) -> std::expected<rhino_choice, values::Rhino_error> {
    return values::view_of(request.view).and_then([&](CRhinoView& view) {
        const auto count = static_cast<int>(request.count);
        const auto contains = [count](int index) { return index >= 0 && index < count; };
        const auto candidate = [document = view.DocumentRuntimeSerialNumber()](const rhino_object_component& row) {
            return require(row.object.document == document, values::Rhino_error::mismatched).and_then([&] { return values::reference_of(row); });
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
