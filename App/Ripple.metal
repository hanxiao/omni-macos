#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

/// A ring running out from `origin` through what is drawn, `t` seconds on: pixels move along it and brighten on its crest.
[[ stitchable ]] half4 ripple(float2 at, SwiftUI::Layer layer, float2 origin, float t, float height) {
    float2 away = at - origin;
    float d = max(length(away), 0.001);
    float since = max(t - d / 420.0, 0.0);            // 420 points a second
    float wave = sin(since * 17.0) * exp(-since * 6.5);
    half4 c = layer.sample(at + away / d * wave * height);
    c.rgb += half(wave * 0.35) * c.a;
    return c;
}
