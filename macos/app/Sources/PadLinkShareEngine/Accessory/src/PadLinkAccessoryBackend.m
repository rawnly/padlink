#import "PadLinkAccessory.h"
#import "PadLinkAccessoryManagerInternal.h"
#import "PadLinkAccessoryBackendInternal.h"

#import <AccessoryAccess/AccessoryAccess.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/usb/USB.h>
#import <IOUSBHost/AppleUSBDescriptorParsing.h>
#import <IOUSBHost/IOUSBHostDevice.h>
#import <IOUSBHost/IOUSBHostInterface.h>
#import <IOUSBHost/IOUSBHostPipe.h>

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "padlink_accessory_descriptor.h"
#include "steam_controller_allowlist.h"

#ifndef CANCEL_DRAIN_TIMEOUT_SECONDS
#define CANCEL_DRAIN_TIMEOUT_SECONDS 5
#endif
#define ACCESSORY_OPEN_TIMEOUT_SECONDS 10
#define ACCESSORY_CLOSE_TIMEOUT_SECONDS 5

@interface PadLinkOpenWaiter : NSObject
@property (nonatomic, strong) NSCondition *condition;
@property (nonatomic, strong, nullable) IOUSBHostDevice *device;
@property (nonatomic, strong, nullable) NSError *error;
@property (nonatomic) BOOL done;
@property (nonatomic) BOOL abandoned;
@end

@implementation PadLinkOpenWaiter
- (instancetype)init
{
    self = [super init];
    if (self != nil) {
        _condition = [[NSCondition alloc] init];
    }
    return self;
}
@end

@interface PadLinkPendingTransfer : NSObject
@property (nonatomic) uint32_t seqnum;
@property (nonatomic) uint32_t unlinkSeqnum;
@property (nonatomic) BOOL directionIn;
@property (nonatomic) usb_transfer_kind kind;
@property (nonatomic) uint8_t endpointAddress;
@property (nonatomic, strong) NSNumber *endpointKey;
@property (nonatomic) IOUSBDeviceRequest deviceRequest;
@property (nonatomic, strong, nullable) NSMutableData *data;
@property (nonatomic) NSUInteger requestedLength;
@property (nonatomic) int32_t numPackets;
@end

@implementation PadLinkPendingTransfer
@end

@interface PadLinkAccessoryBackendState : NSObject
- (instancetype)initWithManager:(PadLinkAccessoryManager *)manager
                     registryID:(uint64_t)registryID
                     snapshot:(const padlink_accessory_snapshot *)snapshot
                         kind:(NSString *)kind;
- (void)logMessage:(NSString *)message;
- (int)startTransfer:(PadLinkPendingTransfer *)pending;
- (void)completePending:(PadLinkPendingTransfer *)pending
                 status:(int32_t)status
                  bytes:(NSUInteger)bytesTransferred;
- (int)enqueuePending:(PadLinkPendingTransfer *)pending;
- (void)closeAccessoryAfterFailedClaim:(AAUSBAccessory *)accessory tag:(NSString *)tag;
- (void)destroyInterfaces:(NSArray<IOUSBHostInterface *> *)interfaces;
- (int)acquireInterfacesForDevice:(IOUSBHostDevice *)device
                    configuredNow:(BOOL)configuredNow
                       interfaces:(NSMutableArray<IOUSBHostInterface *> * _Nullable * _Nullable)interfacesOut
                            pipes:(NSMutableArray<IOUSBHostPipe *> * _Nullable * _Nullable)pipesOut
                    pipesByAddress:(NSMutableDictionary<NSNumber *, IOUSBHostPipe *> * _Nullable * _Nullable)pipesByAddressOut
                        endpoints:(padlink_accessory_endpoint *)endpoints
                     endpointCount:(int *)endpointCountOut
                            error:(NSString * _Nullable * _Nullable)errorOut
                           status:(int *)statusOut;
- (void)finalizeCloseWithError:(nullable NSError *)error;
- (BOOL)beginClose:(BOOL)wait;
- (void)finishDeferredRelease;
- (void)disableLogging;
- (int)claimWithError:(char *)error errorCap:(size_t)errorCap;
- (int)releaseClaim;
- (int)submitRequest:(const usb_submit_request *)request;
- (int)unlinkTarget:(uint32_t)targetSeqnum unlinkSeqnum:(uint32_t)unlinkSeqnum;
- (int)describeEndpoint:(uint8_t)address kind:(usb_transfer_kind *)kindOut;
- (int)isConnected;
- (void)setComplete:(usb_complete_callback)complete context:(void *)context;
- (void)markDisconnected;
- (void)setLogFunction:(void (*)(void *, const char *))log context:(void *)context;
@end

@implementation PadLinkAccessoryBackendState {
    pthread_mutex_t _lock;
    pthread_mutex_t _enqueueLock;
    pthread_cond_t _cond;
    PadLinkAccessoryManager *_manager;
    uint64_t _registryID;
    usbip_device_info _deviceInfo;
    padlink_accessory_endpoint _endpoints[PADLINK_ACCESSORY_MAX_ENDPOINTS];
    int _endpointCount;
    BOOL _snapshotConfigured;
    BOOL _claimed;
    BOOL _claiming;
    BOOL _releasing;
    BOOL _releaseDeferred;
    BOOL _deviceGone;
    BOOL _closeInProgress;
    BOOL _closeCompleted;
    usb_complete_callback _complete;
    void *_callbackContext;
    int _callbackActive;
    AAUSBAccessory *_accessory;
    IOUSBHostDevice *_device;
    NSMutableArray<IOUSBHostInterface *> *_interfaces;
    NSMutableArray<IOUSBHostPipe *> *_pipes;
    NSMutableDictionary<NSNumber *, IOUSBHostPipe *> *_pipesByAddress;
    NSMutableDictionary<NSNumber *, NSMutableArray<PadLinkPendingTransfer *> *> *_queues;
    NSMutableDictionary<NSNumber *, PadLinkPendingTransfer *> *_inFlight;
    dispatch_queue_t _serviceQueue;
    dispatch_queue_t _closeQueue;
    void (*_logFunction)(void *, const char *);
    void *_logContext;
    BOOL _logEnabled;
    int _logsActive;
}

- (instancetype)initWithManager:(PadLinkAccessoryManager *)manager
                     registryID:(uint64_t)registryID
                     snapshot:(const padlink_accessory_snapshot *)snapshot
                         kind:(NSString *)kind
{
    self = [super init];
    if (self != nil) {
        pthread_mutex_init(&_lock, NULL);
        pthread_mutex_init(&_enqueueLock, NULL);
        pthread_cond_init(&_cond, NULL);
        _manager = manager;
        _registryID = registryID;
        _deviceInfo = snapshot->info;
        _endpointCount = snapshot->endpoint_count;
        for (int i = 0; i < snapshot->endpoint_count && i < PADLINK_ACCESSORY_MAX_ENDPOINTS; i++) {
            _endpoints[i] = snapshot->endpoints[i];
        }
        _snapshotConfigured = snapshot->configured != 0;
        _queues = [NSMutableDictionary dictionary];
        _inFlight = [NSMutableDictionary dictionary];
        _serviceQueue = dispatch_queue_create("com.padlink.share.accessory.io", DISPATCH_QUEUE_SERIAL);
        _closeQueue = dispatch_queue_create("com.padlink.share.accessory.close", DISPATCH_QUEUE_SERIAL);
        _logEnabled = YES;
        (void)kind;
    }
    return self;
}

- (void)dealloc
{
    pthread_cond_destroy(&_cond);
    pthread_mutex_destroy(&_enqueueLock);
    pthread_mutex_destroy(&_lock);
}

- (void)setLogFunction:(void (*)(void *, const char *))log context:(void *)context
{
    pthread_mutex_lock(&_lock);
    _logFunction = log;
    _logContext = context;
    _logEnabled = log != NULL;
    pthread_mutex_unlock(&_lock);
}

- (void)logMessage:(NSString *)message
{
    if (message.length == 0) {
        return;
    }
    pthread_mutex_lock(&_lock);
    if (!_logEnabled) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    void (*log)(void *, const char *) = _logFunction;
    void *context = _logContext;
    if (log == NULL) {
        pthread_mutex_unlock(&_lock);
        fprintf(stderr, "padlink-share: %s\n", message.UTF8String);
        return;
    }
    _logsActive++;
    pthread_mutex_unlock(&_lock);
    log(context, message.UTF8String);
    pthread_mutex_lock(&_lock);
    _logsActive--;
    if (_logsActive == 0) {
        pthread_cond_broadcast(&_cond);
    }
    pthread_mutex_unlock(&_lock);
}

- (void)setComplete:(usb_complete_callback)complete context:(void *)context
{
    pthread_mutex_lock(&_lock);
    _complete = complete;
    _callbackContext = context;
    pthread_mutex_unlock(&_lock);
}

- (void)markDisconnected
{
    pthread_mutex_lock(&_lock);
    _deviceGone = YES;
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);
}

static int32_t PadLinkErrnoFromIOReturn(IOReturn status)
{
    switch (status) {
    case kIOReturnSuccess:
        return 0;
    case kIOReturnAborted:
        return -ECONNRESET;
    case kIOReturnNotOpen:
        return -EBADF;
    case kIOReturnNoDevice:
    case kIOReturnNotAttached:
    case kIOReturnOffline:
        return -ENODEV;
    case kIOReturnTimeout:
    case kIOReturnNotResponding:
        return -ETIMEDOUT;
    case kIOUSBPipeStalled:
        return -EPIPE;
    case kIOReturnNotPermitted:
    case kIOReturnNotPrivileged:
    case kIOReturnExclusiveAccess:
        return -EACCES;
    case kIOReturnBusy:
        return -EBUSY;
    case kIOReturnBadArgument:
        return -EINVAL;
    case kIOReturnNoMemory:
    case kIOReturnNoResources:
        return -ENOMEM;
    case kIOReturnOverrun:
        return -EOVERFLOW;
    case kIOReturnUnsupported:
        return -EOPNOTSUPP;
    default:
        return -EIO;
    }
}

static int32_t PadLinkErrnoFromNSError(NSError *error)
{
    if (error == nil) {
        return -EIO;
    }
    if ([error.domain isEqualToString:AAErrorDomain]) {
        switch ((AAErrorCode)error.code) {
        case AAErrorCodeAccessoryNotAccessible:
            return -EBUSY;
        case AAErrorCodeInvalidAccessoryState:
            return -EIO;
        case AAErrorCodeAccessoryListenerAlreadyRegistered:
            return -EEXIST;
        case AAErrorCodeInternal:
        default:
            return -EACCES;
        }
    }
    return PadLinkErrnoFromIOReturn((IOReturn)(uint32_t)error.code);
}

static NSString *PadLinkDescribeNSError(NSError *error)
{
    if (error == nil) {
        return @"none";
    }
    NSString *reason = error.localizedFailureReason;
    if (reason.length > 0) {
        return [NSString stringWithFormat:@"%@ (domain=%@ code=%ld reason=%@)",
                error.localizedDescription, error.domain, (long)error.code, reason];
    }
    return [NSString stringWithFormat:@"%@ (domain=%@ code=%ld)", error.localizedDescription,
            error.domain, (long)error.code];
}

static void PadLinkSetError(char *error, size_t errorCap, NSString *message)
{
    if (error != NULL && errorCap > 0) {
        snprintf(error, errorCap, "%s", message.UTF8String ?: "");
    }
}

static NSNumber *PadLinkRegistryNumber(io_registry_entry_t entry, CFStringRef key)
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

- (void)closeAccessoryAfterFailedClaim:(AAUSBAccessory *)accessory tag:(NSString *)tag
{
    if (accessory == nil) {
        return;
    }
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    [accessory closeWithCompletionHandler:^(NSError *error) {
        if (error != nil) {
            [self logMessage:[NSString stringWithFormat:@"%@ accessory close failed: %@", tag,
                              PadLinkDescribeNSError(error)]];
        }
        dispatch_semaphore_signal(semaphore);
    }];
    dispatch_time_t timeout =
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ACCESSORY_CLOSE_TIMEOUT_SECONDS * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(semaphore, timeout) != 0) {
        [self logMessage:[NSString stringWithFormat:@"%@ accessory close timed out; close continues asynchronously",
                          tag]];
    }
}

- (void)destroyInterfaces:(NSArray<IOUSBHostInterface *> *)interfaces
{
    for (IOUSBHostInterface *hostInterface in interfaces) {
        [hostInterface destroy];
    }
}

- (int)acquireInterfacesForDevice:(IOUSBHostDevice *)device
                    configuredNow:(BOOL)configuredNow
                       interfaces:(NSMutableArray<IOUSBHostInterface *> * _Nullable * _Nullable)interfacesOut
                            pipes:(NSMutableArray<IOUSBHostPipe *> * _Nullable * _Nullable)pipesOut
                    pipesByAddress:(NSMutableDictionary<NSNumber *, IOUSBHostPipe *> * _Nullable * _Nullable)pipesByAddressOut
                        endpoints:(padlink_accessory_endpoint *)endpoints
                     endpointCount:(int *)endpointCountOut
                            error:(NSString * _Nullable * _Nullable)errorOut
                           status:(int *)statusOut
{
    int attempts = configuredNow ? 20 : 1;
    for (int attempt = 0; attempt < attempts; attempt++) {
        NSMutableArray<IOUSBHostInterface *> *interfaces = [NSMutableArray array];
        NSMutableArray<IOUSBHostPipe *> *pipes = [NSMutableArray array];
        NSMutableDictionary<NSNumber *, IOUSBHostPipe *> *pipesByAddress = [NSMutableDictionary dictionary];
        padlink_accessory_endpoint discovered[PADLINK_ACCESSORY_MAX_ENDPOINTS];
        int discoveredCount = 0;
        NSUInteger interfaceServices = 0;
        NSError *hardError = nil;
        int hardStatus = 0;
        NSString *hardMessage = nil;

        io_iterator_t iterator = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryCreateIterator(device.ioService, kIOServicePlane, 0, &iterator);
        if (kr != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
            hardStatus = -EIO;
            hardMessage = [NSString stringWithFormat:
                           @"could not enumerate IOUSBHostInterface children of the accessory (kr=0x%X)",
                           (unsigned int)kr];
        } else {
            io_object_t child = IO_OBJECT_NULL;
            while ((child = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
                if (!IOObjectConformsTo(child, "IOUSBHostInterface")) {
                    IOObjectRelease(child);
                    continue;
                }
                interfaceServices++;
                NSNumber *alternateValue = PadLinkRegistryNumber(child, CFSTR("bAlternateSetting"));
                if (alternateValue != nil && alternateValue.unsignedIntValue != 0) {
                    IOObjectRelease(child);
                    continue;
                }
                NSError *initError = nil;
                IOUSBHostInterface *hostInterface =
                    [[IOUSBHostInterface alloc] initWithIOService:child
                                                          options:IOUSBHostObjectInitOptionsNone
                                                            queue:_serviceQueue
                                                            error:&initError
                                                  interestHandler:nil];
                IOObjectRelease(child);
                if (hostInterface == nil) {
                    hardStatus = PadLinkErrnoFromNSError(initError);
                    hardMessage = [NSString stringWithFormat:
                                   @"IOUSBHostInterface init failed (%@). App Sandbox needs the temporary IOKit user-client exception for AppleUSBHostFrameworkInterfaceClient, plus the Claim USB Accessory entitlement/profile.",
                                   PadLinkDescribeNSError(initError)];
                    break;
                }
                const IOUSBInterfaceDescriptor *interfaceDescriptor = hostInterface.interfaceDescriptor;
                if (interfaceDescriptor == NULL ||
                    interfaceDescriptor->bDescriptorType != kIOUSBDescriptorTypeInterface) {
                    [hostInterface destroy];
                    hardStatus = -EIO;
                    hardMessage = @"IOUSBHostInterface returned no interface descriptor";
                    break;
                }
                if (interfaceDescriptor->bAlternateSetting != 0) {
                    [hostInterface destroy];
                    continue;
                }
                [interfaces addObject:hostInterface];
                const IOUSBConfigurationDescriptor *configurationDescriptor =
                    hostInterface.configurationDescriptor;
                if (configurationDescriptor == NULL) {
                    hardStatus = -EIO;
                    hardMessage = [NSString stringWithFormat:
                                   @"interface %u has no configuration descriptor",
                                   (unsigned int)interfaceDescriptor->bInterfaceNumber];
                    break;
                }
                const IOUSBEndpointDescriptor *endpointDescriptor = NULL;
                while ((endpointDescriptor = IOUSBGetNextEndpointDescriptor(
                            configurationDescriptor, interfaceDescriptor,
                            (const IOUSBDescriptorHeader *)endpointDescriptor)) != NULL) {
                    uint8_t address = IOUSBGetEndpointAddress(endpointDescriptor);
                    uint8_t type = IOUSBGetEndpointType(endpointDescriptor);
                    if (address == 0 || type == kIOUSBEndpointTypeControl) {
                        continue;
                    }
                    NSError *pipeError = nil;
                    IOUSBHostPipe *pipe = [hostInterface copyPipeWithAddress:address error:&pipeError];
                    if (pipe == nil) {
                        hardStatus = PadLinkErrnoFromNSError(pipeError);
                        hardMessage = [NSString stringWithFormat:
                                       @"copyPipeWithAddress 0x%02X on interface %u failed: %@",
                                       (unsigned int)address,
                                       (unsigned int)interfaceDescriptor->bInterfaceNumber,
                                       PadLinkDescribeNSError(pipeError)];
                        break;
                    }
                    [pipes addObject:pipe];
                    pipesByAddress[@(address)] = pipe;
                    usb_transfer_kind kind = USB_TRANSFER_INTERRUPT;
                    if (type == kIOUSBEndpointTypeBulk) {
                        kind = USB_TRANSFER_BULK;
                    } else if (type == kIOUSBEndpointTypeIsochronous) {
                        kind = USB_TRANSFER_ISOCHRONOUS;
                    }
                    if (discoveredCount >= PADLINK_ACCESSORY_MAX_ENDPOINTS) {
                        hardStatus = -E2BIG;
                        hardMessage = @"accessory exposes too many endpoints";
                        break;
                    }
                    BOOL replaced = NO;
                    for (int i = 0; i < discoveredCount; i++) {
                        if (discovered[i].address == address) {
                            discovered[i].kind = kind;
                            replaced = YES;
                            break;
                        }
                    }
                    if (!replaced) {
                        discovered[discoveredCount].address = address;
                        discovered[discoveredCount].kind = kind;
                        discoveredCount++;
                    }
                }
                if (hardMessage != nil) {
                    break;
                }
            }
            IOObjectRelease(iterator);
        }

        if (hardMessage != nil) {
            [self destroyInterfaces:interfaces];
            if (errorOut != NULL) {
                *errorOut = hardMessage;
            }
            if (statusOut != NULL) {
                *statusOut = hardStatus != 0 ? hardStatus : -EIO;
            }
            return hardStatus != 0 ? hardStatus : -EIO;
        }
        if (interfaces.count == 0) {
            if (configuredNow && attempt + 1 < attempts) {
                usleep(100000);
                continue;
            }
            if (errorOut != NULL) {
                *errorOut = interfaceServices == 0
                    ? @"no IOUSBHostInterface children found for the opened accessory"
                    : @"no alternate-setting-0 IOUSBHostInterface could be created";
            }
            if (statusOut != NULL) {
                *statusOut = -ENODEV;
            }
            return -ENODEV;
        }

        pthread_mutex_lock(&_lock);
        int expectedCount = _endpointCount;
        padlink_accessory_endpoint expected[PADLINK_ACCESSORY_MAX_ENDPOINTS];
        for (int i = 0; i < expectedCount && i < PADLINK_ACCESSORY_MAX_ENDPOINTS; i++) {
            expected[i] = _endpoints[i];
        }
        BOOL compare = _snapshotConfigured && expectedCount > 0;
        pthread_mutex_unlock(&_lock);
        if (compare) {
            BOOL match = expectedCount == discoveredCount;
            for (int i = 0; match && i < expectedCount; i++) {
                BOOL found = NO;
                for (int j = 0; j < discoveredCount; j++) {
                    if (expected[i].address == discovered[j].address &&
                        expected[i].kind == discovered[j].kind) {
                        found = YES;
                        break;
                    }
                }
                if (!found) {
                    match = NO;
                }
            }
            if (!match) {
                [self destroyInterfaces:interfaces];
                if (errorOut != NULL) {
                    *errorOut = [NSString stringWithFormat:
                                 @"opened accessory endpoint pipes do not match its configuration descriptor (descriptor=%d pipes=%d)",
                                 expectedCount, discoveredCount];
                }
                if (statusOut != NULL) {
                    *statusOut = -EINVAL;
                }
                return -EINVAL;
            }
        }

        if (interfacesOut != NULL) {
            *interfacesOut = interfaces;
        }
        if (pipesOut != NULL) {
            *pipesOut = pipes;
        }
        if (pipesByAddressOut != NULL) {
            *pipesByAddressOut = pipesByAddress;
        }
        if (endpoints != NULL) {
            for (int i = 0; i < discoveredCount; i++) {
                endpoints[i] = discovered[i];
            }
        }
        if (endpointCountOut != NULL) {
            *endpointCountOut = discoveredCount;
        }
        if (statusOut != NULL) {
            *statusOut = 0;
        }
        return 0;
    }
    if (errorOut != NULL) {
        *errorOut = @"no IOUSBHostInterface became available after configuring the accessory";
    }
    if (statusOut != NULL) {
        *statusOut = -ENODEV;
    }
    return -ENODEV;
}

- (int)claimWithError:(char *)error errorCap:(size_t)errorCap
{
    pthread_mutex_lock(&_lock);
    if (_claimed || _claiming || _releasing || _releaseDeferred || _inFlight.count > 0 ||
        _callbackActive > 0) {
        pthread_mutex_unlock(&_lock);
        PadLinkSetError(error, errorCap,
                        [NSString stringWithFormat:@"device %s is still claimed or releasing a previous session; retry after it finishes",
                         _deviceInfo.busid]);
        return -EBUSY;
    }
    if (_deviceGone) {
        pthread_mutex_unlock(&_lock);
        PadLinkSetError(error, errorCap,
                        [NSString stringWithFormat:@"controller %s is unplugged or unassigned",
                         _deviceInfo.busid]);
        return -ENODEV;
    }
    _claiming = YES;
    pthread_mutex_unlock(&_lock);

    NSString *failureMessage = nil;
    int failureStatus = -EIO;
    AAUSBAccessory *openedAccessory = nil;
    IOUSBHostDevice *openedDevice = nil;
    AAUSBAccessory *accessory = nil;
    PadLinkOpenWaiter *waiter = nil;
    IOUSBHostDevice *device = nil;
    NSError *openError = nil;
    BOOL configuredNow = NO;
    NSError *configureError = nil;
    NSMutableArray<IOUSBHostInterface *> *interfaces = nil;
    NSMutableArray<IOUSBHostPipe *> *pipes = nil;
    NSMutableDictionary<NSNumber *, IOUSBHostPipe *> *pipesByAddress = nil;
    padlink_accessory_endpoint discovered[PADLINK_ACCESSORY_MAX_ENDPOINTS];
    int discoveredCount = 0;
    NSString *acquireError = nil;
    int acquireStatus = 0;
    int acquireResult = 0;
    NSDate *deadline = nil;
    NSUInteger configurationValue = 1;
    BOOL configured = NO;

    do {
        accessory = [_manager accessoryForRegistryID:_registryID];
        if (accessory == nil) {
            failureMessage = [NSString stringWithFormat:
                              @"controller %s is no longer assigned or attached; assign it from the menu bar Virtual Machine Accessories menu",
                              _deviceInfo.busid];
            failureStatus = -ENODEV;
            break;
        }
        openedAccessory = accessory;

        waiter = [[PadLinkOpenWaiter alloc] init];
        [accessory openWithServiceQueue:_serviceQueue
                      completionHandler:^(IOUSBHostDevice *openedDeviceResult, NSError *openResultError) {
            [waiter.condition lock];
            if (waiter.abandoned) {
                [waiter.condition unlock];
                if (openedDeviceResult != nil) {
                    dispatch_async(self->_closeQueue, ^{
                        [accessory closeWithCompletionHandler:^(NSError *closeError) {
                            if (closeError != nil) {
                                [self logMessage:[NSString stringWithFormat:
                                                  @"late accessory open close failed: %@",
                                                  PadLinkDescribeNSError(closeError)]];
                            }
                        }];
                    });
                }
                return;
            }
            waiter.device = openedDeviceResult;
            waiter.error = openResultError;
            waiter.done = YES;
            [waiter.condition signal];
            [waiter.condition unlock];
        }];

        deadline = [NSDate dateWithTimeIntervalSinceNow:ACCESSORY_OPEN_TIMEOUT_SECONDS];
        [waiter.condition lock];
        while (!waiter.done) {
            if (![waiter.condition waitUntilDate:deadline]) {
                break;
            }
        }
        if (!waiter.done) {
            waiter.abandoned = YES;
            [waiter.condition unlock];
            failureStatus = -ETIMEDOUT;
            failureMessage = [NSString stringWithFormat:
                              @"timed out opening controller %s via AccessoryAccess",
                              _deviceInfo.busid];
            openedAccessory = nil; // abandoned handler owns the late close
            break;
        }
        device = waiter.device;
        openError = waiter.error;
        [waiter.condition unlock];

        if (openError != nil || device == nil) {
            failureStatus = PadLinkErrnoFromNSError(openError);
            failureMessage = [NSString stringWithFormat:
                              @"AccessoryAccess open failed for %s: %@",
                              _deviceInfo.busid, PadLinkDescribeNSError(openError)];
            break;
        }
        openedDevice = device;

        if (device.configurationDescriptor == NULL) {
            configurationValue = _deviceInfo.configuration_value != 0
                ? _deviceInfo.configuration_value
                : 1;
            configured = [device configureWithValue:configurationValue
                                    matchInterfaces:YES
                                              error:&configureError];
            if (!configured) {
                failureStatus = PadLinkErrnoFromNSError(configureError);
                failureMessage = [NSString stringWithFormat:
                                  @"could not configure accessory %s (value %lu): %@",
                                  _deviceInfo.busid, (unsigned long)configurationValue,
                                  PadLinkDescribeNSError(configureError)];
                break;
            }
            configuredNow = YES;
        }

        if (![_manager hasAccessoryForRegistryID:_registryID]) {
            failureStatus = -ENODEV;
            failureMessage = [NSString stringWithFormat:
                              @"controller %s disconnected while opening", _deviceInfo.busid];
            break;
        }

        acquireResult = [self acquireInterfacesForDevice:device
                                               configuredNow:configuredNow
                                                  interfaces:&interfaces
                                                       pipes:&pipes
                                               pipesByAddress:&pipesByAddress
                                                   endpoints:discovered
                                                endpointCount:&discoveredCount
                                                       error:&acquireError
                                                      status:&acquireStatus];
        if (acquireResult != 0) {
            if (interfaces != nil) {
                [self destroyInterfaces:interfaces];
            }
            failureStatus = acquireStatus != 0 ? acquireStatus : acquireResult;
            failureMessage = acquireError ?: @"could not acquire accessory interfaces and pipes";
            break;
        }

        pthread_mutex_lock(&_lock);
        if (_deviceGone) {
            pthread_mutex_unlock(&_lock);
            [self destroyInterfaces:interfaces];
            failureStatus = -ENODEV;
            failureMessage = [NSString stringWithFormat:@"controller %s unplugged while opening",
                              _deviceInfo.busid];
            break;
        }
        _accessory = accessory;
        _device = device;
        _interfaces = interfaces;
        _pipes = pipes;
        _pipesByAddress = pipesByAddress;
        _endpointCount = discoveredCount;
        for (int i = 0; i < discoveredCount; i++) {
            _endpoints[i] = discovered[i];
        }
        _queues = [NSMutableDictionary dictionary];
        _inFlight = [NSMutableDictionary dictionary];
        _claimed = YES;
        _claiming = NO;
        _releasing = NO;
        _releaseDeferred = NO;
        _deviceGone = NO;
        _closeInProgress = NO;
        _closeCompleted = NO;
        pthread_cond_broadcast(&_cond);
        pthread_mutex_unlock(&_lock);

        [self logMessage:[NSString stringWithFormat:
                          @"opened accessory %llu via AccessoryAccess (config=%u interfaces=%lu pipes=%d)",
                          (unsigned long long)_registryID, (unsigned int)_deviceInfo.configuration_value,
                          (unsigned long)interfaces.count, discoveredCount]];
        return 0;
    } while (0);

    if (openedDevice != nil) {
        (void)openedDevice;
    }
    if (openedAccessory != nil) {
        [self closeAccessoryAfterFailedClaim:openedAccessory tag:@"claim failed"];
    }
    pthread_mutex_lock(&_lock);
    _claiming = NO;
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);
    PadLinkSetError(error, errorCap, failureMessage ?: @"AccessoryAccess claim failed");
    [self logMessage:failureMessage ?: @"AccessoryAccess claim failed"];
    return failureStatus != 0 ? failureStatus : -EIO;
}
- (int)startTransfer:(PadLinkPendingTransfer *)pending
{
    pthread_mutex_lock(&_enqueueLock);
    pthread_mutex_lock(&_lock);
    if (!_claimed || _releasing || _device == nil) {
        BOOL gone = _deviceGone || _device == nil;
        pthread_mutex_unlock(&_lock);
        pthread_mutex_unlock(&_enqueueLock);
        return gone ? -ENODEV : -EBADF;
    }
    if (_deviceGone) {
        pthread_mutex_unlock(&_lock);
        pthread_mutex_unlock(&_enqueueLock);
        return -ENODEV;
    }
    IOUSBHostDevice *device = _device;
    IOUSBHostPipe *pipe = pending.kind == USB_TRANSFER_CONTROL
        ? nil
        : _pipesByAddress[pending.endpointKey];
    if (pending.kind != USB_TRANSFER_CONTROL && pipe == nil) {
        pthread_mutex_unlock(&_lock);
        pthread_mutex_unlock(&_enqueueLock);
        return -EPIPE;
    }
    pthread_mutex_unlock(&_lock);

    int result = 0;
    if (pending.kind == USB_TRANSFER_CONTROL) {
        NSError *error = nil;
        BOOL ok = [device enqueueDeviceRequest:pending.deviceRequest
                                          data:pending.data
                             completionTimeout:0
                                         error:&error
                             completionHandler:^(IOReturn status, NSUInteger bytesTransferred) {
            [self completePending:pending
                           status:PadLinkErrnoFromIOReturn(status)
                            bytes:bytesTransferred];
        }];
        if (!ok) {
            result = PadLinkErrnoFromNSError(error);
        }
    } else {
        NSError *error = nil;
        BOOL ok = [pipe enqueueIORequestWithData:pending.data
                               completionTimeout:0
                                           error:&error
                               completionHandler:^(IOReturn status, NSUInteger bytesTransferred) {
            [self completePending:pending
                           status:PadLinkErrnoFromIOReturn(status)
                            bytes:bytesTransferred];
        }];
        if (!ok) {
            result = PadLinkErrnoFromNSError(error);
        }
    }
    pthread_mutex_unlock(&_enqueueLock);
    return result;
}

- (void)completePending:(PadLinkPendingTransfer *)pending
                 status:(int32_t)status
                  bytes:(NSUInteger)bytesTransferred
{
    NSNumber *key = pending.endpointKey;
    BOOL directionIn = pending.directionIn;
    uint32_t unlinkSeqnum = 0;
    int32_t numPackets = 0;
    uint32_t seqnum = 0;
    NSMutableData *data = nil;
    NSUInteger requestedLength = 0;
    usb_complete_callback complete = NULL;
    void *callbackContext = NULL;
    BOOL deliver = NO;

    pthread_mutex_lock(&_lock);
    BOOL wasInFlight = (_inFlight[key] == pending);
    if (wasInFlight) {
        [_inFlight removeObjectForKey:key];
    }
    unlinkSeqnum = pending.unlinkSeqnum;
    numPackets = pending.numPackets;
    seqnum = pending.seqnum;
    data = pending.data;
    requestedLength = pending.requestedLength;
    if (status == -ENODEV) {
        _deviceGone = YES;
    }
    complete = _complete;
    callbackContext = _callbackContext;
    deliver = !_releasing && complete != NULL;
    _callbackActive++;
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);

    uint32_t actual = 0;
    const uint8_t *dataPointer = NULL;
    if (directionIn && data != nil) {
        if (status == 0) {
            NSUInteger limit = data.length;
            if (requestedLength < limit && requestedLength > 0) {
                limit = requestedLength;
            }
            if (bytesTransferred < limit) {
                limit = bytesTransferred;
            }
            actual = (uint32_t)limit;
        }
        dataPointer = data.bytes;
    }

    if (deliver) {
        if (unlinkSeqnum != 0) {
            complete(callbackContext, USB_COMPLETION_UNLINK, unlinkSeqnum, status, NULL, 0, 0);
        } else {
            complete(callbackContext, USB_COMPLETION_SUBMIT, seqnum, status, dataPointer, actual,
                     numPackets);
        }
    }

    PadLinkPendingTransfer *next = nil;
    BOOL finishDeferred = NO;
    pthread_mutex_lock(&_lock);
    if (wasInFlight && !_releasing && !_deviceGone && _claimed) {
        NSMutableArray<PadLinkPendingTransfer *> *queue = _queues[key];
        if (queue.count > 0) {
            next = queue.firstObject;
            [queue removeObjectAtIndex:0];
            _inFlight[key] = next;
        }
    }
    _callbackActive--;
    if (_releaseDeferred && _claimed && _inFlight.count == 0 && _callbackActive == 0 &&
        !_closeInProgress) {
        finishDeferred = YES;
    }
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);

    if (next != nil) {
        int err = [self startTransfer:next];
        if (err != 0) {
            [self completePending:next status:err bytes:0];
        }
    }
    if (finishDeferred) {
        dispatch_async(_closeQueue, ^{
            [self finishDeferredRelease];
        });
    }
}

- (int)submitRequest:(const usb_submit_request *)request
{
    if (request->kind == USB_TRANSFER_CONTROL) {
        uint16_t wLength = (uint16_t)(request->setup[6] | (request->setup[7] << 8));
        if (request->out_length > USBIP_MAX_TRANSFER_BYTES) {
            return -EINVAL;
        }
        BOOL directionIn = (request->setup[0] & 0x80) != 0;
        NSMutableData *data = nil;
        if (wLength > 0) {
            if (!directionIn && (request->out_data == NULL || request->out_length < wLength)) {
                return -EINVAL;
            }
            data = [NSMutableData dataWithLength:wLength];
            if (data == nil) {
                return -ENOMEM;
            }
            if (!directionIn && request->out_data != NULL) {
                memcpy(data.mutableBytes, request->out_data, wLength);
            }
        }
        PadLinkPendingTransfer *pending = [[PadLinkPendingTransfer alloc] init];
        pending.seqnum = request->seqnum;
        pending.directionIn = directionIn;
        pending.kind = USB_TRANSFER_CONTROL;
        pending.endpointAddress = 0;
        pending.endpointKey = @(0);
        pending.data = data;
        pending.requestedLength = wLength;
        pending.numPackets = request->num_packets;
        IOUSBDeviceRequest deviceRequest;
        memset(&deviceRequest, 0, sizeof(deviceRequest));
        deviceRequest.bmRequestType = request->setup[0];
        deviceRequest.bRequest = request->setup[1];
        deviceRequest.wValue = (uint16_t)(request->setup[2] | (request->setup[3] << 8));
        deviceRequest.wIndex = (uint16_t)(request->setup[4] | (request->setup[5] << 8));
        deviceRequest.wLength = wLength;
        pending.deviceRequest = deviceRequest;
        return [self enqueuePending:pending];
    }
    if (request->kind == USB_TRANSFER_BULK || request->kind == USB_TRANSFER_INTERRUPT) {
        if (request->buffer_length > USBIP_MAX_TRANSFER_BYTES ||
            request->out_length > USBIP_MAX_TRANSFER_BYTES) {
            return -EINVAL;
        }
        BOOL directionIn = request->direction_in != 0;
        NSUInteger length = directionIn ? request->buffer_length : request->out_length;
        NSMutableData *data = nil;
        if (length > 0) {
            if (!directionIn && request->out_data == NULL) {
                return -EINVAL;
            }
            data = [NSMutableData dataWithLength:length];
            if (data == nil) {
                return -ENOMEM;
            }
            if (!directionIn) {
                memcpy(data.mutableBytes, request->out_data,
                       request->out_length < length ? request->out_length : length);
            }
        }
        PadLinkPendingTransfer *pending = [[PadLinkPendingTransfer alloc] init];
        pending.seqnum = request->seqnum;
        pending.directionIn = directionIn;
        pending.kind = request->kind;
        pending.endpointAddress = request->endpoint_address;
        pending.endpointKey = @(request->endpoint_address);
        pending.data = data;
        pending.requestedLength = length;
        pending.numPackets = request->num_packets;
        return [self enqueuePending:pending];
    }
    return -EINVAL;
}

- (int)enqueuePending:(PadLinkPendingTransfer *)pending
{
    BOOL startNow = NO;
    pthread_mutex_lock(&_lock);
    if (!_claimed || _device == nil || _releasing || _deviceGone || _releaseDeferred) {
        pthread_mutex_unlock(&_lock);
        return -ENODEV;
    }
    NSMutableArray<PadLinkPendingTransfer *> *queue = _queues[pending.endpointKey];
    if (queue == nil) {
        queue = [NSMutableArray array];
        _queues[pending.endpointKey] = queue;
    }
    [queue addObject:pending];
    if (_inFlight[pending.endpointKey] == nil) {
        _inFlight[pending.endpointKey] = pending;
        startNow = YES;
    }
    pthread_mutex_unlock(&_lock);

    if (!startNow) {
        return 0;
    }
    int err = [self startTransfer:pending];
    if (err != 0) {
        pthread_mutex_lock(&_lock);
        if (_inFlight[pending.endpointKey] == pending) {
            [_inFlight removeObjectForKey:pending.endpointKey];
        }
        NSMutableArray<PadLinkPendingTransfer *> *queued = _queues[pending.endpointKey];
        [queued removeObjectIdenticalTo:pending];
        pthread_cond_broadcast(&_cond);
        pthread_mutex_unlock(&_lock);
    }
    return err;
}

- (int)unlinkTarget:(uint32_t)targetSeqnum unlinkSeqnum:(uint32_t)unlinkSeqnum
{
    pthread_mutex_lock(&_lock);
    if (!_claimed || _releasing) {
        pthread_mutex_unlock(&_lock);
        return 0;
    }
    NSNumber *queuedKey = nil;
    PadLinkPendingTransfer *queued = nil;
    for (NSNumber *key in _queues) {
        NSMutableArray<PadLinkPendingTransfer *> *queue = _queues[key];
        for (PadLinkPendingTransfer *candidate in queue) {
            if (candidate.seqnum == targetSeqnum) {
                queuedKey = key;
                queued = candidate;
                break;
            }
        }
        if (queued != nil) {
            break;
        }
    }
    if (queued != nil) {
        if (queued.unlinkSeqnum == 0) {
            queued.unlinkSeqnum = unlinkSeqnum;
        }
        uint32_t seq = queued.unlinkSeqnum;
        [_queues[queuedKey] removeObjectIdenticalTo:queued];
        usb_complete_callback complete = _complete;
        void *callbackContext = _callbackContext;
        BOOL deliver = !_releasing && complete != NULL;
        if (deliver) {
            _callbackActive++;
        }
        pthread_cond_broadcast(&_cond);
        pthread_mutex_unlock(&_lock);
        if (deliver) {
            complete(callbackContext, USB_COMPLETION_UNLINK, seq, -ECONNRESET, NULL, 0, 0);
            pthread_mutex_lock(&_lock);
            _callbackActive--;
            pthread_cond_broadcast(&_cond);
            pthread_mutex_unlock(&_lock);
        }
        return 1;
    }

    NSNumber *flightKey = nil;
    PadLinkPendingTransfer *pending = nil;
    for (NSNumber *key in _inFlight) {
        PadLinkPendingTransfer *candidate = _inFlight[key];
        if (candidate.seqnum == targetSeqnum) {
            flightKey = key;
            pending = candidate;
            break;
        }
    }
    if (pending == nil) {
        pthread_mutex_unlock(&_lock);
        return 0;
    }
    if (pending.unlinkSeqnum == 0) {
        pending.unlinkSeqnum = unlinkSeqnum;
    }
    BOOL isControl = pending.kind == USB_TRANSFER_CONTROL;
    IOUSBHostDevice *device = isControl ? _device : nil;
    IOUSBHostPipe *pipe = isControl ? nil : _pipesByAddress[flightKey];
    pthread_mutex_unlock(&_lock);

    NSError *abortError = nil;
    if (isControl) {
        if (device != nil) {
            [device abortDeviceRequestsWithOption:IOUSBHostAbortOptionAsynchronous error:&abortError];
        }
    } else if (pipe != nil) {
        [pipe abortWithOption:IOUSBHostAbortOptionAsynchronous error:&abortError];
    }
    if (abortError != nil) {
        [self logMessage:[NSString stringWithFormat:@"unlink abort for seq %u reported: %@",
                          targetSeqnum, PadLinkDescribeNSError(abortError)]];
    }
    return 1;
}

- (void)finalizeCloseWithError:(NSError *)error
{
    uint64_t registryID = 0;
    pthread_mutex_lock(&_lock);
    registryID = _registryID;
    pthread_mutex_unlock(&_lock);
    if (error != nil) {
        [self logMessage:[NSString stringWithFormat:@"accessory close failed: %@",
                          PadLinkDescribeNSError(error)]];
    } else {
        [self logMessage:[NSString stringWithFormat:@"accessory close=ok registryID=%llu",
                          (unsigned long long)registryID]];
    }

    pthread_mutex_lock(&_lock);
    _device = nil;
    _accessory = nil;
    _claimed = NO;
    _releasing = NO;
    _releaseDeferred = NO;
    _closeInProgress = NO;
    _closeCompleted = YES;
    _queues = [NSMutableDictionary dictionary];
    _inFlight = [NSMutableDictionary dictionary];
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);
}

- (BOOL)beginClose:(BOOL)wait
{
    pthread_mutex_lock(&_lock);
    if (_closeInProgress || _closeCompleted) {
        pthread_mutex_unlock(&_lock);
        return _closeCompleted;
    }
    _closeInProgress = YES;
    _closeCompleted = NO;
    AAUSBAccessory *accessory = _accessory;
    NSMutableArray<IOUSBHostInterface *> *interfaces = _interfaces;
    _interfaces = nil;
    _pipes = nil;
    _pipesByAddress = nil;
    pthread_mutex_unlock(&_lock);

    [self destroyInterfaces:interfaces];
    if (accessory == nil) {
        [self finalizeCloseWithError:nil];
        return YES;
    }
    [accessory closeWithCompletionHandler:^(NSError *closeError) {
        [self finalizeCloseWithError:closeError];
    }];
    if (!wait) {
        return NO;
    }
    pthread_mutex_lock(&_lock);
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += ACCESSORY_CLOSE_TIMEOUT_SECONDS;
    while (!_closeCompleted) {
        int rc = pthread_cond_timedwait(&_cond, &_lock, &deadline);
        if (rc == ETIMEDOUT) {
            break;
        }
    }
    BOOL completed = _closeCompleted;
    if (!completed) {
        _releaseDeferred = YES;
    }
    pthread_mutex_unlock(&_lock);
    if (!completed) {
        [self logMessage:[NSString stringWithFormat:
                          @"accessory close still pending; deferring finalization for %s",
                          _deviceInfo.busid]];
    }
    return completed;
}

- (void)finishDeferredRelease
{
    pthread_mutex_lock(&_lock);
    BOOL shouldClose = _releaseDeferred && _claimed && _inFlight.count == 0 &&
                       _callbackActive == 0 && !_closeInProgress && !_closeCompleted;
    pthread_mutex_unlock(&_lock);
    if (shouldClose) {
        [self beginClose:NO];
    }
}

- (int)releaseClaim
{
    pthread_mutex_lock(&_lock);
    if (!_claimed) {
        pthread_mutex_unlock(&_lock);
        return 1;
    }
    if (_releaseDeferred) {
        pthread_mutex_unlock(&_lock);
        return 0;
    }
    if (_releasing) {
        pthread_mutex_unlock(&_lock);
        return 0;
    }
    pthread_mutex_unlock(&_lock);

    pthread_mutex_lock(&_enqueueLock);
    pthread_mutex_lock(&_lock);
    if (!_claimed) {
        pthread_mutex_unlock(&_lock);
        pthread_mutex_unlock(&_enqueueLock);
        return 1;
    }
    if (_releasing) {
        pthread_mutex_unlock(&_lock);
        pthread_mutex_unlock(&_enqueueLock);
        return 0;
    }
    _releasing = YES;
    _complete = NULL;
    _callbackContext = NULL;
    for (NSNumber *key in _queues) {
        [_queues[key] removeAllObjects];
    }
    IOUSBHostDevice *device = _device;
    NSDictionary<NSNumber *, IOUSBHostPipe *> *pipes = [_pipesByAddress copy];
    NSArray<NSNumber *> *keys = _inFlight.allKeys;
    pthread_mutex_unlock(&_lock);
    pthread_mutex_unlock(&_enqueueLock);

    for (NSNumber *key in keys) {
        NSError *abortError = nil;
        if (key.unsignedIntValue == 0) {
            if (device != nil) {
                [device abortDeviceRequestsWithOption:IOUSBHostAbortOptionAsynchronous
                                                error:&abortError];
            }
        } else {
            IOUSBHostPipe *pipe = pipes[key];
            if (pipe != nil) {
                [pipe abortWithOption:IOUSBHostAbortOptionAsynchronous error:&abortError];
            }
        }
        if (abortError != nil) {
            [self logMessage:[NSString stringWithFormat:
                              @"release abort on endpoint %@ reported: %@", key,
                              PadLinkDescribeNSError(abortError)]];
        }
    }

    pthread_mutex_lock(&_lock);
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += CANCEL_DRAIN_TIMEOUT_SECONDS;
    while (_inFlight.count > 0) {
        int rc = pthread_cond_timedwait(&_cond, &_lock, &deadline);
        if (rc == ETIMEDOUT) {
            break;
        }
    }
    while (_callbackActive > 0) {
        pthread_cond_wait(&_cond, &_lock);
    }
    BOOL timedOut = _inFlight.count > 0;
    if (timedOut) {
        _releaseDeferred = YES;
    }
    pthread_mutex_unlock(&_lock);
    if (timedOut) {
        [self logMessage:[NSString stringWithFormat:
                          @"accessory transfers still pending after %ds; deferring close of %s until cancellation drains",
                          CANCEL_DRAIN_TIMEOUT_SECONDS, _deviceInfo.busid]];
        return 0;
    }
    return [self beginClose:YES] ? 1 : 0;
}

- (int)describeEndpoint:(uint8_t)address kind:(usb_transfer_kind *)kindOut
{
    pthread_mutex_lock(&_lock);
    int found = 0;
    for (int i = 0; i < _endpointCount; i++) {
        if (_endpoints[i].address == address) {
            if (kindOut != NULL) {
                *kindOut = _endpoints[i].kind;
            }
            found = 1;
            break;
        }
    }
    pthread_mutex_unlock(&_lock);
    return found;
}

- (int)isConnected
{
    pthread_mutex_lock(&_lock);
    BOOL gone = _deviceGone;
    pthread_mutex_unlock(&_lock);
    if (gone) {
        return 0;
    }
    return [_manager hasAccessoryForRegistryID:_registryID] ? 1 : 0;
}

- (void)disableLogging
{
    pthread_mutex_lock(&_lock);
    _logEnabled = NO;
    while (_logsActive > 0) {
        pthread_cond_wait(&_cond, &_lock);
    }
    _logFunction = NULL;
    _logContext = NULL;
    pthread_mutex_unlock(&_lock);
}

@end

static int accessory_claim(usb_backend *backend, char *error, size_t error_cap)
{
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    return [state claimWithError:error errorCap:error_cap];
}

static int accessory_release(usb_backend *backend)
{
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    return [state releaseClaim];
}

static int accessory_submit(usb_backend *backend, const usb_submit_request *request)
{
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    return [state submitRequest:request];
}

static int accessory_unlink(usb_backend *backend, uint32_t target_seqnum, uint32_t unlink_seqnum)
{
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    return [state unlinkTarget:target_seqnum unlinkSeqnum:unlink_seqnum];
}

static int accessory_describe_endpoint(usb_backend *backend, uint8_t address,
                                       usb_transfer_kind *kind_out)
{
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    return [state describeEndpoint:address kind:kind_out];
}

static int accessory_is_connected(usb_backend *backend)
{
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    return [state isConnected];
}

static void accessory_set_callbacks(usb_backend *backend, usb_complete_callback complete,
                                    void *context)
{
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    [state setComplete:complete context:context];
}

static void accessory_destroy(usb_backend *backend)
{
    if (backend == NULL) {
        return;
    }
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    int released = [state releaseClaim];
    if (!released) {
        [state disableLogging];
        fprintf(stderr,
                "padlink-share: accessory transfers still pending at shutdown; leaving %s backend open for process exit\n",
                backend->device.busid);
        return;
    }
    void *rawState = backend->state;
    backend->state = NULL;
    PadLinkAccessoryBackendState *owned =
        (__bridge_transfer PadLinkAccessoryBackendState *)rawState;
    (void)owned;
    free(backend);
}

static const usb_backend_ops accessory_ops = {
    .claim = accessory_claim,
    .release = accessory_release,
    .submit = accessory_submit,
    .unlink = accessory_unlink,
    .describe_endpoint = accessory_describe_endpoint,
    .is_connected = accessory_is_connected,
    .set_callbacks = accessory_set_callbacks,
    .destroy = accessory_destroy,
};

void padlink_accessory_backend_set_log(usb_backend *backend,
                                       void (*log)(void *context, const char *line),
                                       void *context)
{
    if (backend == NULL) {
        return;
    }
    backend->log = log;
    backend->log_context = context;
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    [state setLogFunction:log context:context];
}

void padlink_accessory_backend_mark_disconnected(usb_backend *backend)
{
    if (backend == NULL) {
        return;
    }
    PadLinkAccessoryBackendState *state =
        (__bridge PadLinkAccessoryBackendState *)backend->state;
    [state markDisconnected];
}

usb_backend *padlink_accessory_backend_create(PadLinkAccessoryManager *manager,
                                              uint64_t registry_id, const char *expected_busid,
                                              char *error, size_t error_cap)
{
    if (manager == nil) {
        PadLinkSetError(error, error_cap, @"AccessoryAccess manager is unavailable");
        return NULL;
    }
    AAUSBAccessory *accessory = [manager accessoryForRegistryID:registry_id];
    if (accessory == nil) {
        PadLinkSetError(error, error_cap,
                        [NSString stringWithFormat:
                         @"controller registryID %llu is not assigned or attached; assign it from the menu bar Virtual Machine Accessories menu",
                         (unsigned long long)registry_id]);
        return NULL;
    }
    padlink_accessory_snapshot snapshot;
    char parseError[256] = {0};
    int parsed = PadLinkAccessoryParseSnapshot(accessory, &snapshot, parseError, sizeof(parseError));
    if (parsed != 0) {
        PadLinkSetError(error, error_cap,
                        [NSString stringWithFormat:@"could not read controller descriptors: %s",
                         parseError[0] != '\0' ? parseError : "unknown error"]);
        return NULL;
    }
    if (expected_busid != NULL && expected_busid[0] != '\0' &&
        strcmp(expected_busid, snapshot.info.busid) != 0) {
        PadLinkSetError(error, error_cap,
                        [NSString stringWithFormat:
                         @"selected controller busid %s does not match current accessory busid %s",
                         expected_busid, snapshot.info.busid]);
        return NULL;
    }
    const char *kind = steam_controller_kind(snapshot.info.vendor_id, snapshot.info.product_id);
    if (kind == NULL) {
        PadLinkSetError(error, error_cap, @"selected accessory is not an allowlisted Steam Controller");
        return NULL;
    }

    usb_backend *backend = calloc(1, sizeof(*backend));
    if (backend == NULL) {
        PadLinkSetError(error, error_cap, @"out of memory");
        return NULL;
    }
    NSString *kindString = [NSString stringWithUTF8String:kind];
    PadLinkAccessoryBackendState *state =
        [[PadLinkAccessoryBackendState alloc] initWithManager:manager
                                                   registryID:registry_id
                                                     snapshot:&snapshot
                                                         kind:kindString];
    if (state == nil) {
        free(backend);
        PadLinkSetError(error, error_cap, @"out of memory");
        return NULL;
    }
    backend->ops = &accessory_ops;
    backend->state = (__bridge_retained void *)state;
    backend->is_mock = 0;
    backend->name = "accessory backend";
    backend->device = snapshot.info;
    [state setLogFunction:NULL context:NULL];
    return backend;
}
