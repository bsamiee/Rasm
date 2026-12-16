#pragma once

#include <boost/scope/unique_resource.hpp>

#include <cstdint>

namespace test {

// --- [SERVICES] ------------------------------------------------------------------------

struct Headless_document {
    struct Close {
        static auto operator()(std::uint32_t serial) noexcept -> void { CRhinoDoc::CloseDocument(serial); }
    };

    const boost::scope::unique_resource<std::uint32_t, Close> ownership = [] {
        ON::Begin();
        CRhinoCreateDocumentOptions options;
        options.SetCreateHeadless(true);
        options.SetCreateDefaultViews(false);
        return boost::scope::make_unique_resource_checked(CRhinoDoc::CreateDocument(L"", &options), CRhinoDoc::NullRuntimeSerialNumber, Close{});
    }();
    CRhinoDoc* const document = ownership ? CRhinoDoc::FromRuntimeSerialNumber(ownership.get()) : nullptr;

    auto ready() const -> bool { return document != nullptr && document->IsHeadless(); }
};

}
