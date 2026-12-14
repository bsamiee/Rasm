#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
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

// --- [MODELS] --------------------------------------------------------------------------

struct Input_request {
    std::reference_wrapper<const ON_HistoryRecord> record;
    rasm_rhino_history_value kind;
    int slot;
    void* context;
    void (*receive)(void*, const rasm_rhino_history_input*);

    auto deliver(const void* elements, std::size_t count) const -> void {
        const rasm_rhino_history_input input{.kind = kind, .slot = slot, .elements = elements, .count = count};
        receive(context, &input);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Encoded, typename Native, int (ON_HistoryRecord::*Get)(int, ON_SimpleArray<Native>&) const>
    requires Same_layout<Encoded, Native>
auto read_values(const Input_request& request) -> std::expected<void, Refusal> {
    ON_SimpleArray<Native> values;
    return require(std::invoke(Get, request.record.get(), request.slot, values) > 0, Refusal::missing).transform([&] { request.deliver(values.Array(), values.UnsignedCount()); });
}

auto read_colors(const Input_request& request) -> std::expected<void, Refusal> {
    ON_SimpleArray<ON_Color> values;
    return require(request.record.get().GetColorValues(request.slot, values) > 0, Refusal::missing).transform([&] {
        const auto rows = values | std::views::transform(argb_of) | std::ranges::to<std::vector>();
        request.deliver(rows.data(), rows.size());
    });
}

auto read_strings(const Input_request& request) -> std::expected<void, Refusal> {
    ON_ClassArray<ON_wString> values;
    return require(request.record.get().GetStringValues(request.slot, values) > 0, Refusal::missing).transform([&] {
        Text_pool pool;
        const auto slices = values | std::views::transform([&pool](const ON_wString& value) { return pool.add(value); }) | std::ranges::to<std::vector>();
        const auto rows = slices | std::views::transform(std::bind_front(&Text_pool::text_of, &pool)) | std::ranges::to<std::vector>();
        request.deliver(rows.data(), rows.size());
    });
}

constexpr Correspondence readers{
    Row{.encoded = rasm_rhino_history_value_transforms, .decoded = &read_values<rasm_rhino_xform, ON_Xform, &ON_HistoryRecord::GetXformValues>},
    Row{.encoded = rasm_rhino_history_value_bools, .decoded = &read_values<std::uint8_t, bool, &ON_HistoryRecord::GetBoolValues>},
    Row{.encoded = rasm_rhino_history_value_points, .decoded = &read_values<rasm_rhino_point, ON_3dPoint, &ON_HistoryRecord::GetPointValues>},
    Row{.encoded = rasm_rhino_history_value_vectors, .decoded = &read_values<rasm_rhino_vector, ON_3dVector, &ON_HistoryRecord::GetVectorValues>},
    Row{.encoded = rasm_rhino_history_value_colors, .decoded = &read_colors},
    Row{.encoded = rasm_rhino_history_value_strings, .decoded = &read_strings},
};

template <std::invocable<ON_SimpleArray<ON_Geometry*>&> Commit>
auto commit_copies(std::span<const ON_Geometry* const> sources, Commit commit) -> std::expected<void, Refusal> {
    return decode_each(sources, [](const ON_Geometry* source) static {
        return present(source, Refusal::invalid).and_then([](const ON_Geometry& held) static { return adopt(std::unique_ptr<ON_Geometry>{held.Duplicate()}); });
    }).and_then([&](auto copies) {
        return simple_array_of(copies, &std::unique_ptr<ON_Geometry>::get).and_then([&](ON_SimpleArray<ON_Geometry*> values) {
            return std::invoke(commit, values).transform([&] { std::ranges::for_each(copies, &std::unique_ptr<ON_Geometry>::release); });
        });
    });
}

auto write_transforms(CRhinoHistory& history, const rasm_rhino_history_input& input) -> std::expected<void, Refusal> {
    return elements_of(static_cast<const ON_Xform*>(input.elements), input.count).and_then([&](std::span<const ON_Xform> values) {
        return require(history.SetXformValues(input.slot, static_cast<int>(values.size()), values.data()), Refusal::declined);
    });
}

auto write_geometries(CRhinoHistory& history, const rasm_rhino_history_input& input) -> std::expected<void, Refusal> {
    return elements_of(static_cast<const ON_Geometry* const*>(input.elements), input.count).and_then([&](std::span<const ON_Geometry* const> sources) {
        return commit_copies(sources, [&](const ON_SimpleArray<ON_Geometry*>& values) { return require(history.SetGeometryValues(input.slot, values), Refusal::declined); });
    });
}

constexpr Correspondence writers{
    Row{.encoded = rasm_rhino_history_value_transforms, .decoded = &write_transforms},
    Row{.encoded = rasm_rhino_history_value_geometry, .decoded = &write_geometries},
    Row{.encoded = rasm_rhino_history_value_geometries, .decoded = &write_geometries},
};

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

}

// --- [LIFETIME] ------------------------------------------------------------------------

class History_pause {
public:
    History_pause(std::uint32_t document, bool record_next) noexcept
        : document_{document}, record_next_{record_next} {}

    History_pause(History_pause&&) = delete("the history stack owns one saved value");
    auto operator=(History_pause&&) -> History_pause& = delete("the history stack owns one saved value");

    ~History_pause() {
        contain([this] {
            const auto manager = pushed_ ? borrowed(CRhinoDoc::FromRuntimeSerialNumber(document_)).and_then([](CRhinoDoc& doc) static { return borrowed(RhinoHistoryManager(&doc)); }) : std::nullopt;
            std::ranges::for_each(manager, [this](CRhinoHistoryManager& live) {
                live.PopRecordSetting();
                live.SetRecordNextCommand(record_next_);
            });
        });
    }

    static auto acquire(CRhinoHistoryManager& manager, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, Refusal> {
        [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>> active;
        std::erase_if(active, [](const auto& entry) static { return entry.second.expired(); });
        const auto held = active.find(document);
        return held != active.end() ? std::expected<std::shared_ptr<History_pause>, Refusal>{held->second.lock()}
                                    : push(manager, document).transform([document](std::shared_ptr<History_pause> pushed) {
                                          active.insert_or_assign(document, pushed);
                                          return pushed;
                                      });
    }

private:
    static auto push(CRhinoHistoryManager& manager, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, Refusal> {
        auto next = std::make_shared<History_pause>(document, manager.RecordNextCommand());
        const auto count = manager.RecordSettingStackCount();
        manager.PushRecordSetting();
        next->pushed_ = manager.RecordSettingStackCount() > count;
        return require(next->pushed_, Refusal::out_of_memory).transform([&] {
            manager.EnableHistoryRecording(false);
            manager.SetRecordNextCommand(false);
            return std::move(next);
        });
    }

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
        [=](auto& deliver, const CRhinoHistoryRecord& source) {
            return readers.decode(kind).and_then([&](auto read) { return read(Input_request{.record = source.m_hr, .kind = kind, .slot = slot, .context = context, .receive = &deliver}); });
        },
        borrowed(receive),
        borrowed(static_cast<const CRhinoHistoryRecord*>(record)));
}

extern "C" rasm_rhino_status rasm_rhino_document_history_geometries_read(const void* record, int32_t slot, void* output) noexcept {
    return boundary(
        [slot](const CRhinoHistoryRecord& source, ON_SimpleArray<ON_Geometry*>& geometries) {
            ON_SimpleArray<const ON_Geometry*> native;
            return require(source.m_hr.GetGeometryValues(slot, native) > 0, Refusal::missing).and_then([&] {
                return commit_copies(std::span{native}, [&](ON_SimpleArray<ON_Geometry*>& values) {
                    geometries = std::move(values);
                    return std::expected<void, Refusal>{};
                });
            });
        },
        borrowed(static_cast<const CRhinoHistoryRecord*>(record)),
        borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(output)));
}

extern "C" rasm_rhino_status rasm_rhino_document_history_inputs_write(void* record, const rasm_rhino_history_input* input) noexcept {
    return boundary(
        [](CRhinoHistory& history, const rasm_rhino_history_input& values) static {
            return require(std::in_range<int>(values.count), Refusal::out_of_range)
                .and_then([&] { return enumerator_of(values.kind); })
                .and_then([](rasm_rhino_history_value kind) static { return writers.decode(kind).transform_error([](Refusal) static { return Refusal::unsupported; }); })
                .and_then([&](auto write) { return write(history, values); });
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
