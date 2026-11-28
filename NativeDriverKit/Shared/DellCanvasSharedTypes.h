#ifndef DellCanvasSharedTypes_h
#define DellCanvasSharedTypes_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// USB VID/PID constants for Dell Canvas 27 (KV2718D)
enum {
    kDellCanvasWacomVID      = 0x056a,
    kDellCanvasWacomPID      = 0x4200,
    kDellCanvasCoolTouchVID  = 0x2575,
    kDellCanvasCoolTouchPID  = 0x0204,
};

// IOUserClient external method selectors shared between DellCanvasApp and DellCanvasHIDDriver.dext
enum {
    kDellCanvasSelectorSetDisplayUUID = 0, // structIn: DellCanvasDisplayUUIDPayload
    kDellCanvasSelectorSetCalibration = 1, // structIn: DellCanvasCalibrationPayload
    kDellCanvasSelectorGetStatus      = 2, // structOut: DellCanvasStatusPayload
    kDellCanvasSelectorCount          = 3,
};

typedef struct __attribute__((packed)) DellCanvasDisplayUUIDPayload {
    char uuid[64]; // Null-terminated uppercase UUID string, e.g. "5E1FC229-965C-4507-9D12-29DDF1605A1D"
} DellCanvasDisplayUUIDPayload;

typedef struct __attribute__((packed)) DellCanvasCalibrationPayload {
    double a;
    double b;
    double c;
    double d;
    double e;
    double f;
} DellCanvasCalibrationPayload;

typedef struct __attribute__((packed)) DellCanvasStatusPayload {
    uint32_t driverKind;     // 1 = Touch (CoolTouch), 2 = Pen (Wacom ISD-V4)
    uint32_t highResActive;  // 1 if Wacom 0x11 report mode observed
    uint64_t packetCount;    // Total HID reports processed
    char     displayUUID[64];
} DellCanvasStatusPayload;

#ifdef __cplusplus
}
#endif

#endif /* DellCanvasSharedTypes_h */
