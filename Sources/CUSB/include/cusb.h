#ifndef CUSB_H
#define CUSB_H

#include <stdint.h>
#include <IOKit/IOKitLib.h>

/// Opaque handle to an IOUSBLib device interface. The device is NOT opened
/// (no USBDeviceOpen) and no interface is claimed, so the system UVC driver and
/// any app streaming video keep working.
typedef struct cusb_device cusb_device;

/// Create a handle for an IOUSBHostDevice service. Returns NULL on failure and
/// stores the kern_return_t in *err (if err is non-NULL).
cusb_device *cusb_create(io_service_t service, int32_t *err);

/// Endpoint-0 control transfer. Returns a kern_return_t (0 = success).
/// *transferred receives the number of bytes moved.
int32_t cusb_control(cusb_device *dev, uint8_t bmRequestType, uint8_t bRequest,
                     uint16_t wValue, uint16_t wIndex, void *data, uint16_t wLength,
                     uint32_t timeoutMs, uint32_t *transferred);

void cusb_destroy(cusb_device *dev);

#endif
