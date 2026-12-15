#include "rhino/modeling/subds/patches.h"

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <expected>
#include <limits>
#include <memory>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto patches_of(const ON_SubD& subd, ON_SubD::NurbsSurfaceType kind, ON_SimpleArray<int>& regions, ON_SimpleArray<ON_Geometry*>& surfaces) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_SubDFaceRegionAndNurbs> patches;
    const auto clear =
        boost::scope::scope_exit{[&] { std::ranges::for_each(patches, [](const ON_SubDFaceRegionAndNurbs& patch) { const std::unique_ptr<ON_NurbsSurface> released{patch.m_nurbs_surface}; }); }};
    const auto count = subd.GetSurfaceNurbs(kind, patches);
    constexpr auto stride = 2U + ON_SubDComponentRegionIndex::IndexCapacity;
    const auto valid_patch = [](const ON_SubDFaceRegionAndNurbs& patch) {
        return patch.m_nurbs_surface != nullptr && patch.m_face_region.m_face_region.m_region_index.m_subdivision_count <= ON_SubDComponentRegionIndex::IndexCapacity;
    };
    ON_SimpleArray<int> addresses;
    ON_SimpleArray<ON_Geometry*> geometry;
    return values::require(count == patches.UnsignedCount() && std::ranges::all_of(patches, valid_patch), values::Rhino_error::failed)
        .and_then([&] { return values::require(count <= std::numeric_limits<int>::max() / stride, values::Rhino_error::out_of_range); })
        .and_then([&] { return values::require(count == 0 || (addresses.Reserve(std::size_t{count} * stride) && geometry.Reserve(count)), values::Rhino_error::out_of_memory); })
        .transform([&] {
            std::ranges::for_each(patches, [&](ON_SubDFaceRegionAndNurbs& patch) {
                const auto& face = patch.m_face_region.m_face_region;
                addresses.Append(std::bit_cast<int>(face.m_level0_component_id));
                addresses.Append(face.m_region_index.m_subdivision_count);
                std::ranges::for_each(face.m_region_index.m_index, [&](unsigned short index) { addresses.Append(index); });
                geometry.Append(std::exchange(patch.m_nurbs_surface, nullptr));
            });
            regions = std::move(addresses);
            surfaces = std::move(geometry);
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_subd_patches_read(const void* subd, uint8_t size, void* regions, void* surfaces) noexcept {
    return values::boundary(
        [=](ON_SimpleArray<int>& addresses, ON_SimpleArray<ON_Geometry*>& geometry) {
            return values::build_from(
                [&](const ON_SubD& source, ON_SubD::NurbsSurfaceType patch_kind) {
                    return values::require(patch_kind != ON_SubD::NurbsSurfaceType::Unset, values::Rhino_error::invalid).and_then([&] { return patches_of(source, patch_kind, addresses, geometry); });
                },
                values::as<ON_SubD>(subd),
                values::enumerator_of(static_cast<ON_SubD::NurbsSurfaceType>(size)));
        },
        values::borrowed(static_cast<ON_SimpleArray<int>*>(regions)),
        values::borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(surfaces)));
}

}
