#include <metal_stdlib>
using namespace metal;

struct BottleUniforms {
    float2 resolution;
    float2 gravity;
    float time;
    float waveStrength;
};

struct SolverParams {
    float dt;
    float2 gravity;
    float viscosityAlpha;
    float viscosityBeta;
};

struct LevelSetParams {
    float dt;
    float2 gravity;
    float cellSize;
    float temporalSmoothing;
    float hydrostaticRelaxation;
};

struct VertexOut {
    float4 position [[position]];
};

constant sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

float roundedBox(float2 p, float2 halfSize, float radius) {
    float2 q = abs(p) - halfSize + radius;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - radius;
}

float smoothUnion(float a, float b, float k) {
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

float2 bottlePoint(float2 uv) {
    return float2(-0.25 + uv.x * 0.5, -0.36 + uv.y * 0.715);
}

float bottleDistance(float2 p) {
    float body = roundedBox(p - float2(0, -0.035), float2(0.24, 0.315), 0.075);
    float neck = roundedBox(p - float2(0, 0.285), float2(0.105, 0.105), 0.025);
    return smoothUnion(body, neck, 0.08);
}

bool insideBottle(float2 uv) {
    float2 p = bottlePoint(uv);
    return bottleDistance(p) < -0.006 && p.y < 0.355;
}

inline bool outside(uint2 p, texture2d<float, access::write> output) {
    return p.x >= output.get_width() || p.y >= output.get_height();
}

inline uint2 bounded(int2 p, uint width, uint height) {
    return uint2(clamp(p, int2(0), int2(int(width) - 1, int(height) - 1)));
}

inline bool solidCell(int2 p, uint width, uint height) {
    if (p.x < 0 || p.y < 0 || p.x >= int(width) || p.y >= int(height)) return true;
    return !insideBottle((float2(p) + 0.5) / float2(width, height));
}

kernel void fluidClear(texture2d<float, access::write> output [[texture(0)]], uint2 p [[thread_position_in_grid]]) {
    if (!outside(p, output)) output.write(float4(0), p);
}

kernel void fluidInitialize(texture2d<float, access::write> output [[texture(0)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    float2 uv = (float2(p) + 0.5) / float2(output.get_width(), output.get_height());
    if (!insideBottle(uv)) {
        output.write(float4(0), p);
        return;
    }
    float y = bottlePoint(uv).y;
    float water = 1.0 - smoothstep(-0.041, -0.029, y);
    output.write(float4(0, 0, water, 0), p);
}

kernel void fluidAdvect(texture2d<float> input [[texture(0)]],
                        texture2d<float, access::write> output [[texture(1)]],
                        constant SolverParams &params [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    uint width = output.get_width(), height = output.get_height();
    float2 size = float2(width, height);
    float2 uv = (float2(p) + 0.5) / size;
    if (!insideBottle(uv)) {
        output.write(float4(0), p);
        return;
    }
    float4 current = input.sample(linearSampler, uv);
    float2 backtrace = clamp(uv - params.dt * current.xy, 0.5 / size, 1.0 - 0.5 / size);
    if (!insideBottle(backtrace)) backtrace = uv;
    float4 advected = input.sample(linearSampler, backtrace);
    float wet = max(current.z, advected.z);
    float2 velocity = wet > 0.01 ? advected.xy + params.gravity * params.dt : float2(0);
    output.write(float4(velocity, clamp(advected.z, 0.0, 1.0), 0), p);
}

kernel void fluidDiffuse(texture2d<float, access::read> source [[texture(0)]],
                         texture2d<float, access::read> current [[texture(1)]],
                         texture2d<float, access::write> output [[texture(2)]],
                         constant SolverParams &params [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    uint width = output.get_width(), height = output.get_height();
    int2 q = int2(p);
    if (solidCell(q, width, height)) {
        output.write(float4(0), p);
        return;
    }
    float4 center = current.read(p);
    if (source.read(p).z < 0.01) {
        output.write(float4(0, 0, source.read(p).z, 0), p);
        return;
    }
    float2 neighbors = float2(0);
    const int2 offsets[] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    for (uint i = 0; i < 4; ++i) {
        int2 neighbor = q + offsets[i];
        float2 value = solidCell(neighbor, width, height)
            ? -center.xy
            : current.read(bounded(neighbor, width, height)).xy;
        neighbors += value;
    }
    float2 value = (neighbors + params.viscosityAlpha * source.read(p).xy) / params.viscosityBeta;
    output.write(float4(value, source.read(p).z, 0), p);
}

kernel void fluidDivergence(texture2d<float, access::read> state [[texture(0)]],
                            texture2d<float, access::write> output [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    uint width = output.get_width(), height = output.get_height();
    int2 q = int2(p);
    float4 center = state.read(p);
    if (solidCell(q, width, height) || center.z < 0.01) {
        output.write(float4(0), p);
        return;
    }
    int2 leftCell = q + int2(-1, 0), rightCell = q + int2(1, 0);
    int2 bottomCell = q + int2(0, -1), topCell = q + int2(0, 1);
    float left = solidCell(leftCell, width, height) ? center.x : state.read(bounded(leftCell, width, height)).x;
    float right = solidCell(rightCell, width, height) ? center.x : state.read(bounded(rightCell, width, height)).x;
    float bottom = solidCell(bottomCell, width, height) ? center.y : state.read(bounded(bottomCell, width, height)).y;
    float top = solidCell(topCell, width, height) ? center.y : state.read(bounded(topCell, width, height)).y;
    output.write(float4(0.5 * (right - left + top - bottom), 0, 0, 0), p);
}

kernel void fluidJacobi(texture2d<float, access::read> pressure [[texture(0)]],
                        texture2d<float, access::read> divergence [[texture(1)]],
                        texture2d<float, access::read> state [[texture(2)]],
                        texture2d<float, access::write> output [[texture(3)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    uint width = output.get_width(), height = output.get_height();
    int2 q = int2(p);
    if (solidCell(q, width, height) || state.read(p).z < 0.01) {
        output.write(float4(0), p);
        return;
    }
    float center = pressure.read(p).x;
    float sum = 0;
    const int2 offsets[] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    for (uint i = 0; i < 4; ++i) {
        int2 neighbor = q + offsets[i];
        if (solidCell(neighbor, width, height)) {
            sum += center;
        } else if (state.read(bounded(neighbor, width, height)).z > 0.01) {
            sum += pressure.read(bounded(neighbor, width, height)).x;
        }
    }
    float cellSize = 1.0 / float(width);
    output.write(float4((sum - divergence.read(p).x * cellSize * cellSize) * 0.25, 0, 0, 0), p);
}

kernel void fluidProject(texture2d<float, access::read> pressure [[texture(0)]],
                         texture2d<float, access::read> state [[texture(1)]],
                         texture2d<float, access::write> output [[texture(2)]], uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    uint width = output.get_width(), height = output.get_height();
    int2 q = int2(p);
    float4 center = state.read(p);
    if (solidCell(q, width, height) || center.z < 0.01) {
        output.write(float4(0, 0, center.z, 0), p);
        return;
    }
    const int2 offsets[] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    float values[4];
    for (uint i = 0; i < 4; ++i) {
        int2 neighbor = q + offsets[i];
        values[i] = solidCell(neighbor, width, height)
            ? pressure.read(p).x
            : (state.read(bounded(neighbor, width, height)).z > 0.01
                ? pressure.read(bounded(neighbor, width, height)).x : 0.0);
    }
    float2 gradient = 0.5 * float(width) * float2(values[1] - values[0], values[3] - values[2]);
    float2 velocity = center.xy - gradient;
    if (solidCell(q + int2(-1, 0), width, height) || solidCell(q + int2(1, 0), width, height)) velocity.x = 0;
    if (solidCell(q + int2(0, -1), width, height) || solidCell(q + int2(0, 1), width, height)) velocity.y = 0;
    output.write(float4(velocity, center.z, 0), p);
}

kernel void levelSetInitialize(
    texture2d<float, access::write> output [[texture(0)]],
    device atomic_uint *stats [[buffer(0)]],
    uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    float2 uv = (float2(p) + 0.5) / float2(output.get_width(), output.get_height());
    bool inside = insideBottle(uv);
    float phi = inside ? -bottlePoint(uv).y - 0.035 : -0.01;
    output.write(float4(phi, 0, 0, 0), p);
    if (inside && phi > 0) {
        atomic_fetch_add_explicit(&stats[0], 1, memory_order_relaxed);
    }
}

kernel void levelSetAdvect(
    texture2d<float> flowTexture [[texture(0)]],
    texture2d<float> levelSet [[texture(1)]],
    texture2d<float, access::write> output [[texture(2)]],
    constant LevelSetParams &params [[buffer(0)]],
    uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    uint width = output.get_width(), height = output.get_height();
    float2 uv = (float2(p) + 0.5) / float2(width, height);
    float2 velocity = flowTexture.sample(linearSampler, uv).xy;
    float2 backtrace = clamp(uv - velocity * params.dt * 0.65, 0.5 / float2(width, height), 1.0 - 0.5 / float2(width, height));
    if (!insideBottle(backtrace)) backtrace = uv;
    float transported = levelSet.sample(linearSampler, backtrace).x;
    float hydrostatic = dot(bottlePoint(uv) - float2(0, -0.035), params.gravity);
    float restored = mix(transported, hydrostatic, params.hydrostaticRelaxation);
    float temporallySmoothed = mix(restored, levelSet.sample(linearSampler, uv).x, params.temporalSmoothing);
    output.write(float4(temporallySmoothed, 0, 0, 0), p);
}

kernel void levelSetReinitialize(
    texture2d<float> input [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant LevelSetParams &params [[buffer(0)]],
    uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    uint width = output.get_width(), height = output.get_height();
    float2 uv = (float2(p) + 0.5) / float2(width, height);
    float center = input.read(p).x;
    if (!insideBottle(uv)) {
        output.write(float4(-max(abs(center), params.cellSize), 0, 0, 0), p);
        return;
    }

    int2 cell = int2(p);
    float left = input.read(bounded(cell + int2(-1, 0), width, height)).x;
    float right = input.read(bounded(cell + int2(1, 0), width, height)).x;
    float bottom = input.read(bounded(cell + int2(0, -1), width, height)).x;
    float top = input.read(bounded(cell + int2(0, 1), width, height)).x;
    float dxLeft = (center - left) / 0.00390625;
    float dxRight = (right - center) / 0.00390625;
    float dyBottom = (center - bottom) / 0.00558594;
    float dyTop = (top - center) / 0.00558594;
    float signValue = center / sqrt(center * center + params.cellSize * params.cellSize);
    float gradientSquared;
    if (signValue >= 0) {
        gradientSquared = max(max(dxLeft, 0.0) * max(dxLeft, 0.0), min(dxRight, 0.0) * min(dxRight, 0.0))
                        + max(max(dyBottom, 0.0) * max(dyBottom, 0.0), min(dyTop, 0.0) * min(dyTop, 0.0));
    } else {
        gradientSquared = max(min(dxLeft, 0.0) * min(dxLeft, 0.0), max(dxRight, 0.0) * max(dxRight, 0.0))
                        + max(min(dyBottom, 0.0) * min(dyBottom, 0.0), max(dyTop, 0.0) * max(dyTop, 0.0));
    }
    float updated = center + 0.2 * params.cellSize * signValue * (1.0 - sqrt(gradientSquared));
    output.write(float4(updated, 0, 0, 0), p);
}

kernel void levelSetClearStats(device atomic_uint *stats [[buffer(0)]], uint id [[thread_position_in_grid]]) {
    if (id < 2) atomic_store_explicit(&stats[id + 1], 0, memory_order_relaxed);
}

kernel void levelSetMeasure(
    texture2d<float> levelSet [[texture(0)]],
    device atomic_uint *stats [[buffer(0)]],
    uint2 p [[thread_position_in_grid]]) {
    if (p.x >= levelSet.get_width() || p.y >= levelSet.get_height()) return;
    float2 uv = (float2(p) + 0.5) / float2(levelSet.get_width(), levelSet.get_height());
    if (!insideBottle(uv)) return;
    float phi = levelSet.read(p).x;
    if (phi > 0) atomic_fetch_add_explicit(&stats[1], 1, memory_order_relaxed);
    if (abs(phi) < 0.005) atomic_fetch_add_explicit(&stats[2], 1, memory_order_relaxed);
}

kernel void levelSetCorrectVolume(
    texture2d<float> input [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    device atomic_uint *stats [[buffer(0)]],
    constant LevelSetParams &params [[buffer(1)]],
    uint2 p [[thread_position_in_grid]]) {
    if (outside(p, output)) return;
    float targetCount = float(atomic_load_explicit(&stats[0], memory_order_relaxed));
    float currentCount = float(atomic_load_explicit(&stats[1], memory_order_relaxed));
    float interfaceCount = max(float(atomic_load_explicit(&stats[2], memory_order_relaxed)), 1.0);
    float offset = clamp((currentCount - targetCount) / interfaceCount * params.cellSize, -0.01, 0.01);
    output.write(float4(input.read(p).x - offset, 0, 0, 0), p);
}

struct SplashParticle {
    float2 position;
    float2 velocity;
    float age;
    float lifetime;
    float radius;
    float kind;
};

struct ParticleParams {
    float dt;
    float2 gravity;
    float time;
    float spawnEnergy;
};

inline float particleBottleDistance(float2 p) {
    return max(bottleDistance(p), p.y - 0.355);
}

kernel void updateSplashParticles(
    const device SplashParticle *input [[buffer(0)]],
    device SplashParticle *output [[buffer(1)]],
    texture2d<float> flowTexture [[texture(0)]],
    texture2d<float> levelSetTexture [[texture(1)]],
    constant ParticleParams &params [[buffer(2)]],
    uint id [[thread_position_in_grid]]) {
    if (id >= 64) return;
    SplashParticle particle = input[id];
    float2 tangent = float2(-params.gravity.y, params.gravity.x);
    if (particle.age >= particle.lifetime) {
        float seed = float(id) * 17.17 + params.time * 2.3;
        float randomA = fract(sin(seed * 12.9898) * 43758.5453);
        float randomB = fract(sin(seed * 78.233) * 12345.6789);
        float side = (id % 2 == 0) ? -1.0 : 1.0;
        float2 candidate = float2(0, -0.035) + tangent * side * 0.195
                         + tangent * (randomA - 0.5) * 0.018;
        float2 candidateUV = clamp((candidate - float2(-0.25, -0.36)) / float2(0.5, 0.715), 0.005, 0.995);
        float phi = levelSetTexture.sample(linearSampler, candidateUV).x;
        float2 texel = 1.0 / float2(levelSetTexture.get_width(), levelSetTexture.get_height());
        float phiLeft = levelSetTexture.sample(linearSampler, candidateUV - float2(texel.x, 0)).x;
        float phiRight = levelSetTexture.sample(linearSampler, candidateUV + float2(texel.x, 0)).x;
        float phiBottom = levelSetTexture.sample(linearSampler, candidateUV - float2(0, texel.y)).x;
        float phiTop = levelSetTexture.sample(linearSampler, candidateUV + float2(0, texel.y)).x;
        float2 surfaceNormal = normalize(float2((phiRight - phiLeft) / 0.0078125,
                                                (phiTop - phiBottom) / 0.01117188));
        candidate -= surfaceNormal * clamp(phi, -0.05, 0.05);
        candidateUV = clamp((candidate - float2(-0.25, -0.36)) / float2(0.5, 0.715), 0.005, 0.995);
        phi = levelSetTexture.sample(linearSampler, candidateUV).x;
        phiLeft = levelSetTexture.sample(linearSampler, candidateUV - float2(texel.x, 0)).x;
        phiRight = levelSetTexture.sample(linearSampler, candidateUV + float2(texel.x, 0)).x;
        phiBottom = levelSetTexture.sample(linearSampler, candidateUV - float2(0, texel.y)).x;
        phiTop = levelSetTexture.sample(linearSampler, candidateUV + float2(0, texel.y)).x;
        float2 gridVelocity = flowTexture.sample(linearSampler, candidateUV).xy;
        float curvature = abs((phiLeft + phiRight - 2.0 * phi) / (0.00390625 * 0.00390625)
                            + (phiBottom + phiTop - 2.0 * phi) / (0.00558594 * 0.00558594));
        float nearSurface = exp(-abs(phi) * 40.0);
        float unresolvedEnergy = nearSurface * max(smoothstep(14.0, 34.0, curvature),
                                                     smoothstep(0.05, 0.20, length(gridVelocity)));
        float energy = max(params.spawnEnergy, unresolvedEnergy);
        if (energy < 0.06 || randomA > energy * 0.045) {
            output[id] = particle;
            return;
        }
        bool bubble = unresolvedEnergy > 0.12 && randomB < unresolvedEnergy * 0.35;
        particle.kind = bubble ? 1.0 : 0.0;
        particle.position = bubble
            ? candidate + params.gravity * (0.008 + randomB * 0.018)
            : candidate - params.gravity * (0.003 + randomB * 0.008);
        particle.velocity = bubble
            ? gridVelocity * 0.35
            : tangent * side * (0.04 + energy * 0.08) - params.gravity * (0.12 + energy * 0.28);
        particle.age = 0;
        particle.lifetime = bubble ? 1.0 + randomB * 0.8 : 0.35 + randomB * 0.45;
        particle.radius = bubble ? 0.0025 + randomA * 0.002 : 0.0015 + randomA * 0.0015;
    }

    float2 uv = clamp((particle.position - float2(-0.25, -0.36)) / float2(0.5, 0.715), 0.005, 0.995);
    float2 gridVelocity = flowTexture.sample(linearSampler, uv).xy;
    float supportRadius = 0.035;
    float density = 0;
    for (uint j = 0; j < 64; ++j) {
        if (j == id) continue;
        SplashParticle neighbor = input[j];
        if (neighbor.age >= neighbor.lifetime) continue;
        float distance = length(particle.position - neighbor.position);
        if (distance < supportRadius) {
            float weight = 1.0 - distance / supportRadius;
            density += weight * weight;
        }
    }
    float pressure = max(density - 1.5, 0.0) * 0.08;
    float2 pressureForce = float2(0);
    float2 viscosityForce = float2(0);
    for (uint j = 0; j < 64; ++j) {
        if (j == id) continue;
        SplashParticle neighbor = input[j];
        if (neighbor.age >= neighbor.lifetime) continue;
        float2 delta = particle.position - neighbor.position;
        float distance = length(delta);
        if (distance > 0.0001 && distance < supportRadius) {
            float weight = 1.0 - distance / supportRadius;
            pressureForce -= (delta / distance) * pressure * weight * 0.18;
            viscosityForce += (neighbor.velocity - particle.velocity) * weight * 0.45;
        }
    }

    float2 bodyForce = particle.kind > 0.5 ? -params.gravity * 0.45 : params.gravity * 0.22;
    particle.velocity += (bodyForce + pressureForce + viscosityForce
                        + (gridVelocity - particle.velocity) * 0.8) * params.dt;
    particle.position += particle.velocity * params.dt;

    float wallDistance = particleBottleDistance(particle.position);
    if (wallDistance > -particle.radius) {
        float epsilon = 0.001;
        float2 normal = normalize(float2(
            particleBottleDistance(particle.position + float2(epsilon, 0))
                - particleBottleDistance(particle.position - float2(epsilon, 0)),
            particleBottleDistance(particle.position + float2(0, epsilon))
                - particleBottleDistance(particle.position - float2(0, epsilon))));
        particle.position -= normal * (wallDistance + particle.radius);
        float normalSpeed = dot(particle.velocity, normal);
        if (normalSpeed > 0) particle.velocity -= normal * (1.45 * normalSpeed);
        particle.velocity *= 0.72;
    }
    particle.age += params.dt;
    output[id] = particle;
}

vertex VertexOut bottleVertex(uint id [[vertex_id]]) {
    const float2 positions[] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    return { float4(positions[id], 0, 1) };
}

fragment float4 bottleFragment(VertexOut in [[stage_in]], texture2d<float> flowTexture [[texture(0)]],
                               texture2d<float> levelSetTexture [[texture(1)]],
                               constant BottleUniforms &u [[buffer(0)]]) {
    float2 p = (in.position.xy - u.resolution * 0.5) / u.resolution.y;
    p.y = -p.y;
    float aa = max(fwidth(p.x), 0.0005);

    float glow = exp(-length(p - float2(0, 0.05)) * 3.0);
    float3 color = mix(float3(0.015, 0.04, 0.10), float3(0.04, 0.20, 0.25), glow);
    color += float3(0.015, 0.025, 0.03) * (p.y + 0.5);

    float bottle = bottleDistance(p);
    float inside = 1.0 - smoothstep(-aa, aa, bottle + 0.010);
    float glass = 1.0 - smoothstep(-aa, aa, bottle);

    float2 tangent = float2(-u.gravity.y, u.gravity.x);
    float2 flowUV = clamp((p - float2(-0.25, -0.36)) / float2(0.5, 0.715), 0.005, 0.995);
    float4 fluid = flowTexture.sample(linearSampler, flowUV);
    float2 flow = fluid.xy;
    float depth = dot(p - float2(0, -0.035), u.gravity);
    float levelSetPhi = levelSetTexture.sample(linearSampler, flowUV).x;
    float along = dot(p, tangent);
    float slowWave = sin(along * 10.0 + u.time * 1.3);
    float shortWave = sin(along * 17.0 - u.time * 0.9);
    float wave = u.waveStrength * (0.78 * slowWave + 0.22 * shortWave);
    wave += clamp(dot(flow, tangent) * 0.035 + dot(flow, u.gravity) * 0.018, -0.004, 0.004);
    float sideBand = exp(-abs(abs(p.x) - 0.215) * 75.0);
    float sideImpact = sideBand * sin(u.time * 7.0 + p.y * 16.0);
    float impactEnergy = clamp((u.waveStrength - 0.002) / 0.014, 0.0, 1.0);
    float splashPulse = 0.35 + 0.65 * pow(max(sin(u.time * 6.0 + p.y * 12.0), 0.0), 2.0);
    float splashContact = exp(-abs(levelSetPhi) * 36.0);
    float sideSplash = sideBand * impactEnergy * splashPulse * splashContact;
    wave += sideImpact * u.waveStrength * 0.08 + sideSplash * 0.010;
    wave = clamp(wave, -0.012, 0.018);
    float water = smoothstep(-aa, aa, levelSetPhi + wave);
    float waveSlope = u.waveStrength * (0.78 * 10.0 * cos(along * 10.0 + u.time * 1.3)
                                       + 0.22 * 17.0 * cos(along * 17.0 - u.time * 0.9));
    float2 levelSetNormal = normalize(float2(dfdx(levelSetPhi), -dfdy(levelSetPhi)));
    float2 surfaceNormal = normalize(levelSetNormal + tangent * waveSlope);

    float3 airColor = float3(0.06, 0.13, 0.20) + glow * float3(0.035, 0.06, 0.08);
    float3 waterColor = mix(float3(0.08, 0.68, 0.76), float3(0.012, 0.10, 0.28), clamp(levelSetPhi * 3.0, 0.0, 1.0));
    float surfaceBand = exp(-abs(levelSetPhi + wave) * 240.0);
    float2 lightDirection = normalize(float2(0.25, -0.97));
    float reflection = pow(max(dot(surfaceNormal, lightDirection), 0.0), 12.0);
    waterColor += surfaceBand * (0.12 + reflection * 0.48) * float3(0.78, 0.91, 0.91);

    float bubbleRim = 0.0;
    float bubbleHighlights = 0.0;
    float bubbleInteriors = 0.0;
    for (int i = 0; i < 8; ++i) {
        float seed = float(i);
        float x = sin(seed * 71.3) * 0.18;
        float y = fmod(seed * 0.173 + u.time * (0.022 + seed * 0.0007), 0.52) - 0.30;
        float2 center = tangent * x - u.gravity * y;
        float2 bubbleUV = clamp((center - float2(-0.25, -0.36)) / float2(0.5, 0.715), 0.005, 0.995);
        center += flowTexture.sample(linearSampler, bubbleUV).xy * 0.035;
        float radius = 0.0035 + 0.0025 * fract(seed * 0.37);
        float bubbleDistance = length((p - center) / float2(0.82, 1.0));
        bubbleRim += exp(-abs(bubbleDistance - radius) * 650.0);
        bubbleInteriors += 1.0 - smoothstep(radius * 0.65, radius, bubbleDistance);
        float2 glintCenter = center + float2(-radius * 0.28, radius * 0.30);
        bubbleHighlights += exp(-length(p - glintCenter) * 900.0);
    }
    waterColor += bubbleInteriors * float3(0.018, 0.055, 0.075);
    waterColor += bubbleRim * float3(0.10, 0.22, 0.26);
    waterColor += bubbleHighlights * float3(0.42, 0.67, 0.74);
    color = mix(color, mix(airColor, waterColor, water), inside);

    color += water * sideSplash * float3(0.24, 0.47, 0.50);

    float rim = glass * (1.0 - inside);
    color = mix(color, float3(0.52, 0.79, 0.78), rim * 0.75);
    float highlight = exp(-abs(p.x + 0.205) * 85.0) * smoothstep(-0.31, -0.21, p.y) * (1.0 - smoothstep(0.14, 0.25, p.y));
    color += highlight * inside * float3(0.12, 0.18, 0.17);
    float cap = roundedBox(p - float2(0, 0.382), float2(0.118, 0.025), 0.009);
    float capMask = 1.0 - smoothstep(-aa, aa, cap);
    float capLight = smoothstep(-0.025, 0.025, p.y - 0.382);
    color = mix(color, mix(float3(0.17, 0.31, 0.31), float3(0.56, 0.72, 0.67), capLight), capMask);
    return float4(color, 1.0);
}

struct ParticleVertexOut {
    float4 position [[position]];
    float pointSize [[point_size]];
    float ageRatio;
    float kind;
};

vertex ParticleVertexOut splashParticleVertex(
    uint id [[vertex_id]],
    const device SplashParticle *particles [[buffer(0)]],
    constant BottleUniforms &u [[buffer(1)]]) {
    SplashParticle particle = particles[id];
    ParticleVertexOut result;
    float2 clipPosition = float2(particle.position.x * 2.0 * u.resolution.y / u.resolution.x,
                                 particle.position.y * 2.0);
    bool active = particle.age < particle.lifetime;
    result.position = active ? float4(clipPosition, 0, 1) : float4(2, 2, 0, 1);
    result.pointSize = active ? particle.radius * 2.0 * u.resolution.y : 0.0;
    result.ageRatio = active ? particle.age / particle.lifetime : 1.0;
    result.kind = particle.kind;
    return result;
}

fragment float4 splashParticleFragment(ParticleVertexOut in [[stage_in]], float2 pointCoordinate [[point_coord]]) {
    float2 p = pointCoordinate * 2.0 - 1.0;
    float radius = length(p);
    if (radius > 1.0) discard_fragment();
    if (in.kind > 0.5) {
        float bubbleRim = exp(-abs(radius - 0.72) * 18.0);
        float bubbleGlint = exp(-length(p - float2(-0.3, -0.35)) * 10.0);
        float bubbleAlpha = (0.10 + 0.48 * bubbleRim + 0.32 * bubbleGlint) * (1.0 - in.ageRatio * 0.55);
        float3 bubbleColor = mix(float3(0.10, 0.55, 0.66), float3(0.80, 0.97, 1.0), bubbleGlint);
        return float4(bubbleColor, bubbleAlpha);
    }
    float rim = exp(-abs(radius - 0.72) * 9.0);
    float highlight = exp(-length(p - float2(-0.3, -0.35)) * 8.0);
    float alpha = (0.18 + 0.35 * rim + 0.65 * highlight) * (1.0 - in.ageRatio * 0.45);
    float3 color = mix(float3(0.10, 0.60, 0.72), float3(0.78, 0.97, 1.0), highlight);
    return float4(color, alpha);
}
