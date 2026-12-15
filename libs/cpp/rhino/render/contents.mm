#include "rhino/render/contents.h"

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <bit>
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
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto content_kinds = values::Correspondence{
    values::Row{.encoded = rasm_rhino_content_kind_material, .decoded = CRhRdkContent::Kinds::Material},
    values::Row{.encoded = rasm_rhino_content_kind_environment, .decoded = CRhRdkContent::Kinds::Environment},
    values::Row{.encoded = rasm_rhino_content_kind_texture, .decoded = CRhRdkContent::Kinds::Texture}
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

auto key_of(const rasm_rhino_content_data_key& key) -> std::expected<Data_key, values::Rhino_error> {
    const auto decoded = std::bit_cast<Data_key>(key);
    return values::require(!ON_UuidIsNil(decoded.plugin) && !ON_UuidIsNil(decoded.id), values::Rhino_error::invalid).transform([&] { return decoded; });
}

// --- [SELECTION]

auto with_selector(std::uint32_t document, rasm_rhino_content_kind kind, auto operate) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](CRhinoDoc& doc, CRhRdkContent::Kinds selected) -> std::expected<void, values::Rhino_error> {
            const CRhRdkSdkContentSelector selector{doc, selected};
            return std::invoke(operate, selector);
        },
        values::document_of(document),
        content_kinds.decode(kind));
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

auto with_surface(const rasm_rhino_bake_surface& surface, auto operate) {
    return values::present(CRhinoObject::FromRuntimeSerialNumber(surface.document, surface.object), values::Rhino_error::missing).and_then([&](const CRhinoObject& object) {
        const auto document = object.DocumentRuntimeSerialNumber();
        return values::all(values::require(!object.IsDeleted() && document != 0U, values::Rhino_error::missing),
            values::require(surface.document == 0U || surface.document == document, values::Rhino_error::mismatched))
            .and_then([&] { return values::elements_of(surface.ancestors, surface.ancestor_count); })
            .and_then([&](auto serials) { return read_ancestors(object, serials); })
            .and_then([](const auto& instances) static { return values::simple_array_of(instances, [](const CRhinoInstanceObject& instance) static { return &instance; }); })
            .and_then([&](const ON_SimpleArray<const CRhinoInstanceObject*>& parents) {
                const CRhRdkObjectAncestry ancestry{parents};
                const auto* const material = RhRdkContentAsMaterial(static_cast<const CRhRdkContent*>(surface.material));
                return values::require(surface.material == nullptr || material != nullptr, values::Rhino_error::mismatched).and_then([&] { return std::invoke(operate, object, ancestry, material); });
            });
    });
}

auto bake_texture(const rasm_rhino_bake_request& request, const rasm_rhino_rows& filename) -> std::expected<rasm_rhino_bake_state, values::Rhino_error> {
    const auto channel = ON_Texture::TypeFromUnsigned(request.channel);
    return values::require(channel != ON_Texture::TYPE::no_texture_type && request.width > 0 && request.height > 0, values::Rhino_error::invalid).and_then([&] {
        return with_surface(
            request.surface, [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* material) -> std::expected<rasm_rhino_bake_state, values::Rhino_error> {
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
                    const auto state = canceled ? rasm_rhino_bake_state_canceled : request.asynchronous ? rasm_rhino_bake_state_submitted : rasm_rhino_bake_state_written;
                    values::Text_rows texts;
                    const std::array rows{texts.view(name)};
                    values::deliver(filename, std::span{rows}.first(state == rasm_rhino_bake_state_written ? rows.size() : 0UZ));
                    return state;
                });
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [DATA]

extern "C" rasm_rhino_status rasm_rhino_content_data_register(rasm_rhino_content_data_key key) noexcept {
    return values::boundary([&key] {
        return key_of(key).and_then([](const Data_key& asked) static {
            auto factory = std::make_unique<Data_factory>(asked);
            return values::require(RhRdkAddExtension(factory.get()) && factory.release() != nullptr, values::Rhino_error::declined);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_content_data_read(const void* content, rasm_rhino_content_data_key key, rasm_rhino_rows bytes) noexcept {
    return values::boundary(
        [bytes, asked = std::bit_cast<Data_key>(key)](const CRhRdkContent& target) {
            return values::present(target.CustomUserData(asked.id), values::Rhino_error::missing).and_then([&](const CRhRdkContent::ICustomUserData& data) {
                return values::require(data.PlugInId() == asked.plugin, values::Rhino_error::mismatched).transform([&] {
                    CRhRdkVariant held;
                    data.Write(held);
                    const ON_String text{held.AsString()};
                    values::deliver(bytes, std::string_view{text.Array(), text.UnsignedLength()});
                });
            });
        },
        values::borrowed(static_cast<const CRhRdkContent*>(content)));
}

extern "C" rasm_rhino_status rasm_rhino_content_data_write(const void* content, rasm_rhino_content_data_key key, const uint8_t* _Nullable data, size_t count) noexcept {
    return values::boundary(
        [&](const CRhRdkContent& target) {
            return values::build_from(
                [&](const Data_key& asked, std::span<const std::uint8_t> text) {
                    const auto prior = values::borrowed(target.CustomUserData(asked.id));
                    return values::require(prior.transform([&](const auto& held) { return held.PlugInId() == asked.plugin; }).value_or(true), values::Rhino_error::mismatched).and_then([&] {
                        auto supplied = std::make_unique<Content_data>(asked, ON_wString{text.data(), static_cast<int>(text.size())});
                        CRhRdkContent& edited = target.BeginChange(RhRdkChangeContext::Program);
                        const auto change = boost::scope::make_scope_exit([&] noexcept { values::contain(std::bind_front(&CRhRdkContent::EndChange, &edited)); });
                        return values::require(edited.AttachCustomUserData(supplied.get()) && supplied.release() != nullptr, values::Rhino_error::declined).transform([&] { edited.Changed(); });
                    });
                },
                key_of(key),
                values::require(std::in_range<int>(count) && count != 0U, values::Rhino_error::out_of_range).and_then([&] { return values::elements_of(data, count); }));
        },
        values::borrowed(static_cast<const CRhRdkContent*>(content)));
}

// --- [SELECTION]

extern "C" rasm_rhino_status rasm_rhino_content_selection_read(uint32_t document, rasm_rhino_content_kind kind, rasm_rhino_rows ids) noexcept {
    return values::boundary([=] {
        return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
            return values::filled(CRhRdkInstanceIdArray{}, values::Rhino_error::declined, [&selector](CRhRdkInstanceIdArray& selected) {
                return selector.GetSelection(selected);
            }).transform([&ids](const CRhRdkInstanceIdArray& selected) { values::deliver(ids, selected); });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_content_selection_set(uint32_t document, rasm_rhino_content_kind kind, const rasm_rhino_uuid* _Nullable ids, size_t count) noexcept {
    return values::boundary([=] {
        return values::elements_of(ids, count).and_then([&](std::span<const rasm_rhino_uuid> chosen) {
            return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
                CRhRdkInstanceIdArray selected;
                return values::assign_range(selected, chosen, [](const rasm_rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }).and_then([&] {
                    return values::require(chosen.empty() ? selector.UnselectAllContent() : selector.SetSelection(selected), values::Rhino_error::declined);
                });
            });
        });
    });
}

// --- [BAKING]

extern "C" rasm_rhino_status rasm_rhino_texture_bake_need_read(const rasm_rhino_bake_surface* surface, uint32_t functions, rasm_rhino_uuid renderer, rasm_rhino_bake_need* need) noexcept {
    return values::boundary(
        values::borrowed(need),
        [functions, engine = std::bit_cast<ON_UUID>(renderer)](const rasm_rhino_bake_surface& given) {
            return with_surface(
                given, [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* material) -> std::expected<rasm_rhino_bake_need, values::Rhino_error> {
                    bool double_sided{};
                    const bool needed = RhRdkNeedsTextureBaking(&object, static_cast<eRhRdkBakingFunctions>(functions), double_sided, engine, &ancestry, material);
                    return rasm_rhino_bake_need{.needed = needed, .double_sided = double_sided};
                });
        },
        values::borrowed(surface));
}

extern "C" rasm_rhino_status rasm_rhino_texture_bake(const rasm_rhino_bake_request* request, rasm_rhino_rows filename, rasm_rhino_bake_state* state) noexcept {
    return values::boundary(values::borrowed(state), std::bind_back(bake_texture, filename), values::borrowed(request));
}

}
