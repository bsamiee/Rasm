#include "headless_document.hpp"

#import <Foundation/NSPathUtilities.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <cstdlib>

#include "background.h"

// --- [HOST] ----------------------------------------------------------------------------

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
            }
        };
        return RhinoApp().IsHeadless() && std::atexit(finish) == 0;
    };
    return background_install(domain.fileSystemRepresentation, alerts.fileSystemRepresentation) && launch();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace test {

auto Headless_document::create() -> unsigned int {
    CRhinoCreateDocumentOptions options;
    options.SetCreateHeadless(true);
    options.SetCreateDefaultViews(false);
    return RhinoApp().IsHeadless() || start() ? CRhinoDoc::CreateDocument(nullptr, &options) : CRhinoDoc::NullRuntimeSerialNumber;
}

auto Headless_document::Close::operator()(unsigned int serial) noexcept -> void {
    const auto close = [](unsigned int retired) static noexcept {
        const auto open_document = [retired] {
            const auto* const found = CRhinoDoc::FromRuntimeSerialNumber(retired);
            return found != nullptr && !found->IsClosing() ? std::optional<const CRhinoDoc&>{*found} : std::nullopt;
        };
        const auto unclosed = on_main_thread() && open_document() && !CRhinoDoc::CloseDocument(retired) ? open_document() : std::nullopt;
        std::ranges::for_each(unclosed, [](const CRhinoDoc&) static noexcept { __builtin_verbose_trap("Rhino headless document", "CloseDocument refused the owned document"); });
    };
    pthread_main_np() != 0 ? close(serial) : dispatch_async(dispatch_get_main_queue(), ^{
        close(serial);
    });
}

}
