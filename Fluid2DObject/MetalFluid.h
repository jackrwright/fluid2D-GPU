#import <MetalKit/MetalKit.h>

#define theN 128

typedef NS_ENUM(NSInteger, F2D_DISPLAY_CHOICE) {
    F2D_DisplayDensity, F2D_DisplayVelocity, F2D_DisplayDivergence,
    F2D_DisplayPressure, F2D_DisplayObstacles, F2D_DisplayTemperature
};

@protocol fluidObjectDelegate <NSObject>
- (void)getExternalInput;
@end

@interface MetalFluid : NSObject
@property (nonatomic, weak) id<fluidObjectDelegate> delegate;
@property float diffusion, viscosity, vorticity, dissipation, blendFactor, turbulence;
@property float kT, kFa, kFb;
@property BOOL isFire, advectTemperature;
@property F2D_DISPLAY_CHOICE displayChoice;

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device error:(NSError **)error;
- (void)reset;
- (void)drawInView:(MTKView *)view dt:(float)dt;
- (BOOL)setBackgroundImage:(nullable UIImage *)image error:(NSError **)error;
- (void)injectColorR:(float)r g:(float)g b:(float)b atX:(float)x y:(float)y withRadius:(float)radius;
- (void)injectVelocityDX:(float)dx dy:(float)dy atX:(float)x y:(float)y withRadius:(float)radius;
- (void)injectSmokeR:(float)r g:(float)g b:(float)b atX:(float)x y:(float)y withTemperature:(float)temp andRadius:(float)radius;
@end
