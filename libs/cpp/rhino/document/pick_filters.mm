#include <ankerl/unordered_dense.h>
#include <dispatch/dispatch.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/document/state.hpp"

namespace rasm::rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Pick_rule {
    std::uint32_t attributes;
    rasm_rhino_object_type types;
    std::uint32_t styles;
    ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher> ids;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto style_bit(std::uint32_t style) noexcept -> std::uint32_t { return 1U << style; }

auto decode_styles(std::span<const rasm_rhino_pick_style> styles) -> std::expected<std::uint32_t, Refusal> {
    const bool known = std::ranges::all_of(styles, [](rasm_rhino_pick_style style) static { return style <= std::uint32_t{CRhinoPickContext::crossing_pick}; });
    return require(known, Refusal::invalid).transform([styles] {
        return styles.empty() ? std::numeric_limits<std::uint32_t>::max() : std::ranges::fold_left(styles | std::views::transform(style_bit), 0U, std::bit_or{});
    });
}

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
        [&description](std::uint32_t parent, std::span<const rasm_rhino_uuid> ids, std::uint32_t styles) {
            return Pick_rule{
                .attributes = parent,
                .types = description.types,
                .styles = styles,
                .ids = ids | std::views::transform([](rasm_rhino_uuid id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>(),
            };
        },
        require((attributes & ~parent_attributes) == 0U, Refusal::invalid).transform([attributes] { return attributes; }),
        elements_of(description.ids, description.id_count),
        elements_of(description.styles, description.style_count).and_then(decode_styles));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter final : public Protected_region::Retire_node {
public:
    Defined_pick_filter(Pick_rule rule, rasm_rhino_pick_filter_callbacks callbacks, std::shared_ptr<const std::atomic<bool>> open)
        : rule_{std::move(rule)},
          getter_{rule_.attributes != 0U ? std::optional<CRhinoGetObject>{std::in_place} : std::nullopt},
          registration_{callbacks.on != nullptr ? std::optional{Registration{callbacks}} : std::nullopt},
          open_{std::move(open)} {
        std::ranges::for_each(getter_, [this](CRhinoGetObject& getter) { getter.SetGeometryAttributeFilter(rule_.attributes); });
    }

    auto adopt() noexcept -> void {
        std::ranges::for_each(registration_, &Registration<rasm_rhino_pick_filter_callbacks>::adopt);
        enabled_.store(true, std::memory_order_release);
    }

    auto disable() noexcept -> void { enabled_.store(false, std::memory_order_release); }

    auto enabled() const noexcept -> bool { return enabled_.load(std::memory_order_acquire) && open_->load(std::memory_order_acquire); }

    auto allows(const CRhinoPickContext& context, std::optional<const CRhinoObject&> object, rasm_rhino_pick_flags flags) const -> bool {
        return !enabled() || (object && passes(context, *object) && accepts(context, *object, flags));
    }

private:
    auto passes(const CRhinoPickContext& context, const CRhinoObject& object) const -> bool {
        const auto matches_attributes = [&] {
            const auto* const geometry = object.Geometry();
            return geometry != nullptr && getter_->PassesGeometryAttributeFilter(&object, geometry, ON_COMPONENT_INDEX::UnsetComponentIndex);
        };
        return (rule_.styles & style_bit(std::to_underlying(context.m_pick_style))) != 0U && (rule_.types == 0U || (rule_.types & std::to_underlying(object.ObjectType())) != 0U)
               && (rule_.ids.empty() || rule_.ids.contains(object.ModelObjectId())) && (!getter_ || matches_attributes());
    }

    auto accepts(const CRhinoPickContext& context, const CRhinoObject& object, rasm_rhino_pick_flags flags) const -> bool {
        std::uint32_t accepted{};
        return !registration_
               || (registration_
                       ->ask(rasm_rhino_pick_filter_event{
                           .accepted = &accepted,
                           .object = object.RuntimeSerialNumber(),
                           .object_type = std::to_underlying(object.ObjectType()),
                           .view = CRhinoView::RuntimeSerialNumber(context.m_view),
                           .style = std::to_underlying(context.m_pick_style),
                           .mode = std::to_underlying(context.m_pick_mode),
                           .flags = flags,
                       })
                       .has_value()
                   && accepted != 0U);
    }

    Pick_rule rule_;
    std::optional<CRhinoGetObject> getter_;
    std::optional<Registration<rasm_rhino_pick_filter_callbacks>> registration_;
    std::shared_ptr<const std::atomic<bool>> open_;
    std::atomic<bool> enabled_{};
};

namespace {

class Pick_dispatcher final : public CRhinoPickFilter {
public:
    Pick_dispatcher() { Register(); }

    auto attach(const std::shared_ptr<Defined_pick_filter>& filter, data::handles::Pool<std::shared_ptr<Defined_pick_filter>, rasm_rhino_handle, Refusal>& handles)
        -> std::expected<rasm_rhino_handle, Refusal> {
        return gate_.run([&] {
            auto next = retained_besides(filter);
            next->push_back(filter);
            return handles.add([&](rasm_rhino_handle) { return filter; }).transform([&](rasm_rhino_handle handle) {
                filter->adopt();
                publish(std::move(next));
                return handle;
            });
        });
    }

    auto detach(const std::shared_ptr<Defined_pick_filter>& filter) -> void {
        gate_.run([&] { publish(retained_besides(filter)); });
    }

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection, bool ignore_locking, bool ignore_visibility) -> bool override {
        return attached_.load(std::memory_order_acquire) == 0U || judge(context, borrowed(object), flags_of(context, ignore_selection, ignore_locking, ignore_visibility));
    }

private:
    static auto flags_of(const CRhinoPickContext& context, bool ignore_selection, bool ignore_locking, bool ignore_visibility) noexcept -> rasm_rhino_pick_flags {
        const auto bit = [](bool on, rasm_rhino_pick_flags value) static -> std::uint32_t { return on ? std::to_underlying(value) : 0U; };
        return static_cast<rasm_rhino_pick_flags>(bit(context.m_bSubSelect, rasm_rhino_pick_flags_sub_object_selection)
                                                  | bit(context.m_bPickGroups, rasm_rhino_pick_flags_pick_groups)
                                                  | bit(ignore_selection, rasm_rhino_pick_flags_ignore_selection)
                                                  | bit(ignore_locking, rasm_rhino_pick_flags_ignore_layer_locking)
                                                  | bit(ignore_visibility, rasm_rhino_pick_flags_ignore_layer_visibility));
    }

    auto judge(const CRhinoPickContext& context, std::optional<const CRhinoObject&> candidate, rasm_rhino_pick_flags flags) const -> bool {
        const Protected_region region;
        return contain(false, [&] {
            const auto filters = gate_.run([this] { return current_; });
            return std::ranges::all_of(*filters, [&](const auto& entry) {
                const auto filter = entry.lock();
                return !filter || filter->allows(context, candidate, flags);
            });
        });
    }

    auto retained_besides(const std::shared_ptr<Defined_pick_filter>& excluded) const -> std::shared_ptr<std::vector<std::weak_ptr<Defined_pick_filter>>> {
        auto next = std::make_shared<std::vector<std::weak_ptr<Defined_pick_filter>>>();
        next->reserve(current_->size() + 1U);
        std::ranges::copy_if(*current_, std::back_inserter(*next), [&excluded](const auto& entry) { return !entry.expired() && (entry.owner_before(excluded) || excluded.owner_before(entry)); });
        return next;
    }

    auto publish(std::shared_ptr<const std::vector<std::weak_ptr<Defined_pick_filter>>> next) noexcept -> void {
        current_ = std::move(next);
        attached_.store(current_->size(), std::memory_order_release);
    }

    Unfair_lock gate_;
    std::shared_ptr<const std::vector<std::weak_ptr<Defined_pick_filter>>> current_{std::make_shared<const std::vector<std::weak_ptr<Defined_pick_filter>>>()};
    std::atomic<std::size_t> attached_{};
};

auto dispatcher() -> Pick_dispatcher& {
    [[clang::no_destroy]] static Pick_dispatcher installed;
    return installed;
}

constexpr auto destroy_filter = [](Defined_pick_filter* const filter) static noexcept {
    constexpr auto destroy = [](void* _Nullable address) static noexcept { std::default_delete<Defined_pick_filter>{}(static_cast<Defined_pick_filter*>(address)); };
    pthread_main_np() != 0 ? destroy(filter) : dispatch_async_f(dispatch_get_main_queue(), filter, destroy);
};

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
        contain([&filter] { dispatcher().detach(filter); });
        Protected_region::end(std::move(filter));
    })
           : handle.pool == snapshot_holds_.serial() ? snapshot_holds_.remove(handle)
                                                     : history_pauses_.remove(handle);
}

auto State::close() noexcept -> void { filters_open_->store(false, std::memory_order_release); }

}
