/*
 This file is part of TrollVNC
 Copyright (c) 2025 82Flex <82flex@gmail.com> and contributors
 
 CLI Automation Tool - Separate binary for HID events and screen capture
 
 This program is free software; you can redistribute it and/or modify
 it under the terms of the GNU General Public License version 2
 as published by the Free Software Foundation.
*/

#if !__has_feature(objc_arc)
#warning This file must be compiled with ARC. Use -fobjc-arc flag.
#endif

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <MobileCoreServices/MobileCoreServices.h>
#import <MobileCoreServices/UTCoreTypes.h>
#import <MobileCoreServices/LSApplicationProxy.h>
#import <MobileCoreServices/LSApplicationWorkspace.h>
#import <Vision/Vision.h>
#import <signal.h>
#import <sys/sysctl.h>

#import "IOSurfaceSPI.h"
#import "STHIDEventGenerator.h"
#import "ScreenCapturer.h"
#import "Logging.h"
#import "UnixSocketServer.h"

#pragma mark - External Functions

#ifdef __cplusplus
extern "C" {
#endif

void CARenderServerRenderDisplay(kern_return_t, CFStringRef, IOSurfaceRef, int, int);

#ifdef __cplusplus
}
#endif

#pragma mark - Private API Declarations

// FrontBoardServices - for terminating apps
@interface FBSSystemService : NSObject
+ (instancetype)sharedService;
- (void)terminateApplication:(NSString *)bundleID forReason:(int)reason andReport:(BOOL)report withDescription:(NSString *)description;
- (void)terminateApplicationGroup:(int)group forReason:(int)reason andReport:(BOOL)report withDescription:(NSString *)description;
- (pid_t)pidForApplication:(NSString *)bundleID;
@end

// SpringBoardServices - link directly with framework (from dyld shared cache)
#ifdef __cplusplus
extern "C" {
#endif

// SpringBoardServices functions
int SBSLaunchApplicationWithIdentifier(CFStringRef identifier, Boolean suspended);
CFStringRef SBSCopyFrontmostApplicationDisplayIdentifier(void);
CFArrayRef SBSCopyApplicationDisplayIdentifiers(bool onlyActive, bool debuggable);

#ifdef __cplusplus
}
#endif

#pragma mark - Logging Variables

BOOL tvncLoggingEnabled = NO;
BOOL tvncVerboseLoggingEnabled = NO;

#pragma mark - JSON Output Helpers

static void printJSON(NSDictionary *dict) {
    NSError *error = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&error];
    if (jsonData) {
        NSString *jsonString = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
        printf("%s\n", jsonString.UTF8String);
    } else {
        printf("{\"success\":false,\"error\":\"JSON serialization failed\"}\n");
    }
}

static void printSuccess(NSDictionary *data) {
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithDictionary:data];
    result[@"success"] = @YES;
    printJSON(result);
}

static void printError(NSString *error) {
    printf("{\"success\":false,\"error\":\"%s\"}\n", error.UTF8String);
}

#pragma mark - Screen Size Helper

// Get screen size in points (for HID events)
static CGSize getScreenSizeInPoints(void) {
    NSDictionary *renderProps = [ScreenCapturer sharedRenderProperties];
    CGFloat width = [renderProps[(__bridge NSString *)kIOSurfaceWidth] floatValue];
    CGFloat height = [renderProps[(__bridge NSString *)kIOSurfaceHeight] floatValue];
    
    // Get scale factor (typically 2x or 3x on modern devices)
    CGFloat scale = [[UIScreen mainScreen] scale];
    
    // Convert pixels to points
    return CGSizeMake(width / scale, height / scale);
}

// Detect if device uses gesture navigation (iPhone X and later, no home button)
static BOOL isGestureNavigationDevice(void) {
    // iPhone X and later have no home button
    // These devices have a safe area inset at the bottom for the home indicator
    
    if (@available(iOS 11.0, *)) {
        UIWindow *window = [[UIApplication sharedApplication] keyWindow];
        if (window) {
            CGFloat bottomInset = window.safeAreaInsets.bottom;
            // Devices with home indicator have bottom inset > 0 (usually 34pt)
            return bottomInset > 20.0;
        }
    }
    
    // Fallback: Check screen aspect ratio
    // iPhone X+ devices have taller screens (19.5:9 vs 16:9)
    CGSize screenSize = getScreenSizeInPoints();
    CGFloat aspectRatio = MAX(screenSize.width, screenSize.height) / MIN(screenSize.width, screenSize.height);
    return aspectRatio > 2.0; // iPhone X+ has ratio ~2.16
}

#pragma mark - Screen Capture

static int runCapture(const char *outputPath, const char *format, float quality) {
    @autoreleasepool {
        // Use ScreenCapturer's shared render properties
        NSDictionary *renderProps = [ScreenCapturer sharedRenderProperties];
        
        // Create IOSurface
        IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)renderProps);
        if (!surface) {
            printError(@"Failed to create IOSurface");
            return 1;
        }
        
        // Render display to surface
        CARenderServerRenderDisplay(0, CFSTR("LCD"), surface, 0, 0);
        
        // Lock surface for reading
        IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
        
        size_t surfaceWidth = IOSurfaceGetWidth(surface);
        size_t surfaceHeight = IOSurfaceGetHeight(surface);
        size_t bytesPerRow = IOSurfaceGetBytesPerRow(surface);
        void *baseAddress = IOSurfaceGetBaseAddress(surface);
        
        if (!baseAddress || surfaceWidth == 0 || surfaceHeight == 0) {
            IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
            CFRelease(surface);
            printError(@"Invalid surface data");
            return 1;
        }
        
        // Create CGImage from surface (ARGB format from ScreenCapturer)
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        CGContextRef context = CGBitmapContextCreate(
            baseAddress, surfaceWidth, surfaceHeight, 8, bytesPerRow, colorSpace,
            kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little
        );
        CGImageRef cgImage = CGBitmapContextCreateImage(context);
        CGContextRelease(context);
        CGColorSpaceRelease(colorSpace);
        
        IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
        CFRelease(surface);
        
        if (!cgImage) {
            printError(@"Failed to create CGImage");
            return 1;
        }
        
        // Encode to image data
        NSMutableData *imageData = [NSMutableData data];
        BOOL isPNG = format && strcasecmp(format, "png") == 0;
        CFStringRef imageType = isPNG ? kUTTypePNG : kUTTypeJPEG;
        
        CGImageDestinationRef destination = CGImageDestinationCreateWithData(
            (__bridge CFMutableDataRef)imageData, imageType, 1, NULL
        );
        
        if (destination) {
            if (!isPNG && quality > 0) {
                NSDictionary *options = @{
                    (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(quality)
                };
                CGImageDestinationAddImage(destination, cgImage, (__bridge CFDictionaryRef)options);
            } else {
                CGImageDestinationAddImage(destination, cgImage, NULL);
            }
            CGImageDestinationFinalize(destination);
            CFRelease(destination);
        }
        CGImageRelease(cgImage);
        
        if (imageData.length == 0) {
            printError(@"Failed to encode image");
            return 1;
        }
        
        // Output result
        if (outputPath) {
            // Save to file
            NSString *path = @(outputPath);
            if ([imageData writeToFile:path atomically:YES]) {
                printSuccess(@{
                    @"action": @"capture",
                    @"file": path,
                    @"width": @(surfaceWidth),
                    @"height": @(surfaceHeight),
                    @"size": @(imageData.length)
                });
                return 0;
            } else {
                printError(@"Failed to write file");
                return 1;
            }
        } else {
            // Output base64 to stdout
            NSString *base64 = [imageData base64EncodedStringWithOptions:0];
            printSuccess(@{
                @"action": @"capture",
                @"width": @(surfaceWidth),
                @"height": @(surfaceHeight),
                @"format": @(format ?: "jpg"),
                @"size": @(imageData.length),
                @"base64": base64
            });
            return 0;
        }
    }
}

#pragma mark - OCR / Text Recognition

// Helper: Capture screen and return CGImage
static CGImageRef captureScreenImage(size_t *outWidth, size_t *outHeight) {
    // Use ScreenCapturer's shared render properties
    NSDictionary *renderProps = [ScreenCapturer sharedRenderProperties];
    
    // Create IOSurface
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)renderProps);
    if (!surface) {
        return NULL;
    }
    
    // Render display to surface
    CARenderServerRenderDisplay(0, CFSTR("LCD"), surface, 0, 0);
    
    // Lock surface for reading
    IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
    
    size_t surfaceWidth = IOSurfaceGetWidth(surface);
    size_t surfaceHeight = IOSurfaceGetHeight(surface);
    size_t bytesPerRow = IOSurfaceGetBytesPerRow(surface);
    void *baseAddress = IOSurfaceGetBaseAddress(surface);
    
    if (!baseAddress || surfaceWidth == 0 || surfaceHeight == 0) {
        IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
        CFRelease(surface);
        return NULL;
    }
    
    // Create CGImage from surface (ARGB format from ScreenCapturer)
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(
        baseAddress, surfaceWidth, surfaceHeight, 8, bytesPerRow, colorSpace,
        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little
    );
    CGImageRef cgImage = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    CGColorSpaceRelease(colorSpace);
    
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
    CFRelease(surface);
    
    if (outWidth) *outWidth = surfaceWidth;
    if (outHeight) *outHeight = surfaceHeight;
    
    return cgImage;
}

// Perform OCR on image and return all recognized text with positions
static NSArray<NSDictionary *> *performOCR(CGImageRef image, size_t imageWidth, size_t imageHeight, NSArray<NSString *> *languages) {
    if (!image) return @[];
    
    NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
    
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    
    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] initWithCompletionHandler:^(VNRequest *request, NSError *error) {
        if (error) {
            dispatch_semaphore_signal(semaphore);
            return;
        }
        
        for (VNRecognizedTextObservation *observation in request.results) {
            VNRecognizedText *topCandidate = [[observation topCandidates:1] firstObject];
            if (!topCandidate) continue;
            
            NSString *text = topCandidate.string;
            CGFloat confidence = topCandidate.confidence;
            
            // Convert normalized bounding box to screen coordinates
            // Vision uses bottom-left origin, we need top-left
            CGRect boundingBox = observation.boundingBox;
            CGFloat x = boundingBox.origin.x * imageWidth;
            CGFloat y = (1.0 - boundingBox.origin.y - boundingBox.size.height) * imageHeight;
            CGFloat width = boundingBox.size.width * imageWidth;
            CGFloat height = boundingBox.size.height * imageHeight;
            
            CGFloat centerX = x + width / 2.0;
            CGFloat centerY = y + height / 2.0;
            
            [results addObject:@{
                @"text": text,
                @"confidence": @(confidence),
                @"bounds": @{
                    @"x": @(x),
                    @"y": @(y),
                    @"width": @(width),
                    @"height": @(height)
                },
                @"center": @{
                    @"x": @(centerX),
                    @"y": @(centerY)
                }
            }];
        }
        
        dispatch_semaphore_signal(semaphore);
    }];
    
    // Configure recognition
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.usesLanguageCorrection = YES;
    
    // Set languages if specified
    if (languages.count > 0) {
        request.recognitionLanguages = languages;
    }
    
    // Perform recognition
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    NSError *error = nil;
    [handler performRequests:@[request] error:&error];
    
    // Wait for completion
    dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
    
    return results;
}

// Find text matching query in OCR results
static NSArray<NSDictionary *> *findMatchingText(NSArray<NSDictionary *> *ocrResults, NSString *query, BOOL exact, BOOL caseSensitive) {
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    
    NSString *searchQuery = caseSensitive ? query : [query lowercaseString];
    
    for (NSDictionary *result in ocrResults) {
        NSString *text = result[@"text"];
        NSString *searchText = caseSensitive ? text : [text lowercaseString];
        
        BOOL matched = NO;
        if (exact) {
            matched = [searchText isEqualToString:searchQuery];
        } else {
            matched = [searchText containsString:searchQuery];
        }
        
        if (matched) {
            [matches addObject:result];
        }
    }
    
    return matches;
}

// OCR command - dump all text on screen
static int runOCR(NSArray<NSString *> *languages) {
    @autoreleasepool {
        size_t imageWidth = 0, imageHeight = 0;
        CGImageRef image = captureScreenImage(&imageWidth, &imageHeight);
        
        if (!image) {
            printError(@"Failed to capture screen");
            return 1;
        }
        
        NSArray<NSDictionary *> *results = performOCR(image, imageWidth, imageHeight, languages);
        CGImageRelease(image);
        
        printSuccess(@{
            @"action": @"ocr",
            @"width": @(imageWidth),
            @"height": @(imageHeight),
            @"count": @(results.count),
            @"texts": results
        });
        
        return 0;
    }
}

// Find text command - search for specific text on screen
static int runFindText(NSString *query, BOOL exact, BOOL caseSensitive, NSArray<NSString *> *languages) {
    @autoreleasepool {
        if (!query || query.length == 0) {
            printError(@"Query text is required");
            return 1;
        }
        
        size_t imageWidth = 0, imageHeight = 0;
        CGImageRef image = captureScreenImage(&imageWidth, &imageHeight);
        
        if (!image) {
            printError(@"Failed to capture screen");
            return 1;
        }
        
        NSArray<NSDictionary *> *ocrResults = performOCR(image, imageWidth, imageHeight, languages);
        CGImageRelease(image);
        
        NSArray<NSDictionary *> *matches = findMatchingText(ocrResults, query, exact, caseSensitive);
        
        printSuccess(@{
            @"action": @"find-text",
            @"query": query,
            @"exact": @(exact),
            @"caseSensitive": @(caseSensitive),
            @"found": @(matches.count > 0),
            @"count": @(matches.count),
            @"matches": matches
        });
        
        return 0;
    }
}

// Tap on text command - find text and tap on it
static int runTapText(NSString *query, BOOL exact, BOOL caseSensitive, NSArray<NSString *> *languages, NSInteger index) {
    @autoreleasepool {
        if (!query || query.length == 0) {
            printError(@"Query text is required");
            return 1;
        }
        
        size_t imageWidth = 0, imageHeight = 0;
        CGImageRef image = captureScreenImage(&imageWidth, &imageHeight);
        
        if (!image) {
            printError(@"Failed to capture screen");
            return 1;
        }
        
        NSArray<NSDictionary *> *ocrResults = performOCR(image, imageWidth, imageHeight, languages);
        CGImageRelease(image);
        
        NSArray<NSDictionary *> *matches = findMatchingText(ocrResults, query, exact, caseSensitive);
        
        if (matches.count == 0) {
            printError([NSString stringWithFormat:@"Text not found: %@", query]);
            return 1;
        }
        
        // Select which match to tap (default: first one)
        NSInteger tapIndex = index;
        if (tapIndex < 0) tapIndex = 0;
        if (tapIndex >= (NSInteger)matches.count) tapIndex = matches.count - 1;
        
        NSDictionary *match = matches[tapIndex];
        NSDictionary *center = match[@"center"];
        CGFloat x = [center[@"x"] doubleValue];
        CGFloat y = [center[@"y"] doubleValue];
        
        // Perform tap
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator tap:CGPointMake(x, y)];
        
        printSuccess(@{
            @"action": @"tap-text",
            @"query": query,
            @"tapped": match[@"text"],
            @"index": @(tapIndex),
            @"totalMatches": @(matches.count),
            @"x": @(x),
            @"y": @(y),
            @"confidence": match[@"confidence"]
        });
        
        return 0;
    }
}

// Wait for text to appear on screen
static int runWaitText(NSString *query, BOOL exact, BOOL caseSensitive, NSArray<NSString *> *languages, NSTimeInterval timeout, NSTimeInterval interval) {
    @autoreleasepool {
        if (!query || query.length == 0) {
            printError(@"Query text is required");
            return 1;
        }
        
        NSDate *startTime = [NSDate date];
        NSInteger attempts = 0;
        
        while (YES) {
            attempts++;
            
            size_t imageWidth = 0, imageHeight = 0;
            CGImageRef image = captureScreenImage(&imageWidth, &imageHeight);
            
            if (image) {
                NSArray<NSDictionary *> *ocrResults = performOCR(image, imageWidth, imageHeight, languages);
                CGImageRelease(image);
                
                NSArray<NSDictionary *> *matches = findMatchingText(ocrResults, query, exact, caseSensitive);
                
                if (matches.count > 0) {
                    printSuccess(@{
                        @"action": @"wait-text",
                        @"query": query,
                        @"found": @YES,
                        @"attempts": @(attempts),
                        @"elapsed": @([[NSDate date] timeIntervalSinceDate:startTime]),
                        @"matches": matches
                    });
                    return 0;
                }
            }
            
            // Check timeout
            NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:startTime];
            if (elapsed >= timeout) {
                printSuccess(@{
                    @"action": @"wait-text",
                    @"query": query,
                    @"found": @NO,
                    @"attempts": @(attempts),
                    @"elapsed": @(elapsed),
                    @"timeout": @YES
                });
                return 1;
            }
            
            // Wait before next attempt
            usleep((useconds_t)(interval * 1000000));
        }
    }
}

#pragma mark - Image Matching

// Helper: Decode base64 string to CGImage
static CGImageRef createImageFromBase64(NSString *base64String) {
    if (!base64String || base64String.length == 0) return NULL;
    
    NSData *imageData = [[NSData alloc] initWithBase64EncodedString:base64String options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!imageData) return NULL;
    
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)imageData, NULL);
    if (!source) return NULL;
    
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    
    return image;
}

// Helper: Load CGImage from file
static CGImageRef createImageFromFile(NSString *filePath) {
    if (!filePath || filePath.length == 0) return NULL;
    
    NSURL *fileURL = [NSURL fileURLWithPath:filePath];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)fileURL, NULL);
    if (!source) return NULL;
    
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    
    return image;
}

// Helper: Get pixel data from CGImage
static uint8_t *getPixelData(CGImageRef image, size_t *outWidth, size_t *outHeight, size_t *outBytesPerRow) {
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    size_t bytesPerRow = width * 4;
    
    uint8_t *pixelData = (uint8_t *)calloc(height * bytesPerRow, 1);
    if (!pixelData) return NULL;
    
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(
        pixelData, width, height, 8, bytesPerRow, colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    
    if (context) {
        CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
        CGContextRelease(context);
    }
    CGColorSpaceRelease(colorSpace);
    
    if (outWidth) *outWidth = width;
    if (outHeight) *outHeight = height;
    if (outBytesPerRow) *outBytesPerRow = bytesPerRow;
    
    return pixelData;
}

// Template matching using normalized cross-correlation (sliding window)
// Optimized with multi-scale search and early termination
static NSArray<NSDictionary *> *findTemplateMatches(
    uint8_t *screenPixels, size_t screenWidth, size_t screenHeight, size_t screenBytesPerRow,
    uint8_t *templatePixels, size_t templateWidth, size_t templateHeight, size_t templateBytesPerRow,
    CGFloat threshold, BOOL findAll, BOOL grayscale
) {
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    
    if (templateWidth > screenWidth || templateHeight > screenHeight) {
        return matches;
    }
    
    // Pre-calculate template grayscale values and statistics
    size_t templatePixelCount = templateWidth * templateHeight;
    double *templateGray = (double *)malloc(templatePixelCount * sizeof(double));
    if (!templateGray) return matches;
    
    double templateMean = 0;
    double templateSum = 0;
    
    for (size_t ty = 0; ty < templateHeight; ty++) {
        for (size_t tx = 0; tx < templateWidth; tx++) {
            size_t tIdx = ty * templateBytesPerRow + tx * 4;
            double value;
            if (grayscale) {
                value = 0.299 * templatePixels[tIdx] + 0.587 * templatePixels[tIdx + 1] + 0.114 * templatePixels[tIdx + 2];
            } else {
                value = (templatePixels[tIdx] + templatePixels[tIdx + 1] + templatePixels[tIdx + 2]) / 3.0;
            }
            templateGray[ty * templateWidth + tx] = value;
            templateSum += value;
        }
    }
    templateMean = templateSum / templatePixelCount;
    
    // Calculate template std
    double templateVariance = 0;
    for (size_t i = 0; i < templatePixelCount; i++) {
        double diff = templateGray[i] - templateMean;
        templateVariance += diff * diff;
    }
    double templateStd = sqrt(templateVariance / templatePixelCount);
    if (templateStd < 0.001) templateStd = 1.0;
    
    // Adaptive step size based on template size
    // Larger templates can use larger steps for initial coarse search
    size_t coarseStep = MAX(1, MIN(templateWidth, templateHeight) / 4);
    size_t fineStep = 1;
    
    CGFloat bestScore = 0;
    NSInteger bestX = -1, bestY = -1;
    
    // Function to calculate NCC score at a position
    auto calculateNCC = [&](size_t sx, size_t sy) -> double {
        double regionSum = 0;
        
        // Quick sum calculation
        for (size_t ty = 0; ty < templateHeight; ty++) {
            for (size_t tx = 0; tx < templateWidth; tx++) {
                size_t sIdx = (sy + ty) * screenBytesPerRow + (sx + tx) * 4;
                double value;
                if (grayscale) {
                    value = 0.299 * screenPixels[sIdx] + 0.587 * screenPixels[sIdx + 1] + 0.114 * screenPixels[sIdx + 2];
                } else {
                    value = (screenPixels[sIdx] + screenPixels[sIdx + 1] + screenPixels[sIdx + 2]) / 3.0;
                }
                regionSum += value;
            }
        }
        double regionMean = regionSum / templatePixelCount;
        
        // Calculate NCC
        double ncc = 0;
        double regionVariance = 0;
        
        for (size_t ty = 0; ty < templateHeight; ty++) {
            for (size_t tx = 0; tx < templateWidth; tx++) {
                size_t sIdx = (sy + ty) * screenBytesPerRow + (sx + tx) * 4;
                double sValue;
                if (grayscale) {
                    sValue = 0.299 * screenPixels[sIdx] + 0.587 * screenPixels[sIdx + 1] + 0.114 * screenPixels[sIdx + 2];
                } else {
                    sValue = (screenPixels[sIdx] + screenPixels[sIdx + 1] + screenPixels[sIdx + 2]) / 3.0;
                }
                
                double tValue = templateGray[ty * templateWidth + tx];
                ncc += (tValue - templateMean) * (sValue - regionMean);
                regionVariance += (sValue - regionMean) * (sValue - regionMean);
            }
        }
        
        double regionStd = sqrt(regionVariance / templatePixelCount);
        if (regionStd < 0.001) regionStd = 1.0;
        
        return ncc / (templatePixelCount * templateStd * regionStd);
    };
    
    // Coarse search first
    NSMutableArray<NSValue *> *candidates = [NSMutableArray array];
    CGFloat coarseThreshold = threshold * 0.7; // Lower threshold for coarse search
    
    for (size_t sy = 0; sy <= screenHeight - templateHeight; sy += coarseStep) {
        for (size_t sx = 0; sx <= screenWidth - templateWidth; sx += coarseStep) {
            double score = calculateNCC(sx, sy);
            
            if (score >= coarseThreshold) {
                [candidates addObject:[NSValue valueWithCGPoint:CGPointMake(sx, sy)]];
            }
        }
    }
    
    // Fine search around candidates
    for (NSValue *candidateValue in candidates) {
        CGPoint candidate = [candidateValue CGPointValue];
        size_t startX = (candidate.x >= coarseStep) ? (size_t)(candidate.x - coarseStep) : 0;
        size_t startY = (candidate.y >= coarseStep) ? (size_t)(candidate.y - coarseStep) : 0;
        size_t endX = MIN((size_t)(candidate.x + coarseStep), screenWidth - templateWidth);
        size_t endY = MIN((size_t)(candidate.y + coarseStep), screenHeight - templateHeight);
        
        for (size_t sy = startY; sy <= endY; sy += fineStep) {
            for (size_t sx = startX; sx <= endX; sx += fineStep) {
                double score = calculateNCC(sx, sy);
                
                if (score >= threshold) {
                    if (findAll) {
                        // Check overlap with existing matches
                        BOOL overlaps = NO;
                        for (NSDictionary *existing in matches) {
                            NSDictionary *existingBounds = existing[@"bounds"];
                            CGFloat ex = [existingBounds[@"x"] floatValue];
                            CGFloat ey = [existingBounds[@"y"] floatValue];
                            CGFloat ew = [existingBounds[@"width"] floatValue];
                            CGFloat eh = [existingBounds[@"height"] floatValue];
                            
                            CGFloat overlapX = MAX(0, MIN(sx + templateWidth, ex + ew) - MAX((CGFloat)sx, ex));
                            CGFloat overlapY = MAX(0, MIN(sy + templateHeight, ey + eh) - MAX((CGFloat)sy, ey));
                            CGFloat overlapArea = overlapX * overlapY;
                            CGFloat templateArea = templateWidth * templateHeight;
                            
                            if (overlapArea > templateArea * 0.5) {
                                overlaps = YES;
                                if (score > [existing[@"similarity"] doubleValue]) {
                                    [matches removeObject:existing];
                                    overlaps = NO;
                                }
                                break;
                            }
                        }
                        
                        if (!overlaps) {
                            [matches addObject:@{
                                @"similarity": @(score),
                                @"bounds": @{
                                    @"x": @(sx),
                                    @"y": @(sy),
                                    @"width": @(templateWidth),
                                    @"height": @(templateHeight)
                                },
                                @"center": @{
                                    @"x": @(sx + templateWidth / 2.0),
                                    @"y": @(sy + templateHeight / 2.0)
                                }
                            }];
                        }
                    } else {
                        if (score > bestScore) {
                            bestScore = score;
                            bestX = sx;
                            bestY = sy;
                        }
                    }
                }
            }
        }
    }
    
    free(templateGray);
    
    // If not finding all, return just the best match
    if (!findAll && bestX >= 0 && bestY >= 0) {
        [matches addObject:@{
            @"similarity": @(bestScore),
            @"bounds": @{
                @"x": @(bestX),
                @"y": @(bestY),
                @"width": @(templateWidth),
                @"height": @(templateHeight)
            },
            @"center": @{
                @"x": @(bestX + templateWidth / 2.0),
                @"y": @(bestY + templateHeight / 2.0)
            }
        }];
    }
    
    // Sort by similarity (highest first)
    return [matches sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"similarity"] compare:a[@"similarity"]];
    }];
}

// Find image on screen
static int runFindImage(NSString *base64, NSString *filePath, CGFloat threshold, BOOL findAll, BOOL grayscale) {
    @autoreleasepool {
        // Load template image
        CGImageRef templateImage = NULL;
        if (base64 && base64.length > 0) {
            templateImage = createImageFromBase64(base64);
        } else if (filePath && filePath.length > 0) {
            templateImage = createImageFromFile(filePath);
        }
        
        if (!templateImage) {
            printError(@"Failed to load template image");
            return 1;
        }
        
        // Get template pixel data
        size_t templateWidth = 0, templateHeight = 0, templateBytesPerRow = 0;
        uint8_t *templatePixels = getPixelData(templateImage, &templateWidth, &templateHeight, &templateBytesPerRow);
        CGImageRelease(templateImage);
        
        if (!templatePixels) {
            printError(@"Failed to get template pixel data");
            return 1;
        }
        
        // Capture screen
        size_t screenWidth = 0, screenHeight = 0;
        CGImageRef screenImage = captureScreenImage(&screenWidth, &screenHeight);
        
        if (!screenImage) {
            free(templatePixels);
            printError(@"Failed to capture screen");
            return 1;
        }
        
        // Get screen pixel data
        size_t screenBytesPerRow = 0;
        uint8_t *screenPixels = getPixelData(screenImage, &screenWidth, &screenHeight, &screenBytesPerRow);
        CGImageRelease(screenImage);
        
        if (!screenPixels) {
            free(templatePixels);
            printError(@"Failed to get screen pixel data");
            return 1;
        }
        
        // Find matches
        NSArray<NSDictionary *> *matches = findTemplateMatches(
            screenPixels, screenWidth, screenHeight, screenBytesPerRow,
            templatePixels, templateWidth, templateHeight, templateBytesPerRow,
            threshold, findAll, grayscale
        );
        
        free(templatePixels);
        free(screenPixels);
        
        printSuccess(@{
            @"action": @"find-image",
            @"found": @(matches.count > 0),
            @"count": @(matches.count),
            @"matches": matches,
            @"template": @{
                @"width": @(templateWidth),
                @"height": @(templateHeight)
            },
            @"screen": @{
                @"width": @(screenWidth),
                @"height": @(screenHeight)
            },
            @"threshold": @(threshold),
            @"grayscale": @(grayscale)
        });
        
        return 0;
    }
}

// Tap on image
static int runTapImage(NSString *base64, NSString *filePath, CGFloat threshold, BOOL grayscale, NSInteger index) {
    @autoreleasepool {
        // Load template image
        CGImageRef templateImage = NULL;
        if (base64 && base64.length > 0) {
            templateImage = createImageFromBase64(base64);
        } else if (filePath && filePath.length > 0) {
            templateImage = createImageFromFile(filePath);
        }
        
        if (!templateImage) {
            printError(@"Failed to load template image");
            return 1;
        }
        
        // Get template pixel data
        size_t templateWidth = 0, templateHeight = 0, templateBytesPerRow = 0;
        uint8_t *templatePixels = getPixelData(templateImage, &templateWidth, &templateHeight, &templateBytesPerRow);
        CGImageRelease(templateImage);
        
        if (!templatePixels) {
            printError(@"Failed to get template pixel data");
            return 1;
        }
        
        // Capture screen
        size_t screenWidth = 0, screenHeight = 0;
        CGImageRef screenImage = captureScreenImage(&screenWidth, &screenHeight);
        
        if (!screenImage) {
            free(templatePixels);
            printError(@"Failed to capture screen");
            return 1;
        }
        
        // Get screen pixel data
        size_t screenBytesPerRow = 0;
        uint8_t *screenPixels = getPixelData(screenImage, &screenWidth, &screenHeight, &screenBytesPerRow);
        CGImageRelease(screenImage);
        
        if (!screenPixels) {
            free(templatePixels);
            printError(@"Failed to get screen pixel data");
            return 1;
        }
        
        // Find matches (find all to support index selection)
        NSArray<NSDictionary *> *matches = findTemplateMatches(
            screenPixels, screenWidth, screenHeight, screenBytesPerRow,
            templatePixels, templateWidth, templateHeight, templateBytesPerRow,
            threshold, YES, grayscale
        );
        
        free(templatePixels);
        free(screenPixels);
        
        if (matches.count == 0) {
            printError(@"Image not found on screen");
            return 1;
        }
        
        // Select which match to tap
        NSInteger tapIndex = index;
        if (tapIndex < 0) tapIndex = 0;
        if (tapIndex >= (NSInteger)matches.count) tapIndex = matches.count - 1;
        
        NSDictionary *match = matches[tapIndex];
        NSDictionary *center = match[@"center"];
        CGFloat x = [center[@"x"] doubleValue];
        CGFloat y = [center[@"y"] doubleValue];
        
        // Perform tap
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator tap:CGPointMake(x, y)];
        
        printSuccess(@{
            @"action": @"tap-image",
            @"index": @(tapIndex),
            @"totalMatches": @(matches.count),
            @"x": @(x),
            @"y": @(y),
            @"similarity": match[@"similarity"],
            @"bounds": match[@"bounds"]
        });
        
        return 0;
    }
}

// Wait for image to appear
static int runWaitImage(NSString *base64, NSString *filePath, CGFloat threshold, BOOL grayscale, NSTimeInterval timeout, NSTimeInterval interval) {
    @autoreleasepool {
        // Load template image
        CGImageRef templateImage = NULL;
        if (base64 && base64.length > 0) {
            templateImage = createImageFromBase64(base64);
        } else if (filePath && filePath.length > 0) {
            templateImage = createImageFromFile(filePath);
        }
        
        if (!templateImage) {
            printError(@"Failed to load template image");
            return 1;
        }
        
        // Get template pixel data
        size_t templateWidth = 0, templateHeight = 0, templateBytesPerRow = 0;
        uint8_t *templatePixels = getPixelData(templateImage, &templateWidth, &templateHeight, &templateBytesPerRow);
        CGImageRelease(templateImage);
        
        if (!templatePixels) {
            printError(@"Failed to get template pixel data");
            return 1;
        }
        
        NSDate *startTime = [NSDate date];
        NSInteger attempts = 0;
        
        while (YES) {
            attempts++;
            
            // Capture screen
            size_t screenWidth = 0, screenHeight = 0;
            CGImageRef screenImage = captureScreenImage(&screenWidth, &screenHeight);
            
            if (screenImage) {
                // Get screen pixel data
                size_t screenBytesPerRow = 0;
                uint8_t *screenPixels = getPixelData(screenImage, &screenWidth, &screenHeight, &screenBytesPerRow);
                CGImageRelease(screenImage);
                
                if (screenPixels) {
                    // Find matches
                    NSArray<NSDictionary *> *matches = findTemplateMatches(
                        screenPixels, screenWidth, screenHeight, screenBytesPerRow,
                        templatePixels, templateWidth, templateHeight, templateBytesPerRow,
                        threshold, NO, grayscale
                    );
                    
                    free(screenPixels);
                    
                    if (matches.count > 0) {
                        free(templatePixels);
                        printSuccess(@{
                            @"action": @"wait-image",
                            @"found": @YES,
                            @"attempts": @(attempts),
                            @"elapsed": @([[NSDate date] timeIntervalSinceDate:startTime]),
                            @"match": matches.firstObject
                        });
                        return 0;
                    }
                }
            }
            
            // Check timeout
            NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:startTime];
            if (elapsed >= timeout) {
                free(templatePixels);
                printSuccess(@{
                    @"action": @"wait-image",
                    @"found": @NO,
                    @"attempts": @(attempts),
                    @"elapsed": @(elapsed),
                    @"timeout": @YES
                });
                return 1;
            }
            
            // Wait before next attempt
            usleep((useconds_t)(interval * 1000000));
        }
    }
}

#pragma mark - HID Event Commands

static int runTap(CGFloat x, CGFloat y) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator tap:CGPointMake(x, y)];
        printSuccess(@{@"action": @"tap", @"x": @(x), @"y": @(y)});
        return 0;
    }
}

static int runDoubleTap(CGFloat x, CGFloat y) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator doubleTap:CGPointMake(x, y)];
        printSuccess(@{@"action": @"doubleTap", @"x": @(x), @"y": @(y)});
        return 0;
    }
}

static int runLongPress(CGFloat x, CGFloat y, NSTimeInterval duration) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        // Use sendTaps with long delay for long press effect
        // Or use touchDown + sleep + liftUp
        [generator touchDown:CGPointMake(x, y)];
        usleep((useconds_t)(duration * 1000000));
        [generator liftUp:CGPointMake(x, y)];
        printSuccess(@{@"action": @"longPress", @"x": @(x), @"y": @(y), @"duration": @(duration)});
        return 0;
    }
}

static int runSwipe(CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, NSTimeInterval duration) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator dragLinearWithStartPoint:CGPointMake(x1, y1) 
                                   endPoint:CGPointMake(x2, y2) 
                                   duration:duration];
        printSuccess(@{
            @"action": @"swipe",
            @"x1": @(x1), @"y1": @(y1),
            @"x2": @(x2), @"y2": @(y2),
            @"duration": @(duration)
        });
        return 0;
    }
}

static int runDrag(CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, NSTimeInterval duration) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator dragCurveWithStartPoint:CGPointMake(x1, y1)
                                  endPoint:CGPointMake(x2, y2)
                                  duration:duration];
        printSuccess(@{
            @"action": @"drag",
            @"x1": @(x1), @"y1": @(y1),
            @"x2": @(x2), @"y2": @(y2),
            @"duration": @(duration)
        });
        return 0;
    }
}

static int runPinch(CGFloat centerX, CGFloat centerY, CGFloat width, CGFloat height, 
                    CGFloat scale, CGFloat angle, NSTimeInterval duration) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        CGRect bounds = CGRectMake(centerX - width/2, centerY - height/2, width, height);
        [generator pinchLinearInBounds:bounds scale:scale angle:angle duration:duration];
        printSuccess(@{
            @"action": @"pinch",
            @"centerX": @(centerX), @"centerY": @(centerY),
            @"width": @(width), @"height": @(height),
            @"scale": @(scale), @"angle": @(angle),
            @"duration": @(duration)
        });
        return 0;
    }
}

static int runTwoFingerTap(CGFloat x, CGFloat y) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator twoFingerTap:CGPointMake(x, y)];
        printSuccess(@{@"action": @"twoFingerTap", @"x": @(x), @"y": @(y)});
        return 0;
    }
}

static int runThreeFingerTap(CGFloat x, CGFloat y) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator threeFingerTap:CGPointMake(x, y)];
        printSuccess(@{@"action": @"threeFingerTap", @"x": @(x), @"y": @(y)});
        return 0;
    }
}

static int runType(NSString *text) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        for (NSUInteger i = 0; i < text.length; i++) {
            NSString *character = [text substringWithRange:NSMakeRange(i, 1)];
            [generator keyPress:character];
            usleep(30000); // Small delay between characters
        }
        printSuccess(@{@"action": @"type", @"text": text, @"length": @(text.length)});
        return 0;
    }
}

static int runKeyPress(NSString *key) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator keyPress:key];
        printSuccess(@{@"action": @"keyPress", @"key": key});
        return 0;
    }
}

static int runHome(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator menuPress];
        printSuccess(@{@"action": @"home"});
        return 0;
    }
}

static int runHomeDouble(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator menuDoublePress];
        printSuccess(@{@"action": @"homeDouble"});
        return 0;
    }
}

static int runHomeLong(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator menuLongPress];
        printSuccess(@{@"action": @"homeLong"});
        return 0;
    }
}

static int runPower(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator powerPress];
        printSuccess(@{@"action": @"power"});
        return 0;
    }
}

static int runPowerDouble(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator powerDoublePress];
        printSuccess(@{@"action": @"powerDouble"});
        return 0;
    }
}

static int runPowerLong(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator powerLongPress];
        printSuccess(@{@"action": @"powerLong"});
        return 0;
    }
}

static int runSnapshot(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator snapshotPress];
        printSuccess(@{@"action": @"snapshot"});
        return 0;
    }
}

static int runVolumeUp(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator volumeIncrementPress];
        printSuccess(@{@"action": @"volumeUp"});
        return 0;
    }
}

static int runVolumeDown(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator volumeDecrementPress];
        printSuccess(@{@"action": @"volumeDown"});
        return 0;
    }
}

static int runMute(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator mutePress];
        printSuccess(@{@"action": @"mute"});
        return 0;
    }
}

static int runLock(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator hardwareLock];
        printSuccess(@{@"action": @"lock"});
        return 0;
    }
}

static int runUnlock(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator hardwareUnlock];
        printSuccess(@{@"action": @"unlock"});
        return 0;
    }
}

static int runShake(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator shakeIt];
        printSuccess(@{@"action": @"shake"});
        return 0;
    }
}

static int runSpotlight(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator toggleSpotlight];
        printSuccess(@{@"action": @"spotlight"});
        return 0;
    }
}

static int runKeyboard(void) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        [generator toggleOnScreenKeyboard];
        printSuccess(@{@"action": @"keyboard"});
        return 0;
    }
}

#pragma mark - App Switcher / Kill App

// Open App Switcher
static int runAppSwitcher(BOOL forceGesture, BOOL forceHomeButton) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        CGSize screenSize = getScreenSizeInPoints();
        
        BOOL useGesture = forceGesture || (!forceHomeButton && isGestureNavigationDevice());
        
        if (useGesture) {
            // iPhone X+ : Swipe up from bottom edge and pause in middle
            // Use slow drag to simulate swipe-up-and-hold gesture
            CGFloat startX = screenSize.width / 2;
            CGFloat startY = screenSize.height - 5;  // Near bottom edge
            CGFloat endY = screenSize.height * 0.4;   // Pause around middle
            
            // Slow swipe up (0.4s) to trigger app switcher
            // The slow duration allows the system to recognize app switcher gesture
            [generator dragLinearWithStartPoint:CGPointMake(startX, startY)
                                       endPoint:CGPointMake(startX, endY)
                                       duration:0.4];
            
            // Brief pause to let app switcher appear
            usleep(200000);  // 200ms
            
            printSuccess(@{
                @"action": @"appSwitcher",
                @"method": @"gesture",
                @"device": @"gestureNavigation"
            });
        } else {
            // iPhone 8 and earlier: Double press home button
            [generator menuDoublePress];
            
            printSuccess(@{
                @"action": @"appSwitcher",
                @"method": @"homeDouble",
                @"device": @"homeButton"
            });
        }
        
        return 0;
    }
}

// Kill foreground app (swipe up to dismiss from app switcher)
static int runKillApp(BOOL forceGesture, BOOL forceHomeButton, BOOL goHome, NSInteger count, NSTimeInterval delay) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        CGSize screenSize = getScreenSizeInPoints();
        
        BOOL useGesture = forceGesture || (!forceHomeButton && isGestureNavigationDevice());
        
        // Step 1: Open App Switcher
        if (useGesture) {
            CGFloat startX = screenSize.width / 2;
            CGFloat startY = screenSize.height - 5;
            CGFloat endY = screenSize.height * 0.4;
            
            // Slow swipe up to trigger app switcher
            [generator dragLinearWithStartPoint:CGPointMake(startX, startY)
                                       endPoint:CGPointMake(startX, endY)
                                       duration:0.4];
        } else {
            [generator menuDoublePress];
        }
        
        // Step 2: Wait for app switcher to appear
        usleep(600000);  // 600ms
        
        // Step 3: Swipe up to kill app(s)
        NSInteger killedCount = 0;
        for (NSInteger i = 0; i < count; i++) {
            // Swipe from center of screen upward to kill app card
            CGFloat swipeStartX = screenSize.width / 2;
            CGFloat swipeStartY = screenSize.height * 0.5;   // Middle of screen
            CGFloat swipeEndY = screenSize.height * 0.05;     // Near top
            
            [generator dragLinearWithStartPoint:CGPointMake(swipeStartX, swipeStartY)
                                       endPoint:CGPointMake(swipeStartX, swipeEndY)
                                       duration:0.25];
            killedCount++;
            
            if (i < count - 1) {
                // Wait between kills
                usleep((useconds_t)(delay * 1000000));
            }
        }
        
        // Step 4: Go back to home screen if requested
        if (goHome) {
            usleep(300000);  // 300ms wait
            if (useGesture) {
                // Swipe up from bottom to go home
                CGFloat startX = screenSize.width / 2;
                CGFloat startY = screenSize.height - 5;
                CGFloat endY = screenSize.height * 0.6;
                
                [generator dragLinearWithStartPoint:CGPointMake(startX, startY)
                                           endPoint:CGPointMake(startX, endY)
                                           duration:0.2];
            } else {
                [generator menuPress];
            }
        }
        
        printSuccess(@{
            @"action": @"killApp",
            @"appsKilled": @(killedCount),
            @"method": useGesture ? @"gesture" : @"homeDouble",
            @"wentHome": @(goHome)
        });
        
        return 0;
    }
}

// Kill all visible apps in app switcher
static int runKillAllApps(BOOL forceGesture, BOOL forceHomeButton, NSInteger maxApps, NSTimeInterval delay) {
    @autoreleasepool {
        STHIDEventGenerator *generator = [STHIDEventGenerator sharedGenerator];
        CGSize screenSize = getScreenSizeInPoints();
        
        BOOL useGesture = forceGesture || (!forceHomeButton && isGestureNavigationDevice());
        
        // Step 1: Open App Switcher
        if (useGesture) {
            CGFloat startX = screenSize.width / 2;
            CGFloat startY = screenSize.height - 5;
            CGFloat endY = screenSize.height * 0.4;
            
            // Slow swipe up to trigger app switcher
            [generator dragLinearWithStartPoint:CGPointMake(startX, startY)
                                       endPoint:CGPointMake(startX, endY)
                                       duration:0.4];
        } else {
            [generator menuDoublePress];
        }
        
        // Step 2: Wait for app switcher to appear
        usleep(700000);  // 700ms
        
        // Step 3: Kill apps by swiping up repeatedly
        NSInteger killedCount = 0;
        for (NSInteger i = 0; i < maxApps; i++) {
            CGFloat swipeStartX = screenSize.width / 2;
            CGFloat swipeStartY = screenSize.height * 0.5;
            CGFloat swipeEndY = screenSize.height * 0.05;
            
            [generator dragLinearWithStartPoint:CGPointMake(swipeStartX, swipeStartY)
                                       endPoint:CGPointMake(swipeStartX, swipeEndY)
                                       duration:0.25];
            killedCount++;
            
            // Wait between kills
            usleep((useconds_t)(delay * 1000000));
        }
        
        // Step 4: Go home
        usleep(300000);
        if (useGesture) {
            CGFloat startX = screenSize.width / 2;
            CGFloat startY = screenSize.height - 5;
            CGFloat endY = screenSize.height * 0.6;
            
            [generator dragLinearWithStartPoint:CGPointMake(startX, startY)
                                       endPoint:CGPointMake(startX, endY)
                                       duration:0.2];
        } else {
            [generator menuPress];
        }
        
        printSuccess(@{
            @"action": @"killAllApps",
            @"appsKilled": @(killedCount),
            @"method": useGesture ? @"gesture" : @"homeDouble"
        });
        
        return 0;
    }
}

#pragma mark - Terminate Apps (Private API)

// List running apps - use FBSSystemService to check which apps have PIDs
static int runListApps(void) {
    @autoreleasepool {
        // Get all installed apps from LSApplicationWorkspace
        LSApplicationWorkspace *workspace = [LSApplicationWorkspace defaultWorkspace];
        NSArray<LSApplicationProxy *> *allApps = [workspace allInstalledApplications];
        
        if (!allApps || allApps.count == 0) {
            printSuccess(@{
                @"action": @"listApps",
                @"apps": @[],
                @"count": @0,
                @"frontmost": [NSNull null]
            });
            return 0;
        }
        
        FBSSystemService *service = [FBSSystemService sharedService];
        
        // Build result array with running apps only (apps that have PIDs)
        NSMutableArray *result = [NSMutableArray array];
        NSString *frontmostApp = nil;
        pid_t maxPid = 0;
        
        for (LSApplicationProxy *proxy in allApps) {
            if (!proxy.applicationIdentifier) continue;
            
            // Skip system apps that aren't user apps
            NSString *bundleID = proxy.applicationIdentifier;
            
            // Check if app is running by getting its PID
            pid_t pid = 0;
            if (service) {
                pid = [service pidForApplication:bundleID];
            }
            
            if (pid > 0) {
                // App is running
                NSMutableDictionary *appInfo = [NSMutableDictionary dictionary];
                appInfo[@"bundleId"] = bundleID;
                appInfo[@"name"] = proxy.localizedName ?: bundleID;
                NSString *bundleVersion = [proxy valueForKey:@"bundleVersion"];
                appInfo[@"version"] = bundleVersion ?: @"";
                appInfo[@"pid"] = @(pid);
                appInfo[@"isFrontmost"] = @NO;
                
                // Track highest PID as likely frontmost (most recently launched)
                if (pid > maxPid) {
                    maxPid = pid;
                    frontmostApp = bundleID;
                }
                
                [result addObject:appInfo];
            }
        }
        
        // Mark frontmost app
        for (NSMutableDictionary *appInfo in result) {
            if ([appInfo[@"bundleId"] isEqualToString:frontmostApp]) {
                appInfo[@"isFrontmost"] = @YES;
            }
        }
        
        // Sort by PID descending (most recent first)
        [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [b[@"pid"] compare:a[@"pid"]];
        }];
        
        printSuccess(@{
            @"action": @"listApps",
            @"apps": result,
            @"count": @(result.count),
            @"frontmost": frontmostApp ?: [NSNull null]
        });
        
        return 0;
    }
}

// Terminate a specific app by bundle ID
static int runTerminateApp(NSString *bundleID, NSArray<NSString *> *exceptBundleIDs) {
    @autoreleasepool {
        if (!bundleID || bundleID.length == 0) {
            printError(@"Bundle ID is required");
            return 1;
        }
        
        // Check if this bundle ID is in the except list
        if (exceptBundleIDs && [exceptBundleIDs containsObject:bundleID]) {
            printError([NSString stringWithFormat:@"Bundle ID %@ is in except list", bundleID]);
            return 1;
        }
        
        FBSSystemService *service = [FBSSystemService sharedService];
        if (!service) {
            printError(@"Failed to get FBSSystemService");
            return 1;
        }
        
        // Get PID before terminating
        pid_t pid = [service pidForApplication:bundleID];
        
        // Terminate with reason 1 (normal termination)
        [service terminateApplication:bundleID forReason:1 andReport:NO withDescription:@"Terminated by ShadowFlow"];
        
        // Wait a bit for termination
        usleep(100000);  // 100ms
        
        // Verify termination
        pid_t newPid = [service pidForApplication:bundleID];
        BOOL terminated = (newPid == 0 || newPid != pid);
        
        if (terminated) {
            printSuccess(@{
                @"action": @"terminateApp",
                @"bundleId": bundleID,
                @"previousPid": pid > 0 ? @(pid) : [NSNull null],
                @"terminated": @YES
            });
            return 0;
        } else {
            printError([NSString stringWithFormat:@"Failed to terminate %@", bundleID]);
            return 1;
        }
    }
}

// Terminate all running apps
static int runTerminateAll(NSArray<NSString *> *exceptBundleIDs, BOOL backgroundOnly) {
    @autoreleasepool {
        FBSSystemService *service = [FBSSystemService sharedService];
        if (!service) {
            printError(@"Failed to get FBSSystemService");
            return 1;
        }
        
        // Get all installed apps and find running ones by PID
        LSApplicationWorkspace *workspace = [LSApplicationWorkspace defaultWorkspace];
        NSArray<LSApplicationProxy *> *allApps = [workspace allInstalledApplications];
        
        NSMutableArray<NSString *> *runningApps = [NSMutableArray array];
        NSString *frontmostApp = nil;
        pid_t maxPid = 0;
        
        for (LSApplicationProxy *proxy in allApps) {
            if (!proxy.applicationIdentifier) continue;
            pid_t pid = [service pidForApplication:proxy.applicationIdentifier];
            if (pid > 0) {
                [runningApps addObject:proxy.applicationIdentifier];
                if (pid > maxPid) {
                    maxPid = pid;
                    frontmostApp = proxy.applicationIdentifier;
                }
            }
        }
        
        if (runningApps.count == 0) {
            printSuccess(@{
                @"action": backgroundOnly ? @"terminateBackground" : @"terminateAll",
                @"terminated": @[],
                @"skipped": @[],
                @"count": @0
            });
            return 0;
        }
        
        NSMutableArray *terminated = [NSMutableArray array];
        NSMutableArray *skipped = [NSMutableArray array];
        
        // Default apps to never kill
        NSSet *systemApps = [NSSet setWithArray:@[
            @"com.apple.springboard",
            @"com.apple.backboardd"
        ]];
        
        for (NSString *bundleID in runningApps) {
            // Skip system apps
            if ([systemApps containsObject:bundleID]) {
                [skipped addObject:@{@"bundleId": bundleID, @"reason": @"system"}];
                continue;
            }
            
            // Skip apps in except list
            if (exceptBundleIDs && [exceptBundleIDs containsObject:bundleID]) {
                [skipped addObject:@{@"bundleId": bundleID, @"reason": @"except"}];
                continue;
            }
            
            // If backgroundOnly, skip frontmost app
            if (backgroundOnly && [bundleID isEqualToString:frontmostApp]) {
                [skipped addObject:@{@"bundleId": bundleID, @"reason": @"frontmost"}];
                continue;
            }
            
            // Terminate
            [service terminateApplication:bundleID forReason:1 andReport:NO withDescription:@"Terminated by ShadowFlow"];
            [terminated addObject:bundleID];
            
            // Small delay between terminations
            usleep(50000);  // 50ms
        }
        
        printSuccess(@{
            @"action": backgroundOnly ? @"terminateBackground" : @"terminateAll",
            @"terminated": terminated,
            @"skipped": skipped,
            @"count": @(terminated.count)
        });
        
        return 0;
    }
}

// Get frontmost app - estimate by highest PID among running user apps
static int runGetFrontmostApp(void) {
    @autoreleasepool {
        FBSSystemService *service = [FBSSystemService sharedService];
        if (!service) {
            printError(@"Failed to get FBSSystemService");
            return 1;
        }
        
        // Get all installed apps and find the one with highest PID (likely frontmost)
        LSApplicationWorkspace *workspace = [LSApplicationWorkspace defaultWorkspace];
        NSArray<LSApplicationProxy *> *allApps = [workspace allInstalledApplications];
        
        NSString *frontmostApp = nil;
        NSString *appName = nil;
        NSString *appVersion = nil;
        pid_t maxPid = 0;
        
        for (LSApplicationProxy *proxy in allApps) {
            if (!proxy.applicationIdentifier) continue;
            
            // Skip some system daemon apps
            NSString *bundleID = proxy.applicationIdentifier;
            if ([bundleID hasPrefix:@"com.apple."] && 
                ![bundleID isEqualToString:@"com.apple.mobilesafari"] &&
                ![bundleID isEqualToString:@"com.apple.mobilemail"] &&
                ![bundleID isEqualToString:@"com.apple.mobilenotes"]) {
                // Skip most Apple apps but allow popular ones
                if (![bundleID containsString:@"Settings"] && 
                    ![bundleID containsString:@"Photos"] &&
                    ![bundleID containsString:@"Music"] &&
                    ![bundleID containsString:@"AppStore"]) {
                    continue;
                }
            }
            
            pid_t pid = [service pidForApplication:bundleID];
            if (pid > maxPid) {
                maxPid = pid;
                frontmostApp = bundleID;
                appName = proxy.localizedName ?: bundleID;
                appVersion = [proxy valueForKey:@"bundleVersion"] ?: @"";
            }
        }
        
        if (!frontmostApp) {
            printError(@"No running user app found");
            return 1;
        }
        
        printSuccess(@{
            @"action": @"frontmostApp",
            @"bundleId": frontmostApp,
            @"name": appName ?: frontmostApp,
            @"version": appVersion ?: @"",
            @"pid": @(maxPid)
        });
        
        return 0;
    }
}

// Open/Launch an app
static int runOpenApp(NSString *bundleID) {
    @autoreleasepool {
        if (!bundleID || bundleID.length == 0) {
            printError(@"Bundle ID is required");
            return 1;
        }
        
        LSApplicationWorkspace *workspace = [LSApplicationWorkspace defaultWorkspace];
        [workspace openApplicationWithBundleID:bundleID];
        
        // iOS 15+ headers declare this API as void, so verify launch by pid.
        usleep(500000);  // 500ms
        FBSSystemService *service = [FBSSystemService sharedService];
        BOOL success = [service pidForApplication:bundleID] > 0;
        
        if (success) {
            printSuccess(@{
                @"action": @"openApp",
                @"bundleId": bundleID,
                @"opened": @YES
            });
            return 0;
        } else {
            // Try alternative method
            int result = SBSLaunchApplicationWithIdentifier((__bridge CFStringRef)bundleID, false);
            if (result == 0) {
                usleep(500000);
                printSuccess(@{
                    @"action": @"openApp",
                    @"bundleId": bundleID,
                    @"opened": @YES,
                    @"method": @"SBSLaunch"
                });
                return 0;
            }
            
            printError([NSString stringWithFormat:@"Failed to open app: %@", bundleID]);
            return 1;
        }
    }
}

#pragma mark - Usage

static void printUsage(const char *programName) {
    fprintf(stderr, "TrollVNC CLI Automation Tool\n");
    fprintf(stderr, "Usage: %s <command> [options]\n\n", programName);
    
    fprintf(stderr, "Screen Capture:\n");
    fprintf(stderr, "  capture                     Capture screen, output base64 JSON\n");
    fprintf(stderr, "    --format <jpg|png>        Image format (default: jpg)\n");
    fprintf(stderr, "    --quality <0.0-1.0>       JPEG quality (default: 0.8)\n");
    fprintf(stderr, "    --output <path>           Save to file instead of base64\n\n");
    
    fprintf(stderr, "OCR / Text Recognition:\n");
    fprintf(stderr, "  ocr                         Recognize all text on screen\n");
    fprintf(stderr, "    --lang <code>             Language code (e.g., en-US, vi-VN)\n");
    fprintf(stderr, "  find-text <query>           Find text on screen\n");
    fprintf(stderr, "    --exact                   Match exact string only\n");
    fprintf(stderr, "    --case-sensitive          Case-sensitive matching\n");
    fprintf(stderr, "    --lang <code>             Language code\n");
    fprintf(stderr, "  tap-text <query>            Find and tap on text\n");
    fprintf(stderr, "    --index <n>               Tap nth match (default: 0)\n");
    fprintf(stderr, "    --exact                   Match exact string only\n");
    fprintf(stderr, "    --case-sensitive          Case-sensitive matching\n");
    fprintf(stderr, "    --lang <code>             Language code\n");
    fprintf(stderr, "  wait-text <query>           Wait for text to appear\n");
    fprintf(stderr, "    --timeout <sec>           Max wait time (default: 30)\n");
    fprintf(stderr, "    --interval <sec>          Check interval (default: 1)\n");
    fprintf(stderr, "    --exact                   Match exact string only\n");
    fprintf(stderr, "    --case-sensitive          Case-sensitive matching\n");
    fprintf(stderr, "    --lang <code>             Language code\n\n");
    
    fprintf(stderr, "Image Matching:\n");
    fprintf(stderr, "  find-image                  Find template image on screen\n");
    fprintf(stderr, "    --base64 <string>         Template image as base64\n");
    fprintf(stderr, "    --file <path>             Template image file path\n");
    fprintf(stderr, "    --threshold <0.0-1.0>     Match threshold (default: 0.9)\n");
    fprintf(stderr, "    --all                     Find all matches\n");
    fprintf(stderr, "    --grayscale               Convert to grayscale (faster)\n");
    fprintf(stderr, "  tap-image                   Find and tap on image\n");
    fprintf(stderr, "    --base64 <string>         Template image as base64\n");
    fprintf(stderr, "    --file <path>             Template image file path\n");
    fprintf(stderr, "    --threshold <0.0-1.0>     Match threshold (default: 0.9)\n");
    fprintf(stderr, "    --index <n>               Tap nth match (default: 0)\n");
    fprintf(stderr, "    --grayscale               Convert to grayscale (faster)\n");
    fprintf(stderr, "  wait-image                  Wait for image to appear\n");
    fprintf(stderr, "    --base64 <string>         Template image as base64\n");
    fprintf(stderr, "    --file <path>             Template image file path\n");
    fprintf(stderr, "    --threshold <0.0-1.0>     Match threshold (default: 0.9)\n");
    fprintf(stderr, "    --timeout <sec>           Max wait time (default: 30)\n");
    fprintf(stderr, "    --interval <sec>          Check interval (default: 1)\n");
    fprintf(stderr, "    --grayscale               Convert to grayscale (faster)\n\n");
    
    fprintf(stderr, "Touch Events:\n");
    fprintf(stderr, "  tap <x> <y>                 Single tap at coordinates\n");
    fprintf(stderr, "  doubletap <x> <y>           Double tap at coordinates\n");
    fprintf(stderr, "  longpress <x> <y> [sec]     Long press (default 2.0 seconds)\n");
    fprintf(stderr, "  twofingertap <x> <y>        Two-finger tap\n");
    fprintf(stderr, "  threefingertap <x> <y>      Three-finger tap\n\n");
    
    fprintf(stderr, "Gestures:\n");
    fprintf(stderr, "  swipe <x1> <y1> <x2> <y2> [sec]  Swipe gesture (default 0.3 sec)\n");
    fprintf(stderr, "  drag <x1> <y1> <x2> <y2> [sec]   Drag with curve (default 0.5 sec)\n");
    fprintf(stderr, "  pinch <cx> <cy> <w> <h> <scale> [angle] [sec]\n");
    fprintf(stderr, "                              Pinch gesture (scale < 1 = pinch in)\n\n");
    
    fprintf(stderr, "Keyboard:\n");
    fprintf(stderr, "  type <text>                 Type text string\n");
    fprintf(stderr, "  key <character>             Press single key\n");
    fprintf(stderr, "  keyboard                    Toggle on-screen keyboard\n\n");
    
    fprintf(stderr, "Hardware Buttons:\n");
    fprintf(stderr, "  home                        Home button press\n");
    fprintf(stderr, "  home-double                 Home button double press\n");
    fprintf(stderr, "  home-long                   Home button long press (Siri)\n");
    fprintf(stderr, "  power                       Power button press\n");
    fprintf(stderr, "  power-double                Power button double press\n");
    fprintf(stderr, "  power-long                  Power button long press\n");
    fprintf(stderr, "  snapshot                    Take screenshot (Home+Power)\n");
    fprintf(stderr, "  volume-up                   Volume up button\n");
    fprintf(stderr, "  volume-down                 Volume down button\n");
    fprintf(stderr, "  mute                        Mute switch\n\n");
    
    fprintf(stderr, "Device Control:\n");
    fprintf(stderr, "  lock                        Lock device\n");
    fprintf(stderr, "  unlock                      Unlock device\n");
    fprintf(stderr, "  shake                       Shake gesture\n");
    fprintf(stderr, "  spotlight                   Toggle Spotlight search\n\n");
    
    fprintf(stderr, "App Switcher / Kill Apps:\n");
    fprintf(stderr, "  app-switcher                Open App Switcher\n");
    fprintf(stderr, "    --gesture                 Force gesture navigation (iPhone X+)\n");
    fprintf(stderr, "    --home-button             Force home button (iPhone 8-)\n");
    fprintf(stderr, "  kill-app                    Kill foreground app from switcher\n");
    fprintf(stderr, "    --gesture                 Force gesture navigation\n");
    fprintf(stderr, "    --home-button             Force home button navigation\n");
    fprintf(stderr, "    --no-go-home              Stay in app switcher after kill\n");
    fprintf(stderr, "    --count <n>               Kill n apps (default: 1)\n");
    fprintf(stderr, "    --delay <ms>              Delay between kills (default: 500)\n");
    fprintf(stderr, "  kill-all-apps               Kill all apps in switcher\n");
    fprintf(stderr, "    --gesture                 Force gesture navigation\n");
    fprintf(stderr, "    --home-button             Force home button navigation\n");
    fprintf(stderr, "    --max <n>                 Max apps to kill (default: 10)\n");
    fprintf(stderr, "    --delay <ms>              Delay between kills (default: 500)\n\n");
    
    fprintf(stderr, "App Management (Private API - no UI):\n");
    fprintf(stderr, "  list-apps                   List all running applications\n");
    fprintf(stderr, "  frontmost-app               Get frontmost (active) application\n");
    fprintf(stderr, "  open-app <bundleId>         Open/launch application\n");
    fprintf(stderr, "  terminate-app <bundleId>    Terminate specific application\n");
    fprintf(stderr, "    --except <bundleId>       Bundle IDs to never terminate (repeatable)\n");
    fprintf(stderr, "  terminate-all               Terminate all running applications\n");
    fprintf(stderr, "    --except <bundleId>       Bundle IDs to skip (repeatable)\n");
    fprintf(stderr, "  terminate-background        Terminate all background apps\n");
    fprintf(stderr, "    --except <bundleId>       Bundle IDs to skip (repeatable)\n\n");
    
    fprintf(stderr, "Options:\n");
    fprintf(stderr, "  --help, -h                  Show this help message\n");
    fprintf(stderr, "  --version, -v               Show version\n\n");
    
    fprintf(stderr, "Examples:\n");
    fprintf(stderr, "  %s tap 200 400\n", programName);
    fprintf(stderr, "  %s swipe 100 500 100 100 0.5\n", programName);
    fprintf(stderr, "  %s capture --format png --output /tmp/screen.png\n", programName);
    fprintf(stderr, "  %s type \"Hello World\"\n", programName);
    fprintf(stderr, "  %s ocr                                    # Dump all text\n", programName);
    fprintf(stderr, "  %s find-text \"Login\"                      # Find text\n", programName);
    fprintf(stderr, "  %s tap-text \"Submit\" --index 0            # Tap on text\n", programName);
    fprintf(stderr, "  %s wait-text \"Success\" --timeout 10       # Wait for text\n", programName);
    fprintf(stderr, "  %s find-image --file /tmp/icon.png        # Find image\n", programName);
    fprintf(stderr, "  %s tap-image --base64 \"...\" --threshold 0.95\n", programName);
    fprintf(stderr, "  %s wait-image --file /tmp/btn.png --timeout 10\n", programName);
    fprintf(stderr, "  %s app-switcher                           # Open app switcher\n", programName);
    fprintf(stderr, "  %s kill-app                               # Kill current app\n", programName);
    fprintf(stderr, "  %s kill-app --count 3                     # Kill 3 recent apps\n", programName);
    fprintf(stderr, "  %s kill-all-apps --max 5                  # Kill up to 5 apps\n", programName);
    fprintf(stderr, "  %s list-apps                              # List running apps\n", programName);
    fprintf(stderr, "  %s frontmost-app                          # Get active app\n", programName);
    fprintf(stderr, "  %s open-app com.apple.mobilesafari        # Open Safari\n", programName);
    fprintf(stderr, "  %s terminate-app com.example.app          # Terminate app\n", programName);
    fprintf(stderr, "  %s terminate-all --except com.shadowtech.app  # Terminate all except\n", programName);
    fprintf(stderr, "  %s terminate-background                   # Terminate background apps\n", programName);
}

#pragma mark - Main

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            printUsage(argv[0]);
            return 1;
        }
        
        NSString *command = @(argv[1]);
        
        // Help
        if ([command isEqualToString:@"--help"] || [command isEqualToString:@"-h"]) {
            printUsage(argv[0]);
            return 0;
        }
        
        // Version
        if ([command isEqualToString:@"--version"] || [command isEqualToString:@"-v"]) {
            printf("{\"success\":true,\"version\":\"" PACKAGE_VERSION "\",\"tool\":\"trollvnc\"}\n");
            return 0;
        }
        
        // Daemon mode - run Unix socket server
        if ([command isEqualToString:@"-daemon"] || [command isEqualToString:@"--daemon"]) {
            NSLog(@"[trollvnc] Starting daemon mode...");
            
            // Start Unix socket server
            if (![[UnixSocketServer sharedServer] start]) {
                NSLog(@"[trollvnc] Failed to start Unix socket server");
                return 1;
            }
            
            NSLog(@"[trollvnc] Unix socket server running on %s", TROLLVNC_SOCKET_PATH);
            
            // Run the main loop
            CFRunLoopRun();
            
            return 0;
        }
        
        // Capture
        if ([command isEqualToString:@"capture"]) {
            const char *format = "jpg";
            const char *output = NULL;
            float quality = 0.8f;
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--format") == 0 && i + 1 < argc) {
                    format = argv[++i];
                } else if (strcmp(argv[i], "--quality") == 0 && i + 1 < argc) {
                    quality = atof(argv[++i]);
                } else if (strcmp(argv[i], "--output") == 0 && i + 1 < argc) {
                    output = argv[++i];
                }
            }
            return runCapture(output, format, quality);
        }
        
        // Tap
        if ([command isEqualToString:@"tap"]) {
            if (argc < 4) {
                printError(@"tap requires <x> <y>");
                return 1;
            }
            return runTap(atof(argv[2]), atof(argv[3]));
        }
        
        // Double tap
        if ([command isEqualToString:@"doubletap"]) {
            if (argc < 4) {
                printError(@"doubletap requires <x> <y>");
                return 1;
            }
            return runDoubleTap(atof(argv[2]), atof(argv[3]));
        }
        
        // Long press
        if ([command isEqualToString:@"longpress"]) {
            if (argc < 4) {
                printError(@"longpress requires <x> <y>");
                return 1;
            }
            NSTimeInterval duration = (argc >= 5) ? atof(argv[4]) : 2.0;
            return runLongPress(atof(argv[2]), atof(argv[3]), duration);
        }
        
        // Two finger tap
        if ([command isEqualToString:@"twofingertap"]) {
            if (argc < 4) {
                printError(@"twofingertap requires <x> <y>");
                return 1;
            }
            return runTwoFingerTap(atof(argv[2]), atof(argv[3]));
        }
        
        // Three finger tap
        if ([command isEqualToString:@"threefingertap"]) {
            if (argc < 4) {
                printError(@"threefingertap requires <x> <y>");
                return 1;
            }
            return runThreeFingerTap(atof(argv[2]), atof(argv[3]));
        }
        
        // Swipe
        if ([command isEqualToString:@"swipe"]) {
            if (argc < 6) {
                printError(@"swipe requires <x1> <y1> <x2> <y2>");
                return 1;
            }
            NSTimeInterval duration = (argc >= 7) ? atof(argv[6]) : 0.3;
            return runSwipe(atof(argv[2]), atof(argv[3]), atof(argv[4]), atof(argv[5]), duration);
        }
        
        // Drag
        if ([command isEqualToString:@"drag"]) {
            if (argc < 6) {
                printError(@"drag requires <x1> <y1> <x2> <y2>");
                return 1;
            }
            NSTimeInterval duration = (argc >= 7) ? atof(argv[6]) : 0.5;
            return runDrag(atof(argv[2]), atof(argv[3]), atof(argv[4]), atof(argv[5]), duration);
        }
        
        // Pinch
        if ([command isEqualToString:@"pinch"]) {
            if (argc < 7) {
                printError(@"pinch requires <cx> <cy> <width> <height> <scale>");
                return 1;
            }
            CGFloat angle = (argc >= 8) ? atof(argv[7]) : 0.0;
            NSTimeInterval duration = (argc >= 9) ? atof(argv[8]) : 0.5;
            return runPinch(atof(argv[2]), atof(argv[3]), atof(argv[4]), atof(argv[5]), 
                           atof(argv[6]), angle, duration);
        }
        
        // Type
        if ([command isEqualToString:@"type"]) {
            if (argc < 3) {
                printError(@"type requires <text>");
                return 1;
            }
            return runType(@(argv[2]));
        }
        
        // Key press
        if ([command isEqualToString:@"key"]) {
            if (argc < 3) {
                printError(@"key requires <character>");
                return 1;
            }
            return runKeyPress(@(argv[2]));
        }
        
        // Hardware buttons
        if ([command isEqualToString:@"home"]) return runHome();
        if ([command isEqualToString:@"home-double"]) return runHomeDouble();
        if ([command isEqualToString:@"home-long"]) return runHomeLong();
        if ([command isEqualToString:@"power"]) return runPower();
        if ([command isEqualToString:@"power-double"]) return runPowerDouble();
        if ([command isEqualToString:@"power-long"]) return runPowerLong();
        if ([command isEqualToString:@"snapshot"]) return runSnapshot();
        if ([command isEqualToString:@"volume-up"]) return runVolumeUp();
        if ([command isEqualToString:@"volume-down"]) return runVolumeDown();
        if ([command isEqualToString:@"mute"]) return runMute();
        
        // Device control
        if ([command isEqualToString:@"lock"]) return runLock();
        if ([command isEqualToString:@"unlock"]) return runUnlock();
        if ([command isEqualToString:@"shake"]) return runShake();
        if ([command isEqualToString:@"spotlight"]) return runSpotlight();
        if ([command isEqualToString:@"keyboard"]) return runKeyboard();
        
        // App Switcher
        if ([command isEqualToString:@"app-switcher"]) {
            BOOL forceGesture = NO;
            BOOL forceHomeButton = NO;
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--gesture") == 0) {
                    forceGesture = YES;
                } else if (strcmp(argv[i], "--home-button") == 0) {
                    forceHomeButton = YES;
                }
            }
            return runAppSwitcher(forceGesture, forceHomeButton);
        }
        
        // Kill App
        if ([command isEqualToString:@"kill-app"]) {
            BOOL forceGesture = NO;
            BOOL forceHomeButton = NO;
            BOOL goHome = YES;
            NSInteger count = 1;
            NSTimeInterval delay = 0.5;
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--gesture") == 0) {
                    forceGesture = YES;
                } else if (strcmp(argv[i], "--home-button") == 0) {
                    forceHomeButton = YES;
                } else if (strcmp(argv[i], "--no-go-home") == 0) {
                    goHome = NO;
                } else if (strcmp(argv[i], "--count") == 0 && i + 1 < argc) {
                    count = atoi(argv[++i]);
                } else if (strcmp(argv[i], "--delay") == 0 && i + 1 < argc) {
                    delay = atof(argv[++i]) / 1000.0;  // Convert ms to seconds
                }
            }
            return runKillApp(forceGesture, forceHomeButton, goHome, count, delay);
        }
        
        // Kill All Apps
        if ([command isEqualToString:@"kill-all-apps"]) {
            BOOL forceGesture = NO;
            BOOL forceHomeButton = NO;
            NSInteger maxApps = 10;
            NSTimeInterval delay = 0.5;
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--gesture") == 0) {
                    forceGesture = YES;
                } else if (strcmp(argv[i], "--home-button") == 0) {
                    forceHomeButton = YES;
                } else if (strcmp(argv[i], "--max") == 0 && i + 1 < argc) {
                    maxApps = atoi(argv[++i]);
                } else if (strcmp(argv[i], "--delay") == 0 && i + 1 < argc) {
                    delay = atof(argv[++i]) / 1000.0;  // Convert ms to seconds
                }
            }
            return runKillAllApps(forceGesture, forceHomeButton, maxApps, delay);
        }
        
        // List running apps
        if ([command isEqualToString:@"list-apps"]) {
            return runListApps();
        }
        
        // Get frontmost app
        if ([command isEqualToString:@"frontmost-app"]) {
            return runGetFrontmostApp();
        }
        
        // Open/launch app
        if ([command isEqualToString:@"open-app"]) {
            if (argc < 3) {
                printError(@"open-app requires <bundleId>");
                return 1;
            }
            NSString *bundleID = @(argv[2]);
            return runOpenApp(bundleID);
        }
        
        // Terminate specific app
        if ([command isEqualToString:@"terminate-app"]) {
            if (argc < 3) {
                printError(@"terminate-app requires <bundleId>");
                return 1;
            }
            NSString *bundleID = @(argv[2]);
            NSMutableArray<NSString *> *exceptBundleIDs = [NSMutableArray array];
            
            for (int i = 3; i < argc; i++) {
                if (strcmp(argv[i], "--except") == 0 && i + 1 < argc) {
                    [exceptBundleIDs addObject:@(argv[++i])];
                }
            }
            return runTerminateApp(bundleID, exceptBundleIDs);
        }
        
        // Terminate all apps
        if ([command isEqualToString:@"terminate-all"]) {
            NSMutableArray<NSString *> *exceptBundleIDs = [NSMutableArray array];
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--except") == 0 && i + 1 < argc) {
                    [exceptBundleIDs addObject:@(argv[++i])];
                }
            }
            return runTerminateAll(exceptBundleIDs, NO);
        }
        
        // Terminate background apps only
        if ([command isEqualToString:@"terminate-background"]) {
            NSMutableArray<NSString *> *exceptBundleIDs = [NSMutableArray array];
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--except") == 0 && i + 1 < argc) {
                    [exceptBundleIDs addObject:@(argv[++i])];
                }
            }
            return runTerminateAll(exceptBundleIDs, YES);
        }
        
        // OCR - dump all text on screen
        if ([command isEqualToString:@"ocr"]) {
            NSMutableArray<NSString *> *languages = [NSMutableArray array];
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--lang") == 0 && i + 1 < argc) {
                    [languages addObject:@(argv[++i])];
                }
            }
            return runOCR(languages);
        }
        
        // Find text on screen
        if ([command isEqualToString:@"find-text"]) {
            if (argc < 3) {
                printError(@"find-text requires <query>");
                return 1;
            }
            NSString *query = @(argv[2]);
            BOOL exact = NO;
            BOOL caseSensitive = NO;
            NSMutableArray<NSString *> *languages = [NSMutableArray array];
            
            for (int i = 3; i < argc; i++) {
                if (strcmp(argv[i], "--exact") == 0) {
                    exact = YES;
                } else if (strcmp(argv[i], "--case-sensitive") == 0) {
                    caseSensitive = YES;
                } else if (strcmp(argv[i], "--lang") == 0 && i + 1 < argc) {
                    [languages addObject:@(argv[++i])];
                }
            }
            return runFindText(query, exact, caseSensitive, languages);
        }
        
        // Tap on text
        if ([command isEqualToString:@"tap-text"]) {
            if (argc < 3) {
                printError(@"tap-text requires <query>");
                return 1;
            }
            NSString *query = @(argv[2]);
            BOOL exact = NO;
            BOOL caseSensitive = NO;
            NSInteger index = 0;
            NSMutableArray<NSString *> *languages = [NSMutableArray array];
            
            for (int i = 3; i < argc; i++) {
                if (strcmp(argv[i], "--exact") == 0) {
                    exact = YES;
                } else if (strcmp(argv[i], "--case-sensitive") == 0) {
                    caseSensitive = YES;
                } else if (strcmp(argv[i], "--index") == 0 && i + 1 < argc) {
                    index = atoi(argv[++i]);
                } else if (strcmp(argv[i], "--lang") == 0 && i + 1 < argc) {
                    [languages addObject:@(argv[++i])];
                }
            }
            return runTapText(query, exact, caseSensitive, languages, index);
        }
        
        // Wait for text to appear
        if ([command isEqualToString:@"wait-text"]) {
            if (argc < 3) {
                printError(@"wait-text requires <query>");
                return 1;
            }
            NSString *query = @(argv[2]);
            BOOL exact = NO;
            BOOL caseSensitive = NO;
            NSTimeInterval timeout = 30.0;
            NSTimeInterval interval = 1.0;
            NSMutableArray<NSString *> *languages = [NSMutableArray array];
            
            for (int i = 3; i < argc; i++) {
                if (strcmp(argv[i], "--exact") == 0) {
                    exact = YES;
                } else if (strcmp(argv[i], "--case-sensitive") == 0) {
                    caseSensitive = YES;
                } else if (strcmp(argv[i], "--timeout") == 0 && i + 1 < argc) {
                    timeout = atof(argv[++i]);
                } else if (strcmp(argv[i], "--interval") == 0 && i + 1 < argc) {
                    interval = atof(argv[++i]);
                } else if (strcmp(argv[i], "--lang") == 0 && i + 1 < argc) {
                    [languages addObject:@(argv[++i])];
                }
            }
            return runWaitText(query, exact, caseSensitive, languages, timeout, interval);
        }
        
        // Find image on screen
        if ([command isEqualToString:@"find-image"]) {
            NSString *base64 = nil;
            NSString *filePath = nil;
            CGFloat threshold = 0.9;
            BOOL findAll = NO;
            BOOL grayscale = NO;
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--base64") == 0 && i + 1 < argc) {
                    base64 = @(argv[++i]);
                } else if (strcmp(argv[i], "--file") == 0 && i + 1 < argc) {
                    filePath = @(argv[++i]);
                } else if (strcmp(argv[i], "--threshold") == 0 && i + 1 < argc) {
                    threshold = atof(argv[++i]);
                } else if (strcmp(argv[i], "--all") == 0) {
                    findAll = YES;
                } else if (strcmp(argv[i], "--grayscale") == 0) {
                    grayscale = YES;
                }
            }
            
            if (!base64 && !filePath) {
                printError(@"find-image requires --base64 or --file");
                return 1;
            }
            return runFindImage(base64, filePath, threshold, findAll, grayscale);
        }
        
        // Tap on image
        if ([command isEqualToString:@"tap-image"]) {
            NSString *base64 = nil;
            NSString *filePath = nil;
            CGFloat threshold = 0.9;
            BOOL grayscale = NO;
            NSInteger index = 0;
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--base64") == 0 && i + 1 < argc) {
                    base64 = @(argv[++i]);
                } else if (strcmp(argv[i], "--file") == 0 && i + 1 < argc) {
                    filePath = @(argv[++i]);
                } else if (strcmp(argv[i], "--threshold") == 0 && i + 1 < argc) {
                    threshold = atof(argv[++i]);
                } else if (strcmp(argv[i], "--index") == 0 && i + 1 < argc) {
                    index = atoi(argv[++i]);
                } else if (strcmp(argv[i], "--grayscale") == 0) {
                    grayscale = YES;
                }
            }
            
            if (!base64 && !filePath) {
                printError(@"tap-image requires --base64 or --file");
                return 1;
            }
            return runTapImage(base64, filePath, threshold, grayscale, index);
        }
        
        // Wait for image to appear
        if ([command isEqualToString:@"wait-image"]) {
            NSString *base64 = nil;
            NSString *filePath = nil;
            CGFloat threshold = 0.9;
            BOOL grayscale = NO;
            NSTimeInterval timeout = 30.0;
            NSTimeInterval interval = 1.0;
            
            for (int i = 2; i < argc; i++) {
                if (strcmp(argv[i], "--base64") == 0 && i + 1 < argc) {
                    base64 = @(argv[++i]);
                } else if (strcmp(argv[i], "--file") == 0 && i + 1 < argc) {
                    filePath = @(argv[++i]);
                } else if (strcmp(argv[i], "--threshold") == 0 && i + 1 < argc) {
                    threshold = atof(argv[++i]);
                } else if (strcmp(argv[i], "--timeout") == 0 && i + 1 < argc) {
                    timeout = atof(argv[++i]);
                } else if (strcmp(argv[i], "--interval") == 0 && i + 1 < argc) {
                    interval = atof(argv[++i]);
                } else if (strcmp(argv[i], "--grayscale") == 0) {
                    grayscale = YES;
                }
            }
            
            if (!base64 && !filePath) {
                printError(@"wait-image requires --base64 or --file");
                return 1;
            }
            return runWaitImage(base64, filePath, threshold, grayscale, timeout, interval);
        }
        
        // Unknown command
        printError([NSString stringWithFormat:@"Unknown command: %@", command]);
        return 1;
    }
}
