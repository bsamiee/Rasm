#include <algorithm>
#include <array>
#include <chrono>
#include <filesystem>

#include "bench/runner.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    @autoreleasepool {
        record_gpu_context();
        const auto context = open_context(std::chrono::steady_clock::now, std::filesystem::temp_directory_path);
        std::ranges::for_each(
            std::array{
                imaging::register_optics,
                imaging::register_camera,
                imaging::register_film,
                imaging::register_focus,
                imaging::register_video,
                imaging::register_warping,
                imaging::register_painting,
                imaging::register_procedural,
                imaging::register_filters,
                imaging::register_finish,
                imaging::register_analysis,
                imaging::register_color,
                imaging::register_masks,
                imaging::register_print,
                imaging::register_present
            },
            [&](auto register_suite) { register_suite(context); });
    }
}
