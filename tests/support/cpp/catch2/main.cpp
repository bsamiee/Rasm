#include <catch2/catch_session.hpp>

#include <array>

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char* argv[]) -> int {
    constexpr std::array defaults{"", "--warn=NoAssertions", "--warn=UnmatchedTestSpec"};
    Catch::Session session;
    const int configured = session.applyCommandLine(static_cast<int>(defaults.size()), defaults.data());
    return configured != 0 ? configured : session.run(argc, argv);
}
