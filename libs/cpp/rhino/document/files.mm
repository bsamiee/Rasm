#include "rhino/document/files.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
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

namespace rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto write_states = values::Correspondence{
    values::Row{.encoded = rhino_write_state_idle, .decoded = CRhinoFileWriteOptions::kNotWriting},
    values::Row{.encoded = rhino_write_state_writing, .decoded = CRhinoFileWriteOptions::kWriteInProgress},
    values::Row{.encoded = rhino_write_state_succeeded, .decoded = CRhinoFileWriteOptions::kWriteSucceeded},
    values::Row{.encoded = rhino_write_state_failed, .decoded = CRhinoFileWriteOptions::kWriteFailed}
};

constexpr std::array write_setters{
    values::Row{.encoded = rhino_write_flags_textures, .decoded = &CRhinoFileWriteOptions::SetIncludeTextures},
    values::Row{.encoded = rhino_write_flags_temporary_file, .decoded = &CRhinoFileWriteOptions::SetUseTemporaryFileAndRename},
    values::Row{.encoded = rhino_write_flags_autosave, .decoded = &CRhinoFileWriteOptions::SetIsAutosave}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WRITES]

auto write_facts(const CRhinoFileWriteOptions& options, values::Text_rows& texts) -> std::expected<rhino_document_write, values::Rhino_error> {
    const bool selected = options.SelectedObjectFilter() || options.SelectedSubobjectFilter();
    const bool autosave = options.IsAutosave();
    const bool saves_document = !selected && (autosave ? options.FileTypeIs3dm() : options.FileTypeIsComplete3dm() && options.UpdateDocumentPath());
    const auto destination = options.ClipboardIsDestination()      ? rhino_write_destination_clipboard
                             : options.TemplateFileIsDestination() ? rhino_write_destination_template
                             : saves_document                      ? rhino_write_destination_document
                                                                   : rhino_write_destination_export;
    ON_wString path;
    const bool located = options.GetDestinationFileName(path) || options.GetFileName(path);
    const auto* const description = options.WriteFailedReasonDescription();
    return values::present(write_states.encode(options.WriteState()), values::Rhino_error::unsupported).transform([&](rhino_write_state state) {
        return rhino_document_write{
            .file_type = std::bit_cast<rhino_uuid>(options.FileTypeId()),
            .path = located ? texts.view(path) : rhino_text{},
            .reason = description == nullptr ? rhino_text{} : texts.view(std::wstring_view{description}),
            .destination = destination,
            .state = state,
            .file_type_index = options.FileTypeIndex(),
            .failure = options.WriteFailedReason(),
            .autosave = autosave,
            .selected = selected,
            .batch = options.UseBatchMode(),
            .reserved = {}
        };
    });
}

auto write_file(const CRhinoFileWriteOptions& options, const ON_wString& target, rhino_write_flags stated, rhino_write_flags chosen, CRhinoDoc& found, values::Text_rows& texts)
    -> std::expected<rhino_file_write, values::Rhino_error> {
    CRhinoFileWriteOptions staged{options};
    return values::each(write_setters | std::views::filter([stated](const auto& setter) { return magic_enum::enum_flags_test(stated, setter.encoded); }),
        [&](const auto& setter) { return values::require(std::invoke(setter.decoded, staged, magic_enum::enum_flags_test(chosen, setter.encoded)), values::Rhino_error::invalid); })
        .and_then([&] {
            ON_UUID format = ON_nil_uuid;
            unsigned int index = 0U;
            const bool has_exporter = CRhinoFileWriteOptions::GetFileTypeIdAndIndexFromFileName(target, format, index) && !ON_UuidIsNil(format);
            const bool selected = staged.SelectedObjectFilter() || staged.SelectedSubobjectFilter();
            return values::require(
                (!has_exporter || staged.SetFileTypeIdAndIndex(format, index)) && staged.SetFileName(target) && (!selected || !staged.UpdateDocumentPath() || staged.SetUpdateDocumentPath(false)),
                values::Rhino_error::invalid);
        })
        .and_then([&] {
            // Rhino writes the document setting into the 3dm independently of the bitmap payload.
            auto& properties = found.Properties();
            const auto prior = properties.IOSettings();
            const bool change = magic_enum::enum_flags_test(stated, rhino_write_flags_textures) && prior.SaveTextures() != staged.IncludeTextures();
            const auto restore = boost::scope::make_scope_exit([&] noexcept { properties.SetIOSettings(prior); }, change);
            if (change) {
                auto settings = prior;
                settings.SetSaveTextures(staged.IncludeTextures());
                properties.SetIOSettings(settings);
            }
            CRhinoFileWriteOptions actual;
            const bool accepted = found.WriteFile(std::move(staged), actual);
            return write_facts(actual, texts).transform([accepted](const rhino_document_write& facts) { return rhino_file_write{.facts = facts, .accepted = accepted, .reserved = {}}; });
        });
}

// --- [LINKS]

auto look_of(const ON_Layer& layer) -> rhino_layer_look {
    return {.color = {.argb = values::argb_of(layer.Color()) | 0xFF000000U}, .linetype_index = layer.LinetypeIndex(), .visible = layer.IsVisible(), .reserved = {}};
}

auto definition_index(const CRhinoInstanceDefinitionTable& table, rhino_uuid id) -> std::expected<int, values::Rhino_error> {
    const int found = table.FindInstanceDefinition(std::bit_cast<ON_UUID>(id), true);
    return found >= 0 ? std::expected<int, values::Rhino_error>{found} : std::unexpected{values::Rhino_error::missing};
}

auto reference_settings(const CRhinoInstanceDefinition& definition, std::span<const rhino_uuid> path) -> std::optional<const ON_ReferencedComponentSettings&> {
    return std::ranges::fold_left(path, values::borrowed(definition.LinkedIdefReferenceComponentSettings()), [](auto parent, rhino_uuid id) static {
        return parent.and_then([id](const ON_ReferencedComponentSettings& held) { return values::borrowed(held.NestedLinkedIdefSettings(std::bit_cast<ON_UUID>(id))); });
    });
}

auto linked_layers(const CRhinoDoc& doc, std::span<const rhino_uuid> path, rhino_uuid id) -> std::expected<std::vector<rhino_linked_layer>, values::Rhino_error> {
    const auto& table = doc.m_instance_definition_table;
    return definition_index(table, id).and_then([&table](int index) { return values::present(table[index], values::Rhino_error::missing); }).and_then([&](const CRhinoInstanceDefinition& definition) {
        const auto settings = reference_settings(definition, path);
        return values::require(settings.has_value() || path.empty(), values::Rhino_error::missing).transform([&] {
            return settings
                   | std::views::transform([&doc](const ON_ReferencedComponentSettings& held) {
                         return values::live_rows<&CRhinoLayerTable::LayerCount>(doc.m_layer_table) | std::views::transform([&held](const ON_Layer& current) {
                             return values::borrowed(held.FindReferenceFileLayer(current.Id())).transform([&current](const ON_Layer& original) {
                                 return rhino_linked_layer{.id = std::bit_cast<rhino_uuid>(current.Id()), .authored = look_of(original), .current = look_of(current)};
                             });
                         }) | std::views::join;
                     })
                   | std::views::join
                   | std::ranges::to<std::vector>();
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_documents_read(rhino_documents* documents) noexcept {
    return values::boundary(values::borrowed(documents), [] static {
        return values::require_main_thread().transform(
            [] static { return rhino_documents{.modeless = CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), .target = CRhinoDoc::TargetDocSerialNumber()}; });
    });
}

extern "C" rhino_status rhino_document_write_read(uint32_t document, rhino_rows write) noexcept {
    return values::boundary(
        [document](const rhino_rows& receiver) {
            values::Text_rows texts;
            return document_at(document)
                .and_then([](const CRhinoDoc& found) static { return values::present(found.WriteFileInProgress(), values::Rhino_error::missing); })
                .and_then([&texts](const CRhinoFileWriteOptions& options) { return write_facts(options, texts); })
                .transform([&receiver](const rhino_document_write& facts) { values::deliver(receiver, std::views::single(facts)); });
        },
        values::receiver_of(write));
}

extern "C" rhino_status rhino_document_file_write(const rhino_write_request* request, rhino_rows write) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver, const rhino_write_request& asked) static {
            values::Text_rows texts;
            return values::build_from(std::bind_back(write_file, std::ref(texts)),
                values::present(static_cast<const CRhinoFileWriteOptions*>(asked.options), values::Rhino_error::invalid),
                values::wide_text(asked.target),
                values::flag_set_of(asked.stated),
                values::flag_set_of(asked.values),
                document_at(asked.document))
                .transform([&receiver](const rhino_file_write& written) { values::deliver(receiver, std::views::single(written)); });
        },
        values::receiver_of(write),
        values::borrowed(request));
}

extern "C" rhino_status rhino_linked_layers_read(uint32_t document, rhino_uuid definition, const rhino_uuid* _Nullable nested, size_t count, rhino_rows layers) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::build_from(std::bind_back(linked_layers, definition), document_at(document), values::elements_of(nested, count)).transform([&receiver](const auto& rows) {
                values::deliver(receiver, rows);
            });
        },
        values::receiver_of(layers));
}

extern "C" rhino_status rhino_block_keep(uint32_t document, rhino_uuid definition, const rhino_text* _Nullable name) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [definition](CRhinoDoc& found, const std::optional<ON_wString>& kept) {
                auto& table = found.m_instance_definition_table;
                return definition_index(table, definition).and_then([&](int index) {
                    return values::require(table.PromoteTenuousInstanceDefinition(index, kept ? kept->Array() : nullptr), values::Rhino_error::declined);
                });
            },
            document_at(document),
            values::decode_optional(values::borrowed(name), values::wide_text));
    });
}

}
