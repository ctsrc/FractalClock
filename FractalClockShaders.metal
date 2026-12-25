//
//  FractalClockShaders.metal
//  FractalClock
//
//  Rendering shaders for FractalClock.  Xcode compiles this file at build
//  time into default.metallib (which the saver loads first).  Builds with
//  only the Xcode Command Line Tools cannot compile it -- the metal
//  compiler does not ship with the Command Line Tools -- so those builds
//  copy the source into the bundle instead and the saver compiles it at
//  runtime with -[MTLLibrary newLibraryWithSource:options:error:].
//
//  Copyright (c) 2026. Dedicated to the public domain.
//

#include <metal_stdlib>
using namespace metal;

// Must match the FCVertex struct in FractalClockView.m: float4 aligns color
// to 16 bytes, so color starts at offset 16 and the struct is 32 bytes.
struct FCVertex {
    float2 position;
    float4 color;
};

// All three vertices of a segment triangle carry the same color, so the
// color is passed flat (no interpolation) instead of via vertex_id, which
// fragment functions may not use.
struct FCVaryings {
    float4 position [[position]];
    float4 color [[flat]];
};

// Vertex passthrough: clip-space position and per-segment color out.
vertex FCVaryings
fc_vertex(const device FCVertex *vertices [[buffer(0)]],
          uint vid [[vertex_id]])
{
    FCVaryings out;
    out.position = float4(vertices[vid].position, 0.0, 1.0);
    out.color = vertices[vid].color;
    return out;
}

// Straight-through color.  The host pipeline blends with the same factors
// as the old glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA).
fragment float4
fc_fragment(FCVaryings in [[stage_in]])
{
    return in.color;
}
