#pragma once

#include <boost/scope/unique_resource.hpp>
#include <dispatch/dispatch.h>
#include <opennurbs.h>
#include <pthread.h>
#include <rhinoSdkApp.h>
#include <rhinoSdkDoc.h>

#include <algorithm>
#include <optional>

namespace test {

// --- [SERVICES] ------------------------------------------------------------------------

class Headless_document {
    static auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

    struct Serial {
        static auto make_default() noexcept -> unsigned int { return CRhinoDoc::NullRuntimeSerialNumber; }
        static auto is_allocated(unsigned int serial) noexcept -> bool { return serial != make_default(); }
    };

    struct Close {
        static auto close(unsigned int serial) noexcept -> void {
            const auto* const doc = on_main_thread() ? CRhinoDoc::FromRuntimeSerialNumber(serial) : nullptr;
            std::ranges::for_each(doc != nullptr && !doc->IsClosing() ? std::optional{serial} : std::nullopt, CRhinoDoc::CloseDocument);
        }

        static auto operator()(unsigned int serial) noexcept -> void {
            const auto schedule = pthread_main_np() != 0 ? close : +[](unsigned int retired) static noexcept { dispatch_async(dispatch_get_main_queue(), ^{ close(retired); }); };
            schedule(serial);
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
        const auto create = [] static {
            ON::Begin();
            CRhinoCreateDocumentOptions options;
            options.SetCreateHeadless(true);
            options.SetCreateDefaultViews(false);
            return CRhinoDoc::CreateDocument(nullptr, &options);
        };
        return on_main_thread() ? create() : CRhinoDoc::NullRuntimeSerialNumber;
    }()};
};

}
