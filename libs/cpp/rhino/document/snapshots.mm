#include "snapshots.h"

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

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "documents.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/pixels.hpp"
#include "rhino/text.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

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

auto with_snapshot(std::uint32_t document, const rhino_text& name, std::invocable<CRhinoDocProperties&, const ON_wString&> auto use) {
    return nonempty_text(name).and_then([&](const ON_wString& title) { return snapshot_at(document, title).and_then([&](CRhinoDocProperties& held) { return std::invoke(use, held, title); }); });
}

auto clients_in(const CRhinoDocProperties& properties, const ON_wString& name) -> std::expected<ON_SimpleArray<ON_UUID>, values::Rhino_error> {
    return values::filled(ON_SimpleArray<ON_UUID>{}, values::Rhino_error::declined, [&](ON_SimpleArray<ON_UUID>& clients) { return properties.SnapshotsClients(name, clients); });
}

// --- [EDITS]

auto user_string(ON_wString key, ON_wString value) -> ON_UserString {
    ON_UserString row;
    row.m_key = std::move(key);
    row.m_string_value = std::move(value);
    return row;
}

auto texts_of(const rhino_snapshot_texts& edits) -> std::expected<std::vector<ON_UserString>, values::Rhino_error> {
    return values::elements_of(edits.pairs, edits.count).and_then([](std::span<const rhino_text_pair> pairs) static {
        return traverse(pairs, [](const rhino_text_pair& pair) static {
            return values::build_from([](ON_wString key, std::optional<ON_wString> value) static { return user_string(std::move(key), std::move(value).value_or(ON_wString{})); },
                nonempty_text(pair.key),
                values::decode_optional(pair.value.units == nullptr ? std::nullopt : std::optional<const rhino_text&>{pair.value}, nonempty_text));
        });
    });
}

auto write_texts(std::uint32_t document, CRhinoDocProperties& properties, const ON_wString& name, std::span<const ON_UserString> stated) -> std::expected<void, values::Rhino_error> {
    struct Text_edit {
        std::optional<const ON_wString&> previous;
        std::optional<const ON_wString&> requested;

        auto before() const -> const ON_wString& { return previous ? *previous : ON_wString::EmptyString; }

        auto after() const -> const ON_wString& { return requested ? *requested : before(); }
    };

    ON_ClassArray<ON_UserString> previous;
    properties.SnapshotsGetUserStrings(name, previous);
    const auto by_key = [](const ON_wString& left, const ON_wString& right) static { return left.CompareOrdinal(right, true) < 0; };
    std::map<ON_wString, Text_edit, decltype(by_key)> edits{by_key};
    std::ranges::for_each(previous, [&](const ON_UserString& row) { edits.try_emplace(row.m_key, Text_edit{.previous = row.m_string_value, .requested = std::nullopt}); });
    std::ranges::for_each(stated, [&](const ON_UserString& row) { edits[row.m_key].requested = row.m_string_value; });
    std::erase_if(edits, [](const auto& row) static { return row.second.before().CompareOrdinal(row.second.after(), false) == 0; });
    const auto writes = edits | std::views::transform([](const auto& row) static { return user_string(row.first, row.second.after()); }) | std::ranges::to<std::vector>();
    const auto rollback = edits | std::views::transform([](const auto& row) static { return user_string(row.first, row.second.before()); }) | std::ranges::to<std::vector>();
    const auto apply = [&](int count) {
        auto restore = boost::scope::make_scope_exit([&] noexcept {
            values::contain([&] {
                auto open = borrowed(CRhinoDoc::FromRuntimeSerialNumber(document)) | std::views::filter([](const CRhinoDoc& doc) static { return !doc.IsClosing(); });
                std::ranges::for_each(open, [&](CRhinoDoc& doc) { doc.Properties().SnapshotsSetUserStrings(name, count, rollback.data(), true); });
            });
        });
        return values::require(properties.SnapshotsSetUserStrings(name, count, writes.data(), true) == count, values::Rhino_error::declined).transform([&] { restore.set_active(false); });
    };
    return writes.empty() ? std::expected<void, values::Rhino_error>{} : values::bounded_count<int>(writes.size()).and_then(apply);
}

auto edit_snapshot(std::uint32_t document, const rhino_text& name, const rhino_snapshot_edit& edit) -> std::expected<void, values::Rhino_error> {
    return values::visit_enumerator(edit.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_snapshot_edit_kind_texts>) {
                return texts_of(edit.data.texts).and_then([&](const std::vector<ON_UserString>& stated) {
                    return with_snapshot(document, name, [&](CRhinoDocProperties& held, const ON_wString& title) { return write_texts(document, held, title, stated); });
                });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_edit_kind_client_data>) {
                const auto& stated = edit.data.client_data;
                return values::elements_of(stated.data, stated.length).and_then([&](std::span<const std::uint8_t> bytes) {
                    ON_Buffer buffer;
                    return values::require(bytes.empty() || buffer.Write(bytes.size(), bytes.data()) == bytes.size(), values::Rhino_error::out_of_memory).and_then([&] {
                        return with_snapshot(document, name, [&](CRhinoDocProperties& held, const ON_wString& title) {
                            return values::require(held.SnapshotsSetClientData(title, std::bit_cast<ON_UUID>(stated.client), buffer), values::Rhino_error::declined);
                        });
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_edit_kind_client_partial_restore>) {
                const auto& stated = edit.data.client_partial_restore;
                return with_snapshot(document, name, [&stated](CRhinoDocProperties& held, const ON_wString& title) {
                    return values::require(held.SnapshotsEnableClientForPartialRestore(title, std::bit_cast<ON_UUID>(stated.client), stated.partial), values::Rhino_error::declined);
                });
            }
        });
}

}

extern "C" rhino_status rhino_snapshot_edit_apply(uint32_t document, rhino_text name, const rhino_snapshot_edit* edit) noexcept {
    return values::boundary([document, &name](const rhino_snapshot_edit& stated) { return edit_snapshot(document, name, stated); }, borrowed(edit));
}

// --- [READS]

namespace {

auto client_rows(const CRhinoDocProperties& properties, const ON_wString& name, values::Text_rows& texts) -> std::expected<std::vector<rhino_snapshot_client>, values::Rhino_error> {
    return clients_in(properties, name).and_then([&](const ON_SimpleArray<ON_UUID>& clients) {
        return traverse(clients, [&](const ON_UUID& id) {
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

constexpr auto valid_size(long width, long height) noexcept -> bool { return width > 0 && height > 0 && width <= std::numeric_limits<std::int32_t>::max() / height; }

}

extern "C" rhino_status rhino_snapshot_clients_read(uint32_t document, rhino_text name, rhino_rows clients) noexcept {
    return values::boundary(
        [document, &name](const rhino_rows& receiver) {
            values::Text_rows texts;
            return with_snapshot(document, name, [&texts](const CRhinoDocProperties& held, const ON_wString& title) {
                return client_rows(held, title, texts);
            }).transform([&receiver](const std::vector<rhino_snapshot_client>& rows) { values::deliver(receiver, rows); });
        },
        values::receiver_of(clients));
}

extern "C" rhino_status rhino_snapshot_client_data_read(uint32_t document, rhino_text name, rhino_uuid client, rhino_rows bytes) noexcept {
    return values::boundary(
        [document, &name, id = std::bit_cast<ON_UUID>(client)](const rhino_rows& receiver) {
            return with_snapshot(document, name, [&id](const CRhinoDocProperties& held, const ON_wString& title) {
                return client_bytes(held, title, id);
            }).transform([&receiver](const std::vector<std::uint8_t>& read) { values::deliver(receiver, read); });
        },
        values::receiver_of(bytes));
}

extern "C" rhino_status rhino_snapshot_thumbnail_read(uint32_t document, rhino_text name, int32_t width, int32_t height, rhino_rows pixels) noexcept {
    return values::boundary(
        [document, &name, width, height](const rhino_rows& receiver) {
            CRhinoDib image;
            return values::require(valid_size(width, height), values::Rhino_error::out_of_range)
                .and_then([&] {
                    return with_snapshot(document, name, [&](const CRhinoDocProperties& held, const ON_wString& title) {
                        return values::require(held.SnapshotGetThumbnail(title, ON_2iSize{width, height}, image), values::Rhino_error::missing);
                    });
                })
                .and_then([&] {
                    return values::read_dib_pixels(image, rhino_pixel_format_bgra8, [&receiver](const rhino_pixels& read) {
                        return values::require(valid_size(read.region.width, read.region.height), values::Rhino_error::out_of_range).transform([&] {
                            values::deliver(receiver, std::views::single(read));
                        });
                    });
                });
        },
        values::receiver_of(pixels));
}

extern "C" rhino_status rhino_snapshot_view_read(uint32_t document, rhino_text name, void* view) noexcept {
    return values::boundary(
        [document, &name](ON_3dmView& target) {
            return with_snapshot(
                document, name, [&target](const CRhinoDocProperties& held, const ON_wString& title) { return values::require(held.SnapshotsGetView(title, target), values::Rhino_error::missing); });
        },
        borrowed(static_cast<ON_3dmView*>(view)));
}

}
