#include "rhino/render/contents/data.h"

#include <boost/scope/scope_exit.hpp>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <span>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/rows.h"

namespace rhino::render {

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

class Content_data final : public CRhRdkContent::ICustomUserData {
public:
    Content_data(ON_UUID plugin, ON_UUID key, ON_wString value)
        : plugin_{plugin}, key_{key}, value_{std::move(value)} {}

    auto PlugInId() const -> const UUID& override { return plugin_; }

    auto CustomUserDataId() const -> const UUID& override { return key_; }

    auto Write(CRhRdkVariant& value) const -> void override { value.SetValue(value_); }

    auto Read(const CRhRdkVariant& value) -> void override { value_ = value.AsString(); }

private:
    ON_UUID plugin_;
    ON_UUID key_;
    ON_wString value_;
};

class Data_factory final : public CRhRdkContent::CCustomUserDataFactory {
public:
    Data_factory(ON_UUID plugin, ON_UUID key)
        : plugin_{plugin}, key_{key} {}

    auto PlugInId() const -> UUID override { return plugin_; }

    auto CustomUserDataId() const -> UUID override { return key_; }

    auto NewCustomUserData() const -> CRhRdkContent::ICustomUserData* override { return std::make_unique<Content_data>(plugin_, key_, ON_wString{}).release(); }

private:
    ON_UUID plugin_;
    ON_UUID key_;
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_content_data_register(rasm_rhino_content_data_key key) noexcept {
    return values::boundary([owner = std::bit_cast<ON_UUID>(key.plugin), id = std::bit_cast<ON_UUID>(key.key)] {
        return values::require(!ON_UuidIsNil(owner) && !ON_UuidIsNil(id), values::Rhino_error::invalid).and_then([&] {
            auto factory = std::make_unique<Data_factory>(owner, id);
            return values::require(RhRdkAddExtension(factory.get()), values::Rhino_error::declined).transform([&] { const auto _ = factory.release(); });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_content_data_read(const void* content, rasm_rhino_content_data_key key, rasm_rhino_rows bytes) noexcept {
    return values::boundary(
        [bytes, owner = std::bit_cast<ON_UUID>(key.plugin), id = std::bit_cast<ON_UUID>(key.key)](const CRhRdkContent& target) {
            return values::present(target.CustomUserData(id), values::Rhino_error::declined).and_then([&](const CRhRdkContent::ICustomUserData& data) {
                return values::require(data.PlugInId() == owner, values::Rhino_error::mismatched).transform([&] {
                    CRhRdkVariant held;
                    data.Write(held);
                    const ON_String text{held.AsString()};
                    values::deliver(bytes, std::span{text.Array(), static_cast<std::size_t>(text.Length())});
                });
            });
        },
        values::borrowed(static_cast<const CRhRdkContent*>(content)));
}

extern "C" rasm_rhino_status rasm_rhino_content_data_write(const void* content, rasm_rhino_content_data_key key, const uint8_t* _Nullable data, size_t count) noexcept {
    return values::boundary(
        [data, count, owner = std::bit_cast<ON_UUID>(key.plugin), id = std::bit_cast<ON_UUID>(key.key)](const CRhRdkContent& target) {
            const auto held = values::borrowed(target.CustomUserData(id));
            return values::all(values::require(!ON_UuidIsNil(owner) && !ON_UuidIsNil(id), values::Rhino_error::invalid),
                values::require(std::in_range<int>(count) && count != 0U, values::Rhino_error::out_of_range),
                values::require(held.transform([&](const auto& prior) { return prior.PlugInId() == owner; }).value_or(true), values::Rhino_error::mismatched))
                .and_then([&] { return values::elements_of(data, count); })
                .and_then([&](std::span<const std::uint8_t> text) {
                    auto supplied = std::make_unique<Content_data>(owner, id, ON_wString{text.data(), static_cast<int>(text.size())});
                    CRhRdkContent& edited = target.BeginChange(RhRdkChangeContext::Program);
                    const auto change = boost::scope::make_scope_exit([&] noexcept { values::contain(std::bind_front(&CRhRdkContent::EndChange, &edited)); });
                    return values::require(edited.AttachCustomUserData(supplied.get()), values::Rhino_error::declined).transform([&] {
                        const auto _ = supplied.release();
                        edited.Changed();
                    });
                });
        },
        values::borrowed(static_cast<const CRhRdkContent*>(content)));
}

}
