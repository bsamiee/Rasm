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

#include <algorithm>
#include <array>
#include <bit>
#include <climits>
#include <concepts>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <format>
#include <iterator>
#include <optional>
#include <print>
#include <ranges>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>

#include "darwin_exports.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

static_assert(sizeof(void*) == 8 && sizeof(CFIndex) == 8 && sizeof(mach_port_t) == 4 && sizeof(pid_t) == 4, "node:ffi bindings require the scalar widths of 64-bit Darwin");

template <typename Type>
constexpr std::string_view ffi = [] static {
    static_assert(std::is_void_v<Type> || std::is_pointer_v<Type> || std::same_as<Type, float> || std::same_as<Type, double>, "Unsupported node:ffi value type");
    return std::is_void_v<Type> ? "void" : std::is_pointer_v<Type> ? "pointer" : std::same_as<Type, float> ? "f32" : "f64";
}();

template <std::integral Type>
    requires(sizeof(Type) <= 8)
constexpr std::string_view ffi<Type> = [] static {
    constexpr std::array codes{std::array{"u8", "u16", "u32", "u64"}, std::array{"i8", "i16", "i32", "i64"}};
    return std::same_as<Type, bool> ? "bool" : codes[std::is_signed_v<Type>][std::countr_zero(sizeof(Type))];
}();

template <typename Type>
    requires std::is_enum_v<Type>
constexpr std::string_view ffi<Type> = ffi<std::underlying_type_t<Type>>;

template <typename Type>
constexpr auto ffi_arguments = std::array{ffi<Type>};

template <typename Type>
    requires std::is_class_v<Type>
constexpr auto ffi_arguments<Type> = [] static {
    const auto [... fields] = Type{};
    static_assert((sizeof(Type) <= 16 && ((sizeof(fields) == 8 && std::integral<decltype(fields)>) && ...))
                      || (sizeof...(fields) <= 4 && std::floating_point<decltype(fields...[0])> && (std::same_as<decltype(fields), decltype(fields...[0])> && ...)),
        "AAPCS64 passes a struct field by field only when each field fills an integer register or the struct is a homogeneous floating-point aggregate");
    return std::array{ffi<decltype(fields)>...};
}();

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Type>
concept Character_array = std::is_bounded_array_v<Type> && std::same_as<std::remove_extent_t<Type>, char>;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto text(const std::string_view value) -> std::string { return std::format("{:?}", value); }

auto text(const CFStringRef value) -> std::string {
    std::string bytes(static_cast<std::size_t>(CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), kCFStringEncodingUTF8)) + 1, '\0');
    return CFStringGetCString(value, bytes.data(), std::ssize(bytes), kCFStringEncodingUTF8) != 0 ? text(std::string_view{bytes}.substr(0, bytes.find('\0'))) : "null";
}

auto text(const Character_array auto& value) -> std::string { return text(std::string_view{std::data(value), std::size(value) - 1}); }

auto entry(const std::string_view name, const auto& value) -> std::string { return std::format("{:?}: {}", name, value); }

auto object(const std::convertible_to<std::string_view> auto&... entries) -> std::string { return std::format("{{{:n:s}}}", std::array<std::string_view, sizeof...(entries)>{entries...}); }

auto table(const std::string_view names, const auto& row, const auto&... values) -> std::string {
    std::array<std::string_view, sizeof...(values)> listed{};
    std::ranges::transform(names | std::views::split(','), listed.begin(), [](const auto& part) static {
        const std::string_view token{part};
        return token.substr(token.find_first_not_of(' '));
    });
    return std::apply([&](const auto&... name) { return object(entry(name, row(name, values))...); }, listed);
}

template <typename Member>
auto field(const std::size_t offset) -> std::string {
    return object(entry("offset", offset), entry("type", text(ffi<Member>)));
}

template <Character_array Member>
auto field(const std::size_t offset) -> std::string {
    return object(entry("offset", offset), entry("size", std::extent_v<Member>), entry("type", text("cstring")));
}

auto locate(const auto& object, Dl_info& found) -> bool { return dladdr(static_cast<const void*>(&object), &found) != 0; }

template <typename Function>
    requires std::is_function_v<Function>
auto locate(const Function& function, Dl_info& found) -> bool {
    return dladdr(std::bit_cast<const void*>(&function), &found) != 0;
}

auto loaded_image(const auto& symbol) -> std::optional<Dl_info> {
    Dl_info found{};
    return locate(symbol, found) && found.dli_fname != nullptr ? std::optional{found} : std::nullopt;
}

constexpr auto constant = [](std::string_view, const auto& value) static { return +value; };

constexpr auto string = [](std::string_view, const auto& value) static { return text(value); };

#define GROUP(group, ...) entry(#group, object(__VA_ARGS__))
#define CONSTANTS(group, ...) entry(#group, table(#__VA_ARGS__, constant, __VA_ARGS__))
#define STRINGS(group, ...) entry(#group, table(#__VA_ARGS__, string, __VA_ARGS__))
#define SYMBOLS(group, ...) entry(#group, table(#__VA_ARGS__, image, __VA_ARGS__))
#define FUNCTIONS(group, ...) entry(#group, table(#__VA_ARGS__, signature, __VA_ARGS__))
#define LAYOUT(record, ...) entry(#record, []<typename Record>() static { return object(entry("size", sizeof(Record)) __VA_OPT__(, ) __VA_ARGS__); }.operator()<record>())
#define FIELD(member) entry(#member, field<decltype(std::declval<Record>().member)>(offsetof(Record, member)))
#define KEY(symbol, ...) entry(#symbol, object(entry("key", text(symbol)), entry("values", table(#__VA_ARGS__, string __VA_OPT__(, ) __VA_ARGS__))))

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main() -> int {
    const auto image = [packaged = loaded_image(darwin_low_power_mode_read)](std::string_view, const auto& symbol) {
        return loaded_image(symbol)
            .transform([&](const Dl_info& found) {
                const std::string_view path{found.dli_fname};
                return packaged && packaged->dli_fbase == found.dli_fbase ? text(std::format("@rpath/{}", path.substr(path.rfind('/') + 1))) : text(path);
            })
            .value_or("null");
    };
    const auto signature = [&image]<typename Result, bool Nonthrowing, typename... Parameters>(const std::string_view name, Result (&symbol)(Parameters...) noexcept(Nonthrowing)) {
        return object(entry("arguments", std::format("[{:n}]", std::tuple_cat(ffi_arguments<Parameters>...))),
            entry("return", text(ffi<Result>)),
            entry("image", image(name, symbol)),
            entry("symbol", text(name)));
    };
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
            CONSTANTS(constants,
                CTL_KERN,
                KERN_PROC,
                KERN_PROC_PID,
                KERN_PROCARGS2,
                CTL_NET,
                PF_LINK,
                NETLINK_GENERIC,
                IFMIB_SYSTEM,
                IFMIB_IFCOUNT,
                IFMIB_IFDATA,
                IFDATA_GENERAL,
                IFF_UP,
                IFF_RUNNING,
                HOST_VM_INFO64,
                HOST_VM_INFO64_COUNT,
                TASK_AUDIT_TOKEN,
                TASK_AUDIT_TOKEN_COUNT,
                PROC_PIDLISTFDS,
                PROC_PIDTASKINFO,
                PROC_PIDVNODEPATHINFO,
                PROC_PIDARCHINFO,
                PROC_PIDPATHINFO_MAXSIZE,
                RUSAGE_INFO_V6,
                NOTIFY_REUSE,
                DISPATCH_QUEUE_PRIORITY_DEFAULT,
                kCFStringEncodingUTF16LE,
                kCFNumberSInt64Type,
                kCFNumberFloat64Type,
                kCFURLPOSIXPathStyle,
                kCFPropertyListImmutable,
                kCFAbsoluteTimeIntervalSince1970,
                kIOPSTimeRemainingUnknown,
                kIOPSTimeRemainingUnlimited,
                CHAR_BIT,
                OS_LOG_TYPE_DEBUG,
                OS_LOG_TYPE_INFO,
                OS_LOG_TYPE_DEFAULT,
                OS_LOG_TYPE_ERROR,
                OS_LOG_TYPE_FAULT,
                kCGImageAlphaLast,
                kCGRenderingIntentDefault),
            SYMBOLS(symbols,
                kCFBooleanTrue,
                kCFBooleanFalse,
                kCFTypeArrayCallBacks,
                kCFTypeDictionaryKeyCallBacks,
                kCFTypeDictionaryValueCallBacks,
                _dispatch_source_type_memorypressure,
                _dispatch_source_type_proc,
                mach_task_self_,
                vm_kernel_page_size,
                kCGColorSpaceSRGB),
            GROUP(enumerations,
                CONSTANTS(darwin_vision_status, darwin_vision_status_pending, darwin_vision_status_ready, darwin_vision_status_failed),
                CONSTANTS(darwin_cf_integer_representation, darwin_cf_integer_representation_invalid, darwin_cf_integer_representation_signed, darwin_cf_integer_representation_unsigned),
                CONSTANTS(darwin_unified_log_privacy, darwin_unified_log_privacy_private, darwin_unified_log_privacy_public),
                CONSTANTS(p_stat, SIDL, SRUN, SSLEEP, SSTOP, SZOMB),
                CONSTANTS(ri_flags, RU_PROC_RUNS_RESLIDE),
                CONSTANTS(kern_return_t,
                    KERN_SUCCESS,
                    KERN_INVALID_ADDRESS,
                    KERN_PROTECTION_FAILURE,
                    KERN_NO_SPACE,
                    KERN_INVALID_ARGUMENT,
                    KERN_FAILURE,
                    KERN_RESOURCE_SHORTAGE,
                    KERN_NOT_RECEIVER,
                    KERN_NO_ACCESS,
                    KERN_MEMORY_FAILURE,
                    KERN_MEMORY_ERROR,
                    KERN_ALREADY_IN_SET,
                    KERN_NOT_IN_SET,
                    KERN_NAME_EXISTS,
                    KERN_ABORTED,
                    KERN_INVALID_NAME,
                    KERN_INVALID_TASK,
                    KERN_INVALID_RIGHT,
                    KERN_INVALID_VALUE,
                    KERN_UREFS_OVERFLOW,
                    KERN_INVALID_CAPABILITY,
                    KERN_RIGHT_EXISTS,
                    KERN_INVALID_HOST,
                    KERN_MEMORY_PRESENT,
                    KERN_MEMORY_DATA_MOVED,
                    KERN_MEMORY_RESTART_COPY,
                    KERN_INVALID_PROCESSOR_SET,
                    KERN_POLICY_LIMIT,
                    KERN_INVALID_POLICY,
                    KERN_INVALID_OBJECT,
                    KERN_ALREADY_WAITING,
                    KERN_DEFAULT_SET,
                    KERN_EXCEPTION_PROTECTED,
                    KERN_INVALID_LEDGER,
                    KERN_INVALID_MEMORY_CONTROL,
                    KERN_INVALID_SECURITY,
                    KERN_NOT_DEPRESSED,
                    KERN_TERMINATED,
                    KERN_LOCK_SET_DESTROYED,
                    KERN_LOCK_UNSTABLE,
                    KERN_LOCK_OWNED,
                    KERN_LOCK_OWNED_SELF,
                    KERN_SEMAPHORE_DESTROYED,
                    KERN_RPC_SERVER_TERMINATED,
                    KERN_RPC_TERMINATE_ORPHAN,
                    KERN_RPC_CONTINUE_ORPHAN,
                    KERN_NOT_SUPPORTED,
                    KERN_NODE_DOWN,
                    KERN_NOT_WAITING,
                    KERN_OPERATION_TIMED_OUT,
                    KERN_CODESIGN_ERROR,
                    KERN_POLICY_STATIC,
                    KERN_INSUFFICIENT_BUFFER_SIZE,
                    KERN_DENIED,
                    KERN_MISSING_KC,
                    KERN_INVALID_KC,
                    KERN_NOT_FOUND,
                    KERN_INVALID_GUARD_OBJECT_SLOT),
                CONSTANTS(OSStatus,
                    errSecSuccess,
                    errSecItemNotFound,
                    errSecDuplicateItem,
                    errSecAuthFailed,
                    errSecInteractionNotAllowed,
                    errSecMissingEntitlement,
                    errSecCSUnimplemented,
                    errSecCSInvalidObjectRef,
                    errSecCSInvalidFlags,
                    errSecCSObjectRequired,
                    errSecCSStaticCodeNotFound,
                    errSecCSUnsupportedGuestAttributes,
                    errSecCSInvalidAttributeValues,
                    errSecCSNoSuchCode,
                    errSecCSMultipleGuests,
                    errSecCSGuestInvalid,
                    errSecCSUnsigned,
                    errSecCSSignatureFailed,
                    errSecCSSignatureNotVerifiable,
                    errSecCSSignatureUnsupported,
                    errSecCSBadDictionaryFormat,
                    errSecCSResourcesNotSealed,
                    errSecCSResourcesNotFound,
                    errSecCSResourcesInvalid,
                    errSecCSBadResource,
                    errSecCSResourceRulesInvalid,
                    errSecCSReqInvalid,
                    errSecCSReqUnsupported,
                    errSecCSReqFailed,
                    errSecCSBadObjectFormat,
                    errSecCSInternalError,
                    errSecCSHostReject,
                    errSecCSNotAHost,
                    errSecCSSignatureInvalid,
                    errSecCSHostProtocolRelativePath,
                    errSecCSHostProtocolContradiction,
                    errSecCSHostProtocolDedicationError,
                    errSecCSHostProtocolNotProxy,
                    errSecCSHostProtocolStateError,
                    errSecCSHostProtocolUnrelated,
                    errSecCSNotSupported,
                    errSecCSCMSTooLarge,
                    errSecCSHostProtocolInvalidHash,
                    errSecCSStaticCodeChanged,
                    errSecCSSigDBDenied,
                    errSecCSSigDBAccess,
                    errSecCSHostProtocolInvalidAttribute,
                    errSecCSInfoPlistFailed,
                    errSecCSNoMainExecutable,
                    errSecCSBadBundleFormat,
                    errSecCSNoMatches,
                    errSecCSFileHardQuarantined,
                    errSecCSOutdated,
                    errSecCSDbCorrupt,
                    errSecCSResourceDirectoryFailed,
                    errSecCSUnsignedNestedCode,
                    errSecCSBadNestedCode,
                    errSecCSBadCallbackValue,
                    errSecCSHelperFailed,
                    errSecCSVetoed,
                    errSecCSBadLVArch,
                    errSecCSResourceNotSupported,
                    errSecCSRegularFile,
                    errSecCSUnsealedAppRoot,
                    errSecCSWeakResourceRules,
                    errSecCSDSStoreSymlink,
                    errSecCSAmbiguousBundleFormat,
                    errSecCSBadMainExecutable,
                    errSecCSBadFrameworkVersion,
                    errSecCSUnsealedFrameworkRoot,
                    errSecCSWeakResourceEnvelope,
                    errSecCSCancelled,
                    errSecCSInvalidPlatform,
                    errSecCSTooBig,
                    errSecCSInvalidSymlink,
                    errSecCSNotAppLike,
                    errSecCSBadDiskImageFormat,
                    errSecCSUnsupportedDigestAlgorithm,
                    errSecCSInvalidAssociatedFileData,
                    errSecCSInvalidTeamIdentifier,
                    errSecCSBadTeamIdentifier,
                    errSecCSSignatureUntrusted,
                    errSecMultipleExecSegments,
                    errSecCSInvalidEntitlements,
                    errSecCSInvalidRuntimeVersion,
                    errSecCSRevokedNotarization,
                    errSecCSCMSConstructionFailed,
                    errSecCSRemoteSignerFailed,
                    errSecCSRemoteSignerFirstSlotFull,
                    errSecCSRemoteSignerSecondSlotFull,
                    errSecCSUnsupportedAlgorithm,
                    errSecCSMultipleSelfSigning,
                    errSecCSDetachedCertificates),
                CONSTANTS(notify_status,
                    NOTIFY_STATUS_OK,
                    NOTIFY_STATUS_INVALID_NAME,
                    NOTIFY_STATUS_INVALID_TOKEN,
                    NOTIFY_STATUS_INVALID_PORT,
                    NOTIFY_STATUS_INVALID_FILE,
                    NOTIFY_STATUS_INVALID_SIGNAL,
                    NOTIFY_STATUS_INVALID_REQUEST,
                    NOTIFY_STATUS_NOT_AUTHORIZED,
                    NOTIFY_STATUS_OPT_DISABLE,
                    NOTIFY_STATUS_SERVER_NOT_FOUND,
                    NOTIFY_STATUS_NULL_INPUT,
                    NOTIFY_STATUS_FAILED),
                CONSTANTS(dispatch_source_memorypressure_flags_t, DISPATCH_MEMORYPRESSURE_NORMAL, DISPATCH_MEMORYPRESSURE_WARN, DISPATCH_MEMORYPRESSURE_CRITICAL),
                CONSTANTS(dispatch_source_proc_flags_t, DISPATCH_PROC_EXIT, DISPATCH_PROC_FORK, DISPATCH_PROC_EXEC, DISPATCH_PROC_SIGNAL),
                CONSTANTS(OSThermalPressureLevel,
                    kOSThermalPressureLevelNominal,
                    kOSThermalPressureLevelModerate,
                    kOSThermalPressureLevelHeavy,
                    kOSThermalPressureLevelTrapping,
                    kOSThermalPressureLevelSleeping),
                CONSTANTS(IOSystemLoadAdvisoryLevel, kIOSystemLoadAdvisoryLevelBad, kIOSystemLoadAdvisoryLevelOK, kIOSystemLoadAdvisoryLevelGreat),
                CONSTANTS(IOPSLowBatteryWarningLevel, kIOPSLowBatteryWarningNone, kIOPSLowBatteryWarningEarly, kIOPSLowBatteryWarningFinal),
                CONSTANTS(CFPropertyListFormat, kCFPropertyListOpenStepFormat, kCFPropertyListXMLFormat_v1_0, kCFPropertyListBinaryFormat_v1_0),
                CONSTANTS(SecCSFlags,
                    kSecCSConsiderExpiration,
                    kSecCSEnforceRevocationChecks,
                    kSecCSNoNetworkAccess,
                    kSecCSCheckTrustedAnchors,
                    kSecCSApplyEmbeddedPolicy,
                    kSecCSStripDisallowedXattrs,
                    kSecCSMatchGuestRequirementInKernel,
                    kSecCSUseClassicalSignature,
                    kSecCSUsePostQuantumSignature),
                CONSTANTS(SecCodeCopySigningInformation,
                    kSecCSInternalInformation,
                    kSecCSSigningInformation,
                    kSecCSRequirementInformation,
                    kSecCSDynamicInformation,
                    kSecCSContentInformation,
                    kSecCSSkipResourceDirectory,
                    kSecCSCalculateCMSDigest),
                CONSTANTS(SecStaticCodeCheckValidity,
                    kSecCSCheckAllArchitectures,
                    kSecCSDoNotValidateExecutable,
                    kSecCSDoNotValidateResources,
                    kSecCSCheckNestedCode,
                    kSecCSStrictValidate,
                    kSecCSFullReport,
                    kSecCSCheckGatekeeperArchitectures,
                    kSecCSRestrictSymlinks,
                    kSecCSRestrictToAppLike,
                    kSecCSRestrictSidebandData,
                    kSecCSUseSoftwareSigningCert,
                    kSecCSValidatePEH,
                    kSecCSSingleThreaded,
                    kSecCSAllowNetworkAccess),
                CONSTANTS(SecCodeSignatureFlags,
                    kSecCodeSignatureHost,
                    kSecCodeSignatureAdhoc,
                    kSecCodeSignatureForceHard,
                    kSecCodeSignatureForceKill,
                    kSecCodeSignatureForceExpiration,
                    kSecCodeSignatureRestrict,
                    kSecCodeSignatureEnforcement,
                    kSecCodeSignatureLibraryValidation,
                    kSecCodeSignatureRuntime,
                    kSecCodeSignatureLinkerSigned),
                CONSTANTS(kSecCodeInfoStatus,
                    CS_VALID,
                    CS_ADHOC,
                    CS_GET_TASK_ALLOW,
                    CS_INSTALLER,
                    CS_FORCED_LV,
                    CS_INVALID_ALLOWED,
                    CS_HARD,
                    CS_KILL,
                    CS_CHECK_EXPIRATION,
                    CS_RESTRICT,
                    CS_ENFORCEMENT,
                    CS_REQUIRE_LV,
                    CS_ENTITLEMENTS_VALIDATED,
                    CS_NVRAM_UNRESTRICTED,
                    CS_RUNTIME,
                    CS_LINKER_SIGNED,
                    CS_EXEC_SET_HARD,
                    CS_EXEC_SET_KILL,
                    CS_EXEC_SET_ENFORCEMENT,
                    CS_EXEC_INHERIT_SIP,
                    CS_KILLED,
                    CS_NO_UNTRUSTED_HELPERS,
                    CS_PLATFORM_BINARY,
                    CS_PLATFORM_PATH,
                    CS_DEBUGGED,
                    CS_SIGNED,
                    CS_DEV_CODE,
                    CS_DATAVAULT_CONTROLLER),
                CONSTANTS(SecCSDigestAlgorithm,
                    kSecCodeSignatureNoHash,
                    kSecCodeSignatureHashSHA1,
                    kSecCodeSignatureHashSHA256,
                    kSecCodeSignatureHashSHA256Truncated,
                    kSecCodeSignatureHashSHA384,
                    kSecCodeSignatureHashSHA512)),
            GROUP(strings,
                STRINGS(paths, _PATH_STDPATH),
                STRINGS(CFBundle, kCFBundleIdentifierKey),
                STRINGS(launchd,
                    LAUNCH_JOBKEY_LABEL,
                    LAUNCH_JOBKEY_BUNDLEPROGRAM,
                    LAUNCH_JOBKEY_PROGRAM,
                    LAUNCH_JOBKEY_PROGRAMARGUMENTS,
                    LAUNCH_JOBKEY_EXITTIMEOUT,
                    LAUNCH_JOBKEY_SOCKETS,
                    LAUNCH_JOBSOCKETKEY_NODENAME,
                    LAUNCH_JOBSOCKETKEY_SERVICENAME,
                    LAUNCH_JOBSOCKETKEY_PATHNAME),
                STRINGS(notify,
                    kIOPSNotifyLowBattery,
                    kIOPSNotifyTimeRemaining,
                    kIOPSNotifyPowerSource,
                    kIOPSNotifyAttach,
                    kIOPSNotifyAnyPowerSource,
                    kIOSystemLoadAdvisoryNotifyName,
                    kOSThermalNotificationPressureLevelName),
                STRINGS(IOPSGetProvidingPowerSourceType, kIOPMACPowerKey, kIOPMBatteryPowerKey, kIOPMUPSPowerKey),
                STRINGS(IOPSGetPowerSourceDescription,
                    kIOPSPowerSourceIDKey,
                    kIOPSPowerSourceStateKey,
                    kIOPSCurrentCapacityKey,
                    kIOPSMaxCapacityKey,
                    kIOPSDesignCapacityKey,
                    kIOPSNominalCapacityKey,
                    kIOPSTimeToEmptyKey,
                    kIOPSTimeToFullChargeKey,
                    kIOPSIsChargingKey,
                    kIOPSIsChargedKey,
                    kIOPSIsFinishingChargeKey,
                    kIOPSInternalFailureKey,
                    kIOPSIsPresentKey,
                    kIOPSVoltageKey,
                    kIOPSCurrentKey,
                    kIOPSTemperatureKey,
                    kIOPSNameKey,
                    kIOPSTypeKey,
                    kIOPSTransportTypeKey,
                    kIOPSVendorIDKey,
                    kIOPSProductIDKey,
                    kIOPSVendorDataKey,
                    kIOPSBatteryHealthKey,
                    kIOPSBatteryHealthConditionKey,
                    kIOPSBatteryFailureModesKey,
                    kIOPSHealthConfidenceKey,
                    kIOPSMaxErrKey,
                    kIOPSHardwareSerialNumberKey,
                    kIOPSLowWarnLevelKey,
                    kIOPSDeadWarnLevelKey),
                STRINGS(IOPSCopyExternalPowerAdapterDetails,
                    kIOPSPowerAdapterIDKey,
                    kIOPSPowerAdapterWattsKey,
                    kIOPSPowerAdapterRevisionKey,
                    kIOPSPowerAdapterSerialNumberKey,
                    kIOPSPowerAdapterFamilyKey,
                    kIOPSPowerAdapterCurrentKey,
                    kIOPSPowerAdapterSourceKey),
                STRINGS(SecCodeCopyGuestWithAttributes, kSecGuestAttributeAudit),
                STRINGS(SecCodeCopySigningInformation,
                    kSecCodeInfoCertificates,
                    kSecCodeInfoChangedFiles,
                    kSecCodeInfoCMS,
                    kSecCodeInfoTotalSignatures,
                    kSecCodeInfoChosenSignature,
                    kSecCodeInfoDesignatedRequirement,
                    kSecCodeInfoEntitlements,
                    kSecCodeInfoEntitlementsDict,
                    kSecCodeInfoFlags,
                    kSecCodeInfoFormat,
                    kSecCodeInfoDigestAlgorithm,
                    kSecCodeInfoDigestAlgorithms,
                    kSecCodeInfoPlatformIdentifier,
                    kSecCodeInfoIdentifier,
                    kSecCodeInfoImplicitDesignatedRequirement,
                    kSecCodeInfoDefaultDesignatedLightweightCodeRequirement,
                    kSecCodeInfoMainExecutable,
                    kSecCodeInfoPList,
                    kSecCodeInfoRequirements,
                    kSecCodeInfoRequirementData,
                    kSecCodeInfoSource,
                    kSecCodeInfoStatus,
                    kSecCodeInfoTeamIdentifier,
                    kSecCodeInfoTime,
                    kSecCodeInfoTimestamp,
                    kSecCodeInfoTrust,
                    kSecCodeInfoUnique,
                    kSecCodeInfoCdHashes,
                    kSecCodeInfoRuntimeVersion,
                    kSecCodeInfoStapledNotarizationTicket,
                    kSecCodeInfoSignerInfoSKID),
                GROUP(SecItem,
                    KEY(kSecClass, kSecClassInternetPassword, kSecClassGenericPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity),
                    KEY(kSecAttrAccessible,
                        kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                        kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                        kSecAttrAccessibleWhenUnlocked,
                        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                        kSecAttrAccessibleAfterFirstUnlock),
                    KEY(kSecAttrAccessGroup, kSecAttrAccessGroupToken),
                    KEY(kSecAttrSynchronizable, kSecAttrSynchronizableAny),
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
                        kSecAttrProtocolFTP,
                        kSecAttrProtocolFTPAccount,
                        kSecAttrProtocolHTTP,
                        kSecAttrProtocolIRC,
                        kSecAttrProtocolNNTP,
                        kSecAttrProtocolPOP3,
                        kSecAttrProtocolSMTP,
                        kSecAttrProtocolSOCKS,
                        kSecAttrProtocolIMAP,
                        kSecAttrProtocolLDAP,
                        kSecAttrProtocolAppleTalk,
                        kSecAttrProtocolAFP,
                        kSecAttrProtocolTelnet,
                        kSecAttrProtocolSSH,
                        kSecAttrProtocolFTPS,
                        kSecAttrProtocolHTTPS,
                        kSecAttrProtocolHTTPProxy,
                        kSecAttrProtocolHTTPSProxy,
                        kSecAttrProtocolFTPProxy,
                        kSecAttrProtocolSMB,
                        kSecAttrProtocolRTSP,
                        kSecAttrProtocolRTSPProxy,
                        kSecAttrProtocolDAAP,
                        kSecAttrProtocolEPPC,
                        kSecAttrProtocolIPP,
                        kSecAttrProtocolNNTPS,
                        kSecAttrProtocolLDAPS,
                        kSecAttrProtocolTelnetS,
                        kSecAttrProtocolIMAPS,
                        kSecAttrProtocolIRCS,
                        kSecAttrProtocolPOP3S),
                    KEY(kSecAttrAuthenticationType,
                        kSecAttrAuthenticationTypeNTLM,
                        kSecAttrAuthenticationTypeMSN,
                        kSecAttrAuthenticationTypeDPA,
                        kSecAttrAuthenticationTypeRPA,
                        kSecAttrAuthenticationTypeHTTPBasic,
                        kSecAttrAuthenticationTypeHTTPDigest,
                        kSecAttrAuthenticationTypeHTMLForm,
                        kSecAttrAuthenticationTypeDefault),
                    KEY(kSecAttrPort),
                    KEY(kSecAttrPath),
                    KEY(kSecAttrSubject),
                    KEY(kSecAttrIssuer),
                    KEY(kSecAttrSerialNumber),
                    KEY(kSecAttrSubjectKeyID),
                    KEY(kSecAttrPublicKeyHash),
                    KEY(kSecAttrCertificateType),
                    KEY(kSecAttrCertificateEncoding),
                    KEY(kSecAttrKeyClass, kSecAttrKeyClassPublic, kSecAttrKeyClassPrivate, kSecAttrKeyClassSymmetric),
                    KEY(kSecAttrApplicationLabel),
                    KEY(kSecAttrIsPermanent),
                    KEY(kSecAttrIsSensitive),
                    KEY(kSecAttrIsExtractable),
                    KEY(kSecAttrApplicationTag),
                    KEY(kSecAttrKeyType,
                        kSecAttrKeyTypeRSA,
                        kSecAttrKeyTypeDSA,
                        kSecAttrKeyTypeAES,
                        kSecAttrKeyTypeDES,
                        kSecAttrKeyType3DES,
                        kSecAttrKeyTypeRC4,
                        kSecAttrKeyTypeRC2,
                        kSecAttrKeyTypeCAST,
                        kSecAttrKeyTypeECSECPrimeRandom),
                    KEY(kSecAttrPRF, kSecAttrPRFHmacAlgSHA1, kSecAttrPRFHmacAlgSHA224, kSecAttrPRFHmacAlgSHA256, kSecAttrPRFHmacAlgSHA384, kSecAttrPRFHmacAlgSHA512),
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
                    KEY(kSecAttrTokenID, kSecAttrTokenIDSecureEnclave),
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
                    KEY(kSecMatchLimit, kSecMatchLimitOne, kSecMatchLimitAll),
                    KEY(kSecReturnData),
                    KEY(kSecReturnAttributes),
                    KEY(kSecReturnPersistentRef),
                    KEY(kSecValueData),
                    KEY(kSecValuePersistentRef),
                    KEY(kSecUseAuthenticationUI, kSecUseAuthenticationUISkip),
                    KEY(kSecUseDataProtectionKeychain))),
            FUNCTIONS(functions,
                CFRetain,
                CFRelease,
                CFGetTypeID,
                CFStringGetTypeID,
                CFNumberGetTypeID,
                CFBooleanGetTypeID,
                CFDateGetTypeID,
                CFDataGetTypeID,
                CFArrayGetTypeID,
                CFDictionaryGetTypeID,
                CFURLGetTypeID,
                CFStringCreateWithBytes,
                CFStringCreateExternalRepresentation,
                CFNumberCreate,
                CFNumberIsFloatType,
                CFNumberGetValue,
                CFBooleanGetValue,
                CFDateCreate,
                CFDateGetAbsoluteTime,
                CFDataCreate,
                CFDataGetBytePtr,
                CFDataGetLength,
                CFArrayCreate,
                CFArrayGetCount,
                CFArrayGetValueAtIndex,
                CFDictionaryCreate,
                CFDictionaryGetCount,
                CFDictionaryGetKeysAndValues,
                CFPropertyListCreateWithData,
                CFPropertyListCreateData,
                CFErrorCopyDescription,
                CFPreferencesCopyAppValue,
                CFPreferencesSetAppValue,
                CFPreferencesAppSynchronize,
                CFURLCreateFromFileSystemRepresentation,
                CFURLCopyAbsoluteURL,
                CFURLGetString,
                CFURLCopyFileSystemPath,
                CFBundleCreate,
                CFBundleGetInfoDictionary,
                CFBundleCopyExecutableURL,
                CGColorSpaceCreateWithName,
                CGColorSpaceGetNumberOfComponents,
                CGDataProviderCreateWithCFData,
                CGImageCreate,
                darwin_vision_document_recognize,
                darwin_vision_text_recognize,
                darwin_vision_document_start,
                darwin_vision_text_start,
                darwin_vision_request_copy_result,
                darwin_vision_request_close,
                darwin_low_power_mode_read,
                darwin_low_power_mode_observe,
                darwin_low_power_mode_stop,
                darwin_cf_number_create_uint64,
                darwin_cf_number_read_integer,
                darwin_unified_log_open,
                darwin_unified_log_is_enabled,
                darwin_unified_log_write,
                darwin_unified_log_close,
                SecCopyErrorMessageString,
                SecCertificateGetTypeID,
                SecCertificateCopyData,
                SecRequirementGetTypeID,
                SecRequirementCreateWithStringAndErrors,
                SecRequirementCopyString,
                SecTrustGetTypeID,
                SecTrustCopyCertificateChain,
                SecStaticCodeCreateWithPath,
                SecCodeCopyGuestWithAttributes,
                SecCodeCopySigningInformation,
                SecCodeCheckValidityWithErrors,
                SecStaticCodeCheckValidityWithErrors,
                SecItemCopyMatching,
                SecItemAdd,
                SecItemUpdate,
                SecItemDelete,
                IOPSCopyPowerSourcesInfo,
                IOPSCopyPowerSourcesList,
                IOPSGetPowerSourceDescription,
                IOPSGetProvidingPowerSourceType,
                IOPSGetTimeRemainingEstimate,
                IOPSGetBatteryWarningLevel,
                IOPSCopyExternalPowerAdapterDetails,
                IOCopySystemLoadAdvisoryDetailed,
                launch_activate_socket,
                free,
                strdup,
                dup,
                notify_post,
                notify_register_check,
                notify_register_file_descriptor,
                notify_check,
                notify_get_state,
                notify_set_state,
                notify_cancel,
                dispatch_get_global_queue,
                dispatch_source_create,
                dispatch_set_context,
                dispatch_set_finalizer_f,
                dispatch_source_set_event_handler_f,
                dispatch_activate,
                dispatch_source_cancel,
                dispatch_release,
                sysctl,
                sysctlbyname,
                __error,
                strerror,
                mach_host_self,
                mach_port_deallocate,
                mach_timebase_info,
                host_statistics64,
                task_name_for_pid,
                task_info,
                mach_error_string,
                macho_arch_name_for_cpu_type,
                proc_listallpids,
                proc_pidinfo,
                proc_pidpath,
                proc_pid_rusage)),
        "// --- [EXPORTS] ");
}
