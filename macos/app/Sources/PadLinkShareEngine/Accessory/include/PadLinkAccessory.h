#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Descriptor-derived identity of one assigned allowlisted accessory.
API_AVAILABLE(macos(27.0))
@interface PadLinkAccessorySnapshot : NSObject

@property (nonatomic, readonly) uint64_t registryID;
@property (nonatomic, copy, readonly) NSString *busID;
@property (nonatomic, copy, readonly) NSString *kind;
@property (nonatomic, readonly) uint16_t vendorID;
@property (nonatomic, readonly) uint16_t productID;
@property (nonatomic, readonly) uint16_t bcdDevice;
@property (nonatomic, readonly) NSUInteger interfaceCount;
@property (nonatomic, readonly) uint32_t speed;
@property (nonatomic, readonly, getter=isConfigured) BOOL configured;

@end

typedef void (^PadLinkAccessorySnapshotsCallback)(NSArray<PadLinkAccessorySnapshot *> *snapshots);
typedef void (^PadLinkAccessoryRegisterCallback)(NSArray<PadLinkAccessorySnapshot *> *snapshots,
                                                 NSError * _Nullable error);

/// Process-wide AccessoryAccess listener. Registers exact allowlisted VID:PIDs with the
/// legacy IOProviderClass=IOUSBDevice criteria and never opens or claims an accessory.
API_AVAILABLE(macos(27.0))
@interface PadLinkAccessoryManager : NSObject

+ (instancetype)new NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;

@property (class, nonatomic, readonly) PadLinkAccessoryManager *shared;

/// Invoked on the main queue whenever assigned allowlisted accessories connect or disconnect.
@property (nonatomic, copy, nullable) PadLinkAccessorySnapshotsCallback snapshotsChangedHandler;

- (BOOL)isRegistered;
/// Registers once; returns the current assigned allowlisted snapshots. Idempotent while registered.
- (void)registerListenerWithCompletion:(PadLinkAccessoryRegisterCallback)completion;
- (void)refreshSnapshotsWithCompletion:(PadLinkAccessorySnapshotsCallback)completion;
- (void)unregisterListenerWithCompletion:(void (^)(void))completion;

@end

/// One in-process USB/IP Share session for a selected registryID. Starts binding/listening and
/// the server thread; opening/claiming the accessory happens only on the first USB/IP IMPORT.
API_AVAILABLE(macos(27.0))
@interface PadLinkAccessorySession : NSObject

- (nullable instancetype)initWithRegistryID:(uint64_t)registryID
                                      busID:(NSString *)busID
                              listenAddress:(NSString *)listenIPv4
                                       port:(int)port
                                  shareName:(NSString *)shareName
                                  logHandler:(void (^)(BOOL isStdout, NSString *line))logHandler
                                 exitHandler:(void (^)(int32_t status))exitHandler
                                      error:(NSError * _Nullable * _Nullable)error;

- (void)requestStop;
/// Must be called after the exit handler has fired (or when abandoning the session); joins the
/// server thread, releases/attempts close, and releases the session. Not for the exit thread.
- (void)destroy;

@end

NS_ASSUME_NONNULL_END
