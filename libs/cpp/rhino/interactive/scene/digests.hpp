#pragma once

#include <algorithm>
#include <concepts>
#include <ranges>
#include <tuple>
#include <type_traits>
#include <utility>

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

    auto accumulate(const ON_UUID& id) -> void { sha1_.AccumulateId(id); }

    auto accumulate(const ON_Color& color) -> void { add(static_cast<unsigned int>(color)); }

    auto accumulate(const ON_SHA1_Hash& hash) -> void { sha1_.AccumulateSubHash(hash); }

    auto accumulate(const ON_wString& text) -> void { sha1_.AccumulateString(text); }

    auto accumulate(const ON_FileReference& file) -> void { sha1_.AccumulateFileReference(file); }

    auto accumulate(const ON_2dVector& vector) -> void { sha1_.Accumulate2dVector(vector); }

    auto accumulate(const ON_3dVector& vector) -> void { sha1_.Accumulate3dVector(vector); }

    auto accumulate(const ON_3dPoint& point) -> void { sha1_.Accumulate3dPoint(point); }

    auto accumulate(const ON_Plane& plane) -> void { add(plane.origin, plane.xaxis, plane.yaxis); }

    auto accumulate(const ON_PlaneEquation& equation) -> void { add(equation.x, equation.y, equation.z, equation.d); }

    auto accumulate(const ON_Xform& xform) -> void { sha1_.AccumulateTransformation(xform); }

    auto accumulate(const ON_COMPONENT_INDEX& component) -> void { add(component.m_type, component.m_index); }

    auto accumulate(const ON_Texture& texture) -> void { add(texture.ContentHash()); }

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
