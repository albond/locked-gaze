#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

@interface LGTensorBuffer : NSObject
- (instancetype)initWithPointer:(void *)pointer count:(NSUInteger)count;
@property(nonatomic, readonly) void *pointer;
@property(nonatomic, readonly) NSUInteger count;
@end

/// Buffers are borrowed for one synchronous prediction. They must not escape it.
@protocol LGModelProvider <NSObject>
- (BOOL)predictModel:(NSString *)name
              inputs:(NSDictionary<NSString *, LGTensorBuffer *> *)inputs
             outputs:(NSDictionary<NSString *, LGTensorBuffer *> *)outputs
               error:(NSError * _Nullable * _Nullable)error;
@end

/// Confined to a single serial processing queue. No camera or network access.
@interface LGFramePipeline : NSObject
- (instancetype)initWithModels:(id<LGModelProvider>)models;
- (void)reset;
/// Offset from the camera, in radians, added to the gaze the decoder draws while the pipeline
/// holds the gaze on the camera (0, 0 by default). Pitch < 0 looks down; yaw > 0 turns the
/// eyes to the viewer's right. Kept across reset. Clamped to pitch ±0.3 and yaw ±0.5; a non-finite value counts as 0.
- (void)setGazeOffsetPitch:(float)pitch yaw:(float)yaw;
- (BOOL)processPixelBuffer:(CVPixelBufferRef)input
                     into:(CVPixelBufferRef)output
                    error:(NSError * _Nullable * _Nullable)error;
@property(nonatomic, readonly) NSString *lastStatus;
@property(nonatomic, readonly) NSString *lastReason;
@property(nonatomic) BOOL profilingEnabled;
@property(nonatomic, readonly) NSDictionary<NSString *, NSNumber *> *lastStageTimings;

// Avatar support (Away). None of this changes the corrected output.
/// 68 face points of the last processed frame, x then y per point (136 floats, pixels); nil when
/// the landmark step did not run or was not confident.
@property(nonatomic, readonly, nullable) NSData *lastPoints;
/// Only keep each frame's eye inputs, so that a blink can be drawn on it: nothing is corrected and
/// no output is written. Off by default.
@property(nonatomic) BOOL eyeInputsOnly;
/// Eye aspect ratio of the kept frame (lower is more closed), or -1 when none was kept.
@property(nonatomic, readonly) double lastEyeAspect;
/// Makes the closed-eye donor from a frame and its points (as `lastPoints` gave them) with
/// one encoder run: the same inputs a full pass of that frame keeps.
- (BOOL)rememberClosedEyesOf:(CVPixelBufferRef)frame points:(NSData *)points;
/// Lash band above the decoded upper lid, and the softening of the lid edge, in eye-patch pixels.
@property(nonatomic) float blinkLash;
@property(nonatomic) float blinkFeather;
/// The kept frame, uncorrected, with a blink drawn by the eye decoder: `t` of the way toward the
/// closed donor (may exceed 1), the lid at `closure` (0 open, 1 shut), the lower lid lifted by
/// `lift`, blended over the frame by `weight`. NO when no frame or donor is kept or drawing fails.
- (BOOL)drawBlinkAt:(double)t closure:(double)closure lift:(double)lift weight:(double)weight into:(CVPixelBufferRef)output;
@end

NS_ASSUME_NONNULL_END
