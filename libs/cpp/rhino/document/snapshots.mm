#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstring>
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

auto save_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, Refusal> {
    return clients_of(change).and_then([&](const auto& clients) { return require(clients ? properties.SaveSnapshot(name, *clients) : properties.SaveSnapshot(name), Refusal::declined); });
}

auto restore_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, Refusal> {
    return clients_of(change).and_then([&, skip_animation = change.animate == 0U, skip_warning = change.warn_unsaved == 0U](const auto& clients) {
        return require(clients ? properties.RestoreSnapshot(name, *clients, skip_animation, skip_warning) : properties.RestoreSnapshot(name, skip_animation, skip_warning), Refusal::declined);
    });
}

auto rename_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, Refusal> {
    return present(static_cast<const ON_wString*>(change.key), Refusal::invalid).and_then([&](const ON_wString& renamed) {
        return require(!renamed.IsEmpty() && !properties.SnapshotLookUp(renamed), Refusal::declined).and_then([&] {
            properties.RenameSnapshot(name, renamed);
            const bool stored = std::ranges::any_of(std::views::indices(properties.SnapshotCount()), [&](auto index) {
                ON_wString held;
                return properties.SnapshotAt(static_cast<int>(index), held) && held.CompareOrdinal(renamed, false) == 0;
            });
            return require(stored && !properties.SnapshotLookUp(name), Refusal::declined);
        });
    });
}

auto delete_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change&) -> std::expected<void, Refusal> {
    return require(properties.DeleteSnapshot(name), Refusal::declined);
}

auto set_user_text(CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, Refusal> {
    return present(static_cast<const ON_wString*>(change.key), Refusal::invalid).and_then([&, value = static_cast<const ON_wString*>(change.value)](const ON_wString& label) {
        return require(properties.SnapshotsSetUserString(name, label, value == nullptr ? nullptr : value->Array()), Refusal::declined);
    });
}

template <bool (CRhinoDocProperties::*Enable)(const wchar_t*, const ON_UUID&, bool)>
auto enable_client(CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, Refusal> {
    return require(std::invoke(Enable, properties, name, std::bit_cast<ON_UUID>(change.client), change.enabled != 0U), Refusal::declined);
}

constexpr Correspondence snapshot_changes{
    Row{.encoded = rasm_rhino_snapshot_operation_save, .decoded = &save_snapshot},
    Row{.encoded = rasm_rhino_snapshot_operation_restore, .decoded = &restore_snapshot},
    Row{.encoded = rasm_rhino_snapshot_operation_rename, .decoded = &rename_snapshot},
    Row{.encoded = rasm_rhino_snapshot_operation_delete, .decoded = &delete_snapshot},
    Row{.encoded = rasm_rhino_snapshot_operation_user_text, .decoded = &set_user_text},
    Row{.encoded = rasm_rhino_snapshot_operation_client_enabled, .decoded = &enable_client<&CRhinoDocProperties::SnapshotsEnableClient>},
    Row{.encoded = rasm_rhino_snapshot_operation_client_partial, .decoded = &enable_client<&CRhinoDocProperties::SnapshotsEnableClientForPartialRestore>},
};

static_assert(snapshot_changes.rows.size() == magic_enum::enum_count<rasm_rhino_snapshot_operation>());

auto change_snapshot(CRhinoDoc& found, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, Refusal> {
    auto& properties = found.Properties();
    return snapshot_changes.decode(change.operation).and_then([&](auto apply) {
        return require(change.operation == rasm_rhino_snapshot_operation_save || properties.SnapshotLookUp(name), Refusal::missing).and_then([&] { return apply(properties, name, change); });
    });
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

auto read_pixels(const CRhinoDib& image) -> std::unique_ptr<std::uint32_t[]> {
    const auto width = static_cast<std::size_t>(image.Width());
    const auto height = static_cast<std::size_t>(image.Height());
    const auto stride = static_cast<std::size_t>(image.ScanWidth());
    auto pixels = std::make_unique_for_overwrite<std::uint32_t[]>(width * height);
    std::ranges::for_each(std::views::indices(height),
        [&, bits = image.FindDIBBits()](std::size_t row) { std::memcpy(pixels.get() + (row * width), bits + ((height - 1U - row) * stride), width * sizeof(std::uint32_t)); });
    return pixels;
}

}

// --- [LIFETIME] ------------------------------------------------------------------------

class Snapshot_hold {
public:
    explicit Snapshot_hold(std::uint32_t serial)
        : serial_{serial} {}

    Snapshot_hold(Snapshot_hold&&) = delete("a temporary snapshot has one owner");
    auto operator=(Snapshot_hold&&) -> Snapshot_hold& = delete("a temporary snapshot has one owner");

    ~Snapshot_hold() {
        contain([this] { return document_of(serial_).transform([this](CRhinoDoc& found) { static_cast<void>(!ON_UuidIsNil(id_) && found.Properties().SnapshotsDeleteTemporarySave(id_)); }); });
    }

    auto restore() const -> std::expected<void, Refusal> {
        return document_of(serial_).and_then([this](CRhinoDoc& found) { return require(found.Properties().SnapshotsTemporaryRestore(id_), Refusal::declined); });
    }

    auto save(CRhinoDocProperties& properties) -> std::expected<void, Refusal> { return require(properties.SnapshotsTemporarySave(id_) && !ON_UuidIsNil(id_), Refusal::declined); }

private:
    ON_UUID id_{ON_nil_uuid};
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
                .and_then([&] { return require(image.IncreaseColorDepth(32) && image.FindDIBBits() != nullptr, Refusal::declined); })
                .transform([&] {
                    const auto pixels = read_pixels(image);
                    const rasm_rhino_snapshot_thumbnail result{.pixels = pixels.get(), .width = static_cast<std::int32_t>(image.Width()), .height = static_cast<std::int32_t>(image.Height())};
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
