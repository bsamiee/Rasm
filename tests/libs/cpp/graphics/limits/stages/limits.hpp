#pragma once

#include <cstddef>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "subject.hpp"

namespace limits {

// --- [TYPES] ---------------------------------------------------------------------------

struct Outlier {
    std::string property;
    double value;
    double least;
    double most;

    auto excess() const -> double;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

auto within(const Control& control) -> std::vector<double>;

auto outside(const Control& control) -> std::vector<double>;

auto recorded(const Subject& subject, const Preset& preset) -> std::vector<std::byte>;

auto with(std::vector<std::byte> record, const Control& control, double value) -> std::vector<std::byte>;

auto shifted(const std::vector<std::byte>& record, std::size_t bytes) -> std::vector<std::byte>;

// --- [REFUSALS]

struct Standing {
    std::vector<std::string_view> broken;
    std::vector<std::string_view> unstated;

    auto refuses(const Control& control, double value) const -> bool;
};

auto standing(const Subject& subject, const std::vector<std::byte>& record) -> Standing;

auto listed(const Subject& subject, const std::vector<std::byte>& record, const Control& control) -> bool;

// --- [VERDICTS]

auto outliers(std::span<const float> lanes, std::span<const Property> properties) -> std::vector<Outlier>;

// --- [LAWS]

auto expect_bounded_at_limits(const Subject& subject) -> void;

auto expect_return_past_limits(const Subject& subject) -> void;

auto subject(std::string_view name) -> const Subject&;

}
