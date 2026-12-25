#import "MetalFluid.h"
#import <simd/simd.h>

typedef struct {
    vector_float4 value;
    vector_float2 position;
    float radius, blend, dt, dissipation, buoyancyDensity, buoyancyTemperature;
    float reaction, vorticity, boundaryScale;
    uint32_t kind;
} FluidParams;

enum { Velocity, VelocityNext, Density, DensityNext, Divergence, Pressure, PressureNext,
       Curl, Obstacles, Temperature, TemperatureNext, TextureCount };

@implementation MetalFluid {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLCommandBuffer> _commandBuffer;
    id<MTLComputePipelineState> _clear, _boundary, _advect, _splat, _divergence, _jacobi, _gradient, _curl, _confinement;
    id<MTLRenderPipelineState> _render;
    id<MTLTexture> _textures[TextureCount];
    id<MTLTexture> _fire, _background, _emptyBackground;
    BOOL _needsReset;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    _device = device;
    _queue = [device newCommandQueue];
    id<MTLLibrary> library = [device newDefaultLibrary];
    if (!_queue || !library) {
        if (error) *error = [NSError errorWithDomain:@"MetalFluid" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Unable to create the Metal command queue or shader library."}];
        return nil;
    }
    NSArray<NSString *> *names = @[@"fluidClear", @"fluidBoundary", @"fluidAdvect", @"fluidSplat", @"fluidDivergence", @"fluidJacobi", @"fluidGradient", @"fluidCurl", @"fluidConfinement"];
    NSMutableArray<id<MTLComputePipelineState>> *pipelines = [NSMutableArray array];
    for (NSString *name in names) {
        id<MTLFunction> function = [library newFunctionWithName:name];
        if (!function) {
            if (error) *error = [NSError errorWithDomain:@"MetalFluid" code:2 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Missing Metal function: %@", name]}];
            return nil;
        }
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:error];
        if (!pipeline) return nil;
        [pipelines addObject:pipeline];
    }
    _clear = pipelines[0]; _boundary = pipelines[1]; _advect = pipelines[2]; _splat = pipelines[3];
    _divergence = pipelines[4]; _jacobi = pipelines[5]; _gradient = pipelines[6]; _curl = pipelines[7]; _confinement = pipelines[8];
    MTLRenderPipelineDescriptor *render = [MTLRenderPipelineDescriptor new];
    render.vertexFunction = [library newFunctionWithName:@"fluidVertex"];
    render.fragmentFunction = [library newFunctionWithName:@"fluidFragment"];
    render.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    if (!render.vertexFunction || !render.fragmentFunction) {
        if (error) *error = [NSError errorWithDomain:@"MetalFluid" code:3 userInfo:@{NSLocalizedDescriptionKey: @"Missing Metal presentation shaders."}];
        return nil;
    }
    _render = [device newRenderPipelineStateWithDescriptor:render error:error];
    if (!_render) return nil;
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:theN height:theN mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    descriptor.storageMode = MTLStorageModePrivate;
    for (int i = 0; i < TextureCount; i++) {
        _textures[i] = [device newTextureWithDescriptor:descriptor];
        if (!_textures[i]) {
            if (error) *error = [NSError errorWithDomain:@"MetalFluid" code:4 userInfo:@{NSLocalizedDescriptionKey: @"Unable to allocate simulation textures."}];
            return nil;
        }
    }
    MTKTextureLoader *loader = [[MTKTextureLoader alloc] initWithDevice:device];
    NSURL *fireURL = [[NSBundle mainBundle] URLForResource:@"fireTex1d" withExtension:@"png"];
    if (!fireURL) {
        if (error) *error = [NSError errorWithDomain:@"MetalFluid" code:5 userInfo:@{NSLocalizedDescriptionKey: @"The fire color texture is missing."}];
        return nil;
    }
    _fire = [loader newTextureWithContentsOfURL:fireURL options:@{MTKTextureLoaderOptionSRGB: @NO} error:error];
    if (!_fire) return nil;
    MTLTextureDescriptor *empty = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
    empty.usage = MTLTextureUsageShaderRead;
    _emptyBackground = [device newTextureWithDescriptor:empty];
    if (!_emptyBackground) {
        if (error) *error = [NSError errorWithDomain:@"MetalFluid" code:6 userInfo:@{NSLocalizedDescriptionKey: @"Unable to allocate the background texture."}];
        return nil;
    }
    uint32_t zero = 0;
    [_emptyBackground replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:4];
    _background = _emptyBackground;
    _dissipation = 1.0; _vorticity = 0.3; _blendFactor = 1.0;
    _needsReset = YES;
    return self;
}

- (BOOL)setBackgroundImage:(UIImage *)image error:(NSError **)error {
    if (!image) { _background = _emptyBackground; return YES; }
    if (!image.CGImage) {
        if (error) *error = [NSError errorWithDomain:@"MetalFluid" code:7 userInfo:@{NSLocalizedDescriptionKey: @"The background image could not be decoded."}];
        return NO;
    }
    MTKTextureLoader *loader = [[MTKTextureLoader alloc] initWithDevice:_device];
    id<MTLTexture> texture = [loader newTextureWithCGImage:image.CGImage options:@{MTKTextureLoaderOptionSRGB: @NO} error:error];
    if (!texture) return NO;
    _background = texture;
    return YES;
}

- (void)reset { _needsReset = YES; }

- (void)encode:(id<MTLComputePipelineState>)pipeline textures:(NSArray<id<MTLTexture>> *)textures params:(FluidParams)params {
    id<MTLComputeCommandEncoder> encoder = [_commandBuffer computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    for (NSUInteger i = 0; i < textures.count; i++) [encoder setTexture:textures[i] atIndex:i];
    [encoder setBytes:&params length:sizeof(params) atIndex:0];
    NSUInteger width = pipeline.threadExecutionWidth;
    NSUInteger height = MAX(1, pipeline.maxTotalThreadsPerThreadgroup / width);
    [encoder dispatchThreadgroups:MTLSizeMake((theN + width - 1) / width, (theN + height - 1) / height, 1)
            threadsPerThreadgroup:MTLSizeMake(width, height, 1)];
    [encoder endEncoding];
}

- (void)swap:(int)a with:(int)b {
    id<MTLTexture> temp = _textures[a]; _textures[a] = _textures[b]; _textures[b] = temp;
}

- (void)boundary:(int)source next:(int)next scale:(float)scale {
    FluidParams p = {}; p.boundaryScale = scale;
    [self encode:_boundary textures:@[_textures[source], _textures[next]] params:p];
    [self swap:source with:next];
}

- (void)advect:(int)source next:(int)next dt:(float)dt isVelocity:(BOOL)isVelocity {
    FluidParams p = {}; p.dt = dt; p.dissipation = isVelocity ? 0.99 : self.dissipation;
    if (isVelocity && self.advectTemperature) { p.buoyancyDensity = self.kFa; p.buoyancyTemperature = self.kFb; }
    [self encode:_advect textures:@[_textures[source], _textures[Velocity], _textures[next], _textures[Density], _textures[Temperature]] params:p];
    [self swap:source with:next];
}

- (void)splat:(int)source next:(int)next value:(vector_float4)value x:(float)x y:(float)y radius:(float)radius blend:(float)blend {
    FluidParams p = {}; p.value = value; p.position = (vector_float2){x, y}; p.radius = radius; p.blend = blend;
    [self encode:_splat textures:@[_textures[source], _textures[next]] params:p];
    [self swap:source with:next];
}

- (void)injectColorR:(float)r g:(float)g b:(float)b atX:(float)x y:(float)y withRadius:(float)radius {
    [self splat:Density next:DensityNext value:(vector_float4){r,g,b,1} x:x y:y radius:radius blend:self.blendFactor];
}
- (void)injectVelocityDX:(float)dx dy:(float)dy atX:(float)x y:(float)y withRadius:(float)radius {
    [self splat:Velocity next:VelocityNext value:(vector_float4){dx,dy,0,0} x:x y:y radius:radius blend:0];
}
- (void)injectSmokeR:(float)r g:(float)g b:(float)b atX:(float)x y:(float)y withTemperature:(float)temp andRadius:(float)radius {
    [self splat:Density next:DensityNext value:(vector_float4){r,g,b,1} x:x y:y radius:radius blend:1];
    [self splat:Temperature next:TemperatureNext value:(vector_float4){temp,0,0,0} x:x y:y radius:radius blend:1];
}

- (void)drawInView:(MTKView *)view dt:(float)dt {
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
    if (!drawable || !pass) return;
    _commandBuffer = [_queue commandBuffer];
    if (!_commandBuffer) { NSLog(@"MetalFluid: unable to create command buffer"); return; }
    FluidParams p = {};
    if (_needsReset) {
        for (int i = 0; i < TextureCount; i++) [self encode:_clear textures:@[_textures[i]] params:p];
        _needsReset = NO;
    }
    [self advect:Velocity next:VelocityNext dt:dt isVelocity:YES];
    [self boundary:Velocity next:VelocityNext scale:-1];
    [self boundary:Density next:DensityNext scale:0];
    [self advect:Density next:DensityNext dt:dt isVelocity:NO];
    if (self.advectTemperature) {
        [self advect:Temperature next:TemperatureNext dt:dt isVelocity:NO];
        [self boundary:Temperature next:TemperatureNext scale:0];
    }
    [self.delegate getExternalInput];
    if (self.vorticity > 0) {
        [self encode:_curl textures:@[_textures[Velocity], _textures[Curl]] params:p];
        p.dt = dt; p.vorticity = self.vorticity;
        [self encode:_confinement textures:@[_textures[Velocity], _textures[Curl], _textures[VelocityNext]] params:p];
        [self swap:Velocity with:VelocityNext];
        [self boundary:Velocity next:VelocityNext scale:-1];
    }
    [self encode:_divergence textures:@[_textures[Velocity], _textures[Divergence]] params:p];
    [self encode:_clear textures:@[_textures[Pressure]] params:p];
    for (int i = 0; i < 21; i++) {
        [self encode:_jacobi textures:@[_textures[Pressure], _textures[Divergence], _textures[PressureNext]] params:p];
        [self swap:Pressure with:PressureNext];
    }
    [self boundary:Pressure next:PressureNext scale:1];
    [self encode:_gradient textures:@[_textures[Pressure], _textures[Velocity], _textures[VelocityNext]] params:p];
    [self swap:Velocity with:VelocityNext];
    [self boundary:Velocity next:VelocityNext scale:-1];

    int field = Density; float scale = 1;
    switch (self.displayChoice) {
        case F2D_DisplayVelocity: field = Velocity; scale = 10; break;
        case F2D_DisplayDivergence: field = Divergence; scale = 1000; break;
        case F2D_DisplayPressure: field = Pressure; scale = 10000; break;
        case F2D_DisplayObstacles: field = Obstacles; break;
        case F2D_DisplayTemperature: field = Temperature; scale = 0.1; break;
        default: break;
    }
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(38.0/255.0, 39.0/255.0, 43.0/255.0, 1);
    id<MTLRenderCommandEncoder> encoder = [_commandBuffer renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:_render];
    double side = MIN(view.drawableSize.width, view.drawableSize.height);
    [encoder setViewport:(MTLViewport){0, view.drawableSize.height - side, side, side, 0, 1}];
    [encoder setFragmentTexture:_textures[field] atIndex:0];
    [encoder setFragmentTexture:_background atIndex:1];
    [encoder setFragmentTexture:_fire atIndex:2];
    p = {}; p.kind = (uint32_t)self.displayChoice; p.vorticity = scale; p.reaction = self.isFire ? 1 : 0;
    [encoder setFragmentBytes:&p length:sizeof(p) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];
    [_commandBuffer presentDrawable:drawable];
    [_commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
        if (buffer.status == MTLCommandBufferStatusError) NSLog(@"MetalFluid: command buffer failed: %@", buffer.error);
    }];
    [_commandBuffer commit];
    _commandBuffer = nil;
}
@end
