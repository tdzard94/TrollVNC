/*
 * UnixSocketServer.h
 * TrollVNC - Unix Domain Socket Server for HID Automation
 *
 * Listens on /var/run/trollvnc.sock for commands from ShadowFlowDaemon
 * Provides HID event injection (tap, swipe, etc.) and screen capture
 *
 * Copyright (c) 2024-2025 ShadowTech. All rights reserved.
 */

#ifndef UnixSocketServer_h
#define UnixSocketServer_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Socket path for daemon communication
#define TROLLVNC_SOCKET_PATH "/var/run/trollvnc.sock"

@interface UnixSocketServer : NSObject

+ (instancetype)sharedServer;

/// Start listening on Unix socket
- (BOOL)start;

/// Stop the server
- (void)stop;

/// Check if server is running
@property (nonatomic, readonly) BOOL isRunning;

@end

NS_ASSUME_NONNULL_END

#endif /* UnixSocketServer_h */
