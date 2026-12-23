#include "rhino/document/snapshots.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto nonempty_text(const rhino_text& text) -> std::expected<ON_wString, values::Rhino_error> {
    return values::require(text.count != 0U, values::Rhino_error::invalid).and_then([&text] { return values::terminated_text(text); });
}

auto snapshot_at(std::uint32_t serial, const ON_wString& name) -> std::expected<std::reference_wrapper<CRhinoDocProperties>, values::Rhino_error> {
    return document_at(serial).and_then([&name](CRhinoDoc& doc) {
        auto& properties = doc.Properties();
        return values::present(properties.SnapshotLookUp(name) ? &properties : nullptr, values::Rhino_error::missing);
    });
}

auto clients_in(const CRhinoDocProperties& properties, const ON_wString& name) -> std::expected<ON_SimpleArray<ON_UUID>, values::Rhino_error> {
    return values::filled(ON_SimpleArray<ON_UUID>{}, values::Rhino_error::declined, [&](ON_SimpleArray<ON_UUID>& clients) { return properties.SnapshotsClients(name, clients); });
}

// --- [CHANGES]

auto user_string(ON_wString key, ON_wString value) -> ON_UserString {
    ON_UserString row;
    row.m_key = std::move(key);
    row.m_string_value = std::move(value);
    return row;
}

auto texts_of(const rhino_snapshot_texts& edits) -> std::expected<std::vector<ON_UserString>, values::Rhino_error> {
    return values::elements_of(edits.pairs, edits.count).and_then([](std::span<const rhino_text_pair> pairs) static {
        return values::traverse(pairs, [](const rhino_text_pair& pair) static {
            return values::build_from([](ON_wString key, std::optional<ON_wString> value) static { return user_string(std::move(key), std::move(value).value_or(ON_wString{})); },
                nonempty_text(pair.key),
                values::decode_optional(pair.value.units == nullptr ? std::nullopt : std::optional<const rhino_text&>{pair.value}, nonempty_text));
        });
    });
}

auto write_texts(std::uint32_t document, CRhinoDocProperties& properties, const ON_wString& name, std::span<const ON_UserString> stated, bool replaces) -> std::expected<void, values::Rhino_error> {
    struct Text_edit {
        std::optional<const ON_wString&> previous;
        std::optional<const ON_wString&> requested;

        auto before() const -> const ON_wString& { return previous ? *previous : ON_wString::EmptyString; }

        auto after(bool replaces) const -> const ON_wString& { return requested ? *requested : replaces ? ON_wString::EmptyString : before(); }
    };

    ON_ClassArray<ON_UserString> previous;
    properties.SnapshotsGetUserStrings(name, previous);
    const auto by_key = [](const ON_wString& left, const ON_wString& right) static { return left.CompareOrdinal(right, true) < 0; };
    std::map<ON_wString, Text_edit, decltype(by_key)> edits{by_key};
    std::ranges::for_each(previous, [&](const ON_UserString& row) { edits.try_emplace(row.m_key, Text_edit{.previous = row.m_string_value, .requested = std::nullopt}); });
    std::ranges::for_each(stated, [&](const ON_UserString& row) { edits[row.m_key].requested = row.m_string_value; });
    auto changed = edits | std::views::filter([replaces](const auto& row) { return row.second.before().CompareOrdinal(row.second.after(replaces), false) != 0; });
    const auto writes = changed | std::views::transform([replaces](const auto& row) { return user_string(row.first, row.second.after(replaces)); }) | std::ranges::to<std::vector>();
    const auto rollback = changed | std::views::transform([](const auto& row) static { return user_string(row.first, row.second.before()); }) | std::ranges::to<std::vector>();
    const auto apply = [&](int count) {
        auto restore = boost::scope::make_scope_exit([&] noexcept {
            values::contain([&] {
                auto open = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document)) | std::views::filter([](const CRhinoDoc& doc) static { return !doc.IsClosing(); });
                std::ranges::for_each(open, [&](CRhinoDoc& doc) { doc.Properties().SnapshotsSetUserStrings(name, count, rollback.data(), true); });
            });
        });
        return values::require(properties.SnapshotsSetUserStrings(name, count, writes.data(), true) == count, values::Rhino_error::declined).transform([&] { restore.set_active(false); });
    };
    return writes.empty() ? std::expected<void, values::Rhino_error>{} : values::bounded_count<int>(writes.size()).and_then(apply);
}

auto change_snapshot(std::uint32_t document, const ON_wString& name, const rhino_snapshot_change& change) -> std::expected<void, values::Rhino_error> {
    const auto accepted = [](bool changed) static { return values::require(changed, values::Rhino_error::declined); };
    const auto on_snapshot = [&](std::invocable<CRhinoDocProperties&> auto act) { return snapshot_at(document, name).and_then(act); };
    return values::visit_enumerator(change.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_texts>) {
                const auto& stated = change.data.texts;
                return texts_of(stated).and_then([&](const auto& edits) { return on_snapshot([&](CRhinoDocProperties& held) { return write_texts(document, held, name, edits, stated.replaces); }); });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_client_data>) {
                const auto& stated = change.data.client_data;
                return values::elements_of(stated.data, stated.length).and_then([&](std::span<const std::uint8_t> bytes) {
                    ON_Buffer buffer;
                    return values::require(bytes.empty() || buffer.Write(bytes.size(), bytes.data()) == bytes.size(), values::Rhino_error::out_of_memory).and_then([&] {
                        return on_snapshot([&](CRhinoDocProperties& held) { return accepted(held.SnapshotsSetClientData(name, std::bit_cast<ON_UUID>(stated.client), buffer)); });
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_client_partial_restore>) {
                const auto& stated = change.data.client_partial_restore;
                return on_snapshot([&](CRhinoDocProperties& held) { return accepted(held.SnapshotsEnableClientForPartialRestore(name, std::bit_cast<ON_UUID>(stated.client), stated.partial)); });
            }
        });
}

}

extern "C" rhino_status rhino_snapshot_change_apply(uint32_t document, const rhino_snapshot_change* change) noexcept {
    return values::boundary(
        [document](const rhino_snapshot_change& asked) { return nonempty_text(asked.name).and_then([&](const ON_wString& name) { return change_snapshot(document, name, asked); }); },
        values::borrowed(change));
}

// --- [READS]

namespace {

auto client_rows(const CRhinoDocProperties& properties, const ON_wString& name, values::Text_rows& texts) -> std::expected<std::vector<rhino_snapshot_client>, values::Rhino_error> {
    return clients_in(properties, name).and_then([&](const ON_SimpleArray<ON_UUID>& clients) {
        return values::traverse(clients, [&](const ON_UUID& id) {
            ON_wString title;
            ON_wString category;
            bool enabled = false;
            bool partial = false;
            properties.SnapshotsClientName(id, title);
            properties.SnapshotsClientCategory(id, category);
            properties.SnapshotsIsClientEnabled(name, id, enabled);
            properties.SnapshotsIsClientEnabledForPartialRestore(name, id, partial);
            return values::build_from(
                [&](rhino_text encoded_title, rhino_text encoded_category) {
                    return rhino_snapshot_client{.id = std::bit_cast<rhino_uuid>(id), .name = encoded_title, .category = encoded_category, .enabled = enabled, .partial = partial, .reserved = {}};
                },
                texts.try_view(title),
                texts.try_view(category));
        });
    });
}

auto client_bytes(const CRhinoDocProperties& properties, const ON_wString& name, const ON_UUID& client) -> std::expected<std::vector<std::uint8_t>, values::Rhino_error> {
    ON_Buffer buffer;
    const auto read = [&] {
        return values::filled(std::vector<std::uint8_t>(buffer.Size()), values::Rhino_error::declined, [&buffer](std::vector<std::uint8_t>& bytes) {
            return bytes.empty() || (buffer.SeekFromStart(0) && buffer.Read(bytes.size(), bytes.data()) == bytes.size());
        });
    };
    return properties.SnapshotsClientData(name, client, buffer) ? read() : clients_in(properties, name).and_then([&](const ON_SimpleArray<ON_UUID>& clients) {
        return std::expected<std::vector<std::uint8_t>, values::Rhino_error>{std::unexpected{std::ranges::contains(clients, client) ? values::Rhino_error::declined : values::Rhino_error::missing}};
    });
}

auto view_in(std::uint32_t document, const rhino_text& name) -> std::expected<ON_3dmView, values::Rhino_error> {
    return nonempty_text(name).and_then([document](const ON_wString& title) {
        return snapshot_at(document, title).and_then([&title](const CRhinoDocProperties& properties) {
            return values::filled(ON_3dmView{}, values::Rhino_error::missing, [&properties, &title](ON_3dmView& view) { return properties.SnapshotsGetView(title, view); });
        });
    });
}

constexpr auto valid_size(long width, long height) noexcept -> bool { return width > 0 && height > 0 && width <= std::numeric_limits<std::int32_t>::max() / height; }

}

extern "C" rhino_status rhino_snapshot_read(uint32_t document, const rhino_snapshot_request* request, rhino_rows rows) noexcept {
    return values::boundary(
        [document](const rhino_rows& receiver, const rhino_snapshot_request& asked) {
            return nonempty_text(asked.name).and_then([&](const ON_wString& name) {
                values::Text_rows texts;
                const auto snapshot = snapshot_at(document, name);
                return values::visit_enumerator(asked.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rhino_snapshot_read_kind_clients>) {
                            return snapshot.and_then([&](const CRhinoDocProperties& properties) { return client_rows(properties, name, texts); }).transform([&receiver](const auto& clients) {
                                values::deliver(receiver, clients);
                            });
                        },
                        [&](magic_enum::enum_constant<rhino_snapshot_read_kind_client_data>) {
                            return snapshot.and_then([&](const CRhinoDocProperties& properties) { return client_bytes(properties, name, std::bit_cast<ON_UUID>(asked.client)); })
                                .transform([&receiver](const auto& bytes) { values::deliver(receiver, bytes); });
                        },
                        [&](magic_enum::enum_constant<rhino_snapshot_read_kind_thumbnail>) {
                            CRhinoDib image;
                            return values::require(valid_size(asked.width, asked.height), values::Rhino_error::out_of_range)
                                .and_then([&snapshot] { return snapshot; })
                                .and_then([&](const CRhinoDocProperties& properties) {
                                    return values::require(properties.SnapshotGetThumbnail(name, ON_2iSize{asked.width, asked.height}, image), values::Rhino_error::missing);
                                })
                                .and_then([&] {
                                    return values::read_dib_pixels(
                                        image,
                                        [&](const rhino_pixels& pixels) {
                                            return values::require(valid_size(pixels.region.width, pixels.region.height), values::Rhino_error::out_of_range).transform([&] {
                                                values::deliver(receiver, std::views::single(pixels));
                                            });
                                        },
                                        rhino_pixel_format_bgra8);
                                });
                        }
                    });
            });
        },
        values::receiver_of(rows),
        values::borrowed(request));
}

extern "C" rhino_status rhino_snapshot_camera_read(uint32_t document, rhino_text name, void* viewport) noexcept {
    return values::boundary([document, name](ON_Viewport& camera) { return view_in(document, name).transform([&camera](const ON_3dmView& view) { camera = view.m_vp; }); },
        values::borrowed(static_cast<ON_Viewport*>(viewport)));
}

extern "C" rhino_status rhino_snapshot_view_read(uint32_t document, rhino_text name, void* view) noexcept {
    return values::boundary(
        [document, name](ON_3dmView& target) { return view_in(document, name).transform([&target](const ON_3dmView& found) { target = found; }); }, values::borrowed(static_cast<ON_3dmView*>(view)));
}

}
