#include <fcntl.h>
#include <libproc.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <string_view>
#include <type_traits>
#include <vector>

#include "background.h"
#include "data/outcomes/traversal.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto path_of(pid_t process) -> std::filesystem::path {
    std::array<char, PROC_PIDPATHINFO_MAXSIZE> text{};
    return proc_pidpath(process, text.data(), text.size()) > 0 ? std::filesystem::path{text.data()} : std::filesystem::path{};
}

auto other_process(std::string_view executable) -> pid_t {
    std::vector<pid_t> processes(static_cast<std::size_t>(std::max(proc_listallpids(nullptr, 0), 0)));
    const int listed = proc_listallpids(processes.data(), static_cast<int>(processes.size() * sizeof(pid_t)));
    const auto running = processes | std::views::take(std::max(listed, 0));
    const auto found = std::ranges::find_if(running, [&](pid_t process) { return process != getpid() && path_of(process).filename() == executable; });
    return listed < 0 ? -1 : found == running.end() ? 0 : *found;
}

auto exited(pid_t process) -> bool {
    const int queue = kqueue();
    const kevent64_s change{.ident = static_cast<std::uint64_t>(process), .filter = EVFILT_PROC, .flags = EV_ADD | EV_ONESHOT, .fflags = NOTE_EXIT};
    kevent64_s event{};
    const int received = queue < 0 ? -1 : kevent64(queue, &change, 1, &event, 1, 0U, nullptr);
    const bool again = received < 0 ? errno == ESRCH || errno == EINTR : received == 1 && ((event.flags & EV_ERROR) == 0 || event.data == ESRCH);
    return queue >= 0 && ::close(queue) == 0 && again;
}

auto outlast(std::string_view executable) -> bool {
    return data::outcomes::iterate(other_process(executable), [&](pid_t process) -> std::optional<pid_t> {
        return process > 0 && exited(process) ? std::optional{other_process(executable)} : std::nullopt;
    }) == 0;
}

auto locked(const std::filesystem::path& path) -> int {
    const mode_t mode = S_IRUSR | S_IWUSR;
    const std::unique_ptr<std::remove_pointer_t<filesec_t>, std::constant_wrapper<filesec_free>> security{filesec_init()};
    return security != nullptr && filesec_set_property(security.get(), FILESEC_MODE, &mode) == 0 ? openx_np(path.c_str(), O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC, security.get()) : -1;
}

auto claim_of(std::string_view executable) -> int {
    std::array<char, PATH_MAX> folder{};
    const bool stated = confstr(_CS_DARWIN_USER_TEMP_DIR, folder.data(), folder.size()) > 0U;
    return stated ? locked(std::filesystem::path{folder.data()} / std::format("{}.lock", executable)) : -1;
}

auto attempt(auto operation, auto failure) noexcept {
    try {
        return operation();
    } catch (...) {
        return failure;
    }
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto background_claim(const char* executable) noexcept -> bool {
    const int claim = attempt([&] { return claim_of(executable); }, -1);
    const auto refused = [&] {
        ::close(claim);
        return false;
    };
    return claim >= 0 && (attempt([&] { return outlast(executable); }, false) || refused());
}
