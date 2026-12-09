#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <Foundation/NSAutoreleasePool.h>
#include <Foundation/NSKeyValueCoding.h>
#include <Foundation/NSProcessInfo.h>
#include <Foundation/NSValue.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <Kernel/kern/cs_blobs.h>
#include <Security/Security.h>
#include <Vision/Vision.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <launch.h>
#include <libkern/OSThermalNotification.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach-o/utils.h>
#include <mach/mach.h>
#include <mach/mach_error.h>
#include <mach/mach_time.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <notify.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>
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
#include <format>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

extern "C" auto rasm_recognize_document(const void* image, const char* options) -> void*;

// --- [CONSTANTS] -----------------------------------------------------------------------

#define FORMAT "%{public}s"

static_assert(sizeof(void*) == 8, "node:ffi pointers require 64-bit Darwin");
static_assert(sizeof(CFIndex) == 8 && sizeof(mach_port_t) == 4 && sizeof(pid_t) == 4, "Darwin FFI scalar widths mismatch");

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Section_location {
    std::string_view segment;
    std::string_view section;
};

struct Os_log_descriptor {
    std::ptrdiff_t argument_offset;
    std::array<std::uint8_t, __builtin_os_log_format_buffer_size(FORMAT, static_cast<const char*>(FORMAT))> buffer;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Type>
consteval auto type_name() noexcept -> std::string_view {
    using Plain = std::remove_cv_t<Type>;
    if constexpr (std::is_void_v<Plain>) {
        return "void";
    } else if constexpr (std::is_pointer_v<Plain>) {
        return "pointer";
    } else if constexpr (std::is_same_v<Plain, bool>) {
        return "bool";
    } else if constexpr (std::is_enum_v<Plain>) {
        return type_name<std::underlying_type_t<Plain>>();
    } else if constexpr (std::is_integral_v<Plain> && sizeof(Plain) <= 8) {
        return std::array{std::array{"u8", "u16", "u32", "u64"}, std::array{"i8", "i16", "i32", "i64"}}[std::is_signed_v<Plain>][std::countr_zero(sizeof(Plain))];
    } else if constexpr (std::is_same_v<Plain, float>) {
        return "f32";
    } else if constexpr (std::is_same_v<Plain, double>) {
        return "f64";
    } else {
        static_assert(false, "node:ffi passes no struct, union, block, 128-bit integer, or long double by value");
    }
}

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

consteval auto split_section(const std::string_view location) noexcept -> Section_location {
    const auto comma = std::ranges::find(location, ',');
    const std::string_view rest{std::ranges::next(comma, 1, location.end()), location.end()};
    return {.segment = std::string_view{location.begin(), comma}, .section = std::string_view{rest.begin(), std::ranges::find(rest, ',')}};
}

constexpr Section_location os_log_section = split_section(OS_LOG_STRING_SECTION);
static_assert(!os_log_section.segment.empty() && !os_log_section.section.empty(), "OS_LOG_STRING_SECTION must name segment,section");

auto entry(const std::string_view name, const std::string_view value) -> std::string { return std::format("{:?}: {}", name, value); }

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

auto text(const std::string_view value) -> std::string { return std::format("{:?}", value); }

auto text(const CFStringRef value) -> std::string {
    std::string spelling(static_cast<std::size_t>(CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), kCFStringEncodingUTF8)) + 1U, '\0');
    if (CFStringGetCString(value, spelling.data(), static_cast<CFIndex>(spelling.size()), kCFStringEncodingUTF8) == 0U) {
        __builtin_verbose_trap("sdk", "CFString holds no UTF-8 spelling");
    }
    spelling.resize(spelling.find('\0'));
    return text(spelling);
}

template <typename Record>
auto record_at(const std::span<const std::byte> bytes) -> Record {
    std::array<std::byte, sizeof(Record)> held{};
    std::ranges::copy(bytes.first(sizeof(Record)), held.begin());
    return std::bit_cast<Record>(held);
}

auto image(const void* const address) -> std::string {
    Dl_info found{};
    if (dladdr(address, &found) == 0 || found.dli_fbase == nullptr) {
        __builtin_verbose_trap("sdk", "dladdr finds no image holding a symbol");
    }
    const auto* const base = static_cast<const std::byte*>(found.dli_fbase);
#pragma clang unsafe_buffer_usage begin
    const auto header = record_at<mach_header_64>(std::span{base, sizeof(mach_header_64)});
    const std::span commands{base + sizeof(mach_header_64), header.sizeofcmds};
#pragma clang unsafe_buffer_usage end
    std::size_t offset = 0;
    for (std::uint32_t index = 0; index < header.ncmds; ++index) {
        const auto command = record_at<load_command>(commands.subspan(offset));
        if (command.cmd == LC_ID_DYLIB) {
            const auto name = commands.subspan(offset, command.cmdsize).subspan(record_at<dylib_command>(commands.subspan(offset)).dylib.name.offset);
            return text(name
                        | std::views::take_while([](const std::byte unit) { return unit != std::byte{}; })
                        | std::views::transform([](const std::byte unit) { return static_cast<char>(unit); })
                        | std::ranges::to<std::string>());
        }
        offset += command.cmdsize;
    }
    __builtin_verbose_trap("sdk", "image holding a symbol states no install name");
}

template <typename Symbol>
auto image(Symbol* const symbol) -> std::string {
    if constexpr (std::is_function_v<Symbol>) {
        return image(reinterpret_cast<const void*>(symbol));
    } else {
        return image(static_cast<const void*>(symbol));
    }
}

template <typename Result, typename... Parameters, std::convertible_to<std::string_view>... Entries>
auto signature(Result (*)(Parameters...), const Entries&... entries) -> std::string {
    std::vector<std::string_view> arguments;
    (arguments.append_range(argument_names<Parameters>()), ...);
    return object(entry("arguments", std::format("{}", arguments)), entry("return", text(type_name<Result>())), entries...);
}

template <typename Result, typename... Parameters, typename... Entries>
auto signature(Result (*)(Parameters..., ...), const Entries&...) -> std::string = delete("node:ffi calls no variadic function");

auto os_log_descriptor() noexcept -> Os_log_descriptor {
    const char* const argument = FORMAT;
    Os_log_descriptor descriptor{.argument_offset = 0, .buffer = {}};
    __builtin_os_log_format(descriptor.buffer.data(), FORMAT, argument);
    const auto bytes = std::as_writable_bytes(std::span{descriptor.buffer});
    const auto slot = std::ranges::search(bytes, std::as_bytes(std::span{&argument, 1}));
    if (slot.empty()) {
        __builtin_verbose_trap("sdk", "__builtin_os_log_format holds no argument pointer");
    }
    descriptor.argument_offset = slot.begin() - bytes.begin();
    std::ranges::fill(slot, std::byte{});
    return descriptor;
}

}

// --- [TABLES] --------------------------------------------------------------------------

#define GROUP(group, ...) entry(#group, object(__VA_ARGS__))
#define LAYOUT(record, ...) entry(#record, object(entry("size", number(sizeof(record))) __VA_OPT__(, ) __VA_ARGS__))
#define NUMBER(record, member) entry(#member, object(entry("offset", number(offsetof(record, member))), entry("type", text(type_name<decltype(std::declval<record>().member)>()))))
#define CSTRING(record, member) \
    entry(#member, object(entry("offset", number(offsetof(record, member))), entry("size", number(cstring_size<decltype(std::declval<record>().member)>())), entry("type", text("cstring"))))
#define CONSTANT(symbol) entry(#symbol, number(symbol))
#define CASE(enumeration, name) entry(#name, number(enumeration##name))
#define SYMBOL(symbol) entry(#symbol, image(&(symbol)))
#define TEXT(symbol) entry(#symbol, text(symbol))
#define PROPERTY(record, member) (static_cast<void>(sizeof(std::declval<record*>().member)), entry(#member, text(#member)))
#define KEY(symbol, ...) entry(#symbol, object(entry("key", text(symbol)), GROUP(values, __VA_ARGS__)))
#define FUNCTION(symbol) entry(#symbol, signature(&(symbol), entry("image", image(&(symbol))), entry("symbol", text(#symbol))))
#define METHOD(key, selector, type, ...) entry(key, object(__VA_OPT__(__VA_ARGS__, ) entry("selector", text(#selector)), entry("signature", signature(static_cast<type>(nullptr)))))
#define CLASS_METHOD(receiver, selector) \
    METHOD(#receiver "." #selector, \
           selector, \
           decltype([receiver selector]) (*)(Class, SEL), \
           entry("receiver", text(#receiver)), \
           entry("image", text(std::string_view{class_getImageName([receiver class])})))
#define INSTANCE_METHOD(receiver, selector, ...) \
    METHOD(#selector, selector, decltype([std::declval<receiver*>() selector __VA_OPT__(std::declval<__VA_ARGS__>())]) (*)(receiver*, SEL __VA_OPT__(, ) __VA_ARGS__))
#define INSTANCE_METHOD_PAIR(receiver, first, First, second, Second) \
    METHOD(#first ":" #second ":", first:second:, decltype([std::declval<receiver*>() first:std::declval<First>() second:std::declval<Second>()]) (*)(receiver*, SEL, First, Second))

// --- [COMPOSITION] ---------------------------------------------------------------------

int main() {
    const auto os_log = os_log_descriptor();
    const auto sdk = object(
        GROUP(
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
            LAYOUT(
                vm_statistics64,
                GROUP(
                    fields, NUMBER(vm_statistics64, pageins), NUMBER(vm_statistics64, pageouts), NUMBER(vm_statistics64, faults), NUMBER(vm_statistics64, swapins), NUMBER(vm_statistics64, swapouts)),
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
                               NUMBER(rusage_info_v6, ri_logical_writes)))),
            LAYOUT(CGPoint, GROUP(fields, NUMBER(CGPoint, x), NUMBER(CGPoint, y)))),
        GROUP(constants,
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
              CONSTANT(kCFCompareGreaterThan),
              CONSTANT(kCFNumberSInt64Type),
              CONSTANT(kCFNumberFloat64Type),
              CONSTANT(kCFURLPOSIXPathStyle),
              CONSTANT(kCFPropertyListImmutable),
              CONSTANT(kCFAbsoluteTimeIntervalSince1970),
              CONSTANT(kIOPSTimeRemainingUnknown),
              CONSTANT(kIOPSTimeRemainingUnlimited),
              CONSTANT(OS_LOG_TYPE_DEFAULT),
              CONSTANT(OS_LOG_TYPE_INFO),
              CONSTANT(OS_LOG_TYPE_DEBUG),
              CONSTANT(OS_LOG_TYPE_ERROR),
              CONSTANT(OS_LOG_TYPE_FAULT),
              CONSTANT(CHAR_BIT),
              CONSTANT(kCGImageAlphaLast),
              CONSTANT(kCGRenderingIntentDefault)),
        GROUP(symbols,
              SYMBOL(objc_msgSend),
              SYMBOL(kCFBooleanTrue),
              SYMBOL(kCFBooleanFalse),
              SYMBOL(kCFTypeArrayCallBacks),
              SYMBOL(kCFTypeDictionaryKeyCallBacks),
              SYMBOL(kCFTypeDictionaryValueCallBacks),
              SYMBOL(_dispatch_source_type_memorypressure),
              SYMBOL(mach_task_self_),
              SYMBOL(vm_kernel_page_size),
              SYMBOL(kCGColorSpaceSRGB)),
        GROUP(enumerations,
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
                    CONSTANT(kSecCodeSignatureHashSHA512)),
              GROUP(VNRequestTextRecognitionLevel, CASE(VNRequestTextRecognitionLevel, Accurate), CASE(VNRequestTextRecognitionLevel, Fast))),
        GROUP(strings,
              GROUP(paths, TEXT(_PATH_STDPATH)),
              GROUP(VNRectangleObservation,
                    PROPERTY(VNRectangleObservation, topLeft),
                    PROPERTY(VNRectangleObservation, topRight),
                    PROPERTY(VNRectangleObservation, bottomLeft),
                    PROPERTY(VNRectangleObservation, bottomRight)),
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
                    KEY(kSecUseDataProtectionKeychain))),
        GROUP(os_log,
              entry("segment", text(os_log_section.segment)),
              entry("section", text(os_log_section.section)),
              entry("format", text(FORMAT)),
              entry("argument", number(os_log.argument_offset)),
              entry("buffer", std::format("{}", os_log.buffer))),
        GROUP(functions,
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
              FUNCTION(CFNumberCompare),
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
              FUNCTION(objc_getClass),
              FUNCTION(sel_registerName),
              FUNCTION(launch_activate_socket),
              FUNCTION(free),
              FUNCTION(strdup),
              FUNCTION(dup),
              FUNCTION(os_log_create),
              FUNCTION(os_log_type_enabled),
              FUNCTION(os_release),
              FUNCTION(_os_log_impl),
              FUNCTION(_dyld_image_count),
              FUNCTION(_dyld_get_image_header),
              FUNCTION(getsectiondata),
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
              FUNCTION(proc_pid_rusage)),
        GROUP(methods,
              CLASS_METHOD(NSNumber, alloc),
              INSTANCE_METHOD(NSNumber, initWithUnsignedLongLong:, unsigned long long),
              CLASS_METHOD(NSProcessInfo, processInfo),
              INSTANCE_METHOD(NSProcessInfo, isLowPowerModeEnabled),
              CLASS_METHOD(NSAutoreleasePool, new),
              INSTANCE_METHOD(NSAutoreleasePool, drain),
              INSTANCE_METHOD(NSObject, valueForKey:, NSString*),
              INSTANCE_METHOD_PAIR(NSValue, getValue, void*, size, NSUInteger),
              CLASS_METHOD(VNRecognizeTextRequest, new),
              INSTANCE_METHOD(VNRecognizeTextRequest, setRecognitionLevel:, VNRequestTextRecognitionLevel),
              INSTANCE_METHOD(VNRecognizeTextRequest, setRecognitionLanguages:, NSArray<NSString*>*),
              INSTANCE_METHOD(VNRecognizeTextRequest, setAutomaticallyDetectsLanguage:, BOOL),
              INSTANCE_METHOD(VNRecognizeTextRequest, setCustomWords:, NSArray<NSString*>*),
              INSTANCE_METHOD(VNRecognizeTextRequest, supportedRecognitionLanguagesAndReturnError:, NSError**),
              INSTANCE_METHOD(VNRecognizeTextRequest, results),
              CLASS_METHOD(VNImageRequestHandler, alloc),
              INSTANCE_METHOD_PAIR(VNImageRequestHandler, initWithCGImage, CGImageRef, options, NSDictionary*),
              INSTANCE_METHOD_PAIR(VNImageRequestHandler, performRequests, NSArray<VNRequest*>*, error, NSError**),
              INSTANCE_METHOD(VNRecognizedTextObservation, topCandidates:, NSUInteger),
              INSTANCE_METHOD(VNRecognizedText, string),
              INSTANCE_METHOD(VNRecognizedText, confidence),
              INSTANCE_METHOD_PAIR(VNRecognizedText, boundingBoxForRange, NSRange, error, NSError**)));
    std::print("{:-<90}\n\nconst sdk = {} as const;\n\n{:-<90}\n\nexport {{ sdk }};\n", "// --- [CONSTANTS] ", sdk, "// --- [EXPORTS] ");
}
