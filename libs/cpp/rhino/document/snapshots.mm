#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <expected>
#include <functional>
#include <limits>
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

struct Client_row {
    rasm_rhino_uuid id;
    Text_pool::Slice name;
    Text_pool::Slice category;
    bool enabled;
    bool partial;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto require_snapshot(const CRhinoDocProperties& properties, const ON_wString& name) -> std::expected<void, Refusal> {
    return require(!name.IsEmpty() && properties.SnapshotLookUp(name), Refusal::missing);
}

auto snapshot_at(std::uint32_t serial, const ON_wString& name) -> std::expected<std::reference_wrapper<const CRhinoDocProperties>, Refusal> {
    return document_of(serial).and_then([&name](const CRhinoDoc& found) {
        const auto& properties = found.Properties();
        return require_snapshot(properties, name).transform([&] { return std::cref(properties); });
    });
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

auto for_clients(const rasm_rhino_snapshot_change& change, std::predicate<> auto every, std::predicate<const ON_SimpleArray<ON_UUID>&> auto selected) -> std::expected<void, Refusal> {
    return change.selected_clients == 0U
               ? require(std::invoke(every), Refusal::declined)
               : elements_of(change.clients, change.client_count)
                     .and_then([](std::span<const rasm_rhino_uuid> ids) static { return simple_array_of(ids, [](rasm_rhino_uuid id) static { return std::bit_cast<ON_UUID>(id); }); })
                     .and_then([&](const ON_SimpleArray<ON_UUID>& ids) { return require(std::invoke(selected, ids), Refusal::declined); });
}

constexpr Correspondence snapshot_changes{
    Row{
        .encoded = rasm_rhino_snapshot_operation_save,
        .decoded = +[](CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) static -> std::expected<void, Refusal> {
            return for_clients(change, [&] { return properties.SaveSnapshot(name); }, [&](const ON_SimpleArray<ON_UUID>& clients) { return properties.SaveSnapshot(name, clients); });
        },
    },
    Row{
        .encoded = rasm_rhino_snapshot_operation_restore,
        .decoded = +[](CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) static -> std::expected<void, Refusal> {
            const bool skip_animation = change.animate == 0U;
            const bool skip_warning = change.warn_unsaved == 0U;
            return require_snapshot(properties, name).and_then([&] {
                return for_clients(
                    change,
                    [&] { return properties.RestoreSnapshot(name, skip_animation, skip_warning); },
                    [&](const ON_SimpleArray<ON_UUID>& clients) { return properties.RestoreSnapshot(name, clients, skip_animation, skip_warning); });
            });
        },
    },
    Row{
        .encoded = rasm_rhino_snapshot_operation_rename,
        .decoded = +[](CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) static -> std::expected<void, Refusal> {
            return require_snapshot(properties, name).and_then([&] { return present(static_cast<const ON_wString*>(change.key), Refusal::invalid); }).and_then([&](const ON_wString& renamed) {
                return rename_snapshot(properties, name, renamed);
            });
        },
    },
    Row{
        .encoded = rasm_rhino_snapshot_operation_delete,
        .decoded = +[](CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change&) static -> std::expected<void, Refusal> {
            return require_snapshot(properties, name).and_then([&] { return require(properties.DeleteSnapshot(name), Refusal::declined); });
        },
    },
    Row{
        .encoded = rasm_rhino_snapshot_operation_user_text,
        .decoded = +[](CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) static -> std::expected<void, Refusal> {
            const auto* const value = static_cast<const ON_wString*>(change.value);
            return require_snapshot(properties, name).and_then([&] { return present(static_cast<const ON_wString*>(change.key), Refusal::invalid); }).and_then([&](const ON_wString& label) {
                return require(properties.SnapshotsSetUserString(name, label, value == nullptr ? nullptr : value->Array()), Refusal::declined);
            });
        },
    },
    Row{
        .encoded = rasm_rhino_snapshot_operation_client_enabled,
        .decoded = +[](CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) static -> std::expected<void, Refusal> {
            return require_snapshot(properties, name).and_then([&] {
                return require(properties.SnapshotsEnableClient(name, std::bit_cast<ON_UUID>(change.client), change.enabled != 0U), Refusal::declined);
            });
        },
    },
    Row{
        .encoded = rasm_rhino_snapshot_operation_client_partial,
        .decoded = +[](CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) static -> std::expected<void, Refusal> {
            return require_snapshot(properties, name).and_then([&] {
                return require(properties.SnapshotsEnableClientForPartialRestore(name, std::bit_cast<ON_UUID>(change.client), change.enabled != 0U), Refusal::declined);
            });
        },
    },
};

static_assert(snapshot_changes.rows.size() == magic_enum::enum_count<rasm_rhino_snapshot_operation>());

auto client_rows(const CRhinoDocProperties& properties, const ON_wString& name, Text_pool& pool) -> std::expected<std::vector<Client_row>, Refusal> {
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
            return Client_row{.id = std::bit_cast<rasm_rhino_uuid>(id), .name = pool.add(title), .category = pool.add(category), .enabled = enabled, .partial = partial};
        }) | std::ranges::to<std::vector>();
    });
}

constexpr auto valid_size(long width, long height) noexcept -> bool { return width > 0 && height > 0 && width <= std::numeric_limits<std::int32_t>::max() / height; }

auto opaque_pixel(const CRhinoDib& image, long column, long row) -> std::uint32_t {
    int red{};
    int green{};
    int blue{};
    return image.GetPixel(column, row, red, green, blue)
               ? 0xFF000000U | (static_cast<std::uint32_t>(red) << 16U) | (static_cast<std::uint32_t>(green) << 8U) | static_cast<std::uint32_t>(blue)
               : 0U;
}

auto read_pixels(const CRhinoDib& image, std::span<std::uint32_t> pixels) -> void {
    const auto width = static_cast<std::size_t>(image.Width());
    const auto height = static_cast<std::size_t>(image.Height());
    const auto stride = static_cast<std::size_t>(image.ScanWidth());
    const auto* const bits = image.ComponentOrder() == CRhinoDib::ComponentOrders::BGRA && image.ColorDepth() == 32 ? image.FindDIBBits() : nullptr;
    std::ranges::for_each(std::views::indices(height), [&](std::size_t row) {
        const auto source = height - 1U - row;
        const auto line = pixels.subspan(row * width, width);
        bits != nullptr ? static_cast<void>(std::memcpy(line.data(), bits + source * stride, line.size_bytes()))
                        : static_cast<void>(std::ranges::transform(
                              std::views::indices(width), line.begin(), [&](std::size_t column) { return opaque_pixel(image, static_cast<long>(column), static_cast<long>(source)); }));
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
                return build_from([&](CRhinoDoc& found, auto change_to) { return change_to(found.Properties(), name, held); }, document_of(document), snapshot_changes.decode(held.operation));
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
        [=](auto& deliver, const ON_wString& named) {
            Text_pool pool;
            return snapshot_at(document, named)
                .and_then([&](const CRhinoDocProperties& properties) { return client_rows(properties, named, pool); })
                .transform([&](const std::vector<Client_row>& clients) {
                    const auto rows = clients | std::views::transform([&pool](const Client_row& client) {
                        return rasm_rhino_snapshot_client{
                            .id = client.id,
                            .name = pool.text_of(client.name),
                            .category = pool.text_of(client.category),
                            .enabled = static_cast<std::uint8_t>(client.enabled),
                            .partial = static_cast<std::uint8_t>(client.partial),
                            .reserved = {},
                        };
                    }) | std::ranges::to<std::vector>();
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
                .transform([&] {
                    const auto count = static_cast<std::size_t>(image.Width() * image.Height());
                    const auto pixels = std::make_unique_for_overwrite<std::uint32_t[]>(count);
                    read_pixels(image, {pixels.get(), count});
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
                Text_pool pool;
                const auto slices =
                    strings | std::views::transform([&pool](const ON_UserString& row) { return std::pair{pool.add(row.m_key), pool.add(row.m_string_value)}; }) | std::ranges::to<std::vector>();
                const auto rows = slices
                                  | std::views::transform([&pool](const auto& row) { return rasm_rhino_snapshot_text{.key = pool.text_of(row.first), .value = pool.text_of(row.second)}; })
                                  | std::ranges::to<std::vector>();
                deliver(context, rows.data(), rows.size());
            });
        },
        borrowed(receive),
        borrowed(static_cast<const ON_wString*>(name)));
}

}
