#import "PadLinkAccessory.h"
#import "PadLinkAccessoryManagerInternal.h"

#import <AccessoryAccess/AccessoryAccess.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/usb/USB.h>

#include <stdint.h>
#include <string.h>

#include "padlink_accessory_descriptor.h"
#include "steam_controller_allowlist.h"

static NSString *const PadLinkAccessoryErrorDomain = @"PadLinkAccessoryErrorDomain";

static NSError *PadLinkAccessoryError(NSString *description)
{
    return [NSError errorWithDomain:PadLinkAccessoryErrorDomain
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static NSString *PadLinkDescribeError(NSError *error)
{
    if (error == nil) {
        return @"none";
    }
    NSString *reason = error.localizedFailureReason;
    NSString *base = [NSString stringWithFormat:@"%@ (domain=%@ code=%ld)", error.localizedDescription,
                      error.domain, (long)error.code];
    if (reason.length > 0) {
        return [NSString stringWithFormat:@"%@ reason=%@", base, reason];
    }
    return base;
}

static NSString *PadLinkRegistrySerialNumber(io_registry_entry_t entry)
{
    NSString *key = [NSString stringWithUTF8String:kUSBSerialNumberString];
    CFTypeRef value =
        IORegistryEntryCreateCFProperty(entry, (__bridge CFStringRef)key, kCFAllocatorDefault, 0);
    if (value == NULL) {
        return nil;
    }
    id object = (__bridge_transfer id)value;
    if (![object isKindOfClass:[NSString class]]) {
        return nil;
    }
    return (NSString *)object;
}

NSString *PadLinkAccessorySerialNumber(uint64_t registryID, uint16_t vendorID, uint16_t productID)
{
    CFMutableDictionaryRef matching = IOServiceMatching(kIOUSBHostDeviceClassName);
    if (matching == NULL) {
        return nil;
    }
    NSString *vendorKey = [NSString stringWithUTF8String:kUSBVendorID];
    NSString *productKey = [NSString stringWithUTF8String:kUSBProductID];
    NSNumber *vendorValue = @(vendorID);
    NSNumber *productValue = @(productID);
    CFDictionarySetValue(matching, (__bridge CFStringRef)vendorKey,
                         (__bridge const void *)vendorValue);
    CFDictionarySetValue(matching, (__bridge CFStringRef)productKey,
                         (__bridge const void *)productValue);

    io_iterator_t iterator = IO_OBJECT_NULL;
    // IOServiceGetMatchingServices always consumes the matching dictionary, even on failure.
    kern_return_t result = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator);
    if (result != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
        return nil;
    }

    NSString *exactSerial = nil;
    NSString *soleSerial = nil;
    BOOL exactMatched = NO;
    int candidates = 0;
    io_object_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        candidates++;
        uint64_t entryID = 0;
        BOOL exact = IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS &&
                     entryID == registryID;
        if (exact) {
            exactSerial = PadLinkRegistrySerialNumber(service);
            exactMatched = YES;
        } else if (candidates == 1) {
            soleSerial = PadLinkRegistrySerialNumber(service);
        }
        IOObjectRelease(service);
        if (exactMatched) {
            break;
        }
    }
    IOObjectRelease(iterator);
    if (exactMatched) {
        return exactSerial;
    }
    if (candidates == 1) {
        return soleSerial;
    }
    // Several identical devices and none carries this registryID: ambiguous, so the caller
    // falls back to the registryID busid instead of guessing another device's serial.
    return nil;
}

int PadLinkAccessoryParseSnapshot(AAUSBAccessory *accessory, padlink_accessory_snapshot *snapshot,
                                  char *error, size_t error_cap)
{
    NSData *deviceDescriptor = accessory.deviceDescriptorData;
    NSData *configurationDescriptor = accessory.configurationDescriptorData;
    const uint8_t *deviceBytes = deviceDescriptor.bytes;
    NSString *serialNumber = nil;
    if (deviceBytes != NULL && deviceDescriptor.length >= 12 && deviceBytes[1] == 0x01) {
        uint16_t vendorID = (uint16_t)(deviceBytes[8] | (deviceBytes[9] << 8));
        uint16_t productID = (uint16_t)(deviceBytes[10] | (deviceBytes[11] << 8));
        serialNumber = PadLinkAccessorySerialNumber(accessory.registryID, vendorID, productID);
    }
    return padlink_accessory_snapshot_parse_with_serial(
        deviceBytes, deviceDescriptor.length, configurationDescriptor.bytes,
        configurationDescriptor.length, accessory.registryID, serialNumber.UTF8String, snapshot,
        error, error_cap);
}

static NSString *PadLinkActionableAccessoryError(NSError *error)
{
    NSString *detail = PadLinkDescribeError(error);
    if ([error.domain isEqualToString:AAErrorDomain]) {
        switch ((AAErrorCode)error.code) {
        case AAErrorCodeAccessoryNotAccessible:
            return [NSString stringWithFormat:
                    @"AccessoryAccess could not open the controller because it is already in use by another process or PadLink instance (%@). Close other USB tools or PadLink instances and retry; if needed, reassign the controller from the Virtual Machine Accessories menu.",
                    detail];
        case AAErrorCodeInvalidAccessoryState:
            return [NSString stringWithFormat:
                    @"AccessoryAccess reports the controller is not in a state that can be opened (%@). It may have been unplugged or unassigned; reconnect it and assign it from the Virtual Machine Accessories menu.",
                    detail];
        case AAErrorCodeAccessoryListenerAlreadyRegistered:
            return [NSString stringWithFormat:@"AccessoryAccess listener is already registered (%@).", detail];
        case AAErrorCodeInternal:
        default:
            return [NSString stringWithFormat:
                    @"AccessoryAccess failed (%@). Make sure this app is signed with the Claim USB Accessory capability (com.apple.developer.accessory-access.usb), App Sandbox with device.usb, and a matching provisioning profile, then assign the controller from the menu bar Virtual Machine Accessories menu.",
                    detail];
        }
    }
    return [NSString stringWithFormat:
            @"AccessoryAccess failed (%@). Make sure the app is signed with the Claim USB Accessory capability and a matching provisioning profile, then assign the controller from the menu bar Virtual Machine Accessories menu.",
            detail];
}

@interface PadLinkAccessorySnapshot ()
@property (nonatomic, readwrite) uint64_t registryID;
@property (nonatomic, copy, readwrite) NSString *busID;
@property (nonatomic, copy, readwrite) NSString *kind;
@property (nonatomic, readwrite) uint16_t vendorID;
@property (nonatomic, readwrite) uint16_t productID;
@property (nonatomic, readwrite) uint16_t bcdDevice;
@property (nonatomic, readwrite) NSUInteger interfaceCount;
@property (nonatomic, readwrite) uint32_t speed;
@property (nonatomic, readwrite, getter=isConfigured) BOOL configured;
@end

@implementation PadLinkAccessorySnapshot

- (instancetype)initWithRegistryID:(uint64_t)registryID
                             busID:(NSString *)busID
                             kind:(NSString *)kind
                         vendorID:(uint16_t)vendorID
                        productID:(uint16_t)productID
                        bcdDevice:(uint16_t)bcdDevice
                   interfaceCount:(NSUInteger)interfaceCount
                            speed:(uint32_t)speed
                       configured:(BOOL)configured
{
    self = [super init];
    if (self != nil) {
        _registryID = registryID;
        _busID = [busID copy];
        _kind = [kind copy];
        _vendorID = vendorID;
        _productID = productID;
        _bcdDevice = bcdDevice;
        _interfaceCount = interfaceCount;
        _speed = speed;
        _configured = configured;
    }
    return self;
}

@end

@interface PadLinkAccessoryManager () <AAUSBAccessoryListener>
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, AAUSBAccessory *> *accessories;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, PadLinkAccessorySnapshot *> *snapshots;
@property (nonatomic, strong) NSMutableArray<PadLinkAccessoryRegisterCallback> *pendingRegisterCompletions;
@property (nonatomic) BOOL registered;
@property (nonatomic) BOOL registering;
- (instancetype)initInternal;
@end

@implementation PadLinkAccessoryManager

+ (PadLinkAccessoryManager *)shared
{
    static PadLinkAccessoryManager *sharedManager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedManager = [[PadLinkAccessoryManager alloc] initInternal];
    });
    return sharedManager;
}

- (instancetype)initInternal
{
    self = [super init];
    if (self != nil) {
        _lock = [[NSLock alloc] init];
        _accessories = [NSMutableDictionary dictionary];
        _snapshots = [NSMutableDictionary dictionary];
        _pendingRegisterCompletions = [NSMutableArray array];
    }
    return self;
}

- (BOOL)isRegistered
{
    [self.lock lock];
    BOOL registered = self.registered;
    [self.lock unlock];
    return registered;
}

- (nullable PadLinkAccessorySnapshot *)snapshotFromAccessory:(AAUSBAccessory *)accessory
{
    padlink_accessory_snapshot parsed;
    char parseError[256] = {0};
    if (PadLinkAccessoryParseSnapshot(accessory, &parsed, parseError, sizeof(parseError)) != 0) {
        return nil;
    }
    const char *kind = steam_controller_kind(parsed.info.vendor_id, parsed.info.product_id);
    if (kind == NULL) {
        return nil;
    }
    return [[PadLinkAccessorySnapshot alloc] initWithRegistryID:accessory.registryID
                                                           busID:[NSString stringWithUTF8String:parsed.info.busid]
                                                            kind:[NSString stringWithUTF8String:kind]
                                                        vendorID:parsed.info.vendor_id
                                                       productID:parsed.info.product_id
                                                       bcdDevice:parsed.info.bcd_device
                                                  interfaceCount:parsed.info.num_interfaces
                                                           speed:parsed.info.speed
                                                      configured:parsed.configured != 0];
}

- (NSArray<PadLinkAccessorySnapshot *> *)sortedSnapshotsLocked
{
    NSArray<PadLinkAccessorySnapshot *> *values = self.snapshots.allValues;
    return [values sortedArrayUsingComparator:^NSComparisonResult(PadLinkAccessorySnapshot *left,
                                                                  PadLinkAccessorySnapshot *right) {
        if (left.registryID < right.registryID) {
            return NSOrderedAscending;
        }
        if (left.registryID > right.registryID) {
            return NSOrderedDescending;
        }
        return NSOrderedSame;
    }];
}

- (void)notifySnapshotsChangedWithSnapshots:(NSArray<PadLinkAccessorySnapshot *> *)snapshots
{
    [self.lock lock];
    PadLinkAccessorySnapshotsCallback handler = self.snapshotsChangedHandler;
    [self.lock unlock];
    if (handler == nil) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        handler(snapshots);
    });
}

- (void)finishRegistrationWithError:(nullable NSError *)error
                            initial:(nullable NSArray<AAUSBAccessory *> *)initial
{
    NSArray<PadLinkAccessoryRegisterCallback> *completions = nil;
    NSArray<PadLinkAccessorySnapshot *> *snapshots = nil;
    NSError *presentedError = error;
    if (error == nil) {
        [self.lock lock];
        [self.accessories removeAllObjects];
        [self.snapshots removeAllObjects];
        for (AAUSBAccessory *accessory in initial) {
            PadLinkAccessorySnapshot *snapshot = [self snapshotFromAccessory:accessory];
            if (snapshot == nil) {
                continue;
            }
            NSNumber *key = @(accessory.registryID);
            self.accessories[key] = accessory;
            self.snapshots[key] = snapshot;
        }
        self.registered = YES;
        self.registering = NO;
        snapshots = [self sortedSnapshotsLocked];
        completions = [self.pendingRegisterCompletions copy];
        [self.pendingRegisterCompletions removeAllObjects];
        [self.lock unlock];
        [self notifySnapshotsChangedWithSnapshots:snapshots];
    } else {
        presentedError = PadLinkAccessoryError(PadLinkActionableAccessoryError(error));
        [self.lock lock];
        self.registered = NO;
        self.registering = NO;
        completions = [self.pendingRegisterCompletions copy];
        [self.pendingRegisterCompletions removeAllObjects];
        snapshots = [self sortedSnapshotsLocked];
        [self.lock unlock];
    }

    for (PadLinkAccessoryRegisterCallback completion in completions) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(snapshots ?: @[], presentedError);
        });
    }
}

- (void)registerListenerWithCompletion:(PadLinkAccessoryRegisterCallback)completion
{
    [self.lock lock];
    if (self.registered) {
        NSArray<PadLinkAccessorySnapshot *> *snapshots = [self sortedSnapshotsLocked];
        [self.lock unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(snapshots, nil);
        });
        return;
    }
    if (self.registering) {
        [self.pendingRegisterCompletions addObject:[completion copy]];
        [self.lock unlock];
        return;
    }
    self.registering = YES;
    [self.pendingRegisterCompletions addObject:[completion copy]];
    [self.lock unlock];

    NSMutableArray<AAUSBAccessoryMatchingCriteria *> *criteria = [NSMutableArray array];
    const uint16_t productIDs[] = {
        STEAM_CONTROLLER_WIRED_PRODUCT_ID,
        STEAM_CONTROLLER_WIRELESS_RECEIVER_PRODUCT_ID,
        STEAM_CONTROLLER_PUCK_PRODUCT_ID,
    };
    for (size_t i = 0; i < sizeof(productIDs) / sizeof(productIDs[0]); i++) {
        // macOS 27.0 rejects the IOUSBHostDevice helper matching dictionary in
        // AAUSBAccessoryMatchingCriteria (FB24018643); the legacy IOUSBDevice provider
        // class with exact VID/PID is the verified criteria.
        NSDictionary<NSString *, id> *matching = @{
            @"IOProviderClass": @"IOUSBDevice",
            @"idVendor": @(STEAM_CONTROLLER_VENDOR_ID),
            @"idProduct": @(productIDs[i]),
        };
        AAUSBAccessoryMatchingCriteria *criterion =
            [[AAUSBAccessoryMatchingCriteria alloc] initWithDeviceMatchingDictionary:matching];
        if (criterion == nil) {
            NSError *error = PadLinkAccessoryError(
                @"Could not create AccessoryAccess matching criteria. Sign the app with the Claim USB Accessory capability (com.apple.developer.accessory-access.usb), App Sandbox with device.usb, and a matching provisioning profile; then assign the controller from the menu bar Virtual Machine Accessories menu.");
            [self finishRegistrationWithError:error initial:nil];
            return;
        }
        [criteria addObject:criterion];
    }

    AAUSBAccessoryManager *manager = [AAUSBAccessoryManager sharedManager];
    [manager registerListener:self
         withMatchingCriteria:criteria
            completionHandler:^(NSArray<AAUSBAccessory *> *initialAccessories, NSError *error) {
        [self finishRegistrationWithError:error initial:initialAccessories];
    }];
}

- (void)refreshSnapshotsWithCompletion:(PadLinkAccessorySnapshotsCallback)completion
{
    [self registerListenerWithCompletion:^(NSArray<PadLinkAccessorySnapshot *> *snapshots,
                                           NSError * _Nullable error) {
        if (error != nil) {
            completion(@[]);
        } else {
            completion(snapshots);
        }
    }];
}

- (void)unregisterListenerWithCompletion:(void (^)(void))completion
{
    [self.lock lock];
    BOOL wasRegistered = self.registered;
    self.registered = NO;
    self.registering = NO;
    [self.lock unlock];
    if (!wasRegistered) {
        dispatch_async(dispatch_get_main_queue(), completion);
        return;
    }
    [[AAUSBAccessoryManager sharedManager] unregisterListener:self completionHandler:^{
        [self.lock lock];
        [self.accessories removeAllObjects];
        [self.snapshots removeAllObjects];
        [self.lock unlock];
        dispatch_async(dispatch_get_main_queue(), completion);
    }];
}

- (void)usbAccessoryDidConnect:(AAUSBAccessory *)usbAccessory
{
    PadLinkAccessorySnapshot *snapshot = [self snapshotFromAccessory:usbAccessory];
    if (snapshot == nil) {
        return;
    }
    NSArray<PadLinkAccessorySnapshot *> *snapshots = nil;
    [self.lock lock];
    if (self.registered) {
        NSNumber *key = @(usbAccessory.registryID);
        self.accessories[key] = usbAccessory;
        self.snapshots[key] = snapshot;
        snapshots = [self sortedSnapshotsLocked];
    }
    [self.lock unlock];
    if (snapshots != nil) {
        [self notifySnapshotsChangedWithSnapshots:snapshots];
    }
}

- (void)usbAccessoryDidDisconnect:(AAUSBAccessory *)usbAccessory
{
    NSNumber *key = @(usbAccessory.registryID);
    NSArray<PadLinkAccessorySnapshot *> *snapshots = nil;
    [self.lock lock];
    if (self.registered) {
        [self.accessories removeObjectForKey:key];
        [self.snapshots removeObjectForKey:key];
        snapshots = [self sortedSnapshotsLocked];
    }
    [self.lock unlock];
    if (snapshots != nil) {
        [self notifySnapshotsChangedWithSnapshots:snapshots];
    }
}

- (nullable AAUSBAccessory *)accessoryForRegistryID:(uint64_t)registryID
{
    [self.lock lock];
    AAUSBAccessory *accessory = self.accessories[@(registryID)];
    [self.lock unlock];
    return accessory;
}

- (BOOL)hasAccessoryForRegistryID:(uint64_t)registryID
{
    [self.lock lock];
    BOOL present = self.accessories[@(registryID)] != nil;
    [self.lock unlock];
    return present;
}

@end
