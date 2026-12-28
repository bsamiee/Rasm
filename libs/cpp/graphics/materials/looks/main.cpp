#include <algorithm>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <memory>
#include <print>
#include <string>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/library.h"
#include "graphics/scheduling/outcome.hpp"
#include "looks.hpp"

// --- [ENTRY_POINT] ---------------------------------------------------------------------

auto main(int count, char** words) -> int {
    const auto arguments = data::outcomes::borrowed(words, static_cast<std::size_t>(count));
    std::ifstream shaders{arguments[2]};
    material_library* opened{};
    material_library_open(materials_interface_digest, nullptr, nullptr, 0U, nullptr, &opened, nullptr);
    const std::unique_ptr<material_library, std::constant_wrapper<material_library_destroy>> library{opened};
    const auto refused = graphics::materials::write_looks(*library, arguments[1], std::string{std::istreambuf_iterator<char>{shaders}, {}});
    std::ranges::for_each(refused, [](const std::string& reason) static { std::println(stderr, "{}", reason); });
    return EXIT_SUCCESS;
}
