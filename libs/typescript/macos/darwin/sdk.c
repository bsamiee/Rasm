#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFPropertyList.h>
#include <CoreFoundation/CFString.h>
#include <CoreFoundation/CFURL.h>
#include <mach/host_info.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <os/log.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/proc_info.h>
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
} field;

#define MEMBER(record, member) ((struct record*)nullptr)->member
#define FFI_TYPE(value) \
    _Generic((value), \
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
#define BYTES(record, member) {.name = #member, .offset = offsetof(struct record, member), .size = sizeof(MEMBER(record, member)), .type = nullptr}
#define NUMBER(record, member) {.name = #member, .offset = offsetof(struct record, member), .size = sizeof(MEMBER(record, member)), .type = FFI_TYPE(MEMBER(record, member))}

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
};

static const constant constants[] = {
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
    CONSTANT(PROC_PIDLISTFDS),
    CONSTANT(PROC_PIDTASKINFO),
    CONSTANT(kCFStringEncodingUTF8),
    CONSTANT(kCFStringEncodingUTF16LE),
    CONSTANT(kCFCompareGreaterThan),
    CONSTANT(kCFNumberSInt64Type),
    CONSTANT(kCFNumberFloat64Type),
    CONSTANT(kCFURLPOSIXPathStyle),
    CONSTANT(kCFPropertyListImmutable),
    CONSTANT(OS_LOG_TYPE_INFO),
    CONSTANT(OS_LOG_TYPE_DEBUG),
    CONSTANT(OS_LOG_TYPE_ERROR),
    CONSTANT(OS_LOG_TYPE_FAULT),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

int main(void) {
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
            printf("%s\"%s\":{\"offset\":%zu,\"size\":%zu", at == 0 ? "" : ",", entry.name, entry.offset, entry.size);
            if (entry.type != nullptr) {
                printf(",\"type\":\"%s\"", entry.type);
            }
            printf("}");
        }
        printf("}}");
    }
    printf("},\"constants\":{");
    for (size_t index = 0; index < sizeof constants / sizeof *constants; ++index) {
        printf("%s\"%s\":%jd", index == 0 ? "" : ",", constants[index].name, constants[index].value);
    }
    printf("},\"os_log\":{\"segment\":\"%.*s\",\"section\":\"%.*s\",\"format\":\"%s\",\"argument\":%td,\"buffer\":[",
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
