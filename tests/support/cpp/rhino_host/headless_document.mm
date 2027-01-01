#include "headless_document.hxx"

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <ranges>

#include <boost/scope/scope_exit.hpp>
#import <AppKit/NSDocument.h>
#import <AppKit/NSDocumentController.h>
#import <Foundation/NSPathUtilities.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>

#include "background.h"
#include "geometry_kernel.hxx"
#include "library_session.hxx"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HOST]

extern "C" auto RhinoMacLibraryStart(bool headless) -> void;

namespace {

enum class Application { headless, windowed };

auto start(Application mode) -> bool {
    NSString* const domain = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString* const alerts = [domain stringByAppendingPathExtension:@"log"];
    const auto launch = [headless = mode == Application::headless] {
        RhinoMacLibraryStart(headless);
        const auto refresh = [] static {
            background_license_progress_set(1);
            const boost::scope::scope_exit restore{[] static noexcept { background_license_progress_set(0); }};
            return RhinoApp().RefreshRhinoLicense();
        };
        const auto finish = [] static noexcept {
            @autoreleasepool {
                MacRhinoApp().OnClose();
                MacRhinoApp().ExitApp();
                ON_SetWorkerThreadTestCancel(nullptr);
            }
        };
        return std::atexit(finish) == 0 && RhinoApp().IsHeadless() == headless
            && (headless || RhinoApp().CanSave() || (refresh() && test::await_main_loop(std::chrono::steady_clock::now, [] static { return RhinoApp().CanSave(); })));
    };
    static const bool started = test::claim_rhino() && background_install(domain.fileSystemRepresentation, alerts.fileSystemRepresentation) && launch();
    return started;
}

}

// --- [DOCUMENTS]

namespace test {

auto Headless_document::create() -> unsigned int {
    CRhinoCreateDocumentOptions options;
    options.SetCreateHeadless(true);
    options.SetCreateDefaultViews(false);
    return RhinoApp().IsHeadless() || start(Application::headless) ? CRhinoDoc::CreateDocument(nullptr, &options) : CRhinoDoc::NullRuntimeSerialNumber;
}

auto open_viewed_document() -> std::shared_ptr<CRhinoDoc> {
    NSError* error = nil;
    NSDocument* const window = pthread_main_np() != 0 && start(Application::windowed) && !RhinoApp().IsHeadless()
        ? [NSDocumentController.sharedDocumentController openUntitledDocumentAndDisplay:NO error:&error]
        : nil;
    const auto documents = std::views::indices(window != nil ? MacRhinoApp().GetOpenDocumentCount() : 0)
        | std::views::transform([](int index) static { return MacRhinoApp().GetOpenDocument(index); });
    const auto owned = std::ranges::find_if(documents, [window](const CRhinoDoc* doc) { return doc != nullptr && doc->GetMRDocument() == window; });
    return {owned == documents.end() ? nullptr : *owned, [window](CRhinoDoc*) noexcept {
        [window updateChangeCount:NSChangeCleared];
        [window close];
    }};
}

auto Headless_document::Close::operator()(unsigned int serial) noexcept -> void {
    const auto* const found = CRhinoDoc::FromRuntimeSerialNumber(serial);
    const auto finish = found == nullptr || found->IsClosing() || CRhinoDoc::CloseDocument(serial) ? +[] static noexcept {} : +[] static noexcept {
        __builtin_verbose_trap("Rhino headless document", "CloseDocument refused the owned document");
    };
    finish();
}

}
