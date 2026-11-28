#include <os/log.h>
#include <string.h>
#include <math.h>

#include <DriverKit/DriverKit.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/OSCollections.h>
#include <DriverKit/OSString.h>
#include <DriverKit/OSNumber.h>
#include <DriverKit/OSBoolean.h>
#include <HIDDriverKit/HIDDriverKit.h>

#include "DellCanvasPenDriver.h"
#include "DellCanvasSharedTypes.h"

#define LOG_PREFIX "DellCanvasPenDriver"
#define DEFAULT_CANVAS_UUID "5E1FC229-965C-4507-9D12-29DDF1605A1D"

// Verified from live Dell Canvas 27 Wacom ISD-V4 (0x056a:0x4200) report descriptor
#define ISDV4_STD_MAX_X   29837.0
#define ISDV4_STD_MAX_Y   16783.0
#define ISDV4_HIRES_MAX_X 59674.0
#define ISDV4_HIRES_MAX_Y 33566.0
#define ISDV4_MAX_PRESSURE 4095.0

struct DellCanvasPenDriver_IVars {
    IOHIDInterface              *interface;
    char                         displayUUID[64];
    DellCanvasCalibrationPayload calibration;
    uint64_t                     packetCount;
    bool                         highResActive;

    // Previous stylus state for edge-change flags
    bool                         prevInRange;
    bool                         prevTip;
    IOFixed                      prevX;
    IOFixed                      prevY;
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

bool DellCanvasPenDriver::init() {
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(DellCanvasPenDriver_IVars, 1);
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

void DellCanvasPenDriver::free() {
    OSSafeReleaseNULL(ivars->interface);
    IOSafeDeleteNULL(ivars, DellCanvasPenDriver_IVars, 1);
    super::free();
}

static void populatePenProperties(OSDictionary *dict, const char *uuid) {
    if (!dict) return;

    if (uuid && uuid[0] != '\0') {
        OSString *uuidStr = OSString::withCString(uuid);
        if (uuidStr) {
            dict->setObject("displayUUID", uuidStr);
            dict->setObject("DisplayUUID", uuidStr);
            uuidStr->release();
        }
    }

    dict->setObject("DisplayIntegrated", kOSBooleanTrue);
    dict->setObject(kIOHIDEventDriverHandlesReport, kOSBooleanTrue);

    OSNumber *tipThresh = OSNumber::withNumber((uint64_t)1, 32);
    if (tipThresh) {
        dict->setObject(kIOHIDDigitizerTipThresholdKey, tipThresh);
        tipThresh->release();
    }

    // Override primary usage from boot mouse (0x01:0x02) to Digitizer Pen (0x0D:0x02)
    OSNumber *usagePage = OSNumber::withNumber((uint64_t)kHIDPage_Digitizer, 32);
    OSNumber *usage = OSNumber::withNumber((uint64_t)kHIDUsage_Dig_Pen, 32);
    if (usagePage) { dict->setObject(kIOHIDPrimaryUsagePageKey, usagePage); usagePage->release(); }
    if (usage)     { dict->setObject(kIOHIDPrimaryUsageKey, usage); usage->release(); }

    // Physical surface dimensions of Dell Canvas 27 (596.74 mm x 335.66 mm)
    OSDictionary *dims = OSDictionary::withCapacity(2);
    if (dims) {
        OSNumber *w = OSNumber::withNumber((uint64_t)toIOFixed(596.74), 32);
        OSNumber *h = OSNumber::withNumber((uint64_t)toIOFixed(335.66), 32);
        if (w) { dims->setObject(kIOHIDWidthKey, w); w->release(); }
        if (h) { dims->setObject(kIOHIDHeightKey, h); h->release(); }
        dict->setObject(kIOHIDSurfaceDimensionsKey, dims);
        dims->release();
    }
}

bool DellCanvasPenDriver::handleStart(IOService *provider) {
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": handleStart");

    ivars->interface = OSDynamicCast(IOHIDInterface, provider);
    if (ivars->interface) {
        ivars->interface->retain();
    }

    OSDictionary *props = nullptr;
    if (CopyProperties(&props) == kIOReturnSuccess && props) {
        OSString *plistUUID = OSDynamicCast(OSString, props->getObject("displayUUID"));
        if (plistUUID && plistUUID->getCStringNoCopy()) {
            strlcpy(ivars->displayUUID, plistUUID->getCStringNoCopy(), sizeof(ivars->displayUUID));
        }
        OSSafeReleaseNULL(props);
    }

    // Publish properties BEFORE super::handleStart / registration so HIDEventSystem sees pen usage + displayUUID
    OSDictionary *serviceProps = OSDictionary::withCapacity(8);
    if (serviceProps) {
        populatePenProperties(serviceProps, ivars->displayUUID);
        SetProperties(serviceProps, SUPERDISPATCH);
        serviceProps->release();
    }

    // Switch Wacom ISD-V4 out of boot mouse mode into full pen report mode (Feature Report 0x02 = [0x02, 0x02])
    if (ivars->interface) {
        IOBufferMemoryDescriptor *featBuf = nullptr;
        if (IOBufferMemoryDescriptor::Create(kIOMemoryDirectionOut, 2, 0, &featBuf) == kIOReturnSuccess && featBuf) {
            uint64_t addr = 0;
            uint64_t len = 0;
            if (featBuf->Map(0, 0, 0, 0, &addr, &len) == kIOReturnSuccess && len >= 2) {
                uint8_t *bytes = reinterpret_cast<uint8_t *>(addr);
                bytes[0] = 0x02;
                bytes[1] = 0x02;
                kern_return_t sret = ivars->interface->SetReport(featBuf, kIOHIDReportTypeFeature, 0x02, 0);
                os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Wacom ISD-V4 mode feature report returned 0x%x", sret);
            }
            featBuf->release();
        }
    }

    return super::handleStart(provider);
}

kern_return_t IMPL(DellCanvasPenDriver, Start) {
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Start failed 0x%x", ret);
        Stop(provider, SUPERDISPATCH);
        return ret;
    }

    OSDictionary *serviceProps = OSDictionary::withCapacity(8);
    if (serviceProps) {
        populatePenProperties(serviceProps, ivars->displayUUID);
        SetProperties(serviceProps, SUPERDISPATCH);
        serviceProps->release();
    }

    RegisterService();
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Started successfully (displayUUID=%{public}s)", ivars->displayUUID);
    return kIOReturnSuccess;
}

kern_return_t IMPL(DellCanvasPenDriver, Stop) {
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Stop");
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t IMPL(DellCanvasPenDriver, NewUserClient) {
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

kern_return_t DellCanvasPenDriver::UpdateDisplayUUID(const char *uuid) {
    if (!ivars || !uuid || uuid[0] == '\0') {
        return kIOReturnBadArgument;
    }
    strlcpy(ivars->displayUUID, uuid, sizeof(ivars->displayUUID));

    OSDictionary *props = OSDictionary::withCapacity(8);
    if (props) {
        populatePenProperties(props, ivars->displayUUID);
        SetProperties(props, SUPERDISPATCH);
        props->release();
    }
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Updated displayUUID=%{public}s", ivars->displayUUID);
    return kIOReturnSuccess;
}

kern_return_t DellCanvasPenDriver::UpdateCalibration(const DellCanvasCalibrationPayload *cal) {
    if (!ivars || !cal) {
        return kIOReturnBadArgument;
    }
    ivars->calibration = *cal;
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Updated pen affine calibration");
    return kIOReturnSuccess;
}

void DellCanvasPenDriver::FillStatus(DellCanvasStatusPayload *outStatus) {
    if (!ivars || !outStatus) return;
    memset(outStatus, 0, sizeof(*outStatus));
    outStatus->driverKind = 2; // Pen
    outStatus->highResActive = ivars->highResActive ? 1 : 0;
    outStatus->packetCount = ivars->packetCount;
    strlcpy(outStatus->displayUUID, ivars->displayUUID, sizeof(outStatus->displayUUID));
}

void DellCanvasPenDriver::handleReport(uint64_t timestamp,
                                       uint8_t *report,
                                       uint32_t reportLength,
                                       IOHIDReportType type,
                                       uint32_t reportID) {
    if (!ivars || !report || type != kIOHIDReportTypeInput || reportLength < 13) {
        return;
    }

    double maxX = 0.0;
    double maxY = 0.0;
    if (reportID == 0x02) {
        maxX = ISDV4_STD_MAX_X;
        maxY = ISDV4_STD_MAX_Y;
    } else if (reportID == 0x11) {
        maxX = ISDV4_HIRES_MAX_X;
        maxY = ISDV4_HIRES_MAX_Y;
        ivars->highResActive = true;
    } else {
        // Ignore Report ID 0x01 legacy boot mouse packets
        return;
    }

    ivars->packetCount++;

    uint8_t flags = report[1];
    bool tipSwitch     = (flags & 0x01) != 0;
    bool barrelSwitch1 = (flags & 0x02) != 0;
    bool eraser        = (flags & 0x04) != 0;
    bool invert        = (flags & 0x08) != 0;
    bool barrelSwitch2 = (flags & 0x10) != 0;
    bool inRange       = (flags & 0x20) != 0;

    uint16_t rawX        = readUInt16LE(&report[2]);
    uint16_t rawY        = readUInt16LE(&report[4]);
    uint16_t rawPressure = readUInt16LE(&report[6]);
    int16_t  rawTiltX    = (int16_t)readUInt16LE(&report[9]);
    int16_t  rawTiltY    = (int16_t)readUInt16LE(&report[11]);

    double nx = clamp01((double)rawX / maxX);
    double ny = clamp01((double)rawY / maxY);
    double ux = clamp01(ivars->calibration.a * nx + ivars->calibration.b * ny + ivars->calibration.c);
    double uy = clamp01(ivars->calibration.d * nx + ivars->calibration.e * ny + ivars->calibration.f);

    double pressure = clamp01((double)rawPressure / ISDV4_MAX_PRESSURE);
    // Wacom tilt is in hundredths of a degree (-9000..+9000 -> -90.0..+90.0 deg)
    double tiltXDeg = (double)rawTiltX / 100.0;
    double tiltYDeg = (double)rawTiltY / 100.0;

    IOFixed fx = toIOFixed(ux);
    IOFixed fy = toIOFixed(uy);
    bool touching = tipSwitch || eraser;

    IOHIDDigitizerStylusData stylus;
    memset(&stylus, 0, sizeof(stylus));
    stylus.identifier      = 1;
    stylus.x               = fx;
    stylus.y               = fy;
    stylus.tipPressure     = touching ? toIOFixed(pressure) : 0;
    stylus.barrelPressure  = 0;
    stylus.tiltX           = toIOFixed(tiltXDeg);
    stylus.tiltY           = toIOFixed(tiltYDeg);
    stylus.twist           = 0;
    stylus.pointerType     = (invert || eraser) ? 3 : 1; // 1 = Pen, 3 = Eraser
    stylus.effect          = barrelSwitch2 ? 1 : 0;
    stylus.uniqueID        = 0x056a4200ULL;

    stylus.inRange         = inRange ? 1 : 0;
    stylus.tip             = tipSwitch ? 1 : 0;
    stylus.barrelSwitch    = (barrelSwitch1 || barrelSwitch2) ? 1 : 0;
    stylus.invert          = invert ? 1 : 0;
    stylus.eraser          = eraser ? 1 : 0;

    stylus.rangeChanged    = (inRange != ivars->prevInRange) ? 1 : 0;
    stylus.tipChanged      = (touching != ivars->prevTip) ? 1 : 0;
    stylus.positionChanged = (fx != ivars->prevX || fy != ivars->prevY) ? 1 : 0;

    ivars->prevInRange = inRange;
    ivars->prevTip     = touching;
    ivars->prevX       = fx;
    ivars->prevY       = fy;

    dispatchDigitizerStylusEvent(timestamp, &stylus);
}
