//
//  FractalClockView.h
//  FractalClock
//
//  Created by Rob Mayoff on 5/20/07.
//  Copyright (c) 2007, Rob Mayoff. Dedicated to the public domain.
//

#import <ScreenSaver/ScreenSaver.h>

/** FractalClock is a ScreenSaver that displays a clock whose hands are the
 root of a fractal.  Each frame is rendered with Metal: an MTKView subview
 hosts the drawing, fed by FractalClockShaders.metal.
 */
@interface FractalClockView : ScreenSaverView

@end
