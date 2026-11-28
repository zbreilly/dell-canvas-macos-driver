#include <os/log.h>
#include <string.h>
#include <math.h>

#include <DriverKit/DriverKit.h>
#include <DriverKit/OSCollections.h>
#include <DriverKit/OSString.h>
#include <DriverKit/OSNumber.h>
#include <DriverKit/OSBoolean.h>
#include <HIDDriverKit/HIDDriverKit.h>

#include "DellCanvasTouchDriver.h"
#include "DellCanvasSharedTypes.h"

#define LOG_PREFIX "DellCanvasTouchDriver"
#define MAX_CONTACTS 10
#define COOLTOUCH_MAX_COORD 32767.0
#define DEFAULT_CANVAS_UUID "5E1FC229-965C-4507-9D12-29DDF1605A1D"

struct ContactState {
    bool     active;
    uint32_t id;
    IOFixed  x;
    IOFixed  y;
};

struct DellCanvasTouchDriver_IVars {
    char                         displayUUID[64];
    DellCanvasCalibrationPayload calibration;
    uint64_t                     packetCount;
    ContactState                 prev[MAX_CONTACTS];
};

static inline double clamp01(double v) {
    if (v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return v;
}

static inline IOFixed toIOFixed(double v) {
    return (IOFixed)(v * 65536.0);
}

static inline uint16_t readUInt16LE(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

bool DellCanvasTouchDriver::init() {
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(DellCanvasTouchDriver_IVars, 1);
    if (!ivars) {
        return false;
    }
    strlcpy(ivars->displayUUID, DEFAULT_CANVAS_UUID, sizeof(ivars->displayUUID));
    ivars->calibration.a = 1.0;
    ivars->calibration.b = 0.0;
    ivars->calibration.c = 0.0;
    ivars->calibration.d = 0.0;
    ivars->calibration.e = 1.0;
    ivars->calibration.f = 0.0;
    return true;
}

void DellCanvasTouchDriver::free() {
    IOSafeDeleteNULL(ivars, DellCanvasTouchDriver_IVars, 1);
    super::free();
}

static void populateTouchProperties(OSDictionary *dict, const char *uuid) {
    if (!dict) return;

    if (uuid && uuid[0] != '\0') {
        OSString *uuidStr = OSString::withCString(uuid);
        if (uuidStr) {
            // Set both casing variants so WindowServer / Backboardd find the display binding
            dict->setObject("displayUUID", uuidStr);
            dict->setObject("DisplayUUID", uuidStr);
            uuidStr->release();
        }
    }

    dict->setObject("DisplayIntegrated", kOSBooleanTrue);
    dict->setObject(kIOHIDEventDriverHandlesReport, kOSBooleanTrue);

    // Physical surface dimensions of Dell Canvas 27 (596.7 mm x 335.7 mm) in IOFixed
    OSDictionary *dims = OSDictionary::withCapacity(2);
    if (dims) {
        OSNumber *w = OSNumber::withNumber((uint64_t)toIOFixed(596.7), 32);
        OSNumber *h = OSNumber::withNumber((uint64_t)toIOFixed(335.7), 32);
        if (w) { dims->setObject(kIOHIDWidthKey, w); w->release(); }
        if (h) { dims->setObject(kIOHIDHeightKey, h); h->release(); }
        dict->setObject(kIOHIDSurfaceDimensionsKey, dims);
        dims->release();
    }
}

bool DellCanvasTouchDriver::handleStart(IOService *provider) {
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": handleStart");

    // Check if Info.plist personality supplied a custom default displayUUID
    OSDictionary *props = nullptr;
    if (CopyProperties(&props) == kIOReturnSuccess && props) {
        OSString *plistUUID = OSDynamicCast(OSString, props->getObject("displayUUID"));
        if (plistUUID && plistUUID->getCStringNoCopy()) {
            strlcpy(ivars->displayUUID, plistUUID->getCStringNoCopy(), sizeof(ivars->displayUUID));
        }
        OSSafeReleaseNULL(props);
    }

    if (!super::handleStart(provider)) {
        os_log(OS_LOG_DEFAULT, LOG_PREFIX ": super::handleStart failed");
        return false;
    }

    OSDictionary *serviceProps = OSDictionary::withCapacity(6);
    if (serviceProps) {
        populateTouchProperties(serviceProps, ivars->displayUUID);
        SetProperties(serviceProps, SUPERDISPATCH);
        serviceProps->release();
    }

    return true;
}

bool DellCanvasTouchDriver::postProcessElements(OSDictionary *properties) {
    if (!super::postProcessElements(properties)) {
        return false;
    }
    populateTouchProperties(properties, ivars->displayUUID);
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": postProcessElements bound displayUUID=%{public}s", ivars->displayUUID);
    return true;
}

kern_return_t IMPL(DellCanvasTouchDriver, Start) {
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Start failed 0x%x", ret);
        Stop(provider, SUPERDISPATCH);
        return ret;
    }

    // Publish top-level service properties and register for UserClient connections
    OSDictionary *serviceProps = OSDictionary::withCapacity(6);
    if (serviceProps) {
        populateTouchProperties(serviceProps, ivars->displayUUID);
        SetProperties(serviceProps, SUPERDISPATCH);
        serviceProps->release();
    }

    RegisterService();
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Started successfully (displayUUID=%{public}s)", ivars->displayUUID);
    return kIOReturnSuccess;
}

kern_return_t IMPL(DellCanvasTouchDriver, Stop) {
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Stop");
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t IMPL(DellCanvasTouchDriver, NewUserClient) {
    IOService *client = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &client);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, LOG_PREFIX ": NewUserClient Create failed 0x%x", ret);
        return ret;
    }
    *userClient = OSDynamicCast(IOUserClient, client);
    if (!*userClient) {
        client->release();
        return kIOReturnError;
    }
    return kIOReturnSuccess;
}

kern_return_t DellCanvasTouchDriver::UpdateDisplayUUID(const char *uuid) {
    if (!ivars || !uuid || uuid[0] == '\0') {
        return kIOReturnBadArgument;
    }
    strlcpy(ivars->displayUUID, uuid, sizeof(ivars->displayUUID));

    OSDictionary *props = OSDictionary::withCapacity(4);
    if (props) {
        populateTouchProperties(props, ivars->displayUUID);
        SetProperties(props, SUPERDISPATCH);
        props->release();
    }
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Updated displayUUID=%{public}s", ivars->displayUUID);
    return kIOReturnSuccess;
}

kern_return_t DellCanvasTouchDriver::UpdateCalibration(const DellCanvasCalibrationPayload *cal) {
    if (!ivars || !cal) {
        return kIOReturnBadArgument;
    }
    ivars->calibration = *cal;
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Updated touch affine calibration");
    return kIOReturnSuccess;
}

void DellCanvasTouchDriver::FillStatus(DellCanvasStatusPayload *outStatus) {
    if (!ivars || !outStatus) return;
    memset(outStatus, 0, sizeof(*outStatus));
    outStatus->driverKind = 1; // Touch
    outStatus->highResActive = 0;
    outStatus->packetCount = ivars->packetCount;
    strlcpy(outStatus->displayUUID, ivars->displayUUID, sizeof(outStatus->displayUUID));
}

void DellCanvasTouchDriver::handleReport(uint64_t timestamp,
                                         uint8_t *report,
                                         uint32_t reportLength,
                                         IOHIDReportType type,
                                         uint32_t reportID) {
    if (!ivars || !report || type != kIOHIDReportTypeInput) {
        return;
    }

    // Advanced Silicon CoolTouch (0x2575:0x0204) Report ID 0x01: 54-byte 10-point multi-touch frame
    if (reportID != 0x01 || reportLength < 54) {
        return;
    }

    ivars->packetCount++;

    uint8_t reportedCount = report[53];
    if (reportedCount > MAX_CONTACTS) {
        reportedCount = MAX_CONTACTS;
    }

    // Build current frame contact table indexed by contact ID
    ContactState current[MAX_CONTACTS];
    memset(current, 0, sizeof(current));
    uint32_t currentCount = 0;

    uint32_t scanLimit = (reportedCount > 0) ? reportedCount : MAX_CONTACTS;
    for (uint32_t i = 0; i < scanLimit; i++) {
        uint32_t base = 1 + i * 5;
        uint8_t header = report[base];
        bool tip = (header & 0x01) != 0;
        uint32_t cid = (uint32_t)((header >> 1) & 0x7f);
        uint16_t rawX = readUInt16LE(&report[base + 1]);
        uint16_t rawY = readUInt16LE(&report[base + 3]);

        if (!tip) {
            continue;
        }

        double nx = clamp01((double)rawX / COOLTOUCH_MAX_COORD);
        double ny = clamp01((double)rawY / COOLTOUCH_MAX_COORD);
        double ux = clamp01(ivars->calibration.a * nx + ivars->calibration.b * ny + ivars->calibration.c);
        double uy = clamp01(ivars->calibration.d * nx + ivars->calibration.e * ny + ivars->calibration.f);

        if (currentCount < MAX_CONTACTS) {
            current[currentCount].active = true;
            current[currentCount].id = cid;
            current[currentCount].x = toIOFixed(ux);
            current[currentCount].y = toIOFixed(uy);
            currentCount++;
        }
    }

    // Build IOHIDDigitizerTouchData array containing active contacts + any lifted contacts from previous frame
    IOHIDDigitizerTouchData outTouch[MAX_CONTACTS * 2];
    memset(outTouch, 0, sizeof(outTouch));
    uint32_t outCount = 0;

    // 1. Emit active touches (touch = 1)
    for (uint32_t i = 0; i < currentCount && outCount < MAX_CONTACTS; i++) {
        bool wasActive = false;
        IOFixed prevX = current[i].x;
        IOFixed prevY = current[i].y;

        for (uint32_t p = 0; p < MAX_CONTACTS; p++) {
            if (ivars->prev[p].active && ivars->prev[p].id == current[i].id) {
                wasActive = true;
                prevX = ivars->prev[p].x;
                prevY = ivars->prev[p].y;
                break;
            }
        }

        IOHIDDigitizerTouchData &td = outTouch[outCount++];
        td.identifier      = current[i].id;
        td.x               = current[i].x;
        td.y               = current[i].y;
        td.inRange         = 1;
        td.touch           = 1;
        td.touchValid      = 1;
        td.touchChanged    = wasActive ? 0 : 1;
        td.rangeChanged    = wasActive ? 0 : 1;
        td.positionChanged = (!wasActive || prevX != current[i].x || prevY != current[i].y) ? 1 : 0;
    }

    // 2. Emit lifted touches (touch = 0, touchChanged = 1) for contacts that disappeared
    for (uint32_t p = 0; p < MAX_CONTACTS && outCount < MAX_CONTACTS * 2; p++) {
        if (!ivars->prev[p].active) continue;
        bool stillPresent = false;
        for (uint32_t i = 0; i < currentCount; i++) {
            if (current[i].id == ivars->prev[p].id) {
                stillPresent = true;
                break;
            }
        }
        if (!stillPresent) {
            IOHIDDigitizerTouchData &td = outTouch[outCount++];
            td.identifier      = ivars->prev[p].id;
            td.x               = ivars->prev[p].x;
            td.y               = ivars->prev[p].y;
            td.inRange         = 0;
            td.touch           = 0;
            td.touchValid      = 1;
            td.touchChanged    = 1;
            td.rangeChanged    = 1;
            td.positionChanged = 0;
        }
    }

    // Save current frame as previous
    memcpy(ivars->prev, current, sizeof(ivars->prev));

    if (outCount > 0) {
        dispatchDigitizerTouchEvent(timestamp, outTouch, outCount);
    }
}
