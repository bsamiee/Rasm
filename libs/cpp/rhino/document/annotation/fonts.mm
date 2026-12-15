#include "rhino/document/annotation/fonts.h"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <flat_set>
#include <functional>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Font_census {
    ankerl::unordered_dense::set<const ON_Font*> used;
    ankerl::unordered_dense::set<const ON_Font*> substituted;
    ankerl::unordered_dense::set<std::wstring> dot_faces;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto font_name(const ON_Font& font) -> std::wstring {
    const auto qualified = font.PostScriptName();
    const auto name = qualified.IsEmpty() ? font.FamilyName() : qualified;
    return {static_cast<const wchar_t*>(name)};
}

auto add_annotation_fonts(Font_census& census, const CRhinoDoc& doc, const ON_Annotation& annotation) -> void {
    const auto* const parent = CRhinoDimStyle::ParentDimstyle(&doc, annotation.DimensionStyleId());
    annotation.FontSubstituted(parent) ? census.substituted.insert(&annotation.FontCharacteristics(parent)) : census.used.insert(&annotation.Font(parent));
    const auto runs = values::borrowed(annotation.Text()).and_then([](const ON_TextContent& content) static { return values::borrowed(content.TextRuns(true)); });
    const auto add_run = [&](const ON_TextRun* run) { std::ranges::for_each(values::borrowed(run), [&](const ON_TextRun& held) { census.used.insert(held.Font()); }); };
    std::ranges::for_each(runs, [&](const ON_TextRunArray& held) {
        std::ranges::for_each(std::views::indices(held.Count()) | std::views::transform([&held](int index) { return values::borrowed(held[index]); }) | std::views::join, [&](const ON_TextRun& run) {
            add_run(&run);
            std::ranges::for_each(values::borrowed(run.m_stacked_text), [&](const ON_StackedText& stack) {
                add_run(stack.m_top_run);
                add_run(stack.m_bottom_run);
            });
        });
    });
}

auto installed_face(const std::wstring& face) -> bool {
    const auto& fonts = ON_Font::InstalledFontList();
    ON_Font description;
    return fonts.FromFamilyName(face.c_str(), nullptr) != nullptr || fonts.FromWindowsLogfontName(face.c_str()) != nullptr || fonts.FromPostScriptName(face.c_str()) != nullptr
           || (description.SetFromFontDescription(face.c_str()) && description.InstalledFont(false) != nullptr);
}

auto font_census(const CRhinoDoc& doc) -> Font_census {
    Font_census census;
    const auto& styles = doc.m_dimstyle_table;
    std::ranges::for_each(std::views::indices(styles.DimStyleCount()) | std::views::transform([&styles](int index) -> const CRhinoDimStyle& {
        return styles[index];
    }) | std::views::filter([](const CRhinoDimStyle& style) static { return !style.IsDeleted(); }),
        [&](const CRhinoDimStyle& style) { style.FontSubstituted() ? census.substituted.insert(&style.FontCharacteristics()) : census.used.insert(&style.Font()); });
    CRhinoObjectIterator objects{doc, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(static_cast<unsigned>(ON::annotation_object) | static_cast<unsigned>(ON::text_dot));
    std::ranges::for_each(values::objects_in(objects), [&](const CRhinoObject& object) {
        std::ranges::for_each(values::borrowed(ON_Annotation::Cast(object.Geometry())), [&](const ON_Annotation& annotation) { add_annotation_fonts(census, doc, annotation); });
        std::ranges::for_each(values::borrowed(ON_TextDot::Cast(object.Geometry())).and_then([](const ON_TextDot& dot) static { return values::borrowed(dot.FontFace()); }),
            [&](const wchar_t& face) { census.dot_faces.emplace(&face); });
    });
    return census;
}

auto missing_fonts(const CRhinoDoc& doc) -> std::flat_set<std::wstring> {
    const auto [used, substituted, dot_faces] = font_census(doc);
    auto names = substituted | std::views::transform([](const ON_Font* font) static { return font_name(*font); }) | std::ranges::to<std::vector>();
    names.append_range(used | std::views::filter([](const ON_Font* font) static { return font != nullptr && !font->IsInstalledFont(); }) | std::views::transform([](const ON_Font* font) static {
        return font_name(*font);
    }));
    names.append_range(dot_faces | std::views::filter(std::not_fn(installed_face)));
    std::erase_if(names, std::mem_fn(&std::wstring::empty));
    return std::flat_set<std::wstring>{std::move(names)};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rasm_rhino_rows names) noexcept {
    return values::boundary(
        values::borrowed(missing),
        [document, names](const auto&) {
            return values::document_of(document).transform([&names](CRhinoDoc& found) {
                const auto count = found.DocumentMissingFontTest(false, 0U, 0U);
                const auto faces = missing_fonts(found);
                values::Text_rows texts;
                values::deliver(names, faces | std::views::transform([&texts](const std::wstring& face) { return texts.view(face); }) | std::ranges::to<std::vector>());
                return count;
            });
        },
        values::borrowed(names.receive));
}

}
