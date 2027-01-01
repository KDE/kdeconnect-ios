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

#import "BaseLink.h"
#import "GCDAsyncSocket.h"

@class BaseLink;

@interface LanLink : BaseLink <GCDAsyncSocketDelegate>

/// The number of the connection our current socket belongs to, 0 if none. Only use from the LanLinkProvider's socketQueue.
@property(nonatomic, readonly) int64_t connectionNumber;

- (LanLink *)init:(GCDAsyncSocket*)socket
 connectionNumber:(int64_t)connectionNumber
       deviceInfo:(DeviceInfo*)deviceInfo;
- (BOOL) sendPacket:(NetworkPacket *)np tag:(long)tag;
- (void) setSocket:(GCDAsyncSocket *)newSocket connectionNumber:(int64_t)newConnectionNumber;
- (void) readNextPacket;
/// When two devices connect to each other at the same time, each can see a different socket as the newest and close the other.
/// To avoid it, both keep the connection with the highest number. In each connection, both devices send a random number higher
/// than the number of the connection they are using, if any, and the highest of the two is the number of the new connection.
/// This way a connection started later always has a higher number. The desktop and Android apps must follow the same rules.
///
/// Connections have no number (0) if the other device doesn't support this. In that case we use the newest.
- (BOOL) shouldKeepCurrentConnection:(int64_t)newConnectionNumber;
/// Returns a random number higher than currentNumber, or 0 if it would be too large.
+ (int64_t) generateConnectionNumber:(int64_t)currentNumber;
/// Returns the number of a connection given the ones sent by each device, or 0 if any of them isn't valid. The received one can have any type.
+ (int64_t) combineSentConnectionNumber:(int64_t)sent received:(id)received;
- (void) disconnect;
@end
