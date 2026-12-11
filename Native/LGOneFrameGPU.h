// The avatar's maps on the GPU, shared by its renderers. Internal.
#import "LGOneFrameAvatar.h"
#import <Metal/Metal.h>
#include "LGOneFrameCore.h"

/// What the shaders need to know about a pose; the same layout as `Pose` in the shader source.
struct LGOneFramePoseData {
    float field[5];                                      // pose value times the unit of the packed field
    float light[3];                                      // the same for the light maps
    float fine;                                          // how much of the cloth's own texture stays at the desk edge
    float person, rest;                                  // units of the packed person layer and desk layers
    int32_t width, height, desk;
    int32_t box[4];                                      // left, top, right, bottom of all the person layer can reach
};

/// Compiled shaders, one set per process.
@interface LGOneFrameShaders : NSObject
+ (nullable LGOneFrameShaders *)sharedWithError:(NSError * _Nullable * _Nullable)error;
@property(nonatomic, readonly, nonnull) id<MTLDevice> device;
@property(nonatomic, readonly, nonnull) id<MTLComputePipelineState> prepare;
@property(nonatomic, readonly, nonnull) id<MTLComputePipelineState> draw;
@property(nonatomic, readonly, nonnull) id<MTLBuffer> kernelTable;
@end

@interface LGOneFrameAvatar ()
@property(nonatomic, readonly, nonnull) LGOneFrameShaders *shaders;
@property(nonatomic, readonly, nonnull) id<MTLBuffer> fields;      // 5 x short2 per pixel
@property(nonatomic, readonly, nonnull) id<MTLBuffer> person;      // short4: colour x share, share
@property(nonatomic, readonly, nonnull) id<MTLBuffer> wall;        // ushort4: colour, desk
@property(nonatomic, readonly, nonnull) id<MTLBuffer> light;       // short4: roll, yaw, pitch
@property(nonatomic, readonly, nonnull) id<MTLBuffer> desk;        // photo, rest, fine per pixel; one pixel without a desk
- (LGOneFramePoseData)dataFor:(LGAvatarPose)pose;
@end

NSError * _Nonnull LGOneFrameError(NSInteger code, NSString * _Nonnull text);
