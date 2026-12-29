#include "headless_document.hxx"

#import <Foundation/NSPathUtilities.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>

#include <algorithm>
#include <cstdlib>
#include <optional>

#include "background.h"
#include "geometry_kernel.hxx"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HOST]

extern "C" auto RhinoMacLibraryStart(bool headless) -> void;

namespace {

auto start() -> bool {
    NSString* const domain = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString* const alerts = [domain stringByAppendingPathExtension:@"log"];
    const auto launch = [] static {
        RhinoMacLibraryStart(true);
        const auto finish = [] static noexcept {
            @autoreleasepool {
                MacRhinoApp().OnClose();
                MacRhinoApp().ExitApp();
                ON_SetWorkerThreadTestCancel(nullptr);
            }
        };
        return RhinoApp().IsHeadless() && std::atexit(finish) == 0;
    };
    return test::claim_rhino() && background_install(domain.fileSystemRepresentation, alerts.fileSystemRepresentation) && launch();
}

}

// --- [DOCUMENTS]

namespace test {

auto Headless_document::create() -> unsigned int {
    CRhinoCreateDocumentOptions options;
    options.SetCreateHeadless(true);
    options.SetCreateDefaultViews(false);
    return RhinoApp().IsHeadless() || start() ? CRhinoDoc::CreateDocument(nullptr, &options) : CRhinoDoc::NullRuntimeSerialNumber;
}

auto Headless_document::Close::operator()(unsigned int serial) noexcept -> void {
    const auto close = [serial] {
        const auto* const found = CRhinoDoc::FromRuntimeSerialNumber(serial);
        return found != nullptr && !found->IsClosing() && !CRhinoDoc::CloseDocument(serial) ? std::optional{serial} : std::nullopt;
    };
    std::ranges::for_each(close(), [](unsigned int) static noexcept { __builtin_verbose_trap("Rhino headless document", "CloseDocument refused the owned document"); });
}

}
