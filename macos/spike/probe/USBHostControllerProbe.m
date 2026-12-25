// Minimal probe for the IOUSBHostControllerInterface entitlement gate.
//
// Uses only the public IOUSBHost framework. It attempts to instantiate a
// user-mode USB host controller with the capabilities shown in Apple's
// IOUSBHostControllerInterface.h header, reports whether the kernel accepted
// the user client, and immediately destroys it. It does not attach or claim
// any real USB device and does not perform any USB traffic.

#import <Foundation/Foundation.h>
#import <IOUSBHost/IOUSBHostControllerInterface.h>

int main(int argc, const char *argv[])
{
    @autoreleasepool
    {
        // Capability values from the example in IOUSBHostControllerInterface.h:
        // one port, 2 second command timeout, 4ms connection latency, 4ms rate.
        const IOUSBHostCIMessage controllerCapabilities = {
            .control = (IOUSBHostCIMessageTypeControllerCapabilities << IOUSBHostCIMessageControlTypePhase)
                     | IOUSBHostCIMessageControlNoResponse
                     | IOUSBHostCIMessageControlValid
                     | (1 << IOUSBHostCICapabilitiesMessageControlPortCountPhase),
            .data0 = (1 << IOUSBHostCICapabilitiesMessageData0CommandTimeoutThresholdPhase)
                   | (2 << IOUSBHostCICapabilitiesMessageData0ConnectionLatencyPhase),
            .data1 = 0
        };

        const IOUSBHostCIMessage portCapabilities = {
            .control = (IOUSBHostCIMessageTypePortCapabilities << IOUSBHostCIMessageControlTypePhase)
                     | IOUSBHostCIMessageControlNoResponse
                     | IOUSBHostCIMessageControlValid
                     | (1 << IOUSBHostCIPortCapabilitiesMessageControlPortNumberPhase)
                     | (0 << IOUSBHostCIPortCapabilitiesMessageControlConnectorTypePhase),
            .data0 = ((907 / 8) << IOUSBHostCIPortCapabilitiesMessageData0MaxPowerPhase),
            .data1 = 0
        };

        NSMutableData *capabilities = [[NSMutableData alloc] initWithBytes:&controllerCapabilities
                                                                   length:sizeof(controllerCapabilities)];
        [capabilities appendBytes:&portCapabilities length:sizeof(portCapabilities)];

        NSError *error = nil;
        IOUSBHostControllerInterfaceCommandHandler commandHandler =
            ^(IOUSBHostControllerInterface *controller, IOUSBHostCIMessage command) {
                (void)controller;
                (void)command;
            };
        IOUSBHostControllerInterfaceDoorbellHandler doorbellHandler =
            ^(IOUSBHostControllerInterface *controller, IOUSBHostCIDoorbell *doorbellArray, uint32_t doorbellCount) {
                (void)controller;
                (void)doorbellArray;
                (void)doorbellCount;
            };

        IOUSBHostControllerInterface *controller =
            [[IOUSBHostControllerInterface alloc] initWithCapabilities:capabilities
                                                                 queue:nil
                                                       interruptRateHz:1000
                                                                 error:&error
                                                        commandHandler:commandHandler
                                                       doorbellHandler:doorbellHandler
                                                       interestHandler:nil];

        if (controller == nil) {
            fprintf(stderr, "controller=nil\n");
            if (error != nil) {
                fprintf(stderr, "error domain=%s code=%ld description=%s\n",
                        error.domain.UTF8String,
                        (long)error.code,
                        error.localizedDescription.UTF8String);
            } else {
                fprintf(stderr, "error=nil\n");
            }
            return 1;
        }

        printf("controller=created uuid=%s\n", controller.uuid.UUIDString.UTF8String);
        [controller destroy];
        printf("controller=destroyed\n");
        return 0;
    }
}
