#include <cstdint>
#include <string>

#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef REJECT_THROWING_MOVE
struct Throwing {
    Throwing(Throwing&&) noexcept(false);
};

using Rejected = rasm::rhino::Pool<Throwing>; // expected-error {{constraints not satisfied for class template 'Pool'}}
#endif

#ifdef REJECT_UNRELEASED_CALLBACKS
struct Unreleased {
    void* context;
};

using Rejected = rasm::rhino::Registration<Unreleased>; // expected-error {{constraints not satisfied for class template 'Registration'}}
#endif

#ifdef REJECT_OWNING_CALLBACKS
struct Owning {
    std::string context;
    void (*released)(std::string context);
};

using Rejected = rasm::rhino::Registration<Owning>; // expected-error {{constraints not satisfied for class template 'Registration'}}
#endif

#ifdef REJECT_MIXED_FLAGS
enum class Left : std::uint8_t {
    Bit = 1U,
};
enum class Right : std::uint8_t {
    Bit = 2U,
};

constexpr auto rejected = rasm::rhino::flag_set_of<Left::Bit, Right::Bit>(0U); // expected-error {{no matching function for call to 'flag_set_of'}}
#endif
