#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFBundle.h>
#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFDate.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFError.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFPropertyList.h>
#include <CoreFoundation/CFString.h>
#include <CoreFoundation/CFURL.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGDataProvider.h>
#include <CoreGraphics/CGImage.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <Kernel/kern/cs_blobs.h>
#include <Security/CSCommon.h>
#include <Security/SecBase.h>
#include <Security/SecCertificate.h>
#include <Security/SecCode.h>
#include <Security/SecItem.h>
#include <Security/SecRequirement.h>
#include <Security/SecStaticCode.h>
#include <Security/SecTrust.h>
#include <dispatch/base.h>
#include <dispatch/object.h>
#include <dispatch/queue.h>
#include <dispatch/source.h>
#include <dlfcn.h>
#include <launch.h>
#include <libkern/OSThermalNotification.h>
#include <libproc.h>
#include <mach-o/loader.h>
#include <mach-o/utils.h>
#include <mach/host_info.h>
#include <mach/kern_return.h>
#include <mach/mach_error.h>
#include <mach/mach_host.h>
#include <mach/mach_init.h>
#include <mach/mach_port.h>
#include <mach/mach_time.h>
#include <mach/mach_traps.h>
#include <mach/task.h>
#include <mach/task_info.h>
#include <mach/vm_page_size.h>
#include <mach/vm_statistics.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <notify.h>
#include <paths.h>
#include <sys/errno.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <climits>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <format>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rasm_darwin_exports.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(sizeof(void*) == 8, "node:ffi pointers require 64-bit Darwin");
static_assert(sizeof(CFIndex) == 8 && sizeof(mach_port_t) == 4 && sizeof(pid_t) == 4, "Darwin FFI scalar widths mismatch");

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Type>
struct Ffi_type {
    static consteval auto name() noexcept -> std::string_view {
        if constexpr (std::is_pointer_v<Type>) {
            return "pointer";
        } else if constexpr (std::is_enum_v<Type>) {
            return Ffi_type<std::remove_cv_t<std::underlying_type_t<Type>>>::name();
        } else if constexpr (std::is_integral_v<Type> && sizeof(Type) <= 8) {
            return std::array{std::array{"u8", "u16", "u32", "u64"}, std::array{"i8", "i16", "i32", "i64"}}[std::is_signed_v<Type>][std::countr_zero(sizeof(Type))];
        } else {
            static_assert(false, "node:ffi passes no struct, union, block, 128-bit integer, or long double by value");
        }
    }
};

template <>
struct Ffi_type<void> {
    static consteval auto name() noexcept -> std::string_view { return "void"; }
};

template <>
struct Ffi_type<bool> {
    static consteval auto name() noexcept -> std::string_view { return "bool"; }
};

template <>
struct Ffi_type<float> {
    static consteval auto name() noexcept -> std::string_view { return "f32"; }
};

template <>
struct Ffi_type<double> {
    static consteval auto name() noexcept -> std::string_view { return "f64"; }
};

template <typename Type>
consteval auto type_name() noexcept -> std::string_view {
    return Ffi_type<std::remove_cv_t<Type>>::name();
}

static_assert(type_name<void>() == "void" && type_name<bool>() == "bool" && type_name<float>() == "f32" && type_name<double>() == "f64", "FFI scalar names mismatch");

template <typename Type>
consteval auto argument_names() noexcept {
    using Plain = std::remove_cv_t<Type>;
    if constexpr (std::is_class_v<Plain>) {
        auto [... fields] = Plain{};
        using First = std::remove_cv_t<decltype(fields...[0])>;
        static_assert((sizeof(Plain) <= 16 && ((sizeof(fields) == 8 && std::is_integral_v<decltype(fields)>) && ...))
                          || (sizeof...(fields) <= 4 && std::is_floating_point_v<First> && (std::is_same_v<std::remove_cv_t<decltype(fields)>, First> && ...)),
                      "AAPCS64 passes a struct field by field only when each field fills an integer register or the struct is a homogeneous floating-point aggregate");
        return std::array<std::string_view, sizeof...(fields)>{type_name<decltype(fields)>()...};
    } else {
        return std::array{type_name<Plain>()};
    }
}

template <typename Field>
consteval auto cstring_size() noexcept -> std::size_t {
    static_assert(std::is_bounded_array_v<Field> && std::is_same_v<std::remove_cv_t<std::remove_extent_t<Field>>, char>, "CSTRING requires a bounded char array");
    return sizeof(Field);
}

struct Escaped_unit {
    std::array<char, 6> bytes{};
    std::uint8_t length{};
};

constexpr auto escape_unit(const char unit) noexcept -> Escaped_unit {
    constexpr std::string_view hex{"0123456789abcdef"};
    const auto byte = static_cast<unsigned char>(unit);
    switch (byte) {
    case '"':
        return {.bytes = {'\\', '"'}, .length = 2U};
    case '\\':
        return {.bytes = {'\\', '\\'}, .length = 2U};
    case '\b':
        return {.bytes = {'\\', 'b'}, .length = 2U};
    case '\f':
        return {.bytes = {'\\', 'f'}, .length = 2U};
    case '\n':
        return {.bytes = {'\\', 'n'}, .length = 2U};
    case '\r':
        return {.bytes = {'\\', 'r'}, .length = 2U};
    case '\t':
        return {.bytes = {'\\', 't'}, .length = 2U};
    default:
        return byte < 0x20U ? Escaped_unit{.bytes = {'\\', 'u', '0', '0', hex[byte >> 4U], hex[byte & 0x0FU]}, .length = 6U} : Escaped_unit{.bytes = {unit}, .length = 1U};
    }
}

auto text(const std::string_view value) -> std::string {
    auto seed = [&] {
        std::string buffer;
        buffer.reserve(value.size() + 2U);
        buffer.push_back('"');
        return buffer;
    }();
    auto escaped = std::ranges::fold_left(value, std::move(seed), [](std::string out, const char unit) {
        const auto piece = escape_unit(unit);
        out.append_range(std::span{piece.bytes}.first(piece.length));
        return out;
    });
    escaped.push_back('"');
    return escaped;
}

auto text(const CFStringRef value) -> std::string {
    std::string spelling(static_cast<std::size_t>(CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), kCFStringEncodingUTF8)) + 1U, '\0');
    if (CFStringGetCString(value, spelling.data(), static_cast<CFIndex>(spelling.size()), kCFStringEncodingUTF8) == 0U) {
        __builtin_verbose_trap("sdk", "CFString holds no UTF-8 spelling");
    }
    spelling.resize(spelling.find('\0'));
    return text(spelling);
}

auto entry(const std::string_view name, const std::string_view value) -> std::string { return std::format("{}: {}", text(name), value); }

template <std::convertible_to<std::string_view>... Entries>
auto object(const Entries&... entries) -> std::string {
    return std::format("{{{:n:s}}}", std::array<std::string_view, sizeof...(Entries)>{entries...});
}

template <typename Value>
auto number(const Value value) -> std::string {
    if constexpr (std::is_enum_v<Value>) {
        return std::format("{}", std::to_underlying(value));
    } else {
        return std::format("{}", value);
    }
}

template <typename Record>
auto record_at(const std::span<const std::byte> bytes) -> Record {
    if (bytes.size() < sizeof(Record)) {
        __builtin_verbose_trap("sdk", "Mach-O slice shorter than record");
    }
    std::array<std::byte, sizeof(Record)> held{};
    std::ranges::copy(bytes.first<sizeof(Record)>(), held.begin());
    return std::bit_cast<Record>(held);
}

auto find_install_name(const std::span<const std::byte> commands, const std::uint32_t count) -> std::string {
    auto remaining = commands;
    for (std::uint32_t index = 0U; index < count; ++index) {
        const auto command = record_at<load_command>(remaining);
        if (command.cmdsize < sizeof(load_command) || command.cmdsize > remaining.size()) {
            __builtin_verbose_trap("sdk", "Mach-O load command exceeds command buffer");
        }
        const auto current = remaining.first(command.cmdsize);
        if (command.cmd == LC_ID_DYLIB) {
            const auto dylib = record_at<dylib_command>(current);
            if (dylib.dylib.name.offset > current.size()) {
                __builtin_verbose_trap("sdk", "Mach-O dylib install name exceeds load command");
            }
            return text(current.subspan(dylib.dylib.name.offset)
                        | std::views::take_while([](const std::byte unit) { return unit != std::byte{}; })
                        | std::views::transform([](const std::byte unit) { return static_cast<char>(unit); })
                        | std::ranges::to<std::string>());
        }
        remaining = remaining.subspan(command.cmdsize);
    }
    __builtin_verbose_trap("sdk", "image holding a symbol states no install name");
}

auto image_at(const std::uintptr_t address) -> std::string {
    Dl_info found{};
    if (dladdr(std::bit_cast<const void*>(address), &found) == 0 || found.dli_fbase == nullptr) {
        __builtin_verbose_trap("sdk", "dladdr finds no image holding a symbol");
    }
    const auto* const base = static_cast<const std::byte*>(found.dli_fbase);
#pragma clang unsafe_buffer_usage begin
    const auto header = record_at<mach_header_64>(std::span{base, sizeof(mach_header_64)});
    if (header.magic != MH_MAGIC_64) {
        __builtin_verbose_trap("sdk", "image header is not 64-bit Mach-O");
    }
    const std::span commands{base + sizeof(mach_header_64), header.sizeofcmds};
#pragma clang unsafe_buffer_usage end
    return find_install_name(commands, header.ncmds);
}

template <typename Symbol>
auto image(const Symbol& symbol) -> std::string {
    return image_at(std::bit_cast<std::uintptr_t>(&symbol));
}

template <typename... Parameters>
consteval auto parameter_names() noexcept {
    return std::apply([](const auto... names) { return std::array<std::string_view, sizeof...(names)>{names...}; }, std::tuple_cat(argument_names<Parameters>()...));
}

struct Function_spec {
    std::string_view name;
    std::span<const std::string_view> arguments;
    std::string_view result;
    std::uintptr_t address;
};

template <typename Result, typename... Parameters>
struct Function_signature {
    static constexpr auto arguments = parameter_names<Parameters...>();
    static constexpr auto result = type_name<Result>();
};

template <typename Result, typename... Parameters>
auto make_function(Result (&symbol)(Parameters...), const std::string_view name) noexcept -> Function_spec {
    return Function_spec{name, Function_signature<Result, Parameters...>::arguments, Function_signature<Result, Parameters...>::result, std::bit_cast<std::uintptr_t>(&symbol)};
}

template <typename Result, typename... Parameters>
auto make_function(Result (&)(Parameters..., ...), std::string_view) -> Function_spec = delete("node:ffi calls no variadic function");

auto format_function(const Function_spec& spec) -> std::string {
    return entry(spec.name,
                 object(entry("arguments", std::format("{}", spec.arguments)), entry("return", text(spec.result)), entry("image", image_at(spec.address)), entry("symbol", text(spec.name))));
}

// --- [TABLES] --------------------------------------------------------------------------

#define GROUP(group, ...) entry(#group, object(__VA_ARGS__))
#define LAYOUT(record, ...) entry(#record, object(entry("size", number(sizeof(record))) __VA_OPT__(, ) __VA_ARGS__))
#define NUMBER(record, member) entry(#member, object(entry("offset", number(offsetof(record, member))), entry("type", text(type_name<decltype(std::declval<record>().member)>()))))
#define CSTRING(record, member) \
    entry(#member, object(entry("offset", number(offsetof(record, member))), entry("size", number(cstring_size<decltype(std::declval<record>().member)>())), entry("type", text("cstring"))))
#define CONSTANT(symbol) entry(#symbol, number(symbol))
#define SYMBOL(symbol) entry(#symbol, image(symbol))
#define TEXT(symbol) entry(#symbol, text(symbol))
#define KEY(symbol, ...) entry(#symbol, object(entry("key", text(symbol)), GROUP(values, __VA_ARGS__)))
#define FUNCTION(symbol) make_function(symbol, #symbol)

auto structs_table() -> std::string {
    return GROUP(
        structs,
        LAYOUT(ifmibdata,
               GROUP(fields,
                     NUMBER(ifmibdata, ifmd_flags),
                     NUMBER(ifmibdata, ifmd_snd_drops),
                     NUMBER(ifmibdata, ifmd_data.ifi_ipackets),
                     NUMBER(ifmibdata, ifmd_data.ifi_ierrors),
                     NUMBER(ifmibdata, ifmd_data.ifi_opackets),
                     NUMBER(ifmibdata, ifmd_data.ifi_oerrors),
                     NUMBER(ifmibdata, ifmd_data.ifi_iqdrops),
                     CSTRING(ifmibdata, ifmd_name)),
               GROUP(units, GROUP(bytes, NUMBER(ifmibdata, ifmd_data.ifi_ibytes), NUMBER(ifmibdata, ifmd_data.ifi_obytes)))),
        LAYOUT(vm_statistics64,
               GROUP(fields, NUMBER(vm_statistics64, pageins), NUMBER(vm_statistics64, pageouts), NUMBER(vm_statistics64, faults), NUMBER(vm_statistics64, swapins), NUMBER(vm_statistics64, swapouts)),
               GROUP(units,
                     GROUP(vm_kernel_page_size,
                           NUMBER(vm_statistics64, wire_count),
                           NUMBER(vm_statistics64, purgeable_count),
                           NUMBER(vm_statistics64, compressor_page_count),
                           NUMBER(vm_statistics64, internal_page_count)))),
        LAYOUT(proc_taskinfo, GROUP(fields, NUMBER(proc_taskinfo, pti_threadnum)), GROUP(units, GROUP(bytes, NUMBER(proc_taskinfo, pti_virtual_size)))),
        LAYOUT(proc_fdinfo),
        LAYOUT(kinfo_proc,
               GROUP(fields,
                     NUMBER(kinfo_proc, kp_proc.p_stat),
                     NUMBER(kinfo_proc, kp_proc.p_starttime.tv_sec),
                     NUMBER(kinfo_proc, kp_proc.p_starttime.tv_usec),
                     NUMBER(kinfo_proc, kp_eproc.e_ppid),
                     NUMBER(kinfo_proc, kp_eproc.e_pgid),
                     NUMBER(kinfo_proc, kp_eproc.e_ucred.cr_uid),
                     NUMBER(kinfo_proc, kp_eproc.e_pcred.p_ruid),
                     NUMBER(kinfo_proc, kp_eproc.e_pcred.p_rgid),
                     CSTRING(kinfo_proc, kp_proc.p_comm))),
        LAYOUT(proc_vnodepathinfo, GROUP(fields, CSTRING(proc_vnodepathinfo, pvi_cdir.vip_path))),
        LAYOUT(proc_archinfo, GROUP(fields, NUMBER(proc_archinfo, p_cputype), NUMBER(proc_archinfo, p_cpusubtype))),
        LAYOUT(rusage_info_v6,
               GROUP(fields,
                     NUMBER(rusage_info_v6, ri_pkg_idle_wkups),
                     NUMBER(rusage_info_v6, ri_interrupt_wkups),
                     NUMBER(rusage_info_v6, ri_pageins),
                     NUMBER(rusage_info_v6, ri_page_cache_hits),
                     NUMBER(rusage_info_v6, ri_child_pkg_idle_wkups),
                     NUMBER(rusage_info_v6, ri_child_interrupt_wkups),
                     NUMBER(rusage_info_v6, ri_child_pageins),
                     NUMBER(rusage_info_v6, ri_instructions),
                     NUMBER(rusage_info_v6, ri_cycles),
                     NUMBER(rusage_info_v6, ri_pinstructions),
                     NUMBER(rusage_info_v6, ri_pcycles),
                     NUMBER(rusage_info_v6, ri_energy_nj),
                     NUMBER(rusage_info_v6, ri_penergy_nj),
                     NUMBER(rusage_info_v6, ri_billed_energy),
                     NUMBER(rusage_info_v6, ri_serviced_energy),
                     NUMBER(rusage_info_v6, ri_flags)),
               GROUP(units,
                     GROUP(mach_absolute_time,
                           NUMBER(rusage_info_v6, ri_proc_start_abstime),
                           NUMBER(rusage_info_v6, ri_proc_exit_abstime),
                           NUMBER(rusage_info_v6, ri_user_time),
                           NUMBER(rusage_info_v6, ri_system_time),
                           NUMBER(rusage_info_v6, ri_user_ptime),
                           NUMBER(rusage_info_v6, ri_system_ptime),
                           NUMBER(rusage_info_v6, ri_secure_time_in_system),
                           NUMBER(rusage_info_v6, ri_secure_ptime_in_system),
                           NUMBER(rusage_info_v6, ri_billed_system_time),
                           NUMBER(rusage_info_v6, ri_serviced_system_time),
                           NUMBER(rusage_info_v6, ri_child_user_time),
                           NUMBER(rusage_info_v6, ri_child_system_time),
                           NUMBER(rusage_info_v6, ri_child_elapsed_abstime),
                           NUMBER(rusage_info_v6, ri_runnable_time),
                           NUMBER(rusage_info_v6, ri_page_wait_time_mach),
                           NUMBER(rusage_info_v6, ri_cpu_time_qos_default),
                           NUMBER(rusage_info_v6, ri_cpu_time_qos_maintenance),
                           NUMBER(rusage_info_v6, ri_cpu_time_qos_background),
                           NUMBER(rusage_info_v6, ri_cpu_time_qos_utility),
                           NUMBER(rusage_info_v6, ri_cpu_time_qos_legacy),
                           NUMBER(rusage_info_v6, ri_cpu_time_qos_user_initiated),
                           NUMBER(rusage_info_v6, ri_cpu_time_qos_user_interactive)),
                     GROUP(bytes,
                           NUMBER(rusage_info_v6, ri_wired_size),
                           NUMBER(rusage_info_v6, ri_resident_size),
                           NUMBER(rusage_info_v6, ri_phys_footprint),
                           NUMBER(rusage_info_v6, ri_lifetime_max_phys_footprint),
                           NUMBER(rusage_info_v6, ri_interval_max_phys_footprint),
                           NUMBER(rusage_info_v6, ri_neural_footprint),
                           NUMBER(rusage_info_v6, ri_lifetime_max_neural_footprint),
                           NUMBER(rusage_info_v6, ri_interval_max_neural_footprint),
                           NUMBER(rusage_info_v6, ri_conclave_footprint),
                           NUMBER(rusage_info_v6, ri_diskio_bytesread),
                           NUMBER(rusage_info_v6, ri_diskio_byteswritten),
                           NUMBER(rusage_info_v6, ri_logical_writes)))));
}

auto constants_table() -> std::string {
    return GROUP(constants,
                 CONSTANT(CTL_KERN),
                 CONSTANT(KERN_PROC),
                 CONSTANT(KERN_PROC_PID),
                 CONSTANT(KERN_PROCARGS2),
                 CONSTANT(CTL_NET),
                 CONSTANT(PF_LINK),
                 CONSTANT(NETLINK_GENERIC),
                 CONSTANT(IFMIB_SYSTEM),
                 CONSTANT(IFMIB_IFCOUNT),
                 CONSTANT(IFMIB_IFDATA),
                 CONSTANT(IFDATA_GENERAL),
                 CONSTANT(IFF_UP),
                 CONSTANT(IFF_RUNNING),
                 CONSTANT(HOST_VM_INFO64),
                 CONSTANT(HOST_VM_INFO64_COUNT),
                 CONSTANT(TASK_AUDIT_TOKEN),
                 CONSTANT(TASK_AUDIT_TOKEN_COUNT),
                 CONSTANT(PROC_PIDLISTFDS),
                 CONSTANT(PROC_PIDTASKINFO),
                 CONSTANT(PROC_PIDVNODEPATHINFO),
                 CONSTANT(PROC_PIDARCHINFO),
                 CONSTANT(PROC_PIDPATHINFO_MAXSIZE),
                 CONSTANT(RUSAGE_INFO_V6),
                 CONSTANT(NOTIFY_REUSE),
                 CONSTANT(DISPATCH_QUEUE_PRIORITY_DEFAULT),
                 CONSTANT(kCFStringEncodingUTF16LE),
                 CONSTANT(kCFNumberSInt64Type),
                 CONSTANT(kCFNumberFloat64Type),
                 CONSTANT(kCFURLPOSIXPathStyle),
                 CONSTANT(kCFPropertyListImmutable),
                 CONSTANT(kCFAbsoluteTimeIntervalSince1970),
                 CONSTANT(kIOPSTimeRemainingUnknown),
                 CONSTANT(kIOPSTimeRemainingUnlimited),
                 CONSTANT(CHAR_BIT),
                 CONSTANT(kCGImageAlphaLast),
                 CONSTANT(kCGRenderingIntentDefault));
}

auto symbols_table() -> std::string {
    return GROUP(symbols,
                 SYMBOL(kCFBooleanTrue),
                 SYMBOL(kCFBooleanFalse),
                 SYMBOL(kCFTypeArrayCallBacks),
                 SYMBOL(kCFTypeDictionaryKeyCallBacks),
                 SYMBOL(kCFTypeDictionaryValueCallBacks),
                 SYMBOL(_dispatch_source_type_memorypressure),
                 SYMBOL(mach_task_self_),
                 SYMBOL(vm_kernel_page_size),
                 SYMBOL(kCGColorSpaceSRGB));
}

auto enumerations_table() -> std::string {
    return GROUP(enumerations,
                 GROUP(p_stat, CONSTANT(SIDL), CONSTANT(SRUN), CONSTANT(SSLEEP), CONSTANT(SSTOP), CONSTANT(SZOMB)),
                 GROUP(ri_flags, CONSTANT(RU_PROC_RUNS_RESLIDE)),
                 GROUP(kern_return_t,
                       CONSTANT(KERN_SUCCESS),
                       CONSTANT(KERN_INVALID_ADDRESS),
                       CONSTANT(KERN_PROTECTION_FAILURE),
                       CONSTANT(KERN_NO_SPACE),
                       CONSTANT(KERN_INVALID_ARGUMENT),
                       CONSTANT(KERN_FAILURE),
                       CONSTANT(KERN_RESOURCE_SHORTAGE),
                       CONSTANT(KERN_NOT_RECEIVER),
                       CONSTANT(KERN_NO_ACCESS),
                       CONSTANT(KERN_MEMORY_FAILURE),
                       CONSTANT(KERN_MEMORY_ERROR),
                       CONSTANT(KERN_ALREADY_IN_SET),
                       CONSTANT(KERN_NOT_IN_SET),
                       CONSTANT(KERN_NAME_EXISTS),
                       CONSTANT(KERN_ABORTED),
                       CONSTANT(KERN_INVALID_NAME),
                       CONSTANT(KERN_INVALID_TASK),
                       CONSTANT(KERN_INVALID_RIGHT),
                       CONSTANT(KERN_INVALID_VALUE),
                       CONSTANT(KERN_UREFS_OVERFLOW),
                       CONSTANT(KERN_INVALID_CAPABILITY),
                       CONSTANT(KERN_RIGHT_EXISTS),
                       CONSTANT(KERN_INVALID_HOST),
                       CONSTANT(KERN_MEMORY_PRESENT),
                       CONSTANT(KERN_MEMORY_DATA_MOVED),
                       CONSTANT(KERN_MEMORY_RESTART_COPY),
                       CONSTANT(KERN_INVALID_PROCESSOR_SET),
                       CONSTANT(KERN_POLICY_LIMIT),
                       CONSTANT(KERN_INVALID_POLICY),
                       CONSTANT(KERN_INVALID_OBJECT),
                       CONSTANT(KERN_ALREADY_WAITING),
                       CONSTANT(KERN_DEFAULT_SET),
                       CONSTANT(KERN_EXCEPTION_PROTECTED),
                       CONSTANT(KERN_INVALID_LEDGER),
                       CONSTANT(KERN_INVALID_MEMORY_CONTROL),
                       CONSTANT(KERN_INVALID_SECURITY),
                       CONSTANT(KERN_NOT_DEPRESSED),
                       CONSTANT(KERN_TERMINATED),
                       CONSTANT(KERN_LOCK_SET_DESTROYED),
                       CONSTANT(KERN_LOCK_UNSTABLE),
                       CONSTANT(KERN_LOCK_OWNED),
                       CONSTANT(KERN_LOCK_OWNED_SELF),
                       CONSTANT(KERN_SEMAPHORE_DESTROYED),
                       CONSTANT(KERN_RPC_SERVER_TERMINATED),
                       CONSTANT(KERN_RPC_TERMINATE_ORPHAN),
                       CONSTANT(KERN_RPC_CONTINUE_ORPHAN),
                       CONSTANT(KERN_NOT_SUPPORTED),
                       CONSTANT(KERN_NODE_DOWN),
                       CONSTANT(KERN_NOT_WAITING),
                       CONSTANT(KERN_OPERATION_TIMED_OUT),
                       CONSTANT(KERN_CODESIGN_ERROR),
                       CONSTANT(KERN_POLICY_STATIC),
                       CONSTANT(KERN_INSUFFICIENT_BUFFER_SIZE),
                       CONSTANT(KERN_DENIED),
                       CONSTANT(KERN_MISSING_KC),
                       CONSTANT(KERN_INVALID_KC),
                       CONSTANT(KERN_NOT_FOUND),
                       CONSTANT(KERN_INVALID_GUARD_OBJECT_SLOT)),
                 GROUP(OSStatus,
                       CONSTANT(errSecSuccess),
                       CONSTANT(errSecItemNotFound),
                       CONSTANT(errSecDuplicateItem),
                       CONSTANT(errSecAuthFailed),
                       CONSTANT(errSecInteractionNotAllowed),
                       CONSTANT(errSecMissingEntitlement),
                       CONSTANT(errSecCSStaticCodeNotFound),
                       CONSTANT(errSecCSNoSuchCode),
                       CONSTANT(errSecCSUnsigned),
                       CONSTANT(errSecCSSignatureFailed),
                       CONSTANT(errSecCSReqFailed)),
                 GROUP(notify_status,
                       CONSTANT(NOTIFY_STATUS_OK),
                       CONSTANT(NOTIFY_STATUS_INVALID_NAME),
                       CONSTANT(NOTIFY_STATUS_INVALID_TOKEN),
                       CONSTANT(NOTIFY_STATUS_INVALID_PORT),
                       CONSTANT(NOTIFY_STATUS_INVALID_FILE),
                       CONSTANT(NOTIFY_STATUS_INVALID_SIGNAL),
                       CONSTANT(NOTIFY_STATUS_INVALID_REQUEST),
                       CONSTANT(NOTIFY_STATUS_NOT_AUTHORIZED),
                       CONSTANT(NOTIFY_STATUS_OPT_DISABLE),
                       CONSTANT(NOTIFY_STATUS_SERVER_NOT_FOUND),
                       CONSTANT(NOTIFY_STATUS_NULL_INPUT),
                       CONSTANT(NOTIFY_STATUS_FAILED)),
                 GROUP(dispatch_source_memorypressure_flags_t, CONSTANT(DISPATCH_MEMORYPRESSURE_NORMAL), CONSTANT(DISPATCH_MEMORYPRESSURE_WARN), CONSTANT(DISPATCH_MEMORYPRESSURE_CRITICAL)),
                 GROUP(OSThermalPressureLevel,
                       CONSTANT(kOSThermalPressureLevelNominal),
                       CONSTANT(kOSThermalPressureLevelModerate),
                       CONSTANT(kOSThermalPressureLevelHeavy),
                       CONSTANT(kOSThermalPressureLevelTrapping),
                       CONSTANT(kOSThermalPressureLevelSleeping)),
                 GROUP(IOSystemLoadAdvisoryLevel, CONSTANT(kIOSystemLoadAdvisoryLevelBad), CONSTANT(kIOSystemLoadAdvisoryLevelOK), CONSTANT(kIOSystemLoadAdvisoryLevelGreat)),
                 GROUP(IOPSLowBatteryWarningLevel, CONSTANT(kIOPSLowBatteryWarningNone), CONSTANT(kIOPSLowBatteryWarningEarly), CONSTANT(kIOPSLowBatteryWarningFinal)),
                 GROUP(CFPropertyListFormat, CONSTANT(kCFPropertyListOpenStepFormat), CONSTANT(kCFPropertyListXMLFormat_v1_0), CONSTANT(kCFPropertyListBinaryFormat_v1_0)),
                 GROUP(SecCSFlags,
                       CONSTANT(kSecCSConsiderExpiration),
                       CONSTANT(kSecCSEnforceRevocationChecks),
                       CONSTANT(kSecCSNoNetworkAccess),
                       CONSTANT(kSecCSCheckTrustedAnchors),
                       CONSTANT(kSecCSApplyEmbeddedPolicy),
                       CONSTANT(kSecCSStripDisallowedXattrs),
                       CONSTANT(kSecCSMatchGuestRequirementInKernel),
                       CONSTANT(kSecCSUseClassicalSignature),
                       CONSTANT(kSecCSUsePostQuantumSignature)),
                 GROUP(SecCodeCopySigningInformation,
                       CONSTANT(kSecCSInternalInformation),
                       CONSTANT(kSecCSSigningInformation),
                       CONSTANT(kSecCSRequirementInformation),
                       CONSTANT(kSecCSDynamicInformation),
                       CONSTANT(kSecCSContentInformation),
                       CONSTANT(kSecCSSkipResourceDirectory),
                       CONSTANT(kSecCSCalculateCMSDigest)),
                 GROUP(SecStaticCodeCheckValidity,
                       CONSTANT(kSecCSCheckAllArchitectures),
                       CONSTANT(kSecCSDoNotValidateExecutable),
                       CONSTANT(kSecCSDoNotValidateResources),
                       CONSTANT(kSecCSCheckNestedCode),
                       CONSTANT(kSecCSStrictValidate),
                       CONSTANT(kSecCSFullReport),
                       CONSTANT(kSecCSCheckGatekeeperArchitectures),
                       CONSTANT(kSecCSRestrictSymlinks),
                       CONSTANT(kSecCSRestrictToAppLike),
                       CONSTANT(kSecCSRestrictSidebandData),
                       CONSTANT(kSecCSUseSoftwareSigningCert),
                       CONSTANT(kSecCSValidatePEH),
                       CONSTANT(kSecCSSingleThreaded),
                       CONSTANT(kSecCSAllowNetworkAccess)),
                 GROUP(SecCodeSignatureFlags,
                       CONSTANT(kSecCodeSignatureHost),
                       CONSTANT(kSecCodeSignatureAdhoc),
                       CONSTANT(kSecCodeSignatureForceHard),
                       CONSTANT(kSecCodeSignatureForceKill),
                       CONSTANT(kSecCodeSignatureForceExpiration),
                       CONSTANT(kSecCodeSignatureRestrict),
                       CONSTANT(kSecCodeSignatureEnforcement),
                       CONSTANT(kSecCodeSignatureLibraryValidation),
                       CONSTANT(kSecCodeSignatureRuntime),
                       CONSTANT(kSecCodeSignatureLinkerSigned)),
                 GROUP(kSecCodeInfoStatus,
                       CONSTANT(CS_VALID),
                       CONSTANT(CS_ADHOC),
                       CONSTANT(CS_GET_TASK_ALLOW),
                       CONSTANT(CS_INSTALLER),
                       CONSTANT(CS_FORCED_LV),
                       CONSTANT(CS_INVALID_ALLOWED),
                       CONSTANT(CS_HARD),
                       CONSTANT(CS_KILL),
                       CONSTANT(CS_CHECK_EXPIRATION),
                       CONSTANT(CS_RESTRICT),
                       CONSTANT(CS_ENFORCEMENT),
                       CONSTANT(CS_REQUIRE_LV),
                       CONSTANT(CS_ENTITLEMENTS_VALIDATED),
                       CONSTANT(CS_NVRAM_UNRESTRICTED),
                       CONSTANT(CS_RUNTIME),
                       CONSTANT(CS_LINKER_SIGNED),
                       CONSTANT(CS_EXEC_SET_HARD),
                       CONSTANT(CS_EXEC_SET_KILL),
                       CONSTANT(CS_EXEC_SET_ENFORCEMENT),
                       CONSTANT(CS_EXEC_INHERIT_SIP),
                       CONSTANT(CS_KILLED),
                       CONSTANT(CS_NO_UNTRUSTED_HELPERS),
                       CONSTANT(CS_PLATFORM_BINARY),
                       CONSTANT(CS_PLATFORM_PATH),
                       CONSTANT(CS_DEBUGGED),
                       CONSTANT(CS_SIGNED),
                       CONSTANT(CS_DEV_CODE),
                       CONSTANT(CS_DATAVAULT_CONTROLLER)),
                 GROUP(SecCSDigestAlgorithm,
                       CONSTANT(kSecCodeSignatureNoHash),
                       CONSTANT(kSecCodeSignatureHashSHA1),
                       CONSTANT(kSecCodeSignatureHashSHA256),
                       CONSTANT(kSecCodeSignatureHashSHA256Truncated),
                       CONSTANT(kSecCodeSignatureHashSHA384),
                       CONSTANT(kSecCodeSignatureHashSHA512)));
}

auto strings_table() -> std::string {
    return GROUP(strings,
                 GROUP(paths, TEXT(_PATH_STDPATH)),
                 GROUP(CFBundle, TEXT(kCFBundleIdentifierKey)),
                 GROUP(launchd,
                       TEXT(LAUNCH_JOBKEY_LABEL),
                       TEXT(LAUNCH_JOBKEY_BUNDLEPROGRAM),
                       TEXT(LAUNCH_JOBKEY_PROGRAM),
                       TEXT(LAUNCH_JOBKEY_PROGRAMARGUMENTS),
                       TEXT(LAUNCH_JOBKEY_EXITTIMEOUT),
                       TEXT(LAUNCH_JOBKEY_SOCKETS),
                       TEXT(LAUNCH_JOBSOCKETKEY_NODENAME),
                       TEXT(LAUNCH_JOBSOCKETKEY_SERVICENAME),
                       TEXT(LAUNCH_JOBSOCKETKEY_PATHNAME)),
                 GROUP(notify,
                       TEXT(kIOPSNotifyLowBattery),
                       TEXT(kIOPSNotifyTimeRemaining),
                       TEXT(kIOPSNotifyPowerSource),
                       TEXT(kIOPSNotifyAttach),
                       TEXT(kIOPSNotifyAnyPowerSource),
                       TEXT(kIOSystemLoadAdvisoryNotifyName),
                       TEXT(kOSThermalNotificationPressureLevelName)),
                 GROUP(IOPSGetProvidingPowerSourceType, TEXT(kIOPMACPowerKey), TEXT(kIOPMBatteryPowerKey), TEXT(kIOPMUPSPowerKey)),
                 GROUP(IOPSGetPowerSourceDescription,
                       TEXT(kIOPSPowerSourceIDKey),
                       TEXT(kIOPSPowerSourceStateKey),
                       TEXT(kIOPSCurrentCapacityKey),
                       TEXT(kIOPSMaxCapacityKey),
                       TEXT(kIOPSDesignCapacityKey),
                       TEXT(kIOPSNominalCapacityKey),
                       TEXT(kIOPSTimeToEmptyKey),
                       TEXT(kIOPSTimeToFullChargeKey),
                       TEXT(kIOPSIsChargingKey),
                       TEXT(kIOPSIsChargedKey),
                       TEXT(kIOPSIsFinishingChargeKey),
                       TEXT(kIOPSInternalFailureKey),
                       TEXT(kIOPSIsPresentKey),
                       TEXT(kIOPSVoltageKey),
                       TEXT(kIOPSCurrentKey),
                       TEXT(kIOPSTemperatureKey),
                       TEXT(kIOPSNameKey),
                       TEXT(kIOPSTypeKey),
                       TEXT(kIOPSTransportTypeKey),
                       TEXT(kIOPSVendorIDKey),
                       TEXT(kIOPSProductIDKey),
                       TEXT(kIOPSVendorDataKey),
                       TEXT(kIOPSBatteryHealthKey),
                       TEXT(kIOPSBatteryHealthConditionKey),
                       TEXT(kIOPSBatteryFailureModesKey),
                       TEXT(kIOPSHealthConfidenceKey),
                       TEXT(kIOPSMaxErrKey),
                       TEXT(kIOPSHardwareSerialNumberKey),
                       TEXT(kIOPSLowWarnLevelKey),
                       TEXT(kIOPSDeadWarnLevelKey)),
                 GROUP(IOPSCopyExternalPowerAdapterDetails,
                       TEXT(kIOPSPowerAdapterIDKey),
                       TEXT(kIOPSPowerAdapterWattsKey),
                       TEXT(kIOPSPowerAdapterRevisionKey),
                       TEXT(kIOPSPowerAdapterSerialNumberKey),
                       TEXT(kIOPSPowerAdapterFamilyKey),
                       TEXT(kIOPSPowerAdapterCurrentKey),
                       TEXT(kIOPSPowerAdapterSourceKey)),
                 GROUP(SecCodeCopyGuestWithAttributes, TEXT(kSecGuestAttributeAudit)),
                 GROUP(SecCodeCopySigningInformation,
                       TEXT(kSecCodeInfoCertificates),
                       TEXT(kSecCodeInfoChangedFiles),
                       TEXT(kSecCodeInfoCMS),
                       TEXT(kSecCodeInfoTotalSignatures),
                       TEXT(kSecCodeInfoChosenSignature),
                       TEXT(kSecCodeInfoDesignatedRequirement),
                       TEXT(kSecCodeInfoEntitlements),
                       TEXT(kSecCodeInfoEntitlementsDict),
                       TEXT(kSecCodeInfoFlags),
                       TEXT(kSecCodeInfoFormat),
                       TEXT(kSecCodeInfoDigestAlgorithm),
                       TEXT(kSecCodeInfoDigestAlgorithms),
                       TEXT(kSecCodeInfoPlatformIdentifier),
                       TEXT(kSecCodeInfoIdentifier),
                       TEXT(kSecCodeInfoImplicitDesignatedRequirement),
                       TEXT(kSecCodeInfoDefaultDesignatedLightweightCodeRequirement),
                       TEXT(kSecCodeInfoMainExecutable),
                       TEXT(kSecCodeInfoPList),
                       TEXT(kSecCodeInfoRequirements),
                       TEXT(kSecCodeInfoRequirementData),
                       TEXT(kSecCodeInfoSource),
                       TEXT(kSecCodeInfoStatus),
                       TEXT(kSecCodeInfoTeamIdentifier),
                       TEXT(kSecCodeInfoTime),
                       TEXT(kSecCodeInfoTimestamp),
                       TEXT(kSecCodeInfoTrust),
                       TEXT(kSecCodeInfoUnique),
                       TEXT(kSecCodeInfoCdHashes),
                       TEXT(kSecCodeInfoRuntimeVersion),
                       TEXT(kSecCodeInfoStapledNotarizationTicket),
                       TEXT(kSecCodeInfoSignerInfoSKID)),
                 GROUP(SecItem,
                       KEY(kSecClass, TEXT(kSecClassInternetPassword), TEXT(kSecClassGenericPassword), TEXT(kSecClassCertificate), TEXT(kSecClassKey), TEXT(kSecClassIdentity)),
                       KEY(kSecAttrAccessible,
                           TEXT(kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly),
                           TEXT(kSecAttrAccessibleWhenUnlockedThisDeviceOnly),
                           TEXT(kSecAttrAccessibleWhenUnlocked),
                           TEXT(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly),
                           TEXT(kSecAttrAccessibleAfterFirstUnlock)),
                       KEY(kSecAttrAccessGroup, TEXT(kSecAttrAccessGroupToken)),
                       KEY(kSecAttrSynchronizable, TEXT(kSecAttrSynchronizableAny)),
                       KEY(kSecAttrCreationDate),
                       KEY(kSecAttrModificationDate),
                       KEY(kSecAttrDescription),
                       KEY(kSecAttrComment),
                       KEY(kSecAttrCreator),
                       KEY(kSecAttrType),
                       KEY(kSecAttrLabel),
                       KEY(kSecAttrIsInvisible),
                       KEY(kSecAttrIsNegative),
                       KEY(kSecAttrAccount),
                       KEY(kSecAttrService),
                       KEY(kSecAttrGeneric),
                       KEY(kSecAttrSecurityDomain),
                       KEY(kSecAttrServer),
                       KEY(kSecAttrProtocol,
                           TEXT(kSecAttrProtocolFTP),
                           TEXT(kSecAttrProtocolFTPAccount),
                           TEXT(kSecAttrProtocolHTTP),
                           TEXT(kSecAttrProtocolIRC),
                           TEXT(kSecAttrProtocolNNTP),
                           TEXT(kSecAttrProtocolPOP3),
                           TEXT(kSecAttrProtocolSMTP),
                           TEXT(kSecAttrProtocolSOCKS),
                           TEXT(kSecAttrProtocolIMAP),
                           TEXT(kSecAttrProtocolLDAP),
                           TEXT(kSecAttrProtocolAppleTalk),
                           TEXT(kSecAttrProtocolAFP),
                           TEXT(kSecAttrProtocolTelnet),
                           TEXT(kSecAttrProtocolSSH),
                           TEXT(kSecAttrProtocolFTPS),
                           TEXT(kSecAttrProtocolHTTPS),
                           TEXT(kSecAttrProtocolHTTPProxy),
                           TEXT(kSecAttrProtocolHTTPSProxy),
                           TEXT(kSecAttrProtocolFTPProxy),
                           TEXT(kSecAttrProtocolSMB),
                           TEXT(kSecAttrProtocolRTSP),
                           TEXT(kSecAttrProtocolRTSPProxy),
                           TEXT(kSecAttrProtocolDAAP),
                           TEXT(kSecAttrProtocolEPPC),
                           TEXT(kSecAttrProtocolIPP),
                           TEXT(kSecAttrProtocolNNTPS),
                           TEXT(kSecAttrProtocolLDAPS),
                           TEXT(kSecAttrProtocolTelnetS),
                           TEXT(kSecAttrProtocolIMAPS),
                           TEXT(kSecAttrProtocolIRCS),
                           TEXT(kSecAttrProtocolPOP3S)),
                       KEY(kSecAttrAuthenticationType,
                           TEXT(kSecAttrAuthenticationTypeNTLM),
                           TEXT(kSecAttrAuthenticationTypeMSN),
                           TEXT(kSecAttrAuthenticationTypeDPA),
                           TEXT(kSecAttrAuthenticationTypeRPA),
                           TEXT(kSecAttrAuthenticationTypeHTTPBasic),
                           TEXT(kSecAttrAuthenticationTypeHTTPDigest),
                           TEXT(kSecAttrAuthenticationTypeHTMLForm),
                           TEXT(kSecAttrAuthenticationTypeDefault)),
                       KEY(kSecAttrPort),
                       KEY(kSecAttrPath),
                       KEY(kSecAttrSubject),
                       KEY(kSecAttrIssuer),
                       KEY(kSecAttrSerialNumber),
                       KEY(kSecAttrSubjectKeyID),
                       KEY(kSecAttrPublicKeyHash),
                       KEY(kSecAttrCertificateType),
                       KEY(kSecAttrCertificateEncoding),
                       KEY(kSecAttrKeyClass, TEXT(kSecAttrKeyClassPublic), TEXT(kSecAttrKeyClassPrivate), TEXT(kSecAttrKeyClassSymmetric)),
                       KEY(kSecAttrApplicationLabel),
                       KEY(kSecAttrIsPermanent),
                       KEY(kSecAttrIsSensitive),
                       KEY(kSecAttrIsExtractable),
                       KEY(kSecAttrApplicationTag),
                       KEY(kSecAttrKeyType,
                           TEXT(kSecAttrKeyTypeRSA),
                           TEXT(kSecAttrKeyTypeDSA),
                           TEXT(kSecAttrKeyTypeAES),
                           TEXT(kSecAttrKeyTypeDES),
                           TEXT(kSecAttrKeyType3DES),
                           TEXT(kSecAttrKeyTypeRC4),
                           TEXT(kSecAttrKeyTypeRC2),
                           TEXT(kSecAttrKeyTypeCAST),
                           TEXT(kSecAttrKeyTypeECSECPrimeRandom)),
                       KEY(kSecAttrPRF, TEXT(kSecAttrPRFHmacAlgSHA1), TEXT(kSecAttrPRFHmacAlgSHA224), TEXT(kSecAttrPRFHmacAlgSHA256), TEXT(kSecAttrPRFHmacAlgSHA384), TEXT(kSecAttrPRFHmacAlgSHA512)),
                       KEY(kSecAttrSalt),
                       KEY(kSecAttrRounds),
                       KEY(kSecAttrKeySizeInBits),
                       KEY(kSecAttrEffectiveKeySize),
                       KEY(kSecAttrCanEncrypt),
                       KEY(kSecAttrCanDecrypt),
                       KEY(kSecAttrCanDerive),
                       KEY(kSecAttrCanSign),
                       KEY(kSecAttrCanVerify),
                       KEY(kSecAttrCanWrap),
                       KEY(kSecAttrCanUnwrap),
                       KEY(kSecAttrSyncViewHint),
                       KEY(kSecAttrTokenID, TEXT(kSecAttrTokenIDSecureEnclave)),
                       KEY(kSecAttrPersistentReference),
                       KEY(kSecMatchIssuers),
                       KEY(kSecMatchEmailAddressIfPresent),
                       KEY(kSecMatchSubjectContains),
                       KEY(kSecMatchHostOrSubdomainOfHost),
                       KEY(kSecMatchSubjectStartsWith),
                       KEY(kSecMatchSubjectEndsWith),
                       KEY(kSecMatchSubjectWholeString),
                       KEY(kSecMatchCaseInsensitive),
                       KEY(kSecMatchDiacriticInsensitive),
                       KEY(kSecMatchWidthInsensitive),
                       KEY(kSecMatchTrustedOnly),
                       KEY(kSecMatchValidOnDate),
                       KEY(kSecMatchLimit, TEXT(kSecMatchLimitOne), TEXT(kSecMatchLimitAll)),
                       KEY(kSecReturnData),
                       KEY(kSecReturnAttributes),
                       KEY(kSecReturnPersistentRef),
                       KEY(kSecValueData),
                       KEY(kSecValuePersistentRef),
                       KEY(kSecUseAuthenticationUI, TEXT(kSecUseAuthenticationUISkip)),
                       KEY(kSecUseDataProtectionKeychain)));
}

auto functions_table() -> std::string {
    const std::array specs{
        FUNCTION(CFRetain),
        FUNCTION(CFRelease),
        FUNCTION(CFGetTypeID),
        FUNCTION(CFStringGetTypeID),
        FUNCTION(CFNumberGetTypeID),
        FUNCTION(CFBooleanGetTypeID),
        FUNCTION(CFDateGetTypeID),
        FUNCTION(CFDataGetTypeID),
        FUNCTION(CFArrayGetTypeID),
        FUNCTION(CFDictionaryGetTypeID),
        FUNCTION(CFURLGetTypeID),
        FUNCTION(CFStringCreateWithBytes),
        FUNCTION(CFStringCreateExternalRepresentation),
        FUNCTION(CFNumberCreate),
        FUNCTION(CFNumberIsFloatType),
        FUNCTION(CFNumberGetValue),
        FUNCTION(CFBooleanGetValue),
        FUNCTION(CFDateCreate),
        FUNCTION(CFDateGetAbsoluteTime),
        FUNCTION(CFDataCreate),
        FUNCTION(CFDataGetBytePtr),
        FUNCTION(CFDataGetLength),
        FUNCTION(CFArrayCreate),
        FUNCTION(CFArrayGetCount),
        FUNCTION(CFArrayGetValueAtIndex),
        FUNCTION(CFDictionaryCreate),
        FUNCTION(CFDictionaryGetCount),
        FUNCTION(CFDictionaryGetKeysAndValues),
        FUNCTION(CFPropertyListCreateWithData),
        FUNCTION(CFPropertyListCreateData),
        FUNCTION(CFErrorCopyDescription),
        FUNCTION(CFPreferencesCopyAppValue),
        FUNCTION(CFPreferencesSetAppValue),
        FUNCTION(CFPreferencesAppSynchronize),
        FUNCTION(CFURLCreateFromFileSystemRepresentation),
        FUNCTION(CFURLCopyAbsoluteURL),
        FUNCTION(CFURLGetString),
        FUNCTION(CFURLCopyFileSystemPath),
        FUNCTION(CFBundleCreate),
        FUNCTION(CFBundleGetInfoDictionary),
        FUNCTION(CFBundleCopyExecutableURL),
        FUNCTION(CGColorSpaceCreateWithName),
        FUNCTION(CGColorSpaceGetNumberOfComponents),
        FUNCTION(CGDataProviderCreateWithData),
        FUNCTION(CGImageCreate),
        FUNCTION(rasm_recognize_document),
        FUNCTION(rasm_recognize_text),
        FUNCTION(rasm_host_low_power_mode_read),
        FUNCTION(rasm_cf_number_create_uint64),
        FUNCTION(rasm_log_open),
        FUNCTION(rasm_log_enabled),
        FUNCTION(rasm_log_write),
        FUNCTION(rasm_log_close),
        FUNCTION(SecCopyErrorMessageString),
        FUNCTION(SecCertificateGetTypeID),
        FUNCTION(SecCertificateCopyData),
        FUNCTION(SecRequirementGetTypeID),
        FUNCTION(SecRequirementCreateWithStringAndErrors),
        FUNCTION(SecRequirementCopyString),
        FUNCTION(SecTrustGetTypeID),
        FUNCTION(SecTrustCopyCertificateChain),
        FUNCTION(SecStaticCodeCreateWithPath),
        FUNCTION(SecCodeCopyGuestWithAttributes),
        FUNCTION(SecCodeCopySigningInformation),
        FUNCTION(SecCodeCheckValidityWithErrors),
        FUNCTION(SecStaticCodeCheckValidityWithErrors),
        FUNCTION(SecItemCopyMatching),
        FUNCTION(SecItemAdd),
        FUNCTION(SecItemUpdate),
        FUNCTION(SecItemDelete),
        FUNCTION(IOPSCopyPowerSourcesInfo),
        FUNCTION(IOPSCopyPowerSourcesList),
        FUNCTION(IOPSGetPowerSourceDescription),
        FUNCTION(IOPSGetProvidingPowerSourceType),
        FUNCTION(IOPSGetTimeRemainingEstimate),
        FUNCTION(IOPSGetBatteryWarningLevel),
        FUNCTION(IOPSCopyExternalPowerAdapterDetails),
        FUNCTION(IOCopySystemLoadAdvisoryDetailed),
        FUNCTION(launch_activate_socket),
        FUNCTION(free),
        FUNCTION(strdup),
        FUNCTION(dup),
        FUNCTION(notify_post),
        FUNCTION(notify_register_check),
        FUNCTION(notify_register_file_descriptor),
        FUNCTION(notify_check),
        FUNCTION(notify_get_state),
        FUNCTION(notify_set_state),
        FUNCTION(notify_cancel),
        FUNCTION(dispatch_get_global_queue),
        FUNCTION(dispatch_source_create),
        FUNCTION(dispatch_set_context),
        FUNCTION(dispatch_set_finalizer_f),
        FUNCTION(dispatch_source_set_event_handler_f),
        FUNCTION(dispatch_activate),
        FUNCTION(dispatch_source_cancel),
        FUNCTION(dispatch_release),
        FUNCTION(sysctl),
        FUNCTION(sysctlbyname),
        FUNCTION(__error),
        FUNCTION(strerror),
        FUNCTION(mach_host_self),
        FUNCTION(mach_port_deallocate),
        FUNCTION(mach_timebase_info),
        FUNCTION(host_statistics64),
        FUNCTION(task_name_for_pid),
        FUNCTION(task_info),
        FUNCTION(mach_error_string),
        FUNCTION(macho_arch_name_for_cpu_type),
        FUNCTION(proc_listallpids),
        FUNCTION(proc_pidinfo),
        FUNCTION(proc_pidpath),
        FUNCTION(proc_pid_rusage),
    };
    return entry("functions", std::format("{{{:n:s}}}", specs | std::views::transform(format_function) | std::ranges::to<std::vector>()));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main() -> int {
    const auto sdk = object(structs_table(), constants_table(), symbols_table(), enumerations_table(), strings_table(), functions_table());
    std::print("{:-<90}\n\nconst sdk = {} as const;\n\n{:-<90}\n\nexport {{ sdk }};\n", "// --- [CONSTANTS] ", sdk, "// --- [EXPORTS] ");
}
