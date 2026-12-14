#pragma once

#include <atomic>
#include <cstdint>

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Objc_traffic {
    static std::atomic<std::uint64_t> retain __asm__("_rasm_bench_objc_retain");
    static std::atomic<std::uint64_t> release __asm__("_rasm_bench_objc_release");
    static std::atomic<std::uint64_t> autorelease __asm__("_rasm_bench_objc_autorelease");
    static std::atomic<std::uint64_t> msg_send __asm__("_rasm_bench_objc_msg_send");
};

}
