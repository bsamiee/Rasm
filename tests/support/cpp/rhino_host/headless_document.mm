#include "headless_document.hxx"

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <format>
#include <ranges>

#import <AppKit/NSDocument.h>
#import <AppKit/NSDocumentController.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSPathUtilities.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#include <boost/scope/scope_exit.hpp>
#include <rhinoSdkRhinoVersion.h>

#include "background.h"
#include "geometry_kernel.hxx"
#include "library_session.hxx"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HOST]

extern "C" auto RhinoMacLibraryStart(bool headless) -> void;

namespace {

auto seed_profile(NSDictionary<NSString*, NSString*>* environment) -> bool {
    NSString* const source = environment[@"HOST_APPLICATION_SUPPORT"];
    NSString* const home = environment[@"CFFIXED_USER_HOME"];
    const auto seed = [](const std::filesystem::path& support, const std::filesystem::path& destination) static {
        const std::filesystem::path release = std::filesystem::path{"Rhinoceros"} / std::format("{}.0", RhinoVersion::Major());
        const std::array registration{std::filesystem::path{"RegInfo.json"}, release / "License Manager", release / "keypairs"};
        auto available = registration | std::views::filter([&](const auto& path) {
            const auto status = std::filesystem::symlink_status(support / path);
            return path.has_parent_path() ? std::filesystem::is_directory(status) : std::filesystem::is_regular_file(status);
        });
        std::ranges::for_each(available, [&](const auto& path) {
            std::filesystem::create_directories((destination / path).parent_path());
            std::filesystem::copy(
                support / path, destination / path, std::filesystem::copy_options::recursive | std::filesystem::copy_options::skip_symlinks | std::filesystem::copy_options::skip_existing);
        });
        return !available.empty();
    };
    return source.isAbsolutePath && home.isAbsolutePath
           && seed(std::filesystem::path{source.fileSystemRepresentation} / "McNeel", std::filesystem::path{home.fileSystemRepresentation} / "Library" / "Application Support" / "McNeel");
}

auto start(NSDictionary<NSString*, NSString*>* _Nullable environment) -> bool {
    NSString* const domain = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString* const alerts = [domain stringByAppendingPathExtension:@"log"];
    const auto launch = [headless = environment == nil] {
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
    [[clang::no_destroy]] static const bool started =
        test::claim_rhino() && (environment == nil || seed_profile(environment)) && background_install(domain.fileSystemRepresentation, alerts.fileSystemRepresentation) && launch();
    return started;
}

}

// --- [DOCUMENTS]

namespace test {

auto Headless_document::create() -> unsigned int {
    CRhinoCreateDocumentOptions options;
    options.SetCreateHeadless(true);
    options.SetCreateDefaultViews(false);
    return RhinoApp().IsHeadless() || start(nil) ? CRhinoDoc::CreateDocument(nullptr, &options) : CRhinoDoc::NullRuntimeSerialNumber;
}

auto open_viewed_document(NSDictionary<NSString*, NSString*>* environment) -> std::shared_ptr<CRhinoDoc> {
    NSError* error = nil;
    NSDocument* const window =
        pthread_main_np() != 0 && start(environment) && !RhinoApp().IsHeadless() ? [NSDocumentController.sharedDocumentController openUntitledDocumentAndDisplay:NO error:&error] : nil;
    const auto documents = std::views::indices(window != nil ? MacRhinoApp().GetOpenDocumentCount() : 0);
    const auto owned = std::ranges::find_if(documents, [window](int index) {
        const auto* const doc = MacRhinoApp().GetOpenDocument(index);
        return doc != nullptr && doc->GetMRDocument() == window;
    });
    return {owned == documents.end() ? nullptr : MacRhinoApp().GetOpenDocument(*owned), [window](CRhinoDoc*) noexcept {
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
