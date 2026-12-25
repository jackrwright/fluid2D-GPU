#include <metal_stdlib>
using namespace metal;

struct FluidParams {
    float4 value;
    float2 position;
    float radius;
    float blend;
    float dt;
    float dissipation;
    float buoyancyDensity;
    float buoyancyTemperature;
    float reaction;
    float vorticity;
    float boundaryScale;
    uint kind;
};

constant sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

inline bool outside(uint2 p, texture2d<float, access::write> output) {
    return p.x >= output.get_width() || p.y >= output.get_height();
}

inline uint2 bounded(int2 p, uint width, uint height) {
    return uint2(clamp(p, int2(0), int2(int(width) - 1, int(height) - 1)));
}

kernel void fluidClear(texture2d<float, access::write> output [[texture(0)]], uint2 p [[thread_position_in_grid]]) {
    if (!outside(p, output)) output.write(float4(0), p);
}

kernel void fluidBoundary(texture2d<float, access::read> input [[texture(0)]],
                          texture2d<float, access::write> output [[texture(1)]],
                          constant FluidParams &params [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    uint w = output.get_width(), h = output.get_height();
    bool edge = p.x == 0 || p.y == 0 || p.x == w - 1 || p.y == h - 1;
    uint2 source = clamp(p, uint2(1), uint2(w - 2, h - 2));
    float4 result = input.read(edge ? source : p);
    if (edge) result = float4(result.xyz * params.boundaryScale, 0);
    output.write(result, p);
}

kernel void fluidAdvect(texture2d<float> input [[texture(0)]], texture2d<float> velocity [[texture(1)]],
                        texture2d<float, access::write> output [[texture(2)]],
                        texture2d<float> density [[texture(3)]], texture2d<float> temperature [[texture(4)]],
                        constant FluidParams &params [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    float2 size = float2(output.get_width(), output.get_height());
    float2 uv = (float2(p) + 0.5) / size;
    float2 v = velocity.sample(linearSampler, uv).xy;
    float4 result = input.sample(linearSampler, uv - params.dt * v);
    result.w = max(0.0, result.w * params.dissipation - params.reaction * params.dt);
    result.y += params.buoyancyTemperature * temperature.sample(linearSampler, uv).x
              - params.buoyancyDensity * density.sample(linearSampler, uv).w;
    output.write(result, p);
}

kernel void fluidSplat(texture2d<float, access::read> input [[texture(0)]],
                       texture2d<float, access::write> output [[texture(1)]],
                       constant FluidParams &params [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    float2 uv = (float2(p) + 0.5) / float2(output.get_width(), output.get_height());
    float2 d = params.position - uv;
    float g = exp(-dot(d, d) / params.radius);
    float4 oldValue = input.read(p);
    output.write(params.blend <= 0 ? oldValue + params.value * g : mix(oldValue, params.value, g * params.blend), p);
}

kernel void fluidDivergence(texture2d<float, access::read> velocity [[texture(0)]],
                            texture2d<float, access::write> output [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    int2 q = int2(p); uint w = output.get_width(), h = output.get_height();
    float l = velocity.read(bounded(q + int2(-1, 0), w, h)).x;
    float r = velocity.read(bounded(q + int2(1, 0), w, h)).x;
    float b = velocity.read(bounded(q + int2(0, -1), w, h)).y;
    float t = velocity.read(bounded(q + int2(0, 1), w, h)).y;
    output.write(float4(-0.5 * (r - l + t - b) / float(w), 0, 0, 0), p);
}

kernel void fluidJacobi(texture2d<float, access::read> pressure [[texture(0)]],
                        texture2d<float, access::read> divergence [[texture(1)]],
                        texture2d<float, access::write> output [[texture(2)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    int2 q = int2(p); uint w = output.get_width(), h = output.get_height();
    float sum = pressure.read(bounded(q + int2(-1, 0), w, h)).x + pressure.read(bounded(q + int2(1, 0), w, h)).x
              + pressure.read(bounded(q + int2(0, -1), w, h)).x + pressure.read(bounded(q + int2(0, 1), w, h)).x;
    output.write(float4((sum + divergence.read(p).x) * 0.25, 0, 0, 0), p);
}

kernel void fluidGradient(texture2d<float, access::read> pressure [[texture(0)]],
                          texture2d<float, access::read> velocity [[texture(1)]],
                          texture2d<float, access::write> output [[texture(2)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    int2 q = int2(p); uint w = output.get_width(), h = output.get_height();
    float l = pressure.read(bounded(q + int2(-1, 0), w, h)).x;
    float r = pressure.read(bounded(q + int2(1, 0), w, h)).x;
    float b = pressure.read(bounded(q + int2(0, -1), w, h)).x;
    float t = pressure.read(bounded(q + int2(0, 1), w, h)).x;
    output.write(float4(velocity.read(p).xy - float2(r - l, t - b) * (0.5 * float(w)), 0, 0), p);
}

kernel void fluidCurl(texture2d<float, access::read> velocity [[texture(0)]],
                      texture2d<float, access::write> output [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    int2 q = int2(p); uint w = output.get_width(), h = output.get_height();
    float l = velocity.read(bounded(q + int2(-1, 0), w, h)).y;
    float r = velocity.read(bounded(q + int2(1, 0), w, h)).y;
    float b = velocity.read(bounded(q + int2(0, -1), w, h)).x;
    float t = velocity.read(bounded(q + int2(0, 1), w, h)).x;
    output.write(float4(0.5 * (r - l - t + b), 0, 0, 0), p);
}

kernel void fluidConfinement(texture2d<float, access::read> velocity [[texture(0)]],
                             texture2d<float, access::read> curl [[texture(1)]],
                             texture2d<float, access::write> output [[texture(2)]],
                             constant FluidParams &params [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    int2 q = int2(p); uint w = output.get_width(), h = output.get_height();
    float l = abs(curl.read(bounded(q + int2(-1, 0), w, h)).x);
    float r = abs(curl.read(bounded(q + int2(1, 0), w, h)).x);
    float b = abs(curl.read(bounded(q + int2(0, -1), w, h)).x);
    float t = abs(curl.read(bounded(q + int2(0, 1), w, h)).x);
    float2 force = 0.5 * float2(t - b, r - l);
    force *= rsqrt(max(2.4414e-4, dot(force, force)));
    force *= float2(1, -1) * curl.read(p).x * (0.035 * params.vorticity * float(w) * params.dt);
    output.write(float4(velocity.read(p).xy + force, 0, 0), p);
}

struct VertexOut { float4 position [[position]]; float2 uv; };
vertex VertexOut fluidVertex(uint id [[vertex_id]]) {
    float2 positions[] = {float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1)};
    VertexOut result;
    result.position = float4(positions[id], 0, 1);
    result.uv = (positions[id] + 1.0) * 0.5;
    return result;
}
fragment float4 fluidFragment(VertexOut in [[stage_in]], texture2d<float> field [[texture(0)]],
                              texture2d<float> background [[texture(1)]], texture2d<float> fire [[texture(2)]],
                              constant FluidParams &params [[buffer(0)]]) {
    float2 uv = mix(float2(1.0 / 128.0), float2(1.0 - 1.0 / 128.0), in.uv);
    float4 value = field.sample(linearSampler, uv);
    if (params.kind == 0) {
        if (params.reaction > 0) value = fire.sample(linearSampler, float2(value.w, 0.5));
    } else {
        value = clamp(0.5 + 0.5 * params.vorticity * value, 0.0, 1.0);
    }
    value = clamp(value, 0.0, 1.0);
    float4 bg = background.sample(linearSampler, float2(uv.x, 1.0 - uv.y));
    return mix(bg, value, value.a);
}
