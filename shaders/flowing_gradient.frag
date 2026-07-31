#version 460 core
#include <flutter/runtime_effect.glsl>

// Animated "aurora / mesh" gradient, computed entirely on the GPU in a
// single pass — no runtime Gaussian blur, so it's smooth even on
// mid-range Android phones under Impeller.
//
// Three color blobs drift on independent Lissajous paths and blend with
// a soft, distance-based falloff (the GPU equivalent of a blur, but free).

// Uniforms — set from Dart via FragmentShader.setFloat, in this order.
uniform vec2  uSize;    // canvas size in px
uniform float uTime;    // seconds, ever-increasing
uniform vec3  uColor0;  // blob 0 rgb (0..1)
uniform vec3  uColor1;  // blob 1 rgb
uniform vec3  uColor2;  // blob 2 rgb
uniform vec3  uBase;    // background rgb the blobs sit over

out vec4 fragColor;

// Soft radial influence of a blob centered at c for the current pixel p.
// `spread` controls how far the blob reaches (in normalized units).
float influence(vec2 p, vec2 c, float spread) {
  float d = distance(p, c);
  // smoothstep gives a gentle edge; the result is the blur-like falloff.
  return 1.0 - smoothstep(0.0, spread, d);
}

void main() {
  // Normalize to 0..1 and correct for aspect so blobs stay round.
  vec2 uv = FlutterFragCoord().xy / uSize;
  float aspect = uSize.x / uSize.y;
  vec2 p = vec2(uv.x * aspect, uv.y);

  float t = uTime;

  // Each blob drifts on its own slow path (different frequencies/phases
  // so they never visibly sync). Scaled by aspect on x to match `p`.
  vec2 c0 = vec2((0.5 + 0.30 * sin(t * 0.13 + 0.0)) * aspect,
                  0.5 + 0.28 * cos(t * 0.11 + 0.0));
  vec2 c1 = vec2((0.5 + 0.32 * sin(t * 0.09 + 1.7)) * aspect,
                  0.5 + 0.30 * cos(t * 0.14 + 0.6));
  vec2 c2 = vec2((0.5 + 0.28 * sin(t * 0.16 + 3.1)) * aspect,
                  0.5 + 0.26 * cos(t * 0.10 + 2.2));

  float spread = 0.85 * aspect;
  float w0 = influence(p, c0, spread);
  float w1 = influence(p, c1, spread);
  float w2 = influence(p, c2, spread);

  // Start from the base color, then add each blob's color weighted by its
  // influence (additive/screen-like glow where blobs overlap).
  vec3 col = uBase;
  col += uColor0 * w0 * 0.75;
  col += uColor1 * w1 * 0.75;
  col += uColor2 * w2 * 0.75;

  // Gentle tone control so overlaps don't blow out to white.
  col = col / (1.0 + col * 0.35);

  fragColor = vec4(col, 1.0);
}
