#include "rhino/render/contents/baking.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/rows.h"
#include "rhino/values/text.hpp"

namespace rhino::render {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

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
            .and_then([&](const auto& instances) {
                CRhRdkObjectAncestry ancestry;
                std::ranges::for_each(instances, [&ancestry](const CRhinoInstanceObject& instance) { ancestry += &instance; });
                const auto* const material = RhRdkContentAsMaterial(static_cast<const CRhRdkContent*>(surface.material));
                return values::all(values::require(ancestry.Ancestry().UnsignedCount() == instances.size(), values::Rhino_error::out_of_memory),
                    values::require(surface.material == nullptr || material != nullptr, values::Rhino_error::mismatched))
                    .and_then([&] { return std::invoke(operate, object, ancestry, material); });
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
                    const std::array rows{texts.view({name.Array(), static_cast<std::size_t>(name.Length())})};
                    values::deliver(filename, std::span{rows}.first(state == rasm_rhino_bake_state_written ? rows.size() : 0UZ));
                    return state;
                });
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
