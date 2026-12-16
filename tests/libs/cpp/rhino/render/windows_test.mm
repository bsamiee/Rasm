#include <RhRdkPlugIn.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <bit>
#include <cstddef>
#include <functional>
#include <memory>
#include <thread>
#include <vector>

#include "rhino/headless_document.hpp"
#include "rhino/render/windows.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(sizeof(rhino_render_session) == 48);
static_assert(offsetof(rhino_render_session, can_pause) == 46);

// --- [MODELS] --------------------------------------------------------------------------

struct Playback {
    bool consulted{};
    std::vector<IRhRdkRenderSession::Status> requests;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer final : public IRhRdkAsyncRenderContext {
public:
    Renderer(bool supported, Playback& playback)
        : supported_{supported}, playback_{playback} {}

    auto SupportsPause() const -> bool override {
        playback_.get().consulted = true;
        return supported_;
    }

    auto PauseRendering() -> void override { playback_.get().requests.push_back(IRhRdkRenderSession::Status::Paused); }

    auto ResumeRendering() -> void override { playback_.get().requests.push_back(IRhRdkRenderSession::Status::Rendering); }

    auto StopRendering() -> void override { playback_.get().requests.push_back(IRhRdkRenderSession::Status::Canceled); }

    auto OnQuietRenderFinished(const IRhRdkRenderSession&) -> void override {}

    auto DeleteThis() -> void override { delete this; }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    bool supported_;
    std::reference_wrapper<Playback> playback_;
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Only a live pausable renderer receives a change of playback state", "[rhino][render]") {
    using enum IRhRdkRenderSession::Status;
    const auto [status, supported, available] = GENERATE(table<IRhRdkRenderSession::Status, bool, bool>(
        {{Rendering, true, true},
            {Paused, true, true},
            {Rendering, false, false},
            {Paused, false, false},
            {Initializing, true, false},
            {Completed, true, false},
            {Canceled, true, false},
            {Failed, true, false},
            {Aborted, true, false},
            {Waiting, true, false}}));
    const bool pause = GENERATE(false, true);
    CAPTURE(status, supported, pause);
    REQUIRE(ready());
    REQUIRE(RhRdkIsAvailable());
    auto* const session = RhRdkNewRenderSession(*document, ON_nil_uuid);
    REQUIRE(session != nullptr);
    const auto id = session->RenderSessionId();
    Playback playback;
    const auto dispose = boost::scope::make_scope_exit([session] noexcept { session->Dispose(); });
    session->SetAsyncRenderContext(std::make_unique<Renderer>(supported, playback).release());
    session->SetStatus(status);
    REQUIRE(session->GetStatus() == status);
    playback = {};
    rhino_render_session_request request{};
    request.id = std::bit_cast<rhino_uuid>(id);
    rhino_render_session state{};
    REQUIRE(rhino_render_session_read(&request, &state) == rhino_status_done);
    CHECK(state.can_pause == available);
    const auto target = pause ? Paused : Rendering;
    const auto result = rhino_render_session_pause(request.id, pause);
    const bool changes = available && status != target;
    CHECK((result == rhino_status_done) == changes);
    CHECK(playback.consulted == (status == Rendering || status == Paused));
    CHECK(playback.requests == (changes ? std::vector{target} : std::vector<IRhRdkRenderSession::Status>{}));
}

TEST_CASE("A worker cannot look up even a missing render session", "[rhino][render]") {
    ON::Begin();
    const auto id = std::bit_cast<rhino_uuid>(ON_CreateId());
    SECTION("Playback requires the main thread before resolving the id") {
        auto result = rhino_status_done;
        std::jthread{[&] { result = rhino_render_session_pause(id, true); }}.join();
        CHECK(result == rhino_status_declined);
        CHECK(rhino_render_session_pause(id, true) == rhino_status_missing);
    }
    SECTION("A capability read cannot consult a renderer from a worker") {
        rhino_render_session_request request{};
        request.id = id;
        request.by_renderer = GENERATE(false, true);
        rhino_render_session state{};
        state.can_pause = true;
        auto result = rhino_status_done;
        std::jthread{[&] { result = rhino_render_session_read(&request, &state); }}.join();
        CHECK(result == rhino_status_declined);
        CHECK_FALSE(state.can_pause);
    }
}
