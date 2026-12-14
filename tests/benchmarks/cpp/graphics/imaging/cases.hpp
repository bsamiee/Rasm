#pragma once

#include <expected>
#include <memory>
#include <string>

#include "images.hpp"

namespace rasm::bench::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto register_optics(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_procedural(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_finish(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_analysis(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_color(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_present(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_pipeline(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

}
