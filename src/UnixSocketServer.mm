/*
 * UnixSocketServer.mm
 * TrollVNC - Unix Domain Socket Server for HID Automation
 *
 * Listens on /var/run/trollvnc.sock for JSON commands from ShadowFlowDaemon
 * Protocol: JSON-over-newline (each command is a JSON object followed by \n)
 *
 * Supported commands:
 * - ping: Health check
 * - tap: Single tap at x,y
 * - doubletap: Double tap at x,y
 * - longpress: Long press at x,y with duration
 * - swipe: Swipe from x1,y1 to x2,y2 with duration
 * - drag: Drag gesture
 * - pinch: Pinch gesture
 * - home: Home button press
 * - power: Power button press
 * - volumeUp/volumeDown: Volume buttons
 * - type: Type text
 * - key: Send key event
 * - capture: Screen capture
 * - info: Get device info (screen size, etc.)
 *
 * Copyright (c) 2024-2025 ShadowTech. All rights reserved.
 */

#if !__has_feature(objc_arc)
#warning This file must be compiled with ARC. Use -fobjc-arc flag.
#endif

#import "UnixSocketServer.h"
#import "STHIDEventGenerator.h"
#import "ScreenCapturer.h"
#import "Logging.h"
#import <UIKit/UIKit.h>

// Printf-style logging macro for errors
#define TVPrintError(fmt, ...)                                                                                         \
    do {                                                                                                               \
        fprintf(stderr, "[UnixSocketServer] " fmt "\r\n", ##__VA_ARGS__);                                              \
    } while (0)

#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <dispatch/dispatch.h>

// External functions for screen capture
#ifdef __cplusplus
extern "C" {
#endif
void CARenderServerRenderDisplay(kern_return_t, CFStringRef, IOSurfaceRef, int, int);
#ifdef __cplusplus
}
#endif

#pragma mark - Private Interface

@interface UnixSocketServer ()
@property (nonatomic, assign) int listenFd;
@property (nonatomic, strong) dispatch_source_t acceptSource;
@property (nonatomic, strong) dispatch_queue_t serverQueue;
@property (nonatomic, assign) BOOL isRunning;
@end

#pragma mark - Implementation

@implementation UnixSocketServer

+ (instancetype)sharedServer {
    static UnixSocketServer *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[UnixSocketServer alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenFd = -1;
        _isRunning = NO;
        _serverQueue = dispatch_queue_create("com.trollvnc.unixsocket", DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL);
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

#pragma mark - Server Lifecycle

- (BOOL)start {
    if (self.isRunning) {
        return YES;
    }
    
    // Remove existing socket file
    unlink(TROLLVNC_SOCKET_PATH);
    
    // Create Unix domain socket
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        TVPrintError("UnixSocketServer: socket() failed: %s", strerror(errno));
        return NO;
    }
    
    // Set socket options
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
    
    // Bind to socket path
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, TROLLVNC_SOCKET_PATH, sizeof(addr.sun_path) - 1);
    
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        TVPrintError("UnixSocketServer: bind() failed: %s", strerror(errno));
        close(fd);
        return NO;
    }
    
    // Set socket permissions (allow mobile user)
    chmod(TROLLVNC_SOCKET_PATH, 0666);
    
    // Listen for connections
    if (listen(fd, 8) < 0) {
        TVPrintError("UnixSocketServer: listen() failed: %s", strerror(errno));
        close(fd);
        unlink(TROLLVNC_SOCKET_PATH);
        return NO;
    }
    
    // Set non-blocking
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    
    self.listenFd = fd;
    
    // Create dispatch source for accepting connections
    self.acceptSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.serverQueue);
    
    __weak __typeof__(self) weakSelf = self;
    dispatch_source_set_event_handler(self.acceptSource, ^{
        [weakSelf acceptConnection];
    });
    
    dispatch_source_set_cancel_handler(self.acceptSource, ^{
        __strong __typeof__(weakSelf) strongSelf = weakSelf;
        if (strongSelf && strongSelf.listenFd >= 0) {
            close(strongSelf.listenFd);
            strongSelf.listenFd = -1;
        }
        unlink(TROLLVNC_SOCKET_PATH);
    });
    
    dispatch_resume(self.acceptSource);
    self.isRunning = YES;
    
    TVLog(@"UnixSocketServer: listening on %s", TROLLVNC_SOCKET_PATH);
    return YES;
}

- (void)stop {
    if (!self.isRunning) {
        return;
    }
    
    if (self.acceptSource) {
        dispatch_source_cancel(self.acceptSource);
        self.acceptSource = nil;
    }
    
    self.isRunning = NO;
    TVLog(@"UnixSocketServer: stopped");
}

#pragma mark - Connection Handling

- (void)acceptConnection {
    for (;;) {
        struct sockaddr_un clientAddr;
        socklen_t clientLen = sizeof(clientAddr);
        
        int clientFd = accept(self.listenFd, (struct sockaddr *)&clientAddr, &clientLen);
        if (clientFd < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                break; // No more connections
            }
            TVLog(@"UnixSocketServer: accept() error: %s", strerror(errno));
            break;
        }
        
        // Handle connection in background
        dispatch_async(self.serverQueue, ^{
            [self handleConnection:clientFd];
        });
    }
}

- (void)handleConnection:(int)clientFd {
    // Set timeouts
    struct timeval tv;
    tv.tv_sec = 30;
    tv.tv_usec = 0;
    setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    
#ifdef SO_NOSIGPIPE
    int yes = 1;
    setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
    
    // Read buffer
    NSMutableData *buffer = [NSMutableData data];
    uint8_t chunk[4096];
    
    // Read until newline or timeout
    while (YES) {
        ssize_t n = recv(clientFd, chunk, sizeof(chunk), 0);
        if (n <= 0) {
            break;
        }
        
        [buffer appendBytes:chunk length:n];
        
        // Check for newline
        const uint8_t *bytes = (const uint8_t *)buffer.bytes;
        for (NSUInteger i = 0; i < buffer.length; i++) {
            if (bytes[i] == '\n') {
                // Found complete command
                NSData *commandData = [buffer subdataWithRange:NSMakeRange(0, i)];
                NSString *response = [self processCommand:commandData];
                
                // Send response
                NSData *responseData = [[response stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
                send(clientFd, responseData.bytes, responseData.length, 0);
                
                // Remove processed command from buffer
                [buffer replaceBytesInRange:NSMakeRange(0, i + 1) withBytes:NULL length:0];
                i = -1; // Reset to check for more commands
            }
        }
        
        // Limit buffer size
        if (buffer.length > 65536) {
            break;
        }
    }
    
    close(clientFd);
}

#pragma mark - Command Processing

- (NSString *)processCommand:(NSData *)data {
    NSError *error = nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    
    if (!json || error) {
        return @"{\"success\":false,\"error\":\"Invalid JSON\"}";
    }
    
    NSString *command = json[@"command"];
    NSDictionary *params = json[@"params"] ?: @{};
    
    if (!command) {
        return @"{\"success\":false,\"error\":\"Missing command\"}";
    }
    
    @try {
        // Route command to handler
        if ([command isEqualToString:@"ping"]) {
            return [self handlePing];
        }
        else if ([command isEqualToString:@"tap"]) {
            return [self handleTap:params];
        }
        else if ([command isEqualToString:@"doubletap"]) {
            return [self handleDoubleTap:params];
        }
        else if ([command isEqualToString:@"longpress"]) {
            return [self handleLongPress:params];
        }
        else if ([command isEqualToString:@"tap2"]) {
            return [self handleTwoFingerTap:params];
        }
        else if ([command isEqualToString:@"tap3"]) {
            return [self handleThreeFingerTap:params];
        }
        else if ([command isEqualToString:@"swipe"]) {
            return [self handleSwipe:params];
        }
        else if ([command isEqualToString:@"drag"]) {
            return [self handleDrag:params];
        }
        else if ([command isEqualToString:@"pinch"]) {
            return [self handlePinch:params];
        }
        else if ([command isEqualToString:@"home"]) {
            return [self handleHome:params];
        }
        else if ([command isEqualToString:@"homeDouble"]) {
            return [self handleHomeDouble];
        }
        else if ([command isEqualToString:@"homeLong"]) {
            return [self handleHomeLong];
        }
        else if ([command isEqualToString:@"power"]) {
            return [self handlePower];
        }
        else if ([command isEqualToString:@"powerDouble"]) {
            return [self handlePowerDouble];
        }
        else if ([command isEqualToString:@"powerTriple"]) {
            return [self handlePowerTriple];
        }
        else if ([command isEqualToString:@"powerLong"]) {
            return [self handlePowerLong];
        }
        else if ([command isEqualToString:@"volumeUp"]) {
            return [self handleVolumeUp];
        }
        else if ([command isEqualToString:@"volumeDown"]) {
            return [self handleVolumeDown];
        }
        else if ([command isEqualToString:@"lock"]) {
            return [self handleLock];
        }
        else if ([command isEqualToString:@"unlock"]) {
            return [self handleUnlock];
        }
        else if ([command isEqualToString:@"shake"]) {
            return [self handleShake];
        }
        else if ([command isEqualToString:@"snapshot"]) {
            return [self handleSnapshot];
        }
        else if ([command isEqualToString:@"spotlight"]) {
            return [self handleSpotlight];
        }
        else if ([command isEqualToString:@"keyboard"]) {
            return [self handleKeyboard];
        }
        else if ([command isEqualToString:@"type"]) {
            return [self handleType:params];
        }
        else if ([command isEqualToString:@"key"]) {
            return [self handleKey:params];
        }
        else if ([command isEqualToString:@"capture"]) {
            return [self handleCapture:params];
        }
        else if ([command isEqualToString:@"info"]) {
            return [self handleInfo];
        }
        else {
            return [NSString stringWithFormat:@"{\"success\":false,\"error\":\"Unknown command: %@\"}", command];
        }
    }
    @catch (NSException *exception) {
        return [NSString stringWithFormat:@"{\"success\":false,\"error\":\"%@\"}", exception.reason];
    }
}

#pragma mark - Command Handlers

- (NSString *)handlePing {
    return @"{\"success\":true,\"message\":\"pong\"}";
}

- (NSString *)handleTap:(NSDictionary *)params {
    CGFloat x = [params[@"x"] floatValue];
    CGFloat y = [params[@"y"] floatValue];
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen tap:CGPointMake(x, y)];
    
    return @"{\"success\":true}";
}

- (NSString *)handleDoubleTap:(NSDictionary *)params {
    CGFloat x = [params[@"x"] floatValue];
    CGFloat y = [params[@"y"] floatValue];
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen doubleTap:CGPointMake(x, y)];
    
    return @"{\"success\":true}";
}

- (NSString *)handleLongPress:(NSDictionary *)params {
    CGFloat x = [params[@"x"] floatValue];
    CGFloat y = [params[@"y"] floatValue];
    // duration is handled by STHIDEventGenerator (default 2.0s)
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen longPress:CGPointMake(x, y)];
    
    return @"{\"success\":true}";
}

- (NSString *)handleTwoFingerTap:(NSDictionary *)params {
    CGFloat x = [params[@"x"] floatValue];
    CGFloat y = [params[@"y"] floatValue];
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen twoFingerTap:CGPointMake(x, y)];
    
    return @"{\"success\":true}";
}

- (NSString *)handleThreeFingerTap:(NSDictionary *)params {
    CGFloat x = [params[@"x"] floatValue];
    CGFloat y = [params[@"y"] floatValue];
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen threeFingerTap:CGPointMake(x, y)];
    
    return @"{\"success\":true}";
}

- (NSString *)handleSwipe:(NSDictionary *)params {
    CGFloat fromX = [params[@"fromX"] floatValue];
    CGFloat fromY = [params[@"fromY"] floatValue];
    CGFloat toX = [params[@"toX"] floatValue];
    CGFloat toY = [params[@"toY"] floatValue];
    NSTimeInterval duration = [params[@"duration"] doubleValue];
    if (duration <= 0) duration = 0.3;
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen dragLinearWithStartPoint:CGPointMake(fromX, fromY)
                         endPoint:CGPointMake(toX, toY)
                         duration:duration];
    
    return @"{\"success\":true}";
}

- (NSString *)handleDrag:(NSDictionary *)params {
    CGFloat fromX = [params[@"fromX"] floatValue];
    CGFloat fromY = [params[@"fromY"] floatValue];
    CGFloat toX = [params[@"toX"] floatValue];
    CGFloat toY = [params[@"toY"] floatValue];
    NSTimeInterval duration = [params[@"duration"] doubleValue];
    if (duration <= 0) duration = 0.5;
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen dragCurveWithStartPoint:CGPointMake(fromX, fromY)
                        endPoint:CGPointMake(toX, toY)
                        duration:duration];
    
    return @"{\"success\":true}";
}

- (NSString *)handlePinch:(NSDictionary *)params {
    CGFloat x = [params[@"x"] floatValue];
    CGFloat y = [params[@"y"] floatValue];
    CGFloat scale = [params[@"scale"] floatValue];
    if (scale <= 0) scale = 0.5;
    NSTimeInterval duration = [params[@"duration"] doubleValue];
    if (duration <= 0) duration = 0.5;
    
    CGFloat size = 100; // Default pinch area
    CGRect bounds = CGRectMake(x - size/2, y - size/2, size, size);
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen pinchLinearInBounds:bounds scale:scale angle:0 duration:duration];
    
    return @"{\"success\":true}";
}

- (NSString *)handleHome:(NSDictionary *)params {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen menuPress];
    return @"{\"success\":true}";
}

- (NSString *)handleHomeDouble {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen menuDoublePress];
    return @"{\"success\":true}";
}

- (NSString *)handleHomeLong {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen menuLongPress];
    return @"{\"success\":true}";
}

- (NSString *)handlePower {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen powerPress];
    return @"{\"success\":true}";
}

- (NSString *)handlePowerDouble {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen powerDoublePress];
    return @"{\"success\":true}";
}

- (NSString *)handlePowerTriple {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen powerTriplePress];
    return @"{\"success\":true}";
}

- (NSString *)handlePowerLong {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen powerLongPress];
    return @"{\"success\":true}";
}

- (NSString *)handleVolumeUp {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen volumeIncrementPress];
    return @"{\"success\":true}";
}

- (NSString *)handleVolumeDown {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen volumeDecrementPress];
    return @"{\"success\":true}";
}

- (NSString *)handleLock {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen hardwareLock];
    return @"{\"success\":true}";
}

- (NSString *)handleUnlock {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen hardwareUnlock];
    return @"{\"success\":true}";
}

- (NSString *)handleShake {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen shakeIt];
    return @"{\"success\":true}";
}

- (NSString *)handleSnapshot {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen snapshotPress];
    return @"{\"success\":true}";
}

- (NSString *)handleSpotlight {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen toggleSpotlight];
    return @"{\"success\":true}";
}

- (NSString *)handleKeyboard {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen toggleOnScreenKeyboard];
    return @"{\"success\":true}";
}

- (NSString *)handleType:(NSDictionary *)params {
    NSString *text = params[@"text"];
    if (!text || text.length == 0) {
        return @"{\"success\":false,\"error\":\"Missing text\"}";
    }
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    for (NSUInteger i = 0; i < text.length; i++) {
        NSString *ch = [text substringWithRange:NSMakeRange(i, 1)];
        [gen keyPress:ch];
        [NSThread sleepForTimeInterval:0.02]; // Small delay between keys
    }
    
    return @"{\"success\":true}";
}

- (NSString *)handleKey:(NSDictionary *)params {
    NSString *key = params[@"key"];
    if (!key || key.length == 0) {
        return @"{\"success\":false,\"error\":\"Missing key\"}";
    }
    
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    [gen keyPress:key];
    
    return @"{\"success\":true}";
}

- (NSString *)handleCapture:(NSDictionary *)params {
    @autoreleasepool {
        NSDictionary *renderProps = [ScreenCapturer sharedRenderProperties];
        if (!renderProps) {
            return @"{\"success\":false,\"error\":\"Failed to get render properties\"}";
        }
        
        // Get screen dimensions
        CGFloat width = [renderProps[(__bridge NSString *)kIOSurfaceWidth] floatValue];
        CGFloat height = [renderProps[(__bridge NSString *)kIOSurfaceHeight] floatValue];
        
        // Return screen info (actual capture would be too large for JSON)
        return [NSString stringWithFormat:@"{\"success\":true,\"width\":%.0f,\"height\":%.0f}", width, height];
    }
}

- (NSString *)handleInfo {
    @autoreleasepool {
        NSDictionary *renderProps = [ScreenCapturer sharedRenderProperties];
        CGFloat width = 0, height = 0;
        if (renderProps) {
            width = [renderProps[(__bridge NSString *)kIOSurfaceWidth] floatValue];
            height = [renderProps[(__bridge NSString *)kIOSurfaceHeight] floatValue];
        }
        
        // Get device info
        NSString *model = [[UIDevice currentDevice] model];
        NSString *systemVersion = [[UIDevice currentDevice] systemVersion];
        NSString *name = [[UIDevice currentDevice] name];
        
        NSDictionary *info = @{
            @"success": @YES,
            @"screenWidth": @(width),
            @"screenHeight": @(height),
            @"model": model ?: @"",
            @"systemVersion": systemVersion ?: @"",
            @"name": name ?: @""
        };
        
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:info options:0 error:nil];
        return [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    }
}

@end
