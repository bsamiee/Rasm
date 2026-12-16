#pragma once

namespace bench {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Close>
struct Releases {
    static auto operator()(auto* held) noexcept -> void { Close(held); }
};

}
