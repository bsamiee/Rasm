#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <ranges>
#include <tuple>
#include <type_traits>
#include <utility>

#include "rhino/values/arguments.hpp"

namespace rhino::interactive::scene {

// --- [SERVICES] ------------------------------------------------------------------------

class Digest {
public:
    static auto of(const ON_UUID& viewport, auto&&... contents) -> ON_SHA1_Hash {
        Digest digest{viewport};
        digest.add(std::forward<decltype(contents)>(contents)...);
        return digest.sha1_.Hash();
    }

private:
    explicit Digest(const ON_UUID& viewport)
        : viewport_{viewport} {}

    auto add(auto&&... contents) -> void { (accumulate(std::forward<decltype(contents)>(contents)), ...); }

    // --- [VALUES]

    template <typename Value>
        requires(std::integral<Value> || std::is_enum_v<Value>)
    auto accumulate(Value value) -> void {
        sha1_.AccumulateInteger64(static_cast<ON__INT64>(value));
    }

    auto accumulate(double value) -> void { sha1_.AccumulateDouble(value); }

    template <values::One_of<ON_2dVector, ON_3dVector, ON_3dPoint, ON_PlaneEquation, ON_Xform> Value>
    auto accumulate(const Value& value) -> void {
        const auto numbers = std::bit_cast<std::array<double, sizeof(Value) / sizeof(double)>>(value);
        sha1_.AccumulateDoubleArray(numbers.size(), numbers.data());
    }

    auto accumulate(const ON_Plane& plane) -> void { add(plane.origin, plane.xaxis, plane.yaxis); }

    auto accumulate(const ON_Viewport& camera) -> void { add(camera.ViewProjectionContentHash(), camera.ClipModXform()); }

    auto accumulate(const ON_UUID& id) -> void { sha1_.AccumulateId(id); }

    auto accumulate(const ON_COMPONENT_INDEX& component) -> void { add(component.m_type, component.m_index); }

    auto accumulate(const ON_Color& color) -> void { add(static_cast<unsigned int>(color)); }

    auto accumulate(const ON_SHA1_Hash& hash) -> void { sha1_.AccumulateSubHash(hash); }

    auto accumulate(const ON_wString& text) -> void { add(text.ContentHash(ON_StringMapOrdinalType::Identity)); }

    auto accumulate(const ON_FileReference& file) -> void { add(file.FullPath(), file.RelativePath(), file.EmbeddedFileId(), file.ContentHash().ContentHash()); }

    auto accumulate(const ON_Texture& texture) -> void { add(texture.ContentHash(), texture.m_image_file_reference); }

    template <std::ranges::input_range Rows>
    auto accumulate(Rows&& rows) -> void {
        std::ranges::for_each(std::forward<Rows>(rows), [this](const auto& row) { this->add(true, row); });
        add(false);
    }

    template <typename... Fields>
    auto accumulate(const std::tuple<Fields...>& row) -> void {
        std::apply([this](const auto&... fields) { this->add(fields...); }, row);
    }

    // --- [HOST_STATE]

    auto accumulate(const ON_UuidList& ids) -> void;

    auto accumulate(const ON_SectionStyle& style) -> void;

    auto accumulate(const ON_Layer& layer) -> void;

    auto accumulate(const ON_ClippingPlaneInfo& info) -> void;

    auto accumulate(const ON_3dmUnitsAndTolerances& units) -> void;

    auto accumulate(const CRhinoMaterial& material) -> void;

    auto accumulate(const CRhinoObject& object) -> void;

    auto accumulate(const CRhinoClippingPlaneObject& object) -> void;

    auto accumulate(const CRhinoLight& entry) -> void;

    auto accumulate(const CRhinoViewport& source) -> void;

    auto accumulate(const CRhinoDoc& document) -> void;

    ON_UUID viewport_;
    ON_SHA1 sha1_{};
};

}
