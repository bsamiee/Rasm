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

// --- [TYPES] ---------------------------------------------------------------------------

class Headless_document {
    static auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

    struct Serial {
        static auto make_default() noexcept -> unsigned int { return CRhinoDoc::NullRuntimeSerialNumber; }

        static auto is_allocated(unsigned int serial) noexcept -> bool { return serial != make_default(); }
    };

    struct Close {
        static auto close(unsigned int serial) noexcept -> void {
            const auto open_document = [serial] {
                const auto* const found = CRhinoDoc::FromRuntimeSerialNumber(serial);
                return found != nullptr && !found->IsClosing() ? std::optional<const CRhinoDoc&>{*found} : std::nullopt;
            };
            const auto unclosed = on_main_thread() && open_document() && !CRhinoDoc::CloseDocument(serial) ? open_document() : std::nullopt;
            std::ranges::for_each(unclosed, [](const CRhinoDoc&) static noexcept { __builtin_verbose_trap("Rhino headless document", "CloseDocument refused the owned document"); });
        }

        static auto operator()(unsigned int serial) noexcept -> void {
            const auto schedule = pthread_main_np() != 0 ? close : +[](unsigned int retired) static noexcept {
                dispatch_async(dispatch_get_main_queue(), ^{
                    close(retired);
                });
            };
            schedule(serial);
        }
    };

public:
    static constexpr auto tags = "[isolated][rhino]";

    Headless_document() = default;
    Headless_document(Headless_document&&) = delete;
    auto operator=(Headless_document&&) -> Headless_document& = delete;

    auto serial() const noexcept -> unsigned int { return ownership_.get(); }

    auto document() const& [[clang::lifetimebound]] -> std::optional<CRhinoDoc&> {
        auto* const found = ownership_ && on_main_thread() ? CRhinoDoc::FromRuntimeSerialNumber(serial()) : nullptr;
        return found != nullptr && found->IsAvailable() ? std::optional<CRhinoDoc&>{*found} : std::nullopt;
    }

    auto document() const&& -> std::optional<CRhinoDoc&> = delete("Borrow the document from a named fixture.");

    auto ready() const -> bool { return document().transform(&CRhinoDoc::IsHeadless).value_or(false); }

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
