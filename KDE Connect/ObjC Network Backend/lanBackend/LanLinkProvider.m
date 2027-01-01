/*
 * SPDX-FileCopyrightText: 2014 YANG Qiao <yangqiao0505@me.com>
 *                         2020-2021 Weixuan Xiao <veyx.shaw@gmail.com>
 *                         2021 Lucas Wang <lucas.wang@tuta.io>
 *                         2022-2023 Apollo Zhu <public-apollonian@outlook.com>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

// Original header below:
//Copyright 27/4/14  YANG Qiao yangqiao0505@me.com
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
//----------------------------------------------------------------------

#import "LanLinkProvider.h"
#import "NetworkPacket.h"
#import "KDE_Connect-Swift.h"

#import <Security/Security.h>
#import <Security/SecItem.h>
#import <Security/SecTrust.h>
#import <Security/CipherSuite.h>
#import <Security/SecIdentity.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonCryptor.h>

#import <time.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <sys/socket.h>

@import os.log;

#define MILLIS_DELAY_BETWEEN_CONNECTIONS_FROM_SAME_IP 500
#define MAX_TRACKED_CONNECTION_TIMES 1024
#define HANDSHAKE_TIMEOUT_SECONDS 10 // Same as Android

@interface V8IdentityExchangeDelegate : NSObject <GCDAsyncSocketDelegate>
@property (nonatomic) LanLinkProvider *lanLinkProvider;
@property (nonatomic) NSString *deviceId;
@property (nonatomic) NSInteger protocolVersion;
@property (nonatomic) int64_t sentConnectionNumber;
@end
@implementation V8IdentityExchangeDelegate
- (instancetype)init:(LanLinkProvider *)provider deviceId:(NSString *)deviceId protocolVersion:(NSInteger)protocolVersion sentConnectionNumber:(int64_t)sentConnectionNumber {
    if (self = [super init]) {
        _lanLinkProvider = provider;
        _deviceId = deviceId;
        _protocolVersion = protocolVersion;
        _sentConnectionNumber = sentConnectionNumber;
    }
    return self;
}
- (void)socket:(GCDAsyncSocket *)sock didReadData:(NSData *)data withTag:(long)tag {
    [_lanLinkProvider.v8delegates removeObject:self];
    if (![_lanLinkProvider isPendingSocket:sock]) {
        return; // Closed while this callback was queued
    }
    NetworkPacket *secureIdentity = [NetworkPacket unserialize:data];
    if (!secureIdentity || ![DeviceInfo isValidIdentityPacketWithNetworkPacket:secureIdentity]) {
        [_lanLinkProvider rejectSocket:sock];
        return;
    }
    NSString *newDeviceId = [secureIdentity objectForKey:@"deviceId"];
    NSInteger newProtocolVersion = [secureIdentity integerForKey:@"protocolVersion"];
    if (_protocolVersion != newProtocolVersion || ![_deviceId isEqualToString:newDeviceId]) {
        [_lanLinkProvider rejectSocket:sock];
        return;
    }
    int64_t connectionNumber = [LanLink combineSentConnectionNumber:_sentConnectionNumber
                                                           received:[secureIdentity objectForKey:@"connectionNumber"]];
    [_lanLinkProvider finishAddingSocket:sock connectionNumber:connectionNumber forIdentityPacket:secureIdentity];
}
- (void)socketDidDisconnect:(GCDAsyncSocket *)sock withError:(NSError *)err {
    [_lanLinkProvider removePendingSocket:sock];
    [_lanLinkProvider.v8delegates removeObject:self];
}
@end


@interface LanLinkProvider()
{
    uint16_t _tcpPort;
    dispatch_queue_t socketQueue;
    os_log_t logger;
}
@property(nonatomic) GCDAsyncUdpSocket *udpSocket;
@property(nonatomic) GCDAsyncSocket *tcpSocket;
// Connections that didn't become a link yet. The userData of each is the identity packet we got for it, if any
@property(nonatomic) NSMutableArray<GCDAsyncSocket *> *pendingSockets;
// Only use from socketQueue. Times are in ns, monotonic
@property(nonatomic) NSMutableDictionary<NSString *, NSNumber *> *lastTcpTimeByIp;
// Same, but for the UDP packets that made us start a connection
@property(nonatomic) NSMutableDictionary<NSString *, NSNumber *> *lastUdpTimeByIp;
// Only use from socketQueue. The certificate each socket presented during its TLS handshake. Not
// indexed by device id, because several sockets can claim the same id before we know who they are.
@property(nonatomic) NSMapTable<GCDAsyncSocket *, id> *peerCertBySocket;
@property(nonatomic) SecCertificateRef _certificate;
//@property(nonatomic) NSString * _certificateRequestPEM;
@property(nonatomic) SecIdentityRef _identity;
@property(nonatomic, retain) MDNSDiscovery *mdnsDiscovery;
@end

@implementation LanLinkProvider

@synthesize _certificate;
@synthesize _identity;

- (LanLinkProvider *)initWithDelegate:(id<LinkProviderDelegate>)linkProviderDelegate
{
    if (self = [super initWithDelegate:linkProviderDelegate])
    {
        logger = os_log_create([NSString kdeConnectOSLogSubsystem].UTF8String,
                               NSStringFromClass([self class]).UTF8String);
        _tcpPort=MIN_TCP_PORT;
        [_tcpSocket setDelegate:nil];
        [_tcpSocket disconnect];
        [_udpSocket close];
        _udpSocket=nil;
        _tcpSocket=nil;
        _v8delegates = [NSMutableArray arrayWithCapacity:1];
        _pendingSockets=[NSMutableArray arrayWithCapacity:1];
        _lastTcpTimeByIp = [NSMutableDictionary dictionaryWithCapacity:1];
        _lastUdpTimeByIp = [NSMutableDictionary dictionaryWithCapacity:1];
        _peerCertBySocket = [NSMapTable weakToStrongObjectsMapTable];
        self.connectedLinks = [NSMutableDictionary dictionaryWithCapacity:1];
        socketQueue=dispatch_queue_create("com.kde.org.kdeconnect.socketqueue", NULL);

        _identity = NULL;
        [self loadSecIdentity];

        _mdnsDiscovery = [[MDNSDiscovery alloc] init];
    }

    return self;
}

- (os_log_type_t)debugLogLevel {
    KdeConnectSettings *settings = [KdeConnectSettings shared];
    if (settings.isDebuggingDiscovery || settings.isDebuggingNetworkPacket) {
        return OS_LOG_TYPE_INFO;
    }
    return OS_LOG_TYPE_DEBUG;
}

- (void) loadSecIdentity
{
    SecIdentityRef identityApp = [[CertificateService shared] hostIdentity];
    assert(identityApp != nil);

    // Validate private key
    SecKeyRef privateKeyRef = NULL;
    OSStatus status = SecIdentityCopyPrivateKey(identityApp, &privateKeyRef);
    if (status != noErr) {
        // Fail to retrieve private key from the .p12 file
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Certificate loading failed");
    } else {
        _identity = identityApp;
        os_log_with_type(logger, self.debugLogLevel, "Certificate loaded successfully");
    }
    CFRelease(privateKeyRef);
    // The ownership of SecIdentityRef is in CertificateService
}

/// Requires @synchronized (self)
- (void)setupSocket
{
    os_log_with_type(logger, self.debugLogLevel, "lp setup socket");
    NSError* err;
    _tcpSocket = [[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:socketQueue];
    _udpSocket = [[GCDAsyncUdpSocket alloc] initWithDelegate:self delegateQueue:socketQueue];
    if (![_udpSocket enableReusePort:true error:&err]) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "udp reuse port option error");
    }
    // We will still listen to UDP Broadcast for backward compatibility
    if (![_udpSocket enableBroadcast:true error:&err]) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "udp listen broadcast error");
    }
    if (![_udpSocket bindToPort:UDP_PORT error:&err]) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "udp bind error");
    }
}

- (void)onStart {
    @synchronized (self) {
        os_log_with_type(logger, self.debugLogLevel, "lp onstart");
        [self setupSocket];
        NSError *err;
        if (![_udpSocket beginReceiving:&err]) {
            os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                             "UDP socket start error: %{public}@",
                             err);
            return;
        }
        os_log_with_type(logger, self.debugLogLevel,
                         "UDP socket start");
        if (![_tcpSocket isConnected]) {
            _tcpPort = [LanLinkProvider openServerSocket:_tcpSocket
                                    onFreePortStartingAt:MIN_TCP_PORT
                                                   error:&err];
            if (err) {
                os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                                 "TCP socket start error: %{public}@",
                                 err);
                [self onStop];
                return;
            }
        }
        
        os_log_with_type(logger, self.debugLogLevel,
                         "setup tcp socket on port %hu",
                         _tcpPort);

        [_mdnsDiscovery startDiscovering];
        [_mdnsDiscovery startAnnouncingWithTcpPort: _tcpPort];

        // UDP Broadcast is not disabled
        bool includeBroadcast = ![[NSUserDefaults standardUserDefaults] boolForKey:@"disableUdpBroadcastDiscovery"];
        [self sendUdpIdentityPacket:[ConnectedDevicesViewModel getDirectIPList] includeBroadcast:includeBroadcast];
    }
}

- (void)sendUdpIdentityPacket:(NSArray<NSString *> *)ipAddresses includeBroadcast:(bool)includeBroadcast
{
    if (!_udpSocket) {
        os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                         "Trying to send identity packet when udp socket doesn't exist");
        return;
    }
    if ([_udpSocket isClosed]) {
        os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                         "Trying to send identity packet when udp socket is closed");
        return;
    }

    os_log_with_type(logger, OS_LOG_TYPE_INFO, "sendUdpIdentityPacket");

    NetworkPacket *np = [NetworkPacket createIdentityPacket];
    [np setInteger:_tcpPort forKey:@"tcpPort"];
    NSData *data = [np serialize];

    if (includeBroadcast) {
        [_udpSocket sendData:data toHost:@"255.255.255.255" port:PORT withTimeout:-1 tag:UDPBROADCAST_TAG];
    }

    for (NSString *address in ipAddresses) {
        [_udpSocket sendData:data toHost:address port:PORT withTimeout:-1 tag:UDPBROADCAST_TAG];
    }
}

- (void)onStop {
    @synchronized (self) {
        os_log_with_type(logger, self.debugLogLevel, "lp onstop");

        [_mdnsDiscovery stopAnnouncing];
        [_mdnsDiscovery stopDiscovering];

        [_udpSocket setDelegate:nil];
        [_tcpSocket setDelegate:nil];
        [_udpSocket close];
        [_tcpSocket disconnect];
        
        @synchronized(_pendingSockets) {
            for (GCDAsyncSocket *socket in _pendingSockets) {
                [socket disconnect];
            }
            [_pendingSockets removeAllObjects];
        }

        // connectedLinks is also mutated from the socket queues (e.g. onLinkDestroyed when a
        // socket disconnects), so take a snapshot that keeps the links alive while we disconnect them.
        NSArray<BaseLink *> *links;
        @synchronized (self.connectedLinks) {
            links = [self.connectedLinks allValues];
            [self.connectedLinks removeAllObjects];
        }
        for (BaseLink *link in links) {
            [link disconnect];
        }

        _udpSocket = nil;
        _tcpSocket = nil;
    }
}

- (void) onRefresh
{
    os_log_with_type(logger, self.debugLogLevel, "lp on refresh");
    // Checking isConnected requires something to be actually connected,
    // while isDisconnected only check if server socket has started...
    if (!_tcpSocket || [_tcpSocket isDisconnected]) {
        [self onNetworkChange];
        return;
    }

    [_mdnsDiscovery stopDiscovering];
    [_mdnsDiscovery startDiscovering];
    [self sendUdpIdentityPacket:[ConnectedDevicesViewModel getDirectIPList] includeBroadcast:true];
}

- (void)onNetworkChange
{
    os_log_with_type(logger, self.debugLogLevel, "lp on networkchange");
    [self onStop];
    [self onStart];
}


- (void) onLinkDestroyed:(BaseLink*)link
{
    os_log_with_type(logger, self.debugLogLevel, "lp on linkdestroyed");
    NSString *deviceId = [link _deviceInfo].id;
    @synchronized (self.connectedLinks) {
        if (link == self.connectedLinks[deviceId]) {
            [self.connectedLinks removeObjectForKey:deviceId];
        }
    }
}

#pragma mark UDP Socket Delegate
/**
 * Called when the socket has received the requested datagram.
 **/

//a new device is introducing itself to me
- (void)udpSocket:(GCDAsyncUdpSocket *)sock didReceiveData:(NSData *)data fromAddress:(NSData *)address withFilterContext:(id)filterContext
{
    NSString *host;
    uint16_t port;
    [GCDAsyncUdpSocket getHost:&host port:&port fromAddress:address];

    //deal with id packet, might be ipV6 filtering, need to figure out
    if ([host hasPrefix:@"::ffff:"]) {
        os_log_with_type(logger, self.debugLogLevel, "Ignore packet");
        return;
    }
    
    // Unserialize received data
    os_log_with_type(logger, self.debugLogLevel,
                     "lp receive udp packet: %{public}@",
                     [[NSString alloc] initWithData:data
                                           encoding:NSUTF8StringEncoding]);
	NetworkPacket* np = [NetworkPacket unserialize:data];
    os_log_with_type(logger, OS_LOG_TYPE_INFO, "linkprovider:received a udp packet from %{mask.hash}@",[np objectForKey:@"deviceName"]);
    //not id packet
    
    if (!np || ![DeviceInfo isValidIdentityPacketWithNetworkPacket:np]) {
        os_log_with_type(logger, self.debugLogLevel, "LanLinkProvider:expecting an id packet");
        return;
    }

    NSString* deviceId = [np objectForKey:@"deviceId"];

    // my own packet, ignore
    NSString* myId = [KdeConnectSettings getUUID];
    if ([deviceId isEqualToString:myId]){
        os_log_with_type(logger, self.debugLogLevel, "Ignore my own id packet from %{mask.hash}@:%hu", host, port);
        return;
    }

    // Get ready to establish TCP connection to incoming host
    os_log_with_type(logger, self.debugLogLevel, "LanLinkProvider:id packet received, creating link and a TCP connection socket");
    GCDAsyncSocket* socket=[[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:socketQueue];
    uint16_t tcpPort=[np integerForKey:@"tcpPort"];
    if (tcpPort < MIN_TCP_PORT || tcpPort > MAX_TCP_PORT) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "TCP port outside of kdeconnect's range");
        return;
    }
    
    DeviceInfo* deviceInfo = [[self _linkProviderDelegate] getPairedDeviceInfo:deviceId];
    if (deviceInfo != NULL) {
        NSInteger receivedProtocolVersion = [np integerForKey:@"protocolVersion"];
        if ([deviceInfo protocolVersion] > receivedProtocolVersion) {
            os_log_with_type(logger, OS_LOG_TYPE_INFO, "Refusing to connect to a device using an older protocol version");
            return;
        }
    }

    [self recordUdpFromIp:host];

    socket.userData = np;
    NSError* error=nil;
    if (![socket connectToHost:host onPort:tcpPort error:&error]) {
        // If TCP connection failed, make new packet with _tcpPort, then broadcast again
        
        os_log_with_type(logger, self.debugLogLevel, "LanLinkProvider:tcp connection error");
        os_log_with_type(logger, self.debugLogLevel, "try reverse connection");
        
        NSMutableArray* ips = [[NSMutableArray alloc] init];
        [ips addObject:host];
        [self sendUdpIdentityPacket:ips includeBroadcast:false];

        return;
    }
    os_log_with_type(logger, self.debugLogLevel, "connecting");
    
    // Now that TCP is successful, I know the incoming host, now it's time for the incoming host
    // to know me, I send ID Packet to incoming Host via the just established TCP
    //if (([np _Payload] == nil) && ([np PayloadTransferInfo] == nil) && ([np _PayloadSize]) == 0) {
    NetworkPacket *inp = [NetworkPacket createIdentityPacket];
    NSInteger targetProtocolVersion = [np integerForKey:@"protocolVersion"];
    [inp setInteger:targetProtocolVersion forKey:@"targetProtocolVersion"];
    [inp setObject:deviceId forKey:@"targetDeviceId"];
    [inp setBool:YES forKey:@"supportsTieBreak"];
    NSData *inpData = [inp serialize];
    [socket writeData:inpData withTimeout:0 tag:PACKET_TAG_IDENTITY];
    
    //add to pending connection list
    [self addPendingSocket:socket];
}

- (void)udpSocketDidClose:(GCDAsyncUdpSocket *)sock withError:(NSError *)error {
    os_log_with_type(logger, OS_LOG_TYPE_FAULT, "udp socket closed due to %@", error);
}

- (void)udpSocket:(GCDAsyncUdpSocket *)sock didNotSendDataWithTag:(long)tag dueToError:(NSError * _Nullable)error
{
    os_log_with_type(logger, OS_LOG_TYPE_FAULT, "udp socket did not send data due to %@", error);
}

#pragma mark TCP Socket Delegate
- (NSString *)normalizeIp:(NSString *)host
{
    // Treat IPv4-mapped IPv6 addresses as IPv4
    return [host hasPrefix:@"::ffff:"] ? [host substringFromIndex:[@"::ffff:" length]] : host;
}

- (void)removeExpiredTimes:(NSMutableDictionary<NSString *, NSNumber *> *)lastTimeByIp now:(uint64_t)now
{
    NSSet<NSString *> *expired = [lastTimeByIp keysOfEntriesPassingTest:^BOOL(NSString *ip, NSNumber *time, BOOL *stop) {
        return now - [time unsignedLongLongValue] >= MILLIS_DELAY_BETWEEN_CONNECTIONS_FROM_SAME_IP * NSEC_PER_MSEC;
    }];
    [lastTimeByIp removeObjectsForKeys:[expired allObjects]];
}

- (void)recordUdpFromIp:(NSString *)host
{
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [self removeExpiredTimes:_lastUdpTimeByIp now:now];
    if ([_lastUdpTimeByIp count] < MAX_TRACKED_CONNECTION_TIMES) {
        _lastUdpTimeByIp[[self normalizeIp:host]] = @(now);
    }
}

- (BOOL)hasRecentUdpFromIp:(NSString *)host
{
    [self removeExpiredTimes:_lastUdpTimeByIp now:clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)];
    return host != nil && _lastUdpTimeByIp[[self normalizeIp:host]] != nil;
}

- (BOOL)rateLimitTcpByIp:(NSString *)host
{
    host = [self normalizeIp:host];

    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [self removeExpiredTimes:_lastTcpTimeByIp now:now];

    if (_lastTcpTimeByIp[host]) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "Discarding second TCP connection from %{mask.hash}@ received too quickly", host);
        return YES;
    }
    if ([_lastTcpTimeByIp count] >= MAX_TRACKED_CONNECTION_TIMES) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "Too many recent TCP connections, ignoring %{mask.hash}@", host);
        return YES;
    }
    _lastTcpTimeByIp[host] = @(now);
    return NO;
}

/**
 * Called when a socket accepts a connection.
 * Another socket is automatically spawned to handle it.
 *
 * You must retain the newSocket if you wish to handle the connection.
 * Otherwise the newSocket instance will be released and the spawned connection will be closed.
 *
 * By default the new socket will have the same delegate and delegateQueue.
 * You may, of course, change this at any time.
 **/

// Just
- (void)socket:(GCDAsyncSocket *)sock didAcceptNewSocket:(GCDAsyncSocket *)newSocket
{
    os_log_with_type(logger, self.debugLogLevel, "TCP server: didAcceptNewSocket");
    NSString *host = [newSocket connectedHost]; // nil if it's already disconnected
    if (!host || [self rateLimitTcpByIp:host]) {
        newSocket.delegate = nil;
        [newSocket disconnect];
        return;
    }
    [self addPendingSocket:newSocket];
    long index=[_pendingSockets indexOfObject:newSocket];
    //retrieve id packet
    [newSocket readDataToData:[GCDAsyncSocket LFData] withTimeout:-1 maxLength:MAX_IDENTITY_PACKET_SIZE tag:index];
}

/**
 * Called when a socket connects and is ready for reading and writing.
 * The host parameter will be an IP address, not a DNS name.
 **/

// We try to establish TLS with a remote device after receiving their identity packet
- (void)socket:(GCDAsyncSocket *)sock didConnectToHost:(NSString *)host port:(uint16_t)port
{
    os_log_with_type(logger, OS_LOG_TYPE_INFO, "tcp socket didConnectToHost %{mask.hash}@", host);

    NSArray *myCerts = [[NSArray alloc] initWithObjects: (__bridge id)_identity, nil];
    NSDictionary *tlsSettings = [[NSDictionary alloc] initWithObjectsAndKeys:
        (id)[NSNumber numberWithBool:YES],                  (id)kCFStreamSSLIsServer,
        (id)[NSNumber numberWithBool:YES],                  (id)GCDAsyncSocketManuallyEvaluateTrust,
        (id)[NSNumber numberWithInt:kAlwaysAuthenticate],   (id)GCDAsyncSocketSSLClientSideAuthenticate,
        (id)myCerts,                                        (id)kCFStreamSSLCertificates,
    nil];

    os_log_with_type(logger, self.debugLogLevel, "Start Server TLS");
    [sock startTLS:tlsSettings]; // Will call didReceiveTrust and then socketDidSecure
}

/**
 * Called when a socket has completed reading the requested data into memory.
 * Not called if there is an error.
 **/
- (void)socket:(GCDAsyncSocket *)sock didReadData:(NSData *)data withTag:(long)tag
{
    os_log_with_type(logger, self.debugLogLevel, "lp tcp socket didReadData");
    //os_log_with_type(logger, self.debugLogLevel, "%{public}@",[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
    NSString * jsonStr=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSArray* packetArray=[jsonStr componentsSeparatedByString:@"\n"];
    for (NSString* dataStr in packetArray) {
        if ([dataStr length] > 0) {
            NetworkPacket* np=[NetworkPacket unserialize:[dataStr dataUsingEncoding:NSUTF8StringEncoding]];
            if (!np || ![DeviceInfo isValidIdentityPacketWithNetworkPacket:np]) {
                os_log_with_type(logger, OS_LOG_TYPE_INFO, "lp expecting an id packet instead of %{public}@", np.type);
                [self rejectSocket:sock];
                return;
            }

            // Not necessarily a string, it can be any JSON type
            id targetDeviceId = [np objectForKey:@"targetDeviceId"];
            if (targetDeviceId != nil && ![targetDeviceId isEqual:[KdeConnectSettings getUUID]]) {
                os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                                "Received a connection request for a device that isn't me: %{public}@",
                                targetDeviceId);
                [self rejectSocket:sock];
                return;
            }
            NSInteger targetProtocolVersion = [np integerForKey:@"targetProtocolVersion"];
            if ([np objectForKey:@"targetProtocolVersion"] != nil && targetProtocolVersion != [KdeConnectSettings CurrentProtocolVersion]) {
                os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                                "Received a connection request for a protocol version that isn't mine: %ld",
                                (long)targetProtocolVersion);
                [self rejectSocket:sock];
                return;
            }

            // We might be connecting to them already because of their UDP packet, and only the tie-break can handle simultaneous connections
            if (![np boolForKey:@"supportsTieBreak"] && [self hasRecentUdpFromIp:[sock connectedHost]]) {
                os_log_with_type(logger, OS_LOG_TYPE_INFO, "Discarding connection from %{mask.hash}@ received too quickly after an UDP packet", [sock connectedHost]);
                [self rejectSocket:sock];
                return;
            }

            NSString* deviceId=[np objectForKey:@"deviceId"];
            DeviceInfo* deviceInfo = [[self _linkProviderDelegate] getPairedDeviceInfo:deviceId];
            if (deviceInfo != NULL) {
                NSInteger receivedProtocolVersion = [np integerForKey:@"protocolVersion"];
                if ([deviceInfo protocolVersion] > receivedProtocolVersion) {
                    os_log_with_type(logger, OS_LOG_TYPE_INFO, "Refusing to connect to a device using an older protocol version");
                    [self rejectSocket:sock];
                    return;
                }
            }

            /* TLS */
            NSArray *myCerts = [[NSArray alloc] initWithObjects:(__bridge id)_identity, /*(__bridge id)cert2UseRef,*/ nil];
            NSDictionary *tlsSettings = [[NSDictionary alloc] initWithObjectsAndKeys:
                                         //(id)kCFStreamSocketSecurityLevelNegotiatedSSL, (id)kCFStreamSSLLevel,
                                         //(id)kCFBooleanFalse,       (id)kCFStreamSSLAllowsExpiredCertificates,  /* Disallowed expired certificate   */
                                         //(id)kCFBooleanFalse,       (id)kCFStreamSSLAllowsExpiredRoots,         /* Disallowed expired Roots CA      */
                                         //(id)kCFBooleanTrue,        (id)kCFStreamSSLAllowsAnyRoot,              /* Allow any root CA                */
                                         //(id)kCFBooleanFalse,       (id)kCFStreamSSLValidatesCertificateChain,  /* Do not validate all              */
                                         (id)deviceId,              (id)kCFStreamSSLPeerName,                   /* Set peer name to the one we received */
                                         // (id)[[SecKeyWrapper sharedWrapper] getPrivateKeyRef], (id),
                                         //(id)kCFBooleanTrue,        (id)GCDAsyncSocketManuallyEvaluateTrust,
                                         (__bridge CFArrayRef) myCerts, (id)kCFStreamSSLCertificates,
                                         (id)[NSNumber numberWithInt:0],       (id)kCFStreamSSLIsServer,
                                         (id)[NSNumber numberWithInt:1], (id)GCDAsyncSocketManuallyEvaluateTrust,
                                         nil];
            
            os_log_with_type(logger, self.debugLogLevel, "Start Client TLS");
            sock.userData = np;
            [sock startTLS: tlsSettings]; // Will call didReceiveTrust and then socketDidSecure
            return;
        }
    }
    // The line was empty or wasn't valid UTF-8
    [self rejectSocket:sock];
}

/**
 * Called when a socket has completed writing the requested data. Not called if there is an error.
 **/
- (void)socket:(GCDAsyncSocket *)sock didWriteDataWithTag:(long)tag
{
    
}

/**
 * Called if a write operation has reached its timeout without completing.
 * This method allows you to optionally extend the timeout.
 * If you return a positive time interval (> 0) the write's timeout will be extended by the given amount.
 * If you don't implement this method, or return a non-positive time interval (<= 0) the write will timeout as usual.
 *
 * The elapsed parameter is the sum of the original timeout, plus any additions previously added via this method.
 * The length parameter is the number of bytes that have been written so far for the write operation.
 *
 * Note that this method may be called multiple times for a single write if you return positive numbers.
 **/
- (NSTimeInterval)socket:(GCDAsyncSocket *)sock shouldTimeoutWriteWithTag:(long)tag
                 elapsed:(NSTimeInterval)elapsed
               bytesDone:(NSUInteger)length
{
    return 0;
}

/**
 * Called when a socket disconnects with or without error.
 *
 * If you call the disconnect method, and the socket wasn't already disconnected,
 * then an invocation of this delegate method will be enqueued on the delegateQueue
 * before the disconnect method returns.
 *
 * Note: If the GCDAsyncSocket instance is deallocated while it is still connected,
 * and the delegate is not also deallocated, then this method will be invoked,
 * but the sock parameter will be nil. (It must necessarily be nil since it is no longer available.)
 * This is a generally rare, but is possible if one writes code like this:
 *
 * asyncSocket = nil; // I'm implicitly disconnecting the socket
 *
 * In this case it may preferable to nil the delegate beforehand, like this:
 *
 * asyncSocket.delegate = nil; // Don't invoke my delegate method
 * asyncSocket = nil; // I'm implicitly disconnecting the socket
 *
 * Of course, this depends on how your state machine is configured.
 **/
- (void)socketDidDisconnect:(GCDAsyncSocket *)sock withError:(NSError *)err
{
    if (sock == nil) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO,
                         "deallocated socket disconnected with error: %{public}@",
                         err);
        return;
    }
    
    if (sock==_tcpSocket) {
        os_log_with_type(logger, (err) ? OS_LOG_TYPE_ERROR : OS_LOG_TYPE_INFO,
                         "tcp server disconnected with error: %{public}@",
                         err);
        _tcpSocket.delegate = nil;
        _tcpSocket=nil;
    }
    else
    {
        os_log_with_type(logger, (err) ? OS_LOG_TYPE_ERROR : OS_LOG_TYPE_INFO,
                         "tcp socket disconnected with error: %{public}@",
                         err);
        [self removePendingSocket:sock];
    }
}

// The reads done during the handshake have no timeout of their own. This limits the time for the
// whole handshake instead, including TLS, so it can't be extended by sending data slowly.
- (void)addPendingSocket:(GCDAsyncSocket *)sock
{
    @synchronized(_pendingSockets) {
        [_pendingSockets addObject:sock];
    }
    __weak GCDAsyncSocket *weakSock = sock;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, HANDSHAKE_TIMEOUT_SECONDS * NSEC_PER_SEC), socketQueue, ^{
        GCDAsyncSocket *pendingSock = weakSock;
        if (!pendingSock || ![self isPendingSocket:pendingSock]) {
            return;
        }
        os_log_with_type(self->logger, OS_LOG_TYPE_INFO, "Handshake timed out");
        [self removePendingSocket:pendingSock];
        [pendingSock disconnect]; // Will call socketDidDisconnect on its current delegate
    });
}

- (BOOL)isPendingSocket:(GCDAsyncSocket *)sock
{
    @synchronized(_pendingSockets) {
        return [_pendingSockets containsObject:sock];
    }
}

- (void)removePendingSocket:(GCDAsyncSocket *)sock
{
    @synchronized(_pendingSockets) {
        [_pendingSockets removeObject:sock];
    }
}

- (void)rejectSocket:(GCDAsyncSocket *)sock
{
    os_log_with_type(logger, OS_LOG_TYPE_INFO, "Closing rejected connection from %{mask.hash}@", [sock connectedHost]);
    sock.delegate = nil;
    [sock disconnect];
    [self removePendingSocket:sock];
}

- (BOOL)socketShouldManuallyEvaluateTrust:(GCDAsyncSocket *)sock
{
    os_log_with_type(logger, self.debugLogLevel, "Should Evaluate Certificate LanLinkProvider");
    return YES;
}

// After securing, create a LanLink for further communications
- (void)socketDidSecure:(GCDAsyncSocket *)sock
{
    if (![self isPendingSocket:sock]) {
        return; // Closed while this callback was queued
    }
    os_log_with_type(logger, self.debugLogLevel, "Connection is secure LanLinkProvider");

    NetworkPacket* np = (NetworkPacket *)sock.userData;
    NSInteger protocolVersion = [np integerForKey:@"protocolVersion"];
    NSString *deviceId = [np objectForKey:@"deviceId"];
    if (protocolVersion >= 8) {
        int64_t sentNumber;
        @synchronized (self.connectedLinks) {
            sentNumber = [LanLink generateConnectionNumber:((LanLink *)self.connectedLinks[deviceId]).connectionNumber];
        }
        V8IdentityExchangeDelegate *delegate = [[V8IdentityExchangeDelegate alloc] init:self deviceId:deviceId protocolVersion:protocolVersion sentConnectionNumber:sentNumber];
        [self.v8delegates addObject:delegate];
        NetworkPacket *myIdentity = [NetworkPacket createIdentityPacket];
        if (sentNumber != 0) {
            [myIdentity setObject:@(sentNumber) forKey:@"connectionNumber"];
        }
        [sock writeData:[myIdentity serialize] withTimeout:0 tag:PACKET_TAG_IDENTITY];
        [sock setDelegate:delegate]; // the delegate will call finishAddingSocket
        [sock readDataToData:[GCDAsyncSocket LFData] withTimeout:-1 maxLength:MAX_IDENTITY_PACKET_SIZE tag:0];
    } else {
        [self finishAddingSocket:sock connectionNumber:0 forIdentityPacket:np];
    }
}

- (void) enableNoDelay:(GCDAsyncSocket*)sock
{
    [sock performBlock:^{
        int noDelay = 1;
        if (setsockopt([sock socketFD], IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay)) != 0) {
            os_log_with_type(self->logger, OS_LOG_TYPE_ERROR, "Could not set TCP_NODELAY: %{darwin.errno}d", errno);
        }
    }];
}

- (void) finishAddingSocket:(GCDAsyncSocket*)sock connectionNumber:(int64_t)connectionNumber forIdentityPacket:(NetworkPacket*)np
{
    [self enableNoDelay:sock];

    NSString *deviceId = [np objectForKey:@"deviceId"];
    id peerCert = [_peerCertBySocket objectForKey:sock];
    [_peerCertBySocket removeObjectForKey:sock];
    if (!peerCert) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Secured socket has no peer certificate, aborting");
        [self rejectSocket:sock];
        return;
    }
    SecCertificateRef cert = (__bridge SecCertificateRef)peerCert;
    DeviceInfo* deviceInfo = [DeviceInfo fromNetworkPacket:np cert:cert];

    // if existing LanLink exists, DON'T create a new one
    LanLink *link;
    BOOL isNewLink = NO;
    @synchronized (self.connectedLinks) {
        link = (LanLink *)self.connectedLinks[deviceId];
        if (!link) {
            link = [[LanLink alloc] init:sock connectionNumber:connectionNumber deviceInfo:deviceInfo];
            self.connectedLinks[deviceId] = link;
            isNewLink = YES;
        }
    }
    if (!isNewLink) {
        if (![(__bridge id)link._deviceInfo.cert isEqual:(__bridge id)cert]) {
            os_log_with_type(logger, OS_LOG_TYPE_ERROR, "LanLink was asked to replace a socket but the certificate doesn't match, aborting");
            [self rejectSocket:sock];
            return;
        }
        if ([link shouldKeepCurrentConnection:connectionNumber]) {
            os_log_with_type(logger, OS_LOG_TYPE_INFO,
                             "Both devices connected at the same time, keeping the current connection to %{mask.hash}@",
                             deviceId);
            [self rejectSocket:sock];
            return;
        }
        [link setSocket:sock connectionNumber:connectionNumber];
        // reuse existing link once socket secures
        [[self _linkProviderDelegate] onDeviceIdentityUpdatePacketReceived:deviceInfo];
    } else {
        // inform the background about the new LanLink
        if ([self _linkProviderDelegate]) {
            [[self _linkProviderDelegate] onConnectionReceived:link];
        }
    }
    // The link owns the socket now
    [self removePendingSocket:sock];
    // Only start reading once the link has a Device, so it knows if the device is paired
    [link readNextPacket];
}

// This gets called when we start server TLS reusing an old link, and
// it's now our term to evaluate client's certificate.
- (void)socket:(GCDAsyncSocket *)sock didReceiveTrust:(SecTrustRef)trust completionHandler:(void (^)(BOOL shouldTrustPeer))completionHandler
{
    NetworkPacket *np = (NetworkPacket *)sock.userData;
    NSString* deviceId=[np objectForKey:@"deviceId"];
    if ([[CertificateService shared] verifyCertificateEqualityWithTrust:trust
                                           fromRemoteDeviceWithDeviceID:deviceId]) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "LanLinkProvider's didReceiveTrust received Certificate from %{mask.hash}@, trusting", [sock connectedHost]);
        SecCertificateRef cert = [[CertificateService shared] extractRemoteCertFromTrustWithTrust:trust];
        [_peerCertBySocket setObject:(__bridge id)cert forKey:sock];
        completionHandler(YES);// give YES if we want to trust, NO if we don't
    } else {
        completionHandler(NO);
    }
}

+ (uint16_t)openServerSocket:(GCDAsyncSocket *)socket
        onFreePortStartingAt:(uint16_t)minPort
                       error:(NSError **)errPtr {
    uint16_t port = minPort;
    NSError *err;
    os_log_t logger = os_log_create([NSString kdeConnectOSLogSubsystem].UTF8String,
                                    NSStringFromClass([self class]).UTF8String);
    
    while (![socket acceptOnPort:port error:&err]) {
        os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                         "tcp socket start on port %hu errored: %{public}@",
                         port, err);
        port++;
        if (port > MAX_TCP_PORT) {
            os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                             "tcp socket has no available port to use");
            if (errPtr) {
                *errPtr = err;
            }
            return 0;
        }
    }
    
    return port;
}

@end
