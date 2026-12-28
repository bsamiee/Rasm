#import <Foundation/NSArray.h>
#import <Foundation/NSValue.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <objc/NSObjCRuntime.h>

#include <array>
#include <cstddef>
#include <expected>
#include <functional>
#include <new>
#include <optional>
#include <stdexcept>
#include <string_view>
#include <variant>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/document/documents.h"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/render/contents.h"
#include "rhino/render/realtime.h"
#include "rhino/render/sessions.h"
#include "rhino/session.h"
#include "rhino/views.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::values {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr rhino_rows unread{.context = nullptr, .receive = [](void*, const void*, std::size_t, ON_Geometry**) static noexcept { return rhino_status_failed; }};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A foreign failure clears caller storage before entry and crosses the ABI with its reason", "[rhino][abi]") {
    const auto [fault, expected] = GENERATE(table<std::variant<std::bad_alloc, std::runtime_error, std::bad_expected_access<Rhino_error>, int, NSUInteger>, rhino_status>(
        {{std::bad_alloc{}, rhino_status_out_of_memory},
            {std::runtime_error{"host"}, rhino_status_failed},
            {std::bad_expected_access<Rhino_error>{Rhino_error::declined}, rhino_status_declined},
            {42, rhino_status_failed},
            {NSUInteger{1U}, rhino_status_failed}}));
    CAPTURE(fault.index());
    int output = 37;
    std::optional<int> seen;
    const auto status = boundary(borrowed(&output), [&] -> std::expected<int, Rhino_error> {
        seen = output;
        return fault.visit(Overloaded{
            [](NSUInteger index) static {
                NSArray<NSNumber*>* const empty = @[];
                return empty[index].intValue;
            },
            [] [[noreturn]] (const auto& exception) static -> int { throw exception; }
        });
    });
    CHECK(status == expected);
    CHECK(seen == 0);
    CHECK(output == 0);
}

TEST_CASE("Missing input clears a stale result before refusing to enter the operation", "[rhino][abi]") {
    int output = 37;
    bool entered = false;
    const auto status = boundary(
        borrowed(&output),
        [&](int& input) -> std::expected<int, Rhino_error> {
            entered = true;
            return input;
        },
        std::optional<int&>{});
    CHECK(status == rhino_status_invalid);
    CHECK_FALSE(entered);
    CHECK(output == 0);
}

TEST_CASE("Calls that reach a session, a document or RDK are declined away from Rhino's main thread, and pixels of a render window are not", "[rhino][threads]") {
    ON::Begin();
    constexpr auto document = CRhinoDoc::NullRuntimeSerialNumber;
    constexpr std::array invalid{rhino_status_declined, rhino_status_invalid};
    constexpr std::array missing{rhino_status_declined, rhino_status_missing};
    const auto [name, call, expected] = GENERATE_COPY(table<std::string_view, std::function<rhino_status()>, std::array<rhino_status, 2>>(
        {{"session",
             [] static {
                 rhino_session* session = nullptr;
                 return rhino_session_open({}, &session);
             },
             invalid},
            {"file write", [] static { return rhino_document_file_write_read(document, unread); }, missing},
            {"content data", [] static { return rhino_content_data_register({}); }, invalid},
            {"content serializer",
                [] static {
                    bool registered{};
                    return rhino_content_serializer_read({}, &registered);
                },
                invalid},
            {"content selection", [] static { return rhino_content_selection_read(document, rhino_content_kind_material, unread); }, missing},
            {"texture bake",
                [] static {
                    const rhino_bake_surface surface{};
                    rhino_bake_need need{};
                    return rhino_texture_bake_need_read(&surface, 0U, {}, &need);
                },
                missing},
            {"render sessions",
                [] static {
                    const rhino_render_session_request request{.id = test::new_uuid()};
                    return rhino_render_sessions_read(&request, unread);
                },
                missing},
            {"render window",
                [] static {
                    ON_Viewport camera;
                    const rhino_render_view view{.viewport = &camera};
                    rhino_uuid session{};
                    return rhino_render_window_create(document, &view, 1, 1, &session);
                },
                missing},
            {"render channel",
                [] static {
                    const rhino_channel_source source{.session = test::new_uuid()};
                    const rhino_pixels pixels{};
                    return rhino_channel_read(&source, &pixels);
                },
                std::array{rhino_status_missing, rhino_status_missing}}}));
    CAPTURE(name);
    CHECK(test::worker_then_caller(call) == expected);
}

TEST_CASE("A name or path that holds a NUL is refused, where Rhino would cut it there", "[rhino][text]") {
    ON::Begin();
    const auto [name, call] = GENERATE(table<std::string_view, std::function<rhino_status(rhino_text)>>(
        {{"content extension",
             [](rhino_text extension) static {
                 bool registered{};
                 return rhino_content_serializer_read(extension, &registered);
             }},
            {"document path",
                [](rhino_text path) static {
                    const CRhinoFileWriteOptions options;
                    return rhino_document_file_write(CRhinoDoc::NullRuntimeSerialNumber, &options, path, rhino_write_flags_none, rhino_write_flags_none, unread);
                }},
            {"picture path",
                [](rhino_text path) static {
                    const rhino_render_file file{.filename = path};
                    rhino_render_file_result result{};
                    return rhino_render_window_save(test::new_uuid(), &file, &result);
                }},
            {"viewport mode",
                [](rhino_text label) static {
                    const test::Library_session library;
                    const rhino_realtime_mode mode{.id = test::new_uuid(), .name = label};
                    rhino_handle handle{};
                    return rhino_realtime_mode_register(library.ownership.get(),
                        &mode,
                        {.on = [](void*, const rhino_realtime_event*) static { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr},
                        &handle);
                }},
            {"viewport status", [](rhino_text label) static {
                 const test::Library_session library;
                 const rhino_realtime_state state{.status = label};
                 return rhino_realtime_state_set(library.ownership.get(), {}, 0U, &state);
             }}}));
    CAPTURE(name);
    CHECK(call(test::nul_split_text(3UZ)) == rhino_status_invalid);
    CHECK(call(test::nul_split_text(1UZ)) != rhino_status_invalid);
}

}
