#include "rhino/document/snapshots/reads.h"

#include <magic_enum/magic_enum.hpp>

#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <string_view>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/pixels.h"
#include "rhino/values/pixels.hpp"
#include "rhino/values/rows.h"
#include "rhino/values/text.h"
#include "rhino/values/text.hpp"

namespace rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto snapshot_at(std::uint32_t serial, const ON_wString& name) -> std::expected<std::reference_wrapper<const CRhinoDocProperties>, values::Rhino_error> {
    return values::document_of(serial).and_then([&name](const CRhinoDoc& found) {
        const auto& properties = found.Properties();
        return values::require(!name.IsEmpty() && properties.SnapshotLookUp(name), values::Rhino_error::missing).transform([&] { return std::cref(properties); });
    });
}

auto client_rows(const CRhinoDocProperties& properties, const ON_wString& name, values::Text_rows& texts) -> std::expected<std::vector<rasm_rhino_snapshot_client>, values::Rhino_error> {
    ON_SimpleArray<ON_UUID> clients;
    return values::require(properties.SnapshotsClients(name, clients), values::Rhino_error::declined).transform([&] {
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
                .name = texts.view(std::wstring_view{title.Array(), title.UnsignedLength()}),
                .category = texts.view(std::wstring_view{category.Array(), category.UnsignedLength()}),
                .enabled = enabled,
                .partial = partial,
                .reserved = {}
            };
        }) | std::ranges::to<std::vector>();
    });
}

constexpr auto valid_size(long width, long height) noexcept -> bool { return width > 0 && height > 0 && width <= std::numeric_limits<std::int32_t>::max() / height; }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_snapshot_read(uint32_t document, const rasm_rhino_snapshot_request* request, rasm_rhino_rows rows) noexcept {
    return values::boundary(
        [document, rows](const rasm_rhino_snapshot_request& asked) {
            return values::wide_text(asked.name).and_then([&](const ON_wString& name) {
                values::Text_rows texts;
                const auto snapshot = snapshot_at(document, name);
                return values::visit_enumerator(asked.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rasm_rhino_snapshot_read_kind_clients>) {
                            return snapshot.and_then([&](const CRhinoDocProperties& properties) { return client_rows(properties, name, texts); }).transform([&rows](const auto& clients) {
                                values::deliver(rows, clients);
                            });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_snapshot_read_kind_client_data>) {
                            ON_Buffer buffer;
                            return snapshot
                                .and_then([&](const CRhinoDocProperties& properties) {
                                    return values::require(properties.SnapshotsClientData(name, std::bit_cast<ON_UUID>(asked.client), buffer), values::Rhino_error::missing);
                                })
                                .and_then([&] {
                                    std::vector<std::uint8_t> bytes(buffer.Size());
                                    return values::require(buffer.SeekFromStart(0) && buffer.Read(bytes.size(), bytes.data()) == bytes.size(), values::Rhino_error::failed).transform([&] {
                                        values::deliver(rows, bytes);
                                    });
                                });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_snapshot_read_kind_texts>) {
                            return snapshot.transform([&](const CRhinoDocProperties& properties) {
                                ON_ClassArray<ON_UserString> strings;
                                properties.SnapshotsGetUserStrings(name, strings);
                                values::deliver(rows, strings | std::views::transform([&texts](const ON_UserString& held) {
                                    return rasm_rhino_text_pair{
                                        .key = texts.view(std::wstring_view{held.m_key.Array(), held.m_key.UnsignedLength()}),
                                        .value = texts.view(std::wstring_view{held.m_string_value.Array(), held.m_string_value.UnsignedLength()})
                                    };
                                }) | std::ranges::to<std::vector>());
                            });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_snapshot_read_kind_thumbnail>) {
                            CRhinoDib image;
                            return values::require(valid_size(asked.width, asked.height), values::Rhino_error::out_of_range)
                                .and_then([&snapshot] { return snapshot; })
                                .and_then([&](const CRhinoDocProperties& properties) {
                                    return values::require(properties.SnapshotGetThumbnail(name, ON_2iSize{asked.width, asked.height}, image), values::Rhino_error::missing);
                                })
                                .and_then([&image] { return values::require(valid_size(image.Width(), image.Height()), values::Rhino_error::out_of_range); })
                                .and_then([&image] { return values::pixels_of(image); })
                                .transform([&rows](const rasm_rhino_pixels& pixels) { values::deliver(rows, std::views::single(pixels)); });
                        }
                    });
            });
        },
        values::borrowed(request));
}

extern "C" rasm_rhino_status rasm_rhino_snapshot_camera_read(uint32_t document, rasm_rhino_text name, void* viewport) noexcept {
    return values::boundary(
        [document, name](ON_Viewport& camera) {
            return values::wide_text(name).and_then([&](const ON_wString& named) {
                return snapshot_at(document, named).and_then([&](const CRhinoDocProperties& properties) {
                    ON_3dmView view;
                    return values::require(properties.SnapshotsGetView(named, view), values::Rhino_error::missing).transform([&] { camera = view.m_vp; });
                });
            });
        },
        values::borrowed(static_cast<ON_Viewport*>(viewport)));
}

}
