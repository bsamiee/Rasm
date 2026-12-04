#include <mach/host_info.h>
#include <mach/vm_statistics.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <net/if_var.h>
#include <sys/proc_info.h>

#include <cstddef>

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(sizeof(ifmibdata) == 180U);
static_assert(offsetof(ifmibdata, ifmd_flags) == 20U);
static_assert((IFF_UP | IFF_RUNNING) == 0x41);
static_assert(offsetof(ifmibdata, ifmd_snd_drops) == 32U);
static_assert(offsetof(ifmibdata, ifmd_data) + offsetof(if_data64, ifi_ipackets) == 76U);
static_assert(offsetof(ifmibdata, ifmd_data) + offsetof(if_data64, ifi_ierrors) == 84U);
static_assert(offsetof(ifmibdata, ifmd_data) + offsetof(if_data64, ifi_opackets) == 92U);
static_assert(offsetof(ifmibdata, ifmd_data) + offsetof(if_data64, ifi_oerrors) == 100U);
static_assert(offsetof(ifmibdata, ifmd_data) + offsetof(if_data64, ifi_ibytes) == 116U);
static_assert(offsetof(ifmibdata, ifmd_data) + offsetof(if_data64, ifi_obytes) == 124U);
static_assert(offsetof(ifmibdata, ifmd_data) + offsetof(if_data64, ifi_iqdrops) == 148U);

static_assert(HOST_VM_INFO64 == 4);
static_assert(sizeof(vm_statistics64_data_t) == 416U);
static_assert(offsetof(vm_statistics64_data_t, wire_count) == 12U);
static_assert(offsetof(vm_statistics64_data_t, pageins) == 32U);
static_assert(offsetof(vm_statistics64_data_t, pageouts) == 40U);
static_assert(offsetof(vm_statistics64_data_t, faults) == 48U);
static_assert(offsetof(vm_statistics64_data_t, purgeable_count) == 88U);
static_assert(offsetof(vm_statistics64_data_t, swapins) == 112U);
static_assert(offsetof(vm_statistics64_data_t, swapouts) == 120U);
static_assert(offsetof(vm_statistics64_data_t, compressor_page_count) == 128U);
static_assert(offsetof(vm_statistics64_data_t, internal_page_count) == 140U);

static_assert(PROC_PIDLISTFDS == 1);
static_assert(sizeof(proc_fdinfo) == 8U);
static_assert(PROC_PIDTASKINFO == 4);
static_assert(sizeof(proc_taskinfo) == 96U);
static_assert(offsetof(proc_taskinfo, pti_virtual_size) == 0U);
static_assert(offsetof(proc_taskinfo, pti_csw) == 80U);
static_assert(offsetof(proc_taskinfo, pti_threadnum) == 84U);
