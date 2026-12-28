#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <filesystem>
#include <format>
#include <ranges>
#include <string_view>
#include <thread>
#include <vector>

#include "background.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto path_of(pid_t process) -> std::filesystem::path {
    std::array<char, PROC_PIDPATHINFO_MAXSIZE> text{};
    return proc_pidpath(process, text.data(), text.size()) > 0 ? std::filesystem::path{text.data()} : std::filesystem::path{};
}

auto runs_elsewhere(std::string_view executable) -> bool {
    std::vector<pid_t> processes(static_cast<std::size_t>(std::max(proc_listallpids(nullptr, 0), 0)));
    const int listed = proc_listallpids(processes.data(), static_cast<int>(processes.size() * sizeof(pid_t)));
    return std::ranges::any_of(processes | std::views::take(std::max(listed, 0)), [&](pid_t process) { return process != getpid() && path_of(process).filename() == executable; });
}

auto outlast(std::string_view executable) -> bool {
    return std::ranges::any_of(std::views::iota(0), [&](int) {
        const bool open = runs_elsewhere(executable);
        std::this_thread::sleep_for(std::chrono::seconds{open ? 1 : 0});
        return !open;
    });
}

auto claim_of(std::string_view executable) -> int {
    std::array<char, PATH_MAX> folder{};
    const bool stated = confstr(_CS_DARWIN_USER_TEMP_DIR, folder.data(), folder.size()) > 0U;
    return stated ? ::open((std::filesystem::path{folder.data()} / std::format("{}.lock", executable)).c_str(), O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR) : -1;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto background_claim(const char* executable) noexcept -> bool {
    const int claim = claim_of(executable);
    return claim >= 0 && flock(claim, LOCK_EX) == 0 && outlast(executable);
}
