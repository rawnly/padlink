// PadLink Share AccessoryAccess feasibility probe.
//
// A tiny regular Dock app (no LSUIElement) that uses the public
// AccessoryAccess and IOUSBHost frameworks to test whether a Developer ID,
// hardened-runtime build with com.apple.developer.accessory-access.usb can
// register a listener for one exact VID/PID (Steam Controller Puck
// 28de:1304), receive a consenting attached puck, and explicitly open it,
// read harmless cached descriptors, and close it.
//
// Nothing is registered or opened at launch or automatically: registration,
// open/read/close, and the optional interface/pipe/GET_DESCRIPTOR test are
// three separate user button actions. The third action opens and closes the
// same accessory itself and sends exactly one standard IN GET_DESCRIPTOR
// request; it never writes to the device, selects a configuration, resets,
// changes alternate settings, or uses root/private APIs.

#import <AppKit/AppKit.h>
#import <AccessoryAccess/AccessoryAccess.h>
#import <IOKit/IOKitLib.h>
#import <IOUSBHost/AppleUSBDescriptorParsing.h>
#import <IOUSBHost/IOUSBHostDevice.h>
#import <IOUSBHost/IOUSBHostInterface.h>
#import <IOUSBHost/IOUSBHostPipe.h>

#include <string.h>

static const uint16_t kSteamVendorID = 0x28DE;
static const uint16_t kSteamPuckProductID = 0x1304;
static const NSUInteger kMinimumDeviceDescriptorLength = 18;
static const NSTimeInterval kInterfaceTestRequestTimeout = 2.0;

static void ProbeLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

static void ProbeLog(NSString *format, ...)
{
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSLog(@"[share-probe] %@", message);
}

static NSString *ProbeErrorDescription(NSError *error)
{
    if (error == nil) {
        return @"none";
    }
    NSString *reason = error.localizedFailureReason;
    if (reason.length > 0) {
        return [NSString stringWithFormat:@"domain=%@ code=%ld description=%@ reason=%@",
                error.domain, (long)error.code, error.localizedDescription, reason];
    }
    return [NSString stringWithFormat:@"domain=%@ code=%ld description=%@",
            error.domain, (long)error.code, error.localizedDescription];
}

// Returns the USB device descriptor fields used to enforce the exact selector.
// Reads only the cached descriptor data supplied by AccessoryAccess; this is
// not a USB transfer or a device claim.
static NSDictionary<NSString *, NSNumber *> *ProbeDeviceDescriptorFields(NSData *data)
{
    if (data.length < kMinimumDeviceDescriptorLength) {
        return nil;
    }
    const uint8_t *bytes = data.bytes;
    if (bytes[0] < kMinimumDeviceDescriptorLength || bytes[1] != 0x01) {
        return nil;
    }
    uint16_t vendorID = (uint16_t)(bytes[8] | (bytes[9] << 8));
    uint16_t productID = (uint16_t)(bytes[10] | (bytes[11] << 8));
    uint16_t bcdDevice = (uint16_t)(bytes[12] | (bytes[13] << 8));
    return @{
        @"vendorID": @(vendorID),
        @"productID": @(productID),
        @"bcdDevice": @(bcdDevice),
        @"deviceClass": @(bytes[4]),
        @"deviceSubclass": @(bytes[5]),
        @"deviceProtocol": @(bytes[6]),
        @"length": @(data.length),
    };
}

static NSString *ProbeDescriptorText(NSDictionary<NSString *, NSNumber *> *fields)
{
    if (fields == nil) {
        return @"unavailable";
    }
    return [NSString stringWithFormat:@"vid=0x%04X pid=0x%04X bcdDevice=0x%04X class=0x%02X subclass=0x%02X protocol=0x%02X length=%u",
            fields[@"vendorID"].unsignedShortValue,
            fields[@"productID"].unsignedShortValue,
            fields[@"bcdDevice"].unsignedShortValue,
            fields[@"deviceClass"].unsignedShortValue,
            fields[@"deviceSubclass"].unsignedShortValue,
            fields[@"deviceProtocol"].unsignedShortValue,
            fields[@"length"].unsignedIntValue];
}

static BOOL ProbeFieldsMatchPuck(NSDictionary<NSString *, NSNumber *> *fields)
{
    return fields != nil
        && fields[@"vendorID"].unsignedShortValue == kSteamVendorID
        && fields[@"productID"].unsignedShortValue == kSteamPuckProductID;
}

// Describes only the currently cached configuration descriptor. Never calls
// configureWithValue:, resetWithError:, sendDeviceRequest:, or any pipe API.
static NSString *ProbeConfigurationText(const IOUSBConfigurationDescriptor *descriptor)
{
    if (descriptor == NULL) {
        return @"none";
    }
    const uint8_t *bytes = (const uint8_t *)descriptor;
    if (bytes[0] < 9 || bytes[1] != 0x02) {
        return @"unexpected-descriptor";
    }
    uint16_t totalLength = (uint16_t)(bytes[2] | (bytes[3] << 8));
    return [NSString stringWithFormat:@"value=%u interfaces=%u totalLength=%u",
            bytes[5], bytes[4], totalLength];
}

static NSDictionary<NSString *, id> *ProbeCreateMatchingDictionary(void)
{
    // macOS 27.0 rejects IOUSBHostDevice's matching dictionary in
    // AAUSBAccessoryMatchingCriteria (FB24018643). The legacy IOUSBDevice
    // provider dictionary is accepted while still matching exact VID/PID.
    return @{
        @"IOProviderClass": @"IOUSBDevice",
        @"idVendor": @(kSteamVendorID),
        @"idProduct": @(kSteamPuckProductID),
    };
}

static AAUSBAccessoryMatchingCriteria *ProbeCreateMatchingCriteria(void)
{
    NSDictionary<NSString *, id> *matching = ProbeCreateMatchingDictionary();
    if (matching == nil) {
        return nil;
    }
    // This initializer talks to the AccessoryAccess service; without the
    // entitlement it returns nil (the framework has no error out-parameter).
    return [[AAUSBAccessoryMatchingCriteria alloc] initWithDeviceMatchingDictionary:matching];
}

static NSNumber *ProbeRegistryNumber(io_registry_entry_t entry, CFStringRef key)
{
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (value == NULL) {
        return nil;
    }
    id object = (__bridge_transfer id)value;
    if (![object isKindOfClass:[NSNumber class]]) {
        return nil;
    }
    return (NSNumber *)object;
}

static NSString *ProbeEndpointTypeText(uint8_t type)
{
    switch (type) {
        case kIOUSBEndpointTypeControl:
            return @"control";
        case kIOUSBEndpointTypeIsochronous:
            return @"isochronous";
        case kIOUSBEndpointTypeBulk:
            return @"bulk";
        case kIOUSBEndpointTypeInterrupt:
            return @"interrupt";
        default:
            return [NSString stringWithFormat:@"unknown(0x%02X)", (unsigned int)type];
    }
}

// Closes on the main queue like the original Open button; the completion is
// invoked back on the main queue.
static void ProbeCloseAccessory(AAUSBAccessory *accessory, void (^completion)(BOOL closed, NSError *closeError))
{
    dispatch_async(dispatch_get_main_queue(), ^{
        ProbeLog(@"close=request registryID=%llu", accessory.registryID);
        [accessory closeWithCompletionHandler:^(NSError *closeError) {
            BOOL closed = (closeError == nil);
            ProbeLog(@"close=%@ registryID=%llu error=%@",
                     closed ? @"ok" : @"failed", accessory.registryID, ProbeErrorDescription(closeError));
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(closed, closeError);
            });
        }];
    });
}

typedef struct {
    NSUInteger registryChildren;
    NSUInteger interfaceServices;
    NSUInteger interfacesOk;
    NSUInteger interfacesFailed;
    NSUInteger interfacesSkipped;
    NSUInteger pipesOk;
    NSUInteger pipesFailed;
    BOOL requestSucceeded;
    NSUInteger requestBytesTransferred;
} ProbeInterfaceTestResult;

static void ProbeSendDeviceDescriptorRequest(IOUSBHostDevice *device, ProbeInterfaceTestResult *result)
{
    IOUSBDeviceRequest request = {0};
    request.bmRequestType = IOUSBHostDeviceRequestType(kIOUSBDeviceRequestDirectionValueIn,
                                                       kIOUSBDeviceRequestTypeValueStandard,
                                                       kIOUSBDeviceRequestRecipientValueDevice);
    request.bRequest = kIOUSBDeviceRequestGetDescriptor;
    request.wValue = (uint16_t)(kIOUSBDescriptorTypeDevice << 8);
    request.wIndex = 0;
    request.wLength = (uint16_t)kIOUSBDescriptorSizeDevice;

    ProbeLog(@"interfaces-test=request type=GET_DESCRIPTOR recipient=device descriptorType=device index=0 bmRequestType=0x%02X bRequest=%u wValue=0x%04X wIndex=0x%04X wLength=%u timeout=%.1fs",
             (unsigned int)request.bmRequestType,
             (unsigned int)request.bRequest,
             (unsigned int)request.wValue,
             (unsigned int)request.wIndex,
             (unsigned int)request.wLength,
             kInterfaceTestRequestTimeout);

    NSMutableData *responseData = [NSMutableData dataWithLength:kIOUSBDescriptorSizeDevice];
    NSUInteger bytesTransferred = 0;
    NSError *requestError = nil;
    BOOL ok = [device sendDeviceRequest:request
                                   data:responseData
                       bytesTransferred:&bytesTransferred
                      completionTimeout:kInterfaceTestRequestTimeout
                                  error:&requestError];
    result->requestSucceeded = ok;
    result->requestBytesTransferred = bytesTransferred;
    if (!ok) {
        ProbeLog(@"interfaces-test=request-failed bytesTransferred=%lu error=%@",
                 (unsigned long)bytesTransferred,
                 requestError != nil ? ProbeErrorDescription(requestError) : @"none (sendDeviceRequest returned NO)");
        return;
    }

    NSUInteger receivedLength = MIN(bytesTransferred, responseData.length);
    NSData *received = [responseData subdataWithRange:NSMakeRange(0, receivedLength)];
    NSDictionary<NSString *, NSNumber *> *fields = ProbeDeviceDescriptorFields(received);
    if (fields != nil) {
        ProbeLog(@"interfaces-test=request-ok bytesTransferred=%lu descriptor=%@ matches=%s data=%@",
                 (unsigned long)bytesTransferred,
                 ProbeDescriptorText(fields),
                 ProbeFieldsMatchPuck(fields) ? "true" : "false",
                 received);
    } else {
        ProbeLog(@"interfaces-test=request-ok bytesTransferred=%lu descriptor=unavailable data=%@",
                 (unsigned long)bytesTransferred, received);
    }
}

// Walks direct IOUSBHostInterface children of the opened IOUSBHostDevice,
// creates an interface user client for every alt-0 interface, copies a pipe
// for each non-control endpoint, and holds them all alive while one standard
// GET_DESCRIPTOR request runs. No configuration/reset/alternate-setting or
// data-pipe I/O is issued; cleanup happens when this function returns, before
// the caller closes the accessory.
static void ProbeRunInterfaceTest(IOUSBHostDevice *device, ProbeInterfaceTestResult *result)
{
    memset(result, 0, sizeof(*result));
    ProbeLog(@"interfaces-test=config %@", ProbeConfigurationText(device.configurationDescriptor));
    ProbeLog(@"interfaces-test=discovery plane=IOService recursive=false");

    NSMutableArray<IOUSBHostInterface *> *interfaces = [NSMutableArray array];
    NSMutableArray<IOUSBHostPipe *> *pipes = [NSMutableArray array];

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IORegistryEntryCreateIterator(device.ioService, kIOServicePlane, 0, &iterator);
    if (kr != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
        ProbeLog(@"interfaces-test=discovery-failed plane=IOService kr=0x%X", (unsigned int)kr);
    } else {
        io_object_t child = IO_OBJECT_NULL;
        while ((child = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
            result->registryChildren++;
            if (!IOObjectConformsTo(child, "IOUSBHostInterface")) {
                IOObjectRelease(child);
                continue;
            }
            result->interfaceServices++;

            NSNumber *numberValue = ProbeRegistryNumber(child, CFSTR("bInterfaceNumber"));
            NSNumber *alternateValue = ProbeRegistryNumber(child, CFSTR("bAlternateSetting"));
            NSString *numberText = numberValue != nil
                ? [NSString stringWithFormat:@"%u", numberValue.unsignedIntValue]
                : @"unknown";
            NSString *alternateText = alternateValue != nil
                ? [NSString stringWithFormat:@"%u", alternateValue.unsignedIntValue]
                : @"unknown";
            if (alternateValue != nil && alternateValue.unsignedIntValue != 0) {
                result->interfacesSkipped++;
                ProbeLog(@"interfaces-test=iface-skip number=%@ alt=%@ reason=alternate-setting",
                         numberText, alternateText);
                IOObjectRelease(child);
                continue;
            }

            NSError *initError = nil;
            IOUSBHostInterface *hostInterface = [[IOUSBHostInterface alloc] initWithIOService:child
                                                                                     options:IOUSBHostObjectInitOptionsNone
                                                                                       queue:nil
                                                                                       error:&initError
                                                                             interestHandler:nil];
            IOObjectRelease(child);
            if (hostInterface == nil) {
                result->interfacesFailed++;
                ProbeLog(@"interfaces-test=iface-failed number=%@ alt=%@ error=%@",
                         numberText, alternateText,
                         initError != nil ? ProbeErrorDescription(initError) : @"none (init returned nil)");
                continue;
            }

            const IOUSBInterfaceDescriptor *interfaceDescriptor = hostInterface.interfaceDescriptor;
            if (interfaceDescriptor == NULL || interfaceDescriptor->bDescriptorType != kIOUSBDescriptorTypeInterface) {
                result->interfacesFailed++;
                ProbeLog(@"interfaces-test=iface-failed number=%@ error=descriptor-unavailable", numberText);
                [hostInterface destroy];
                continue;
            }
            if (interfaceDescriptor->bAlternateSetting != 0) {
                result->interfacesSkipped++;
                ProbeLog(@"interfaces-test=iface-skip number=%u alt=%u reason=alternate-setting",
                         (unsigned int)interfaceDescriptor->bInterfaceNumber,
                         (unsigned int)interfaceDescriptor->bAlternateSetting);
                [hostInterface destroy];
                continue;
            }

            result->interfacesOk++;
            [interfaces addObject:hostInterface];
            ProbeLog(@"interfaces-test=iface-ok number=%u alt=%u class=0x%02X subclass=0x%02X protocol=0x%02X endpoints=%u",
                     (unsigned int)interfaceDescriptor->bInterfaceNumber,
                     (unsigned int)interfaceDescriptor->bAlternateSetting,
                     (unsigned int)interfaceDescriptor->bInterfaceClass,
                     (unsigned int)interfaceDescriptor->bInterfaceSubClass,
                     (unsigned int)interfaceDescriptor->bInterfaceProtocol,
                     (unsigned int)interfaceDescriptor->bNumEndpoints);

            const IOUSBConfigurationDescriptor *configurationDescriptor = hostInterface.configurationDescriptor;
            if (configurationDescriptor == NULL) {
                ProbeLog(@"interfaces-test=pipes-skip number=%u reason=no-configuration-descriptor",
                         (unsigned int)interfaceDescriptor->bInterfaceNumber);
                continue;
            }

            const IOUSBEndpointDescriptor *endpointDescriptor = NULL;
            while ((endpointDescriptor = IOUSBGetNextEndpointDescriptor(configurationDescriptor,
                                                                        interfaceDescriptor,
                                                                        (const IOUSBDescriptorHeader *)endpointDescriptor)) != NULL) {
                uint8_t address = IOUSBGetEndpointAddress(endpointDescriptor);
                uint8_t type = IOUSBGetEndpointType(endpointDescriptor);
                NSString *typeText = ProbeEndpointTypeText(type);
                uint16_t maxPacket = endpointDescriptor->wMaxPacketSize;
                if (address == 0 || type == kIOUSBEndpointTypeControl) {
                    ProbeLog(@"interfaces-test=pipe-skip number=%u endpoint=0x%02X type=%@ reason=control-endpoint",
                             (unsigned int)interfaceDescriptor->bInterfaceNumber,
                             (unsigned int)address, typeText);
                    continue;
                }
                NSError *pipeError = nil;
                IOUSBHostPipe *pipe = [hostInterface copyPipeWithAddress:address error:&pipeError];
                if (pipe == nil) {
                    result->pipesFailed++;
                    ProbeLog(@"interfaces-test=pipe-failed number=%u endpoint=0x%02X type=%@ maxPacket=%u error=%@",
                             (unsigned int)interfaceDescriptor->bInterfaceNumber,
                             (unsigned int)address, typeText, (unsigned int)maxPacket,
                             pipeError != nil ? ProbeErrorDescription(pipeError) : @"none (copyPipe returned nil)");
                    continue;
                }
                result->pipesOk++;
                [pipes addObject:pipe];
                ProbeLog(@"interfaces-test=pipe-ok number=%u endpoint=0x%02X type=%@ maxPacket=%u",
                         (unsigned int)interfaceDescriptor->bInterfaceNumber,
                         (unsigned int)address, typeText, (unsigned int)maxPacket);
            }
        }
        IOObjectRelease(iterator);
    }

    ProbeSendDeviceDescriptorRequest(device, result);
    ProbeLog(@"interfaces-test=summary children=%lu interfaceServices=%lu ifaceOk=%lu ifaceFailed=%lu ifaceSkipped=%lu pipesOk=%lu pipesFailed=%lu request=%s bytes=%lu",
             (unsigned long)result->registryChildren,
             (unsigned long)result->interfaceServices,
             (unsigned long)result->interfacesOk,
             (unsigned long)result->interfacesFailed,
             (unsigned long)result->interfacesSkipped,
             (unsigned long)result->pipesOk,
             (unsigned long)result->pipesFailed,
             result->requestSucceeded ? "ok" : "failed",
             (unsigned long)result->requestBytesTransferred);
    // Touch the arrays after the request so the interface user clients and
    // pipes remain alive until the control request completes; they are
    // released when this helper returns.
    ProbeLog(@"interfaces-test=held ifaces=%lu pipes=%lu",
             (unsigned long)interfaces.count, (unsigned long)pipes.count);
}

@interface ProbeAppDelegate : NSObject <NSApplicationDelegate, AAUSBAccessoryListener>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSPopUpButton *accessoryPopup;
@property (nonatomic, strong) NSButton *registerButton;
@property (nonatomic, strong) NSButton *openButton;
@property (nonatomic, strong) NSButton *testInterfacesButton;
@property (nonatomic, strong) NSMutableArray<AAUSBAccessory *> *accessories;
@property (nonatomic) BOOL registered;
@property (nonatomic) BOOL opening;
@end

@implementation ProbeAppDelegate

- (instancetype)init
{
    self = [super init];
    if (self != nil) {
        _accessories = [NSMutableArray array];
    }
    return self;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    (void)notification;
    [self buildWindow];
    // Intentionally no AccessoryAccess call here: registration requires the
    // explicit "Register listener" button and open requires a second click.
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender
{
    (void)sender;
    return YES;
}

- (void)buildWindow
{
    NSRect frame = NSMakeRect(0, 0, 620, 440);
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:(NSWindowStyleMaskTitled
                                                         | NSWindowStyleMaskClosable
                                                         | NSWindowStyleMaskMiniaturizable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"PadLink Share Probe";
    [self.window center];

    NSTextField *title = [NSTextField labelWithString:@"AccessoryAccess USB share probe (Steam Controller Puck 28DE:1304)"];
    title.font = [NSFont boldSystemFontOfSize:14.0];

    NSTextField *explanation = [NSTextField wrappingLabelWithString:
        @"Regular Dock app. Registering asks macOS AccessoryAccess for consent and listens only for exact VID 0x28DE / PID 0x1304. "
         "After registration, assign the puck to this app from the menu bar accessories menu. "
         "Button 2 opens, reads cached descriptors, and closes. Button 3 opens, creates interface and pipe objects for alt-0 interfaces, sends one standard GET_DESCRIPTOR request, logs the result, and closes."];
    explanation.maximumNumberOfLines = 0;

    self.statusLabel = [NSTextField wrappingLabelWithString:
        @"Idle. No listener registered; no USB access requested."];
    self.statusLabel.maximumNumberOfLines = 0;

    self.accessoryPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.accessoryPopup addItemWithTitle:@"No matching accessory — click Register listener first"];
    self.accessoryPopup.enabled = NO;

    self.registerButton = [NSButton buttonWithTitle:@"1. Register listener (28DE:1304)"
                                             target:self
                                             action:@selector(registerClicked:)];
    self.openButton = [NSButton buttonWithTitle:@"2. Open selected, read descriptor & close"
                                         target:self
                                         action:@selector(openClicked:)];
    self.openButton.enabled = NO;
    self.testInterfacesButton = [NSButton buttonWithTitle:@"3. Test interfaces & request (open, pipes, GET_DESCRIPTOR, close)"
                                                   target:self
                                                   action:@selector(testInterfacesClicked:)];
    self.testInterfacesButton.enabled = NO;

    NSStackView *stack = [NSStackView stackViewWithViews:@[
        title, explanation, self.statusLabel, self.accessoryPopup, self.registerButton, self.openButton, self.testInterfacesButton
    ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 12.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.window.contentView addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.window.contentView.leadingAnchor constant:24.0],
        [stack.trailingAnchor constraintEqualToAnchor:self.window.contentView.trailingAnchor constant:-24.0],
        [stack.topAnchor constraintEqualToAnchor:self.window.contentView.topAnchor constant:24.0],
        [self.accessoryPopup.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
        [self.registerButton.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
        [self.openButton.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
        [self.testInterfacesButton.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
    ]];

    [self.window makeKeyAndOrderFront:nil];
    [NSApp activate];
}

- (void)setStatus:(NSString *)status
{
    self.statusLabel.stringValue = status;
}

- (void)updateControls
{
    self.registerButton.enabled = !self.registered && !self.opening;
    self.openButton.enabled = self.registered && !self.opening && self.accessories.count > 0;
    self.testInterfacesButton.enabled = self.registered && !self.opening && self.accessories.count > 0;
    self.accessoryPopup.enabled = self.accessories.count > 0;
}

- (void)addOrReplaceAccessory:(AAUSBAccessory *)accessory
{
    NSDictionary<NSString *, NSNumber *> *fields = ProbeDeviceDescriptorFields(accessory.deviceDescriptorData);
    BOOL matches = ProbeFieldsMatchPuck(fields);
    ProbeLog(@"accessory registryID=%llu %@ matches=%s",
             accessory.registryID, ProbeDescriptorText(fields), matches ? "true" : "false");
    if (!matches) {
        return;
    }
    NSUInteger existing = [self.accessories indexOfObjectPassingTest:^BOOL(AAUSBAccessory *candidate, NSUInteger index, BOOL *stop) {
        (void)index;
        (void)stop;
        return candidate.registryID == accessory.registryID;
    }];
    if (existing != NSNotFound) {
        self.accessories[existing] = accessory;
    } else {
        [self.accessories addObject:accessory];
    }
    [self.accessories sortUsingComparator:^NSComparisonResult(AAUSBAccessory *left, AAUSBAccessory *right) {
        if (left.registryID < right.registryID) {
            return NSOrderedAscending;
        }
        if (left.registryID > right.registryID) {
            return NSOrderedDescending;
        }
        return NSOrderedSame;
    }];
}

- (void)refreshAccessoryPopup
{
    [self.accessoryPopup removeAllItems];
    if (self.accessories.count == 0) {
        [self.accessoryPopup addItemWithTitle:@"No matching accessory attached"];
    } else {
        for (AAUSBAccessory *accessory in self.accessories) {
            [self.accessoryPopup addItemWithTitle:[NSString stringWithFormat:@"Steam Controller Puck 28DE:1304 (registryID %llu)",
                                                    accessory.registryID]];
        }
        [self.accessoryPopup selectItemAtIndex:0];
    }
    [self updateControls];
}

- (void)registerClicked:(id)sender
{
    (void)sender;
    if (self.registered || self.opening) {
        return;
    }
    self.registerButton.enabled = NO;
    [self setStatus:@"Requesting AccessoryAccess listener registration..."];
    ProbeLog(@"action=register-request vid=0x%04X pid=0x%04X", kSteamVendorID, kSteamPuckProductID);

    AAUSBAccessoryMatchingCriteria *criteria = ProbeCreateMatchingCriteria();
    if (criteria == nil) {
        ProbeLog(@"register=failed reason=criteria-creation-failed");
        [self setStatus:@"Register failed: could not create 28DE:1304 matching criteria."];
        [self updateControls];
        return;
    }

    AAUSBAccessoryManager *manager = [AAUSBAccessoryManager sharedManager];
    __weak typeof(self) weakSelf = self;
    [manager registerListener:self
        withMatchingCriteria:@[criteria]
        completionHandler:^(NSArray<AAUSBAccessory *> *initialAccessories, NSError *error) {
            ProbeLog(@"register-completion error=%@ initial=%lu",
                     ProbeErrorDescription(error), (unsigned long)initialAccessories.count);
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) strongSelf = weakSelf;
                if (strongSelf == nil) {
                    return;
                }
                if (error != nil) {
                    ProbeLog(@"register=failed error=%@", ProbeErrorDescription(error));
                    [strongSelf setStatus:[NSString stringWithFormat:@"Register failed: %@", error.localizedDescription]];
                    [strongSelf updateControls];
                    return;
                }
                strongSelf.registered = YES;
                [strongSelf.accessories removeAllObjects];
                for (AAUSBAccessory *accessory in initialAccessories) {
                    [strongSelf addOrReplaceAccessory:accessory];
                }
                [strongSelf refreshAccessoryPopup];
                ProbeLog(@"register=ok initial=%lu matched=%lu",
                         (unsigned long)initialAccessories.count, (unsigned long)strongSelf.accessories.count);
                [strongSelf setStatus:(strongSelf.accessories.count > 0
                    ? @"Registered. Select the puck, then use button 2 (descriptor) or button 3 (interfaces & request)."
                    : @"Registered. Use the menu bar accessories menu to assign the puck to PadLink Share Probe.")];
                [strongSelf updateControls];
            });
        }];
}

- (void)usbAccessoryDidConnect:(AAUSBAccessory *)usbAccessory
{
    ProbeLog(@"event=connect registryID=%llu", usbAccessory.registryID);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        [strongSelf addOrReplaceAccessory:usbAccessory];
        [strongSelf refreshAccessoryPopup];
        if (strongSelf.registered) {
            [strongSelf setStatus:@"Matching puck connected. Select it, then use button 2 (descriptor) or button 3 (interfaces & request)."];
        }
    });
}

- (void)usbAccessoryDidDisconnect:(AAUSBAccessory *)usbAccessory
{
    ProbeLog(@"event=disconnect registryID=%llu", usbAccessory.registryID);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        AAUSBAccessory *removed = nil;
        for (AAUSBAccessory *candidate in strongSelf.accessories) {
            if (candidate.registryID == usbAccessory.registryID) {
                removed = candidate;
                break;
            }
        }
        if (removed != nil) {
            [strongSelf.accessories removeObjectIdenticalTo:removed];
        }
        [strongSelf refreshAccessoryPopup];
        if (strongSelf.registered) {
            [strongSelf setStatus:@"Matching puck disconnected."];
        }
    });
}

- (void)openClicked:(id)sender
{
    (void)sender;
    if (self.opening || !self.registered) {
        return;
    }
    NSInteger selectedIndex = self.accessoryPopup.indexOfSelectedItem;
    if (selectedIndex < 0 || selectedIndex >= (NSInteger)self.accessories.count) {
        return;
    }
    AAUSBAccessory *accessory = self.accessories[(NSUInteger)selectedIndex];
    NSDictionary<NSString *, NSNumber *> *beforeFields = ProbeDeviceDescriptorFields(accessory.deviceDescriptorData);
    if (!ProbeFieldsMatchPuck(beforeFields)) {
        ProbeLog(@"open=refused registryID=%llu reason=descriptor-not-28DE-1304", accessory.registryID);
        [self setStatus:@"Refused: selected accessory descriptor is not 28DE:1304."];
        [self updateControls];
        return;
    }

    self.opening = YES;
    [self updateControls];
    [self setStatus:@"Opening selected puck (exclusive). macOS may ask for consent..."];
    ProbeLog(@"action=open-request registryID=%llu", accessory.registryID);

    __weak typeof(self) weakSelf = self;
    [accessory openWithServiceQueue:nil completionHandler:^(IOUSBHostDevice *device, NSError *error) {
        if (error != nil || device == nil) {
            ProbeLog(@"open=failed registryID=%llu error=%@",
                     accessory.registryID, ProbeErrorDescription(error));
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) strongSelf = weakSelf;
                if (strongSelf == nil) {
                    return;
                }
                strongSelf.opening = NO;
                NSString *description = error != nil ? error.localizedDescription : @"device=nil";
                [strongSelf setStatus:[NSString stringWithFormat:@"Open failed: %@", description]];
                [strongSelf updateControls];
            });
            return;
        }

        NSDictionary<NSString *, NSNumber *> *fields = ProbeDeviceDescriptorFields(accessory.deviceDescriptorData);
        NSString *configuration = ProbeConfigurationText(device.configurationDescriptor);
        ProbeLog(@"open=ok registryID=%llu %@ configuration=%@",
                 accessory.registryID, ProbeDescriptorText(fields), configuration);

        ProbeCloseAccessory(accessory, ^(BOOL closed, NSError *closeError) {
            typeof(self) strongSelf = weakSelf;
            if (strongSelf == nil) {
                return;
            }
            strongSelf.opening = NO;
            if (closed) {
                [strongSelf setStatus:[NSString stringWithFormat:@"Open ok (%@), descriptor read, close ok (released).", configuration]];
            } else {
                [strongSelf setStatus:[NSString stringWithFormat:@"Open ok, but close failed: %@", closeError.localizedDescription]];
            }
            [strongSelf updateControls];
        });
    }];
}

- (void)testInterfacesClicked:(id)sender
{
    (void)sender;
    if (self.opening || !self.registered) {
        return;
    }
    NSInteger selectedIndex = self.accessoryPopup.indexOfSelectedItem;
    if (selectedIndex < 0 || selectedIndex >= (NSInteger)self.accessories.count) {
        return;
    }
    AAUSBAccessory *accessory = self.accessories[(NSUInteger)selectedIndex];
    NSDictionary<NSString *, NSNumber *> *beforeFields = ProbeDeviceDescriptorFields(accessory.deviceDescriptorData);
    if (!ProbeFieldsMatchPuck(beforeFields)) {
        ProbeLog(@"interfaces-test=refused registryID=%llu reason=descriptor-not-28DE-1304", accessory.registryID);
        [self setStatus:@"Refused: selected accessory descriptor is not 28DE:1304."];
        [self updateControls];
        return;
    }

    self.opening = YES;
    [self updateControls];
    [self setStatus:@"Opening selected puck for interface, pipe and GET_DESCRIPTOR test..."];
    ProbeLog(@"action=interfaces-test-request registryID=%llu", accessory.registryID);

    __weak typeof(self) weakSelf = self;
    [accessory openWithServiceQueue:nil completionHandler:^(IOUSBHostDevice *device, NSError *error) {
        if (error != nil || device == nil) {
            ProbeLog(@"interfaces-test=open-failed registryID=%llu error=%@",
                     accessory.registryID,
                     error != nil ? ProbeErrorDescription(error) : @"none (device=nil)");
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) strongSelf = weakSelf;
                if (strongSelf == nil) {
                    return;
                }
                strongSelf.opening = NO;
                NSString *description = error != nil ? error.localizedDescription : @"device=nil";
                [strongSelf setStatus:[NSString stringWithFormat:@"Interface test open failed: %@", description]];
                [strongSelf updateControls];
            });
            return;
        }

        NSDictionary<NSString *, NSNumber *> *fields = ProbeDeviceDescriptorFields(accessory.deviceDescriptorData);
        ProbeLog(@"interfaces-test=open-ok registryID=%llu %@ configuration=%@",
                 accessory.registryID, ProbeDescriptorText(fields), ProbeConfigurationText(device.configurationDescriptor));

        // Run the synchronous interface/pipe/control work off the
        // AccessoryAccess completion thread; close is dispatched to the main
        // queue afterward like the original button.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            ProbeInterfaceTestResult result;
            ProbeRunInterfaceTest(device, &result);
            NSString *summary = [NSString stringWithFormat:@"iface %lu ok/%lu failed, pipes %lu ok/%lu failed, GET_DESCRIPTOR %@",
                                 (unsigned long)result.interfacesOk,
                                 (unsigned long)result.interfacesFailed,
                                 (unsigned long)result.pipesOk,
                                 (unsigned long)result.pipesFailed,
                                 result.requestSucceeded ? @"ok" : @"failed"];

            ProbeCloseAccessory(accessory, ^(BOOL closed, NSError *closeError) {
                typeof(self) strongSelf = weakSelf;
                if (strongSelf == nil) {
                    return;
                }
                strongSelf.opening = NO;
                if (closed) {
                    [strongSelf setStatus:[NSString stringWithFormat:@"Test done: %@; close ok (released).", summary]];
                } else {
                    [strongSelf setStatus:[NSString stringWithFormat:@"Test done: %@; close failed: %@", summary, closeError.localizedDescription]];
                }
                [strongSelf updateControls];
            });
        });
    }];
}

@end

static int RunSelfTest(void)
{
    printf("probe=self-test\n");
    printf("bundle=%s\n", NSBundle.mainBundle.bundleIdentifier.UTF8String ?: "<none>");
    printf("selector=vid:0x%04X pid:0x%04X exact=true\n", kSteamVendorID, kSteamPuckProductID);

    NSDictionary<NSString *, id> *matching = ProbeCreateMatchingDictionary();
    if (matching == nil
        || ![matching[@"idVendor"] isEqual:@(kSteamVendorID)]
        || ![matching[@"idProduct"] isEqual:@(kSteamPuckProductID)]
        || ![matching[@"IOProviderClass"] isEqual:@"IOUSBDevice"]) {
        fprintf(stderr, "matching-dictionary=invalid\n");
        return 1;
    }
    printf("matching-dictionary=IOUSBDevice idVendor=0x%04X idProduct=0x%04X\n",
           kSteamVendorID, kSteamPuckProductID);
    // Creating AAUSBAccessoryMatchingCriteria requires the service entitlement
    // (it returns nil on an entitlement-free ad-hoc build), so self-test does
    // not call it; the full probe creates it only from the Register button.
    printf("criteria=not-called-without-entitlement\n");
    printf("accessory-manager=not-called\n");
    printf("ui=not-started\n");
    return 0;
}

static void PrintUsage(FILE *stream)
{
    fprintf(stream,
            "Usage: PadLinkShareProbe [--self-test | --help]\n"
            "  (no arguments)  Launch the regular Dock app; nothing registers or opens until you click.\n"
            "  --self-test     Print the exact selector and create criteria only; never calls AccessoryAccess manager or USB.\n");
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        if (argc == 2 && strcmp(argv[1], "--self-test") == 0) {
            return RunSelfTest();
        }
        if (argc == 2 && (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0)) {
            PrintUsage(stdout);
            return 0;
        }
        if (argc != 1) {
            PrintUsage(stderr);
            return 2;
        }

        NSApplication *application = [NSApplication sharedApplication];
        application.activationPolicy = NSApplicationActivationPolicyRegular;
        static ProbeAppDelegate *applicationDelegate = nil;
        applicationDelegate = [[ProbeAppDelegate alloc] init];
        application.delegate = applicationDelegate;
        [application run];
    }
    return 0;
}
