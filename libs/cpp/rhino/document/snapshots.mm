#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <array>
#include <bit>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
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

auto rename_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const ON_wString& renamed) -> std::expected<void, Refusal> {
    return require(!renamed.IsEmpty() && !properties.SnapshotLookUp(renamed), Refusal::declined).and_then([&] {
        properties.RenameSnapshot(name, renamed);
        const bool stored = std::ranges::any_of(std::views::iota(0U, properties.SnapshotCount()), [&](unsigned int index) {
            ON_wString held;
            return properties.SnapshotAt(static_cast<int>(index), held) && held.CompareOrdinal(renamed, false) == 0;
        });
        return require(stored && !properties.SnapshotLookUp(name), Refusal::declined);
    });
}

auto change_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, Refusal> {
    const auto* const key = static_cast<const ON_wString*>(change.key);
    const auto* const value = static_cast<const ON_wString*>(change.value);
    const auto clients = [&] {
        return elements_of(change.clients, change.client_count).and_then([](std::span<const rasm_rhino_uuid> ids) static {
            return simple_array_of(ids, [](rasm_rhino_uuid id) static { return std::bit_cast<ON_UUID>(id); });
        });
    };
    const auto exists = [&] { return require(properties.SnapshotLookUp(name), Refusal::missing); };
    switch (change.operation) {
    case rasm_rhino_snapshot_operation_save:
        return change.selected_clients != 0U ? clients().and_then([&](const auto& selected) { return require(properties.SaveSnapshot(name, selected), Refusal::declined); })
                                             : require(properties.SaveSnapshot(name), Refusal::declined);
    case rasm_rhino_snapshot_operation_restore:
        return exists().and_then([&] {
            const bool skip_animation = change.animate == 0U;
            const bool skip_warning = change.warn_unsaved == 0U;
            return change.selected_clients != 0U
                       ? clients().and_then([&](const auto& selected) { return require(properties.RestoreSnapshot(name, selected, skip_animation, skip_warning), Refusal::declined); })
                       : require(properties.RestoreSnapshot(name, skip_animation, skip_warning), Refusal::declined);
        });
    case rasm_rhino_snapshot_operation_rename:
        return exists().and_then([&] { return present(key, Refusal::invalid); }).and_then([&](const ON_wString& renamed) { return rename_snapshot(properties, name, renamed); });
    case rasm_rhino_snapshot_operation_delete:
        return exists().and_then([&] { return require(properties.DeleteSnapshot(name), Refusal::declined); });
    case rasm_rhino_snapshot_operation_user_text:
        return exists().and_then([&] { return present(key, Refusal::invalid); }).and_then([&](const ON_wString& label) {
            return require(properties.SnapshotsSetUserString(name, label, value == nullptr ? nullptr : value->Array()), Refusal::declined);
        });
    case rasm_rhino_snapshot_operation_client_enabled:
    case rasm_rhino_snapshot_operation_client_partial:
        return exists().and_then([&] {
            const auto id = std::bit_cast<ON_UUID>(change.client);
            return require(change.operation == rasm_rhino_snapshot_operation_client_enabled ? properties.SnapshotsEnableClient(name, id, change.enabled != 0U)
                                                                                            : properties.SnapshotsEnableClientForPartialRestore(name, id, change.enabled != 0U),
                Refusal::declined);
        });
    }
    return std::unexpected{Refusal::invalid};
}

struct Client_text {
    rasm_rhino_uuid id;
    std::vector<std::uint16_t> name;
    std::vector<std::uint16_t> category;
    bool enabled;
    bool partial;
};

auto snapshot_clients(const CRhinoDocProperties& properties, const ON_wString& name) -> std::expected<std::vector<Client_text>, Refusal> {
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
            return Client_text{.id = std::bit_cast<rasm_rhino_uuid>(id), .name = utf16_of(title), .category = utf16_of(category), .enabled = enabled, .partial = partial};
        }) | std::ranges::to<std::vector>();
    });
}

struct Thumbnail {
    std::vector<std::uint32_t> pixels;
    int width;
    int height;
};

constexpr auto valid_size(long width, long height) noexcept -> bool { return width > 0 && height > 0 && width <= std::numeric_limits<std::int32_t>::max() / height; }

auto snapshot_thumbnail(const CRhinoDocProperties& properties, const ON_wString& name, ON_2iSize size) -> std::expected<Thumbnail, Refusal> {
    CRhinoDib image;
    return require(properties.SnapshotGetThumbnail(name, size, image), Refusal::missing).and_then([&] {
        const auto width = image.Width();
        const auto height = image.Height();
        return require(valid_size(width, height), Refusal::out_of_range).transform([&] {
            auto pixels = std::views::iota(0L, width * height) | std::views::transform([&](long index) {
                int red = 0;
                int green = 0;
                int blue = 0;
                int alpha = 255;
                const bool found = image.GetPixel(index % width, height - 1 - index / width, red, green, blue, alpha);
                return found ? (static_cast<std::uint32_t>(alpha) << 24U) | (static_cast<std::uint32_t>(red) << 16U) | (static_cast<std::uint32_t>(green) << 8U) | static_cast<std::uint32_t>(blue)
                             : 0U;
            }) | std::ranges::to<std::vector>();
            return Thumbnail{.pixels = std::move(pixels), .width = static_cast<int>(width), .height = static_cast<int>(height)};
        });
    });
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
            return require(!name.IsEmpty(), Refusal::invalid).and_then([&] {
                return document_of(document).and_then([&](CRhinoDoc& found) { return change_snapshot(found.Properties(), name, held); });
            });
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
        [=](const ON_wString& named) {
            return snapshot_at(document, named)
                .and_then([&](const CRhinoDocProperties& properties) { return snapshot_clients(properties, named); })
                .transform([&](const std::vector<Client_text>& stored) {
                    const auto rows = stored | std::views::transform([](const Client_text& client) static {
                        return rasm_rhino_snapshot_client{
                            .id = client.id,
                            .name = text_of(client.name),
                            .category = text_of(client.category),
                            .enabled = static_cast<std::uint8_t>(client.enabled),
                            .partial = static_cast<std::uint8_t>(client.partial),
                            .reserved = {},
                        };
                    }) | std::ranges::to<std::vector>();
                    receive(context, rows.data(), rows.size());
                });
        },
        borrowed(static_cast<const ON_wString*>(name)));
}

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_thumbnail_read(
    uint32_t document, const void* name, int32_t width, int32_t height, void* context, void (*receive)(void*, const rasm_rhino_snapshot_thumbnail*)) noexcept {
    return boundary(
        [=](const ON_wString& named) {
            return require(valid_size(width, height), Refusal::out_of_range)
                .and_then([&] { return snapshot_at(document, named); })
                .and_then([&](const CRhinoDocProperties& properties) { return snapshot_thumbnail(properties, named, ON_2iSize{width, height}); })
                .transform([&](const Thumbnail& image) {
                    const rasm_rhino_snapshot_thumbnail result{.pixels = image.pixels.data(), .width = image.width, .height = image.height};
                    receive(context, &result);
                });
        },
        borrowed(static_cast<const ON_wString*>(name)));
}

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_text_read(
    uint32_t document, const void* name, void* context, void (*receive)(void*, const rasm_rhino_snapshot_text* _Nullable, size_t)) noexcept {
    return boundary(
        [=](const ON_wString& named) {
            return snapshot_at(document, named).transform([&](const CRhinoDocProperties& properties) {
                ON_ClassArray<ON_UserString> strings;
                properties.SnapshotsGetUserStrings(named, strings);
                const auto stored =
                    strings | std::views::transform([](const ON_UserString& row) static { return std::array{utf16_of(row.m_key), utf16_of(row.m_string_value)}; }) | std::ranges::to<std::vector>();
                const auto rows =
                    stored | std::views::transform([](const auto& row) static { return rasm_rhino_snapshot_text{.key = text_of(row[0]), .value = text_of(row[1])}; }) | std::ranges::to<std::vector>();
                receive(context, rows.data(), rows.size());
            });
        },
        borrowed(static_cast<const ON_wString*>(name)));
}

}
