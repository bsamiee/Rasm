#pragma once

#include <boost/scope/unique_resource.hpp>
#include <dispatch/dispatch.h>
#include <opennurbs.h>
#include <pthread.h>
#include <rhinoSdkApp.h>
#include <rhinoSdkDoc.h>

namespace test {

// --- [SERVICES] ------------------------------------------------------------------------

class Headless_document {
    static auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

    struct Serial {
        static auto make_default() noexcept -> unsigned int { return CRhinoDoc::NullRuntimeSerialNumber; }
        static auto is_allocated(unsigned int serial) noexcept -> bool { return serial != make_default(); }
    };

    struct Close {
        static auto operator()(unsigned int serial) noexcept -> void {
            const auto close = [serial] noexcept {
                if (!on_main_thread()) {
                    return;
                }
                if (const auto* doc = CRhinoDoc::FromRuntimeSerialNumber(serial); doc != nullptr && !doc->IsClosing()) {
                    (void)CRhinoDoc::CloseDocument(serial);
                }
            };
            pthread_main_np() != 0 ? close() : dispatch_async(dispatch_get_main_queue(), ^{ close(); });
        }
    };

public:
    Headless_document() = default;
    Headless_document(Headless_document&&) = delete;
    auto operator=(Headless_document&&) -> Headless_document& = delete;

    auto serial() const noexcept -> unsigned int { return ownership_.get(); }

    auto document() const & [[clang::lifetimebound]] -> CRhinoDoc* _Nullable {
        const auto found = ownership_ && on_main_thread() ? CRhinoDoc::FromRuntimeSerialNumber(serial()) : nullptr;
        return found != nullptr && found->IsAvailable() ? found : nullptr;
    }

    auto document() const && -> CRhinoDoc* _Nullable = delete("Borrow the document from a named fixture.");

    auto ready() const -> bool {
        const auto* found = document();
        return found != nullptr && found->IsHeadless();
    }

private:
    const boost::scope::unique_resource<unsigned int, Close, Serial> ownership_{[] static {
        if (!on_main_thread()) {
            return CRhinoDoc::NullRuntimeSerialNumber;
        }
        ON::Begin();
        CRhinoCreateDocumentOptions options;
        options.SetCreateHeadless(true);
        options.SetCreateDefaultViews(false);
        return CRhinoDoc::CreateDocument(nullptr, &options);
    }()};
};

}
