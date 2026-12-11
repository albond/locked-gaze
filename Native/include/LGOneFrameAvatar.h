#import "LGFramePipeline.h"

NS_ASSUME_NONNULL_BEGIN

/// The Away avatar from one camera frame: the person moves as a head, hair, neck and breathing
/// trunk over a still wall. A person segmenter ("segmenter") and a depth network ("depth") read
/// the frame once.
///
/// A built avatar never changes, so several `LGOneFrameRenderer`s may share one.
@interface LGOneFrameAvatar : NSObject
/// `photo` is 32BGRA, 1280 × 720. `points` are its 68 face points, x then y (136 floats).
/// `mask` is the 8-bit person mask, `maskWidth` × `maskHeight`. `subject` is the 8-bit cut-out of
/// the main subject: it keeps headphones, microphones and hats whole, and takes the place of the
/// person mask when the two agree about the person. Nil or of a wrong size, it is not used.
/// Takes a moment: call it away from the main thread.
- (nullable instancetype)initWithPhoto:(CVPixelBufferRef)photo
                                points:(NSData *)points
                                  mask:(NSData *)mask
                             maskWidth:(NSInteger)maskWidth
                            maskHeight:(NSInteger)maskHeight
                               subject:(nullable NSData *)subject
                          subjectWidth:(NSInteger)subjectWidth
                         subjectHeight:(NSInteger)subjectHeight
                                models:(id<LGModelProvider>)models
                                 error:(NSError * _Nullable * _Nullable)error;
/// Whether the cut-out of the main subject took the place of the person mask.
@property(nonatomic, readonly) BOOL usesSubject;
@end

/// A pose, measured from the photo; all zero is the photo itself.
typedef struct {
    /// Radians. `roll` > 0 moves the top of the head to the right of the picture, `yaw` > 0 turns
    /// the face to the right of the picture, `pitch` > 0 lowers the chin.
    float roll, yaw, pitch;
    /// Lift of the head in eye distances, > 0 is up.
    float lift;
    /// 0 = exhaled, about 1 = inhaled.
    float breath;
} LGAvatarPose;

/// Draws poses of an avatar on the GPU. Confined to a single queue.
@interface LGOneFrameRenderer : NSObject
- (nullable instancetype)initWithAvatar:(LGOneFrameAvatar *)avatar error:(NSError * _Nullable * _Nullable)error;
/// `output` is an IOSurface-backed 32BGRA buffer, 1280 × 720. Returns when the picture is done.
- (BOOL)renderPose:(LGAvatarPose)pose into:(CVPixelBufferRef)output;
@end

NS_ASSUME_NONNULL_END
