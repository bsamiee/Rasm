#include <benchmark/benchmark_api.h>

#include <array>
#include <cstddef>

#include "bench/runner.hpp"
#include "cases.hpp"

namespace document = rasm::bench::document;

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    ON::Begin();
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array{
            benchmark::RegisterBenchmark("document/text_meshes_read", document::text_meshes_read)->ArgNames({"characters", "tolerance_um"})->ArgsProduct({{8, 64, 512}, {10, 1000}}),
        };
    });
}
