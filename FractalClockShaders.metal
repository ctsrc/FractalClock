//
//  FractalClockShaders.metal
//  FractalClock
//
//  Rendering shaders for FractalClock.  This file is shipped as a bundle
//  resource and compiled at runtime with
//  -[MTLLibrary newLibraryWithSource:options:error:], because the `metal`
//  compiler itself ships only with the full Xcode (and only as an optional
//  component since Xcode 26) -- compiling at build time would break building
//  with only the Xcode Command Line Tools.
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

// Vertex passthrough: clip-space position in, per-vertex color out.
vertex float4
fc_vertex(const device FCVertex *vertices [[buffer(0)]],
          uint vid [[vertex_id]])
{
    return float4(vertices[vid].position, 0.0, 1.0);
}

// Per-vertex color, passed straight through.  The host pipeline blends with
// the same factors as the old glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA).
fragment float4
fc_fragment(const device FCVertex *vertices [[buffer(0)]],
            uint vid [[vertex_id]])
{
    return vertices[vid].color;
}
