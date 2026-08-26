/**
 * SFImageMatcher.h - OpenCV template matching for screen images
 *
 * Ported from shadowiosroothide ImageFinder (ScreenCaptureOpenCVWrapper),
 * adapted to work on CGImageRef directly (trollvncserver capture path).
 *
 * Copyright © 2024-2025 ShadowTech. All rights reserved.
 */

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface SFImageMatcher : NSObject

/// Single-scale template matching (grayscale, cv::TM_CCOEFF_NORMED).
/// Fast; requires the template to be at the same pixel scale as on screen.
///
/// @param source         Full-screen image (native pixels)
/// @param templateImage  Template to locate
/// @param outSimilarity  [out] Best normalized correlation value in [-1, 1]
/// @return Top-left corner of the best match in SOURCE PIXELS; (-1, -1) on failure
+ (CGPoint)matchTemplateInSource:(CGImageRef)source
                    withTemplate:(CGImageRef)templateImage
                      similarity:(nullable CGFloat *)outSimilarity;

/// Multi-scale edge-based matching (Canny 50/200 + TM_CCOEFF_NORMED).
/// Shrinks the source from scale 1.0 down to 0.2 in steps of 0.04 and stops
/// early once targetSimilarity is reached. Handles objects that appear LARGER
/// than the template (source-only shrinking; it cannot find objects smaller
/// than the template). More robust to brightness/color changes than the
/// single-scale matcher, hence a lower default threshold (0.8).
///
/// @param source             Full-screen image (native pixels)
/// @param templateImage      Template to locate
/// @param targetSimilarity   Early-exit similarity target
/// @param outSimilarity      [out] Best similarity found across scales
/// @return Match rect in SOURCE PIXELS; CGRectNull when nothing was found
+ (CGRect)multiscaleMatchTemplateInSource:(CGImageRef)source
                              withTemplate:(CGImageRef)templateImage
                          targetSimilarity:(CGFloat)targetSimilarity
                                similarity:(nullable CGFloat *)outSimilarity;

@end

NS_ASSUME_NONNULL_END
