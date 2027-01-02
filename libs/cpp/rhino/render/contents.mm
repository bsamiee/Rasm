#include "contents.h"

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
#include <utility>

#include <RhRdkContent.h>
#include <RhRdkMaterial.h>
#include <RhRdkObjectDataAccess.h>
#include <RhRdkPlugIn.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/registrations.hxx"
#include "rhino/text.hxx"
#include "rhino/threads.hxx"

#include "sessions.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::filled;
using data::outcomes::present;
using data::outcomes::require;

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

auto edit_content(const CRhRdkContent& content, auto change) -> std::expected<void, values::Rhino_error> {
    const CRhRdkContent::Change<CRhRdkContent> edited{content, content.RdkDocumentOwner() == nullptr ? RhRdkChangeContext::Ignore : RhRdkChangeContext::Program};
    return std::invoke(change, edited()).transform([&edited](auto&&...) { edited().Changed(); });
}

}

auto hold_content_changes(std::int32_t expected_changes, bool wait_cursor) -> std::expected<values::Lease, values::Rhino_error> {
    return require(expected_changes >= -1, values::Rhino_error::out_of_range).and_then([] static { return require_rdk(values::Rhino_error::declined); }).transform([&] {
        return values::Lease{.held = std::make_shared<const CRhRdkDisplayUpdate>(expected_changes, wait_cursor)};
    });
}

extern "C" rhino_status rhino_content_refresh(const CRhRdkContent* content) noexcept {
    return values::boundary(
        values::main_thread_only([](const CRhRdkContent& target) static { return edit_content(target, [](CRhRdkContent&) static { return all<values::Rhino_error>(); }); }), borrowed(content));
}

extern "C" rhino_status rhino_material_channels_copy(const ON_Material* source, ON_Material* target) noexcept {
    return values::boundary(
        [](const ON_Material& prior, ON_Material& next) static {
            next.m_material_channel = prior.m_material_channel;
            return all<values::Rhino_error>();
        },
        borrowed(source),
        borrowed(target));
}

// --- [USER_DATA]

namespace {

auto key_of(const rhino_content_data_key& key) -> std::expected<Data_key, values::Rhino_error> {
    return values::require_main_thread().and_then([&key] {
        return filled(std::bit_cast<Data_key>(key), values::Rhino_error::invalid, [](const Data_key& decoded) static { return !ON_UuidIsNil(decoded.plugin) && !ON_UuidIsNil(decoded.id); });
    });
}

auto with_data(std::optional<const CRhRdkContent&> content, const rhino_content_data_key& key, auto use, auto... inputs) noexcept -> rhino_status {
    return values::boundary(
        [&](const CRhRdkContent& target, const auto&... arguments) {
            return key_of(key).and_then([&](const Data_key& asked) {
                const auto prior = borrowed(target.CustomUserData(asked.id));
                return require(!prior || prior->PlugInId() == asked.plugin, values::Rhino_error::mismatched).and_then([&] { return std::invoke(use, target, asked, prior, arguments...); });
            });
        },
        content,
        inputs...);
}

}

extern "C" rhino_status rhino_content_data_register(rhino_content_data_key key) noexcept {
    return values::boundary([&key] {
        return key_of(key).and_then([](const Data_key& asked) static {
            return require_rdk(values::Rhino_error::declined).and_then([&asked] { return require(RhRdkAddExtension(std::make_unique<Data_factory>(asked).release()), values::Rhino_error::declined); });
        });
    });
}

extern "C" rhino_status rhino_content_data_read(const CRhRdkContent* content, rhino_content_data_key key, rhino_rows bytes) noexcept {
    return with_data(
        borrowed(content),
        key,
        [](const CRhRdkContent&, const Data_key&, auto prior, const rhino_rows& receiver) static {
            return present(prior, values::Rhino_error::missing).and_then([&receiver](const CRhRdkContent::ICustomUserData& data) {
                CRhRdkVariant held;
                data.Write(held);
                const ON_String text{held.AsString()};
                return values::answer(receiver, borrowed(text.Array(), text.UnsignedLength()));
            });
        },
        values::receiver_of(bytes));
}

extern "C" rhino_status rhino_content_data_write(const CRhRdkContent* content, rhino_content_data_key key, const uint8_t* _Nullable data, size_t count) noexcept {
    return with_data(borrowed(content), key, [=](const CRhRdkContent& target, const Data_key& asked, auto) {
        return build_from(
            [&](int size, std::span<const std::uint8_t> text) {
                auto supplied = std::make_unique<Content_data>(asked, text.empty() ? ON_wString{} : ON_wString{text.data(), size});
                return edit_content(target, [&supplied](CRhRdkContent& edited) {
                    return require(edited.AttachCustomUserData(supplied.get()), values::Rhino_error::declined).transform([&supplied] { static_cast<void>(supplied.release()); });
                });
            },
            values::bounded_count<int>(count),
            values::elements_of(data, count));
    });
}

extern "C" rhino_status rhino_content_data_remove(const CRhRdkContent* content, rhino_content_data_key key) noexcept {
    return with_data(borrowed(content), key, [](const CRhRdkContent& target, const Data_key&, auto prior) static {
        const auto detach = [prior](CRhRdkContent& edited) {
            const auto* const data = &*prior;
            return require(edited.DetachCustomUserData(const_cast<CRhRdkContent::ICustomUserData*>(data)), values::Rhino_error::declined).transform([data] {
                return std::unique_ptr<const CRhRdkContent::ICustomUserData>{data};
            });
        };
        return prior ? edit_content(target, detach) : all<values::Rhino_error>();
    });
}

// --- [SERIALIZERS]

extern "C" rhino_status rhino_content_serializer_read(rhino_text extension, bool* registered) noexcept {
    return values::boundary(borrowed(registered), values::main_thread_only([&extension] {
        return values::terminated_text(extension).and_then([](const ON_wString& suffix) static {
            return require(!suffix.IsEmpty(), values::Rhino_error::invalid).and_then([] static { return require_rdk(values::Rhino_error::declined); }).transform([&] {
                return RhRdkContentIOPlugIns().Find(suffix) != nullptr;
            });
        });
    }));
}

// --- [SELECTION]

namespace {

auto with_selector(std::uint32_t document, rhino_content_kind kind, auto operate) {
    return build_from(
        [&](const CRhinoDoc& doc, CRhRdkContent::Kinds selected) {
            return require(selected != CRhRdkContent::Kinds::Unset, values::Rhino_error::invalid).and_then([] static { return require_rdk(values::Rhino_error::declined); }).and_then([&] {
                return std::invoke(operate, CRhRdkSdkContentSelector{doc, selected});
            });
        },
        values::document_of(document),
        content_kinds.decode(kind));
}

}

extern "C" rhino_status rhino_content_selection_read(uint32_t document, rhino_content_kind kind, rhino_rows ids) noexcept {
    return values::boundary(ids, [=] {
        return with_selector(document, kind, [](const CRhRdkSdkContentSelector& selector) static {
            return filled(CRhRdkInstanceIdArray{}, values::Rhino_error::declined, std::bind_front(&CRhRdkSdkContentSelector::GetSelection, std::cref(selector)));
        });
    });
}

extern "C" rhino_status rhino_content_selection_set(uint32_t document, rhino_content_kind kind, const rhino_uuid* _Nullable ids, size_t count) noexcept {
    return values::boundary([=] {
        return values::elements_of(ids, count).and_then([&](std::span<const rhino_uuid> chosen) {
            return with_selector(document, kind, [&](const CRhRdkSdkContentSelector& selector) {
                CRhRdkInstanceIdArray selected;
                return values::assign_range(selected, chosen, [](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }).and_then([&] {
                    return require(chosen.empty() ? selector.UnselectAllContent() : selector.SetSelection(selected), values::Rhino_error::declined);
                });
            });
        });
    });
}

// --- [BAKING]

namespace {

auto ancestry_of(const CRhinoObject& object, std::span<const std::uint32_t> serials) -> std::expected<CRhRdkObjectAncestry, values::Rhino_error> {
    CRhRdkObjectAncestry ancestry;
    const auto append = [&ancestry, document = object.DocumentRuntimeSerialNumber()](std::uint32_t serial) {
        const auto* const instance = CRhinoInstanceObject::Cast(CRhinoObject::FromRuntimeSerialNumber(document, serial));
        return require(instance != nullptr && !instance->IsDeleted(), values::Rhino_error::missing).transform([&ancestry, instance] { ancestry += instance; });
    };
    return values::bounded_count<int>(serials.size())
        .and_then([&](int count) { return each(serials, append).and_then([&] { return require(ancestry.Ancestry().Count() == count, values::Rhino_error::out_of_memory); }); })
        .and_then([&] {
            const auto& parents = ancestry.Ancestry();
            const auto contains_next = [&](int index) {
                const CRhinoObject& child = index + 1 == parents.Count() ? object : *parents[index + 1];
                const auto definition = borrowed(parents[index]->InstanceDefinition());
                return child.IsInstanceDefinitionGeometry() && definition && !definition->IsDeleted() && definition->IsInstanceGeometryId(child.ModelObjectId());
            };
            const bool valid =
                parents.Count() == 0 ? !object.IsInstanceDefinitionGeometry() : !parents[0]->IsInstanceDefinitionGeometry() && std::ranges::all_of(std::views::indices(parents.Count()), contains_next);
            return require(valid, values::Rhino_error::mismatched).transform([&ancestry] { return ancestry; });
        });
}

auto with_surface(const rhino_bake_surface& surface, auto operate) {
    return values::require_main_thread()
        .and_then([&] { return present(CRhinoObject::FromRuntimeSerialNumber(surface.document, surface.object), values::Rhino_error::missing); })
        .and_then([&](const CRhinoObject& object) {
            const auto document = object.DocumentRuntimeSerialNumber();
            return all(require(!object.IsDeleted() && document != 0U, values::Rhino_error::missing), require(surface.document == 0U || surface.document == document, values::Rhino_error::mismatched))
                .and_then([] static { return require_rdk(values::Rhino_error::declined); })
                .and_then([&] { return values::elements_of(surface.ancestors, surface.ancestor_count); })
                .and_then(std::bind_front(ancestry_of, std::cref(object)))
                .and_then([&](const CRhRdkObjectAncestry& ancestry) {
                    const auto* const material = RhRdkContentAsMaterial(surface.material);
                    return require(surface.material == nullptr || material != nullptr, values::Rhino_error::mismatched).and_then([&] { return std::invoke(operate, object, ancestry, material); });
                });
        });
}

}

extern "C" rhino_status rhino_texture_bake_need_read(const rhino_bake_surface* surface, uint32_t functions, rhino_uuid renderer, rhino_bake_need* need) noexcept {
    return values::boundary(
        borrowed(need),
        [functions, engine = std::bit_cast<ON_UUID>(renderer)](const rhino_bake_surface& given) {
            return with_surface(
                given, [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* _Nullable material) -> std::expected<rhino_bake_need, values::Rhino_error> {
                    bool double_sided{};
                    const bool needed = RhRdkNeedsTextureBaking(&object, static_cast<eRhRdkBakingFunctions>(functions), double_sided, engine, &ancestry, material);
                    return rhino_bake_need{.needed = needed, .double_sided = double_sided};
                });
        },
        borrowed(surface));
}

extern "C" rhino_status rhino_texture_bake(const rhino_bake_request* request, rhino_rows filename, rhino_bake_state* state) noexcept {
    return values::boundary(
        borrowed(state),
        [](const rhino_bake_request& asked, const rhino_rows& receiver) static {
            const auto channel = ON_Texture::TypeFromUnsigned(asked.channel);
            return require(channel != ON_Texture::TYPE::no_texture_type && asked.width > 0 && asked.height > 0, values::Rhino_error::invalid).and_then([&] {
                return with_surface(asked.surface,
                    [&](const CRhinoObject& object, const CRhRdkObjectAncestry& ancestry, const CRhRdkMaterial* _Nullable material) -> std::expected<rhino_bake_state, values::Rhino_error> {
                        ON_wString name;
                        bool canceled{};
                        const bool baked = RhRdkBakeTextureCancellable(
                            &object, ancestry.CompleteTransform(), channel, asked.front, {asked.width, asked.height}, name, asked.asynchronous, asked.allow_cancel, canceled, &ancestry, material);
                        const auto outcome = canceled ? rhino_bake_state_canceled : asked.asynchronous ? rhino_bake_state_submitted : rhino_bake_state_written;
                        return require(canceled || (baked && (outcome != rhino_bake_state_written || !name.IsEmpty())), values::Rhino_error::declined).and_then([&] {
                            return values::answer_texts(receiver, borrowed(outcome == rhino_bake_state_written ? &name : nullptr)).transform([outcome] { return outcome; });
                        });
                    });
            });
        },
        borrowed(request),
        values::receiver_of(filename));
}

// --- [ENGINES]

extern "C" rhino_status rhino_universal_render_engine_read(rhino_uuid* id) noexcept {
    return values::boundary(borrowed(id), [] static { return std::expected<rhino_uuid, values::Rhino_error>{std::bit_cast<rhino_uuid>(uuidUniversalRenderEngine)}; });
}

}
