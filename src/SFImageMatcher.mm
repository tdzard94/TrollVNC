/**
 * SFImageMatcher.mm - OpenCV template matching for screen images
 *
 * Ported from shadowiosroothide ImageFinder (ScreenCaptureOpenCVWrapper.mm),
 * adapted to work on CGImageRef directly.
 *
 * Copyright © 2024-2025 ShadowTech. All rights reserved.
 */

#if !__has_feature(objc_arc)
#error This file must be compiled with ARC. Use -fobjc-arc flag.
#endif

#import "SFImageMatcher.h"

#include "core.hpp"
#include "imgproc.hpp"

#pragma mark - CGImage → cv::Mat helper

static cv::Mat cvMatWithCGImage(CGImageRef imageRef) {
    CGColorSpaceRef colorSpace = CGImageGetColorSpace(imageRef);
    CGFloat cols = CGImageGetWidth(imageRef);
    CGFloat rows = CGImageGetHeight(imageRef);

    cv::Mat cvMat(rows, cols, CV_8UC4);

    CGContextRef ctx = CGBitmapContextCreate(
        cvMat.data, cols, rows, 8, cvMat.step[0],
        colorSpace ?: CGColorSpaceCreateWithName(kCGColorSpaceSRGB),
        kCGBitmapByteOrder32Host | kCGImageAlphaNoneSkipFirst
    );
    CGContextDrawImage(ctx, CGRectMake(0, 0, cols, rows), imageRef);
    CGContextRelease(ctx);

    return cvMat;
}

@implementation SFImageMatcher

+ (CGPoint)matchTemplateInSource:(CGImageRef)source
                    withTemplate:(CGImageRef)templateImage
                      similarity:(CGFloat *)outSimilarity {
    if (!source || !templateImage) {
        if (outSimilarity) *outSimilarity = 0;
        return CGPointMake(-1, -1);
    }

    cv::Mat srcMat = cvMatWithCGImage(source);
    cv::Mat tmplMat = cvMatWithCGImage(templateImage);

    if (srcMat.empty() || tmplMat.empty()) {
        NSLog(@"[SFImageMatcher] matchTemplate: empty source or template Mat");
        if (outSimilarity) *outSimilarity = 0;
        return CGPointMake(-1, -1);
    }

    // Convert both to grayscale for consistent matching
    cv::Mat graySource, grayTemplate;
    cv::cvtColor(srcMat, graySource, cv::COLOR_BGR2GRAY);
    cv::cvtColor(tmplMat, grayTemplate, cv::COLOR_BGR2GRAY);

    cv::Mat result;
    cv::matchTemplate(graySource, grayTemplate, result, cv::TM_CCOEFF_NORMED);

    double maxVal;
    cv::Point maxLoc;
    cv::minMaxLoc(result, NULL, &maxVal, NULL, &maxLoc);

    srcMat.release();
    tmplMat.release();
    graySource.release();
    grayTemplate.release();
    result.release();

    if (outSimilarity) *outSimilarity = (CGFloat)maxVal;
    return CGPointMake(maxLoc.x, maxLoc.y);
}

+ (CGRect)multiscaleMatchTemplateInSource:(CGImageRef)source
                              withTemplate:(CGImageRef)templateImage
                          targetSimilarity:(CGFloat)targetSimilarity
                                similarity:(CGFloat *)outSimilarity {
    if (!source || !templateImage) {
        if (outSimilarity) *outSimilarity = 0;
        return CGRectNull;
    }

    cv::Mat tmplMat = cvMatWithCGImage(templateImage);
    if (tmplMat.empty()) {
        NSLog(@"[SFImageMatcher] multiscaleMatchTemplate: empty template");
        if (outSimilarity) *outSimilarity = 0;
        return CGRectNull;
    }

    // Template edges (fixed Canny thresholds, same as the original ImageFinder)
    cv::Mat grayTemplate, cannyTemplate;
    cv::cvtColor(tmplMat, grayTemplate, cv::COLOR_BGR2GRAY);
    cv::Canny(grayTemplate, cannyTemplate, 50, 200);

    CGFloat tmplH = tmplMat.size().height;
    CGFloat tmplW = tmplMat.size().width;

    cv::Mat srcMat = cvMatWithCGImage(source);
    if (srcMat.empty()) {
        NSLog(@"[SFImageMatcher] multiscaleMatchTemplate: empty source image");
        tmplMat.release();
        grayTemplate.release();
        cannyTemplate.release();
        if (outSimilarity) *outSimilarity = 0;
        return CGRectNull;
    }

    cv::Mat graySource;
    cv::cvtColor(srcMat, graySource, cv::COLOR_BGR2GRAY);

    // Best result found so far: [maxVal, maxLoc.x, maxLoc.y, ratio]
    NSArray<NSNumber *> *found = nil;

    // Multi-scale: loop from 1.0 down to 0.2 (source-only shrinking)
    for (CGFloat scale = 1.0; scale > 0.2; scale -= 0.04) {
        cv::Size dstSize(
            (int)round(graySource.size().width * scale),
            (int)round(graySource.size().height * scale)
        );

        if (dstSize.height < tmplH || dstSize.width < tmplW) break;

        cv::Mat resized;
        cv::resize(graySource, resized, dstSize);
        CGFloat ratio = graySource.size().width / (CGFloat)resized.size().width;

        cv::Mat edged;
        cv::Canny(resized, edged, 50, 200);

        cv::Mat result;
        cv::matchTemplate(edged, cannyTemplate, result, cv::TM_CCOEFF_NORMED);

        double maxVal;
        cv::Point maxLoc;
        cv::minMaxLoc(result, NULL, &maxVal, NULL, &maxLoc);

        if (!found || maxVal > [found[0] doubleValue]) {
            found = @[@(maxVal), @(maxLoc.x), @(maxLoc.y), @(ratio)];
        }

        resized.release();
        edged.release();
        result.release();

        if (maxVal >= targetSimilarity) break;
    }

    tmplMat.release();
    grayTemplate.release();
    cannyTemplate.release();
    srcMat.release();
    graySource.release();

    if (found.count < 4) {
        if (outSimilarity) *outSimilarity = 0;
        return CGRectNull;
    }

    CGFloat maxVal = [found[0] doubleValue];
    if (outSimilarity) *outSimilarity = maxVal;

    // Scale the match back up to original image coordinates
    CGPoint maxLoc = CGPointMake([found[1] doubleValue], [found[2] doubleValue]);
    CGFloat bestRatio = [found[3] doubleValue];
    CGFloat startX = maxLoc.x * bestRatio, startY = maxLoc.y * bestRatio;
    CGFloat endX = (maxLoc.x + tmplW) * bestRatio, endY = (maxLoc.y + tmplH) * bestRatio;

    return CGRectMake(startX, startY, endX - startX, endY - startY);
}

@end
