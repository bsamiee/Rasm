#include "rhino/render/contents.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <climits>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>

#include "rhino/events/events.h"
#include "rhino/render/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto requirement_contexts = values::Correspondence{
    values::Row{.encoded = rhino_requirement_context_interface, .decoded = IAutoUIExtraRequirements::SetContext::UI},
    values::Row{.encoded = rhino_requirement_context_drop, .decoded = IAutoUIExtraRequirements::SetContext::Drop},
    values::Row{.encoded = rhino_requirement_context_program, .decoded = IAutoUIExtraRequirements::SetContext::Program}
};

// --- [MODELS] --------------------------------------------------------------------------

struct Data_key {
    ON_UUID plugin;
    ON_UUID id;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Content_data final : public CRhRdkContent::ICustomUserData {
public:
    Content_data(const Data_key& key, ON_wString value)
        : key_{key}, value_{std::move(value)} {}

    auto PlugInId() const -> const UUID& override { return key_.plugin; }

    auto CustomUserDataId() const -> const UUID& override { return key_.id; }

    auto Write(CRhRdkVariant& value) const -> void override { value.SetValue(value_); }

    auto Read(const CRhRdkVariant& value) -> void override { value_ = value.AsString(); }

private:
    Data_key key_;
    ON_wString value_;
};

class Data_factory final : public CRhRdkContent::CCustomUserDataFactory {
public:
    explicit Data_factory(const Data_key& key)
        : key_{key} {}

    auto PlugInId() const -> UUID override { return key_.plugin; }

    auto CustomUserDataId() const -> UUID override { return key_.id; }

    auto NewCustomUserData() const -> CRhRdkContent::ICustomUserData* override { return std::make_unique<Content_data>(key_, ON_wString{}).release(); }

private:
    Data_key key_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DATA]

auto key_of(const rhino_content_data_key& key) -> std::expected<Data_key, values::Rhino_error> {
    return values::require_main_thread().and_then([&key] {
        return values::filled(std::bit_cast<Data_key>(key), values::Rhino_error::invalid, [](const Data_key& decoded) static { return !ON_UuidIsNil(decoded.plugin) && !ON_UuidIsNil(decoded.id); });
    });
}

auto with_data(const CRhRdkContent& target, const rhino_content_data_key& key, auto use) {
    return key_of(key).and_then([&](const Data_key& asked) {
        const auto prior = values::borrowed(target.CustomUserData(asked.id));
        return values::require(!prior || prior->PlugInId() == asked.plugin, values::Rhino_error::mismatched).and_then([&] { return std::invoke(use, asked, prior); });
    });
}

// --- [REQUIREMENTS]

auto variant_of(const rhino_variant& given) -> std::expected<CRhRdkVariant, values::Rhino_error> {
    const auto built = [](const auto&... arguments) static { return std::expected<CRhRdkVariant, values::Rhino_error>{std::in_place, arguments...}; };
    const auto& components = given.values;
    return values::visit_enumerator(given.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_variant_kind_null>) { return built(); },
            [&](magic_enum::enum_constant<rhino_variant_kind_bool>) { return built(components[0] != 0.0); },
            [&](magic_enum::enum_constant<rhino_variant_kind_integer>) {
                return values::require(components[0] == std::trunc(components[0]) && components[0] >= double{INT_MIN} && components[0] <= double{INT_MAX}, values::Rhino_error::invalid).transform([&] {
                    return CRhRdkVariant{static_cast<int>(components[0])};
                });
            },
            [&](magic_enum::enum_constant<rhino_variant_kind_float>) { return built(static_cast<float>(components[0])); },
            [&](magic_enum::enum_constant<rhino_variant_kind_double>) { return built(components[0]); },
            [&](magic_enum::enum_constant<rhino_variant_kind_color>) {
                return built(ON_4fColor{static_cast<float>(components[0]), static_cast<float>(components[1]), static_cast<float>(components[2]), static_cast<float>(components[3])});
            },
            [&](magic_enum::enum_constant<rhino_variant_kind_vector2>) { return built(ON_2dVector{components[0], components[1]}); },
            [&](magic_enum::enum_constant<rhino_variant_kind_vector3>) { return built(ON_3dVector{components[0], components[1], components[2]}); },
            [&](magic_enum::enum_constant<rhino_variant_kind_string>) { return values::terminated_text(given.text).transform([](const ON_wString& text) static { return CRhRdkVariant{text}; }); },
            [&](magic_enum::enum_constant<rhino_variant_kind_uuid>) { return built(std::bit_cast<ON_UUID>(given.id)); },
            [&](magic_enum::enum_constant<rhino_variant_kind_matrix>) { return built(std::bit_cast<ON_Xform>(given.values)); },
            [&](magic_enum::enum_constant<rhino_variant_kind_time>) { return built(static_cast<time_t>(given.time)); },
            [&](magic_enum::enum_constant<rhino_variant_kind_buffer>) {
                return values::elements_of(given.bytes, given.count).transform([](std::span<const std::uint8_t> bytes) static { return CRhRdkVariant{bytes.data(), bytes.size()}; });
            },
            [&](magic_enum::enum_constant<rhino_variant_kind_point4>) { return built(ON_4dPoint{components[0], components[1], components[2], components[3]}); }
        });
}

// --- [SELECTION]

auto with_selector(std::uint32_t document, rhino_content_kind kind, auto operate) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](CRhinoDoc& doc, CRhRdkContent::Kinds selected) {
            return require_rdk(values::Rhino_error::declined).and_then([&] { return std::invoke(operate, CRhRdkSdkContentSelector{doc, selected}); });
        },
        values::require_main_thread().and_then([document] { return values::document_of(document); }),
        content_kinds.decode(kind).and_then(
            [](CRhRdkContent::Kinds decoded) static { return values::filled(decoded, values::Rhino_error::invalid, [](auto selected) static { return selected != CRhRdkContent::Kinds::Unset; }); }));
}

// --- [BAKING]

auto read_ancestors(const CRhinoObject& object, std::span<const std::uint32_t> serials) {
    return values::traverse(serials, [document = object.DocumentRuntimeSerialNumber()](std::uint32_t serial) {
        return values::present(CRhinoInstanceObject::Cast(CRhinoObject::FromRuntimeSerialNumber(document, serial)), values::Rhino_error::missing)
            .and_then([document](const CRhinoInstanceObject& instance) {
                return values::all(
                    values::require(!instance.IsDeleted(), values::Rhino_error::missing), values::require(instance.DocumentRuntimeSerialNumber() == document, values::Rhino_error::mismatched))
                    .transform([&] { return std::cref(instance); });
            });
    }).and_then([&object](auto instances) {
        const auto contains_next = [&](std::size_t index) {
            const CRhinoObject& child = index + 1U == instances.size() ? object : instances[index + 1U].get();
            const auto definition = values::borrowed(instances[index].get().InstanceDefinition());
            return child.IsInstanceDefinitionGeometry() && definition && !definition->IsDeleted() && definition->IsInstanceGeometryId(child.ModelObjectId());
        };
        const bool valid = instances.empty() ? !object.IsInstanceDefinitionGeometry()
                                             : !instances.front().get().IsInstanceDefinitionGeometry() && std::ranges::all_of(std::views::indices(instances.size()), contains_next);
        return values::require(valid, values::Rhino_error::mismatched).transform([&] { return std::move(instances); });
    });
}

auto with_surface(const rhino_bake_surface& surface, auto operate) {
    const auto found =
        values::require_main_thread().and_then([&surface] { return values::present(CRhinoObject::FromRuntimeSerialNumber(surface.document, surface.object), values::Rhino_error::missing); });
    return found.and_then([&](const CRhinoObject& object) {
        const auto document = object.DocumentRuntimeSerialNumber();
        return values::all(values::require(!object.IsDeleted() && document != 0U, values::Rhino_error::missing),
            values::require(surface.document == 0U || surface.document == document, values::Rhino_error::mismatched))
            .and_then([&] { return values::elements_of(surface.ancestors, surface.ancestor_count); })
            .and_then([&](auto serials) { return read_ancestors(object, serials); })
            .and_then([](const auto& instances) static { return values::simple_array_of(instances, [](const CRhinoInstanceObject& instance) static { return &instance; }); })
            .and_then([&](const ON_SimpleArray<const CRhinoInstanceObject*>& parents) {
                return require_rdk(values::Rhino_error::declined).and_then([&] {
                    const CRhRdkObjectAncestry ancestry{parents};
                    const auto* const material = RhRdkContentAsMaterial(static_cast<const CRhRdkContent*>(surface.material));
                    return values::require(surface.material == nullptr || material != nullptr, values::Rhino_error::mismatched).and_then([&] {
                        return std::invoke(operate, object, ancestry, material);
                    });
                });
            });
    });
}

auto bake_texture(const rhino_bake_request& request, const rhino_rows& filename) -> std::expected<rhino_bake_state, values::Rhino_error> {
    const auto channel = ON_Texture::TypeFromUnsigned(request.channel);
    return values::require(channel != ON_Texture::TYPE::no_texture_type && request.width > 0 && request.height > 0, values::Rhino_error::invalid).and_then([&] {
        return with_surface(
            request.surface, [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* material) -> std::expected<rhino_bake_state, values::Rhino_error> {
                ON_wString name;
                bool canceled{};
                const bool baked = RhRdkBakeTextureCancellable(&object,
                    ancestry.CompleteTransform(),
                    channel,
                    request.front,
                    ON_2iSize{request.width, request.height},
                    name,
                    request.asynchronous,
                    request.allow_cancel,
                    canceled,
                    &ancestry,
                    material);
                return values::require(canceled || (baked && (request.asynchronous || !name.IsEmpty())), values::Rhino_error::declined).transform([&] {
                    const auto state = canceled ? rhino_bake_state_canceled : request.asynchronous ? rhino_bake_state_submitted : rhino_bake_state_written;
                    values::Text_rows texts;
                    const std::array rows{texts.view(name)};
                    values::deliver(filename, std::span{rows}.first(state == rhino_bake_state_written ? rows.size() : 0UZ));
                    return state;
                });
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_content_discard(void* content) noexcept {
    return values::boundary(
        [](CRhRdkContent& held) static {
            return values::require_main_thread().and_then([&] { return values::require(held.IsTopLevel() && !held.IsOwnedByDocument(), values::Rhino_error::declined); }).transform([&] {
                CRhRdkContent::UninitializeAndDelete(&held);
            });
        },
        values::borrowed(static_cast<CRhRdkContent*>(content)));
}

// --- [DATA]

extern "C" rhino_status rhino_content_data_register(rhino_content_data_key key) noexcept {
    return values::boundary([&key] {
        return key_of(key).and_then([](const Data_key& asked) static {
            return require_rdk(values::Rhino_error::declined).and_then([&asked] {
                return values::require(RhRdkAddExtension(std::make_unique<Data_factory>(asked).release()), values::Rhino_error::declined);
            });
        });
    });
}

extern "C" rhino_status rhino_content_data_read(const void* content, rhino_content_data_key key, rhino_rows bytes) noexcept {
    return values::boundary(
        [&key](const CRhRdkContent& target, const rhino_rows& receiver) {
            return with_data(target, key, [&receiver](const Data_key&, auto prior) {
                return values::present(prior, values::Rhino_error::missing).transform([&receiver](const CRhRdkContent::ICustomUserData& data) {
                    CRhRdkVariant held;
                    data.Write(held);
                    const ON_String text{held.AsString()};
                    values::deliver(receiver, std::string_view{text.Array(), text.UnsignedLength()});
                });
            });
        },
        values::borrowed(static_cast<const CRhRdkContent*>(content)),
        values::receiver_of(bytes));
}

extern "C" rhino_status rhino_content_data_write(const void* content, rhino_content_data_key key, const uint8_t* _Nullable data, size_t count) noexcept {
    return values::boundary(
        [&](const CRhRdkContent& target) {
            return with_data(target, key, [&](const Data_key& asked, auto) {
                return values::require(std::in_range<int>(count) && count != 0U, values::Rhino_error::out_of_range)
                    .and_then([&] { return values::elements_of(data, count); })
                    .and_then([&](std::span<const std::uint8_t> text) {
                        auto supplied = std::make_unique<Content_data>(asked, ON_wString{text.data(), static_cast<int>(text.size())});
                        const CRhRdkContent::Change<CRhRdkContent> edited{target, RhRdkChangeContext::Program};
                        return values::require(edited().AttachCustomUserData(supplied.get()) && supplied.release() != nullptr, values::Rhino_error::declined).transform([&] { edited().Changed(); });
                    });
            });
        },
        values::borrowed(static_cast<const CRhRdkContent*>(content)));
}

// --- [REQUIREMENTS]

extern "C" rhino_status rhino_content_requirement_write(void* content, rhino_text parameter, rhino_text requirement, const rhino_variant* value, rhino_requirement_context context) noexcept {
    return values::boundary(
        [&](CRhRdkContent& target, const rhino_variant& given) {
            return values::require_main_thread().and_then([&] {
                return values::build_from(
                    [&target](const ON_wString& name, const ON_wString& extra, const CRhRdkVariant& held, IAutoUIExtraRequirements::SetContext set) {
                        return values::require(!name.IsEmpty() && !extra.IsEmpty(), values::Rhino_error::invalid).and_then([&] {
                            return values::require(target.SetExtraRequirementParameter(name.Array(), extra.Array(), held, set), values::Rhino_error::declined);
                        });
                    },
                    values::terminated_text(parameter),
                    values::terminated_text(requirement),
                    variant_of(given),
                    requirement_contexts.decode(context));
            });
        },
        values::borrowed(static_cast<CRhRdkContent*>(content)),
        values::borrowed(value));
}

// --- [SERIALIZERS]

extern "C" rhino_status rhino_content_serializer_read(rhino_text extension, bool* registered) noexcept {
    return values::boundary(values::borrowed(registered), [&extension] {
        return values::require_main_thread().and_then([&extension] { return values::terminated_text(extension); }).and_then([](const ON_wString& suffix) static {
            return values::require(!suffix.IsEmpty(), values::Rhino_error::invalid).and_then([] { return require_rdk(values::Rhino_error::declined); }).transform([&] {
                return RhRdkContentIOPlugIns().Find(suffix) != nullptr;
            });
        });
    });
}

// --- [SELECTION]

extern "C" rhino_status rhino_content_selection_read(uint32_t document, rhino_content_kind kind, rhino_rows ids) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
                return values::filled(CRhRdkInstanceIdArray{}, values::Rhino_error::declined, [&selector](CRhRdkInstanceIdArray& selected) {
                    return selector.GetSelection(selected);
                }).transform([&receiver](const CRhRdkInstanceIdArray& selected) { values::deliver(receiver, selected); });
            });
        },
        values::receiver_of(ids));
}

extern "C" rhino_status rhino_content_selection_set(uint32_t document, rhino_content_kind kind, const rhino_uuid* _Nullable ids, size_t count) noexcept {
    return values::boundary([=] {
        return values::elements_of(ids, count).and_then([&](std::span<const rhino_uuid> chosen) {
            return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
                CRhRdkInstanceIdArray selected;
                return values::assign_range(selected, chosen, [](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }).and_then([&] {
                    return values::require(chosen.empty() ? selector.UnselectAllContent() : selector.SetSelection(selected), values::Rhino_error::declined);
                });
            });
        });
    });
}

// --- [BAKING]

extern "C" rhino_status rhino_texture_bake_need_read(const rhino_bake_surface* surface, uint32_t functions, rhino_uuid renderer, rhino_bake_need* need) noexcept {
    return values::boundary(
        values::borrowed(need),
        [functions, engine = std::bit_cast<ON_UUID>(renderer)](const rhino_bake_surface& given) {
            return with_surface(given, [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* material) -> std::expected<rhino_bake_need, values::Rhino_error> {
                bool double_sided{};
                const bool needed = RhRdkNeedsTextureBaking(&object, static_cast<eRhRdkBakingFunctions>(functions), double_sided, engine, &ancestry, material);
                return rhino_bake_need{.needed = needed, .double_sided = double_sided};
            });
        },
        values::borrowed(surface));
}

extern "C" rhino_status rhino_texture_bake(const rhino_bake_request* request, rhino_rows filename, rhino_bake_state* state) noexcept {
    return values::boundary(values::borrowed(state), bake_texture, values::borrowed(request), values::receiver_of(filename));
}

// --- [ENGINES]

extern "C" rhino_status rhino_universal_render_engine_read(rhino_uuid* id) noexcept {
    return values::boundary(values::borrowed(id), [] static { return std::expected<rhino_uuid, values::Rhino_error>{std::bit_cast<rhino_uuid>(uuidUniversalRenderEngine)}; });
}

}
