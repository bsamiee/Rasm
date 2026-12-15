#include "rhino/render/contents/data.h"

#include <boost/scope/scope_exit.hpp>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <string_view>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::render {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Data_key {
    ON_UUID plugin;
    ON_UUID id;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Content_data final : public CRhRdkContent::ICustomUserData {
public:
    Content_data(const Data_key& key, ON_wString value)
        : key_{key}, value_{std::move(value)} {}

    auto PlugInId() const -> const UUID& override { return key_.plugin; }

    auto CustomUserDataId() const -> const UUID& override { return key_.id; }

    auto Write(CRhRdkVariant& value) const -> void override { value.SetValue(value_); }

    auto Read(const CRhRdkVariant& value) -> void override { value_ = value.AsString(); }

private:
    Data_key key_;
    ON_wString value_;
};

class Data_factory final : public CRhRdkContent::CCustomUserDataFactory {
public:
    explicit Data_factory(const Data_key& key)
        : key_{key} {}

    auto PlugInId() const -> UUID override { return key_.plugin; }

    auto CustomUserDataId() const -> UUID override { return key_.id; }

    auto NewCustomUserData() const -> CRhRdkContent::ICustomUserData* override { return std::make_unique<Content_data>(key_, ON_wString{}).release(); }

private:
    Data_key key_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto key_of(const rasm_rhino_content_data_key& key) -> std::expected<Data_key, values::Rhino_error> {
    const auto decoded = std::bit_cast<Data_key>(key);
    return values::require(!ON_UuidIsNil(decoded.plugin) && !ON_UuidIsNil(decoded.id), values::Rhino_error::invalid).transform([&] { return decoded; });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_content_data_register(rasm_rhino_content_data_key key) noexcept {
    return values::boundary([&key] {
        return key_of(key).and_then([](const Data_key& asked) static {
            auto factory = std::make_unique<Data_factory>(asked);
            return values::require(RhRdkAddExtension(factory.get()) && factory.release() != nullptr, values::Rhino_error::declined);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_content_data_read(const void* content, rasm_rhino_content_data_key key, rasm_rhino_rows bytes) noexcept {
    return values::boundary(
        [bytes, asked = std::bit_cast<Data_key>(key)](const CRhRdkContent& target) {
            return values::present(target.CustomUserData(asked.id), values::Rhino_error::missing).and_then([&](const CRhRdkContent::ICustomUserData& data) {
                return values::require(data.PlugInId() == asked.plugin, values::Rhino_error::mismatched).transform([&] {
                    CRhRdkVariant held;
                    data.Write(held);
                    const ON_String text{held.AsString()};
                    values::deliver(bytes, std::string_view{text.Array(), text.UnsignedLength()});
                });
            });
        },
        values::borrowed(static_cast<const CRhRdkContent*>(content)));
}

extern "C" rasm_rhino_status rasm_rhino_content_data_write(const void* content, rasm_rhino_content_data_key key, const uint8_t* _Nullable data, size_t count) noexcept {
    return values::boundary(
        [&](const CRhRdkContent& target) {
            return values::build_from(
                [&](const Data_key& asked, std::span<const std::uint8_t> text) {
                    const auto prior = values::borrowed(target.CustomUserData(asked.id));
                    return values::require(prior.transform([&](const auto& held) { return held.PlugInId() == asked.plugin; }).value_or(true), values::Rhino_error::mismatched).and_then([&] {
                        auto supplied = std::make_unique<Content_data>(asked, ON_wString{text.data(), static_cast<int>(text.size())});
                        CRhRdkContent& edited = target.BeginChange(RhRdkChangeContext::Program);
                        const auto change = boost::scope::make_scope_exit([&] noexcept { values::contain(std::bind_front(&CRhRdkContent::EndChange, &edited)); });
                        return values::require(edited.AttachCustomUserData(supplied.get()) && supplied.release() != nullptr, values::Rhino_error::declined).transform([&] { edited.Changed(); });
                    });
                },
                key_of(key),
                values::require(std::in_range<int>(count) && count != 0U, values::Rhino_error::out_of_range).and_then([&] { return values::elements_of(data, count); }));
        },
        values::borrowed(static_cast<const CRhRdkContent*>(content)));
}

}
