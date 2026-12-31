#import "SGRMusicWash.h"
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <simd/simd.h>

// Four slow, overlapping colour regions. Warp their sampling coordinates,
// keeping both the cover and the controls outside the render pass.
static NSString *const source =
@"#include <metal_stdlib>\n"
@"using namespace metal;\n"
@"struct V { float4 position [[position]]; float2 uv; };\n"
@"vertex V washVertex(uint i [[vertex_id]]) {\n"
@" float2 u = float2((i<<1)&2, i&2); V v; v.uv=u;\n"
@" v.position=float4(u.x*2.-1.,1.-u.y*2.,0.,1.); return v; }\n"
@"fragment float4 washColor(V v [[stage_in]],constant float4 *c [[buffer(0)]]) {\n"
@" float t=c[0].w; float2 p=v.uv;\n"
@" p += 0.13*sin(p.yx*float2(5.1,3.8)+float2(t,-t*.77));\n"
@" p += 0.08*cos(p.yx*float2(2.4,4.7)+float2(-t*.52,t*.66));\n"
@" float x=smoothstep(-.22,1.18,p.x); float y=smoothstep(-.1,1.08,p.y);\n"
@" float3 a=mix(c[0].rgb,c[1].rgb,x),b=mix(c[2].rgb,c[3].rgb,x);\n"
@" float3 col=mix(mix(a,b,y),c[4].rgb,.48);\n"
@" float bloom = exp(-2.4*dot(p-float2(.45,.38),p-float2(.45,.38)));\n"
@" col *= (.94+.34*bloom)*(1.-.32*smoothstep(.25,1.05,v.uv.y));\n"
@" return float4(col,1.); }";

static id<MTLRenderPipelineState> sg_sharedWashPipeline;

static id<MTLRenderPipelineState> compileWashPipeline(id<MTLDevice> device) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> dev = device ?: MTLCreateSystemDefaultDevice();
        if (!dev) return;
        NSError *error = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:source options:nil error:&error];
        if (!lib) return;
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = [lib newFunctionWithName:@"washVertex"];
        desc.fragmentFunction = [lib newFunctionWithName:@"washColor"];
        desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        sg_sharedWashPipeline = [dev newRenderPipelineStateWithDescriptor:desc error:&error];
    });
    return sg_sharedWashPipeline;
}

@implementation SGRMusicWash {
    CAMetalLayer *_metal;
    id<MTLCommandQueue> _queue;
    id<MTLRenderPipelineState> _pipeline;
    vector_float4 _from[5], _to[5], _cur[5];
    BOOL _ready, _busy, _dirty;
    CFTimeInterval _changed, _last;
    float _phase;
    NSTimer *_timer;
    NSTimer *_fadeTimer;
}

+ (void)prewarm {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        compileWashPipeline(nil);
    });
}

- (instancetype)initWithLayer:(CALayer *)host {
    if (!(self = [super init])) return nil;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) return nil;
    _queue = [device newCommandQueue];
    if (!_queue) return nil;
    _metal = [CAMetalLayer layer];
    _metal.device = device;
    _metal.pixelFormat = MTLPixelFormatBGRA8Unorm;
    _metal.frame = host.bounds;
    _metal.allowsNextDrawableTimeout = YES;
    _metal.drawableSize = CGSizeMake(144, 312);
    _metal.zPosition = 0.5;
    _metal.hidden = YES;
    [host addSublayer:_metal];
    if (sg_sharedWashPipeline) {
        _pipeline = sg_sharedWashPipeline;
    } else {
        __weak SGRMusicWash *weak = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            id<MTLRenderPipelineState> shared = compileWashPipeline(device);
            dispatch_async(dispatch_get_main_queue(), ^{
                SGRMusicWash *wash = weak;
                if (!wash || !shared) return;
                wash->_pipeline = shared;
                [wash draw];
            });
        });
    }
    return self;
}

- (void)dealloc {
    [_timer invalidate];
    [_fadeTimer invalidate];
    [_metal removeFromSuperlayer];
}

- (void)setHidden:(BOOL)hidden {
    if (_hidden == hidden) return;
    _hidden = hidden;
    if (hidden) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _metal.hidden = YES;
        [CATransaction commit];
    } else if (_ready) {
        [self draw];
    }
}

- (void)setMoving:(BOOL)moving {
    if (_moving == moving) {
        if (!_moving && _metal.hidden) [self draw];
        return;
    }
    _moving = moving;
    [_timer invalidate];
    _timer = nil;
    _last = 0;
    if (!moving) {
        [self draw];
        return;
    }
    __weak SGRMusicWash *weak = self;
    _timer = [NSTimer timerWithTimeInterval:1.0/24 repeats:YES block:^(__unused NSTimer *timer) {
        [weak draw];
    }];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)resize:(CGRect)bounds {
    if (CGRectEqualToRect(_metal.frame, bounds)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _metal.frame = bounds;
    CGSize target = CGSizeMake(144, 312);
    if (!CGSizeEqualToSize(_metal.drawableSize, target)) _metal.drawableSize = target;
    [CATransaction commit];
}

- (void)update:(NSArray<UIColor *> *)colors animated:(BOOL)animated {
    if (colors.count < 5) return;
    for (NSUInteger i=0; i<5; i++) {
        CGFloat h=0, s=0, b=0, a=1, r=0, g=0, blue=0;
        [colors[i] getHue:&h saturation:&s brightness:&b alpha:&a];
        UIColor *tone = [UIColor colorWithHue:h saturation:MIN(.84,s*.98)
                                  brightness:.165+.26*b alpha:1];
        [tone getRed:&r green:&g blue:&blue alpha:&a];
        _from[i] = _ready ? _cur[i] : (vector_float4){r,g,blue,0};
        _to[i] = (vector_float4){r,g,blue,0};
        if (!_ready) _cur[i] = _to[i];
    }
    BOOL shouldFade = animated && _ready && !UIAccessibilityIsReduceMotionEnabled();
    _changed = shouldFade ? CACurrentMediaTime() : 0;
    _ready = YES;
    [_fadeTimer invalidate];
    _fadeTimer = nil;
    if (shouldFade) {
        __weak SGRMusicWash *weak = self;
        _fadeTimer = [NSTimer timerWithTimeInterval:1.0/60.0 repeats:YES block:^(__unused NSTimer *timer) {
            SGRMusicWash *strong = weak;
            if (!strong) return;
            [strong draw];
            if (strong->_changed == 0) {
                [strong->_fadeTimer invalidate];
                strong->_fadeTimer = nil;
            }
        }];
        [NSRunLoop.mainRunLoop addTimer:_fadeTimer forMode:NSRunLoopCommonModes];
    }
    [self draw];
}

- (void)draw {
    if (_hidden || !_pipeline || !_ready || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (_busy) { _dirty = YES; return; }
    CFTimeInterval now = CACurrentMediaTime();
    if (_moving && _last) _phase += MIN(.1,now-_last)*.23;
    _last = now;
    float raw = _changed ? (float)MIN(1.0, (now - _changed) / 0.88) : 1.0f;
    if (_changed && raw >= 1.0f) _changed = 0;
    // Quintic smootherstep for ultra-silky Apple Music color bloom across track switches.
    float f = raw * raw * raw * (raw * (raw * 6.0f - 15.0f) + 10.0f);
    vector_float4 c[5];
    for (int i=0; i<5; i++) {
        _cur[i] = _from[i] + (_to[i] - _from[i]) * f;
        c[i] = _cur[i];
    }
    c[0].w = _phase;
    id<CAMetalDrawable> frame = [_metal nextDrawable];
    if (!frame) return;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = frame.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> buffer = [_queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
    if (!encoder) return;
    [encoder setRenderPipelineState:_pipeline];
    [encoder setFragmentBytes:c length:sizeof(c) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [buffer presentDrawable:frame];
    _busy = YES;
    __weak SGRMusicWash *weak = self;
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> result) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRMusicWash *wash = weak;
            if (!wash) return;
            wash->_busy = NO;
            if (result.status == MTLCommandBufferStatusCompleted && !wash->_hidden && wash->_metal.hidden) {
                wash->_metal.hidden = NO;
                [wash->_metal addAnimation:[CATransition animation] forKey:@"palette"];
            }
            if (wash->_dirty) { wash->_dirty = NO; [wash draw]; }
        });
    }];
    [buffer commit];
}
@end
