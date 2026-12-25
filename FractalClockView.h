//
//  FractalClockView.h
//  FractalClock
//
//  Created by Rob Mayoff on 5/20/07.
//  Copyright (c) 2007, Rob Mayoff. Dedicated to the public domain.
//

#import <ScreenSaver/ScreenSaver.h>


typedef enum {
    FCClockModeUnknown = 0,
    FCClockModePreview,
    FCClockModeFullScreen
} FCClockMode;

@interface FractalClockView : ScreenSaverView 
{
    NSOpenGLContext* glContext;
    FCClockMode clockMode;
    BOOL clockCanInferMode;
}

@end
