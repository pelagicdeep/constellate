#include <metal_stdlib>
using namespace metal;

// --- begin scn_metal definitions (SDK header, inlined for runtime compile) ---
enum {
    SCNVertexSemanticPosition,
    SCNVertexSemanticNormal,
    SCNVertexSemanticTangent,
    SCNVertexSemanticColor,
    SCNVertexSemanticBoneIndices,
    SCNVertexSemanticBoneWeights,
    SCNVertexSemanticTexcoord0,
    SCNVertexSemanticTexcoord1
};

struct SCNSceneBuffer {
    float4x4    viewTransform;
    float4x4    inverseViewTransform;
    float4x4    projectionTransform;
    float4x4    viewProjectionTransform;
    float4x4    viewToCubeTransform;
    float4x4    lastFrameViewProjectionTransform;
    float4      ambientLightingColor;
    float4      fogColor;
    float3      fogParameters;
    float2      inverseResolution;
    float       time;
    float       sinTime;
    float       cosTime;
    float       random01;
    float       motionBlurIntensity;
    float       environmentIntensity;
    float4x4    inverseProjectionTransform;
    float4x4    inverseViewProjectionTransform;
    float2      nearFar;
    float4      viewportSize;
    float4x4    inverseTransposeViewTransform;
    float4      clusterScale;
};
// --- end scn_metal definitions ---

// scn_node: SceneKit fills these fields by name via reflection.
struct NodeBuffer {
    float4x4 modelViewTransform;
};

struct GraphUniforms {
    float pointScale;
    float sizeScale;     // user node-size multiplier
    float edgeWidth;     // edge width in pixels
    float pad0;
    float2 viewport;     // drawable size in points
};

struct StarIn {
    float3 position  [[attribute(SCNVertexSemanticPosition)]];
    float4 color     [[attribute(SCNVertexSemanticColor)]];
    float2 sizeAlpha [[attribute(SCNVertexSemanticTexcoord0)]];
};

struct StarOut {
    float4 position [[position]];
    float  pointSize [[point_size]];
    float4 color;
};

vertex StarOut starVertex(StarIn in                         [[stage_in]],
                          constant SCNSceneBuffer& scn_frame [[buffer(0)]],
                          constant NodeBuffer& scn_node      [[buffer(1)]],
                          constant GraphUniforms& uniforms   [[buffer(2)]]) {
    StarOut out;
    float4 mv = scn_node.modelViewTransform * float4(in.position, 1.0);
    out.position = scn_frame.projectionTransform * mv;
    out.pointSize = in.sizeAlpha.x * uniforms.sizeScale * uniforms.pointScale / max(60.0, -mv.z);
    out.color = float4(in.color.rgb, in.sizeAlpha.y);
    return out;
}

fragment float4 starFragment(StarOut in [[stage_in]],
                             float2 pc [[point_coord]]) {
    float r = length(pc - 0.5);
    float a = (1.0 - smoothstep(0.36, 0.5, r)) * in.color.a;
    if (a < 0.02) discard_fragment();
    float core = 1.0 - smoothstep(0.0, 0.38, r) * 0.3;
    return float4(in.color.rgb * core, a);      // SceneKit .alpha blend multiplies by srcAlpha
}

// Edges render as screen-space expanded quads (Metal line primitives are a
// fixed 1 px). Each edge contributes 4 vertices: `position` is the vertex's
// own endpoint, `other` (normal slot) the far endpoint, and side.x = ±1 picks
// the perpendicular offset direction. Width is applied in pixel space so it
// stays constant under perspective.
struct LineIn {
    float3 position [[attribute(SCNVertexSemanticPosition)]];
    float3 other    [[attribute(SCNVertexSemanticNormal)]];
    float4 color    [[attribute(SCNVertexSemanticColor)]];
    float2 side     [[attribute(SCNVertexSemanticTexcoord0)]];
};

struct LineOut {
    float4 position [[position]];
    float4 color;
};

vertex LineOut lineVertex(LineIn in                          [[stage_in]],
                          constant SCNSceneBuffer& scn_frame [[buffer(0)]],
                          constant NodeBuffer& scn_node      [[buffer(1)]],
                          constant GraphUniforms& uniforms   [[buffer(2)]]) {
    LineOut out;
    float4x4 mvp = scn_frame.projectionTransform * scn_node.modelViewTransform;
    float4 clipA = mvp * float4(in.position, 1.0);
    float4 clipB = mvp * float4(in.other, 1.0);
    float2 ndcA = clipA.xy / max(clipA.w, 1e-4);
    float2 ndcB = clipB.xy / max(clipB.w, 1e-4);
    float2 px = (ndcB - ndcA) * uniforms.viewport * 0.5;   // pixel-space direction
    float len = length(px);
    float2 dir = len > 1e-4 ? px / len : float2(1.0, 0.0);
    float2 perp = float2(-dir.y, dir.x) * (uniforms.edgeWidth * 0.5) * in.side.x;
    float2 offsetNdc = perp * 2.0 / uniforms.viewport;
    out.position = clipA + float4(offsetNdc * clipA.w, 0.0, 0.0);
    out.color = in.color;
    return out;
}

fragment float4 lineFragment(LineOut in [[stage_in]]) {
    // additive-style glow at half opacity, like the web's AdditiveBlending lines.
    // Alpha carries the luminance: with a zero alpha the layer compositor
    // discards the added light wherever the view background is transparent.
    float3 rgb = in.color.rgb * in.color.a * 0.5;
    return float4(rgb, min(1.0, rgb.r + rgb.g + rgb.b));
}
