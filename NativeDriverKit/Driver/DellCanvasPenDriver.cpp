#include <os/log.h>
#include <string.h>

#include <DriverKit/DriverKit.h>
#include <DriverKit/OSCollections.h>
#include <DriverKit/OSString.h>
#include <DriverKit/OSNumber.h>
#include <DriverKit/OSBoolean.h>
#include <HIDDriverKit/HIDDriverKit.h>

#include "DellCanvasPenDriver.h"
#include "DellCanvasSharedTypes.h"

#define LOG_PREFIX "DellCanvasPenDriver"
#define DEFAULT_CANVAS_UUID "5E1FC229-965C-4507-9D12-29DDF1605A1D"

struct DellCanvasPenDriver_IVars {
    char                         displayUUID[64];
    DellCanvasCalibrationPayload calibration;
    uint64_t                     packetCount;
};

static inline IOFixed toIOFixed(double v) {
    return (IOFixed)(v * 65536.0);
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

    // Override ISD-V4's boot-mouse PrimaryUsagePage (1:2) to Digitizer Pen (13:2)
    // so macOS binds it via displayUUID to Dell KV2718D just like CoolTouch.
    OSNumber *usagePage = OSNumber::withNumber((uint64_t)kHIDPage_Digitizer, 32);
    OSNumber *usage = OSNumber::withNumber((uint64_t)kHIDUsage_Dig_Pen, 32);
    if (usagePage) { dict->setObject(kIOHIDPrimaryUsagePageKey, usagePage); usagePage->release(); }
    if (usage)     { dict->setObject(kIOHIDPrimaryUsageKey, usage); usage->release(); }

    // Lower tip pressure threshold from Apple's 75% default to 0% so light pen contact clicks & draws immediately
    OSNumber *tipThresh = OSNumber::withNumber((uint64_t)0, 32);
    if (tipThresh) {
        dict->setObject(kIOHIDDigitizerTipThresholdKey, tipThresh);
        tipThresh->release();
    }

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

    OSDictionary *props = nullptr;
    if (CopyProperties(&props) == kIOReturnSuccess && props) {
        OSString *plistUUID = OSDynamicCast(OSString, props->getObject("displayUUID"));
        if (plistUUID && plistUUID->getCStringNoCopy()) {
            strlcpy(ivars->displayUUID, plistUUID->getCStringNoCopy(), sizeof(ivars->displayUUID));
        }
        OSSafeReleaseNULL(props);
    }

    // Set DigitizerTipThreshold=0 BEFORE super::handleStart so IOUserHIDEventDriver::setTipThreshold()
    // does not lock onto Apple's default 75% pressure threshold!
    OSDictionary *preProps = OSDictionary::withCapacity(4);
    if (preProps) {
        populatePenProperties(preProps, ivars->displayUUID);
        SetProperties(preProps, SUPERDISPATCH);
        preProps->release();
    }

    // Delegate element parsing & full native IOHIDDigitizerCollection stylus/click event
    // dispatch to IOUserHIDEventDriver (do NOT set kIOHIDEventDriverHandlesReport).
    // Do NOT send Feature Report 0x02 to ISD-V4 (056a:4200) — it triggers bootloader mode (056a:0094).
    return super::handleStart(provider);
}

bool DellCanvasPenDriver::postProcessElements(OSDictionary *properties) {
    // Populate BEFORE super::postProcessElements so setTipThreshold() sees DigitizerTipThreshold=0
    populatePenProperties(properties, ivars->displayUUID);
    if (!super::postProcessElements(properties)) {
        return false;
    }
    populatePenProperties(properties, ivars->displayUUID);
    os_log(OS_LOG_DEFAULT, LOG_PREFIX ": postProcessElements bound displayUUID=%{public}s", ivars->displayUUID);
    return true;
}

kern_return_t IMPL(DellCanvasPenDriver, Start) {
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Start failed 0x%x", ret);
        Stop(provider, SUPERDISPATCH);
        return ret;
    }

    OSDictionary *serviceProps = OSDictionary::withCapacity(6);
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

    OSDictionary *props = OSDictionary::withCapacity(6);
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
    return kIOReturnSuccess;
}

void DellCanvasPenDriver::FillStatus(DellCanvasStatusPayload *outStatus) {
    if (!ivars || !outStatus) return;
    memset(outStatus, 0, sizeof(*outStatus));
    outStatus->driverKind = 2; // Pen
    outStatus->highResActive = 0;
    outStatus->packetCount = ivars->packetCount;
    strlcpy(outStatus->displayUUID, ivars->displayUUID, sizeof(outStatus->displayUUID));
}

void DellCanvasPenDriver::handleReport(uint64_t timestamp,
                                       uint8_t *report,
                                       uint32_t reportLength,
                                       IOHIDReportType type,
                                       uint32_t reportID) {
    if (!ivars || type != kIOHIDReportTypeInput) {
        return;
    }
    // Ignore legacy boot mouse Report ID 0x01; pass native HID Pen Report ID 0x02 through IOUserHIDEventDriver
    if (reportID == 0x01) {
        return;
    }
    ivars->packetCount++;
    super::handleReport(timestamp, report, reportLength, type, reportID);
}
