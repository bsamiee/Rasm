#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <bit>
#include <memory>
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
    return build_from(
        [&description](std::span<const rasm_rhino_uuid> ids, std::span<const rasm_rhino_pick_style> styles) {
            auto ordered = ids | std::views::transform([](rasm_rhino_uuid id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
            std::ranges::sort(ordered, [](const ON_UUID& left, const ON_UUID& right) static { return ON_UuidCompare(left, right) < 0; });
            return Pick_rule{.attributes = description.attributes, .types = description.types, .ids = std::move(ordered), .styles = styles | std::ranges::to<std::vector>()};
        },
        elements_of(description.ids, description.id_count),
        elements_of(description.styles, description.style_count));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter final : public CRhinoPickFilter, public Protected_region::Retire_node {
public:
    Defined_pick_filter(Pick_rule rule, rasm_rhino_pick_filter_callbacks callbacks)
        : rule_{std::move(rule)}, registration_{callbacks.on != nullptr ? std::optional{Registration{callbacks}} : std::nullopt} {
        getter_.SetGeometryAttributeFilter(rule_.attributes);
        Register();
    }

    Defined_pick_filter(Defined_pick_filter&&) = delete("registration owns a fixed address");
    auto operator=(Defined_pick_filter&&) -> Defined_pick_filter& = delete("registration owns a fixed address");
    ~Defined_pick_filter() override;

    auto adopt() noexcept -> void {
        std::ranges::for_each(registration_, &Registration<rasm_rhino_pick_filter_callbacks>::adopt);
        enabled_ = true;
    }

    auto disable() noexcept -> void {
        enabled_ = false;
        registration_.reset();
    }

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection, bool ignore_locking, bool ignore_visibility) -> bool override {
        const Protected_region region;
        return contain(false, [&] { return !enabled_ || (object != nullptr && passes(context, *object) && accepts(context, *object, ignore_selection, ignore_locking, ignore_visibility)); });
    }

private:
    auto passes(const CRhinoPickContext& context, const CRhinoObject& object) const -> bool {
        return (rule_.types == 0U || (rule_.types & std::to_underlying(object.ObjectType())) != 0U)
               && (rule_.ids.empty() || std::ranges::binary_search(rule_.ids, object.ModelObjectId(), [](const ON_UUID& left, const ON_UUID& right) static { return ON_UuidCompare(left, right) < 0; }))
               && (rule_.styles.empty() || std::ranges::contains(rule_.styles, std::to_underlying(context.m_pick_style)))
               && (rule_.attributes == 0U || getter_.PassesGeometryAttributeFilter(&object, object.Geometry(), ON_COMPONENT_INDEX::UnsetComponentIndex));
    }

    auto accepts(const CRhinoPickContext& context, const CRhinoObject& object, bool ignore_selection, bool ignore_locking, bool ignore_visibility) -> bool {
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
    bool enabled_{};
};

Defined_pick_filter::~Defined_pick_filter() = default;

// --- [LIFETIME] ------------------------------------------------------------------------

State::State(std::uint32_t first_pool)
    : pick_filters_{first_pool}, snapshot_holds_{first_pool + 1U}, history_pauses_{first_pool + 2U} {}

auto State::register_pick_filter(const rasm_rhino_pick_filter& description, rasm_rhino_pick_filter_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal> {
    return decode_rule(description).and_then([this, callbacks](Pick_rule rule) {
        std::shared_ptr<Defined_pick_filter> filter;
        return pick_filters_.add([&](rasm_rhino_handle) { return filter = std::make_shared<Defined_pick_filter>(std::move(rule), callbacks); }).transform([&](rasm_rhino_handle handle) {
            filter->adopt();
            return handle;
        });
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

}
