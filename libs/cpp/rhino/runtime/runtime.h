#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
#define RASM_RHINO_BEGIN                                                                                                                                                                               \
    extern "C" {                                                                                                                                                                                       \
    _Pragma("clang assume_nonnull begin")
#define RASM_RHINO_END                                                                                                                                                                                 \
    _Pragma("clang assume_nonnull end")                                                                                                                                                                \
    }
#else
#define RASM_RHINO_BEGIN _Pragma("clang assume_nonnull begin")
#define RASM_RHINO_END _Pragma("clang assume_nonnull end")
#endif

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoUuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} RasmRhinoUuid;

typedef struct RasmRhinoPoint {
    double x;
    double y;
    double z;
} RasmRhinoPoint;

typedef struct RasmRhinoVector {
    double x;
    double y;
    double z;
} RasmRhinoVector;

typedef struct RasmRhinoInterval {
    double t0;
    double t1;
} RasmRhinoInterval;

typedef struct RasmRhinoBoundingBox {
    RasmRhinoPoint min;
    RasmRhinoPoint max;
} RasmRhinoBoundingBox;

typedef struct RasmRhinoLine {
    RasmRhinoPoint from;
    RasmRhinoPoint to;
} RasmRhinoLine;

typedef struct RasmRhinoPlane {
    RasmRhinoPoint origin;
    RasmRhinoVector xaxis;
    RasmRhinoVector yaxis;
    RasmRhinoVector zaxis;
    double equation[4];
} RasmRhinoPlane;

typedef struct RasmRhinoCircle {
    RasmRhinoPlane plane;
    double radius;
} RasmRhinoCircle;

typedef struct RasmRhinoArc {
    RasmRhinoPlane plane;
    double radius;
    RasmRhinoInterval angle;
} RasmRhinoArc;

typedef struct RasmRhinoEllipse {
    RasmRhinoPlane plane;
    double radius1;
    double radius2;
} RasmRhinoEllipse;

typedef struct RasmRhinoSphere {
    RasmRhinoPlane plane;
    double radius;
} RasmRhinoSphere;

typedef struct RasmRhinoCylinder {
    RasmRhinoCircle circle;
    double height1;
    double height2;
} RasmRhinoCylinder;

typedef struct RasmRhinoXform {
    double xform[16];
} RasmRhinoXform;

typedef struct RasmRhinoColor {
    uint32_t argb;
} RasmRhinoColor;

typedef struct RasmRhinoObject {
    uint32_t document;
    RasmRhinoUuid id;
} RasmRhinoObject;

typedef struct RasmRhinoRange {
    uint32_t first;
    uint32_t count;
} RasmRhinoRange;

typedef struct RasmRhinoHandle {
    uint32_t index;
    uint32_t generation;
    uint32_t pool;
} RasmRhinoHandle;

// --- [ERRORS] --------------------------------------------------------------------------

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutOfRange,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct RasmRhinoSession RasmRhinoSession;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_open(uint64_t interface_digest, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session);

__attribute__((nothrow)) void rasm_rhino_close(RasmRhinoSession* session);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_release(RasmRhinoSession* session, RasmRhinoHandle handle);

RASM_RHINO_END
