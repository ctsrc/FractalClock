//
//  FractalClockView.h
//  FractalClock
//
//  Created by Rob Mayoff on 5/20/07.
//  Copyright (c) 2007, Rob Mayoff. Dedicated to the public domain.
//

#import <ScreenSaver/ScreenSaver.h>

/** The host (legacyScreenSaver on modern macOS) cannot always be trusted to
 report the correct isPreview flag, so the saver infers a clock mode from the
 view geometry instead. */
typedef enum {
    FCClockModeUnknown = 0,
    FCClockModePreview,
    FCClockModeFullScreen
} FCClockMode;

/** FractalClock is a ScreenSaver that displays a clock whose hands are the
 root of a fractal.  Each frame is rendered with Metal: an MTKView subview
 hosts the drawing, fed by FractalClockShaders.metal.
 */
@interface FractalClockView : ScreenSaverView
{
    FCClockMode clockMode;
    BOOL clockCanInferMode;
}

@end
