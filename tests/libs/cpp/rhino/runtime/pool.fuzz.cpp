#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <expected>
#include <optional>
#include <print>
#include <span>
#include <string>

#include "model.hpp"
#include "rhino/runtime/decoding.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size) {
    const std::optional<std::string> disagreement = rasm::rhino::elements_of(data, size).transform(rasm::rhino::tests::replayed).value_or(std::string{"null input with a size"});
    if (disagreement) {
        std::println(stderr, "{}", *disagreement);
        std::abort();
    }
    return 0;
}
