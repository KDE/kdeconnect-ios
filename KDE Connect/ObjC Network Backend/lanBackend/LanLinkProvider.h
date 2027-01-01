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

#import <Foundation/Foundation.h>
#import "LanLink.h"
#import "BaseLinkProvider.h"
#import "GCDAsyncUdpSocket.h"
#import "GCDAsyncSocket.h"

@class V8IdentityExchangeDelegate;

@interface LanLinkProvider : BaseLinkProvider <LinkDelegate, GCDAsyncSocketDelegate, GCDAsyncUdpSocketDelegate>

@property(nonatomic) NSMutableArray<V8IdentityExchangeDelegate *> *v8delegates;

- (LanLinkProvider *)initWithDelegate:(id<LinkProviderDelegate>)linkProviderDelegate;

+ (uint16_t)openServerSocket:(GCDAsyncSocket *)socket
        onFreePortStartingAt:(uint16_t)minPort
                       error:(NSError **)errPtr;

- (void) finishAddingSocket:(GCDAsyncSocket*)sock connectionNumber:(int64_t)connectionNumber forIdentityPacket:(NetworkPacket*)np;

/// Closes a connection that didn't become a link, and forgets about it
- (void)rejectSocket:(GCDAsyncSocket *)sock;
/// Returns NO if the connection was closed or it already became a link
- (BOOL)isPendingSocket:(GCDAsyncSocket *)sock;
- (void)removePendingSocket:(GCDAsyncSocket *)sock;

@end
