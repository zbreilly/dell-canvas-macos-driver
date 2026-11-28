#include <os/log.h>
#include <string.h>

#include <DriverKit/DriverKit.h>
#include <DriverKit/OSData.h>

#include "DellCanvasUserClient.h"
#include "DellCanvasTouchDriver.h"
#include "DellCanvasPenDriver.h"
#include "DellCanvasSharedTypes.h"

#define LOG_PREFIX "DellCanvasUserClient"

struct DellCanvasUserClient_IVars {
    DellCanvasTouchDriver *touchDriver;
    DellCanvasPenDriver   *penDriver;
};

bool DellCanvasUserClient::init() {
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(DellCanvasUserClient_IVars, 1);
    return ivars != nullptr;
}

void DellCanvasUserClient::free() {
    if (ivars) {
        OSSafeReleaseNULL(ivars->touchDriver);
        OSSafeReleaseNULL(ivars->penDriver);
        IOSafeDeleteNULL(ivars, DellCanvasUserClient_IVars, 1);
    }
    super::free();
}

kern_return_t IMPL(DellCanvasUserClient, Start) {
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        return ret;
    }

    ivars->touchDriver = OSDynamicCast(DellCanvasTouchDriver, provider);
    if (ivars->touchDriver) {
        ivars->touchDriver->retain();
    }
    ivars->penDriver = OSDynamicCast(DellCanvasPenDriver, provider);
    if (ivars->penDriver) {
        ivars->penDriver->retain();
    }

    if (!ivars->touchDriver && !ivars->penDriver) {
        os_log(OS_LOG_DEFAULT, LOG_PREFIX ": Start failed — unexpected provider class");
        Stop(provider, SUPERDISPATCH);
        return kIOReturnBadArgument;
    }
    return kIOReturnSuccess;
}

kern_return_t IMPL(DellCanvasUserClient, Stop) {
    if (ivars) {
        OSSafeReleaseNULL(ivars->touchDriver);
        OSSafeReleaseNULL(ivars->penDriver);
    }
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t DellCanvasUserClient::ExternalMethod(
    uint64_t selector,
    IOUserClientMethodArguments *arguments,
    const IOUserClientMethodDispatch *dispatch,
    OSObject *target,
    void *reference)
{
    if (!ivars || !arguments) {
        return kIOReturnBadArgument;
    }

    switch (selector) {
        case kDellCanvasSelectorSetDisplayUUID: {
            if (!arguments->structureInput ||
                arguments->structureInput->getLength() < sizeof(DellCanvasDisplayUUIDPayload)) {
                return kIOReturnBadArgument;
            }
            const auto *payload = reinterpret_cast<const DellCanvasDisplayUUIDPayload *>(
                arguments->structureInput->getBytesNoCopy());
            char safeUUID[64];
            memcpy(safeUUID, payload->uuid, sizeof(safeUUID));
            safeUUID[63] = '\0';

            if (ivars->touchDriver) return ivars->touchDriver->UpdateDisplayUUID(safeUUID);
            if (ivars->penDriver)   return ivars->penDriver->UpdateDisplayUUID(safeUUID);
            return kIOReturnNotReady;
        }

        case kDellCanvasSelectorSetCalibration: {
            if (!arguments->structureInput ||
                arguments->structureInput->getLength() < sizeof(DellCanvasCalibrationPayload)) {
                return kIOReturnBadArgument;
            }
            const auto *cal = reinterpret_cast<const DellCanvasCalibrationPayload *>(
                arguments->structureInput->getBytesNoCopy());
            if (ivars->touchDriver) return ivars->touchDriver->UpdateCalibration(cal);
            if (ivars->penDriver)   return ivars->penDriver->UpdateCalibration(cal);
            return kIOReturnNotReady;
        }

        case kDellCanvasSelectorGetStatus: {
            DellCanvasStatusPayload status;
            memset(&status, 0, sizeof(status));
            if (ivars->touchDriver) {
                ivars->touchDriver->FillStatus(&status);
            } else if (ivars->penDriver) {
                ivars->penDriver->FillStatus(&status);
            } else {
                return kIOReturnNotReady;
            }
            arguments->structureOutput = OSData::withBytes(&status, sizeof(status));
            return arguments->structureOutput ? kIOReturnSuccess : kIOReturnNoMemory;
        }

        default:
            return super::ExternalMethod(selector, arguments, dispatch, target, reference);
    }
}
