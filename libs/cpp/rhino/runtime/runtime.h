#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoConstraintKind {
    RasmRhinoConstraintKindNone,
    RasmRhinoConstraintKindLine,
    RasmRhinoConstraintKindArc,
    RasmRhinoConstraintKindCircle,
    RasmRhinoConstraintKindPlane,
    RasmRhinoConstraintKindSphere,
    RasmRhinoConstraintKindCylinder,
    RasmRhinoConstraintKindCurve,
} RasmRhinoConstraintKind;

// --- [CONSTANTS] -----------------------------------------------------------------------

#define RASM_RHINO_ABI UINT32_C(2)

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
    double xform[4][4];
} RasmRhinoXform;

typedef struct RasmRhinoColor {
    uint32_t argb;
} RasmRhinoColor;

typedef union RasmRhinoConstraintGeometry {
    RasmRhinoLine line;
    RasmRhinoArc arc;
    RasmRhinoCircle circle;
    RasmRhinoPlane plane;
    RasmRhinoSphere sphere;
    RasmRhinoCylinder cylinder;
    const void* _Nonnull curve;
} RasmRhinoConstraintGeometry;

typedef struct RasmRhinoConstraint {
    RasmRhinoConstraintKind kind;
    RasmRhinoConstraintGeometry geometry;
} RasmRhinoConstraint;

typedef struct RasmRhinoObject {
    uint32_t document;
    RasmRhinoUuid id;
} RasmRhinoObject;

typedef struct RasmRhinoHandle {
    uint32_t index;
    uint32_t generation;
} RasmRhinoHandle;

// --- [ERRORS] --------------------------------------------------------------------------

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct RasmRhinoSession RasmRhinoSession;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_open(uint32_t abi, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session);

__attribute__((nothrow)) void rasm_rhino_close(RasmRhinoSession* _Nonnull session);

#ifdef __cplusplus
}
#endif
