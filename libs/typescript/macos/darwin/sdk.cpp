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
#include <MacTypes.h>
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
#include <os/log.h>
#include <paths.h>
#include <sys/errno.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <array>
#include <bit>
#include <climits>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <format>
#include <optional>
#include <print>
#include <ranges>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "darwin_exports.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Type>
concept Ffi_integer = std::integral<Type> && sizeof(Type) <= 8;

template <typename Type>
concept Enumeration = std::is_enum_v<Type>;

template <typename Type>
concept Structure = std::is_class_v<Type>;

template <typename Type>
concept Character_buffer = std::is_bounded_array_v<Type> && std::same_as<std::remove_extent_t<Type>, char>;

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(sizeof(void*) == 8 && sizeof(CFIndex) == 8 && sizeof(mach_port_t) == 4 && sizeof(pid_t) == 4, "node:ffi bindings require the scalar widths of 64-bit Darwin");

// --- [MODELS] --------------------------------------------------------------------------

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr Overloaded ffi_type{
    [](this auto, std::type_identity<void>) -> std::string_view { return "void"; },
    [](this auto, std::type_identity<bool>) -> std::string_view { return "bool"; },
    [](this auto, std::type_identity<float>) -> std::string_view { return "f32"; },
    [](this auto, std::type_identity<double>) -> std::string_view { return "f64"; },
    []<typename Type>(this auto, std::type_identity<Type*>) -> std::string_view { return "pointer"; },
    []<Ffi_integer Type>(this auto, std::type_identity<Type>) -> std::string_view {
        return std::array{std::array{"u8", "u16", "u32", "u64"}, std::array{"i8", "i16", "i32", "i64"}}[std::is_signed_v<Type>][std::countr_zero(sizeof(Type))];
    },
    []<Enumeration Type>(this auto self, std::type_identity<Type>) -> std::string_view { return self(std::type_identity<std::underlying_type_t<Type>>{}); },
    []<typename Type>(this auto, std::type_identity<Type>) -> std::string_view { static_assert(false, "node:ffi passes no struct, union, block, 128-bit integer, or long double by value"); }
};

template <typename Type>
constexpr std::string_view ffi = ffi_type(std::type_identity<std::remove_cv_t<Type>>{});

constexpr Overloaded ffi_arguments{
    []<typename Type>(std::type_identity<Type>) static { return std::array{ffi<Type>}; },
    []<Structure Type>(std::type_identity<Type>) static {
        const auto [... fields] = Type{};
        static_assert((sizeof(Type) <= 16 && ((sizeof(fields) == 8 && std::is_integral_v<decltype(fields)>) && ...))
                          || (sizeof...(fields) <= 4 && std::is_floating_point_v<decltype(fields...[0])> && (std::is_same_v<decltype(fields), decltype(fields...[0])> && ...)),
            "AAPCS64 passes a struct field by field only when each field fills an integer register or the struct is a homogeneous floating-point aggregate");
        return std::array{ffi<decltype(fields)>...};
    }
};

auto text(const std::string_view value) -> std::string { return std::format("{:?}", value); }

auto text(const CFStringRef value) -> std::string {
    const auto range = CFRangeMake(0, CFStringGetLength(value));
    const auto capacity = CFStringGetMaximumSizeForEncoding(range.length, kCFStringEncodingUTF8);
    std::vector<std::uint8_t> bytes(static_cast<std::size_t>(capacity));
    CFIndex written{};
    return CFStringGetBytes(value, range, kCFStringEncodingUTF8, '?', Boolean{}, bytes.data(), capacity, &written) == range.length
               ? text(std::string{std::from_range, bytes | std::views::take(written)})
               : "null";
}

auto entry(const std::string_view name, const auto& value) -> std::string { return std::format("{:?}: {}", name, value); }

auto object(const std::convertible_to<std::string_view> auto&... entries) -> std::string { return std::format("{{{:n:s}}}", std::array<std::string_view, sizeof...(entries)>{entries...}); }

template <typename Member>
auto field(const std::size_t offset, std::type_identity<Member>) -> std::string {
    return object(entry("offset", offset), entry("type", text(ffi<Member>)));
}

template <Character_buffer Member>
auto field(const std::size_t offset, std::type_identity<Member>) -> std::string {
    return object(entry("offset", offset), entry("size", std::extent_v<Member>), entry("type", text("cstring")));
}

auto loaded_image(const auto& symbol) -> std::optional<Dl_info> {
    Dl_info found{};
    const Overloaded locate{[&found]<typename Function>(const Function& target)
            requires std::is_function_v<Function>
        { return dladdr(std::bit_cast<const void*>(&target), &found); },
        [&found](const auto& target) { return dladdr(static_cast<const void*>(&target), &found); }};
    return locate(symbol) != 0 && found.dli_fname != nullptr ? std::optional{found} : std::nullopt;
}

auto image(const std::optional<Dl_info>& loaded, const std::optional<Dl_info>& packaged) -> std::string {
    return loaded
        .transform([&packaged](const Dl_info& found) {
            const std::string_view path{found.dli_fname};
            return packaged && packaged->dli_fbase == found.dli_fbase ? text(std::format("@rpath/{}", path.substr(path.rfind('/') + 1))) : text(path);
        })
        .value_or("null");
}

template <typename Result, typename... Parameters>
auto function(Result (&symbol)(Parameters...), const std::string_view name, const std::optional<Dl_info>& packaged) -> std::string {
    return entry(name,
        object(entry("arguments", std::format("[{:n}]", std::tuple_cat(ffi_arguments(std::type_identity<Parameters>{})...))),
            entry("return", text(ffi<Result>)),
            entry("image", image(loaded_image(symbol), packaged)),
            entry("symbol", text(name))));
}

template <typename Result, typename... Parameters>
auto function(Result (&)(Parameters..., ...), std::string_view, const std::optional<Dl_info>&) -> std::string = delete("node:ffi calls no variadic function");

#define GROUP(group, ...) entry(#group, object(__VA_ARGS__))
#define LAYOUT(record, ...) entry(#record, []<typename Record>(std::type_identity<Record>) { return object(entry("size", sizeof(Record)) __VA_OPT__(, ) __VA_ARGS__); }(std::type_identity<record>{}))
#define FIELD(member) entry(#member, field(offsetof(Record, member), std::type_identity<decltype(std::declval<Record>().member)>{}))
#define CONSTANT(symbol) entry(#symbol, +(symbol))
#define SYMBOL(symbol) entry(#symbol, image(loaded_image(symbol), packaged))
#define TEXT(symbol) entry(#symbol, text(symbol))
#define KEY(symbol, ...) entry(#symbol, object(entry("key", text(symbol)), GROUP(values, __VA_ARGS__)))
#define FUNCTION(symbol) function(symbol, #symbol, packaged)

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main() -> int {
    const auto packaged = loaded_image(darwin_low_power_mode_read);
    std::print("{:-<90}\n\nconst sdk = {} as const;\n\n{:-<90}\n\nexport {{ sdk }};\n",
        "// --- [CONSTANTS] ",
        object(GROUP(structs,
                   LAYOUT(ifmibdata,
                       GROUP(fields,
                           FIELD(ifmd_flags),
                           FIELD(ifmd_snd_drops),
                           FIELD(ifmd_data.ifi_ipackets),
                           FIELD(ifmd_data.ifi_ierrors),
                           FIELD(ifmd_data.ifi_opackets),
                           FIELD(ifmd_data.ifi_oerrors),
                           FIELD(ifmd_data.ifi_iqdrops),
                           FIELD(ifmd_name)),
                       GROUP(units, GROUP(bytes, FIELD(ifmd_data.ifi_ibytes), FIELD(ifmd_data.ifi_obytes)))),
                   LAYOUT(vm_statistics64,
                       GROUP(fields, FIELD(pageins), FIELD(pageouts), FIELD(faults), FIELD(swapins), FIELD(swapouts)),
                       GROUP(units, GROUP(vm_kernel_page_size, FIELD(wire_count), FIELD(purgeable_count), FIELD(compressor_page_count), FIELD(internal_page_count)))),
                   LAYOUT(proc_taskinfo, GROUP(fields, FIELD(pti_threadnum)), GROUP(units, GROUP(bytes, FIELD(pti_virtual_size)))),
                   LAYOUT(proc_fdinfo),
                   LAYOUT(kinfo_proc,
                       GROUP(fields,
                           FIELD(kp_proc.p_stat),
                           FIELD(kp_proc.p_starttime.tv_sec),
                           FIELD(kp_proc.p_starttime.tv_usec),
                           FIELD(kp_eproc.e_ppid),
                           FIELD(kp_eproc.e_pgid),
                           FIELD(kp_eproc.e_ucred.cr_uid),
                           FIELD(kp_eproc.e_pcred.p_ruid),
                           FIELD(kp_eproc.e_pcred.p_rgid),
                           FIELD(kp_proc.p_comm))),
                   LAYOUT(proc_vnodepathinfo, GROUP(fields, FIELD(pvi_cdir.vip_path))),
                   LAYOUT(proc_archinfo, GROUP(fields, FIELD(p_cputype), FIELD(p_cpusubtype))),
                   LAYOUT(rusage_info_v6,
                       GROUP(fields,
                           FIELD(ri_pkg_idle_wkups),
                           FIELD(ri_interrupt_wkups),
                           FIELD(ri_pageins),
                           FIELD(ri_page_cache_hits),
                           FIELD(ri_child_pkg_idle_wkups),
                           FIELD(ri_child_interrupt_wkups),
                           FIELD(ri_child_pageins),
                           FIELD(ri_instructions),
                           FIELD(ri_cycles),
                           FIELD(ri_pinstructions),
                           FIELD(ri_pcycles),
                           FIELD(ri_energy_nj),
                           FIELD(ri_penergy_nj),
                           FIELD(ri_billed_energy),
                           FIELD(ri_serviced_energy),
                           FIELD(ri_flags)),
                       GROUP(units,
                           GROUP(mach_absolute_time,
                               FIELD(ri_proc_start_abstime),
                               FIELD(ri_proc_exit_abstime),
                               FIELD(ri_user_time),
                               FIELD(ri_system_time),
                               FIELD(ri_user_ptime),
                               FIELD(ri_system_ptime),
                               FIELD(ri_secure_time_in_system),
                               FIELD(ri_secure_ptime_in_system),
                               FIELD(ri_billed_system_time),
                               FIELD(ri_serviced_system_time),
                               FIELD(ri_child_user_time),
                               FIELD(ri_child_system_time),
                               FIELD(ri_child_elapsed_abstime),
                               FIELD(ri_runnable_time),
                               FIELD(ri_page_wait_time_mach),
                               FIELD(ri_cpu_time_qos_default),
                               FIELD(ri_cpu_time_qos_maintenance),
                               FIELD(ri_cpu_time_qos_background),
                               FIELD(ri_cpu_time_qos_utility),
                               FIELD(ri_cpu_time_qos_legacy),
                               FIELD(ri_cpu_time_qos_user_initiated),
                               FIELD(ri_cpu_time_qos_user_interactive)),
                           GROUP(bytes,
                               FIELD(ri_wired_size),
                               FIELD(ri_resident_size),
                               FIELD(ri_phys_footprint),
                               FIELD(ri_lifetime_max_phys_footprint),
                               FIELD(ri_interval_max_phys_footprint),
                               FIELD(ri_neural_footprint),
                               FIELD(ri_lifetime_max_neural_footprint),
                               FIELD(ri_interval_max_neural_footprint),
                               FIELD(ri_conclave_footprint),
                               FIELD(ri_diskio_bytesread),
                               FIELD(ri_diskio_byteswritten),
                               FIELD(ri_logical_writes))))),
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
                CONSTANT(kCFNumberSInt64Type),
                CONSTANT(kCFNumberFloat64Type),
                CONSTANT(kCFURLPOSIXPathStyle),
                CONSTANT(kCFPropertyListImmutable),
                CONSTANT(kCFAbsoluteTimeIntervalSince1970),
                CONSTANT(kIOPSTimeRemainingUnknown),
                CONSTANT(kIOPSTimeRemainingUnlimited),
                CONSTANT(CHAR_BIT),
                CONSTANT(OS_LOG_TYPE_DEBUG),
                CONSTANT(OS_LOG_TYPE_INFO),
                CONSTANT(OS_LOG_TYPE_DEFAULT),
                CONSTANT(OS_LOG_TYPE_ERROR),
                CONSTANT(OS_LOG_TYPE_FAULT),
                CONSTANT(kCGImageAlphaLast),
                CONSTANT(kCGRenderingIntentDefault)),
            GROUP(symbols,
                SYMBOL(kCFBooleanTrue),
                SYMBOL(kCFBooleanFalse),
                SYMBOL(kCFTypeArrayCallBacks),
                SYMBOL(kCFTypeDictionaryKeyCallBacks),
                SYMBOL(kCFTypeDictionaryValueCallBacks),
                SYMBOL(_dispatch_source_type_memorypressure),
                SYMBOL(_dispatch_source_type_proc),
                SYMBOL(mach_task_self_),
                SYMBOL(vm_kernel_page_size),
                SYMBOL(kCGColorSpaceSRGB)),
            GROUP(enumerations,
                GROUP(darwin_vision_status, CONSTANT(darwin_vision_status_pending), CONSTANT(darwin_vision_status_ready), CONSTANT(darwin_vision_status_failed)),
                GROUP(darwin_cf_integer_representation,
                    CONSTANT(darwin_cf_integer_representation_invalid),
                    CONSTANT(darwin_cf_integer_representation_signed),
                    CONSTANT(darwin_cf_integer_representation_unsigned)),
                GROUP(darwin_unified_log_privacy, CONSTANT(darwin_unified_log_privacy_private), CONSTANT(darwin_unified_log_privacy_public)),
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
                GROUP(dispatch_source_proc_flags_t, CONSTANT(DISPATCH_PROC_EXIT), CONSTANT(DISPATCH_PROC_FORK), CONSTANT(DISPATCH_PROC_EXEC), CONSTANT(DISPATCH_PROC_SIGNAL)),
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
                    CONSTANT(kSecCodeSignatureHashSHA512))),
            GROUP(strings,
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
                    KEY(kSecUseDataProtectionKeychain))),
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
                FUNCTION(CGDataProviderCreateWithCFData),
                FUNCTION(CGImageCreate),
                FUNCTION(darwin_vision_document_recognize),
                FUNCTION(darwin_vision_text_recognize),
                FUNCTION(darwin_vision_document_start),
                FUNCTION(darwin_vision_text_start),
                FUNCTION(darwin_vision_request_copy_result),
                FUNCTION(darwin_vision_request_close),
                FUNCTION(darwin_low_power_mode_read),
                FUNCTION(darwin_low_power_mode_observe),
                FUNCTION(darwin_low_power_mode_stop),
                FUNCTION(darwin_cf_number_create_uint64),
                FUNCTION(darwin_cf_number_read_integer),
                FUNCTION(darwin_unified_log_open),
                FUNCTION(darwin_unified_log_is_enabled),
                FUNCTION(darwin_unified_log_write),
                FUNCTION(darwin_unified_log_close),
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
                FUNCTION(proc_pid_rusage))),
        "// --- [EXPORTS] ");
}
