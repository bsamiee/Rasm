#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <bit>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/state.hpp"
#include "rhino/document/text.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Native, typename Load, typename Encode>
auto receive_values(const ON_HistoryRecord& record, rasm_rhino_history_value kind, int slot, std::invocable<const rasm_rhino_history_input&> auto receive, Load load, Encode encode)
    -> std::expected<void, Refusal> {
    ON_SimpleArray<Native> values;
    return require(std::invoke(load, record, slot, values) > 0, Refusal::missing).transform([&] {
        const auto rows = values | std::views::transform(encode) | std::ranges::to<std::vector>();
        receive(rasm_rhino_history_input{.kind = kind, .slot = slot, .elements = rows.data(), .count = rows.size()});
    });
}

auto receive_strings(const ON_HistoryRecord& record, int slot, std::invocable<const rasm_rhino_history_input&> auto receive) -> std::expected<void, Refusal> {
    ON_ClassArray<ON_wString> values;
    return require(record.GetStringValues(slot, values) > 0, Refusal::missing).transform([&] {
        const auto storage = values | std::views::transform(utf16_of) | std::ranges::to<std::vector>();
        const auto rows = storage | std::views::transform([](const auto& value) static { return text_of(value); }) | std::ranges::to<std::vector>();
        receive(rasm_rhino_history_input{.kind = rasm_rhino_history_value_strings, .slot = slot, .elements = rows.data(), .count = rows.size()});
    });
}

template <typename Encoded, typename Native, typename Save, typename Decode>
auto write_values(CRhinoHistory& history, const rasm_rhino_history_input& input, Save save, Decode decode) -> std::expected<void, Refusal> {
    return elements_of(static_cast<const Encoded*>(input.elements), input.count).and_then([&](std::span<const Encoded> values) {
        const auto decoded = values | std::views::transform(decode) | std::ranges::to<std::vector<Native>>();
        return require(std::invoke(save, history, input.slot, static_cast<int>(decoded.size()), decoded.data()), Refusal::declined);
    });
}

auto owned_geometries(std::span<const ON_Geometry* const> values) -> std::expected<std::vector<std::unique_ptr<ON_Geometry>>, Refusal> {
    return decode_each(values, [](const ON_Geometry* source) static {
        return present(source, Refusal::invalid).and_then([](const ON_Geometry& held) static { return adopt(std::unique_ptr<ON_Geometry>{held.Duplicate()}); });
    });
}

auto write_geometries(CRhinoHistory& history, const rasm_rhino_history_input& input) -> std::expected<void, Refusal> {
    return elements_of(static_cast<const ON_Geometry* const*>(input.elements), input.count).and_then(owned_geometries).and_then([&](auto copies) {
        return simple_array_of(copies, &std::unique_ptr<ON_Geometry>::get).and_then([&](const ON_SimpleArray<ON_Geometry*>& values) {
            return require(history.SetGeometryValues(input.slot, values), Refusal::declined).transform([&] { std::ranges::for_each(copies, &std::unique_ptr<ON_Geometry>::release); });
        });
    });
}

template <typename Object, typename Geometry>
auto replace_result(CRhinoObjectPair& result, const Geometry& geometry, std::predicate<Object&, const Geometry&> auto set) -> std::expected<void, Refusal> {
    auto object = result.m_object[0] == nullptr ? std::make_unique<Object>() : std::make_unique<Object>(result.m_object[0]->Attributes());
    return require(std::invoke(set, *object, geometry), Refusal::invalid).transform([&] { const std::unique_ptr<CRhinoObject> replaced{std::exchange(result.m_object[1], object.release())}; });
}

template <typename Object, typename Geometry>
auto replace_dimension(CRhinoObjectPair& result, const Geometry& geometry) -> std::expected<void, Refusal> {
    return replace_result<Object>(result, geometry, [](Object& object, const Geometry& source) static {
        object.SetDimension(&source);
        return object.GetDimension() != nullptr;
    });
}

auto replace_history_result(CRhinoObjectPair& result, const ON_Geometry& geometry) -> std::expected<void, Refusal> {
    const auto preserve_captives = [&](const ON_MorphControl& replacement) {
        const auto original = borrowed(CRhinoMorphControl::Cast(result.m_object[0])).and_then([](const CRhinoMorphControl& object) static { return borrowed(object.Control()); });
        ON_MorphControl staged{replacement};
        staged.m_captive_id = original ? original->m_captive_id : ON_UuidList{};
        return replace_result<CRhinoMorphControl>(result, staged, [](CRhinoMorphControl& object, const ON_MorphControl& control) static { return object.SetControl(control); });
    };
    return borrowed(ON_MorphControl::Cast(&geometry))
        .transform(preserve_captives)
        .or_else([&] {
            return borrowed(ON_NurbsCage::Cast(&geometry)).transform([&](const ON_NurbsCage& cage) {
                return replace_result<CRhinoCageObject>(result, cage, [](CRhinoCageObject& object, const ON_NurbsCage& source) static { return object.SetCage(source); });
            });
        })
        .or_else([&] { return borrowed(ON_Centermark::Cast(&geometry)).transform([&](const ON_Centermark& mark) { return replace_dimension<CRhinoCentermark>(result, mark); }); })
        .or_else([&] { return borrowed(ON_DimOrdinate::Cast(&geometry)).transform([&](const ON_DimOrdinate& dimension) { return replace_dimension<CRhinoDimOrdinate>(result, dimension); }); })
        .value_or(std::unexpected{Refusal::mismatched});
}

auto write_history_input(CRhinoHistory& history, const rasm_rhino_history_input& values) -> std::expected<void, Refusal> {
    switch (values.kind) {
    case rasm_rhino_history_value_transforms:
        return write_values<rasm_rhino_xform, ON_Xform>(history, values, &CRhinoHistory::SetXformValues, [](const rasm_rhino_xform& value) static { return std::bit_cast<ON_Xform>(value); });
    case rasm_rhino_history_value_geometry:
    case rasm_rhino_history_value_geometries:
        return write_geometries(history, values);
    case rasm_rhino_history_value_bools:
    case rasm_rhino_history_value_points:
    case rasm_rhino_history_value_vectors:
    case rasm_rhino_history_value_colors:
    case rasm_rhino_history_value_strings:
        return std::unexpected{Refusal::unsupported};
    }
    return std::unexpected{Refusal::invalid};
}

}

// --- [LIFETIME] ------------------------------------------------------------------------

class History_pause : public std::enable_shared_from_this<History_pause> {
public:
    History_pause(std::uint32_t document, bool record_next) noexcept
        : document_{document}, record_next_{record_next} {}

    History_pause(History_pause&&) = delete("the history stack owns one saved value");
    auto operator=(History_pause&&) -> History_pause& = delete("the history stack owns one saved value");

    ~History_pause() {
        contain([this] {
            std::ranges::for_each(borrowed(previous_link_), [this](History_pause*& linked) { linked = next_; });
            std::ranges::for_each(borrowed(next_), [this](History_pause& next) { next.previous_link_ = previous_link_; });
            const auto manager = pushed_ ? borrowed(CRhinoDoc::FromRuntimeSerialNumber(document_)).and_then([](CRhinoDoc& doc) static { return borrowed(RhinoHistoryManager(&doc)); }) : std::nullopt;
            std::ranges::for_each(manager, [this](CRhinoHistoryManager& live) {
                live.PopRecordSetting();
                live.SetRecordNextCommand(record_next_);
            });
        });
    }

    static auto acquire(CRhinoHistoryManager& manager, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, Refusal> {
        const auto locate = [document](this const auto& self, std::optional<History_pause&> current) -> std::optional<History_pause&> {
            return !current || current->document_ == document ? current : self(borrowed(current->next_));
        };
        const auto held = locate(borrowed(active));
        return held ? std::expected<std::shared_ptr<History_pause>, Refusal>{held->shared_from_this()} : [&] {
            auto next = std::make_shared<History_pause>(document, manager.RecordNextCommand());
            const auto count = manager.RecordSettingStackCount();
            manager.PushRecordSetting();
            next->pushed_ = manager.RecordSettingStackCount() > count;
            return require(next->pushed_, Refusal::out_of_memory).transform([&] {
                manager.EnableHistoryRecording(false);
                manager.SetRecordNextCommand(false);
                next->previous_link_ = &active;
                next->next_ = std::exchange(active, next.get());
                std::ranges::for_each(borrowed(next->next_), [&next](History_pause& displaced) { displaced.previous_link_ = &next->next_; });
                return std::move(next);
            });
        }();
    }

private:
    static inline constinit History_pause* active{};
    History_pause** previous_link_{};
    History_pause* next_{};
    std::uint32_t document_;
    bool record_next_;
    bool pushed_{};
};

auto State::pause_history(std::uint32_t document) -> std::expected<rasm_rhino_handle, Refusal> {
    return document_of(document).and_then([](CRhinoDoc& doc) static { return present(RhinoHistoryManager(&doc), Refusal::missing); }).and_then([this, document](CRhinoHistoryManager& manager) {
        return history_pauses_.add([&manager, document](rasm_rhino_handle) { return History_pause::acquire(manager, document); });
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_history_inputs_read(
    const void* record, rasm_rhino_history_value kind, int32_t slot, void* context, void (*receive)(void*, const rasm_rhino_history_input*)) noexcept {
    return boundary(
        [=](const CRhinoHistoryRecord& source) -> std::expected<void, Refusal> {
            const ON_HistoryRecord& history = source.m_hr;
            const auto deliver = [=](const rasm_rhino_history_input& input) { receive(context, &input); };
            switch (kind) {
            case rasm_rhino_history_value_transforms:
                return receive_values<ON_Xform>(history, kind, slot, deliver, &ON_HistoryRecord::GetXformValues, [](const ON_Xform& value) static { return std::bit_cast<rasm_rhino_xform>(value); });
            case rasm_rhino_history_value_bools:
                return receive_values<bool>(history, kind, slot, deliver, &ON_HistoryRecord::GetBoolValues, [](bool value) static { return static_cast<std::uint8_t>(value); });
            case rasm_rhino_history_value_points:
                return receive_values<ON_3dPoint>(
                    history, kind, slot, deliver, &ON_HistoryRecord::GetPointValues, [](const ON_3dPoint& value) static { return std::bit_cast<rasm_rhino_point>(value); });
            case rasm_rhino_history_value_vectors:
                return receive_values<ON_3dVector>(
                    history, kind, slot, deliver, &ON_HistoryRecord::GetVectorValues, [](const ON_3dVector& value) static { return std::bit_cast<rasm_rhino_vector>(value); });
            case rasm_rhino_history_value_colors:
                return receive_values<ON_Color>(history, kind, slot, deliver, &ON_HistoryRecord::GetColorValues, [](ON_Color value) static {
                    return (static_cast<std::uint32_t>(255 - value.Alpha()) << 24U)
                           | (static_cast<std::uint32_t>(value.Red()) << 16U)
                           | (static_cast<std::uint32_t>(value.Green()) << 8U)
                           | static_cast<std::uint32_t>(value.Blue());
                });
            case rasm_rhino_history_value_strings:
                return receive_strings(history, slot, deliver);
            case rasm_rhino_history_value_geometry:
            case rasm_rhino_history_value_geometries:
                return std::unexpected{Refusal::invalid};
            }
            return std::unexpected{Refusal::invalid};
        },
        borrowed(static_cast<const CRhinoHistoryRecord*>(record)));
}

extern "C" rasm_rhino_status rasm_rhino_document_history_geometries_read(const void* record, int32_t slot, void* output) noexcept {
    return boundary(
        [slot](const CRhinoHistoryRecord& source, ON_SimpleArray<ON_Geometry*>& geometries) {
            ON_SimpleArray<const ON_Geometry*> native;
            return require(source.m_hr.GetGeometryValues(slot, native) > 0, Refusal::missing).and_then([&] { return owned_geometries(std::span{native}); }).and_then([&](auto copies) {
                return simple_array_of(copies, &std::unique_ptr<ON_Geometry>::get).transform([&](ON_SimpleArray<ON_Geometry*> values) {
                    geometries = std::move(values);
                    std::ranges::for_each(copies, &std::unique_ptr<ON_Geometry>::release);
                });
            });
        },
        borrowed(static_cast<const CRhinoHistoryRecord*>(record)),
        borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(output)));
}

extern "C" rasm_rhino_status rasm_rhino_document_history_inputs_write(void* record, const rasm_rhino_history_input* input) noexcept {
    return boundary(
        [](CRhinoHistory& history, const rasm_rhino_history_input& values) static -> std::expected<void, Refusal> {
            return require(std::in_range<int>(values.count), Refusal::out_of_range).and_then([&] { return write_history_input(history, values); });
        },
        borrowed(static_cast<CRhinoHistory*>(record)),
        borrowed(input));
}

extern "C" rasm_rhino_status rasm_rhino_document_history_result_update(void* results, int32_t index, const void* geometry) noexcept {
    return boundary(
        [index, geometry](ON_SimpleArray<CRhinoObjectPair>& pairs) {
            return require(index >= 0 && index < pairs.Count(), Refusal::out_of_range).and_then([&] {
                return geometry_of<ON_Geometry>(geometry).and_then([&](const ON_Geometry& held) { return replace_history_result(pairs[index], held); });
            });
        },
        borrowed(static_cast<ON_SimpleArray<CRhinoObjectPair>*>(results)));
}

extern "C" rasm_rhino_status rasm_rhino_document_history_replay(uint32_t document) noexcept {
    return boundary([document] {
        return document_of(document).and_then([](CRhinoDoc& found) static {
            return present(RhinoHistoryManager(&found), Refusal::missing).and_then([&](CRhinoHistoryManager& manager) {
                const auto result = manager.UpdateDescendants(found);
                return require(result == CRhinoCommand::success || result == CRhinoCommand::nothing, Refusal::declined);
            });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_document_history_missing(rasm_rhino_object object, uint8_t* missing) noexcept {
    return boundary(borrowed(missing), [object] {
        return object_of(object).and_then([](const CRhinoObject& found) static { return present(found.HistoryRecord(), Refusal::missing); }).transform([](const CRhinoHistoryRecord& history) static {
            return static_cast<std::uint8_t>(history.MissingAntecedents());
        });
    });
}

}
