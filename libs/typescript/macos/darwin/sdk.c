#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFPropertyList.h>
#include <CoreFoundation/CFString.h>
#include <CoreFoundation/CFURL.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <Kernel/kern/cs_blobs.h>
#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <libkern/OSThermalNotification.h>
#include <libproc.h>
#include <mach/host_info.h>
#include <mach/task_info.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <notify.h>
#include <os/log.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/sysctl.h>

// --- [CONSTANTS] -----------------------------------------------------------------------

#define FORMAT "%{public}s"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct {
    const char* name;
    size_t offset;
    size_t size;
    const char* type;
    const char* unit;
} field;

#define MEMBER(record, member) ((struct record*)nullptr)->member
#define FFI_TYPE(value) \
    _Generic((value), \
        char: "i8", \
        signed char: "i8", \
        unsigned char: "u8", \
        short: "i16", \
        unsigned short: "u16", \
        int: "i32", \
        unsigned int: "u32", \
        long: "i64", \
        unsigned long: "u64", \
        long long: "i64", \
        unsigned long long: "u64", \
        float: "f32", \
        double: "f64")
#define BYTES(record, member) {.name = #member, .offset = offsetof(struct record, member), .size = sizeof(MEMBER(record, member))}
#define NUMBER(record, member) {.name = #member, .offset = offsetof(struct record, member), .type = FFI_TYPE(MEMBER(record, member))}
#define MEASURE(record, member, measure) {.name = #member, .offset = offsetof(struct record, member), .type = FFI_TYPE(MEMBER(record, member)), .unit = measure}

typedef struct {
    const char* name;
    size_t size;
    size_t count;
    const field* fields;
} layout;

#define LAYOUT(record, ...) \
    { \
        .name = #record, .size = sizeof(struct record), .count = sizeof((const field[]){__VA_ARGS__}) / sizeof(field), .fields = (const field[]) { __VA_ARGS__ } \
    }
#define SIZE(record) {.name = #record, .size = sizeof(struct record), .count = 0, .fields = nullptr}

typedef struct {
    const char* name;
    intmax_t value;
} constant;

#define CONSTANT(symbol) {.name = #symbol, .value = symbol}

typedef struct {
    const char* name;
    size_t count;
    const constant* members;
} enumeration;

#define ENUMERATION(type, ...) \
    { \
        .name = #type, .count = sizeof((const constant[]){__VA_ARGS__}) / sizeof(constant), .members = (const constant[]) { __VA_ARGS__ } \
    }

typedef struct text {
    const char* name;
    const char* literal;
    CFStringRef string;
    const struct text* values;
} text;

#define SPELLING(symbol) .literal = _Generic((symbol), CFStringRef: nullptr, default: (symbol)), .string = _Generic((symbol), CFStringRef: (symbol), default: nullptr)
#define TEXT(symbol) {.name = #symbol, SPELLING(symbol)}
#define TEXTS(group, ...) \
    { \
        .name = #group, .values = (const text[]) { \
            __VA_ARGS__, {} \
        } \
    }
#define KEY(symbol, ...) \
    { \
        .name = #symbol, .values = (const text[]) { \
            {.name = "key", SPELLING(symbol)}, {.name = "values", .values = (const text[]){__VA_ARGS__ __VA_OPT__(, ){}}}, {} \
        } \
    }

// --- [TABLES] --------------------------------------------------------------------------

static const layout layouts[] = {
    LAYOUT(ifmibdata,
           BYTES(ifmibdata, ifmd_name),
           NUMBER(ifmibdata, ifmd_flags),
           NUMBER(ifmibdata, ifmd_snd_drops),
           NUMBER(ifmibdata, ifmd_data.ifi_ipackets),
           NUMBER(ifmibdata, ifmd_data.ifi_ierrors),
           NUMBER(ifmibdata, ifmd_data.ifi_opackets),
           NUMBER(ifmibdata, ifmd_data.ifi_oerrors),
           NUMBER(ifmibdata, ifmd_data.ifi_ibytes),
           NUMBER(ifmibdata, ifmd_data.ifi_obytes),
           NUMBER(ifmibdata, ifmd_data.ifi_iqdrops)),
    LAYOUT(vm_statistics64,
           NUMBER(vm_statistics64, wire_count),
           NUMBER(vm_statistics64, pageins),
           NUMBER(vm_statistics64, pageouts),
           NUMBER(vm_statistics64, faults),
           NUMBER(vm_statistics64, purgeable_count),
           NUMBER(vm_statistics64, swapins),
           NUMBER(vm_statistics64, swapouts),
           NUMBER(vm_statistics64, compressor_page_count),
           NUMBER(vm_statistics64, internal_page_count)),
    LAYOUT(proc_taskinfo, NUMBER(proc_taskinfo, pti_virtual_size), NUMBER(proc_taskinfo, pti_csw), NUMBER(proc_taskinfo, pti_threadnum)),
    SIZE(proc_fdinfo),
    LAYOUT(kinfo_proc,
           NUMBER(kinfo_proc, kp_proc.p_pid),
           NUMBER(kinfo_proc, kp_proc.p_stat),
           BYTES(kinfo_proc, kp_proc.p_comm),
           NUMBER(kinfo_proc, kp_proc.p_starttime.tv_sec),
           NUMBER(kinfo_proc, kp_proc.p_starttime.tv_usec),
           NUMBER(kinfo_proc, kp_eproc.e_ppid),
           NUMBER(kinfo_proc, kp_eproc.e_pgid),
           NUMBER(kinfo_proc, kp_eproc.e_ucred.cr_uid),
           NUMBER(kinfo_proc, kp_eproc.e_pcred.p_ruid),
           NUMBER(kinfo_proc, kp_eproc.e_pcred.p_rgid)),
    LAYOUT(proc_vnodepathinfo, BYTES(proc_vnodepathinfo, pvi_cdir.vip_path)),
    LAYOUT(proc_archinfo, NUMBER(proc_archinfo, p_cputype), NUMBER(proc_archinfo, p_cpusubtype)),
    LAYOUT(rusage_info_v6,
           MEASURE(rusage_info_v6, ri_user_time, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_system_time, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_user_ptime, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_system_ptime, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_child_user_time, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_child_system_time, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_runnable_time, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_page_wait_time_mach, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_cpu_time_qos_default, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_cpu_time_qos_maintenance, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_cpu_time_qos_background, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_cpu_time_qos_utility, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_cpu_time_qos_legacy, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_cpu_time_qos_user_initiated, "mach_absolute_time"),
           MEASURE(rusage_info_v6, ri_cpu_time_qos_user_interactive, "mach_absolute_time"),
           NUMBER(rusage_info_v6, ri_pkg_idle_wkups),
           NUMBER(rusage_info_v6, ri_interrupt_wkups),
           NUMBER(rusage_info_v6, ri_pageins),
           NUMBER(rusage_info_v6, ri_page_cache_hits),
           MEASURE(rusage_info_v6, ri_wired_size, "bytes"),
           MEASURE(rusage_info_v6, ri_resident_size, "bytes"),
           MEASURE(rusage_info_v6, ri_phys_footprint, "bytes"),
           MEASURE(rusage_info_v6, ri_lifetime_max_phys_footprint, "bytes"),
           MEASURE(rusage_info_v6, ri_interval_max_phys_footprint, "bytes"),
           MEASURE(rusage_info_v6, ri_neural_footprint, "bytes"),
           MEASURE(rusage_info_v6, ri_lifetime_max_neural_footprint, "bytes"),
           MEASURE(rusage_info_v6, ri_diskio_bytesread, "bytes"),
           MEASURE(rusage_info_v6, ri_diskio_byteswritten, "bytes"),
           MEASURE(rusage_info_v6, ri_logical_writes, "bytes"),
           NUMBER(rusage_info_v6, ri_instructions),
           NUMBER(rusage_info_v6, ri_cycles),
           NUMBER(rusage_info_v6, ri_pinstructions),
           NUMBER(rusage_info_v6, ri_pcycles),
           NUMBER(rusage_info_v6, ri_energy_nj),
           NUMBER(rusage_info_v6, ri_penergy_nj)),
};

static const constant constants[] = {
    CONSTANT(CTL_KERN),
    CONSTANT(KERN_ARGMAX),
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
    CONSTANT(errSecCSReqFailed),
    CONSTANT(kCFStringEncodingUTF8),
    CONSTANT(kCFStringEncodingUTF16LE),
    CONSTANT(kCFCompareGreaterThan),
    CONSTANT(kCFNumberSInt64Type),
    CONSTANT(kCFNumberFloat64Type),
    CONSTANT(kCFURLPOSIXPathStyle),
    CONSTANT(kCFPropertyListImmutable),
    CONSTANT(kIOPSTimeRemainingUnknown),
    CONSTANT(kIOPSTimeRemainingUnlimited),
    CONSTANT(OS_LOG_TYPE_INFO),
    CONSTANT(OS_LOG_TYPE_DEBUG),
    CONSTANT(OS_LOG_TYPE_ERROR),
    CONSTANT(OS_LOG_TYPE_FAULT),
};

static const enumeration enumerations[] = {
    ENUMERATION(p_stat, CONSTANT(SIDL), CONSTANT(SRUN), CONSTANT(SSLEEP), CONSTANT(SSTOP), CONSTANT(SZOMB)),
    ENUMERATION(notify_status,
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
    ENUMERATION(dispatch_source_memorypressure_flags_t, CONSTANT(DISPATCH_MEMORYPRESSURE_NORMAL), CONSTANT(DISPATCH_MEMORYPRESSURE_WARN), CONSTANT(DISPATCH_MEMORYPRESSURE_CRITICAL)),
    ENUMERATION(OSThermalPressureLevel,
                CONSTANT(kOSThermalPressureLevelNominal),
                CONSTANT(kOSThermalPressureLevelModerate),
                CONSTANT(kOSThermalPressureLevelHeavy),
                CONSTANT(kOSThermalPressureLevelTrapping),
                CONSTANT(kOSThermalPressureLevelSleeping)),
    ENUMERATION(IOSystemLoadAdvisoryLevel, CONSTANT(kIOSystemLoadAdvisoryLevelBad), CONSTANT(kIOSystemLoadAdvisoryLevelOK), CONSTANT(kIOSystemLoadAdvisoryLevelGreat)),
    ENUMERATION(IOPSLowBatteryWarningLevel, CONSTANT(kIOPSLowBatteryWarningNone), CONSTANT(kIOPSLowBatteryWarningEarly), CONSTANT(kIOPSLowBatteryWarningFinal)),
    ENUMERATION(CFPropertyListFormat, CONSTANT(kCFPropertyListOpenStepFormat), CONSTANT(kCFPropertyListXMLFormat_v1_0), CONSTANT(kCFPropertyListBinaryFormat_v1_0)),
    ENUMERATION(SecCSFlags,
                CONSTANT(kSecCSConsiderExpiration),
                CONSTANT(kSecCSEnforceRevocationChecks),
                CONSTANT(kSecCSNoNetworkAccess),
                CONSTANT(kSecCSCheckTrustedAnchors),
                CONSTANT(kSecCSApplyEmbeddedPolicy),
                CONSTANT(kSecCSStripDisallowedXattrs),
                CONSTANT(kSecCSMatchGuestRequirementInKernel),
                CONSTANT(kSecCSUseClassicalSignature),
                CONSTANT(kSecCSUsePostQuantumSignature)),
    ENUMERATION(SecCodeCopySigningInformation,
                CONSTANT(kSecCSInternalInformation),
                CONSTANT(kSecCSSigningInformation),
                CONSTANT(kSecCSRequirementInformation),
                CONSTANT(kSecCSDynamicInformation),
                CONSTANT(kSecCSContentInformation),
                CONSTANT(kSecCSSkipResourceDirectory),
                CONSTANT(kSecCSCalculateCMSDigest)),
    ENUMERATION(SecStaticCodeCheckValidity,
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
    ENUMERATION(SecCodeSignatureFlags,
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
    ENUMERATION(kSecCodeInfoStatus,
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
    ENUMERATION(SecCSDigestAlgorithm,
                CONSTANT(kSecCodeSignatureNoHash),
                CONSTANT(kSecCodeSignatureHashSHA1),
                CONSTANT(kSecCodeSignatureHashSHA256),
                CONSTANT(kSecCodeSignatureHashSHA256Truncated),
                CONSTANT(kSecCodeSignatureHashSHA384),
                CONSTANT(kSecCodeSignatureHashSHA512)),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static void print_text(const char* const separator, const text entry) {
    printf("%s\"%s\":", separator, entry.name);
    if (entry.values != nullptr) {
        printf("{");
        for (const text* value = entry.values; value->name != nullptr; ++value) {
            print_text(value == entry.values ? "" : ",", *value);
        }
        printf("}");
        return;
    }
    if (entry.string == nullptr) {
        printf("\"%s\"", entry.literal);
        return;
    }
    const CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(entry.string), kCFStringEncodingUTF8) + 1;
    char spelling[size];
    if (!CFStringGetCString(entry.string, spelling, size, kCFStringEncodingUTF8)) {
        __builtin_verbose_trap("sdk", "CFStringGetCString holds no UTF-8 spelling of a key");
    }
    printf("\"%s\"", spelling);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

int main(void) {
    const text strings =
        TEXTS(strings,
              TEXTS(notify,
                    TEXT(kIOPSNotifyLowBattery),
                    TEXT(kIOPSNotifyTimeRemaining),
                    TEXT(kIOPSNotifyPowerSource),
                    TEXT(kIOPSNotifyAttach),
                    TEXT(kIOPSNotifyAnyPowerSource),
                    TEXT(kIOSystemLoadAdvisoryNotifyName),
                    TEXT(kOSThermalNotificationPressureLevelName)),
              TEXTS(IOPSGetProvidingPowerSourceType, TEXT(kIOPMACPowerKey), TEXT(kIOPMBatteryPowerKey), TEXT(kIOPMUPSPowerKey)),
              TEXTS(IOPSGetPowerSourceDescription,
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
              TEXTS(IOPSCopyExternalPowerAdapterDetails,
                    TEXT(kIOPSPowerAdapterIDKey),
                    TEXT(kIOPSPowerAdapterWattsKey),
                    TEXT(kIOPSPowerAdapterRevisionKey),
                    TEXT(kIOPSPowerAdapterSerialNumberKey),
                    TEXT(kIOPSPowerAdapterFamilyKey),
                    TEXT(kIOPSPowerAdapterCurrentKey),
                    TEXT(kIOPSPowerAdapterSourceKey)),
              TEXTS(SecCodeCopyGuestWithAttributes, TEXT(kSecGuestAttributeAudit)),
              TEXTS(SecCodeCopySigningInformation,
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
              TEXTS(SecItem,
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
    const char* const argument = FORMAT;
    uint8_t buffer[__builtin_os_log_format_buffer_size(FORMAT, argument)];
    __builtin_os_log_format(buffer, FORMAT, argument);
    uint8_t* const slot = memmem(buffer, sizeof buffer, &argument, sizeof argument);
    if (slot == nullptr) {
        __builtin_verbose_trap("sdk", "__builtin_os_log_format holds no argument pointer");
    }
    memset(slot, 0, sizeof argument);
    const char location[] = OS_LOG_STRING_SECTION;
    const size_t segment_length = strcspn(location, ",");
    const char* const section = location + segment_length + 1;
    printf("{\"structs\":{");
    for (size_t index = 0; index < sizeof layouts / sizeof *layouts; ++index) {
        printf("%s\"%s\":{\"size\":%zu,\"fields\":{", index == 0 ? "" : ",", layouts[index].name, layouts[index].size);
        for (size_t at = 0; at < layouts[index].count; ++at) {
            const field entry = layouts[index].fields[at];
            printf("%s\"%s\":{\"offset\":%zu", at == 0 ? "" : ",", entry.name, entry.offset);
            if (entry.type == nullptr) {
                printf(",\"size\":%zu}", entry.size);
            } else {
                printf(",\"type\":\"%s\"}", entry.type);
            }
        }
        printf("},\"units\":{");
        bool listed = false;
        for (size_t at = 0; at < layouts[index].count; ++at) {
            const char* const unit = layouts[index].fields[at].unit;
            bool earlier = false;
            for (size_t before = 0; unit != nullptr && before < at; ++before) {
                earlier = earlier || (layouts[index].fields[before].unit != nullptr && strcmp(layouts[index].fields[before].unit, unit) == 0);
            }
            if (unit == nullptr || earlier) {
                continue;
            }
            printf("%s\"%s\":{", listed ? "," : "", unit);
            listed = true;
            bool named = false;
            for (size_t member = at; member < layouts[index].count; ++member) {
                if (layouts[index].fields[member].unit != nullptr && strcmp(layouts[index].fields[member].unit, unit) == 0) {
                    printf("%s\"%s\":null", named ? "," : "", layouts[index].fields[member].name);
                    named = true;
                }
            }
            printf("}");
        }
        printf("}}");
    }
    printf("},\"constants\":{");
    for (size_t index = 0; index < sizeof constants / sizeof *constants; ++index) {
        printf("%s\"%s\":%jd", index == 0 ? "" : ",", constants[index].name, constants[index].value);
    }
    printf("},\"enumerations\":{");
    for (size_t index = 0; index < sizeof enumerations / sizeof *enumerations; ++index) {
        printf("%s\"%s\":{", index == 0 ? "" : ",", enumerations[index].name);
        for (size_t at = 0; at < enumerations[index].count; ++at) {
            printf("%s\"%s\":%jd", at == 0 ? "" : ",", enumerations[index].members[at].name, enumerations[index].members[at].value);
        }
        printf("}");
    }
    printf("},");
    print_text("", strings);
    printf(",\"os_log\":{\"segment\":\"%.*s\",\"section\":\"%.*s\",\"format\":\"%s\",\"argument\":%td,\"buffer\":[",
           (int)segment_length,
           location,
           (int)strcspn(section, ","),
           section,
           FORMAT,
           slot - buffer);
    for (size_t at = 0; at < sizeof buffer; ++at) {
        printf("%s%hhu", at == 0 ? "" : ",", buffer[at]);
    }
    printf("]}}\n");
}
