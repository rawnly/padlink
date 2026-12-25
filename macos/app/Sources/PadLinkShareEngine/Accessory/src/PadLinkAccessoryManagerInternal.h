#import "PadLinkAccessory.h"

#import <AccessoryAccess/AccessoryAccess.h>

#include "padlink_accessory_descriptor.h"

NS_ASSUME_NONNULL_BEGIN

@interface PadLinkAccessorySnapshot (Internal)
- (instancetype)initWithRegistryID:(uint64_t)registryID
                             busID:(NSString *)busID
                             kind:(NSString *)kind
                         vendorID:(uint16_t)vendorID
                        productID:(uint16_t)productID
                        bcdDevice:(uint16_t)bcdDevice
                   interfaceCount:(NSUInteger)interfaceCount
                            speed:(uint32_t)speed
                       configured:(BOOL)configured;
@end

@interface PadLinkAccessoryManager (Internal)
/// Thread-safe lookup used by the claim/open backend.
- (nullable AAUSBAccessory *)accessoryForRegistryID:(uint64_t)registryID;
- (BOOL)hasAccessoryForRegistryID:(uint64_t)registryID;
@end

/// Read-only IORegistry lookup of kUSBSerialNumberString on the IOUSBHostDevice matching
/// registryID and VID/PID. Returns nil when the lookup is denied (sandbox), ambiguous (several
/// identical devices and none has this registryID) or the property is absent; callers then
/// keep the registryID busid.
NSString * _Nullable PadLinkAccessorySerialNumber(uint64_t registryID, uint16_t vendorID,
                                                  uint16_t productID);

/// Parses cached AccessoryAccess descriptors with the stable serial-derived busid when
/// available, falling back to the registryID busid. Listing snapshots and claim-time parsing
/// both go through here so busid and expected_busid always agree.
int PadLinkAccessoryParseSnapshot(AAUSBAccessory *accessory, padlink_accessory_snapshot *snapshot,
                                  char *error, size_t error_cap);

NS_ASSUME_NONNULL_END
