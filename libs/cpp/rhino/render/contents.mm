#include "contents.h"

#include <RhRdkContentUndo.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "holds.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::traverse;

namespace rhino::render {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Data_key {
    ON_UUID plugin;
    ON_UUID id;
};

class Content_data final : public CRhRdkContent::ICustomUserData {
public:
    explicit Content_data(const Data_key& key, ON_wString value = {})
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

    auto NewCustomUserData() const -> CRhRdkContent::ICustomUserData* override { return std::make_unique<Content_data>(key_).release(); }

private:
    Data_key key_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

auto begin_content_change(const CRhRdkContent& content) -> CRhRdkContent::Change<CRhRdkContent> {
    return CRhRdkContent::Change<CRhRdkContent>{content, content.RdkDocumentOwner() == nullptr ? RhRdkChangeContext::Ignore : RhRdkChangeContext::Program};
}

}

extern "C" rhino_status rhino_content_addition_record(uint32_t document, const void* content) noexcept {
    return values::boundary(
        [document](const CRhRdkContent& target) {
            return values::require_main_thread()
                .and_then([] static { return require_rdk(values::Rhino_error::declined); })
                .and_then([document] { return values::document_of(document); })
                .and_then([&target](const CRhinoDoc& doc) {
                    return values::require(target.IsTopLevel() && target.RdkDocumentOwner() == nullptr, values::Rhino_error::mismatched).and_then([&] {
                        return values::require(doc.UndoRecordingIsActive() && CRhRdkContentUndo{doc}.AddContent(target, nullptr), values::Rhino_error::declined);
                    });
                });
        },
        borrowed(static_cast<const CRhRdkContent*>(content)));
}

extern "C" rhino_status rhino_content_refresh(const void* content) noexcept {
    return values::boundary(
        [](const CRhRdkContent& target) static {
            return values::require_main_thread().transform([&] {
                const auto edited = begin_content_change(target);
                edited().Changed();
            });
        },
        borrowed(static_cast<const CRhRdkContent*>(content)));
}

// --- [USER_DATA]

namespace {

auto key_of(const rhino_content_data_key& key) -> std::expected<Data_key, values::Rhino_error> {
    return values::require_main_thread().and_then([&key] {
        return values::filled(std::bit_cast<Data_key>(key), values::Rhino_error::invalid, [](const Data_key& decoded) static { return !ON_UuidIsNil(decoded.plugin) && !ON_UuidIsNil(decoded.id); });
    });
}

auto with_data(const CRhRdkContent& target, const rhino_content_data_key& key, auto use) {
    return key_of(key).and_then([&](const Data_key& asked) {
        const auto prior = borrowed(target.CustomUserData(asked.id));
        return values::require(!prior || prior->PlugInId() == asked.plugin, values::Rhino_error::mismatched).and_then([&] { return std::invoke(use, asked, prior); });
    });
}

}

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
        borrowed(static_cast<const CRhRdkContent*>(content)),
        values::receiver_of(bytes));
}

extern "C" rhino_status rhino_content_data_write(const void* content, rhino_content_data_key key, const uint8_t* _Nullable data, size_t count) noexcept {
    return values::boundary(
        [&](const CRhRdkContent& target) {
            return with_data(target, key, [&](const Data_key& asked, auto) {
                return values::build_from(
                    [&](int size, std::span<const std::uint8_t> text) {
                        auto supplied = std::make_unique<Content_data>(asked, text.empty() ? ON_wString{} : ON_wString{text.data(), size});
                        const auto edited = begin_content_change(target);
                        return values::require(edited().AttachCustomUserData(supplied.get()), values::Rhino_error::declined).transform([&] {
                            static_cast<void>(supplied.release());
                            edited().Changed();
                        });
                    },
                    values::bounded_count<int>(count),
                    values::elements_of(data, count));
            });
        },
        borrowed(static_cast<const CRhRdkContent*>(content)));
}

extern "C" rhino_status rhino_content_data_remove(const void* content, rhino_content_data_key key) noexcept {
    return values::boundary(
        [&key](const CRhRdkContent& target) {
            return with_data(target, key, [&target](const Data_key&, auto prior) {
                return prior
                    .transform([&target](const CRhRdkContent::ICustomUserData& data) {
                        auto* const held = const_cast<CRhRdkContent::ICustomUserData*>(&data);
                        const auto edited = begin_content_change(target);
                        return values::require(edited().DetachCustomUserData(held), values::Rhino_error::declined).transform([&] {
                            const std::unique_ptr<CRhRdkContent::ICustomUserData> detached{held};
                            edited().Changed();
                        });
                    })
                    .value_or(std::expected<void, values::Rhino_error>{});
            });
        },
        borrowed(static_cast<const CRhRdkContent*>(content)));
}

// --- [SERIALIZERS]

extern "C" rhino_status rhino_content_serializer_read(rhino_text extension, bool* registered) noexcept {
    return values::boundary(borrowed(registered), [&extension] {
        return values::require_main_thread().and_then([&extension] { return values::terminated_text(extension); }).and_then([](const ON_wString& suffix) static {
            return values::require(!suffix.IsEmpty(), values::Rhino_error::invalid).and_then([] { return require_rdk(values::Rhino_error::declined); }).transform([&] {
                return RhRdkContentIOPlugIns().Find(suffix) != nullptr;
            });
        });
    });
}

// --- [SELECTION]

namespace {

auto with_selector(std::uint32_t document, rhino_content_kind kind, auto operate) -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([&] {
        return values::build_from(
            [&](const CRhinoDoc& doc, CRhRdkContent::Kinds selected) {
                return values::require(selected != CRhRdkContent::Kinds::Unset, values::Rhino_error::invalid).and_then([] static { return require_rdk(values::Rhino_error::declined); }).and_then([&] {
                    return std::invoke(operate, CRhRdkSdkContentSelector{doc, selected});
                });
            },
            values::document_of(document),
            content_kinds.decode(kind));
    });
}

}

extern "C" rhino_status rhino_content_selection_read(uint32_t document, rhino_content_kind kind, rhino_rows ids) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
                return values::filled(CRhRdkInstanceIdArray{}, values::Rhino_error::declined, std::bind_front(&CRhRdkSdkContentSelector::GetSelection, std::cref(selector)))
                    .transform([&receiver](const CRhRdkInstanceIdArray& selected) { values::deliver(receiver, selected); });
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

namespace {

auto ancestry_of(const CRhinoObject& object, std::span<const std::uint32_t> serials) -> std::expected<CRhRdkObjectAncestry, values::Rhino_error> {
    const auto ancestors = traverse(serials, [document = object.DocumentRuntimeSerialNumber()](std::uint32_t serial) {
        return values::present(CRhinoInstanceObject::Cast(CRhinoObject::FromRuntimeSerialNumber(document, serial)), values::Rhino_error::missing).and_then([](auto found) static {
            return values::filled(found, values::Rhino_error::missing, [](const CRhinoInstanceObject& instance) static { return !instance.IsDeleted(); });
        });
    });
    return ancestors.and_then([&object](const auto& instances) {
        const auto contains_next = [&](std::size_t index) {
            const CRhinoObject& child = index + 1U == instances.size() ? object : instances[index + 1U].get();
            const auto definition = borrowed(instances[index].get().InstanceDefinition());
            return child.IsInstanceDefinitionGeometry() && definition && !definition->IsDeleted() && definition->IsInstanceGeometryId(child.ModelObjectId());
        };
        const bool valid = instances.empty() ? !object.IsInstanceDefinitionGeometry()
                                             : !instances.front().get().IsInstanceDefinitionGeometry() && std::ranges::all_of(std::views::indices(instances.size()), contains_next);
        return values::require(valid, values::Rhino_error::mismatched)
            .and_then([&] { return values::simple_array_of(instances, [](const CRhinoInstanceObject& instance) static { return &instance; }); })
            .transform([](const auto& parents) static { return CRhRdkObjectAncestry{parents}; });
    });
}

auto with_surface(const rhino_bake_surface& surface, auto operate) {
    return values::require_main_thread()
        .and_then([&] { return values::present(CRhinoObject::FromRuntimeSerialNumber(surface.document, surface.object), values::Rhino_error::missing); })
        .and_then([&](const CRhinoObject& object) {
            const auto document = object.DocumentRuntimeSerialNumber();
            return values::all(values::require(!object.IsDeleted() && document != 0U, values::Rhino_error::missing),
                values::require(surface.document == 0U || surface.document == document, values::Rhino_error::mismatched))
                .and_then([] static { return require_rdk(values::Rhino_error::declined); })
                .and_then([&] { return values::elements_of(surface.ancestors, surface.ancestor_count); })
                .and_then(std::bind_front(ancestry_of, std::cref(object)))
                .and_then([&](const CRhRdkObjectAncestry& ancestry) {
                    const auto material = borrowed(RhRdkContentAsMaterial(static_cast<const CRhRdkContent*>(surface.material)));
                    return values::require(surface.material == nullptr || material, values::Rhino_error::mismatched).and_then([&] {
                        return std::invoke(operate, object, ancestry, material ? &*material : nullptr);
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
                const bool baked = RhRdkBakeTextureCancellable(
                    &object, ancestry.CompleteTransform(), channel, request.front, {request.width, request.height}, name, request.asynchronous, request.allow_cancel, canceled, &ancestry, material);
                const auto state = canceled ? rhino_bake_state_canceled : request.asynchronous ? rhino_bake_state_submitted : rhino_bake_state_written;
                return values::require(canceled || (baked && (state != rhino_bake_state_written || !name.IsEmpty())), values::Rhino_error::declined).and_then([&] {
                    values::Text_rows texts;
                    return values::decode_optional(borrowed(state == rhino_bake_state_written ? &name : nullptr), [&texts](const ON_wString& label) {
                        return texts.try_view(label);
                    }).transform([&](const auto& rows) {
                        values::deliver(filename, rows);
                        return state;
                    });
                });
            });
    });
}

}

extern "C" rhino_status rhino_texture_bake_need_read(const rhino_bake_surface* surface, uint32_t functions, rhino_uuid renderer, rhino_bake_need* need) noexcept {
    return values::boundary(
        borrowed(need),
        [functions, engine = std::bit_cast<ON_UUID>(renderer)](const rhino_bake_surface& given) {
            return with_surface(given, [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* material) -> std::expected<rhino_bake_need, values::Rhino_error> {
                bool double_sided{};
                const bool needed = RhRdkNeedsTextureBaking(&object, static_cast<eRhRdkBakingFunctions>(functions), double_sided, engine, &ancestry, material);
                return rhino_bake_need{.needed = needed, .double_sided = double_sided};
            });
        },
        borrowed(surface));
}

extern "C" rhino_status rhino_texture_bake(const rhino_bake_request* request, rhino_rows filename, rhino_bake_state* state) noexcept {
    return values::boundary(borrowed(state), bake_texture, borrowed(request), values::receiver_of(filename));
}

// --- [ENGINES]

extern "C" rhino_status rhino_universal_render_engine_read(rhino_uuid* id) noexcept {
    return values::boundary(borrowed(id), [] static { return std::expected<rhino_uuid, values::Rhino_error>{std::bit_cast<rhino_uuid>(uuidUniversalRenderEngine)}; });
}

}
