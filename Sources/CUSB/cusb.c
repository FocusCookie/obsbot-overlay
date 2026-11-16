#include "cusb.h"
#include <stdlib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

struct cusb_device {
    IOUSBDeviceInterface650 **intf;
};

cusb_device *cusb_create(io_service_t service, int32_t *err) {
    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID,
                                                         kIOCFPlugInInterfaceID, &plug, &score);
    if (kr != KERN_SUCCESS || plug == NULL) {
        if (err) *err = kr ? kr : -1;
        return NULL;
    }
    IOUSBDeviceInterface650 **intf = NULL;
    HRESULT hr = (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID650), (LPVOID *)&intf);
    (*plug)->Release(plug);
    if (hr != S_OK || intf == NULL) {
        if (err) *err = (int32_t)hr ? (int32_t)hr : -2;
        return NULL;
    }
    cusb_device *dev = calloc(1, sizeof *dev);
    dev->intf = intf;
    if (err) *err = 0;
    return dev;
}

int32_t cusb_control(cusb_device *dev, uint8_t bmRequestType, uint8_t bRequest,
                     uint16_t wValue, uint16_t wIndex, void *data, uint16_t wLength,
                     uint32_t timeoutMs, uint32_t *transferred) {
    if (!dev || !dev->intf) return -3;
    IOUSBDevRequestTO req = {0};
    req.bmRequestType = bmRequestType;
    req.bRequest = bRequest;
    req.wValue = wValue;
    req.wIndex = wIndex;
    req.wLength = wLength;
    req.pData = data;
    req.noDataTimeout = timeoutMs;
    req.completionTimeout = timeoutMs;
    kern_return_t kr = (*dev->intf)->DeviceRequestTO(dev->intf, &req);
    if (transferred) *transferred = req.wLenDone;
    return kr;
}

void cusb_destroy(cusb_device *dev) {
    if (!dev) return;
    if (dev->intf) (*dev->intf)->Release(dev->intf);
    free(dev);
}
