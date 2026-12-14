#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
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

auto snapshot_at(std::uint32_t serial, const ON_wString& name) -> std::expected<std::reference_wrapper<const CRhinoDocProperties>, Refusal> {
    return document_of(serial).and_then([&name](const CRhinoDoc& found) {
        const auto& properties = found.Properties();
        return require(!name.IsEmpty() && properties.SnapshotLookUp(name), Refusal::missing).transform([&] { return std::cref(properties); });
    });
}

auto clients_of(const rasm_rhino_snapshot_change& change) -> std::expected<std::optional<ON_SimpleArray<ON_UUID>>, Refusal> {
    return change.selected_clients == 0U ? std::expected<std::optional<ON_SimpleArray<ON_UUID>>, Refusal>{}
                                         : elements_of(change.clients, change.client_count)
                                               .and_then([](std::span<const rasm_rhino_uuid> ids) static { return simple_array_of(ids, std::bit_cast<ON_UUID, rasm_rhino_uuid>); })
                                               .transform([](ON_SimpleArray<ON_UUID> ids) static { return std::optional{std::move(ids)}; });
}

auto rename_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const ON_wString& renamed) -> std::expected<void, Refusal> {
    return require(!renamed.IsEmpty() && !properties.SnapshotLookUp(renamed), Refusal::declined).and_then([&] {
        properties.RenameSnapshot(name, renamed);
        const bool stored = std::ranges::any_of(std::views::indices(properties.SnapshotCount()), [&](auto index) {
            ON_wString held;
            return properties.SnapshotAt(static_cast<int>(index), held) && held.CompareOrdinal(renamed, false) == 0;
        });
        return require(stored && !properties.SnapshotLookUp(name), Refusal::declined);
    });
}

auto change_snapshot(CRhinoDoc& found, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, Refusal> {
    auto& properties = found.Properties();
    const auto accepted = [](bool changed) static { return require(changed, Refusal::declined); };
    const auto key = present(static_cast<const ON_wString*>(change.key), Refusal::invalid);
    const auto apply = [&] {
        return visit_enumerator(change.operation,
            Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_operation_save>) {
                    return clients_of(change).and_then([&](const auto& clients) { return accepted(clients ? properties.SaveSnapshot(name, *clients) : properties.SaveSnapshot(name)); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_operation_restore>) {
                    const bool skip_animation = change.animate == 0U;
                    const bool skip_warning = change.warn_unsaved == 0U;
                    return clients_of(change).and_then([&](const auto& clients) {
                        return accepted(clients ? properties.RestoreSnapshot(name, *clients, skip_animation, skip_warning) : properties.RestoreSnapshot(name, skip_animation, skip_warning));
                    });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_operation_rename>) { return key.and_then([&](const ON_wString& renamed) { return rename_snapshot(properties, name, renamed); }); },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_operation_delete>) { return accepted(properties.DeleteSnapshot(name)); },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_operation_user_text>) {
                    const auto* const value = static_cast<const ON_wString*>(change.value);
                    return key.and_then([&](const ON_wString& label) { return accepted(properties.SnapshotsSetUserString(name, label, value == nullptr ? nullptr : value->Array())); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_operation_client_enabled>) {
                    return accepted(properties.SnapshotsEnableClient(name, std::bit_cast<ON_UUID>(change.client), change.enabled != 0U));
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_operation_client_partial>) {
                    return accepted(properties.SnapshotsEnableClientForPartialRestore(name, std::bit_cast<ON_UUID>(change.client), change.enabled != 0U));
                },
            });
    };
    return require(change.operation == rasm_rhino_snapshot_operation_save || properties.SnapshotLookUp(name), Refusal::missing).and_then(apply);
}

auto client_rows(const CRhinoDocProperties& properties, const ON_wString& name, Text_arena& arena) -> std::expected<std::vector<rasm_rhino_snapshot_client>, Refusal> {
    ON_SimpleArray<ON_UUID> clients;
    return require(properties.SnapshotsClients(name, clients), Refusal::declined).transform([&] {
        return clients | std::views::transform([&](const ON_UUID& id) {
            ON_wString title;
            ON_wString category;
            bool enabled = false;
            bool partial = false;
            properties.SnapshotsClientName(id, title);
            properties.SnapshotsClientCategory(id, category);
            properties.SnapshotsIsClientEnabled(name, id, enabled);
            properties.SnapshotsIsClientEnabledForPartialRestore(name, id, partial);
            return rasm_rhino_snapshot_client{
                .id = std::bit_cast<rasm_rhino_uuid>(id),
                .name = arena.text_of(title),
                .category = arena.text_of(category),
                .enabled = static_cast<std::uint8_t>(enabled),
                .partial = static_cast<std::uint8_t>(partial),
                .reserved = {},
            };
        }) | std::ranges::to<std::vector>();
    });
}

constexpr auto valid_size(long width, long height) noexcept -> bool { return width > 0 && height > 0 && width <= std::numeric_limits<std::int32_t>::max() / height; }

}

// --- [LIFETIME] ------------------------------------------------------------------------

class Snapshot_hold {
public:
    explicit Snapshot_hold(std::uint32_t serial)
        : serial_{serial} {}

    Snapshot_hold(Snapshot_hold&&) = delete("a temporary snapshot has one owner");
    auto operator=(Snapshot_hold&&) -> Snapshot_hold& = delete("a temporary snapshot has one owner");

    ~Snapshot_hold() {
        std::ranges::for_each(
            id_, [this](const ON_UUID& id) { contain([&] { return document_of(serial_).transform([&](CRhinoDoc& found) { return found.Properties().SnapshotsDeleteTemporarySave(id); }); }); });
    }

    auto restore() const -> std::expected<void, Refusal> {
        return document_of(serial_).and_then([this](CRhinoDoc& found) { return require(found.Properties().SnapshotsTemporaryRestore(*id_), Refusal::declined); });
    }

    auto save(CRhinoDocProperties& properties) -> std::expected<void, Refusal> {
        ON_UUID id = ON_nil_uuid;
        return require(properties.SnapshotsTemporarySave(id) && !ON_UuidIsNil(id), Refusal::declined).transform([&] { id_ = id; });
    }

private:
    std::optional<ON_UUID> id_;
    std::uint32_t serial_;
};

auto State::hold_snapshot(std::uint32_t document) -> std::expected<rasm_rhino_handle, Refusal> {
    return document_of(document).and_then([this, document](CRhinoDoc& found) {
        return snapshot_holds_.add([&found, document](rasm_rhino_handle) {
            auto held = std::make_shared<Snapshot_hold>(document);
            return held->save(found.Properties()).transform([&held] { return std::move(held); });
        });
    });
}

auto State::restore_snapshot_hold(rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    return snapshot_holds_.find(handle).and_then([](std::shared_ptr<Snapshot_hold> held) static { return held->restore(); });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_change(uint32_t document, const rasm_rhino_snapshot_change* change) noexcept {
    const auto named = change == nullptr ? std::nullopt : borrowed(static_cast<const ON_wString*>(change->name));
    return boundary(
        [document](const rasm_rhino_snapshot_change& held, const ON_wString& name) {
            return require(!name.IsEmpty(), Refusal::invalid).and_then([&] { return document_of(document).and_then([&](CRhinoDoc& found) { return change_snapshot(found, name, held); }); });
        },
        borrowed(change),
        named);
}

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_camera_read(uint32_t document, const void* name, void* viewport) noexcept {
    return boundary(
        [document](const ON_wString& named, ON_Viewport& camera) {
            return snapshot_at(document, named).and_then([&](const CRhinoDocProperties& properties) {
                ON_3dmView view;
                return require(properties.SnapshotsGetView(named, view), Refusal::missing).transform([&] { camera = view.m_vp; });
            });
        },
        borrowed(static_cast<const ON_wString*>(name)),
        borrowed(static_cast<ON_Viewport*>(viewport)));
}

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_clients_read(
    uint32_t document, const void* name, void* context, void (*receive)(void*, const rasm_rhino_snapshot_client* _Nullable, size_t)) noexcept {
    return boundary(
        [=](auto& deliver, const ON_wString& named) {
            Text_arena arena;
            return snapshot_at(document, named).and_then([&](const CRhinoDocProperties& properties) { return client_rows(properties, named, arena); }).transform([&](const auto& rows) {
                deliver(context, rows.data(), rows.size());
            });
        },
        borrowed(receive),
        borrowed(static_cast<const ON_wString*>(name)));
}

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_thumbnail_read(
    uint32_t document, const void* name, int32_t width, int32_t height, void* context, void (*receive)(void*, const rasm_rhino_snapshot_thumbnail*)) noexcept {
    return boundary(
        [=](auto& deliver, const ON_wString& named) {
            CRhinoDib image;
            return require(valid_size(width, height), Refusal::out_of_range)
                .and_then([&] { return snapshot_at(document, named); })
                .and_then([&](const CRhinoDocProperties& properties) { return require(properties.SnapshotGetThumbnail(named, ON_2iSize{width, height}, image), Refusal::missing); })
                .and_then([&] { return require(valid_size(image.Width(), image.Height()), Refusal::out_of_range); })
                .and_then([&] { return pixel_rows(image); })
                .transform([&](auto rows) {
                    std::vector<std::uint32_t> pixels(static_cast<std::size_t>(image.Width()) * rows.size());
                    const auto written = std::as_writable_bytes(std::span{pixels});
                    std::ranges::for_each(std::views::zip(std::views::iota(0UZ), rows), [&written](const auto& entry) {
                        const auto [row, bytes] = entry;
                        std::ranges::copy(std::as_bytes(bytes), written.subspan(row * bytes.size()).begin());
                    });
                    const rasm_rhino_snapshot_thumbnail result{.pixels = pixels.data(), .width = static_cast<std::int32_t>(image.Width()), .height = static_cast<std::int32_t>(image.Height())};
                    deliver(context, &result);
                });
        },
        borrowed(receive),
        borrowed(static_cast<const ON_wString*>(name)));
}

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_text_read(
    uint32_t document, const void* name, void* context, void (*receive)(void*, const rasm_rhino_snapshot_text* _Nullable, size_t)) noexcept {
    return boundary(
        [=](auto& deliver, const ON_wString& named) {
            return snapshot_at(document, named).transform([&](const CRhinoDocProperties& properties) {
                ON_ClassArray<ON_UserString> strings;
                properties.SnapshotsGetUserStrings(named, strings);
                Text_arena arena;
                const auto rows = strings | std::views::transform([&arena](const ON_UserString& row) {
                    return rasm_rhino_snapshot_text{.key = arena.text_of(row.m_key), .value = arena.text_of(row.m_string_value)};
                }) | std::ranges::to<std::vector>();
                deliver(context, rows.data(), rows.size());
            });
        },
        borrowed(receive),
        borrowed(static_cast<const ON_wString*>(name)));
}

}
