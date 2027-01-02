#pragma once

#include <limits.h>
#include <stddef.h>
#include <stdint.h>

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFAvailability.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFString.h>
#include <CoreFoundation/CFUUID.h>
#include <CoreGraphics/CGAffineTransform.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#include <CoreGraphics/CGImage.h>
#include <CoreGraphics/CGWindow.h>
#include <IOKit/hidsystem/IOLLEvent.h>
#include <MacTypes.h>
#include <os/base.h>
#include <os/overflow.h>
#include <ptrcheck.h>
#include <sys/types.h>

#ifdef __OBJC__
#import <Foundation/NSArray.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

// --- [WINDOWS]

#define kCGSIgnoreForScreencaptureWindowSelection CFSTR("IgnoreForScreencaptureWindowSelection")

// --- [MISSION_CONTROL]

#define DOCK_BUNDLE_IDENTIFIER CFSTR("com.apple.dock")
#define WINDOW_MANAGER_BUNDLE_IDENTIFIER CFSTR("com.apple.WindowManager")
#define EXPOSE_SHIELD_WINDOW_TITLE CFSTR("ExposeShieldWindow")
#define MISSION_CONTROL_WINDOW_TITLE CFSTR("Mission Control")

// --- [MANAGED_DISPLAYS]

#define kCGSPackagesMainDisplayIdentifier CFSTR("Main")
#define kCGSManagedDisplayIdentifierKey CFSTR("Display Identifier")
#define kCGSManagedDisplayCurrentSpaceKey CFSTR("Current Space")
#define kCGSManagedDisplaySpacesKey CFSTR("Spaces")
#define kCGSSpaceID64Key CFSTR("id64")
#define kCGSSpaceManagedSpaceIDKey CFSTR("ManagedSpaceID")
#define kCGSSpaceTypeKey CFSTR("type")

// --- [TYPES] ---------------------------------------------------------------------------

// --- [IDENTIFIERS]

typedef int32_t sls_connection_id CF_TYPED_EXTENSIBLE_ENUM CF_SWIFT_NAME(SLSConnectionID);
typedef uint32_t cgs_symbolic_hot_key CF_TYPED_EXTENSIBLE_ENUM CF_SWIFT_NAME(CGSSymbolicHotKey);

static const cgs_symbolic_hot_key cgs_symbolic_hot_key_move_space_left CF_SWIFT_NAME(moveSpaceLeft) = 79;
static const cgs_symbolic_hot_key cgs_symbolic_hot_key_move_space_right CF_SWIFT_NAME(moveSpaceRight) = 81;
static const cgs_symbolic_hot_key cgs_symbolic_hot_key_first_desktop CF_SWIFT_NAME(firstDesktop) = 118;
static const cgs_symbolic_hot_key cgs_symbolic_hot_key_last_desktop CF_SWIFT_NAME(lastDesktop) = 133;

typedef uint32_t cgs_space_type CF_TYPED_EXTENSIBLE_ENUM CF_SWIFT_NAME(CGSSpaceType);

static const cgs_space_type cgs_space_type_user CF_SWIFT_NAME(user) = 0;
static const cgs_space_type cgs_space_type_fullscreen CF_SWIFT_NAME(fullscreen) = 1;
static const cgs_space_type cgs_space_type_system CF_SWIFT_NAME(system) = 2;
static const cgs_space_type cgs_space_type_unmanaged CF_SWIFT_NAME(unmanaged) = 3;
static const cgs_space_type cgs_space_type_tiled CF_SWIFT_NAME(tiled) = 4;

typedef uint32_t cgs_managed_space_type CF_TYPED_EXTENSIBLE_ENUM CF_SWIFT_NAME(CGSManagedSpaceType);

static const cgs_managed_space_type cgs_managed_space_type_user CF_SWIFT_NAME(user) = 0;
static const cgs_managed_space_type cgs_managed_space_type_fullscreen CF_SWIFT_NAME(fullscreen) = 4;

// --- [OBJECTS]

#ifdef __swift__
typedef struct CF_BRIDGED_TYPE(id) CGImage* CGImageRef;
#endif

typedef const struct CF_BRIDGED_TYPE(id) sls_transaction* sls_transaction_ref CF_SWIFT_NAME(SLSTransaction);
typedef const struct CF_BRIDGED_TYPE(id) cgs_region* cgs_region_ref CF_SWIFT_NAME(CGSRegion);
typedef const struct CF_BRIDGED_TYPE(id) sls_window_query_result* sls_window_query_result_ref CF_SWIFT_NAME(SLSWindowQueryResult);
typedef const struct CF_BRIDGED_TYPE(id) sls_window_iterator* sls_window_iterator_ref CF_SWIFT_NAME(SLSWindowIterator);
typedef const struct CF_BRIDGED_TYPE(id) sls_managed_display_iterator* sls_managed_display_iterator_ref CF_SWIFT_NAME(SLSManagedDisplayIterator);
typedef const struct CF_BRIDGED_TYPE(id) sls_space_iterator* sls_space_iterator_ref CF_SWIFT_NAME(SLSSpaceIterator);

// --- [NOTIFICATIONS]

typedef CF_ENUM(uint32_t, sls_notification) {
    sls_notification_application_unresponsive OS_SWIFT_NAME(applicationUnresponsive) = 750,
    sls_notification_application_responsive OS_SWIFT_NAME(applicationResponsive) = 751,
    sls_notification_secure_input_enabled OS_SWIFT_NAME(secureInputEnabled) = 752,
    sls_notification_secure_input_disabled OS_SWIFT_NAME(secureInputDisabled) = 753,
    sls_notification_window_destroyed OS_SWIFT_NAME(windowDestroyed) = 804,
    sls_notification_window_moved OS_SWIFT_NAME(windowMoved) = 806,
    sls_notification_window_resized OS_SWIFT_NAME(windowResized) = 807,
    sls_notification_window_reordered OS_SWIFT_NAME(windowReordered) = 808,
    sls_notification_window_created OS_SWIFT_NAME(windowCreated) = 811,
    sls_notification_window_shown OS_SWIFT_NAME(windowShown) = 815,
    sls_notification_window_hidden OS_SWIFT_NAME(windowHidden) = 816,
    sls_notification_window_title_changed OS_SWIFT_NAME(windowTitleChanged) = 1322,
    sls_notification_window_added_to_space OS_SWIFT_NAME(windowAddedToSpace) = 1325,
    sls_notification_window_removed_from_space OS_SWIFT_NAME(windowRemovedFromSpace) = 1326,
    sls_notification_mission_control_state_changed OS_SWIFT_NAME(missionControlStateChanged) = 1327,
    sls_notification_active_space_changed OS_SWIFT_NAME(activeSpaceChanged) = 1401,
    sls_notification_frontmost_application_changed OS_SWIFT_NAME(frontmostApplicationChanged) = 1508
} CF_SWIFT_NAME(WindowServerNotification);

typedef void (*sls_connection_notify_proc)(sls_notification notification, const void* _Nullable CF_NOESCAPE data, size_t length, void* _Nullable context, sls_connection_id connection);

struct sls_window_notification {
    CGWindowID window;
};

struct sls_membership_notification {
    uint64_t space;
    CGWindowID window;
};

struct sls_process_notification {
    uint32_t prefix[3];
    pid_t process;
};

enum : intptr_t {
    sls_window_offset OS_SWIFT_NAME(windowNotificationWindowOffset) = offsetof(struct sls_window_notification, window),
    sls_membership_space_offset OS_SWIFT_NAME(membershipNotificationSpaceOffset) = offsetof(struct sls_membership_notification, space),
    sls_membership_window_offset OS_SWIFT_NAME(membershipNotificationWindowOffset) = offsetof(struct sls_membership_notification, window),
    sls_process_offset OS_SWIFT_NAME(processNotificationPIDOffset) = offsetof(struct sls_process_notification, process)
};

// --- [OPTIONS]

typedef CF_OPTIONS(uint64_t, sls_window_tag_flags) {
    sls_window_tag_flags_document OS_SWIFT_NAME(document) = 1ULL << 0U,
    sls_window_tag_flags_floating OS_SWIFT_NAME(floating) = 1ULL << 1U,
    sls_window_tag_flags_no_dock_badge OS_SWIFT_NAME(noDockBadge) = 1ULL << 2U,
    sls_window_tag_flags_disable_shadow OS_SWIFT_NAME(disableShadow) = 1ULL << 3U,
    sls_window_tag_flags_attached OS_SWIFT_NAME(attached) = 1ULL << 7U,
    sls_window_tag_flags_ignore_events OS_SWIFT_NAME(ignoreEvents) = 1ULL << 9U,
    sls_window_tag_flags_sticky OS_SWIFT_NAME(sticky) = 1ULL << 11U,
    sls_window_tag_flags_hide_on_deactivate OS_SWIFT_NAME(hideOnDeactivate) = 1ULL << 14U,
    sls_window_tag_flags_avoids_activation OS_SWIFT_NAME(avoidsActivation) = 1ULL << 15U,
    sls_window_tag_flags_prevents_activation OS_SWIFT_NAME(preventsActivation) = 1ULL << 16U,
    sls_window_tag_flags_ignores_cycle OS_SWIFT_NAME(ignoresCycle) = 1ULL << 18U,
    sls_window_tag_flags_ignore_as_front OS_SWIFT_NAME(ignoreAsFront) = 1ULL << 21U,
    sls_window_tag_flags_permitted_before_login OS_SWIFT_NAME(permittedBeforeLogin) = 1ULL << 30U,
    sls_window_tag_flags_modal OS_SWIFT_NAME(modal) = 1ULL << 31U,
    sls_window_tag_flags_avoids_capture OS_SWIFT_NAME(avoidsCapture) = 1ULL << 37U,
    sls_window_tag_flags_ignore_for_expose OS_SWIFT_NAME(ignoreForExpose) = 1ULL << 38U,
    sls_window_tag_flags_hidden OS_SWIFT_NAME(hidden) = 1ULL << 39U,
    sls_window_tag_flags_include_in_cycle OS_SWIFT_NAME(includeInCycle) = 1ULL << 40U,
    sls_window_tag_flags_fullscreen OS_SWIFT_NAME(fullscreen) = 1ULL << 42U,
    sls_window_tag_flags_super_sticky OS_SWIFT_NAME(superSticky) = 1ULL << 44U,
    sls_window_tag_flags_attaches_to_menu_bar OS_SWIFT_NAME(attachesToMenuBar) = 1ULL << 46U,
    sls_window_tag_flags_never_sticky OS_SWIFT_NAME(neverSticky) = 1ULL << 48U,
    sls_window_tag_flags_desktop_picture OS_SWIFT_NAME(desktopPicture) = 1ULL << 49U,
    sls_window_tag_flags_never_flatten_during_swipes OS_SWIFT_NAME(neverFlattenDuringSwipes) = 1ULL << 55U,
    sls_window_tag_flags_fullscreen_capable OS_SWIFT_NAME(fullscreenCapable) = 1ULL << 56U,
    sls_window_tag_flags_fullscreen_tile_capable OS_SWIFT_NAME(fullscreenTileCapable) = 1ULL << 57U,
    sls_window_tag_flags_minimized OS_SWIFT_NAME(minimized) = 1ULL << 60U
} CF_SWIFT_NAME(WindowTags);

typedef CF_OPTIONS(uint64_t, sls_window_attributes) { sls_window_attributes_ordered_in OS_SWIFT_NAME(orderedIn) = 1ULL << 1U } CF_SWIFT_NAME(SLSWindowAttributes);
typedef CF_OPTIONS(uint64_t, sls_space_attributes) { sls_space_attributes_ordered_in OS_SWIFT_NAME(orderedIn) = 1ULL } CF_SWIFT_NAME(SLSSpaceAttributes);

typedef CF_OPTIONS(uint64_t, sls_window_query_flags) {
    sls_window_query_flags_title OS_SWIFT_NAME(title) = 1ULL,
    sls_window_query_flags_spaces OS_SWIFT_NAME(spaces) = 1ULL << 2U,
    sls_window_query_flags_managed_displays OS_SWIFT_NAME(managedDisplays) = 1ULL << 3U
} CF_SWIFT_NAME(SLSWindowQueryFlags);

typedef CF_OPTIONS(uint32_t, sls_capture_options) {
    sls_capture_options_best_resolution OS_SWIFT_NAME(bestResolution) = 1U << 8U,
    sls_capture_options_ignore_global_clip_shape OS_SWIFT_NAME(ignoreGlobalClipShape) = 1U << 11U
} CF_SWIFT_NAME(BackingStoreOptions);

typedef CF_OPTIONS(uint32_t, cg_image_caching_flags) { cg_image_caching_flags_transient OS_SWIFT_NAME(transient) = 1U << 1U } CF_SWIFT_NAME(CGImageCachingFlags);

typedef CF_OPTIONS(uint32_t, sls_application_responsiveness) { sls_application_responsiveness_unresponsive OS_SWIFT_NAME(unresponsive) = 1U << 1U };

// --- [RECORDS]

typedef CF_CLOSED_ENUM(uint8_t, sls_cursor_source) { sls_cursor_source_global, sls_cursor_source_core, sls_cursor_source_system } CF_SWIFT_NAME(SLSCursorSource);

typedef struct CF_SWIFT_NAME(SLSCursorFormat) sls_cursor_format {
    CGRect bounds;
    CGPoint hot_spot;
    int32_t row_bytes;
    int32_t depth;
    int32_t components;
    int32_t bits;
    int32_t frames;
    int32_t duration;
} sls_cursor_format;

typedef struct CF_SWIFT_NAME(SLSEventRecord) sls_event_record {
    uint16_t major_version;
    uint16_t minor_version;
    uint32_t length;
    uint32_t type;
    CGPoint location;
    CGPoint window_location;
    uint64_t timestamp;
    uint32_t flags;
    CGWindowID window;
    uint32_t connection;
    uint64_t source[5];
    uint32_t process[5];
    alignas(uint64_t) NXEventData data;
    uint8_t extension_bytes[80 - sizeof(NXEventData)];
    uint64_t appendix[5];
} sls_event_record;

static_assert(sizeof(sls_event_record) == 256 && offsetof(sls_event_record, length) == 0x04 && offsetof(sls_event_record, type) == 0x08 && offsetof(sls_event_record, window_location) == 0x20);
static_assert(
    offsetof(sls_event_record, flags) == 0x38 && offsetof(sls_event_record, window) == 0x3C && offsetof(sls_event_record, source) == 0x48 && offsetof(sls_event_record, data.compound.subType) == 0x8A);

typedef CF_OPTIONS(uint32_t, cgs_space_mask) {
    cgs_space_mask_current = 1U << 0U,
    cgs_space_mask_other = 1U << 1U,
    cgs_space_mask_user = 1U << 2U,
    cgs_space_mask_system = 1U << 3U,
    cgs_space_mask_visible = 1U << 16U
} CF_SWIFT_NAME(CGSSpaceMask);

typedef CF_CLOSED_ENUM(uint8_t, skylight_space_backend) { skylight_space_backend_native, skylight_space_backend_fallback, skylight_space_backend_preferred };

typedef CF_CLOSED_ENUM(uint8_t, skylight_space_membership) {
    skylight_space_membership_adding,
    skylight_space_membership_replacing,
    skylight_space_membership_moving,
    skylight_space_membership_removing
};

typedef struct skylight_space_request {
    cgs_space_type type;
    bool is_native;
    bool requires_binding;
    int32_t level;
    pid_t dock;
} skylight_space_request;

typedef struct __attribute__((swift_attr("~Copyable"), swift_attr("destroy:__skylight_owned_space_destroy"))) skylight_owned_space {
    uint64_t space_id;
    sls_connection_id connection;
    skylight_space_backend backend;
} skylight_owned_space;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONNECTIONS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.main()) static inline sls_connection_id sls_main_connection_id(void) {
    extern OS_WEAK_IMPORT OS_NOTHROW sls_connection_id SLSMainConnectionID(void);
    return &SLSMainConnectionID != nullptr ? SLSMainConnectionID() : 0;
}

extern OS_WEAK_IMPORT OS_NOTHROW void SLSReleaseConnection(sls_connection_id connection) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.newConnection(options:self:)) static inline CGError sls_new_connection(int32_t options, sls_connection_id* CF_NOESCAPE connection) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_new_connection) SLSNewConnection;
    return &SLSNewConnection != nullptr && &SLSReleaseConnection != nullptr ? SLSNewConnection(options, connection) : kCGErrorNotImplemented;
}

[[gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.release(self:)) static inline void sls_release_connection(sls_connection_id connection) {
    &SLSReleaseConnection != nullptr ? SLSReleaseConnection(connection) : (void)0;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.getPIDAndVersion(self:_:_:)) static inline CGError
    sls_connection_get_pid_and_version(sls_connection_id connection, pid_t* CF_NOESCAPE pid, uint32_t* CF_NOESCAPE version) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_connection_get_pid_and_version) SLSConnectionGetPIDAndVersion;
    return &SLSConnectionGetPIDAndVersion != nullptr ? SLSConnectionGetPIDAndVersion(connection, pid, version) : kCGErrorNotImplemented;
}

extern OS_WEAK_IMPORT OS_NOTHROW CGError SLSRemoveConnectionNotifyProc(
    sls_connection_id connection, sls_connection_notify_proc proc, sls_notification notification, void* _Nullable context) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.registerNotifyProc(self:_:_:context:)) static inline CGError
    sls_register_connection_notify_proc(sls_connection_id connection, sls_connection_notify_proc proc, sls_notification notification, void* _Nullable context) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(SLSRemoveConnectionNotifyProc) SLSRegisterConnectionNotifyProc;
    const bool available = &SLSRegisterConnectionNotifyProc != nullptr && &SLSRemoveConnectionNotifyProc != nullptr;
    return available ? SLSRegisterConnectionNotifyProc(connection, proc, notification, context) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.removeNotifyProc(self:_:_:context:)) static inline CGError
    sls_remove_connection_notify_proc(sls_connection_id connection, sls_connection_notify_proc proc, sls_notification notification, void* _Nullable context) {
    return &SLSRemoveConnectionNotifyProc != nullptr ? SLSRemoveConnectionNotifyProc(connection, proc, notification, context) : kCGErrorNotImplemented;
}

// --- [TRANSACTIONS]

extern OS_WEAK_IMPORT OS_NOTHROW CF_RETURNS_RETAINED sls_transaction_ref _Nullable SLSTransactionCreate(sls_connection_id connection) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW CGError SLSTransactionCommit(sls_transaction_ref transaction, int32_t synchronous) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_REFINED_FOR_SWIFT static inline bool sls_can_create_transaction(void) { return &SLSTransactionCreate != nullptr && &SLSTransactionCommit != nullptr; }

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.createTransaction(self:)) static inline CF_RETURNS_RETAINED sls_transaction_ref
    _Nullable sls_transaction_create(sls_connection_id connection) {
    return sls_can_create_transaction() ? SLSTransactionCreate(connection) : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSTransaction.commit(self:synchronous:)) static inline CGError sls_transaction_commit(sls_transaction_ref transaction, int32_t synchronous) {
    return &SLSTransactionCommit != nullptr ? SLSTransactionCommit(transaction, synchronous) : kCGErrorNotImplemented;
}

#define SLS_CHANGE(name, symbol, owner, target, type, ...) \
    extern OS_WEAK_IMPORT OS_NOTHROW void SLS##symbol(owner object, target identifier, type value) CF_REFINED_FOR_SWIFT; \
    [[nodiscard, gnu::nothrow]] static inline __VA_ARGS__ CGError sls_##name(owner object, target identifier, type value) { \
        const bool available = &SLS##symbol != nullptr; \
        available ? SLS##symbol(object, identifier, value) : (void)0; \
        return available ? kCGErrorSuccess : kCGErrorNotImplemented; \
    }

SLS_CHANGE(transaction_set_window_alpha, TransactionSetWindowAlpha, sls_transaction_ref, CGWindowID, float, CF_SWIFT_NAME(SLSTransaction.setWindowAlpha(self:_:_:)))
SLS_CHANGE(transaction_move_window_with_group, TransactionMoveWindowWithGroup, sls_transaction_ref, CGWindowID, CGPoint, CF_SWIFT_NAME(SLSTransaction.moveWindowWithGroup(self:_:_:)))
SLS_CHANGE(transaction_set_window_shape, TransactionSetWindowShape, sls_transaction_ref, CGWindowID, cgs_region_ref, CF_SWIFT_NAME(SLSTransaction.setWindowShape(self:_:_:)))
SLS_CHANGE(transaction_set_window_corner_radius, TransactionSetWindowCornerRadius, sls_transaction_ref, CGWindowID, double, CF_SWIFT_NAME(SLSTransaction.setWindowCornerRadius(self:_:_:)))
SLS_CHANGE(transaction_set_window_level, TransactionSetWindowLevel, sls_transaction_ref, CGWindowID, int32_t, CF_SWIFT_NAME(SLSTransaction.setWindowLevel(self:_:_:)))

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSTransaction.orderWindow(self:_:_:relativeTo:)) static inline CGError
    sls_transaction_order_window(sls_transaction_ref transaction, CGWindowID window, int32_t mode, CGWindowID relative) {
    extern OS_WEAK_IMPORT OS_NOTHROW void SLSTransactionOrderWindow(sls_transaction_ref transaction, CGWindowID window, int32_t mode, CGWindowID relative);
    const bool available = &SLSTransactionOrderWindow != nullptr;
    available ? SLSTransactionOrderWindow(transaction, window, mode, relative) : (void)0;
    return available ? kCGErrorSuccess : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSTransaction.setWindowTransform(self:_:reserved:flags:_:)) static inline CGError
    sls_transaction_set_window_transform(sls_transaction_ref transaction, CGWindowID window, int32_t reserved, int32_t flags, CGAffineTransform transform) {
    extern OS_WEAK_IMPORT OS_NOTHROW void SLSTransactionSetWindowTransform(
        sls_transaction_ref transaction, CGWindowID window, int32_t reserved, int32_t flags, const CGAffineTransform* CF_NOESCAPE transform);
    const bool available = &SLSTransactionSetWindowTransform != nullptr;
    available ? SLSTransactionSetWindowTransform(transaction, window, reserved, flags, &transform) : (void)0;
    return available ? kCGErrorSuccess : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_REFINED_FOR_SWIFT static inline bool sls_can_move_window(void) { return sls_can_create_transaction() && &SLSTransactionMoveWindowWithGroup != nullptr; }

// --- [EVENTS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CGEvent.setWindowLocation(self:_:)) static inline CGError sl_event_set_window_location(CGEventRef event, CGPoint location) {
    extern OS_WEAK_IMPORT OS_NOTHROW void SLEventSetWindowLocation(CGEventRef event, CGPoint location);
    const bool available = &SLEventSetWindowLocation != nullptr;
    available ? SLEventSetWindowLocation(event, location) : (void)0;
    return available ? kCGErrorSuccess : kCGErrorNotImplemented;
}

extern OS_WEAK_IMPORT OS_NOTHROW const void* _Nullable SLEventRecordPointer(CGEventRef event) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW CGError SLPSPostEventRecordTo(const ProcessSerialNumber* CF_NOESCAPE process, const void* CF_NOESCAPE record) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSEventRecord.init(type:window:)) static inline sls_event_record sls_event_record_create(uint32_t type, CGWindowID window) {
    const sls_event_record record = {.length = sizeof(sls_event_record) - offsetof(sls_event_record, type), .type = type, .window = window};
    return record;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(ProcessSerialNumber.postEventRecord(self:_:)) static inline CGError slps_post_event_record_to(ProcessSerialNumber process, sls_event_record record) {
    return &SLPSPostEventRecordTo != nullptr ? SLPSPostEventRecordTo(&process, &record) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] bool sl_event_set_authentication_message(CGEventRef event, pid_t pid, uint32_t version) CF_SWIFT_NAME(CGEvent.setAuthenticationMessage(self:pid:version:));

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(ProcessSerialNumber.postEventRecord(self:of:)) static inline CGError slps_post_event_to(ProcessSerialNumber process, CGEventRef event) {
    const bool available = &SLEventRecordPointer != nullptr && &SLPSPostEventRecordTo != nullptr;
    const void* const record = available ? SLEventRecordPointer(event) : nullptr;
    return record != nullptr ? SLPSPostEventRecordTo(&process, record) : available ? kCGErrorIllegalArgument : kCGErrorNotImplemented;
}

// --- [PROCESSES]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(ProcessSerialNumber.findProcess(byPID:self:)) static inline bool slps_find_process_by_pid(pid_t pid, ProcessSerialNumber* CF_NOESCAPE process) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(slps_find_process_by_pid) SLPSFindProcessByPID;
    return &SLPSFindProcessByPID != nullptr && SLPSFindProcessByPID(pid, process);
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(ProcessSerialNumber.getFrontProcess(self:)) static inline CGError slps_get_front_process(ProcessSerialNumber* CF_NOESCAPE process) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(slps_get_front_process) SLPSGetFrontProcess;
    return &SLPSGetFrontProcess != nullptr ? SLPSGetFrontProcess(process) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(ProcessSerialNumber.getKeyFocusProcess(self:flag:)) static inline CGError
    slps_get_key_focus_process(ProcessSerialNumber* CF_NOESCAPE process, uint8_t* CF_NOESCAPE flag) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(slps_get_key_focus_process) SLPSGetKeyFocusProcess;
    return &SLPSGetKeyFocusProcess != nullptr ? SLPSGetKeyFocusProcess(process, flag) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(ProcessSerialNumber.setFrontProcess(self:window:options:)) static inline CGError
    slps_set_front_process_with_options(ProcessSerialNumber process, CGWindowID window, uint32_t options) {
    extern OS_WEAK_IMPORT OS_NOTHROW CGError slps_set_front_process(const ProcessSerialNumber* CF_NOESCAPE process, CGWindowID window, uint32_t options) __asm__("__SLPSSetFrontProcessWithOptions");
    return &slps_set_front_process != nullptr ? slps_set_front_process(&process, window, options) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] __attribute__((swift_name("SLSConnectionID.getConnectionID(self:for:_:)"))) static inline CGError sls_get_connection_id_for_psn(
    sls_connection_id connection, ProcessSerialNumber process, sls_connection_id* CF_NOESCAPE owner) {
    extern OS_WEAK_IMPORT OS_NOTHROW CGError SLSGetConnectionIDForPSN(sls_connection_id connection, const ProcessSerialNumber* CF_NOESCAPE process, sls_connection_id* CF_NOESCAPE owner);
    return &SLSGetConnectionIDForPSN != nullptr ? SLSGetConnectionIDForPSN(connection, &process, owner) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.eventAppUnresponsiveStatus(self:of:seconds:flags:)) static inline CGError
    sls_event_app_unresponsive_status(sls_connection_id connection, ProcessSerialNumber process, double* CF_NOESCAPE seconds, sls_application_responsiveness* CF_NOESCAPE flags) {
    extern OS_WEAK_IMPORT OS_NOTHROW CGError SLSEventAppUnresponsiveStatus(
        sls_connection_id connection, const ProcessSerialNumber* CF_NOESCAPE process, double* _Nullable CF_NOESCAPE seconds, sls_application_responsiveness* _Nullable CF_NOESCAPE flags);
    return &SLSEventAppUnresponsiveStatus != nullptr ? SLSEventAppUnresponsiveStatus(connection, &process, seconds, flags) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(ProcessSerialNumber.setPermittedFront(self:_:)) static inline CGError slps_set_permitted_front(ProcessSerialNumber process, bool permitted) {
    extern OS_WEAK_IMPORT OS_NOTHROW CGError SLPSAddToPermittedFrontPSNList(const ProcessSerialNumber* CF_NOESCAPE process);
    extern OS_WEAK_IMPORT OS_NOTHROW CGError SLPSRemoveFromPermittedFrontPSNList(const ProcessSerialNumber* CF_NOESCAPE process);
    __typeof__(SLPSAddToPermittedFrontPSNList)* const _Nullable edit = permitted ? &SLPSAddToPermittedFrontPSNList : &SLPSRemoveFromPermittedFrontPSNList;
    return edit != nullptr ? edit(&process) : kCGErrorNotImplemented;
}

// --- [HOT_KEYS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CGSSymbolicHotKey.getValue(self:keyEquivalent:keyCode:modifiers:)) static inline CGError
    cgs_get_symbolic_hot_key_value(cgs_symbolic_hot_key hot_key, uint16_t* CF_NOESCAPE key_equivalent, uint16_t* CF_NOESCAPE key_code, uint64_t* CF_NOESCAPE modifiers) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(cgs_get_symbolic_hot_key_value) CGSGetSymbolicHotKeyValue;
    return &CGSGetSymbolicHotKeyValue != nullptr ? CGSGetSymbolicHotKeyValue(hot_key, key_equivalent, key_code, modifiers) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CGSSymbolicHotKey.getEnabled(self:_:)) static inline CGError cgs_is_symbolic_hot_key_enabled(cgs_symbolic_hot_key hot_key, bool* CF_NOESCAPE value) {
    extern OS_WEAK_IMPORT OS_NOTHROW bool CGSIsSymbolicHotKeyEnabled(cgs_symbolic_hot_key hot_key);
    const bool available = &CGSIsSymbolicHotKeyEnabled != nullptr;
    *value = available && CGSIsSymbolicHotKeyEnabled(hot_key);
    return available ? kCGErrorSuccess : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CGSSymbolicHotKey.setEnabled(self:_:)) static inline CGError cgs_set_symbolic_hot_key_enabled(cgs_symbolic_hot_key hot_key, bool enabled) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(cgs_set_symbolic_hot_key_enabled) CGSSetSymbolicHotKeyEnabled;
    return &CGSSetSymbolicHotKeyEnabled != nullptr ? CGSSetSymbolicHotKeyEnabled(hot_key, enabled) : kCGErrorNotImplemented;
}

// --- [DOCK]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CoreDockSendNotification(_:options:)) static inline OSStatus core_dock_send_notification(CFStringRef notification, uintptr_t options) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(core_dock_send_notification) CoreDockSendNotification;
    return &CoreDockSendNotification != nullptr ? CoreDockSendNotification(notification, options) : kCGErrorNotImplemented;
}

// --- [CURSORS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.getCurrentCursorSeed(_:)) static inline CGError sls_current_cursor_seed(int32_t* CF_NOESCAPE value) {
    extern OS_WEAK_IMPORT OS_NOTHROW int32_t SLSCurrentCursorSeed(void);
    const bool available = &SLSCurrentCursorSeed != nullptr;
    *value = available ? SLSCurrentCursorSeed() : 0;
    return available ? kCGErrorSuccess : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.getCursorScale(self:_:)) static inline CGError sls_get_cursor_scale(sls_connection_id connection, float* CF_NOESCAPE scale) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_get_cursor_scale) SLSGetCursorScale;
    return &SLSGetCursorScale != nullptr ? SLSGetCursorScale(connection, scale) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSCursorNameForSystemCursor(_:)) static inline const char* __null_terminated _Nullable sls_cursor_name_for_system_cursor(int32_t cursor) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_cursor_name_for_system_cursor) SLSCursorNameForSystemCursor;
    return &SLSCursorNameForSystemCursor != nullptr ? SLSCursorNameForSystemCursor(cursor) : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_RETURNS_RETAINED CFDataRef _Nullable sls_copy_cursor_data(sls_connection_id connection, sls_cursor_source source, int32_t cursor, sls_cursor_format* CF_NOESCAPE format)
    CF_SWIFT_NAME(SLSConnectionID.copyCursorData(self:_:_:format:));

// --- [WINDOWS]

#define SLS_MEMBER(member, name, symbol, target, id, type, value) \
    [[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.member(self:_:_:)) static inline CGError sls_##name(sls_connection_id connection, target id, type value) { \
        extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_##name) SLS##symbol; \
        return &SLS##symbol != nullptr ? SLS##symbol(connection, id, value) : kCGErrorNotImplemented; \
    }

extern OS_WEAK_IMPORT OS_NOTHROW CGError CGSNewRegionWithRect(const CGRect* CF_NOESCAPE rect, cgs_region_ref _Nullable CF_RETURNS_RETAINED* _Nonnull CF_NOESCAPE region) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW CGError SLSNewWindow(
    sls_connection_id connection, int32_t backing, float origin_x, float origin_y, cgs_region_ref region, CGWindowID* CF_NOESCAPE window) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW void SLSReleaseWindow(sls_connection_id connection, CGWindowID window) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW CGError SLSSetWindowTags(sls_connection_id connection, CGWindowID window, const uint64_t* CF_NOESCAPE tags, int32_t bits) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_REFINED_FOR_SWIFT static inline bool sls_can_open_window(void) { return &SLSNewWindow != nullptr && &SLSReleaseWindow != nullptr; }

[[nodiscard, gnu::nothrow]] CF_REFINED_FOR_SWIFT static inline bool sls_can_create_layer_window(void) {
    return sls_can_open_window() && &CGSNewRegionWithRect != nullptr && &SLSSetWindowTags != nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CGSRegion.init(rect:)) static inline CF_RETURNS_RETAINED cgs_region_ref _Nullable cgs_new_region_with_rect(CGRect rect) {
    cgs_region_ref _Nullable region = nullptr;
    const bool created = &CGSNewRegionWithRect != nullptr && CGSNewRegionWithRect(&rect, &region) == kCGErrorSuccess;
    region != nullptr && !created ? CFRelease(region) : (void)0;
    return created ? region : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.newWindow(self:backing:x:y:region:_:)) static inline CGError
    sls_new_window(sls_connection_id connection, int32_t backing, float origin_x, float origin_y, cgs_region_ref region, CGWindowID* CF_NOESCAPE window) {
    return sls_can_open_window() ? SLSNewWindow(connection, backing, origin_x, origin_y, region, window) : kCGErrorNotImplemented;
}

[[gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.releaseWindow(self:_:)) static inline void sls_release_window(sls_connection_id connection, CGWindowID window) {
    &SLSReleaseWindow != nullptr ? SLSReleaseWindow(connection, window) : (void)0;
}

SLS_MEMBER(getWindowOwner, get_window_owner, GetWindowOwner, CGWindowID, window, sls_connection_id* CF_NOESCAPE, owner)
SLS_MEMBER(getWindowAlpha, get_window_alpha, GetWindowAlpha, CGWindowID, window, float* CF_NOESCAPE, alpha)
SLS_MEMBER(getWindowOpacity, get_window_opacity, GetWindowOpacity, CGWindowID, window, bool* CF_NOESCAPE, opaque)
SLS_MEMBER(setWindowOpacity, set_window_opacity, SetWindowOpacity, CGWindowID, window, bool, opaque)

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.setWindowTags(self:_:_:)) static inline CGError
    sls_set_window_tags(sls_connection_id connection, CGWindowID window, sls_window_tag_flags tags) {
    const uint64_t mask = tags;
    return &SLSSetWindowTags != nullptr ? SLSSetWindowTags(connection, window, &mask, sizeof(mask) * CHAR_BIT) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.setWindowProperty(self:_:_:_:)) static inline CGError
    sls_set_window_property(sls_connection_id connection, CGWindowID window, CFStringRef property, CFTypeRef value) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_set_window_property) SLSSetWindowProperty;
    return &SLSSetWindowProperty != nullptr ? SLSSetWindowProperty(connection, window, property, value) : kCGErrorNotImplemented;
}

[[nodiscard, gnu::nothrow]] CGError sls_find_window(
    sls_connection_id connection, CGWindowID relative, int32_t order, int32_t other, CGPoint point, CGPoint* CF_NOESCAPE location, CGWindowID* CF_NOESCAPE window, sls_connection_id* CF_NOESCAPE owner)
    CF_SWIFT_NAME(SLSConnectionID.findWindow(self:relativeTo:order:other:at:location:window:owner:));

#define SLS_WINDOW_LIST sls_connection_id connection, const CGWindowID *__counted_by(count) _Nullable CF_NOESCAPE windows

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.requestNotificationsForWindows(self:_:count:)) static inline CGError sls_request_notifications_for_windows(SLS_WINDOW_LIST, size_t count) {
    extern OS_WEAK_IMPORT OS_NOTHROW CGError SLSRequestNotificationsForWindows(SLS_WINDOW_LIST, int32_t count);
    int32_t window_count = {};
    return os_convert_overflow(count, &window_count)       ? kCGErrorIllegalArgument
           : &SLSRequestNotificationsForWindows == nullptr ? kCGErrorNotImplemented
                                                           : SLSRequestNotificationsForWindows(connection, windows, window_count);
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.hwCaptureWindowList(self:_:count:options:)) static inline CF_RETURNS_RETAINED CFArrayRef
    _Nullable sls_hw_capture_window_list(SLS_WINDOW_LIST, size_t count, sls_capture_options options) {
    extern OS_WEAK_IMPORT OS_NOTHROW CF_RETURNS_RETAINED CFArrayRef _Nullable SLSHWCaptureWindowList(SLS_WINDOW_LIST, int32_t count, uint32_t options);
    int32_t window_count = {};
    const bool valid = windows != nullptr && count != 0 && !os_convert_overflow(count, &window_count);
    return valid && &SLSHWCaptureWindowList != nullptr ? SLSHWCaptureWindowList(connection, windows, window_count, options) : nullptr;
}

#undef SLS_WINDOW_LIST

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.copyWindowImage(self:_:options:)) CF_RETURNS_RETAINED CGImageRef
    _Nullable sls_copy_window_image(sls_connection_id connection, CGWindowID window, sls_capture_options options);

[[gnu::nothrow]] CF_SWIFT_NAME(CGImage.setCachingFlags(self:_:)) static inline void cg_image_set_caching_flags(CGImageRef image, cg_image_caching_flags flags) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(cg_image_set_caching_flags) CGImageSetCachingFlags;
    &CGImageSetCachingFlags != nullptr ? CGImageSetCachingFlags(image, flags) : (void)0;
}

[[nodiscard, gnu::nothrow]] CF_RETURNS_RETAINED CFArrayRef _Nullable cg_window_list_create_description(const CGWindowID* __counted_by(count) _Nullable CF_NOESCAPE windows, size_t count)
    CF_SWIFT_NAME(CGWindowListCreateDescription(of:count:));

#ifdef __OBJC__

[[nodiscard, gnu::nothrow]] NSArray<NSNumber*>* _Nullable cg_window_list_identifiers(CGWindowListOption option, CGWindowID relative_to) NS_SWIFT_NAME(CGWindowListIdentifiers(_:_:));

#endif

// --- [WINDOW_QUERIES]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.queryWindows(self:_:options:)) static inline CF_RETURNS_RETAINED sls_window_query_result_ref
    _Nullable sls_window_query_windows(sls_connection_id connection, CFArrayRef window_ids, sls_window_query_flags options) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_window_query_windows) SLSWindowQueryWindows CF_RETURNS_RETAINED;
    return &SLSWindowQueryWindows != nullptr ? SLSWindowQueryWindows(connection, window_ids, options) : nullptr;
}

extern OS_WEAK_IMPORT OS_NOTHROW bool SLSWindowIteratorAdvance(sls_window_iterator_ref object) CF_SWIFT_NAME(SLSWindowIterator.advance(self:));
extern OS_WEAK_IMPORT OS_NOTHROW CGWindowID SLSWindowIteratorGetWindowID(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.windowID(self:));
extern OS_WEAK_IMPORT OS_NOTHROW CGWindowID SLSWindowIteratorGetParentID(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.parentID(self:));
extern OS_WEAK_IMPORT OS_NOTHROW pid_t SLSWindowIteratorGetPID(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.pid(self:));
extern OS_WEAK_IMPORT OS_NOTHROW sls_connection_id SLSWindowIteratorGetOwner(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.owner(self:));
extern OS_WEAK_IMPORT OS_NOTHROW int32_t SLSWindowIteratorGetLevel(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.level(self:));
extern OS_WEAK_IMPORT OS_NOTHROW CGRect SLSWindowIteratorGetBounds(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.bounds(self:));
extern OS_WEAK_IMPORT OS_NOTHROW sls_window_attributes SLSWindowIteratorGetAttributes(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.attributes(self:));
extern OS_WEAK_IMPORT OS_NOTHROW float SLSWindowIteratorGetAlpha(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.alpha(self:));
extern OS_WEAK_IMPORT OS_NOTHROW sls_window_tag_flags SLSWindowIteratorGetTags(sls_window_iterator_ref object) CF_SWIFT_NAME(getter:SLSWindowIterator.tags(self:));

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSWindowQueryResult.copyWindows(self:)) static inline CF_RETURNS_RETAINED sls_window_iterator_ref
    _Nullable sls_query_copy_windows(sls_window_query_result_ref object) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_query_copy_windows) SLSWindowQueryResultCopyWindows CF_RETURNS_RETAINED;
    const bool available = &SLSWindowQueryResultCopyWindows != nullptr && &SLSWindowIteratorAdvance != nullptr && &SLSWindowIteratorGetWindowID != nullptr && &SLSWindowIteratorGetParentID != nullptr
                           && &SLSWindowIteratorGetPID != nullptr && &SLSWindowIteratorGetOwner != nullptr && &SLSWindowIteratorGetLevel != nullptr && &SLSWindowIteratorGetBounds != nullptr
                           && &SLSWindowIteratorGetAttributes != nullptr && &SLSWindowIteratorGetAlpha != nullptr && &SLSWindowIteratorGetTags != nullptr;
    return available ? SLSWindowQueryResultCopyWindows(object) : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSWindowIterator.copyTitle(self:)) static inline CF_RETURNS_RETAINED CFStringRef _Nullable sls_window_iterator_copy_title(sls_window_iterator_ref object) {
    extern OS_WEAK_IMPORT OS_NOTHROW CFStringRef _Nullable SLSWindowIteratorCopyTitle(sls_window_iterator_ref object) CF_RETURNS_RETAINED;
    return &SLSWindowIteratorCopyTitle != nullptr ? SLSWindowIteratorCopyTitle(object) : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSWindowIterator.getResolvedCornerRadii(self:)) static inline CF_RETURNS_RETAINED CFArrayRef
    _Nullable sls_window_iterator_get_resolved_corner_radii(sls_window_iterator_ref object) {
    extern OS_WEAK_IMPORT OS_NOTHROW CFArrayRef _Nullable SLSWindowIteratorGetResolvedCornerRadii(sls_window_iterator_ref object) CF_RETURNS_RETAINED;
    return &SLSWindowIteratorGetResolvedCornerRadii != nullptr ? SLSWindowIteratorGetResolvedCornerRadii(object) : nullptr;
}

extern OS_WEAK_IMPORT OS_NOTHROW bool SLSManagedDisplayIteratorAdvance(sls_managed_display_iterator_ref object) CF_SWIFT_NAME(SLSManagedDisplayIterator.advance(self:));
extern OS_WEAK_IMPORT OS_NOTHROW CFUUIDBytes SLSManagedDisplayIteratorGetUUIDBytes(sls_managed_display_iterator_ref object) CF_SWIFT_NAME(getter:SLSManagedDisplayIterator.uuidBytes(self:));

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSWindowQueryResult.copyManagedDisplays(self:)) static inline CF_RETURNS_RETAINED sls_managed_display_iterator_ref
    _Nullable sls_query_copy_managed_displays(sls_window_query_result_ref object) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_query_copy_managed_displays) SLSWindowQueryResultCopyManagedDisplays CF_RETURNS_RETAINED;
    const bool available = &SLSWindowQueryResultCopyManagedDisplays != nullptr && &SLSManagedDisplayIteratorAdvance != nullptr && &SLSManagedDisplayIteratorGetUUIDBytes != nullptr;
    return available ? SLSWindowQueryResultCopyManagedDisplays(object) : nullptr;
}

extern OS_WEAK_IMPORT OS_NOTHROW bool SLSSpaceIteratorAdvance(sls_space_iterator_ref object) CF_SWIFT_NAME(SLSSpaceIterator.advance(self:));
extern OS_WEAK_IMPORT OS_NOTHROW uint64_t SLSSpaceIteratorGetSpaceID(sls_space_iterator_ref object) CF_SWIFT_NAME(getter:SLSSpaceIterator.spaceID(self:));
extern OS_WEAK_IMPORT OS_NOTHROW cgs_managed_space_type SLSSpaceIteratorGetType(sls_space_iterator_ref object) CF_SWIFT_NAME(getter:SLSSpaceIterator.type(self:));
extern OS_WEAK_IMPORT OS_NOTHROW sls_space_attributes SLSSpaceIteratorGetAttributes(sls_space_iterator_ref object) CF_SWIFT_NAME(getter:SLSSpaceIterator.attributes(self:));

[[nodiscard, gnu::nothrow]] CF_REFINED_FOR_SWIFT static inline bool sls_can_iterate_spaces(void) { return &SLSSpaceIteratorAdvance != nullptr && &SLSSpaceIteratorGetSpaceID != nullptr; }

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSWindowIterator.copySpaces(self:)) static inline CF_RETURNS_RETAINED sls_space_iterator_ref
    _Nullable sls_window_iterator_copy_spaces(sls_window_iterator_ref object) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_window_iterator_copy_spaces) SLSWindowIteratorCopySpaces CF_RETURNS_RETAINED;
    return &SLSWindowIteratorCopySpaces != nullptr && sls_can_iterate_spaces() ? SLSWindowIteratorCopySpaces(object) : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSManagedDisplayIterator.copyManagedSpaces(self:)) static inline CF_RETURNS_RETAINED sls_space_iterator_ref
    _Nullable sls_display_iterator_copy_managed_spaces(sls_managed_display_iterator_ref object) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(sls_display_iterator_copy_managed_spaces) SLSManagedDisplayIteratorCopyManagedSpaces CF_RETURNS_RETAINED;
    const bool available = &SLSManagedDisplayIteratorCopyManagedSpaces != nullptr && sls_can_iterate_spaces() && &SLSSpaceIteratorGetType != nullptr && &SLSSpaceIteratorGetAttributes != nullptr;
    return available ? SLSManagedDisplayIteratorCopyManagedSpaces(object) : nullptr;
}

// --- [MANAGED_DISPLAYS]

#define SLS_QUERY(result, member, name, symbol, missing, target, id) \
    [[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.member(self:_:)) static inline result sls_##name(sls_connection_id connection, target id) { \
        extern OS_WEAK_IMPORT OS_NOTHROW result SLS##symbol(sls_connection_id connection, target id); \
        return &SLS##symbol != nullptr ? SLS##symbol(connection, id) : (missing); \
    }

SLS_QUERY(uint64_t, managedDisplayGetCurrentSpace, managed_display_get_current_space, ManagedDisplayGetCurrentSpace, 0, CFStringRef, display)
SLS_QUERY(bool, managedDisplayIsAnimating, managed_display_is_animating, ManagedDisplayIsAnimating, false, CFStringRef, display)

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.copyManagedDisplaySpaces(self:)) static inline CF_RETURNS_RETAINED CFArrayRef
    _Nullable sls_copy_managed_display_spaces(sls_connection_id connection) {
    extern OS_WEAK_IMPORT OS_NOTHROW CFArrayRef _Nullable SLSCopyManagedDisplaySpaces(sls_connection_id connection) CF_RETURNS_RETAINED;
    return &SLSCopyManagedDisplaySpaces != nullptr ? SLSCopyManagedDisplaySpaces(connection) : nullptr;
}

[[nodiscard, gnu::nothrow]] CGError skylight_display_space_set(sls_connection_id connection, CFStringRef display_identifier, uint64_t space_id)
    CF_SWIFT_NAME(SLSConnectionID.managedDisplaySetCurrentSpace(self:_:_:));

// --- [SPACES]

extern OS_WEAK_IMPORT const int32_t kSLSSpaceAbsoluteLevelDefault CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT const int32_t kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSSpaceAbsoluteLevelDefault()) static inline int32_t sls_space_absolute_level_default(void) {
    return &kSLSSpaceAbsoluteLevelDefault != nullptr ? kSLSSpaceAbsoluteLevelDefault : 0;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSSpaceAbsoluteLevelNotificationCenterAtScreenLock()) static inline int32_t sls_space_absolute_level_notification_center(void) {
    return &kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock != nullptr ? kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock : 400;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.getActiveSpace(self:_:)) static inline CGError sls_get_active_space(sls_connection_id connection, uint64_t* CF_NOESCAPE value) {
    extern OS_WEAK_IMPORT OS_NOTHROW uint64_t SLSGetActiveSpace(sls_connection_id connection);
    const bool available = &SLSGetActiveSpace != nullptr;
    *value = available ? SLSGetActiveSpace(connection) : 0;
    return available ? kCGErrorSuccess : kCGErrorNotImplemented;
}

#define SLS_SPACE_READING(type, member, name, symbol) \
    [[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(SLSConnectionID.member(self:_:_:)) static inline CGError sls_##name(sls_connection_id connection, uint64_t space, CF_NOESCAPE type* value) { \
        extern OS_WEAK_IMPORT OS_NOTHROW type SLS##symbol(sls_connection_id connection, uint64_t space); \
        const bool available = &SLS##symbol != nullptr; \
        *value = available ? SLS##symbol(connection, space) : 0; \
        return available ? kCGErrorSuccess : kCGErrorNotImplemented; \
    }

SLS_SPACE_READING(cgs_space_type, spaceGetType, space_get_type, SpaceGetType)
SLS_SPACE_READING(int32_t, spaceGetCompatID, space_get_compat_id, SpaceGetCompatID)

#undef SLS_SPACE_READING

SLS_CHANGE(space_set_type, SpaceSetType, sls_connection_id, uint64_t, cgs_space_type, CF_SWIFT_NAME(SLSConnectionID.spaceSetType(self:_:_:)))
SLS_CHANGE(space_set_absolute_level, SpaceSetAbsoluteLevel, sls_connection_id, uint64_t, int32_t, CF_SWIFT_NAME(SLSConnectionID.spaceSetAbsoluteLevel(self:_:_:)))

SLS_MEMBER(spaceSetValues, space_set_values, SpaceSetValues, uint64_t, space, CFDictionaryRef, values)
SLS_MEMBER(spaceRemoveValuesForKeys, space_remove_values_for_keys, SpaceRemoveValuesForKeys, uint64_t, space, CFArrayRef, keys)
SLS_QUERY(CF_RETURNS_RETAINED CFDictionaryRef _Nullable, spaceCopyValues, space_copy_values, SpaceCopyValues, nullptr, uint64_t, space)
SLS_QUERY(CF_RETURNS_RETAINED CFArrayRef _Nullable, spaceCopyOwners, space_copy_owners, SpaceCopyOwners, nullptr, uint64_t, space)
SLS_QUERY(CF_RETURNS_RETAINED CFStringRef _Nullable, copyManagedDisplayForSpace, copy_managed_display_for_space, CopyManagedDisplayForSpace, nullptr, uint64_t, space)

#undef SLS_CHANGE
#undef SLS_MEMBER
#undef SLS_QUERY

// --- [WINDOW_MANAGEMENT]

[[nodiscard, gnu::nothrow]] bool skylight_unmanaged_space_is_available(sls_connection_id connection) CF_SWIFT_NAME(SLSConnectionID.unmanagedSpaceIsAvailable(self:));

[[nodiscard, gnu::nothrow]] CGError skylight_space_create(
    sls_connection_id connection, skylight_space_request request, CFDictionaryRef values, CFStringRef _Nullable recovery_name, skylight_owned_space* CF_NOESCAPE out_space)
    CF_SWIFT_NAME(SLSConnectionID.spaceCreate(self:_:values:recoveryName:_:));

[[gnu::nothrow]] void skylight_owned_space_destroy(skylight_owned_space space) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CGError skylight_space_remove(sls_connection_id connection, uint64_t space_id, skylight_space_backend backend, CFStringRef _Nullable recovery_name)
    CF_SWIFT_NAME(SLSConnectionID.spaceDestroy(self:_:backend:recoveryName:));

[[nodiscard, gnu::nothrow]] CF_RETURNS_RETAINED CFArrayRef _Nullable skylight_spaces_copy(sls_connection_id connection, cgs_space_mask options, skylight_space_backend backend)
    CF_SWIFT_NAME(SLSConnectionID.copySpaces(self:options:backend:));

[[nodiscard, gnu::nothrow]] CF_RETURNS_RETAINED CFArrayRef _Nullable skylight_window_spaces_copy(
    sls_connection_id connection, const CGWindowID* __counted_by(window_count) _Nullable CF_NOESCAPE window_ids, size_t window_count, cgs_space_mask options, skylight_space_backend backend)
    CF_SWIFT_NAME(SLSConnectionID.copySpacesForWindows(self:_:count:options:backend:));

[[nodiscard, gnu::nothrow]] CF_RETURNS_RETAINED CFStringRef _Nullable skylight_space_name_copy(sls_connection_id connection, uint64_t space_id, skylight_space_backend backend)
    CF_SWIFT_NAME(SLSConnectionID.spaceCopyName(self:_:backend:));

[[nodiscard, gnu::nothrow]] bool skylight_space_level(sls_connection_id connection, uint64_t space_id, skylight_space_backend backend, int32_t* CF_NOESCAPE out_level)
    CF_SWIFT_NAME(SLSConnectionID.spaceGetAbsoluteLevel(self:_:backend:_:));

[[nodiscard, gnu::nothrow]] CGError skylight_membership_change(sls_connection_id connection,
    const CGWindowID* __counted_by(window_count) _Nullable CF_NOESCAPE window_ids,
    size_t window_count,
    const uint64_t* __counted_by(space_count) _Nullable CF_NOESCAPE space_ids,
    size_t space_count,
    skylight_space_membership membership,
    skylight_space_backend backend) CF_SWIFT_NAME(SLSConnectionID.changeMembership(self:windows:windowCount:spaces:spaceCount:membership:backend:));

[[nodiscard, gnu::nothrow]] CGError skylight_spaces_visibility_set(sls_connection_id connection, const uint64_t* __counted_by(count) _Nullable CF_NOESCAPE space_ids, size_t count, bool visible)
    CF_SWIFT_NAME(SLSConnectionID.setSpacesVisible(self:_:count:_:));

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
