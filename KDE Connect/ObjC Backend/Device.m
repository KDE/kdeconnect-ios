/*
 * SPDX-FileCopyrightText: 2014 YANG Qiao <yangqiao0505@me.com>
 *                         2020 Weixuan Xiao <veyx.shaw@gmail.com>
 *                         2021 Lucas Wang <lucas.wang@tuta.io>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

// Original header below:
//Copyright 29/4/14  YANG Qiao yangqiao0505@me.com
//kdeconnect is distributed under two licenses.
//
//* The Mozilla Public License (MPL) v2.0
//
//or
//
//* The General Public License (GPL) v2.1
//
//----------------------------------------------------------------------
//
//Software distributed under these licenses is distributed on an "AS
//IS" basis, WITHOUT WARRANTY OF ANY KIND, either express or
//implied. See the License for the specific language governing rights
//and limitations under the License.
//kdeconnect is distributed under both the GPL and the MPL. The MPL
//notice, reproduced below, covers the use of either of the licenses.
//
//---------------------------------------------------------------------

#import "Device.h"
//#import "BackgroundService.h"
#import "KDE_Connect-Swift.h"
@import os.log;
#import <os/lock.h>

PluginID const PluginIDPing        = @"Ping";
PluginID const PluginIDShare       = @"Share";
PluginID const PluginIDFindMyPhone = @"FindMyPhone";
PluginID const PluginIDBattery     = @"Battery";
PluginID const PluginIDClipboard   = @"Clipboard";
PluginID const PluginIDRemoteInput = @"RemoteInput";
PluginID const PluginIDPresenter   = @"Presenter";
PluginID const PluginIDRunCommand  = @"RunCommand";
static const NSTimeInterval kPairingTimeout = 30.0;
static const NSInteger allowedTimestampDifferenceSeconds = 1800; // 30 minutes

@implementation Device {
    NSDictionary<PluginID, id<Plugin>> *_plugins;
    NSDictionary<PluginID, NSNumber *> *_pluginsEnableStatus;
    os_unfair_lock _pluginsLock;
    os_log_t logger;
}

@synthesize _pairingTimestamp;
@synthesize _deviceInfo;
@synthesize _pairStatus;
@synthesize deviceDelegate;
@synthesize _links;


- (NSDictionary<PluginID, id<Plugin>> *)plugins
{
    os_unfair_lock_lock(&_pluginsLock);
    NSDictionary<PluginID, id<Plugin>> *plugins = _plugins;
    os_unfair_lock_unlock(&_pluginsLock);
    return plugins;
}

- (void)setPlugins:(NSDictionary<PluginID, id<Plugin>> *)plugins
{
    NSDictionary<PluginID, id<Plugin>> *copy = [plugins copy];
    os_unfair_lock_lock(&_pluginsLock);
    _plugins = copy;
    os_unfair_lock_unlock(&_pluginsLock);
}
@synthesize _failedPlugins;
//@synthesize _testDevice;

- (NSDictionary<PluginID, NSNumber *> *)pluginsEnableStatus
{
    os_unfair_lock_lock(&_pluginsLock);
    NSDictionary<PluginID, NSNumber *> *pluginsEnableStatus = _pluginsEnableStatus;
    os_unfair_lock_unlock(&_pluginsLock);
    return pluginsEnableStatus;
}

- (void)setPluginsEnableStatus:(NSDictionary<PluginID, NSNumber *> *)pluginsEnableStatus
{
    NSDictionary<PluginID, NSNumber *> *copy = [pluginsEnableStatus copy];
    os_unfair_lock_lock(&_pluginsLock);
    _pluginsEnableStatus = copy;
    os_unfair_lock_unlock(&_pluginsLock);
}

// TODO: plugins should be saving their own preferences
// Plugin-specific persistent data are stored in the Device object. Plugin objects contain runtime
// data only and are therefore NOT stored persistently
// Remote Input
@synthesize _cursorSensitivity;
// Presenter
@synthesize _pointerSensitivity;

- (instancetype)initWithLink:(BaseLink*)link
                              delegate:(id<DeviceDelegate>)deviceDelegate {
    if (self = [super init]) {
        logger = os_log_create([NSString kdeConnectOSLogSubsystem].UTF8String,
                               NSStringFromClass([self class]).UTF8String);
        _pairStatus = NotPaired;
        _deviceInfo = [link _deviceInfo];
        _links = [NSMutableArray arrayWithCapacity:1];
        _pluginsLock = OS_UNFAIR_LOCK_INIT;
        _plugins = @{};
        _failedPlugins = [NSMutableArray arrayWithCapacity:1];
        _pluginsEnableStatus = @{};
        self.deviceDelegate = deviceDelegate;
        _cursorSensitivity = 3.0;
#if !TARGET_OS_OSX
        _hapticStyle = 0;
#endif
        _pointerSensitivity = 3.0;
        [self addLink:link];
    }
    return self;
}

- (os_log_type_t)debugLogLevel {
    if ([KdeConnectSettings shared].isDebuggingDiscovery) {
        return OS_LOG_TYPE_INFO;
    }
    return OS_LOG_TYPE_DEBUG;
}

#pragma mark Link-related Functions

- (void)addLink:(BaseLink*)link {
    os_log_with_type(logger, OS_LOG_TYPE_INFO, "add link to %{mask.hash}@",_deviceInfo.id);
    NSUInteger count;
    @synchronized (_links) {
        [_links addObject:link];
        [link setLinkDelegate:self];
        count = [_links count];
    }
    
    BOOL hasChanges = [self updateDeviceInfo:[link _deviceInfo]];
    
    if (count == 1) {
        // Like Android (which destroys the plugins while the device is unreachable), start with
        // new plugins on reconnection, so no state from the previous connection is kept
        [self reloadPluginsKeepingLoaded:NO];
    } else if (hasChanges) {
        [self reloadPlugins];
    }
    
    if (count == 1) {
        os_log_with_type(logger, self.debugLogLevel, "one link available");
        if (deviceDelegate) {
            [deviceDelegate onDeviceReachableStatusChanged:self];
        }
    }
}

- (BOOL)updateDeviceInfo:(DeviceInfo *)newDeviceInfo {
    BOOL hasChanges = NO;
    NSString *name = _deviceInfo.name;
    DeviceType type = _deviceInfo.type;
    NSInteger protocolVersion = _deviceInfo.protocolVersion;
    if (![name isEqualToString:newDeviceInfo.name] || type != newDeviceInfo.type || protocolVersion != newDeviceInfo.protocolVersion) {
        hasChanges = YES;
        name = newDeviceInfo.name;
        type = newDeviceInfo.type;
        protocolVersion = newDeviceInfo.protocolVersion;
    }
    
    NSArray<NSString *> *incomingCapabilities = _deviceInfo.incomingCapabilities;
    NSArray<NSString *> *outgoingCapabilities = _deviceInfo.outgoingCapabilities;
    NSArray<NSString *> *newIncomingCapabilities = newDeviceInfo.incomingCapabilities;
    NSArray<NSString *> *newOutgoingCapabilities = newDeviceInfo.outgoingCapabilities;
    if (newIncomingCapabilities.count > 0 &&
        newOutgoingCapabilities.count > 0 &&
        (
         ![[NSSet setWithArray:incomingCapabilities] isEqualToSet:[NSSet setWithArray:newIncomingCapabilities]] ||
         ![[NSSet setWithArray:outgoingCapabilities] isEqualToSet:[NSSet setWithArray:newOutgoingCapabilities]]
        )
    ) {
        hasChanges = YES;
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "Updating supported plugins according to new capabilities");
        incomingCapabilities = newIncomingCapabilities;
        outgoingCapabilities = newOutgoingCapabilities;
    }
    
    // The certificate of a device must never change: we always keep the one we already have
    if (![(__bridge id)_deviceInfo.cert isEqual:(__bridge id)newDeviceInfo.cert]) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "certificate of %{mask.hash}@ changed, ignoring the new one", _deviceInfo.id);
    }
    
    if (hasChanges) {
        _deviceInfo = [[DeviceInfo alloc] initWithId:_deviceInfo.id
                                                name:name
                                                type:type
                                                cert:_deviceInfo.cert
                                     protocolVersion:protocolVersion
                                incomingCapabilities:incomingCapabilities
                                outgoingCapabilities:outgoingCapabilities];
        // Unlike Android, we also store the capabilities, so we save on any change
        if ([self isPaired] && [deviceDelegate respondsToSelector:@selector(onDeviceInfoChanged:)]) {
            [deviceDelegate onDeviceInfoChanged:self];
        }
    }
    
    return hasChanges;
}

// FIXME: This doesn't get called when connection is cut (e.g wifi off) from the remote device
- (void) onLinkDestroyed:(BaseLink *)link
{
    os_log_with_type(logger, self.debugLogLevel, "device on link destroyed");
    NSUInteger count;
    @synchronized (_links) {
        if (![_links containsObject:link]) {
            // Already handled (e.g. a local disconnect racing a remote one on another thread)
            return;
        }
        [_links removeObject:link];
        count = [_links count];
    }
    os_log_with_type(logger, self.debugLogLevel, "remove link ; %lu remaining", count);
    if (count == 0) {
        os_log_with_type(logger, self.debugLogLevel, "no available link");
        if (deviceDelegate) {
            [deviceDelegate onDeviceReachableStatusChanged:self];
            // No, we don't want to remove the plugins because IF the device is coming back online later, we want to still have to ready
            //[_plugins removeAllObjects];
            //[_failedPlugins removeAllObjects];
        }
    }
    if (deviceDelegate) {
        [deviceDelegate onLinkDestroyed:link];
    }
}

- (BOOL) sendPacket:(NetworkPacket *)np tag:(long)tag
{
    os_log_with_type(logger, self.debugLogLevel, "device send packet");
    @synchronized (_links) {
        for (BaseLink *link in _links) {
            if ([link sendPacket:np tag:tag]) {
                return true;
            }
        }
    }
    return false;
}

- (void)onPacket:(NetworkPacket *)np sentWithPacketTag:(long)tag {
    os_log_with_type(logger, self.debugLogLevel, "device on send success");
    if (tag==PACKET_TAG_PAIR) {
        if (_pairStatus==RequestedByPeer) {
            [self pairingDone];
        }
    } else if (tag == PACKET_TAG_PAYLOAD){
        os_log_with_type(logger, self.debugLogLevel, "Last payload sent successfully, sending next one");
        for (id<Plugin> plugin in [self.plugins allValues]) {
            if ([plugin respondsToSelector:@selector(onPacket:sentWithPacketTag:)]) {
                [plugin onPacket:np sentWithPacketTag:tag];
            }
        }
    }
}

- (void)onPacket:(NetworkPacket *)np sendWithPacketTag:(long)tag
  failedWithError:(NSError *)error {
    switch (tag) {
        case PACKET_TAG_PAYLOAD:
            for (id<Plugin> plugin in [self.plugins allValues]) {
                if ([plugin respondsToSelector:@selector(onPacket:sendWithPacketTag:failedWithError:)]) {
                    [plugin onPacket:np sendWithPacketTag:tag
                      failedWithError:error];
                }
            }
            break;
        default:
            break;
    }
}

- (void)onSendingPayload:(KDEFileTransferItem *)payload {
    for (id<Plugin> plugin in [self.plugins allValues]) {
        if ([plugin respondsToSelector:@selector(onSendingPayload:)]) {
            [plugin onSendingPayload:payload];
        }
    }
}

- (void)willReceivePayload:(KDEFileTransferItem *)payload
  totalNumOfFilesToReceive:(long)numberOfFiles {
    for (id<Plugin> plugin in [self.plugins allValues]) {
        if ([plugin respondsToSelector:@selector(willReceivePayload:totalNumOfFilesToReceive:)]) {
            [plugin willReceivePayload:payload totalNumOfFilesToReceive:numberOfFiles];
        }
    }
}

- (void)onReceivingPayload:(KDEFileTransferItem *)payload {
    for (id<Plugin> plugin in [self.plugins allValues]) {
        if ([plugin respondsToSelector:@selector(onReceivingPayload:)]) {
            [plugin onReceivingPayload:payload];
        }
    }
}

- (void)onReceivingPayload:(KDEFileTransferItem *)payload
           failedWithError:(NSError *)error {
    for (id<Plugin> plugin in [self.plugins allValues]) {
        if ([plugin respondsToSelector:@selector(onReceivingPayload:failedWithError:)]) {
            [plugin onReceivingPayload:payload failedWithError:error];
        }
    }
}

- (void)onPairingPacket:(NetworkPacket *)np {
    os_log_with_type(logger, self.debugLogLevel, "Pair packet received");
    BOOL wantsPair=[np boolForKey:@"pair"];
    if (wantsPair==[self isPaired]) {
        os_log_with_type(logger, self.debugLogLevel, "already done, paired:%d",wantsPair);
        if (_pairStatus==Requested) {
            os_log_with_type(logger, self.debugLogLevel, "canceled by other peer");
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(requestPairingTimeout:) object:nil];
            });
            _pairStatus=NotPaired;
            if (deviceDelegate) {
                [deviceDelegate onDevicePairRejected:self];
            }
        } else if (wantsPair) {
            [self acceptPairing];
        }
        return;
    }
    if (wantsPair) {
        os_log_with_type(logger, self.debugLogLevel, "pair request");
        if ((_pairStatus)==Requested) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(requestPairingTimeout:) object:nil];
            });
            [self pairingDone];
        }
        else{
            
            if (_deviceInfo.protocolVersion >= 8) {
                _pairingTimestamp = [np integerForKey:@"timestamp"];
                if (_pairingTimestamp <= 0) {
                    _pairStatus = NotPaired;
                    return;
                }
                NSInteger currentTimestamp = [[NSDate date] timeIntervalSince1970];
                if (labs(_pairingTimestamp - currentTimestamp) > allowedTimestampDifferenceSeconds) {
                    _pairStatus = NotPaired;
                    // Pairing failed: clocks don't match
                    return;
                }
            }

            _pairStatus=RequestedByPeer;
            if (deviceDelegate) {
                [deviceDelegate onDevicePairRequest:self];
            }
        }
    } else {
        //NSLog(@"unpair request");
        if (_pairStatus==Requested) {
            //NSLog(@"canceled by other peer");
            _pairStatus=NotPaired;
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(requestPairingTimeout:) object:nil];
            });
        } else if (_pairStatus==Paired) {
            // okay to call unpair directly because other is reachable
            [self unpair];
            if (deviceDelegate) {
                [deviceDelegate onDeviceUnpaired:self];
            }
        }
    }
}

- (void)onPacketReceived:(NetworkPacket *)np {
    os_log_with_type(logger, self.debugLogLevel, "device on packet received");
    if ([np.type isEqualToString:NetworkPacketTypePair]) {
        [self onPairingPacket:np];
    } else if ([self isPaired]) {
        // TODO: Instead of looping through all the Obj-C plugins here, calls Plugin handling function elsewhere in Swift
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "received a plugin packet: %{public}@", np.type);
        for (id<Plugin> plugin in [self.plugins allValues]) {
            [plugin onDevicePacketReceivedWithNp:np];
        }
        //[PluginsService goThroughHostPluginsForReceivingWithNp:np];
    } else {
        // old iOS implementations send battery request while the devices are unpaired
        os_log_with_type(logger, OS_LOG_TYPE_DEFAULT,
                         "not paired, ignore packet of %{public}@, unpair the device",
                         np.type);
        // remembered devices should have became paired, okay to call unpair.
        [self unpair];
    }
}

- (BOOL) isReachable
{
    // synchronize not very helpful
    return [_links count] != 0;
}

#pragma mark Pairing-related Functions
- (BOOL) isPaired
{
    return _pairStatus==Paired; // || _testDevice
}

- (BOOL) isPaireRequested
{
    return _pairStatus==Requested;
}

- (void) pairingDone
{
    _pairStatus=Paired;
    //NSLog(@"paired with %@",_name);
    if (deviceDelegate) {
        [deviceDelegate onDevicePairSuccess:self];
    }
    [self reloadPlugins];
}

- (void) requestPairing
{
    if (![self isReachable]) {
        os_log_with_type(logger, OS_LOG_TYPE_ERROR, "device failed:not reachable");
        return;
    }
    if (_pairStatus==Paired) {
        os_log_with_type(logger, OS_LOG_TYPE_DEFAULT, "device failed:already paired");
        return;
    }
    if (_pairStatus==Requested) {
        os_log_with_type(logger, OS_LOG_TYPE_DEFAULT, "device failed:already requested");
        return;
    }
    if (_pairStatus==RequestedByPeer) {
        os_log_with_type(logger, self.debugLogLevel, "device accept pair request");
    }
    else{
        os_log_with_type(logger, self.debugLogLevel, "device request pairing");
        _pairStatus=Requested;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self performSelector:@selector(requestPairingTimeout:) withObject:nil afterDelay:kPairingTimeout];
        });
    }
    _pairingTimestamp = [[NSDate date] timeIntervalSince1970];
    NetworkPacket* np=[NetworkPacket createPairRequestPacket:_pairingTimestamp];
    [self sendPacket:np tag:PACKET_TAG_PAIR];
}

- (void)requestPairingTimeout:(id)sender {
    os_log_with_type(logger, OS_LOG_TYPE_ERROR, "device request pairing timeout");
    if (_pairStatus==Requested) {
        _pairStatus=NotPaired;
        os_log_with_type(logger, self.debugLogLevel, "pairing timeout");
        if (deviceDelegate) {
            [deviceDelegate onDevicePairTimeout:self];
        }
        // okay to call unpair directly because only invocation of this method
        // is scheduled when we initiate a pairing (and cancelled otherwise)
        // thus can't be a remembered or paired device.
        [self unpair];
    }
}

/// Change the status of the Device to unpaired WITHOUT sending out an unpair packet.
- (void)setAsUnpaired {
    _pairStatus=NotPaired;
}

- (void)unpair {
    os_log_with_type(logger, self.debugLogLevel, "device unpair");
    _pairStatus=NotPaired;

    NetworkPacket* np=[NetworkPacket createPairAcceptPacket:NO];
    [self sendPacket:np tag:PACKET_TAG_UNPAIR];
}

- (void) acceptPairing
{
    os_log_with_type(logger, self.debugLogLevel, "device accepted pair request");
    NetworkPacket* np=[NetworkPacket createPairAcceptPacket:YES];
    [self sendPacket:np tag:PACKET_TAG_PAIR];
}

#pragma mark Plugins-related Functions

- (void) reloadPlugins
{
    [self reloadPluginsKeepingLoaded:YES];
}

- (void) reloadPluginsKeepingLoaded:(BOOL)keepLoaded
{
//    if (![self isReachable]) {
//        return;
//    }
    
    os_log_with_type(logger, self.debugLogLevel, "device reload plugins");
    // Keep the plugins that are already loaded (and their state and enable status), only create
    // the ones that are missing. Plugins no longer supported by the capabilities are dropped.
    NSDictionary<PluginID, id<Plugin>> *oldPlugins = keepLoaded ? self.plugins : @{};
    NSDictionary<PluginID, NSNumber *> *oldPluginsEnableStatus = self.pluginsEnableStatus;
    // Build the new dictionaries separately and swap them in at once, so concurrent
    // readers never see a plugin enabled in pluginsEnableStatus but missing from plugins
    NSMutableDictionary<PluginID, id<Plugin>> *plugins = [NSMutableDictionary dictionary];
    NSMutableDictionary<PluginID, NSNumber *> *pluginsEnableStatus = [NSMutableDictionary dictionary];
    [_failedPlugins removeAllObjects];
    
    NSArray<PluginID> *supportedPlugins = [PluginFactory pluginsForIncomingCapabilities:_deviceInfo.incomingCapabilities
                                                                         outgoingCapabilities:_deviceInfo.outgoingCapabilities];
    for (PluginID pluginID in supportedPlugins) {
        id<Plugin> plugin = oldPlugins[pluginID];
        if (plugin == nil) {
            os_log_with_type(logger, self.debugLogLevel, "creating plugin %{public}@", pluginID);
            plugin = [PluginFactory createPlugin:pluginID controlDevice:self];
            if (plugin == nil) {
                continue;
            }
        }
        plugins[pluginID] = plugin;
        pluginsEnableStatus[pluginID] = oldPluginsEnableStatus[pluginID] ?: @TRUE;
    }
    
    os_unfair_lock_lock(&_pluginsLock);
    _plugins = [plugins copy];
    _pluginsEnableStatus = [pluginsEnableStatus copy];
    os_unfair_lock_unlock(&_pluginsLock);
    
    // Like the desktop, notify the plugins every time they are loaded for a paired and reachable device
    if ([self isPaired] && [self isReachable]) {
        for (PluginID pluginID in plugins) {
            id<Plugin> plugin = plugins[pluginID];
            if ([pluginsEnableStatus[pluginID] boolValue] && [plugin respondsToSelector:@selector(connected)]) {
                [plugin connected];
            }
        }
    }
    
    
//    //NSLog(@"device reload plugins");
//    [_failedPlugins removeAllObjects];
//    PluginFactory* pluginFactory=[PluginFactory sharedInstance];
//    NSArray* pluginNames=[pluginFactory getAvailablePlugins];
//    NSSortDescriptor *sd = [[NSSortDescriptor alloc] initWithKey:nil ascending:YES];
//    pluginNames=[pluginNames sortedArrayUsingDescriptors:[NSArray arrayWithObject:sd]];
//    SettingsStore* _devSettings=[[SettingsStore alloc] initWithPath:_id];
//    for (NSString* pluginName in pluginNames) {
//        if ([_devSettings objectForKey:pluginName]!=nil && ![_devSettings boolForKey:pluginName]) {
//            [[_plugins objectForKey:pluginName] stop];
//            [_plugins removeObjectForKey:pluginName];
//            [_failedPlugins addObject:pluginName];
//            continue;
//        }
//        [_plugins removeObjectForKey:pluginName];
//        Plugin* plugin=[pluginFactory instantiatePluginForDevice:self pluginName:pluginName];
//        if (plugin)
//            [_plugins setValue:plugin forKey:pluginName];
//        else
//            [_failedPlugins addObject:pluginName];
//    }
}

//- (NSArray*) getPluginViews:(UIViewController*)vc
//{
//    NSMutableArray* views=[NSMutableArray arrayWithCapacity:1];
//    for (Plugin* plugin in [_plugins allValues]) {
//        UIView* view=[plugin getView:vc];
//        if (view) {
//            [views addObject:view];
//        }
//    }
//    return views;
//}

#pragma mark En/Decoding Methods
- (void)encodeWithCoder:(nonnull NSCoder *)coder {
    [coder encodeObject:_deviceInfo.id forKey:@"_id"];
    [coder encodeObject:_deviceInfo.name forKey:@"_name"];
    [coder encodeInteger:_deviceInfo.type forKey:@"_type"];
    [coder encodeInteger:_deviceInfo.protocolVersion forKey:@"_protocolVersion"];
    [coder encodeObject:_deviceInfo.incomingCapabilities forKey:@"_incomingCapabilities"];
    [coder encodeObject:_deviceInfo.outgoingCapabilities forKey:@"_outgoingCapabilities"];
    [coder encodeInteger:_pairStatus forKey:@"_pairStatus"];
    [coder encodeObject:self.pluginsEnableStatus forKey:@"_pluginsEnableStatus"];
    [coder encodeFloat:_cursorSensitivity forKey:@"_cursorSensitivity"];
#if !TARGET_OS_OSX
    [coder encodeInteger:_hapticStyle forKey:@"_hapticStyle"];
#endif
    [coder encodeFloat:_pointerSensitivity forKey:@"_pointerSensitivity"];
}

- (nullable instancetype)initWithCoder:(nonnull NSCoder *)coder {
    if (self = [super init]) {
        NSString* id = [coder decodeObjectForKey:@"_id"];
        NSString* name = [coder decodeObjectForKey:@"_name"];
        NSInteger type = [coder decodeIntegerForKey:@"_type"];
        NSInteger protocolVersion = [coder decodeIntegerForKey:@"_protocolVersion"];
        NSArray<NSString*>* incomingCapabilities = [coder decodeArrayOfObjectsOfClass:[NSString class] forKey:@"_incomingCapabilities"];
        NSArray<NSString*>* outgoingCapabilities = [coder decodeArrayOfObjectsOfClass:[NSString class] forKey:@"_outgoingCapabilities"];
        SecCertificateRef cert = [[CertificateService shared] extractSavedCertOfRemoteDeviceWithDeviceId:id];
        _deviceInfo = [[DeviceInfo alloc] initWithId:id
                                                name:name
                                                type:type
                                                cert:cert
                                    protocolVersion:protocolVersion
                                incomingCapabilities:incomingCapabilities
                                outgoingCapabilities:outgoingCapabilities
        ];
        _pairStatus = [coder decodeIntegerForKey:@"_pairStatus"];
        _pluginsLock = OS_UNFAIR_LOCK_INIT;
        _pluginsEnableStatus = [Device migratePluginsEnableStatus:[coder decodeDictionaryWithKeysOfClass:[NSString class] objectsOfClass:[NSNumber class] forKey:@"_pluginsEnableStatus"]];
        _cursorSensitivity = [coder decodeFloatForKey:@"_cursorSensitivity"];
#if !TARGET_OS_OSX
        _hapticStyle = [coder decodeIntegerForKey:@"_hapticStyle"];
#endif
        _pointerSensitivity = [coder decodeFloatForKey:@"_pointerSensitivity"];
        
        // To be set later in backgroundServices
        deviceDelegate = nil;
        
        // To be populated later
        _plugins = @{};
        _failedPlugins = [NSMutableArray array];
        _links = [NSMutableArray array];
        [self reloadPlugins];
    }
    return self;
}

// The plugins used to be identified by packet types, so the saved enable status can use those
+ (NSDictionary<PluginID, NSNumber *> *)migratePluginsEnableStatus:(NSDictionary<NSString *, NSNumber *> *)saved {
    NSDictionary<NSString *, PluginID> *oldIDs = @{
        @"kdeconnect.ping": PluginIDPing,
        @"kdeconnect.share.request": PluginIDShare,
        @"kdeconnect.findmyphone.request": PluginIDFindMyPhone,
        @"kdeconnect.battery.request": PluginIDBattery,
        @"kdeconnect.clipboard": PluginIDClipboard,
        @"kdeconnect.mousepad.request": PluginIDRemoteInput,
        @"kdeconnect.presenter": PluginIDPresenter,
        @"kdeconnect.runcommand": PluginIDRunCommand,
    };
    NSMutableDictionary<PluginID, NSNumber *> *migrated = [NSMutableDictionary dictionary];
    [saved enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSNumber *enabled, BOOL *stop) {
        migrated[oldIDs[key] ?: key] = enabled;
    }];
    return [migrated copy];
}

+ (BOOL)supportsSecureCoding {
    return YES;
}

@end
