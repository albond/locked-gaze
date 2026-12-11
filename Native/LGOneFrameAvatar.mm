// Builds the avatar from one photo. Stages that do not wait for each other run at the same time; the
// model provider is only called from the caller's thread, one call at a time.
#import "LGOneFrameGPU.h"
#include "LGOneFrameMath.h"
#include <opencv2/imgproc.hpp>
#include <future>

using namespace cv;
using namespace oneframe;

NSError *LGOneFrameError(NSInteger code, NSString *text) { return [NSError errorWithDomain:@"LGOneFrameAvatar" code:code userInfo:@{NSLocalizedDescriptionKey: text}]; }

namespace {
constexpr float kPersonUnit = 256.f / 32767, kRestUnit = 512.f / 32767;

std::vector<Point2d> readPoints(NSData *data) {
    if (data.length != 136 * sizeof(float)) throw BadInput("68 face points are needed");
    const float *v = (const float *)data.bytes; std::vector<Point2d> p;
    for (int i = 0; i < 68; i++) {
        if (!std::isfinite(v[2 * i]) || !std::isfinite(v[2 * i + 1])) throw BadInput("The face points are not numbers");
        if (v[2 * i] < 0 || v[2 * i] > W - 1 || v[2 * i + 1] < 0 || v[2 * i + 1] > H - 1) throw BadInput("The face is not fully in the picture");
        p.emplace_back(v[2 * i], v[2 * i + 1]);
    }
    auto mean = [&](int a, int b) { Point2d s(0, 0); for (int i = a; i < b; i++) s += p[size_t(i)]; return s / double(b - a); };
    const Point2d e = mean(42, 48) - mean(36, 42); const double io = norm(e);
    if (io < settings().minEyeDistance || io > settings().maxEyeDistance) throw BadInput("The face is too small or too large");
    // An upright face: eyes left to right, the chin well below them, the jaw wider than the eyes.
    const Point2d down(-e.y / io, e.x / io); const double chin = (p[8] - mean(36, 48)).dot(down) / io, jaw = (p[14] - p[2]).dot(e) / io / io;
    if (e.x <= std::abs(e.y) || chin < .6 || chin > 4 || jaw < 1 || jaw > 5 || norm(p[45] - p[36]) < .5 * io) throw BadInput("The points do not form a face");
    return p;
}

Mat1b readMask(NSData *data, NSInteger width, NSInteger height) {
    if (width < 16 || height < 16 || width > 8192 || height > 8192 || data.length < NSUInteger(width * height)) throw BadInput("The person mask has the wrong size");
    const Mat1b given(int(height), int(width), (uchar *)data.bytes); Mat1b half;
    if (given.size() == cv::Size(W / 2, H / 2)) return given.clone();
    resize(given, half, cv::Size(W / 2, H / 2), 0, 0, width > W / 2 ? INTER_AREA : INTER_LINEAR); return half;
}

/// The cut-out at the size of the photo; empty if there is none.
Mat1b readSubject(NSData *data, NSInteger width, NSInteger height) {
    if (!data || width < 16 || height < 16 || width > 8192 || height > 8192 || data.length < NSUInteger(width * height)) return {};
    const Mat1b given(int(height), int(width), (uchar *)data.bytes); Mat1b full; if (given.size() == cv::Size(W, H)) return given.clone();
    resize(given, full, cv::Size(W, H), 0, 0, INTER_LINEAR); return full;
}

std::vector<float> predict(id<LGModelProvider> models, NSString *name, std::vector<float> &input, NSString *output, size_t count) {
    std::vector<float> out(count, 0.f); NSError *error = nil;
    @autoreleasepool {
        LGTensorBuffer *in = [[LGTensorBuffer alloc] initWithPointer:input.data() count:input.size()], *result = [[LGTensorBuffer alloc] initWithPointer:out.data() count:count];
        if (![models predictModel:name inputs:@{@"image": in} outputs:@{output: result} error:&error]) throw std::runtime_error(std::string(name.UTF8String) + ": " + (error.localizedDescription.UTF8String ?: "the model failed"));
    }
    for (float v : out) if (!std::isfinite(v)) throw std::runtime_error(std::string(name.UTF8String) + ": the answer is not a number");
    return out;
}

short packed(float v, float unit) { return short(std::clamp(std::nearbyint(v / unit), -32767.f, 32767.f)); }
ushort packed16(float v) { return ushort(std::clamp(std::nearbyint(v * 65535), 0.f, 65535.f)); }
float largest(const Mat &m) { double low, high; minMaxLoc(m.reshape(1), &low, &high); return float(std::max({std::abs(low), std::abs(high), 1e-6})); }
}

@implementation LGOneFrameAvatar {
    float _fieldUnit[5], _lightUnit;
    Vec2d _bandMean[5];
    BOOL _hasDesk;
    cv::Rect _personBox;                                 // where the person layer is not empty
    float _fieldMost[5];
}

- (instancetype)initWithPhoto:(CVPixelBufferRef)photo points:(NSData *)points mask:(NSData *)mask maskWidth:(NSInteger)maskWidth maskHeight:(NSInteger)maskHeight
                      subject:(NSData *)subject subjectWidth:(NSInteger)subjectWidth subjectHeight:(NSInteger)subjectHeight models:(id<LGModelProvider>)models error:(NSError **)error {
    if (!(self = [super init])) return nil;
    auto fail = [&](NSInteger code, const char *text) { if (error) *error = LGOneFrameError(code, @(text)); };
    try {
        if (!photo || CVPixelBufferGetPixelFormatType(photo) != kCVPixelFormatType_32BGRA || CVPixelBufferGetWidth(photo) != W || CVPixelBufferGetHeight(photo) != H) throw BadInput("The photo must be 32BGRA, 1280 x 720");
        if (!models) throw BadInput("No models");
        Maps maps; [self build:maps photo:photo points:readPoints(points) mask:readMask(mask, maskWidth, maskHeight) subject:readSubject(subject, subjectWidth, subjectHeight) models:models];
        return self;
    } catch (const BadInput &e) { fail(1, e.what()); } catch (const cv::Exception &e) { NSLog(@"LGOneFrameAvatar: %s", e.what()); fail(3, "The avatar could not be built from this photo"); } catch (const std::exception &e) { fail(2, e.what()); }
    return nil;
}

- (void)build:(Maps &)maps photo:(CVPixelBufferRef)buffer points:(std::vector<Point2d>)points mask:(Mat1b)mask subject:(Mat1b)subject models:(id<LGModelProvider>)models {
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    cvtColor(Mat(H, W, CV_8UC4, CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetBytesPerRow(buffer)), maps.photo, COLOR_BGRA2BGR);
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    const Mat3b &photo = maps.photo;
    mask = onePerson(mask, points); Mat1b full; resize(mask, full, cv::Size(W, H), 0, 0, INTER_LINEAR);
    { // the mask must cover the face
        std::vector<cv::Point> p, hull; for (Point2d q : points) p.emplace_back(q); convexHull(p, hull); Mat1b face = Mat1b::zeros(H, W); fillConvexPoly(face, hull, Scalar(255));
        if (countNonZero(face & (full > 127)) < settings().minFaceCover * countNonZero(face)) throw BadInput("The person mask does not cover the face");
    }
    Mesh mesh = makeMesh(points, mask); maps.io = mesh.io;      // up to the choice of the mask only its face points are used
    // Futures wait for their work when they go out of scope, so nothing outlives this call.
    const auto task = std::launch::async;
    auto shaders = std::async(task, [] { @autoreleasepool { NSError *e = nil; LGOneFrameShaders *s = [LGOneFrameShaders sharedWithError:&e]; if (!s) throw std::runtime_error(e.localizedDescription.UTF8String ?: "Metal is not available"); return s; } });
    Classes classes; Occluder occluder; Strands strands; Matte matte; HeadShape head;
    HeadArea area; bool beard = false, trust = false; std::future<HeadShape> shape; std::future<void> beardWork, strandWork, matteWork, lightWork;
    {
        const auto boxes = segmenterBoxes(mesh); constexpr size_t side = kSegmenterSide * kSegmenterSide; std::vector<float> all, input(3 * side);
        for (const Box &b : boxes) { segmenterInput(photo, b, input.data()); const auto a = predict(models, @"segmenter", input, @"probabilities", kSegmenterClasses * side); all.insert(all.end(), a.begin(), a.end()); }
        classes = blendClasses(boxes, all, mesh);
    }
    if (!subject.empty() && takeSubject(subject, full, classes.wall, mesh)) {
        trust = _usesSubject = YES; full = subject; resize(full, mask, cv::Size(W / 2, H / 2), 0, 0, INTER_AREA); mesh = makeMesh(points, mask);
    }
    area = findHead(full, classes, mesh);
    shape = std::async(task, [&] { return headShape(mesh, area.oval); });
    beardWork = std::async(task, [&] { beard = bearded(photo, classes.face, mesh); });
    strandWork = std::async(task, [&] { strands = findStrands(photo, area.hair, full, mesh); });
    matteWork = std::async(task, [&] {
        occluder = findOccluder(photo, full, area.hair, mesh);
        Mat1f m(H, W); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) m(y, x) = occluder.low(y, x) ? 255 * occluder.alpha(y, x) : full(y, x);
        matte = strandMatte(occluder.source, m, classes, mesh, trust);
    });
    Mat1f depth;
    {
        const Box b = depthBox(mesh); constexpr size_t side = kDepthSide * kDepthSide; std::vector<float> input(3 * side); depthInput(photo, b, input.data());
        depth = placeDepth(b, predict(models, @"depth", input, @"depth", side));
    }
    head = shape.get(); addRelief(head, mesh, depth, classes.hair);
    lightWork = std::async(task, [&] { maps.light = lightChange(photo, full > 127, head, mesh, classes.hair); });
    strandWork.get(); beardWork.get(); makeFields(maps, full, classes.face, area, beard, head, strands, mesh);
    lightWork.get(); matteWork.get(); _shaders = shaders.get();
    maps.alpha = matte.alpha; maps.wall = matte.wall; maps.depth = head.depth; maps.occluder = occluder; maps.person.create(H, W);
    parallel(H, 32, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < W; x++) maps.person(y, x) = maps.occluder.source(y, x) - (1 - maps.alpha(y, x)) * maps.wall(y, x); });
    if (occluder.present) if (const int n = countNonZero(occluder.band)) {
        _hasDesk = YES;
        for (size_t k = 0; k < 5; k++) { Vec2d s(0, 0); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) if (occluder.band(y, x)) s += Vec2d(maps.fields[k](y, x)); maps.bandMean[k] = s / n; }
    }
    [self upload:maps];
}

- (void)upload:(const Maps &)m {
    id<MTLDevice> device = _shaders.device; constexpr size_t n = size_t(W) * H; const Occluder &o = m.occluder; _hasDesk = o.present;
    auto make = [&](size_t bytes) { id<MTLBuffer> b = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared]; if (!b) throw std::runtime_error("Not enough memory for the avatar"); return b; };
    _fields = make(n * 5 * sizeof(Vec2s)); _person = make(n * sizeof(Vec4s)); _wall = make(n * sizeof(Vec4w)); _light = make(n * sizeof(Vec4s)); _desk = make(_hasDesk ? n * 20 : 20);
    for (size_t k = 0; k < 5; k++) { _fieldMost[k] = largest(m.fields[k]); _fieldUnit[k] = _fieldMost[k] / 32767; _bandMean[k] = m.bandMean[k]; }
    _lightUnit = largest(m.light) / 32767;
    Mat1b filled(H, W); eachRow(H, [&](int y) { for (int x = 0; x < W; x++) { const Vec3f &q = m.person(y, x); filled(y, x) = m.alpha(y, x) > 0 || std::max({std::abs(q[0]), std::abs(q[1]), std::abs(q[2])}) > kPersonUnit / 2; } });
    _personBox = boundingRect(filled);
    Vec2s *f = (Vec2s *)_fields.contents; Vec4s *p = (Vec4s *)_person.contents, *l = (Vec4s *)_light.contents; Vec4w *w = (Vec4w *)_wall.contents; uchar *d = (uchar *)_desk.contents;
    const float *unit = _fieldUnit, lightUnit = _lightUnit; const bool desk = _hasDesk;
    parallel(H, 32, [&](int a, int b) {
        for (int y = a; y < b; y++) for (int x = 0; x < W; x++) {
            const size_t i = size_t(y) * W + size_t(x);
            for (size_t k = 0; k < 5; k++) { const Vec2f &v = m.fields[k](y, x); f[5 * i + k] = {packed(v[0], unit[k]), packed(v[1], unit[k])}; }
            const Vec3f &q = m.person(y, x), &c = m.wall(y, x), &s = m.light(y, x);
            p[i] = {packed(q[0], kPersonUnit), packed(q[1], kPersonUnit), packed(q[2], kPersonUnit), short(std::nearbyint(m.alpha(y, x) * 32767))};
            w[i] = {packed16(c[0] / 255), packed16(c[1] / 255), packed16(c[2] / 255), packed16(o.desk(y, x))};
            l[i] = {packed(s[0], lightUnit), packed(s[1], lightUnit), packed(s[2], lightUnit), 0};
            if (desk) {
                const Vec3b &v = m.photo(y, x); const Vec3f &r = o.rest(y, x), &g = o.fine(y, x); const Vec4b colour(v[0], v[1], v[2], 255);
                const short detail[8] = {packed(r[0], kRestUnit), packed(r[1], kRestUnit), packed(r[2], kRestUnit), 0, packed(g[0], kRestUnit), packed(g[1], kRestUnit), packed(g[2], kRestUnit), 0};
                memcpy(d + i * 20, &colour, 4); memcpy(d + i * 20 + 4, detail, 16);
            }
        }
    });
}

- (LGOneFramePoseData)dataFor:(LGAvatarPose)pose {
    const double value[5] = {pose.roll, pose.yaw, pose.pitch, pose.breath * settings().chest / 95, pose.lift}; LGOneFramePoseData d = {}; Vec2d band(0, 0);
    for (int k = 0; k < 5; k++) { d.field[k] = float(value[k] * _fieldUnit[k]); band += _bandMean[k] * value[k]; if (k < 3) d.light[k] = float(value[k] * _lightUnit); }
    d.fine = float(std::exp(-band.dot(band) / .25)); d.person = kPersonUnit; d.rest = kRestUnit; d.width = W; d.height = H; d.desk = _hasDesk;
    double reach = 6; for (int k = 0; k < 5; k++) reach += 1.5 * std::abs(value[k]) * _fieldMost[k];      // the longest move and the eight taps
    const int by = int(std::min(reach, 2000.)); d.box[0] = _personBox.x - by; d.box[1] = _personBox.y - by; d.box[2] = _personBox.br().x + by; d.box[3] = _personBox.br().y + by; return d;
}
@end
