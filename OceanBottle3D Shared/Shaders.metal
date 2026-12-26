#include <metal_stdlib>
using namespace metal;

struct SimParams {
    float4 dtCell;
    float4 gravity;
    float4 domain;
    float4 misc;
};

struct RenderParams {
    float4 viewport;
    float4 gravityTime;
    float4 water;
    float4 reflectionLight;
};

constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler nearestSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
constant float simulationBoundaryInset = 0.004;
constant float bottleCornerRadius = 0.018;
inline uint gridSize(constant SimParams &p) { return uint(p.domain.w); }
inline float3 cellUV(uint3 id, uint n) { return (float3(id) + 0.5) / float(n); }
inline float3 cellWorld(uint3 id, constant SimParams &p) {
    return p.domain.xyz + (float3(id) + 0.5) * p.dtCell.yzw;
}
inline float3 worldUV(float3 world, constant SimParams &p) {
    return (world - p.domain.xyz) / (p.dtCell.yzw * p.domain.w);
}
inline uint3 clampCell(int3 id, uint n) {
    return uint3(clamp(id, int3(0), int3(n - 1)));
}
inline float roundedBox(float3 p, float3 halfSize, float radius) {
    float3 q = abs(p) - halfSize + radius;
    return length(max(q, 0.0)) + min(max(q.x, max(q.y, q.z)), 0.0) - radius;
}
inline float3 simulationHalfSize(constant SimParams &p) {
    return p.dtCell.yzw * p.domain.w * (0.215 / 0.48);
}
inline float bottleDistance(float3 point, float3 halfSize) {
    return roundedBox(point, halfSize, bottleCornerRadius);
}
inline float simulationBoundaryDistance(float3 point, float3 halfSize) {
    return bottleDistance(point, halfSize) + simulationBoundaryInset;
}
inline bool inBottle(float3 point, constant SimParams &p) {
    return simulationBoundaryDistance(point, simulationHalfSize(p)) < 0.0;
}
inline float phiAt(texture3d<float, access::sample> phi, uint3 id, uint n) {
    return phi.sample(nearestSampler, cellUV(id, n)).x;
}
inline float3 velocityAt(texture3d<float, access::sample> velocity, uint3 id, uint n) {
    return velocity.sample(nearestSampler, cellUV(id, n)).xyz;
}
// Each component is stored on the lower face of its corresponding cell.
inline int3 axisOffset(uint axis) {
    return axis == 0 ? int3(1, 0, 0) : (axis == 1 ? int3(0, 1, 0) : int3(0, 0, 1));
}
inline bool solidCell(int3 id, constant SimParams &p) {
    int n = int(gridSize(p));
    return any(id < 0) || any(id >= n) || !inBottle(cellWorld(uint3(id), p), p);
}
inline bool liquidCell(texture3d<float, access::sample> phi, int3 id, constant SimParams &p) {
    return !solidCell(id, p) && phiAt(phi, uint3(id), gridSize(p)) > 0.0;
}
inline float3 sampleVelocity(texture3d<float, access::sample> velocity, float3 world, constant SimParams &p) {
    float3 uv = worldUV(world, p);
    float halfCell = 0.5 / p.domain.w;
    return float3(
        velocity.sample(linearSampler, uv + float3(halfCell, 0, 0)).x,
        velocity.sample(linearSampler, uv + float3(0, halfCell, 0)).y,
        velocity.sample(linearSampler, uv + float3(0, 0, halfCell)).z
    );
}
inline float samplePhiWorld(texture3d<float, access::sample> phi, float3 world, constant SimParams &p) {
    return phi.sample(linearSampler, clamp(worldUV(world, p), 0.0, 1.0)).x;
}
inline float reinitNeighbor(texture3d<float, access::sample> phi, int3 neighbor,
                            float center, constant SimParams &p) {
    return solidCell(neighbor, p) ? center : phiAt(phi, uint3(neighbor), gridSize(p));
}

kernel void initializeFields(texture3d<float, access::write> velocityOut [[texture(0)]],
                             texture3d<float, access::write> phiOut [[texture(1)]],
                             texture3d<float, access::write> pressureOut [[texture(2)]],
                             texture3d<float, access::write> divergenceOut [[texture(3)]],
                             constant SimParams &p [[buffer(0)]],
                             device atomic_uint *volumeStats [[buffer(1)]],
                             device float4 *particles [[buffer(2)]],
                             uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 world = cellWorld(id, p);
    bool inside = inBottle(world, p);
    float phi = -(world.y + simulationHalfSize(p).y * (0.07 / 0.215));
    velocityOut.write(float4(0.0), id);
    phiOut.write(float4(phi, 0.0, 0.0, 0.0), id);
    pressureOut.write(float4(0.0), id);
    divergenceOut.write(float4(0.0), id);
    uint cellIndex = id.x + n * (id.y + n * id.z);
    particles[cellIndex * 2] = float4(0.0);
    particles[cellIndex * 2 + 1] = float4(0.0);
    if (inside && phi > 0.0) {
        atomic_fetch_add_explicit(&volumeStats[0], 1, memory_order_relaxed);
    }
}

kernel void resizeFields(texture3d<float, access::read> velocityIn [[texture(0)]],
                         texture3d<float, access::write> velocityOut [[texture(1)]],
                         texture3d<float, access::write> pressureOut [[texture(2)]],
                         constant SimParams &p [[buffer(0)]],
                         device float4 *particles [[buffer(1)]],
                         uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float4 velocity = velocityIn.read(id);
    velocity.xy *= p.misc.xy;
    velocityOut.write(velocity, id);
    pressureOut.write(float4(0.0), id);
    uint base = (id.x + n * (id.y + n * id.z)) * 2;
    particles[base] = float4(0.0);
    particles[base + 1] = float4(0.0);
}

kernel void clearVolumeCounters(device atomic_uint *volumeStats [[buffer(0)]],
                                uint id [[thread_position_in_grid]]) {
    if (id == 0) {
        atomic_store_explicit(&volumeStats[1], 0, memory_order_relaxed);
        atomic_store_explicit(&volumeStats[2], 0, memory_order_relaxed);
    }
}

kernel void advectVelocity(texture3d<float, access::sample> velocityIn [[texture(0)]],
                           texture3d<float, access::sample> phi [[texture(1)]],
                           texture3d<float, access::write> velocityOut [[texture(2)]],
                           constant SimParams &p [[buffer(0)]],
                           uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 result = float3(0.0);
    for (uint axis = 0; axis < 3; ++axis) {
        int3 upper = int3(id);
        int3 lower = upper - axisOffset(axis);
        if (solidCell(lower, p) || solidCell(upper, p) ||
            !(liquidCell(phi, lower, p) || liquidCell(phi, upper, p))) continue;
        float3 face = cellWorld(id, p) - float3(axisOffset(axis)) * p.dtCell.yzw * 0.5;
        float3 v = sampleVelocity(velocityIn, face, p);
        float3 midpoint = face - 0.5 * p.dtCell.x * v;
        float3 back = face - p.dtCell.x * sampleVelocity(velocityIn, midpoint, p);
        result[axis] = sampleVelocity(velocityIn, back, p)[axis]
                     + p.gravity[axis] * p.gravity.w * p.dtCell.x;
    }
    velocityOut.write(float4(result, 0.0), id);
}

kernel void computeDivergence(texture3d<float, access::sample> velocity [[texture(0)]],
                              texture3d<float, access::sample> phi [[texture(1)]],
                              texture3d<float, access::write> divergenceOut [[texture(2)]],
                              constant SimParams &p [[buffer(0)]],
                              uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    if (!inBottle(cellWorld(id, p), p) || phiAt(phi, id, n) <= 0.0) {
        divergenceOut.write(float4(0.0), id);
        return;
    }
    float div = 0.0;
    for (uint axis = 0; axis < 3; ++axis) {
        uint3 next = uint3(int3(id) + axisOffset(axis));
        float lo = velocityAt(velocity, id, n)[axis];
        float hi = velocityAt(velocity, next, n)[axis];
        div += (hi - lo) / p.dtCell[axis + 1];
    }
    divergenceOut.write(float4(div, 0.0, 0.0, 0.0), id);
}

kernel void relaxPressure(texture3d<float, access::sample> pressure [[texture(0)]],
                          texture3d<float, access::sample> divergence [[texture(1)]],
                          texture3d<float, access::sample> phi [[texture(2)]],
                          texture3d<float, access::write> output [[texture(3)]],
                          constant SimParams &p [[buffer(0)]],
                          uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 world = cellWorld(id, p);
    if (!inBottle(world, p) || phiAt(phi, id, n) <= 0.0) {
        output.write(float4(0.0), id);
        return;
    }
    float weights[3] = {1.0 / (p.dtCell.y * p.dtCell.y), 1.0 / (p.dtCell.z * p.dtCell.z), 1.0 / (p.dtCell.w * p.dtCell.w)};
    float sum = 0.0;
    float denominator = 0.0;
    for (uint axis = 0; axis < 3; ++axis) {
        int3 offset = axis == 0 ? int3(1, 0, 0) : (axis == 1 ? int3(0, 1, 0) : int3(0, 0, 1));
        float weight = weights[axis];
        for (int sign = -1; sign <= 1; sign += 2) {
            uint3 neighbor = clampCell(int3(id) + sign * offset, n);
            float3 neighborWorld = cellWorld(neighbor, p);
            if (!inBottle(neighborWorld, p)) continue;
            denominator += weight;
            if (phiAt(phi, neighbor, n) > 0.0) {
                sum += weight * pressure.sample(nearestSampler, cellUV(neighbor, n)).x;
            }
        }
    }
    float value = denominator > 0.0 ? (sum - divergence.sample(nearestSampler, cellUV(id, n)).x / p.dtCell.x) / denominator : 0.0;
    output.write(float4(value, 0.0, 0.0, 0.0), id);
}

kernel void projectVelocity(texture3d<float, access::sample> velocity [[texture(0)]],
                            texture3d<float, access::sample> pressure [[texture(1)]],
                            texture3d<float, access::sample> phi [[texture(2)]],
                            texture3d<float, access::write> output [[texture(3)]],
                            constant SimParams &p [[buffer(0)]],
                            uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 result = float3(0.0);
    for (uint axis = 0; axis < 3; ++axis) {
        int3 upper = int3(id);
        int3 lower = upper - axisOffset(axis);
        if (solidCell(lower, p) || solidCell(upper, p)) continue;
        bool lowerLiquid = liquidCell(phi, lower, p);
        bool upperLiquid = liquidCell(phi, upper, p);
        if (!lowerLiquid && !upperLiquid) continue;
        float pLo = lowerLiquid ? pressure.sample(nearestSampler, cellUV(uint3(lower), n)).x : 0.0;
        float pHi = upperLiquid ? pressure.sample(nearestSampler, cellUV(uint3(upper), n)).x : 0.0;
        result[axis] = velocityAt(velocity, id, n)[axis]
                     - p.dtCell.x * (pHi - pLo) / p.dtCell[axis + 1];
    }
    output.write(float4(result, 0.0), id);
}

kernel void extrapolateVelocity(texture3d<float, access::sample> velocity [[texture(0)]],
                                texture3d<float, access::sample> phi [[texture(1)]],
                                texture3d<float, access::write> output [[texture(2)]],
                                constant SimParams &p [[buffer(0)]],
                                uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 result = float3(0.0);
    float band = max(p.dtCell.y, max(p.dtCell.z, p.dtCell.w));
    for (uint axis = 0; axis < 3; ++axis) {
        int3 upper = int3(id);
        int3 lower = upper - axisOffset(axis);
        if (solidCell(lower, p) || solidCell(upper, p)) continue;
        if (liquidCell(phi, lower, p) || liquidCell(phi, upper, p)) {
            result[axis] = velocityAt(velocity, id, n)[axis];
            continue;
        }
        float distance = max(phiAt(phi, uint3(lower), n), phiAt(phi, id, n));
        if (distance < -(p.misc.y + 1.0) * band) continue;
        float sum = 0.0;
        float count = 0.0;
        for (uint direction = 0; direction < 3; ++direction) {
            for (int sign = -1; sign <= 1; sign += 2) {
                int3 neighbor = upper + sign * axisOffset(direction);
                int3 neighborLower = neighbor - axisOffset(axis);
                if (solidCell(neighbor, p) || solidCell(neighborLower, p)) continue;
                float neighborPhi = max(phiAt(phi, uint3(neighbor), n),
                                        phiAt(phi, uint3(neighborLower), n));
                bool known = liquidCell(phi, neighbor, p) || liquidCell(phi, neighborLower, p)
                          || (neighborPhi >= -p.misc.y * band && neighborPhi > distance);
                if (known) {
                    sum += velocityAt(velocity, uint3(neighbor), n)[axis];
                    count += 1.0;
                }
            }
        }
        if (count > 0.0) result[axis] = sum / count;
    }
    output.write(float4(result, 0.0), id);
}

kernel void advectLevelSet(texture3d<float, access::sample> velocity [[texture(0)]],
                           texture3d<float, access::sample> phiIn [[texture(1)]],
                           texture3d<float, access::write> phiOut [[texture(2)]],
                           constant SimParams &p [[buffer(0)]],
                           uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 world = cellWorld(id, p);
    if (!inBottle(world, p)) {
        phiOut.write(float4(phiAt(phiIn, id, n), 0.0, 0.0, 0.0), id);
        return;
    }
    float3 v = sampleVelocity(velocity, world, p);
    float3 midpoint = world - 0.5 * p.dtCell.x * v;
    float3 back = world - p.dtCell.x * sampleVelocity(velocity, midpoint, p);
    phiOut.write(float4(samplePhiWorld(phiIn, back, p), 0.0, 0.0, 0.0), id);
}

kernel void advectSurfaceParticles(texture3d<float, access::sample> velocity [[texture(0)]],
                                   texture3d<float, access::sample> phi [[texture(1)]],
                                   constant SimParams &p [[buffer(0)]],
                                   device float4 *particles [[buffer(1)]],
                                   uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    uint cellIndex = id.x + n * (id.y + n * id.z);
    uint base = cellIndex * 2;
    float3 world = cellWorld(id, p);
    float h = min(p.dtCell.y, min(p.dtCell.z, p.dtCell.w));
    float band = 2.0 * h;
    float phiHere = samplePhiWorld(phi, world, p);
    for (uint side = 0; side < 2; ++side) {
        float4 particle = particles[base + side];
        if (particle.w > 0.0) {
            float3 v = sampleVelocity(velocity, particle.xyz, p);
            float3 midpoint = particle.xyz + 0.5 * p.dtCell.x * v;
            float3 movedPosition = particle.xyz + sampleVelocity(velocity, midpoint, p) * p.dtCell.x;
            float movedPhi = samplePhiWorld(phi, movedPosition, p);
            if (inBottle(movedPosition, p) && abs(movedPhi) < 3.0 * h &&
                all(abs(movedPosition - world) < p.dtCell.yzw)) {
                particle.xyz = movedPosition;
            } else {
                particle = float4(0.0);
            }
        }
        bool correctSide = side == 0 ? phiHere > 0.0 : phiHere < 0.0;
        if (particle.w == 0.0 && inBottle(world, p) && abs(phiHere) < band && correctSide) {
            particle = float4(world, clamp(abs(phiHere), 0.1 * h, 0.5 * h));
        }
        particles[base + side] = particle;
    }
}

kernel void correctLevelSetWithParticles(texture3d<float, access::sample> phiIn [[texture(0)]],
                                         texture3d<float, access::write> phiOut [[texture(1)]],
                                         constant SimParams &p [[buffer(0)]],
                                         device float4 *particles [[buffer(1)]],
                                         uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 world = cellWorld(id, p);
    float value = phiAt(phiIn, id, n);
    if (!inBottle(world, p)) {
        phiOut.write(float4(value, 0.0, 0.0, 0.0), id);
        return;
    }
    float h = min(p.dtCell.y, min(p.dtCell.z, p.dtCell.w));
    if (abs(value) < 3.0 * h) {
        float positive = value;
        float negative = value;
        for (int z = -1; z <= 1; ++z) {
            for (int y = -1; y <= 1; ++y) {
                for (int x = -1; x <= 1; ++x) {
                    int3 neighborCoord = int3(id) + int3(x, y, z);
                    if (any(neighborCoord < 0) || any(neighborCoord >= int(n))) continue;
                    uint3 neighbor = uint3(neighborCoord);
                    uint cellIndex = neighbor.x + n * (neighbor.y + n * neighbor.z);
                    for (uint side = 0; side < 2; ++side) {
                        float4 particle = particles[cellIndex * 2 + side];
                        if (particle.w <= 0.0) continue;
                        float particlePhi = samplePhiWorld(phiIn, particle.xyz, p);
                        bool escaped = side == 0 ? particlePhi < -particle.w : particlePhi > particle.w;
                        if (!escaped) continue;
                        float sphereValue = particle.w - length(world - particle.xyz);
                        if (side == 0) positive = max(positive, sphereValue);
                        else negative = min(negative, -sphereValue);
                    }
                    value = abs(positive) <= abs(negative) ? positive : negative;
                }
            }
        }
    }
    phiOut.write(float4(value, 0.0, 0.0, 0.0), id);
}

kernel void reinitializeLevelSet(texture3d<float, access::sample> phiIn [[texture(0)]],
                                 texture3d<float, access::write> phiOut [[texture(1)]],
                                 constant SimParams &p [[buffer(0)]],
                                 uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 world = cellWorld(id, p);
    float center = phiIn.sample(nearestSampler, cellUV(id, n)).x;
    if (!inBottle(world, p)) {
        phiOut.write(float4(center, 0.0, 0.0, 0.0), id);
        return;
    }
    float gradSquared = 0.0;
    for (uint axis = 0; axis < 3; ++axis) {
        int3 offset = axisOffset(axis);
        float backward = (center - reinitNeighbor(phiIn, int3(id) - offset, center, p)) / p.dtCell[axis + 1];
        float forward = (reinitNeighbor(phiIn, int3(id) + offset, center, p) - center) / p.dtCell[axis + 1];
        float a = center >= 0.0 ? max(backward, 0.0) : min(backward, 0.0);
        float b = center >= 0.0 ? min(forward, 0.0) : max(forward, 0.0);
        gradSquared += max(a * a, b * b);
    }
    float h = min(p.dtCell.y, min(p.dtCell.z, p.dtCell.w));
    float signValue = center / sqrt(center * center + h * h);
    float value = center - 0.22 * h * signValue * (sqrt(gradSquared) - 1.0);
    phiOut.write(float4(value, 0.0, 0.0, 0.0), id);
}

kernel void countVolume(texture3d<float, access::sample> phi [[texture(0)]],
                        constant SimParams &p [[buffer(0)]],
                        device atomic_uint *volumeStats [[buffer(1)]],
                        uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 world = cellWorld(id, p);
    if (!inBottle(world, p)) return;
    float value = phiAt(phi, id, n);
    if (value > 0.0) atomic_fetch_add_explicit(&volumeStats[1], 1, memory_order_relaxed);
    float band = 1.5 * (p.dtCell.y + p.dtCell.z + p.dtCell.w) / 3.0;
    if (abs(value) < band) atomic_fetch_add_explicit(&volumeStats[2], 1, memory_order_relaxed);
}

kernel void correctVolume(texture3d<float, access::sample> phiIn [[texture(0)]],
                          texture3d<float, access::write> phiOut [[texture(1)]],
                          constant SimParams &p [[buffer(0)]],
                          device atomic_uint *volumeStats [[buffer(1)]],
                          uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float3 world = cellWorld(id, p);
    float3 innerLimit = simulationHalfSize(p) - 2.0 * p.dtCell.yzw;
    float3 samplePoint = inBottle(world, p) ? world : clamp(world, -innerLimit, innerLimit);
    float value = samplePhiWorld(phiIn, samplePoint, p);
    uint target = atomic_load_explicit(&volumeStats[0], memory_order_relaxed);
    uint current = atomic_load_explicit(&volumeStats[1], memory_order_relaxed);
    uint surfaceCells = max(atomic_load_explicit(&volumeStats[2], memory_order_relaxed), 1u);
    float correction = clamp((float(int(target) - int(current)) / float(surfaceCells))
                              * (p.dtCell.y + p.dtCell.z + p.dtCell.w) / 3.0,
                              -0.004, 0.004);
    value += correction;
    phiOut.write(float4(value, 0.0, 0.0, 0.0), id);
}

kernel void smoothRenderLevelSet(texture3d<float, access::sample> phiIn [[texture(0)]],
                                 texture3d<float, access::write> phiOut [[texture(1)]],
                                 constant SimParams &p [[buffer(0)]],
                                 uint3 id [[thread_position_in_grid]]) {
    uint n = gridSize(p);
    if (any(id >= n)) return;
    float center = phiAt(phiIn, id, n);
    float sum = center * 0.4;
    for (uint axis = 0; axis < 3; ++axis) {
        int3 offset = axisOffset(axis);
        sum += 0.1 * phiAt(phiIn, clampCell(int3(id) - offset, n), n);
        sum += 0.1 * phiAt(phiIn, clampCell(int3(id) + offset, n), n);
    }
    phiOut.write(float4(sum, 0.0, 0.0, 0.0), id);
}

vertex float4 screenVertex(uint vertexID [[vertex_id]]) {
    float2 positions[3] = {float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)};
    return float4(positions[vertexID], 0.0, 1.0);
}

inline float sampleRenderPhi(texture3d<float, access::sample> phi, float3 world, float3 halfSize) {
    float3 domainSize = halfSize * (0.48 / 0.215);
    float3 uv = world / domainSize + 0.5;
    return phi.sample(linearSampler, uv).x;
}
inline float3 bottleNormal(float3 p, float3 halfSize) {
    float e = 0.0015;
    float3 g = float3(bottleDistance(p + float3(e, 0, 0), halfSize) - bottleDistance(p - float3(e, 0, 0), halfSize),
                       bottleDistance(p + float3(0, e, 0), halfSize) - bottleDistance(p - float3(0, e, 0), halfSize),
                       bottleDistance(p + float3(0, 0, e), halfSize) - bottleDistance(p - float3(0, 0, e), halfSize));
    return normalize(g);
}
inline float bottleEdge(float3 point, float3 halfSize) {
    float3 gap = halfSize - simulationBoundaryInset - abs(point);
    float secondGap = max(min(gap.x, gap.y), min(max(gap.x, gap.y), gap.z));
    float edge = bottleCornerRadius - simulationBoundaryInset;
    return 1.0 - smoothstep(edge - 0.007, edge - 0.002, secondGap);
}
inline float3 liquidNormal(texture3d<float, access::sample> phi, float3 p, float3 halfSize) {
    float e = 0.004;
    float3 g = float3(sampleRenderPhi(phi, p + float3(e, 0, 0), halfSize) - sampleRenderPhi(phi, p - float3(e, 0, 0), halfSize),
                       sampleRenderPhi(phi, p + float3(0, e, 0), halfSize) - sampleRenderPhi(phi, p - float3(0, e, 0), halfSize),
                       sampleRenderPhi(phi, p + float3(0, 0, e), halfSize) - sampleRenderPhi(phi, p - float3(0, 0, e), halfSize));
    return length(g) > 0.00001 ? -normalize(g) : float3(0.0, 1.0, 0.0);
}

inline float3 backgroundColor(texture2d<float, access::sample> camera, float2 uv,
                              constant RenderParams &params) {
    if (params.viewport.w <= 0.0) {
        return mix(float3(0.015, 0.055, 0.075), float3(0.008, 0.025, 0.045), clamp(uv.y, 0.0, 1.0));
    }
    float aspect = params.viewport.z;
    float cameraAspect = params.viewport.w;
    float2 scale = cameraAspect > aspect ? float2(aspect / cameraAspect, 1.0)
                                         : float2(1.0, cameraAspect / aspect);
    return camera.sample(linearSampler, (uv - 0.5) * scale + 0.5).rgb;
}

fragment float4 renderLiquid(float4 position [[position]],
                             texture3d<float, access::sample> phi [[texture(0)]],
                             texture2d<float, access::sample> camera [[texture(1)]],
                             constant RenderParams &params [[buffer(0)]]) {
    float2 size = params.viewport.xy;
    float aspect = params.viewport.z;
    float2 screenUV = position.xy / size;
    float2 ndc = float2((position.x / size.y) * 2.0 - aspect, 1.0 - (position.y / size.y) * 2.0);
    float3 halfSize = float3(params.water.zw, 0.215);
    bool expanded = params.water.y > 0.5;
    float surfaceInset = expanded ? 0.0 : simulationBoundaryInset;
    float3 eye = float3(0.0, 0.0, 1.38);
    float frontDistance = eye.z - (halfSize.z - surfaceInset);
    float cameraScale = max((halfSize.y - surfaceInset + 0.07) / frontDistance,
                            (halfSize.x - surfaceInset + 0.07) / (frontDistance * aspect));
    if (expanded) {
        cameraScale = halfSize.y / (eye.z + halfSize.z);
    }
    float3 ray = normalize(float3(ndc * cameraScale, -1.0));

    float entry = -1.0;
    float t = 0.0;
    for (int i = 0; i < 100; ++i) {
        float d = bottleDistance(eye + ray * t, halfSize) + surfaceInset;
        if (abs(d) < 0.0015) { entry = t; break; }
        t += max(d * 0.8, 0.002);
        if (t > 3.0) break;
    }
    if (entry < 0.0) {
        return float4(backgroundColor(camera, screenUV, params), 1.0);
    }

    float3 entryPoint = eye + ray * entry;
    float3 glassNormal = bottleNormal(entryPoint, halfSize);
    float exit = entry + 0.01;
    for (int i = 0; i < 100; ++i) {
        if (bottleDistance(eye + ray * exit, halfSize) + surfaceInset > 0.0015) break;
        exit += 0.006;
        if (exit > entry + 1.0) break;
    }

    float3 backGlass = float3(0.0);
    if (!expanded) {
        float inside = entry + 0.01;
        if (bottleDistance(eye + ray * inside, halfSize) + surfaceInset < 0.0) {
            float3 slabExit = (halfSize - sign(ray) * eye) / max(abs(ray), float3(0.000001));
            float outside = min(slabExit.x, min(slabExit.y, slabExit.z)) + 0.001;
            for (int i = 0; i < 10; ++i) {
                float middle = 0.5 * (inside + outside);
                if (bottleDistance(eye + ray * middle, halfSize) + surfaceInset < 0.0) inside = middle;
                else outside = middle;
            }
            float3 exitPoint = eye + ray * (0.5 * (inside + outside));
            backGlass = float3(0.48, 0.56, 0.58) * bottleEdge(exitPoint, halfSize) * 0.15;
        }
    }

    bool waterHit = false;
    float3 waterPoint = entryPoint + ray * 0.006;
    float phiPrevious = sampleRenderPhi(phi, waterPoint, halfSize);
    bool waterAtGlass = phiPrevious > 0.0;
    if (waterAtGlass) {
        waterHit = true;
    } else {
        float marchT = entry + 0.008;
        float previousT = marchT;
        for (int i = 0; i < 80 && marchT < exit; ++i) {
            float3 point = eye + ray * marchT;
            float currentPhi = sampleRenderPhi(phi, point, halfSize);
            if (currentPhi >= 0.0) {
                float lo = previousT;
                float hi = marchT;
                for (int j = 0; j < 5; ++j) {
                    float mid = 0.5 * (lo + hi);
                    if (sampleRenderPhi(phi, eye + ray * mid, halfSize) >= 0.0) hi = mid;
                    else lo = mid;
                }
                waterPoint = eye + ray * (0.5 * (lo + hi));
                waterHit = true;
                break;
            }
            previousT = marchT;
            marchT += clamp(abs(currentPhi) * 0.7, 0.003, 0.025);
        }
    }

    float3 interior = backgroundColor(camera, screenUV, params) + backGlass;
    if (waterHit) {
        float3 n = waterAtGlass ? glassNormal : liquidNormal(phi, waterPoint, halfSize);
        if (dot(n, ray) > 0.0) n = -n;
        float3 throughWater = expanded && waterAtGlass ? ray : refract(ray, n, 1.0 / 1.333);
        float3 waterExit = waterPoint;
        float3 exitNormal = -n;
        float distanceInWater = 0.0;
        bool foundExit = false;
        bool exitAtGlass = false;
        for (int i = 1; i <= 160; ++i) {
            float distance = float(i) * 0.006;
            float3 point = waterPoint + throughWater * distance;
            bool atGlass = bottleDistance(point, halfSize) + surfaceInset >= -0.001;
            if (atGlass || sampleRenderPhi(phi, point, halfSize) <= 0.0) {
                waterExit = point;
                exitNormal = atGlass ? bottleNormal(point, halfSize) : liquidNormal(phi, point, halfSize);
                distanceInWater = distance;
                foundExit = true;
                exitAtGlass = atGlass;
                break;
            }
        }
        float3 outgoing = foundExit ? refract(throughWater, -exitNormal, 1.333) : ray;
        if (expanded && exitAtGlass) outgoing = throughWater;
        if (outgoing.z < -0.001) {
            // In expanded view the screen coincides with the far wall.
            float backgroundZ = expanded ? -halfSize.z : -0.5;
            float planeDistance = (backgroundZ - waterExit.z) / outgoing.z;
            float3 backgroundPoint = waterExit + outgoing * (expanded ? planeDistance : max(planeDistance, 0.0));
            float2 projected = (backgroundPoint.xy - eye.xy) / (eye.z - backgroundPoint.z) / cameraScale;
            float2 refractedUV = float2((projected.x / aspect + 1.0) * 0.5, (1.0 - projected.y) * 0.5);
            interior = backgroundColor(camera, refractedUV, params) + backGlass;
        }
        float3 transmission = exp(-float3(0.65, 0.12, 0.06) * distanceInWater);
        interior = interior * transmission + float3(0.025, 0.19, 0.23) * (1.0 - transmission);
        float3 light = normalize(float3(-0.45, 0.8, 0.65));
        float opacity = 1.0 - clamp(params.water.x, 0.0, 1.0);
        if (params.viewport.w <= 0.0) opacity = mix(0.35, 1.0, opacity);
        float illumination = expanded && waterAtGlass ? 0.75 : 0.5 + 0.5 * max(dot(n, light), 0.0);
        interior = mix(interior, float3(0.025, 0.34, 0.42) * illumination, opacity);
        if (!expanded) {
            float3 halfVector = normalize(light - ray);
            float specular = pow(max(dot(n, halfVector), 0.0), 56.0);
            float fresnelWater = 0.02 + 0.98 * pow(1.0 - max(dot(n, -ray), 0.0), 5.0);
            interior = mix(interior, float3(0.2, 0.45, 0.52), fresnelWater * 0.35);
            interior += specular * float3(0.35, 0.45, 0.48);
        }
    }

    if (!expanded) {
        float3 lightDirection = normalize(params.reflectionLight.xyz);
        float fresnel = pow(1.0 - abs(dot(glassNormal, -ray)), 3.0);
        float reflectedLight = max(dot(reflect(ray, glassNormal), lightDirection), 0.0);
        float glassSpecular = pow(reflectedLight, 32.0) * 0.72 + pow(reflectedLight, 8.0) * 0.45;
        float rim = smoothstep(0.82, 0.98, abs(glassNormal.x)) * 0.12;
        float frontEdge = bottleEdge(entryPoint, halfSize);
        float3 glassTint = float3(0.54, 0.65, 0.68) * (fresnel * 0.38 + rim + glassSpecular + frontEdge * 0.14);
        float edgeGlow = smoothstep(0.6, 1.0, abs(glassNormal.x)) * 0.025;
        interior += glassTint;
        interior += edgeGlow * float3(0.48, 0.56, 0.58);
    }
    return float4(interior, 1.0);
}
