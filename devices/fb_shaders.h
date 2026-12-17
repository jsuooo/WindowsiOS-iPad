/* SPDX-License-Identifier: GPL-2.0-or-later */
/* The app builds these as Metal source. The macOS command-line tool, which
 * has no application bundle, uses the same source to create its library. */
FB_SHADERS(
using namespace metal;

struct FrameVertex {
    float4 position [[position]];
    float2 uv;
};

vertex FrameVertex fb_vs(uint vid [[vertex_id]], constant float4 &transform [[buffer(0)]]) {
    const float2 quad[4] = {float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1)};
    const float2 uv[4] = {float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0)};
    return {float4(quad[vid] * transform.xy + transform.zw, 0.0, 1.0), uv[vid]};
}

fragment float4 fb_fs(FrameVertex in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler filter(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return float4(tex.sample(filter, in.uv).rgb, 1.0);
}

fragment float4 fb_cursor_fs(FrameVertex in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler filter(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return tex.sample(filter, in.uv);
}
)
