#include "rhino/render/windows/starts.h"

#include <bit>
#include <cstdint>
#include <expected>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::render {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_render_start(uint32_t document, const rasm_rhino_render_request* request, uint32_t* command_result) noexcept {
    return values::boundary(
        values::borrowed(command_result),
        [document](const rasm_rhino_render_request& asked) {
            const auto id = std::bit_cast<ON_UUID>(asked.renderer);
            const auto loaded = [&id] {
                return values::present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing).and_then([](const CRhinoPlugInRecord& record) static {
                    return values::present(CRhinoRenderPlugIn::Cast(record.PlugIn()), values::Rhino_error::missing);
                });
            };
            return values::require(values::on_main_thread(), values::Rhino_error::declined)
                .and_then([&] {
                    return values::build_from(
                        [&](CRhinoRenderPlugIn& renderer, CRhinoDoc& doc) -> std::expected<CRhinoCommand::result, values::Rhino_error> {
                            CRhinoCommandContext context{doc};
                            context.m_style = asked.scripted ? CRhinoCommandContext::script_ui : CRhinoCommandContext::interactive_ui;
                            const auto region = [&] {
                                return values::build_from(
                                    [&](CRhinoView& view, rasm_rhino_render_region_output output) {
                                        RECT rectangle{.left = asked.area.x, .top = asked.area.y, .right = long{asked.area.x} + asked.area.width, .bottom = long{asked.area.y} + asked.area.height};
                                        return renderer.RenderWindow(
                                            context, asked.preview, &view, &rectangle, output == rasm_rhino_render_region_output_viewport, output == rasm_rhino_render_region_output_enlarged);
                                    },
                                    values::view_of(asked.view),
                                    values::enumerator_of(asked.output));
                            };
                            return asked.view == 0U ? std::expected<CRhinoCommand::result, values::Rhino_error>{renderer.Render(context, asked.preview)} : region();
                        },
                        ON_UuidIsNil(id) ? values::present(RhinoApp().CurrentRenderPlugIn(), values::Rhino_error::missing) : loaded(),
                        values::document_of(document));
                })
                .transform([](CRhinoCommand::result ended) static { return static_cast<std::uint32_t>(ended); });
        },
        values::borrowed(request));
}

}
