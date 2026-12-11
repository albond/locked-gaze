// Draws a pose of the avatar with two compute passes.
#import "LGOneFrameGPU.h"
#import <CoreVideo/CVPixelBufferIOSurface.h>
#include <cmath>

// Pass 1 adds the five fields by the pose and lights the person layer. Pass 2 finds for every pixel
// where it comes from (three steps), samples the layer there and puts it over the still wall.
// Places are rounded to 1/32 px and weighted as cv::remap does.
static NSString *const kShaderSource = @R"metal(
#include <metal_stdlib>
using namespace metal;
struct Pose { float field[5]; float light[3]; float fine, person, rest; int width, height, desk; int box[4]; };
struct Fields { short2 f[5]; };
struct Desk { uchar4 photo; packed_short4 rest, fine; };

kernel void prepare(device const Fields *fields [[buffer(0)]], device const short4 *person [[buffer(1)]], device const short4 *light [[buffer(2)]],
                    constant Pose &pose [[buffer(3)]], device float2 *flow [[buffer(4)]], device float4 *lit [[buffer(5)]], uint2 at [[thread_position_in_grid]]) {
    const uint i = at.y * uint(pose.width) + at.x;
    float2 u = 0; for (int k = 0; k < 5; k++) u += pose.field[k] * float2(fields[i].f[k]);
    flow[i] = u;
    const float4 p = float4(person[i]);
    lit[i] = float4(p.xyz * (pose.person * exp(dot(float3(light[i].xyz), float3(pose.light[0], pose.light[1], pose.light[2])))), p.w / 32767);
}

static float2 flowAt(device const float2 *flow, float2 place, int2 size) {
    const int2 q = int2(rint(place * 32)), c = q >> 5; const float2 t = float2(q & 31) / 32;
    const int2 a = clamp(c, 0, size - 1), b = clamp(c + 1, 0, size - 1);
    return mix(mix(flow[a.y * size.x + a.x], flow[a.y * size.x + b.x], t.x), mix(flow[b.y * size.x + a.x], flow[b.y * size.x + b.x], t.x), t.y);
}

static int mirrored(int v, int n) { v = abs(v); return v < n ? v : 2 * (n - 1) - v; }

static float4 layerAt(device const float2 *flow, device const float4 *lit, constant float *table, int2 size, uint2 at, uint i) {
    const float2 here = float2(at); float2 f = -flow[i];
    for (int k = 0; k < 3; k++) f = -flowAt(flow, here + f, size);
    const int2 q = int2(rint((here + f) * 32)), c = (q >> 5) - 3; constant float *wx = table + 8 * (q.x & 31), *wy = table + 8 * (q.y & 31);
    float4 sum = 0;
    if (all(c >= 0) && all(c + 7 < size)) {
        device const float4 *row = lit + c.y * size.x + c.x;
        for (int y = 0; y < 8; y++, row += size.x) {
            float4 r = 0; for (int x = 0; x < 8; x++) r += wx[x] * row[x];
            sum += wy[y] * r;
        }
    } else for (int y = 0; y < 8; y++) {
        device const float4 *row = lit + clamp(mirrored(c.y + y, size.y), 0, size.y - 1) * size.x;
        float4 r = 0; for (int x = 0; x < 8; x++) r += wx[x] * row[clamp(mirrored(c.x + x, size.x), 0, size.x - 1)];
        sum += wy[y] * r;
    }
    return sum;
}

kernel void draw(device const float2 *flow [[buffer(0)]], device const float4 *lit [[buffer(1)]], device const ushort4 *wall [[buffer(2)]], device const Desk *desk [[buffer(3)]],
                 constant Pose &pose [[buffer(4)]], constant float *table [[buffer(5)]], texture2d<float, access::write> out [[texture(0)]], uint2 at [[thread_position_in_grid]]) {
    const int2 size(pose.width, pose.height); const uint i = at.y * uint(size.x) + at.x;
    float4 sum = 0;
    if (int(at.x) >= pose.box[0] && int(at.y) >= pose.box[1] && int(at.x) < pose.box[2] && int(at.y) < pose.box[3]) sum = layerAt(flow, lit, table, size, at, i);
    const float4 b = float4(wall[i]) / 65535; float3 v = sum.xyz + (1 - sum.w) * 255 * b.xyz;
    if (pose.desk) { const Desk d = desk[i]; v = v * (1 - b.w) + float3(d.photo.xyz) * b.w + pose.rest * (float3(short4(d.rest).xyz) + pose.fine * float3(short4(d.fine).xyz)); }
    out.write(float4(rint(clamp(v, 0, 255)).zyx / 255, 1), at);
}
)metal";

@implementation LGOneFrameShaders
+ (LGOneFrameShaders *)sharedWithError:(NSError **)error {
    static LGOneFrameShaders *shared; static NSError *problem; static dispatch_once_t once;
    dispatch_once(&once, ^{ NSError *e = nil; shared = [[LGOneFrameShaders alloc] initWithError:&e]; problem = e; });
    if (!shared && error) *error = problem;
    return shared;
}
- (instancetype)initWithError:(NSError **)error {
    if (!(self = [super init])) return nil;
    _device = MTLCreateSystemDefaultDevice();
    if (!_device) { *error = LGOneFrameError(4, @"Metal is not available"); return nil; }
    id<MTLLibrary> library = [_device newLibraryWithSource:kShaderSource options:nil error:error]; if (!library) return nil;
    _prepare = [_device newComputePipelineStateWithFunction:[library newFunctionWithName:@"prepare"] error:error];
    _draw = _prepare ? [_device newComputePipelineStateWithFunction:[library newFunctionWithName:@"draw"] error:error] : nil; if (!_draw) return nil;
    // Lanczos weights of eight neighbours for every 1/32 px.
    float table[32][8];
    for (int i = 0; i < 32; i++) {
        double w[8], sum = 0;
        for (int k = 0; k < 8; k++) { const double x = i / 32. + 3 - k; w[k] = std::abs(x) < 1e-9 ? 1 : i == 0 ? 0 : std::sin(M_PI * x) * std::sin(M_PI * x / 4) / (M_PI * x * M_PI * x / 4); sum += w[k]; }
        for (int k = 0; k < 8; k++) table[i][k] = float(w[k] / sum);
    }
    _kernelTable = [_device newBufferWithBytes:table length:sizeof table options:MTLResourceStorageModeShared];
    return _kernelTable ? self : nil;
}
@end

@implementation LGOneFrameRenderer {
    LGOneFrameAvatar *_avatar;
    id<MTLCommandQueue> _queue;
    id<MTLBuffer> _flow, _lit;
}
- (instancetype)initWithAvatar:(LGOneFrameAvatar *)avatar error:(NSError **)error {
    if (!(self = [super init])) return nil;
    const NSUInteger n = NSUInteger(oneframe::W) * oneframe::H; id<MTLDevice> device = avatar.shaders.device; _avatar = avatar;
    _queue = [device newCommandQueue]; _flow = [device newBufferWithLength:n * 8 options:MTLResourceStorageModePrivate]; _lit = [device newBufferWithLength:n * 16 options:MTLResourceStorageModePrivate];
    if (!_queue || !_flow || !_lit) { if (error) *error = LGOneFrameError(4, @"Not enough memory for the avatar"); return nil; }
    return self;
}
- (BOOL)renderPose:(LGAvatarPose)pose into:(CVPixelBufferRef)output {
    if (!output || CVPixelBufferGetPixelFormatType(output) != kCVPixelFormatType_32BGRA || CVPixelBufferGetWidth(output) != oneframe::W || CVPixelBufferGetHeight(output) != oneframe::H) return NO;
    for (float v : {pose.roll, pose.yaw, pose.pitch, pose.lift, pose.breath}) if (!std::isfinite(v)) return NO;
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(output); if (!surface) return NO;
    @autoreleasepool {
        LGOneFrameShaders *shaders = _avatar.shaders;
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:oneframe::W height:oneframe::H mipmapped:NO]; d.usage = MTLTextureUsageShaderWrite; d.storageMode = MTLStorageModeShared;
        id<MTLTexture> picture = [shaders.device newTextureWithDescriptor:d iosurface:surface plane:0];
        id<MTLCommandBuffer> commands = [_queue commandBuffer]; id<MTLComputeCommandEncoder> pass = [commands computeCommandEncoder]; if (!picture || !pass) return NO;
        const LGOneFramePoseData data = [_avatar dataFor:pose]; const MTLSize all = MTLSizeMake(oneframe::W, oneframe::H, 1), group = MTLSizeMake(32, 16, 1);
        [pass setComputePipelineState:shaders.prepare];
        [pass setBuffer:_avatar.fields offset:0 atIndex:0]; [pass setBuffer:_avatar.person offset:0 atIndex:1]; [pass setBuffer:_avatar.light offset:0 atIndex:2];
        [pass setBytes:&data length:sizeof data atIndex:3]; [pass setBuffer:_flow offset:0 atIndex:4]; [pass setBuffer:_lit offset:0 atIndex:5];
        [pass dispatchThreads:all threadsPerThreadgroup:group];
        [pass setComputePipelineState:shaders.draw];
        [pass setBuffer:_flow offset:0 atIndex:0]; [pass setBuffer:_lit offset:0 atIndex:1]; [pass setBuffer:_avatar.wall offset:0 atIndex:2]; [pass setBuffer:_avatar.desk offset:0 atIndex:3];
        [pass setBytes:&data length:sizeof data atIndex:4]; [pass setBuffer:shaders.kernelTable offset:0 atIndex:5]; [pass setTexture:picture atIndex:0];
        [pass dispatchThreads:all threadsPerThreadgroup:group];
        [pass endEncoding]; [commands commit]; [commands waitUntilCompleted];
        return commands.status == MTLCommandBufferStatusCompleted;
    }
}
@end
