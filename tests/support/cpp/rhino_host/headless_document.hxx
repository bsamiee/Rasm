#pragma once

#include <memory>
#include <optional>

#import <Foundation/NSDictionary.h>
#import <Foundation/NSString.h>
#include <boost/scope/unique_resource.hpp>
#include <opennurbs.h>
#include <pthread.h>
#include <rhinoSdkApp.h>
#include <rhinoSdkDoc.h>

namespace test {

// --- [TYPES] ---------------------------------------------------------------------------

class Headless_document {
    struct Serial {
        static auto make_default() noexcept -> unsigned int { return CRhinoDoc::NullRuntimeSerialNumber; }

        static auto is_allocated(unsigned int serial) noexcept -> bool { return serial != make_default(); }
    };

    struct Close {
        static auto operator()(unsigned int serial) noexcept -> void;
    };

    static auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

    static auto create() -> unsigned int;

    const boost::scope::unique_resource<unsigned int, Close, Serial> ownership_{on_main_thread() ? create() : CRhinoDoc::NullRuntimeSerialNumber};

public:
    static constexpr auto tags = "[isolated][rhino]";

    Headless_document() = default;
    Headless_document(Headless_document&&) = delete;
    auto operator=(Headless_document&&) -> Headless_document& = delete;

    auto serial() const noexcept -> unsigned int { return ownership_.get(); }

    auto document() const& [[clang::lifetimebound]] -> std::optional<CRhinoDoc&> {
        auto* const found = on_main_thread() ? CRhinoDoc::FromRuntimeSerialNumber(serial()) : nullptr;
        return found != nullptr && found->IsAvailable() ? std::optional<CRhinoDoc&>{*found} : std::nullopt;
    }

    auto document() const&& -> std::optional<CRhinoDoc&> = delete("Borrow the document from a named fixture.");

    auto ready() const -> bool { return document().transform(&CRhinoDoc::IsHeadless).value_or(false); }
};

auto open_viewed_document(NSDictionary<NSString*, NSString*>* environment) -> std::shared_ptr<CRhinoDoc>;

}
