#include "rhino/render/windows/windows.h"

#include <bit>
#include <cstdint>
#include <memory>
#include <utility>

#include "rhino/render/windows/channels.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/text.h"
#include "rhino/values/text.hpp"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto file_results = values::Correspondence{
    values::Row{.encoded = rasm_rhino_render_file_result_success, .decoded = IRhRdkRenderWindow::FileResult::Success},
    values::Row{.encoded = rasm_rhino_render_file_result_open_read_fail, .decoded = IRhRdkRenderWindow::FileResult::OpenReadFail},
    values::Row{.encoded = rasm_rhino_render_file_result_open_write_fail, .decoded = IRhRdkRenderWindow::FileResult::OpenWriteFail},
    values::Row{.encoded = rasm_rhino_render_file_result_read_fail, .decoded = IRhRdkRenderWindow::FileResult::ReadFail},
    values::Row{.encoded = rasm_rhino_render_file_result_write_fail, .decoded = IRhRdkRenderWindow::FileResult::WriteFail},
    values::Row{.encoded = rasm_rhino_render_file_result_read_exception, .decoded = IRhRdkRenderWindow::FileResult::ReadException},
    values::Row{.encoded = rasm_rhino_render_file_result_write_exception, .decoded = IRhRdkRenderWindow::FileResult::WriteException},
    values::Row{.encoded = rasm_rhino_render_file_result_wrong_renderer, .decoded = IRhRdkRenderWindow::FileResult::WrongRenderer}
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_render_window_create(uint32_t document, const void* view, int32_t width, int32_t height, void* _Nullable* _Nonnull window) noexcept {
    return values::boundary(
        values::borrowed(window),
        [=](const ON_3dmView& camera) {
            return values::require(width > 0 && height > 0, values::Rhino_error::out_of_range).and_then([&] { return values::document_of(document); }).and_then([&](const CRhinoDoc& doc) {
                auto held = std::unique_ptr<IRhRdkRenderWindow>{IRhRdkRenderWindow::New(doc, camera)};
                return values::require(held != nullptr && held->SetSize(ON_2iSize{width, height}), values::Rhino_error::declined).transform([&] { return std::move(held); });
            });
        },
        values::borrowed(static_cast<const ON_3dmView*>(view)));
}

extern "C" void rasm_rhino_render_window_destroy(void* _Nullable window) noexcept {
    values::contain([window] { const auto held = std::unique_ptr<IRhRdkRenderWindow>{static_cast<IRhRdkRenderWindow*>(window)}; });
}

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_add(void* window, rasm_rhino_uuid channel, uint32_t pixel_size) noexcept {
    return values::boundary(
        [id = std::bit_cast<ON_UUID>(channel), pixel_size](IRhRdkRenderWindow& target) {
            return values::require(pixel_size != 0U && !ON_UuidIsNil(id), values::Rhino_error::invalid).and_then([&] {
                const auto placed =
                    target.IsChannelAvailable(id)
                        ? use_channel(target, id, [&](const IRhRdkRenderWindow::IChannelEx& held) { return values::require(held.PixelSize() == pixel_size, values::Rhino_error::mismatched); })
                        : values::require(target.AddChannel(id, pixel_size), values::Rhino_error::declined);
                return placed.and_then([&] { return values::require(target.PreAllocateChannel(id), values::Rhino_error::declined); });
            });
        },
        values::borrowed(static_cast<IRhRdkRenderWindow*>(window)));
}

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_show(void* window, rasm_rhino_uuid channel) noexcept {
    return values::boundary([id = std::bit_cast<ON_UUID>(channel)](IRhRdkRenderWindow& target) { return values::require(target.ShowChannel(id), values::Rhino_error::declined); },
        values::borrowed(static_cast<IRhRdkRenderWindow*>(window)));
}

extern "C" rasm_rhino_status rasm_rhino_render_window_save(const void* window, rasm_rhino_text filename, rasm_rhino_uuid renderer, bool saves_alpha, rasm_rhino_render_file_result* result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [filename, engine = std::bit_cast<ON_UUID>(renderer), saves_alpha](const IRhRdkRenderWindow& target) {
            return values::wide_text(filename).and_then([&](const ON_wString& path) {
                const int length = path.Length();
                return values::require(length > 0 && length == ON_wString::Length(path.Array()), values::Rhino_error::invalid).and_then([&] {
                    const auto saved = file_results.encode(target.SaveRenderImageAs(path.Array(), engine, saves_alpha));
                    return values::require(saved.has_value(), values::Rhino_error::unsupported).transform([&] { return *saved; });
                });
            });
        },
        values::borrowed(static_cast<const IRhRdkRenderWindow*>(window)));
}

extern "C" rasm_rhino_status rasm_rhino_render_frame_write(const void* window, rasm_rhino_text filename, rasm_rhino_render_file_result* result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [filename](const IRhRdkRenderWindow& target) {
            return values::wide_text(filename).and_then([&](const ON_wString& path) {
                const int length = path.Length();
                return values::require(length > 0 && length == ON_wString::Length(path.Array()), values::Rhino_error::invalid).and_then([&] {
                    const auto written = file_results.encode(target.WriteFrameBufferFile(path.Array()));
                    return values::require(written.has_value(), values::Rhino_error::unsupported).transform([&] { return *written; });
                });
            });
        },
        values::borrowed(static_cast<const IRhRdkRenderWindow*>(window)));
}

}
