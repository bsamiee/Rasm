#include <catch2/catch_session.hpp>

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char* argv[]) -> int {
    Catch::Session session;
    session.configData().warnings = static_cast<Catch::WarnAbout::What>(Catch::WarnAbout::NoAssertions | Catch::WarnAbout::UnmatchedTestSpec);
    return session.run(argc, argv);
}
