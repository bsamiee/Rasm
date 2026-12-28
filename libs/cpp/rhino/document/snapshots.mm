#include "snapshots.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "documents.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/text.hpp"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::filled;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto nonempty_text(const rhino_text& text) -> std::expected<ON_wString, values::Rhino_error> {
    return require(text.count != 0U, values::Rhino_error::invalid).and_then([&text] { return values::terminated_text(text); });
}

auto snapshot_at(std::uint32_t serial, const ON_wString& name) -> std::expected<std::reference_wrapper<CRhinoDocProperties>, values::Rhino_error> {
    return document_at(serial).and_then([&name](CRhinoDoc& doc) {
        auto& properties = doc.Properties();
        return present(properties.SnapshotLookUp(name) ? &properties : nullptr, values::Rhino_error::missing);
    });
}

auto with_snapshot(std::uint32_t document, const rhino_text& name, std::invocable<CRhinoDocProperties&, const ON_wString&> auto use) {
    return nonempty_text(name).and_then([&](const ON_wString& title) { return snapshot_at(document, title).and_then([&](CRhinoDocProperties& held) { return std::invoke(use, held, title); }); });
}

auto clients_in(const CRhinoDocProperties& properties, const ON_wString& name) -> std::expected<ON_SimpleArray<ON_UUID>, values::Rhino_error> {
    return filled(ON_SimpleArray<ON_UUID>{}, values::Rhino_error::declined, [&](ON_SimpleArray<ON_UUID>& clients) { return properties.SnapshotsClients(name, clients); });
}

// --- [EDITS]

auto edit_snapshot(std::uint32_t document, const rhino_text& name, const rhino_snapshot_edit& edit) -> std::expected<void, values::Rhino_error> {
    return values::visit_enumerator(edit.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_snapshot_edit_kind_client_data>) {
                const auto& stated = edit.data.client_data;
                return values::elements_of(stated.data, stated.length).and_then([&](std::span<const std::uint8_t> bytes) {
                    ON_Buffer buffer;
                    return require(bytes.empty() || buffer.Write(bytes.size(), bytes.data()) == bytes.size(), values::Rhino_error::out_of_memory).and_then([&] {
                        return with_snapshot(document, name, [&](CRhinoDocProperties& held, const ON_wString& title) {
                            return require(held.SnapshotsSetClientData(title, std::bit_cast<ON_UUID>(stated.client), buffer), values::Rhino_error::declined);
                        });
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_edit_kind_client_partial_restore>) {
                const auto& stated = edit.data.client_partial_restore;
                return with_snapshot(document, name, [&stated](CRhinoDocProperties& held, const ON_wString& title) {
                    return require(held.SnapshotsEnableClientForPartialRestore(title, std::bit_cast<ON_UUID>(stated.client), stated.partial), values::Rhino_error::declined);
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
            return build_from(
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
        return filled(std::vector<std::uint8_t>(buffer.Size()), values::Rhino_error::declined, [&buffer](std::vector<std::uint8_t>& bytes) {
            return bytes.empty() || (buffer.SeekFromStart(0) && buffer.Read(bytes.size(), bytes.data()) == bytes.size());
        });
    };
    return properties.SnapshotsClientData(name, client, buffer) ? read() : clients_in(properties, name).and_then([&](const ON_SimpleArray<ON_UUID>& clients) {
        return std::expected<std::vector<std::uint8_t>, values::Rhino_error>{std::unexpected{std::ranges::contains(clients, client) ? values::Rhino_error::declined : values::Rhino_error::missing}};
    });
}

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

extern "C" rhino_status rhino_snapshot_view_read(uint32_t document, rhino_text name, ON_3dmView* view) noexcept {
    return values::boundary(
        [document, &name](ON_3dmView& target) {
            return with_snapshot(
                document, name, [&target](const CRhinoDocProperties& held, const ON_wString& title) { return require(held.SnapshotsGetView(title, target), values::Rhino_error::missing); });
        },
        borrowed(view));
}

// --- [TABLE]

namespace {

constexpr ON_UUID snapshots_plug_in{0x73B88F43U, 0xC32CU, 0x4306U, {0x93U, 0xB5U, 0x1DU, 0x00U, 0x82U, 0xFFU, 0xFEU, 0xE8U}};

auto with_table(std::uint32_t document, std::invocable<CRhinoPlugIn&, CRhinoDoc&> auto use) -> std::expected<void, values::Rhino_error> {
    return document_at(document).and_then([&use](CRhinoDoc& doc) {
        return present(CRhinoPlugIn::GetLoadedPlugIn(snapshots_plug_in), values::Rhino_error::missing)
            .and_then([](const CRhinoPlugInRecord& record) static { return present(record.PlugIn(), values::Rhino_error::missing); })
            .and_then([&](CRhinoPlugIn& keeper) { return std::invoke(use, keeper, doc); });
    });
}

}

extern "C" rhino_status rhino_snapshots_read(uint32_t document, rhino_rows bytes) noexcept {
    return values::boundary(
        [document](const rhino_rows& receiver) {
            return with_table(document, [&receiver](CRhinoPlugIn& keeper, CRhinoDoc& doc) {
                ON_Write3dmBufferArchive archive{0U, 0U, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
                return require(keeper.WriteDocument(doc, archive, CRhinoFileWriteOptions{}) != 0, values::Rhino_error::failed)
                    .and_then([&archive] { return values::elements_of(static_cast<const std::uint8_t*>(archive.Buffer()), archive.SizeOfArchive()); })
                    .transform([&receiver](std::span<const std::uint8_t> written) { values::deliver(receiver, written); });
            });
        },
        values::receiver_of(bytes));
}

extern "C" rhino_status rhino_snapshots_write(uint32_t document, const uint8_t* _Nullable bytes, size_t count) noexcept {
    return values::boundary([=] {
        return require(count != 0UZ, values::Rhino_error::invalid).and_then([=] { return values::elements_of(bytes, count); }).and_then([document](std::span<const std::uint8_t> held) {
            return with_table(document, [held](CRhinoPlugIn& keeper, CRhinoDoc& doc) {
                ON_Read3dmBufferArchive archive{held.size(), held.data(), false, ON_BinaryArchive::CurrentArchiveVersion(), ON::Version()};
                CRhinoFileReadOptions options;
                options.SetMode(CRhinoFileReadOptions::ModeFlag::OpenMode, true);
                return require(keeper.ReadDocument(doc, archive, options) != 0, values::Rhino_error::declined);
            });
        });
    });
}

}
