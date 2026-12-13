#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <dispatch/dispatch.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <bit>
#include <iterator>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/document/state.hpp"

namespace rasm::rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Pick_rule {
    std::uint32_t attributes;
    rasm_rhino_object_type types;
    std::vector<ON_UUID> ids;
    std::vector<rasm_rhino_pick_style> styles;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto decode_rule(const rasm_rhino_pick_filter& description) -> std::expected<Pick_rule, Refusal> {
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
        [&description](std::uint32_t parent, std::span<const rasm_rhino_uuid> ids, std::span<const rasm_rhino_pick_style> styles) {
            auto ordered = ids | std::views::transform([](rasm_rhino_uuid id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
            std::ranges::sort(ordered, [](const ON_UUID& left, const ON_UUID& right) static { return ON_UuidCompare(left, right) < 0; });
            return Pick_rule{.attributes = parent, .types = description.types, .ids = std::move(ordered), .styles = styles | std::ranges::to<std::vector>()};
        },
        require((attributes & ~parent_attributes) == 0U, Refusal::invalid).transform([attributes] { return attributes; }),
        elements_of(description.ids, description.id_count),
        elements_of(description.styles, description.style_count));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter final : public Protected_region::Retire_node {
public:
    Defined_pick_filter(Pick_rule rule, rasm_rhino_pick_filter_callbacks callbacks, std::shared_ptr<const std::atomic<bool>> open)
        : rule_{std::move(rule)}, registration_{callbacks.on != nullptr ? std::optional{Registration{callbacks}} : std::nullopt}, open_{std::move(open)} {
        getter_.SetGeometryAttributeFilter(rule_.attributes);
    }

    auto adopt() noexcept -> void {
        std::ranges::for_each(registration_, &Registration<rasm_rhino_pick_filter_callbacks>::adopt);
        enabled_.store(true, std::memory_order_release);
    }

    auto disable() noexcept -> void { enabled_.store(false, std::memory_order_release); }

    auto enabled() const noexcept -> bool { return enabled_.load(std::memory_order_acquire) && open_->load(std::memory_order_acquire); }

    auto allows(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection, bool ignore_locking, bool ignore_visibility) const -> bool {
        return !enabled() || (object != nullptr && passes(context, *object) && accepts(context, *object, ignore_selection, ignore_locking, ignore_visibility));
    }

private:
    auto passes(const CRhinoPickContext& context, const CRhinoObject& object) const -> bool {
        const auto matches_attributes = [&] {
            const auto* const geometry = object.Geometry();
            return geometry != nullptr && getter_.PassesGeometryAttributeFilter(&object, geometry, ON_COMPONENT_INDEX::UnsetComponentIndex);
        };
        return (rule_.types == 0U || (rule_.types & std::to_underlying(object.ObjectType())) != 0U)
               && (rule_.ids.empty() || std::ranges::binary_search(rule_.ids, object.ModelObjectId(), [](const ON_UUID& left, const ON_UUID& right) static { return ON_UuidCompare(left, right) < 0; }))
               && (rule_.styles.empty() || std::ranges::contains(rule_.styles, std::to_underlying(context.m_pick_style))) && (rule_.attributes == 0U || matches_attributes());
    }

    auto accepts(const CRhinoPickContext& context, const CRhinoObject& object, bool ignore_selection, bool ignore_locking, bool ignore_visibility) const -> bool {
        std::uint32_t accepted{};
        const auto bit = [](bool on, rasm_rhino_pick_flags value) static -> std::uint32_t { return on ? std::to_underlying(value) : 0U; };
        const auto flags = bit(context.m_bSubSelect, rasm_rhino_pick_flags_sub_object_selection)
                           | bit(context.m_bPickGroups, rasm_rhino_pick_flags_pick_groups)
                           | bit(ignore_selection, rasm_rhino_pick_flags_ignore_selection)
                           | bit(ignore_locking, rasm_rhino_pick_flags_ignore_layer_locking)
                           | bit(ignore_visibility, rasm_rhino_pick_flags_ignore_layer_visibility);
        return !registration_
               || (registration_
                       ->ask(rasm_rhino_pick_filter_event{
                           .accepted = &accepted,
                           .object = object.RuntimeSerialNumber(),
                           .object_type = std::to_underlying(object.ObjectType()),
                           .view = CRhinoView::RuntimeSerialNumber(context.m_view),
                           .style = std::to_underlying(context.m_pick_style),
                           .mode = std::to_underlying(context.m_pick_mode),
                           .flags = static_cast<rasm_rhino_pick_flags>(flags),
                       })
                       .has_value()
                   && accepted != 0U);
    }

    Pick_rule rule_;
    CRhinoGetObject getter_;
    std::optional<Registration<rasm_rhino_pick_filter_callbacks>> registration_;
    std::shared_ptr<const std::atomic<bool>> open_;
    std::atomic<bool> enabled_{};
};

namespace {

class Pick_dispatcher final : public CRhinoPickFilter {
    struct Rules {
        std::vector<std::weak_ptr<Defined_pick_filter>> filters;
    };

public:
    Pick_dispatcher() { Register(); }

    auto attach(const std::shared_ptr<Defined_pick_filter>& filter, data::Pool<std::shared_ptr<Defined_pick_filter>, rasm_rhino_handle, Refusal>& handles)
        -> std::expected<rasm_rhino_handle, Refusal> {
        const std::unique_lock lock{gate_};
        auto next = std::make_shared<Rules>();
        next->filters.reserve(current_->filters.size() + 1U);
        std::ranges::copy_if(current_->filters, std::back_inserter(next->filters), [](const auto& entry) static { return !entry.expired(); });
        next->filters.push_back(filter);
        return handles.add([&](rasm_rhino_handle) { return filter; }).transform([&](rasm_rhino_handle handle) {
            filter->adopt();
            current_ = std::move(next);
            return handle;
        });
    }

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection, bool ignore_locking, bool ignore_visibility) -> bool override {
        const Protected_region region;
        return contain(false, [&] {
            // Callbacks can change the next snapshot while Rhino traverses its own filter array.
            const auto rules = snapshot();
            return std::ranges::all_of(rules->filters, [&](const auto& entry) {
                const auto filter = entry.lock();
                return !filter || filter->allows(context, object, ignore_selection, ignore_locking, ignore_visibility);
            });
        });
    }

private:
    auto snapshot() const -> std::shared_ptr<const Rules> {
        const std::unique_lock lock{gate_};
        return current_;
    }

    mutable std::mutex gate_;
    std::shared_ptr<const Rules> current_{std::make_shared<const Rules>()};
};

auto dispatcher() -> Pick_dispatcher& {
    [[clang::no_destroy]] static Pick_dispatcher installed;
    return installed;
}

auto destroy_filter(Defined_pick_filter* filter) noexcept -> void {
    constexpr auto destroy = [](void* _Nullable address) static noexcept { const std::unique_ptr<Defined_pick_filter> owned{static_cast<Defined_pick_filter*>(address)}; };
    pthread_main_np() != 0 ? destroy(filter) : dispatch_async_f(dispatch_get_main_queue(), filter, destroy);
}

}

// --- [LIFETIME] ------------------------------------------------------------------------

State::State(std::uint32_t first_pool)
    : filters_open_{std::make_shared<std::atomic<bool>>(true)}, pick_filters_{first_pool}, snapshot_holds_{first_pool + 1U}, history_pauses_{first_pool + 2U} {
    static_cast<void>(dispatcher());
}

auto State::register_pick_filter(const rasm_rhino_pick_filter& description, rasm_rhino_pick_filter_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal> {
    return decode_rule(description).and_then([this, callbacks](Pick_rule rule) {
        auto filter = std::make_unique<Defined_pick_filter>(std::move(rule), callbacks, filters_open_);
        return dispatcher().attach(std::shared_ptr<Defined_pick_filter>{filter.release(), destroy_filter}, pick_filters_);
    });
}

auto State::release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal> {
    return handle.pool == pick_filters_.serial()     ? pick_filters_.take(handle).transform([](std::shared_ptr<Defined_pick_filter> filter) static noexcept {
        filter->disable();
        Protected_region::end(std::move(filter));
    })
           : handle.pool == snapshot_holds_.serial() ? snapshot_holds_.remove(handle)
                                                     : history_pauses_.remove(handle);
}

auto State::close() noexcept -> void { filters_open_->store(false, std::memory_order_release); }

}
