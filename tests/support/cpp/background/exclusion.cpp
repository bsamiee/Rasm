#include <libproc.h>
#include <sys/event.h>
#include <sys/fcntl.h>
#include <sys/proc_info.h>
#include <sys/syslimits.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <string_view>
#include <type_traits>
#include <vector>

#include "background.h"
#include "data/outcomes/traversal.hxx"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto outlast(std::string_view executable) -> bool {
    const pid_t self = getpid();
    const auto find_other = [&] -> pid_t {
        const int estimate = proc_listallpids(nullptr, 0);
        std::vector<pid_t> processes(static_cast<std::size_t>(std::max(estimate, 0)));
        const int listed = estimate >= 0 ? proc_listallpids(processes.data(), static_cast<int>(processes.size() * sizeof(pid_t))) : -1;
        const auto running = processes | std::views::take(std::max(listed, 0));
        const auto found = std::ranges::find_if(running, [&](pid_t process) {
            std::array<char, PROC_PIDPATHINFO_MAXSIZE> text{};
            return process != self && proc_pidpath(process, text.data(), text.size()) > 0 && std::filesystem::path{text.data()}.filename() == executable;
        });
        return listed < 0 ? -1 : found == running.end() ? 0 : *found;
    };
    const auto exited = [](pid_t process) static noexcept {
        const int queue = kqueue();
        const kevent64_s change{.ident = static_cast<std::uint64_t>(process), .filter = EVFILT_PROC, .flags = EV_ADD | EV_ONESHOT, .fflags = NOTE_EXIT};
        kevent64_s event{};
        const int received = queue < 0 ? -1 : kevent64(queue, &change, 1, &event, 1, 0U, nullptr);
        const bool again = received < 0 ? errno == ESRCH || errno == EINTR : received == 1 && ((event.flags & EV_ERROR) == 0 || event.data == ESRCH);
        return queue >= 0 && ::close(queue) == 0 && again;
    };
    return data::outcomes::iterate(find_other(), [&](pid_t process) -> std::optional<pid_t> { return process > 0 && exited(process) ? std::optional{find_other()} : std::nullopt; }) == 0;
}

auto contain(auto operation) noexcept -> bool try { return operation(); } catch (...) {
    return false;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto background_claim(const char* executable) noexcept -> bool {
    return contain([name = std::string_view{executable}] {
        std::array<char, PATH_MAX> folder{};
        const std::size_t length = confstr(_CS_DARWIN_USER_TEMP_DIR, folder.data(), folder.size());
        const mode_t mode = S_IRUSR | S_IWUSR;
        const std::unique_ptr<std::remove_pointer_t<filesec_t>, decltype(&filesec_free)> security{length > 0U && length <= folder.size() ? filesec_init() : nullptr, filesec_free};
        const auto claim = [&] {
            const auto path = std::filesystem::path{folder.data()} / std::format("{}.lock", name);
            const int fd = openx_np(path.c_str(), O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC, security.get());
            const bool held = fd >= 0 && contain([&] { return outlast(name); });
            const auto release = [fd] {
                ::close(fd);
                return false;
            };
            return held || (fd >= 0 && release());
        };
        return security != nullptr && filesec_set_property(security.get(), FILESEC_MODE, &mode) == 0 && claim();
    });
}
