/*
 * SPDX-FileCopyrightText: 2014 YANG Qiao <yangqiao0505@me.com>
 *                         2020-2021 Weixuan Xiao <veyx.shaw@gmail.com>
 *                         2021 Lucas Wang <lucas.wang@tuta.io>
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

#import "LanLink.h"
#import "LanLinkProvider.h"
#import "Device.h"
#import "KDE_Connect-Swift.h"

#import <netinet/in.h>

@import os.log;

#define PAYLOAD_PORT 1739
#define PAYLOAD_SEND_DELAY 0 //ns
// NSUInteger defaultReadLength = (1024 * 32) from CocoaAsyncSocket
#define CHUNK_SIZE (1024 * 32)
#define MAX_UNPAIRED_PACKET_SIZE (64 * 1024)

#define MAX_CONNECTION_NUMBER ((1LL << 53) - 1) // Larger integers aren't exact in JSON
#define MAX_CONNECTION_NUMBER_STEP (1U << 31)

@interface LanLink()
{
    uint16_t _payloadPort;
    dispatch_queue_t _socketQueue;
    os_log_t logger;
}

@property(nonatomic) GCDAsyncSocket* _socket;
@property(nonatomic) NetworkPacket* _pendingPairNP;

// Lock using _socketsForIncomingPayload
@property(nonatomic) NSMutableArray<GCDAsyncSocket *> *socketsForIncomingPayload;

// Lock using _socketsForOutgoingPayload
@property(nonatomic) NSMutableArray<GCDAsyncSocket *> *socketsForOutgoingPayload;
@property(nonatomic) NSMutableArray<KDEFileTransferItem *> *pendingOutgoingItems;
// Only one payload is sent at a time; sockets that finish TLS meanwhile wait here, in order.
@property(nonatomic) GCDAsyncSocket *activeOutgoingPayloadSocket;
@property(nonatomic) NSMutableArray<GCDAsyncSocket *> *waitingOutgoingPayloadSockets;

@property(nonatomic) SecIdentityRef _identity;
@property(nonatomic) GCDAsyncSocket* _fileServerSocket;

@end

@implementation LanLink

@synthesize _pendingPairNP;
@synthesize _socket;
@synthesize _identity;
@synthesize _fileServerSocket;

- (LanLink *) init:(GCDAsyncSocket*)socket
  connectionNumber:(int64_t)connectionNumber
        deviceInfo:(DeviceInfo*)deviceInfo
{
    if (self = [super init:deviceInfo])
    {
        logger = os_log_create([NSString kdeConnectOSLogSubsystem].UTF8String,
                               NSStringFromClass([self class]).UTF8String);
        _pendingPairNP=nil;
        [self setSocket:socket connectionNumber:connectionNumber];
        
        _socketsForOutgoingPayload = [NSMutableArray arrayWithCapacity:1];
        _pendingOutgoingItems = [NSMutableArray arrayWithCapacity:1];
        _waitingOutgoingPayloadSockets = [NSMutableArray arrayWithCapacity:1];
        
        _socketsForIncomingPayload = [NSMutableArray arrayWithCapacity:1];
        
        _payloadPort=PAYLOAD_PORT;
        _socketQueue=dispatch_queue_create("com.kde.org.kdeconnect.payload_socketQueue", NULL);
    
        [self loadSecIdentity];
    }
    return self;
}

- (os_log_type_t)debugLogLevel {
    if ([KdeConnectSettings shared].isDebuggingNetworkPacket) {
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
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Certificate loading failed: %d", status);
    } else {
        _identity = identityApp;
        os_log_with_type(logger, self.debugLogLevel, "Certificate loaded successfully");
    }
    CFRelease(privateKeyRef);
    // The ownership of SecIdentityRef is in CertificateService
}

- (BOOL) sendPacket:(NetworkPacket *)np tag:(long)tag
{
    os_log_with_type(logger, self.debugLogLevel, "llink send packet");
    if (![_socket isConnected]) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "LanLink: Device:%@ disconnected", [self _deviceInfo].id);
        return NO;
    }
    
    // If sharing file, start file sharing procedure
    if (np.payloadPath != nil && np.type == NetworkPacketTypeShare) {
        [np.payloadPath startAccessingSecurityScopedResource];
        NSError *error;
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:np.payloadPath
                                                                   error:&error];
        if (error) {
            os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                             "Can't create file handle for %{public}@ due to %{public}@",
                             [np objectForKey:@"filename"],
                             error);
            [np.payloadPath stopAccessingSecurityScopedResource];
            [self cancelOutgoingPayloadsAsync];
            [self.linkDelegate onPacket:np
                      sendWithPacketTag:PACKET_TAG_PAYLOAD
                         failedWithError:error];
            return NO;
        }
        
        if (_fileServerSocket == nil) {
            _fileServerSocket = [[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:_socketQueue];
            if (![_fileServerSocket isConnected]) {
                _payloadPort = [LanLinkProvider openServerSocket:_fileServerSocket
                                            onFreePortStartingAt:PAYLOAD_PORT
                                                           error:&error];
                if (error) {
                    os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                                     "Error binding payload port: %{public}@",
                                     error);
                    _fileServerSocket = nil;
                    [handle closeAndReturnError:nil];
                    [np.payloadPath stopAccessingSecurityScopedResource];
                    [self cancelOutgoingPayloadsAsync];
                    [self.linkDelegate onPacket:np
                              sendWithPacketTag:PACKET_TAG_PAYLOAD
                                 failedWithError:error];
                    return NO;
                } else {
                    os_log_with_type(logger, self.debugLogLevel,
                                     "Binding payload server on port %hu",
                                     _payloadPort);
                }
            }
        }
        NSMutableDictionary<NSString *, id> *infoWithPort = [[NSMutableDictionary alloc]
                                                             initWithDictionary:np.payloadTransferInfo];
        infoWithPort[@"port"] = [NSNumber numberWithUnsignedShort:_payloadPort];
        np.payloadTransferInfo = infoWithPort;
        
        @synchronized (_socketsForOutgoingPayload) {
            KDEFileTransferItem *item = [[KDEFileTransferItem alloc] initWithFileHandle:handle
                                                                         networkPacket:np];
            [_pendingOutgoingItems addObject:item];
        }
    }
    
    NSData* data=[np serialize];
    _socket.userData = np;
    [_socket writeData:data withTimeout:-1 tag:tag];
    os_log_with_type(logger, self.debugLogLevel, "%{public}@", [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
    
    return YES;
}

- (void)setSocket:(GCDAsyncSocket *)newSocket connectionNumber:(int64_t)newConnectionNumber {
    if (_socket) {
        _socket.delegate = nil;
        [_socket disconnect];
    }
    _socket = newSocket;
    _connectionNumber = newConnectionNumber;
    [_socket setDelegate:self];
    os_log_with_type(logger, OS_LOG_TYPE_INFO,
                     "new lan link socket for device:%{mask.hash}@ configured",
                     [self _deviceInfo].id);
}

// If the line exceeds maxLength, GCDAsyncSocket fails the read and closes the socket.
// The limit can't be changed once the read is issued, so if we accept a pairing request
// while waiting for a read, a first packet over MAX_UNPAIRED_PACKET_SIZE drops the link.
- (void) readNextPacket
{
    BOOL isPaired = [(Device *)self.linkDelegate isPaired];
    NSUInteger maxLength = isPaired ? MAX_PACKET_SIZE : MAX_UNPAIRED_PACKET_SIZE;
    [_socket readDataToData:[GCDAsyncSocket LFData] withTimeout:-1 maxLength:maxLength tag:PACKET_TAG_NORMAL];
}

- (BOOL)shouldKeepCurrentConnection:(int64_t)newConnectionNumber {
    return [_socket isConnected] && newConnectionNumber != 0 && _connectionNumber > newConnectionNumber;
}

+ (int64_t)generateConnectionNumber:(int64_t)currentNumber {
    int64_t number = currentNumber + 1 + arc4random_uniform(MAX_CONNECTION_NUMBER_STEP);
    return number <= MAX_CONNECTION_NUMBER ? number : 0;
}

+ (int64_t)combineSentConnectionNumber:(int64_t)sent received:(id)received {
    // Booleans are also a NSNumber
    if (![received isKindOfClass:[NSNumber class]] || CFGetTypeID((__bridge CFTypeRef)received) == CFBooleanGetTypeID()) {
        return 0;
    }
    double value = [received doubleValue]; // Exact for all the valid numbers
    if (sent <= 0 || !(value >= 1 && value <= MAX_CONNECTION_NUMBER) || value != floor(value)) {
        return 0;
    }
    return MAX(sent, (int64_t)value);
}

- (void) disconnect
{
    // Detach first: otherwise socketDidDisconnect: would call onLinkDestroyed: a second
    // time from the socket queue, racing the call below.
    _socket.delegate = nil;
    if ([_socket isConnected]) {
        [_socket disconnect];
    }
    [self.linkDelegate onLinkDestroyed:self];
    _pendingPairNP=nil;
    os_log_with_type(logger, OS_LOG_TYPE_INFO, "LanLink: Device:%{mask.hash}@ disconnected", [self _deviceInfo].id);
}

#pragma mark TCP delegate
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
- (void)socket:(GCDAsyncSocket *)sock didAcceptNewSocket:(GCDAsyncSocket *)newSocket
{
    os_log_with_type(logger, self.debugLogLevel, "Lanlink: didAcceptNewSocket");

    /* TLS Connection */
    NSArray *myCerts = [[NSArray alloc] initWithObjects:(__bridge id)_identity, /*(__bridge id)cert2UseRef,*/ nil];

    NSDictionary *tlsSettings = [[NSDictionary alloc] initWithObjectsAndKeys:
         (id)[NSNumber numberWithInt:1],    (id)kCFStreamSSLIsServer,
         (__bridge CFArrayRef) myCerts, (id)kCFStreamSSLCertificates,
    nil];

    @synchronized (_socketsForOutgoingPayload) {
        KDEFileTransferItem *item = _pendingOutgoingItems.firstObject;
        if (item == nil) {
            // E.g. a late connection for a payload that was cancelled
            os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                             "Payload connection received but no payload is pending, closing it");
            [newSocket disconnect];
            return;
        }
        newSocket.userData = item;
        [_pendingOutgoingItems removeObjectAtIndex:0];
        [_socketsForOutgoingPayload insertObject:newSocket atIndex:0];
    }
    [newSocket startTLS: tlsSettings];
    os_log_with_type(logger, self.debugLogLevel, "Start Server TLS to send file");
}


/**
 * Called when a socket connects and is ready for reading and writing.
 * The host parameter will be an IP address, not a DNS name.
 **/
- (void)socket:(GCDAsyncSocket *)sock didConnectToHost:(NSString *)host port:(uint16_t)port
{
    os_log_with_type(logger, OS_LOG_TYPE_INFO, "Lanlink did connect to payload host, begin receiving data from %{mask.hash}@ %d", host, port);

    /* TLS Connection */
    NSArray *myCerts = [[NSArray alloc] initWithObjects:(__bridge id)_identity, /*(__bridge id)cert2UseRef,*/ nil];

    NSDictionary *tlsSettings = [[NSDictionary alloc] initWithObjectsAndKeys:
         (id)[NSNumber numberWithInt:0],    (id)kCFStreamSSLIsServer,
         (id)[NSNumber numberWithInt:1],    (id)GCDAsyncSocketManuallyEvaluateTrust,
         (__bridge CFArrayRef) myCerts, (id)kCFStreamSSLCertificates,
    nil];

    //NSLog(@"%@", myCerts);
    [sock startTLS: tlsSettings];
    os_log_with_type(logger, self.debugLogLevel, "Start Client TLS to receive file");
}

/**
 * Called when a socket has completed reading the requested data into memory.
 * Not called if there is an error.
 **/
- (void)socket:(GCDAsyncSocket *)sock didReadData:(NSData *)data withTag:(long)tag
{
    // If the data received has a payload tag (indicating that it is a payload, e.g file transferred
    // from the Share plugin, prepare a NetworkPacket with the payload in it and give it to the
    // Plugins to handle it
    os_log_with_type(logger, self.debugLogLevel,
                     "Packet received with tag: %{public}@",
                     [NetworkPacket descriptionFor: tag]);
    if (tag==PACKET_TAG_PAYLOAD) {
        NSUInteger readLength = data.length;
        [self writeReceivedChunk:data for:sock];
        KDEFileTransferItem *item = (KDEFileTransferItem *)sock.userData;
        if (item.totalBytesCompleted == item.totalBytes.longValue || readLength == 0) {
            [self attachAndProcessPayload:sock];
        } else {
            [self receivePayloadWithSocket:sock];
        }
        return;
    }
    
    os_log_with_type(logger, self.debugLogLevel, "llink did read data");
    [self processPacket:sock :data];
    [self readNextPacket];
}

/**
 * Called when a socket has completed writing the requested data. Not called if there is an error.
 **/
- (void)socket:(GCDAsyncSocket *)sock didWriteDataWithTag:(long)tag {
    os_log_with_type(logger, self.debugLogLevel,
                     "llink didWriteData for tag %{public}@",
                     [NetworkPacket descriptionFor:tag]);
    if (tag == PACKET_TAG_PAYLOAD) {
        [self sendPayloadWithSocket:sock];
        return;
    }
    [self.linkDelegate onPacket:_socket.userData sentWithPacketTag:tag];
}

/**
 * Called if a read operation has reached its timeout without completing.
 * This method allows you to optionally extend the timeout.
 * If you return a positive time interval (> 0) the read's timeout will be extended by the given amount.
 * If you don't implement this method, or return a non-positive time interval (<= 0) the read will timeout as usual.
 *
 * The elapsed parameter is the sum of the original timeout, plus any additions previously added via this method.
 * The length parameter is the number of bytes that have been read so far for the read operation.
 *
 * Note that this method may be called multiple times for a single read if you return positive numbers.
 **/
- (NSTimeInterval)socket:(GCDAsyncSocket *)sock shouldTimeoutReadWithTag:(long)tag
                 elapsed:(NSTimeInterval)elapsed
               bytesDone:(NSUInteger)length
{
    return 0;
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
 * then an invocation of this delegate method will be enqueued on the _socketQueue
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
    @synchronized (_socketsForIncomingPayload) {
        if ([_socketsForIncomingPayload containsObject:sock]) {
            os_log_with_type(logger, OS_LOG_TYPE_INFO,
                             "llink payload receiving socket disconnected with error: %{public}@",
                             err);
            KDEFileTransferItem *item = (KDEFileTransferItem *)sock.userData;
            if (item.totalBytes == nil
                && err.domain == GCDAsyncSocketErrorDomain
                && err.code == GCDAsyncSocketClosedError) {
                os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                                 "unknown length payload receiving ended with %lu bytes in buffer",
                                 item.buffer.length);
                if (item.buffer.length > 0) {
                    os_log_with_type(logger, OS_LOG_TYPE_INFO,
                                     "appending remaining bytes in buffer to file handle");
                    [self writeReceivedChunk:item.buffer for:sock];
                }
                [self attachAndProcessPayload:sock];
            } else {
                [self removeIncomingPayloadReceivingSocket:sock
                                       deleteTemporaryFile:YES];
                [self.linkDelegate onReceivingPayload:item failedWithError:err];
            }
        }
    }
    @synchronized (_socketsForOutgoingPayload) {
        if ([_socketsForOutgoingPayload containsObject:sock]) {
            os_log_with_type(logger, OS_LOG_TYPE_INFO,
                             "llink payload sending socket disconnected with error: %{public}@",
                             err);
            [self removeOutgoingPayloadSendingSocket:sock error:err];
        }
    }
    if (self.linkDelegate && (sock == _socket)) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "llink socket did disconnect with error: %{public}@", err);
        [self.linkDelegate onLinkDestroyed:self];
    }
}

- (void)socketDidSecure:(GCDAsyncSocket *)sock
{
    os_log_with_type(logger, self.debugLogLevel, "Connection is secure");
    
    BOOL isOutgoingPayload = NO;
    @synchronized(_socketsForOutgoingPayload){
        if ([_socketsForOutgoingPayload containsObject:sock]) {
            // I'm the server. Send one payload at a time: the next file may be announced
            // (and connected) while the previous one is still being sent, but because receivers
            // set up the connection before they are ready to read from it, sending right away
            // would buffer the whole file in memory.
            [_waitingOutgoingPayloadSockets addObject:sock];
            isOutgoingPayload = YES;
        }
    }
    if (isOutgoingPayload) {
        [self startNextOutgoingPayload];
    }

    @synchronized (_socketsForIncomingPayload) {
        if ([_socketsForIncomingPayload containsObject:sock]) {
            // I'm the client
            [self receivePayloadWithSocket: sock];
        }
    }
}

// This gets called when a saved device comes back online, AND when initially pairing
// So we need to deal with 2 possibilities here:

// TODO: when didReceiveTrust gets called, there are 2 possibilities:
// 1. If device is new/never been paired before, just trust it
// 2. If device's been paired before, check for the already stored certificate to check whether
// its signature matches that of the device trying to connect

// Remember, this is LanLink, so _deviceId is the id of the REMOTE device, we can use this to perform look-ups!!!!!

- (void)socket:(GCDAsyncSocket *)sock didReceiveTrust:(SecTrustRef)trust completionHandler:(void (^)(BOOL shouldTrustPeer))completionHandler
{
    if ([[CertificateService shared] verifyCertificateEqualityWithTrust:trust
                                   fromRemoteDeviceWithDeviceID:[self _deviceInfo].id]) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO, "LanLink's didReceiveTrust received Certificate from %{mask.hash}@, trusting", [sock connectedHost]);
        completionHandler(YES);
    } else {
        completionHandler(NO);
    }
}

#pragma mark - Sending Payloads for Share Plugin

- (void)sendPayloadWithSocket:(GCDAsyncSocket *)sock {
    KDEFileTransferItem *item = (KDEFileTransferItem *)sock.userData;
    NSFileHandle *handle = item.fileHandle;
    NSError *error;
    NSData *chunk = [handle readDataUpToLength:CHUNK_SIZE error:&error];
    if (error) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                         "Failed to read chunk due to %{public}@",
                         error);
        sock.delegate = nil;
        [sock disconnect];
        [self removeOutgoingPayloadSendingSocket:sock error:error];
        return;
    }
    if ([chunk length] == 0) {
        [self removeOutgoingPayloadSendingSocket:sock error:nil];
        return;
    } else {
        item.totalBytesCompleted += [chunk length];
        [self.linkDelegate onSendingPayload:item];
    }
    dispatch_time_t t = dispatch_time(DISPATCH_TIME_NOW, 0);
    t=dispatch_time(t, PAYLOAD_SEND_DELAY*NSEC_PER_MSEC);
    dispatch_after(t,_socketQueue, ^(void){
        [sock writeData:chunk withTimeout:-1 tag:PACKET_TAG_PAYLOAD];
    });
}

- (void)removeOutgoingPayloadSendingSocket:(GCDAsyncSocket *)sock
                                     error:(nullable NSError *)error {
    @synchronized (_socketsForOutgoingPayload) {
        [_socketsForOutgoingPayload removeObject:sock];
        [_waitingOutgoingPayloadSockets removeObject:sock];
        if (_activeOutgoingPayloadSocket == sock) {
            _activeOutgoingPayloadSocket = nil;
        }
    }
    KDEFileTransferItem *item = (KDEFileTransferItem *)sock.userData;
    NetworkPacket *np = item.networkPacket;
    [self closeOutgoingItem:item];
    if (error) {
        [self cancelOutgoingPayloads];
        [self.linkDelegate onPacket:np
                  sendWithPacketTag:PACKET_TAG_PAYLOAD
                     failedWithError:error];
    } else {
        [self.linkDelegate onPacket:np sentWithPacketTag:PACKET_TAG_PAYLOAD];
        [self startNextOutgoingPayload];
    }
}

/// Starts sending the next secured payload socket, unless a payload is already being sent.
/// Must be called on _socketQueue.
- (void)startNextOutgoingPayload {
    GCDAsyncSocket *nextSocket = nil;
    @synchronized (_socketsForOutgoingPayload) {
        if (_activeOutgoingPayloadSocket == nil && _waitingOutgoingPayloadSockets.count > 0) {
            nextSocket = _waitingOutgoingPayloadSockets.firstObject;
            [_waitingOutgoingPayloadSockets removeObjectAtIndex:0];
            _activeOutgoingPayloadSocket = nextSocket;
        }
    }
    if (nextSocket) {
        [self sendPayloadWithSocket:nextSocket];
    }
}

- (void)closeOutgoingItem:(KDEFileTransferItem *)item {
    [item.fileHandle closeAndReturnError:nil];
    [item.networkPacket.payloadPath stopAccessingSecurityScopedResource];
}

/// Aborts all the outgoing payloads, without notifying the delegate about them.
///
/// Called when one outgoing payload fails, because the share plugin gives up on the whole
/// batch in that case. Otherwise, the files already announced to the remote would keep
/// being sent, or stay queued and get paired with the connection for the next batch.
///
/// Must be called on _socketQueue, where payloads are sent, so we don't close a file mid-read.
- (void)cancelOutgoingPayloads {
    NSArray<GCDAsyncSocket *> *sockets;
    NSArray<KDEFileTransferItem *> *pendingItems;
    @synchronized (_socketsForOutgoingPayload) {
        sockets = [_socketsForOutgoingPayload copy];
        pendingItems = [_pendingOutgoingItems copy];
        [_socketsForOutgoingPayload removeAllObjects];
        [_pendingOutgoingItems removeAllObjects];
        [_waitingOutgoingPayloadSockets removeAllObjects];
        _activeOutgoingPayloadSocket = nil;
    }
    for (GCDAsyncSocket *sock in sockets) {
        sock.delegate = nil;
        [sock disconnect];
        [self closeOutgoingItem:(KDEFileTransferItem *)sock.userData];
    }
    for (KDEFileTransferItem *item in pendingItems) {
        [self closeOutgoingItem:item];
    }
    if (sockets.count > 0 || pendingItems.count > 0) {
        os_log_with_type(logger, OS_LOG_TYPE_INFO,
                         "Cancelled %lu outgoing payloads",
                         (unsigned long)(sockets.count + pendingItems.count));
    }
}

- (void)cancelOutgoingPayloadsAsync {
    dispatch_async(_socketQueue, ^{
        [self cancelOutgoingPayloads];
    });
}

#pragma mark - Receiving Payloads for Share Plugin

+ (NSData *)address:(NSData *)address withPort:(uint16_t)port {
    NSMutableData *result = [address mutableCopy];
    if ([GCDAsyncSocket isIPv4Address:address]) {
        ((struct sockaddr_in *)result.mutableBytes)->sin_port = htons(port);
    } else if ([GCDAsyncSocket isIPv6Address:address]) {
        ((struct sockaddr_in6 *)result.mutableBytes)->sin6_port = htons(port);
    }
    return result;
}

- (void)createSocketForReceivingPayloadOfNP:(NetworkPacket *)np incomingFromAddress:(NSData *)address {
    // Create file handle for writing data chunk by chunk to temporary file
    NSError *errorGettingDefaultDestination;
    NSURL *destinationDirectory = [NSURL defaultDestinationDirectoryAndReturnError:&errorGettingDefaultDestination];
    if (errorGettingDefaultDestination) {
        os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                         "Failed to get destination directory due to %{public}@",
                         errorGettingDefaultDestination);
        destinationDirectory = nil;
    }
    
    NSError *errorCreatingTemporaryDirectory = nil;
    NSString *tempDirectoryPath = [[NSFileManager defaultManager]
                                   URLForDirectory:NSItemReplacementDirectory
                                   inDomain:NSUserDomainMask
                                   appropriateForURL:destinationDirectory
                                   create:YES
                                   error:&errorCreatingTemporaryDirectory].path;
    if (errorCreatingTemporaryDirectory) {
        os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                         "Failed to create temporary directory due to %{public}@, defaulting to NSTemporaryDirectory",
                         errorCreatingTemporaryDirectory);
        tempDirectoryPath = NSTemporaryDirectory();
    }
    
    NSString *randomID = [[NSProcessInfo processInfo] globallyUniqueString];
    NSString *filename = [np objectForKey:@"filename"];
    randomID = [randomID stringByAppendingPathExtension:filename.pathExtension];
    
    NSArray<NSString *> *pathComponents = @[tempDirectoryPath, randomID];
    NSString *tempPath = [NSString pathWithComponents:pathComponents];
    BOOL exists = [[NSFileManager defaultManager]
                   createFileAtPath:tempPath contents:nil attributes:nil];
    if (!exists) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                         "Failed to create temporary file for receiving shared file at %@",
                         tempPath);
        return;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:tempPath];
    np.payloadPath = [NSURL fileURLWithPath:tempPath];
    
    // Received request from remote to start new TLS connection/socket to receive file
    GCDAsyncSocket* socket=[[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:_socketQueue];
    
    KDEFileTransferItem *item = [[KDEFileTransferItem alloc] initWithFileHandle:handle
                                                                 networkPacket:np];
    socket.userData = item;
    @synchronized(_socketsForIncomingPayload){
        [_socketsForIncomingPayload addObject:socket];
    }
    
    [self.linkDelegate willReceivePayload:item
                 totalNumOfFilesToReceive:[np integerForKey:@"numberOfFiles"]];
    
    os_log_with_type(logger, self.debugLogLevel, "Pending payload: size: %ld", [np _PayloadSize]);
    NSError *error = nil;
    uint16_t tcpPort = [[[np payloadTransferInfo] valueForKey:@"port"] unsignedIntValue];
    // Create new connection here
    if (![socket connectToAddress:[LanLink address:address withPort:tcpPort] error:&error]){
        os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                         "Lanlink connect to payload host failed due to %{public}@",
                         error);
        [self removeIncomingPayloadReceivingSocket:socket
                               deleteTemporaryFile:YES];
        [self.linkDelegate onReceivingPayload:item failedWithError:error];
    }
}

- (void)receivePayloadWithSocket:(GCDAsyncSocket *)sock {
    KDEFileTransferItem *item = (KDEFileTransferItem *)sock.userData;
    if (item.totalBytes != nil) {
        long length = CHUNK_SIZE;
        long remainingSize = item.totalBytes.longValue - item.totalBytesCompleted;
        if (remainingSize < CHUNK_SIZE) {
            length = remainingSize;
        }
        os_log_with_type(logger, self.debugLogLevel,
                         "Reading from socket %{public}@ %ld bytes",
                         sock, length);
        [sock readDataToLength:length withTimeout:-1 tag:PACKET_TAG_PAYLOAD];
    } else {
        [sock readDataWithTimeout:-1 buffer:item.buffer bufferOffset:0 maxLength:CHUNK_SIZE tag:PACKET_TAG_PAYLOAD];
    }
}

- (void)writeReceivedChunk:(NSData *)data for:(GCDAsyncSocket *)sock {
    KDEFileTransferItem *item = (KDEFileTransferItem *)sock.userData;
    NSFileHandle *handle = item.fileHandle;
    NSError *error;
    [handle writeData:data error:&error];
    if (error) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                         "Failed to write chunk to temporary file due to %{public}@",
                         error);
        sock.delegate = nil;
        [sock disconnect];
        [self removeIncomingPayloadReceivingSocket:sock
                               deleteTemporaryFile:YES];
        [self.linkDelegate onReceivingPayload:item failedWithError:error];
        return;
    }
    item.totalBytesCompleted += data.length;
    item.buffer.length = 0;
    [self.linkDelegate onReceivingPayload:item];
}

- (void)attachAndProcessPayload:(GCDAsyncSocket *)sock {
    @synchronized (_socketsForIncomingPayload) {
        BOOL exists = [_socketsForIncomingPayload containsObject:sock];
        if (!exists) {
            os_log_with_type(logger, OS_LOG_TYPE_FAULT,
                             "Finished writing file but %{public}@ is already cleaned up",
                             sock);
            return;
        }
        // Ensure that temporary file can't be deleted by removing sock
        [self removeIncomingPayloadReceivingSocket:sock
                               deleteTemporaryFile:NO];
    }
    KDEFileTransferItem *item = (KDEFileTransferItem *)sock.userData;
    NetworkPacket *np = item.networkPacket;
    np.type = NetworkPacketTypeShare;
    [self.linkDelegate onPacketReceived:np];
}

- (void)removeIncomingPayloadReceivingSocket:(GCDAsyncSocket *)sock
                         deleteTemporaryFile:(BOOL)deleteTemporaryFile {
    @synchronized(_socketsForIncomingPayload){
        [_socketsForIncomingPayload removeObject:sock];
    }
    KDEFileTransferItem *item = (KDEFileTransferItem *)sock.userData;
    NetworkPacket *np = item.networkPacket;
    [item.fileHandle closeAndReturnError:nil];
    NSURL *url = np.payloadPath;
    if (deleteTemporaryFile) {
        NSError *error;
        [[NSFileManager defaultManager] removeItemAtURL:url error:&error];
        if (error) {
            os_log_with_type(logger, OS_LOG_TYPE_ERROR,
                             "Failed to remove temporary file %{public}@ due to %{public}@",
                             url, error);
        }
    }
}

#pragma mark - Others

- (void)processPacket:(GCDAsyncSocket *)sock : (NSData *) data {
    NetworkPacket* np=[NetworkPacket unserialize:data];
    if (self.linkDelegate && np) {
        if ([np.type isEqualToString:NetworkPacketTypePair]) {
            _pendingPairNP=np;
        }
        // If contains transfer info, connect to remote using a new socket to transfer payload
        // Note: Ubuntu 20.04 sends `payloadSize` and (empty) `payloadTransferInfo` for all packets.
        // Ignore the payloads from unpaired devices. onPacketReceived won't process those packets either, unless it's a pair packet.
        BOOL isPaired = [(Device *)self.linkDelegate isPaired];
        if (isPaired && [[[np payloadTransferInfo] objectForKey:@"port"] isKindOfClass:[NSNumber class]]) {
            // "If that field is not set it should generate a filename."
            // https://invent.kde.org/network/kdeconnect-kde/-/blob/master/plugins/share/README
            if (![np stringForKey:@"filename"]) { // Missing or not a string
                [np setObject:NSLocalizedString(@"untitled",
                                                "Filename to use for an unnamed file")
                       forKey:@"filename"];
            }
            [self createSocketForReceivingPayloadOfNP:np
                                  incomingFromAddress:[sock connectedAddress]];
        } else {
            [self.linkDelegate onPacketReceived:np];
        }
    }
}

@end

