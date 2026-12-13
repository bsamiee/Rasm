#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/render/render.h"
#include "rhino/render/state.hpp"

namespace rasm::rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto content_kinds = Correspondence{
    Row{.encoded = rasm_rhino_content_kind_material, .decoded = CRhRdkContent::Kinds::Material},
    Row{.encoded = rasm_rhino_content_kind_environment, .decoded = CRhRdkContent::Kinds::Environment},
    Row{.encoded = rasm_rhino_content_kind_texture, .decoded = CRhRdkContent::Kinds::Texture},
};

// --- [SERVICES] ------------------------------------------------------------------------

class Content_data final : public CRhRdkContent::ICustomUserData {
public:
    Content_data(ON_UUID plugin, ON_UUID key, ON_wString value)
        : plugin_{plugin}, key_{key}, value_{std::move(value)} {}

    auto PlugInId() const -> const UUID& override { return plugin_; }

    auto CustomUserDataId() const -> const UUID& override { return key_; }

    auto Write(CRhRdkVariant& value) const -> void override { value.SetValue(value_); }

    auto Read(const CRhRdkVariant& value) -> void override { value_ = value.AsString(); }

private:
    ON_UUID plugin_;
    ON_UUID key_;
    ON_wString value_;
};

class Data_factory final : public CRhRdkContent::CCustomUserDataFactory {
public:
    Data_factory(ON_UUID plugin, ON_UUID key)
        : plugin_{plugin}, key_{key} {}

    auto PlugInId() const -> UUID override { return plugin_; }

    auto CustomUserDataId() const -> UUID override { return key_; }

    auto NewCustomUserData() const -> CRhRdkContent::ICustomUserData* override { return std::make_unique<Content_data>(plugin_, key_, ON_wString{}).release(); }

private:
    ON_UUID plugin_;
    ON_UUID key_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto with_selector(std::uint32_t document, rasm_rhino_content_kind kind, auto operate) -> std::expected<void, Refusal> {
    return build_from(
        [&](CRhinoDoc& doc, CRhRdkContent::Kinds selected) -> std::expected<void, Refusal> {
            const CRhRdkSdkContentSelector selector{doc, selected};
            return std::invoke(operate, selector);
        },
        present(CRhinoDoc::FromRuntimeSerialNumber(document), Refusal::missing),
        content_kinds.decode(kind));
}

auto read_ancestors(const CRhinoObject& object, std::span<const std::uint32_t> serials) {
    return decode_each(serials, [document = object.DocumentRuntimeSerialNumber()](std::uint32_t serial) {
        return present(CRhinoInstanceObject::Cast(CRhinoObject::FromRuntimeSerialNumber(document, serial)), Refusal::missing).and_then([document](const CRhinoInstanceObject& instance) {
            return all(require(!instance.IsDeleted(), Refusal::missing), require(instance.DocumentRuntimeSerialNumber() == document, Refusal::mismatched)).transform([&] {
                return std::cref(instance);
            });
        });
    }).and_then([&object](auto instances) {
        const auto contains_next = [&](std::size_t index) {
            const CRhinoObject& child = index + 1U == instances.size() ? object : instances[index + 1U].get();
            const auto definition = borrowed(instances[index].get().InstanceDefinition());
            return child.IsInstanceDefinitionGeometry() && definition && !definition->IsDeleted() && definition->IsInstanceGeometryId(child.ModelObjectId());
        };
        const bool valid = instances.empty() ? !object.IsInstanceDefinitionGeometry()
                                             : !instances.front().get().IsInstanceDefinitionGeometry() && std::ranges::all_of(std::views::indices(instances.size()), contains_next);
        return require(valid, Refusal::mismatched).transform([&] { return std::move(instances); });
    });
}

auto with_surface(const rasm_rhino_bake_surface& surface, auto operate) {
    return present(CRhinoObject::FromRuntimeSerialNumber(surface.document, surface.object), Refusal::missing).and_then([&](const CRhinoObject& object) {
        const auto document = object.DocumentRuntimeSerialNumber();
        return all(require(!object.IsDeleted() && document != 0U, Refusal::missing), require(surface.document == 0U || surface.document == document, Refusal::mismatched))
            .and_then([&] { return elements_of(surface.ancestors, surface.ancestor_count); })
            .and_then([&](auto serials) { return read_ancestors(object, serials); })
            .and_then([&](const auto& instances) {
                CRhRdkObjectAncestry ancestry;
                std::ranges::for_each(instances, [&ancestry](const CRhinoInstanceObject& instance) { ancestry += &instance; });
                const auto* const material = RhRdkContentAsMaterial(static_cast<const CRhRdkContent*>(surface.material));
                return all(require(ancestry.Ancestry().UnsignedCount() == instances.size(), Refusal::out_of_memory), require(surface.material == nullptr || material != nullptr, Refusal::mismatched))
                    .and_then([&] { return std::invoke(operate, object, ancestry, material); });
            });
    });
}

auto bake_texture(const rasm_rhino_bake_request& request, ON_wString& path) -> std::expected<rasm_rhino_bake_state, Refusal> {
    const auto channel = ON_Texture::TypeFromUnsigned(request.channel);
    return require(channel != ON_Texture::TYPE::no_texture_type && request.width > 0 && request.height > 0, Refusal::invalid).and_then([&] {
        return with_surface(request.surface, [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* material) -> std::expected<rasm_rhino_bake_state, Refusal> {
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
            return require(canceled || (baked && (request.asynchronous || !name.IsEmpty())), Refusal::declined).transform([&] {
                path = canceled ? ON_wString{} : std::move(name);
                return canceled ? rasm_rhino_bake_state_canceled : request.asynchronous ? rasm_rhino_bake_state_submitted : rasm_rhino_bake_state_written;
            });
        });
    });
}

}

// --- [LIFETIME] ------------------------------------------------------------------------

State::State(std::uint32_t first_pool)
    : pauses_{first_pool} {}

State::~State() = default;

auto State::pause(std::int32_t expected_changes, bool wait_cursor) -> std::expected<rasm_rhino_handle, Refusal> {
    return all(require(::RhinoIsMainThread(), Refusal::declined), require(expected_changes >= -1, Refusal::out_of_range)).and_then([&] {
        return pauses_.add([&](rasm_rhino_handle) { return std::make_unique<CRhRdkDisplayUpdate>(expected_changes, wait_cursor); });
    });
}

auto State::release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal> {
    return handle.pool != pauses_.serial() ? std::expected<void, Refusal>{std::unexpect, Refusal::mismatched}
                                           : require(::RhinoIsMainThread(), Refusal::declined).and_then([&] { return pauses_.remove(handle); });
}

// --- [CONTENT] -------------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_content_data_register(rasm_rhino_uuid plugin, rasm_rhino_uuid key) noexcept {
    return boundary([owner = std::bit_cast<ON_UUID>(plugin), id = std::bit_cast<ON_UUID>(key)] {
        return require(!ON_UuidIsNil(owner) && !ON_UuidIsNil(id), Refusal::invalid).and_then([&] {
            auto factory = std::make_unique<Data_factory>(owner, id);
            return require(RhRdkAddExtension(factory.get()), Refusal::declined).transform([&] { const auto _ = factory.release(); });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_content_data_read(const void* content, rasm_rhino_uuid plugin, rasm_rhino_uuid key, void* value) noexcept {
    return boundary(
        [owner = std::bit_cast<ON_UUID>(plugin), id = std::bit_cast<ON_UUID>(key)](const CRhRdkContent& target, ON_wString& text) {
            return present(target.CustomUserData(id), Refusal::declined).and_then([&](const CRhRdkContent::ICustomUserData& data) {
                return require(data.PlugInId() == owner, Refusal::mismatched).transform([&] {
                    CRhRdkVariant held;
                    data.Write(held);
                    text = held.AsString();
                });
            });
        },
        borrowed(static_cast<const CRhRdkContent*>(content)),
        borrowed(static_cast<ON_wString*>(value)));
}

extern "C" rasm_rhino_status rasm_rhino_content_data_write(const void* content, rasm_rhino_uuid plugin, rasm_rhino_uuid key, const uint8_t* data, size_t count) noexcept {
    return boundary(
        [=, owner = std::bit_cast<ON_UUID>(plugin), id = std::bit_cast<ON_UUID>(key)](const CRhRdkContent& target) {
            const auto held = borrowed(target.CustomUserData(id));
            return all(require(!ON_UuidIsNil(owner) && !ON_UuidIsNil(id), Refusal::invalid),
                require(std::in_range<int>(count) && count != 0U, Refusal::out_of_range),
                require(held.transform([&](const auto& prior) { return prior.PlugInId() == owner; }).value_or(true), Refusal::mismatched))
                .and_then([&] { return elements_of(data, count); })
                .and_then([&](std::span<const std::uint8_t> text) {
                    auto supplied = std::make_unique<Content_data>(owner, id, ON_wString{text.data(), static_cast<int>(text.size())});
                    CRhRdkContent& edited = target.BeginChange(RhRdkChangeContext::Program);
                    const auto change = boost::scope::make_scope_exit([&] noexcept { contain(std::bind_front(&CRhRdkContent::EndChange, &edited)); });
                    return require(edited.AttachCustomUserData(supplied.get()), Refusal::declined).transform([&] {
                        const auto _ = supplied.release();
                        edited.Changed();
                    });
                });
        },
        borrowed(static_cast<const CRhRdkContent*>(content)));
}

extern "C" rasm_rhino_status rasm_rhino_content_selection_read(uint32_t document, rasm_rhino_content_kind kind, void* contents) noexcept {
    return boundary(
        [=](ON_SimpleArray<ON_UUID>& result) {
            return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
                CRhRdkInstanceIdArray selected;
                return require(selector.GetSelection(selected), Refusal::declined).and_then([&] { return require(assign_range(result, selected), Refusal::out_of_memory); });
            });
        },
        borrowed(static_cast<ON_SimpleArray<ON_UUID>*>(contents)));
}

extern "C" rasm_rhino_status rasm_rhino_content_selection_set(uint32_t document, rasm_rhino_content_kind kind, const void* contents) noexcept {
    return boundary(
        [=](const ON_SimpleArray<ON_UUID>& ids) {
            return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
                CRhRdkInstanceIdArray selected;
                return ids.Count() == 0 ? require(selector.UnselectAllContent(), Refusal::declined)
                                        : require(assign_range(selected, ids), Refusal::out_of_memory).and_then([&] { return require(selector.SetSelection(selected), Refusal::declined); });
            });
        },
        borrowed(static_cast<const ON_SimpleArray<ON_UUID>*>(contents)));
}

// --- [BAKING] --------------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_texture_bake_needed(const rasm_rhino_bake_surface* surface, uint32_t functions, rasm_rhino_uuid renderer, rasm_rhino_bake_need* need) noexcept {
    return boundary(
        borrowed(need),
        [functions, engine = std::bit_cast<ON_UUID>(renderer)](const rasm_rhino_bake_surface& given) {
            return with_surface(given, [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* material) -> std::expected<rasm_rhino_bake_need, Refusal> {
                bool double_sided{};
                const bool needed = RhRdkNeedsTextureBaking(&object, static_cast<eRhRdkBakingFunctions>(functions), double_sided, engine, &ancestry, material);
                return rasm_rhino_bake_need{.needed = needed, .double_sided = double_sided};
            });
        },
        borrowed(surface));
}

extern "C" rasm_rhino_status rasm_rhino_texture_bake(const rasm_rhino_bake_request* request, void* filename, rasm_rhino_bake_state* state) noexcept {
    return boundary(borrowed(state), bake_texture, borrowed(request), borrowed(static_cast<ON_wString*>(filename)));
}

}
