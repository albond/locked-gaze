// Person layer and wall: the segmenter's answers, the desk edge, single strands in the matte, and
// the wall continued behind the person.
#include "LGOneFrameCore.h"
#include "LGOneFrameMath.h"
#include <opencv2/imgproc.hpp>
#include <Accelerate/Accelerate.h>
#include <limits>

using namespace cv;
namespace oneframe {

// MARK: Network inputs and outputs

std::vector<Box> segmenterBoxes(const Mesh &mesh) {
    const double side = settings().segmenterBox * mesh.io; const Point2d c = mesh.p[27]; std::vector<Box> out;
    for (Point2d d : {Point2d(0, -.35), Point2d(-.9, 1.2), Point2d(.9, 1.2), Point2d(-1.2, -.5), Point2d(1.2, -.5)}) out.push_back({c.x + d.x * mesh.io - side / 2, c.y + d.y * mesh.io - side / 2, side});
    return out;
}

Box depthBox(const Mesh &mesh) {
    const Point2d e = mesh.mean(36, 48); const double side = settings().depthBox * mesh.io;
    return {e.x - side / 2, e.y - settings().depthUp * mesh.io - side / 2, side};
}

static void planes(const Mat3b &bgr, float *rgb) {
    const size_t n = bgr.total();
    for (int y = 0; y < bgr.rows; y++) for (int x = 0; x < bgr.cols; x++) for (int c = 0; c < 3; c++) rgb[size_t(c) * n + size_t(y * bgr.cols + x)] = float(bgr(y, x)[2 - c] / 255.);
}
static Matx23d toBox(Box b, int side) { return {side / b.side, 0, -b.x * side / b.side, 0, side / b.side, -b.y * side / b.side}; }

void segmenterInput(const Mat3b &photo, Box box, float *rgb) {
    Mat3b crop; warpAffine(photo, crop, toBox(box, kSegmenterSide), cv::Size(kSegmenterSide, kSegmenterSide), INTER_AREA); planes(crop, rgb);
}

void depthInput(const Mat3b &photo, Box box, float *rgb) {
    Mat3b crop; const Matx23f M = toBox(box, kDepthSide);
    warpAffine(photo, crop, M, cv::Size(kDepthSide, kDepthSide), kDepthSide > box.side ? INTER_CUBIC : INTER_AREA, BORDER_REPLICATE); planes(crop, rgb);
}

Classes blendClasses(const std::vector<Box> &boxes, const std::vector<float> &probabilities, const Mesh &mesh) {
    const Settings &S = settings(); constexpr int wanted[4] = {0, 1, 5, 3};      // background, hair, others, face skin
    const size_t layer = kSegmenterSide * kSegmenterSide; const int count = int(boxes.size());
    std::vector<Mat1f> placed(size_t(count) * 4);
    parallel(count * 4, 1, [&](int a, int b) {
        for (int i = a; i < b; i++) {
            const Mat1f small(kSegmenterSide, kSegmenterSide, const_cast<float *>(probabilities.data()) + (size_t(i / 4) * kSegmenterClasses + size_t(wanted[i % 4])) * layer);
            Mat back; invertAffineTransform(Mat(toBox(boxes[size_t(i / 4)], kSegmenterSide)), back); warpAffine(small, placed[size_t(i)], back, cv::Size(W, H));
        }
    });
    Classes c; for (Mat1f *m : {&c.wall, &c.hair, &c.known, &c.face}) m->create(H, W);
    const Point2d brows = mesh.mean(17, 27);
    parallel(H, 32, [&](int from, int to) {
        for (int y = from; y < to; y++) for (int x = 0; x < W; x++) {
            double sum[4] = {0, 0, 0, 0}, n = 1e-6;
            for (int k = 0; k < count; k++) {
                const Box &b = boxes[size_t(k)];
                const double g = smooth((std::min({x - b.x, b.x + b.side - x, y - b.y, b.y + b.side - y}) / b.side - S.boxSkip) / S.boxFade);
                if (g <= 0) continue;
                n += g; for (int j = 0; j < 4; j++) sum[j] += g * std::nearbyint(255 * clamp01(double(placed[size_t(k * 4 + j)](y, x)))) / 255;
            }
            const double up = -(Point2d(x, y) - brows).dot(mesh.ey) / mesh.io;
            c.wall(y, x) = float(sum[0] / n); c.hair(y, x) = float(std::max(sum[1] / n, sum[2] / n * smooth((up - S.hatFrom) / S.hatSpan)));
            c.face(y, x) = float(sum[3] / n); c.known(y, x) = float(clamp01(n));
        }
    });
    return c;
}

Mat1f placeDepth(Box b, const std::vector<float> &depth) {
    const Mat1f small(kDepthSide, kDepthSide, const_cast<float *>(depth.data())); const float s = float(b.side / kDepthSide);
    const Matx23f M(s, 0, float(b.x), 0, s, float(b.y)); Mat1f known, out;
    warpAffine(Mat1f(small.size(), 1.f), known, M, cv::Size(W, H)); warpAffine(small, out, M, cv::Size(W, H), INTER_LINEAR);
    out.setTo(std::numeric_limits<float>::quiet_NaN(), known <= .99f); return out;
}

// MARK: Desk

static Vec2d lineFit(const std::vector<double> &x, const std::vector<double> &y) {
    double mx = 0, my = 0, xx = 0, xy = 0; const double n = double(x.size());
    for (size_t i = 0; i < x.size(); i++) { mx += x[i] / n; my += y[i] / n; }
    for (size_t i = 0; i < x.size(); i++) { xx += (x[i] - mx) * (x[i] - mx); xy += (x[i] - mx) * (y[i] - my); }
    const double k = xx > 0 ? xy / xx : 0; return {k, my - k * mx};
}

Occluder findOccluder(const Mat3b &photo, const Mat1b &mask, const Mat1f &hair, const Mesh &mesh) {
    const Settings &S = settings(); const double io = mesh.io, B = S.deskBlur;
    Occluder o; Mat3f I; photo.convertTo(I, CV_32F); const Mat1b on = mask > 127;
    std::vector<double> xs, ends;
    const double below = mesh.shoulder(mesh.p[8].x) + 1.5 * io;
    for (int x = 0; x < W; x++) { int y = H - 1; while (y >= 0 && !on(y, x)) y--; if (y > below && y < H - 4) { xs.push_back(x); ends.push_back(y); } }
    std::vector<double> edge(W, H); std::vector<bool> desk(W, false); bool any = false;
    if (double(xs.size()) > 1.5 * io) {
        std::vector<double> v(W); for (int x = 0; x < W; x++) v[size_t(x)] = interpolate(x, xs, ends);
        const int k = int(.5 * io) | 1; std::vector<double> inside;
        for (int x = int(xs.front()); x <= int(xs.back()); x++) {
            const double e = median(std::vector<double>(v.begin() + std::max(x - k, 0), v.begin() + std::min(x + k + 1, W)));
            if (e < H) { edge[size_t(x)] = e; desk[size_t(x)] = any = true; inside.push_back(e); }
        }
        if (any) {                                         // the real edge: the strongest vertical step near the end of the mask
            Mat1f grey, step; cvtColor(I, grey, COLOR_BGR2GRAY); blur(grey, grey, cv::Size(int(.8 * io) | 1, 1)); Sobel(grey, step, CV_32F, 0, 1, 3); blur(step, step, cv::Size(1, 5)); step = abs(step);
            const int lo = int(std::max(median(inside) - 16, 0.)); std::vector<double> cx, cy, miss, gx, gy;
            for (int x = 0; x < W; x++) if (desk[size_t(x)]) { int best = lo; for (int y = lo; y < std::min(lo + 33, H); y++) if (step(y, x) > step(best, x)) best = y; cx.push_back(x); cy.push_back(best); }
            Vec2d line = lineFit(cx, cy); for (size_t i = 0; i < cx.size(); i++) miss.push_back(std::abs(cy[i] - line[0] * cx[i] - line[1]));
            const double limit = median(miss) + 2; for (size_t i = 0; i < cx.size(); i++) if (miss[i] <= limit) { gx.push_back(cx[i]); gy.push_back(cy[i]); }
            line = lineFit(gx, gy); const std::vector<bool> tight = desk;
            for (int x = 0; x < W; x++) if (tight[size_t(x)]) for (int d = std::max(x - 40, 0); d <= std::min(x + 40, W - 1); d++) desk[size_t(d)] = true;
            for (int x = 0; x < W; x++) edge[size_t(x)] = desk[size_t(x)] ? line[0] * x + line[1] : H;
        }
    }
    o.present = any; o.desk = Mat1f::zeros(H, W); o.band = Mat1b::zeros(H, W); o.low = Mat1b::zeros(H, W); o.source = I;
    Mat1b near; const int reach = int(.35 * io); dilate(on, near, Mat(), cv::Point(-1, -1), reach);
    o.alpha.create(H, W);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) o.alpha(y, x) = std::max(mask(y, x) / 255.f, near(y, x) ? hair(y, x) : 0.f);
    if (!any) return o;
    // Below the edge the clothes are mirrored, so clean cloth can come up from behind the desk. Clothes
    // only: the room beside them stays as it is.
    const Mat1f beside = distanceToZero(on == 0);
    Mat1f mx(H, W), my(H, W); Mat1b mirrored(H, W, uchar(0));
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        const double cut = edge[size_t(x)] - B; const bool d = desk[size_t(x)];
        mx(y, x) = float(x); my(y, x) = float(y > cut && d ? 2 * cut - y : y); mirrored(y, x) = d && y > cut && y < cut + 2 * B + 26 && beside(y, x) < S.deskNear * io;
        if (d) o.desk(y, x) = float(smooth((y - cut) / (2 * B)));
    }
    Mat3f turned, difference(H, W); Mat1f turnedAlpha; remap(I, turned, mx, my, INTER_LINEAR); remap(o.alpha, turnedAlpha, mx, my, INTER_LINEAR);
    o.source = I.clone(); turned.copyTo(o.source, mirrored); subtract(I, o.source, difference);
    const Mat3f calm = gauss(difference, 4); o.rest = Mat3f::zeros(H, W); o.fine = Mat3f::zeros(H, W);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        if (mirrored(y, x)) o.alpha(y, x) = std::max(o.alpha(y, x), turnedAlpha(y, x));
        const Vec3f d = difference(y, x); const float open = 1 - o.desk(y, x); const bool changed = d != Vec3f(0, 0, 0);
        if (changed) { o.rest(y, x) = calm(y, x) * open; o.fine(y, x) = d * open - o.rest(y, x); }
        const float most = std::max({std::abs(d[0]), std::abs(d[1]), std::abs(d[2])});
        o.low(y, x) = most > .6f || o.desk(y, x) > 0; o.band(y, x) = o.desk(y, x) > 0 && on(y, x);
    }
    return o;
}

// MARK: Wall behind the person

namespace {
/// The calmest surface through the border of the hole, coarse to fine.
void laplace(Mat3f &I, const Mat1b &hole) {
    Mat1f keep(I.size()); for (int y = 0; y < I.rows; y++) for (int x = 0; x < I.cols; x++) keep(y, x) = hole(y, x) ? 0.f : 1.f;
    Mat3f known = I.clone(); known.setTo(Scalar::all(0), hole); Mat field;
    for (int k : {64, 32, 16, 8, 4, 2, 1}) {
        const cv::Size size(std::max(I.cols / k, 1), std::max(I.rows / k, 1)); Mat1f n; Mat3f c;
        resize(keep, n, size, 0, 0, INTER_AREA); resize(known, c, size, 0, 0, INTER_AREA);
        const float least = k > 1 ? .3f : .5f; Mat1b fixed(size); Vec3d mean(0, 0, 0); int count = 0;
        for (int y = 0; y < size.height; y++) for (int x = 0; x < size.width; x++) {
            c(y, x) *= 1 / std::max(n(y, x), 1e-3f); fixed(y, x) = n(y, x) > least; if (fixed(y, x)) { mean += Vec3d(c(y, x)); count++; }
        }
        if (field.empty()) { if (!count) { const Scalar m = cv::mean(I, hole == 0); mean = {m[0], m[1], m[2]}; count = 1; } field = Mat3f(size, Vec3f(mean * (1. / count))); }
        else { Mat larger; resize(field, larger, size, 0, 0, INTER_LINEAR); field = larger; }
        relax(field, fixed, c, k > 2 ? 75 : 36);
    }
    Mat3f filled = field; filled.copyTo(I, hole);
}

/// Structure tensor of the known wall, carried into the hole by blurs of growing width. xx, xy, yy.
Mat3f tensor(const Mat3f &I, const Mat1b &hole, double rho, cv::Rect box) {
    const cv::Rect wide = grow(box, cvCeil(8 * rho * 4) + 3, I.size()), source = grow(wide, 2, I.size());
    Mat1b ok; erode(hole == 0, ok, Mat::ones(3, 3, CV_8U), cv::Point(-1, -1), 1, BORDER_CONSTANT, Scalar(255));
    Mat3f calm; GaussianBlur(I(source), calm, cv::Size(3, 3), 0); Mat4f J = Mat4f::zeros(I.size());
    Mat3f gx, gy; Sobel(calm, gx, CV_32F, 1, 0, 3, .125); Sobel(calm, gy, CV_32F, 0, 1, 3, .125);
    eachRow(wide.height, [&](int i) {
        const int y = wide.y + i;
        for (int x = wide.x; x < wide.br().x; x++) if (ok(y, x)) { const Vec3f a = gx(y - source.y, x - source.x), b = gy(y - source.y, x - source.x); J(y, x) = {a.dot(a), a.dot(b), b.dot(b), 1}; }
    });
    Mat3f out(box.size(), Vec3f(0, 0, 0)), last; Mat1f left(box.size(), 1.f);
    for (double s : {rho, 2 * rho, 4 * rho, 8 * rho}) {
        const Mat4f v = gauss(J, s, box); last.create(box.size());
        eachRow(box.height, [&](int y) { for (int x = 0; x < box.width; x++) {
            const Vec4f &q = v(y, x); const Vec3f m = Vec3f(q[0], q[1], q[2]) * (1 / std::max(q[3], 1e-4f)); const float t = clamp01(q[3] / .1f);
            out(y, x) += left(y, x) * t * m; left(y, x) *= 1 - t; last(y, x) = m;
        } });
    }
    for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) out(y, x) += left(y, x) * last(y, x);
    return out;
}

/// Coherence transport (after Bornemann and Maerz 2007): the hole is closed ring by ring, every pixel
/// is the mean of the known pixels around it, taken mostly along the direction of the structure.
/// What lies deeper than `depth` is filled smoothly if any of it is in `seen`, else it keeps the photo.
Mat3f transport(const Mat3f &I, const Mat1b &hole, double depth, const Mat1b &seen) {
    constexpr int eps = 8; constexpr float kappa = 150, quiet = 1; const double rho = 3.5;
    const int w = I.cols, h = I.rows, span = w + 2 * eps;
    const Mat1f d = distanceToZero(hole); Mat1b rim(h, w), deep(h, w); std::vector<std::vector<cv::Point>> rings;
    bool anyDeep = false;
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        const float v = d(y, x); const bool in = v > 0 && v <= depth; rim(y, x) = in; deep(y, x) = v > depth; anyDeep |= v > depth && !seen.empty() && seen(y, x);
        if (in) { const size_t ring = size_t(std::ceil(v)); if (rings.size() <= ring) rings.resize(ring + 1); rings[ring].emplace_back(x, y); }
    }
    Mat3f out = I.clone(); const cv::Rect box = boundingRect(rim); if (box.empty()) return out;
    const Mat3f J = tensor(I, hole, rho, box);
    // Colours and known flags with a margin, so neighbours never leave the arrays.
    Mat4f P; { Mat4f c(h, w); eachRow(h, [&](int y) { for (int x = 0; x < w; x++) { const Vec3f &v = I(y, x); c(y, x) = {v[0], v[1], v[2], 0}; } }); copyMakeBorder(c, P, eps, eps, eps, eps, BORDER_REPLICATE); }
    Mat1f K = Mat1f::zeros(h + 2 * eps, span); for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) K(y + eps, x + eps) = hole(y, x) ? 0.f : 1.f;
    std::vector<int> offset; std::vector<float> ox, oy, inverse;
    for (int y = -eps; y <= eps; y++) for (int x = -eps; x <= eps; x++) if (x * x + y * y <= eps * eps && (x || y)) { offset.push_back(y * span + x); ox.push_back(float(x)); oy.push_back(float(y)); inverse.push_back(1 / std::hypot(float(x), float(y))); }
    const int n = int(offset.size()); Vec4f *colour = P.ptr<Vec4f>(); float *known = K.ptr<float>();
    for (const auto &ring : rings) {
        parallel(int(ring.size()), 64, [&](int a, int b) {
            float power[256], weight[256]; int at[256];
            for (int i = a; i < b; i++) {
                const cv::Point p = ring[size_t(i)]; const int here = (p.y + eps) * span + p.x + eps; const Vec3f &j = J(p.y - box.y, p.x - box.x);
                const float tr = j[0] + j[2], df = std::hypot(j[0] - j[2], 2 * j[1]), th = .5f * std::atan2(2 * j[1], j[0] - j[2]), ratio = df / (tr + 1e-6f);
                const float mu = kappa * ratio * ratio * tr / (tr + quiet * quiet * .1f) / (2 * eps * eps), c = std::cos(th), s = std::sin(th);
                int m = 0;
                for (int k = 0; k < n; k++) if (known[here + offset[size_t(k)]] > 0) { const float q = c * ox[size_t(k)] + s * oy[size_t(k)]; power[m] = -mu * q * q; weight[m] = inverse[size_t(k)]; at[m++] = here + offset[size_t(k)]; }
                if (!m) continue;
                vvexpf(power, power, &m); Vec4f sum(0, 0, 0, 0); float total = 0;
                for (int k = 0; k < m; k++) { const float g = weight[k] * power[k] + 1e-9f; total += g; sum += g * colour[at[k]]; }
                colour[here] = sum * (1 / total);          // not read in this ring: its flag is still 0
            }
        });
        for (cv::Point p : ring) known[(p.y + eps) * span + p.x + eps] = 1;
    }
    for (const auto &ring : rings) for (cv::Point p : ring) { const Vec4f &v = colour[(p.y + eps) * span + p.x + eps]; out(p) = {v[0], v[1], v[2]}; }
    if (anyDeep) laplace(out, deep);
    return out;
}

Mat1b ellipse(double r) { return getStructuringElement(MORPH_ELLIPSE, cv::Size(2 * int(r) + 1, 2 * int(r) + 1)); }
Mat1b grown(const Mat1b &m, int by) { Mat1b out; dilate(m, out, Mat(), cv::Point(-1, -1), by); return out; }

/// Weighted Gaussian mean of a colour picture.
Mat3f meanOver(const Mat3f &I, const Mat1f &w, double s, double least, cv::Rect box) {
    Mat4f v(I.size()); parallel(I.rows, 32, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < I.cols; x++) { const float k = w(y, x); const Vec3f &c = I(y, x); v(y, x) = {c[0] * k, c[1] * k, c[2] * k, k}; } });
    const Mat4f g = gauss(v, s, box); Mat3f out(box.size());
    parallel(box.height, 32, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < box.width; x++) { const Vec4f &q = g(y, x); const float k = 1 / std::max(q[3], float(least)); out(y, x) = {q[0] * k, q[1] * k, q[2] * k}; } });
    return out;
}

struct Layers { Mat1f alpha; Mat3f wall; };

/// Person share of every pixel near the mask from its place between wall and person colours.
Layers makeLayers(const Mat3f &I, const Mat1f &m, double io, bool wantWall) {
    const Settings &S = settings(); const double k = io / 95, reach = S.wispReach * k, rim = S.rimReach * k; const cv::Rect all = frameOf(I);
    const Mat1b on = m > .5f, off = on == 0; const Mat1f in = distanceToZero(on), away = distanceToZero(off);
    Mat1f sd(H, W), core(H, W); Mat1b first(H, W);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
        const float v = sd(y, x) = on(y, x) ? in(y, x) - .5f : .5f - away(y, x); core(y, x) = v > 3 * k && v < 12 * k ? 1.f : 0.f; first(y, x) = v > -reach ? 255 : 0;
    } });
    // Everything below happens within this distance of the mask.
    const cv::Rect box = grow(boundingRect(on), cvCeil(3.2 * reach) + 4, I.size());
    const Mat3f C = meanOver(I, core, 4 * k, 1e-5, all);
    // A first wall far from all hair, then thin lines in the colour of the hair: wisps.
    const Mat3f B0 = transport(I, first, reach + 4, {}); Mat3f D(H, W); D = C - B0; D = Mat3f(gauss(D, 3 * k));
    Mat1f q(H, W), beyond(H, W), hat, ring(H, W);
    parallel(H, 32, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < W; x++) {
        const Vec3f u = D(y, x) * (1 / std::max(float(norm(D(y, x))), 8.f)); q(y, x) = I(y, x).dot(u); beyond(y, x) = (I(y, x) - B0(y, x)).dot(u); ring(y, x) = sd(y, x) < -reach && sd(y, x) > -3.2 * reach ? 1.f : 0.f; } });
    Mat1f opened; morphologyEx(q, opened, MORPH_OPEN, ellipse(std::nearbyint(S.wispThin * k / 2))); hat = q - opened;
    Mat1f usual = gauss(Mat1f(hat.mul(ring)), 12 * k, box); const Mat1f rings = gauss(ring, 12 * k, box);
    Mat1b wisp = Mat1b::zeros(H, W), joined(H, W);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        if (box.contains(cv::Point(x, y)) && sd(y, x) > -reach && sd(y, x) < 0) {
            const double u = usual(y - box.y, x - box.x) / std::max(rings(y - box.y, x - box.x), 1e-5f); wisp(y, x) = hat(y, x) > S.wispGain * u + S.wispFloor && beyond(y, x) > S.wispFloor;
        }
        joined(y, x) = wisp(y, x) || sd(y, x) > -1.5;
    }
    morphologyEx(joined, joined, MORPH_CLOSE, Mat::ones(3, 3, CV_8U)); Mat1i label; const int labels = connectedComponents(joined, label, 8); std::vector<bool> held(size_t(labels), false);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) if (on(y, x)) held[size_t(label(y, x))] = true;
    held[0] = false; for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) wisp(y, x) = wisp(y, x) && held[size_t(label(y, x))];
    dilate(wisp, wisp, ellipse(S.wispGrow)); Mat1b zone(H, W); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) zone(y, x) = sd(y, x) > -rim || wisp(y, x);
    // The wall again with all that is wall; strip pixels unlike the first fill but not towards the hair are wall too.
    Mat3f B = transport(I, zone, rim + 4, {}), E = I - B; E = Mat3f(gauss(E, 1)); Mat1b sure(H, W);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
        sure(y, x) = 0; if (!zone(y, x) || sd(y, x) >= -S.clear * k) continue;
        const Vec3f d = C(y, x) - B(y, x), e = E(y, x); const double l = norm(e); sure(y, x) = l > S.plainLevels && e.dot(d) / std::max(l * norm(d), 1.) < S.plainCosine;
    } });
    morphologyEx(sure, sure, MORPH_OPEN, Mat::ones(3, 3, CV_8U)); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) zone(y, x) = zone(y, x) && !sure(y, x);
    // Deep inside the person the share is 1 whatever the wall is; holes of the mask are another matter.
    Mat1b seen(H, W); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) seen(y, x) = wantWall || sd(y, x) < S.solidTo * k;
    B = transport(I, zone, S.wallDepth * k, seen);
    Layers out; out.alpha = Mat1f::zeros(H, W); Mat1f some = Mat1f::zeros(H, W);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) if (zone(y, x)) {
        const Vec3f d = C(y, x) - B(y, x); const double n = d.dot(d), noise = S.quiet * std::sqrt(3 * n), t = clamp01(((I(y, x) - B(y, x)).dot(d) - noise) / std::max(n - noise, 1.));
        const double c = n / (n + 3 * S.alike * S.alike), a = c * t + (1 - c) * (sd(y, x) > -rim ? m(y, x) : 0.f), g = smooth((sd(y, x) - S.solidFrom * k) / ((S.solidTo - S.solidFrom) * k)), v = a * (1 - g) + g;
        if (v >= .02) { out.alpha(y, x) = float(v); some(y, x) = 1; }
    } });
    if (!wantWall) return out;
    const Mat1f soft = gauss(some, S.seam * k); out.wall = I.clone();
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) if (zone(y, x)) { const float v = smooth(2 * soft(y, x)); out.wall(y, x) += v * (B(y, x) - I(y, x)); }
    return out;
}

/// Where the mask says person and the segmenter says wall, the colour decides.
Classes agreed(const Mat3f &I, const Mat1f &mask, const Classes &c, const Mesh &mesh) {
    const Settings &S = settings(); const double io = mesh.io; Classes out = c;
    std::vector<Point2f> f, hull; for (int i = 0; i < 68; i++) f.emplace_back(Point2f(mesh.p[size_t(i)])); convexHull(f, hull); std::vector<cv::Point> line; for (Point2f q : hull) line.emplace_back(int(q.x), int(q.y));
    Mat1b face = Mat1b::zeros(H, W); fillConvexPoly(face, line, Scalar(1));
    if (1 - mean(c.wall, face)[0] < S.trustFace) { out.known = Mat1f::zeros(H, W); return out; }
    const Mat1f d = distanceToZero(mask < 127); out.wall = c.wall.clone(); out.hair = c.hair.clone(); Mat1b argued(H, W);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
        const double ok = 1 - smooth((d(y, x) / io - S.widerFrom) / S.widerSpan); out.wall(y, x) = float(1 - (1 - c.wall(y, x)) * ok); out.hair(y, x) = float(c.hair(y, x) * ok);
        argued(y, x) = mask(y, x) / 255 > .6f && c.wall(y, x) > 0;
    } });
    const cv::Rect box = boundingRect(argued); if (box.empty()) return out;
    const Mat3f calm = gauss(I, S.colourSoft * io); Mat1f sureHair(H, W), sureWall(H, W);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) { const float person = mask(y, x) / 255; sureHair(y, x) = out.hair(y, x) > .6f && person > .9f; sureWall(y, x) = out.wall(y, x) > .5f && person < .1f; } });
    const Mat3f h = meanOver(calm, sureHair, S.colourReach * io, 1e-6, box), w = meanOver(calm, sureWall, S.colourReach * io, 1e-6, box); Mat1f vote = Mat1f::zeros(H, W);
    eachRow(box.height, [&](int i) { for (int j = 0; j < box.width; j++) {
        const cv::Point p(box.x + j, box.y + i); const double dh = norm(calm(p) - h(i, j)), dw = norm(calm(p) - w(i, j));
        vote(p) = float(smooth((dw / (dw + dh + 4) - S.likeFrom) / S.likeSpan) * smooth((mask(p) / 255. - .6) / .3));
    } });
    vote = Mat1f(gauss(vote, S.colourSoft * io));
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) { const float v = c.known(y, x) > 0 ? vote(y, x) : 0.f, b = out.wall(y, x); out.hair(y, x) = std::max(out.hair(y, x), b > .3f ? v : 0.f); out.wall(y, x) = b * (1 - v); } });
    return out;
}
}

Matte strandMatte(const Mat3f &source, const Mat1f &mask, const Classes &classes, const Mesh &mesh, bool subject) {
    const Settings &S = settings(); const double io = mesh.io;
    Mat3f I = cv::min(cv::max(source, Scalar::all(0)), Scalar::all(255));
    const Classes c = agreed(I, mask, classes, mesh);
    // Near hair the segmenter's background replaces the person mask.
    Mat1f m(H, W); { const Mat1f d = distanceToZero(c.hair < .4f), soft = gauss(c.hair, .1 * io);
        eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
            const double t = soft(y, x) > .02f ? (1 - smooth((d(y, x) / io - S.hairNear * .6) / (S.hairNear * .4))) * c.known(y, x) : 0;
            m(y, x) = float(mask(y, x) / 255. * (1 - t) + clamp01(1.04 - 1.12 * c.wall(y, x)) * t);
        } }); }
    // Inside the head outline there is no wall. The cut-out of the main subject knows headphones and
    // microphones, which the segmenter calls wall: without hair near, the cut-out decides.
    Mat1b inner(H, W); { const Mat1f deep = distanceToZero(headOutline(mesh)), deepMask = subject ? distanceToZero(mask > 230) : Mat1f(), hairy = subject ? Mat1f(gauss(classes.hair, S.thing * io)) : Mat1f();
        eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
            const float v = mask(y, x); const bool sure = classes.wall(y, x) < .2f && classes.known(y, x) > .9f, thing = subject && hairy(y, x) < .3f && v > 60;
            inner(y, x) = (deep(y, x) > S.inner * io && (v > 230 || sure)) || (thing && deepMask(y, x) > S.thingInner * io);
            if (inner(y, x)) m(y, x) = 1; else if (thing) m(y, x) = std::max(m(y, x), v / 255);
        } }); }
    // Three zones near hair: person, wall, not sure.
    const Mat1f toHair = distanceToZero(c.hair < .3f), inside = distanceToZero(m > .5f); Mat1f t(H, W); Mat1b person(H, W), wall(H, W), maybe(H, W), open(H, W);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
        t(y, x) = float((1 - smooth((toHair(y, x) / io - .22) / .12)) * c.known(y, x)); const bool near = t(y, x) > .02f;
        person(y, x) = (inside(y, x) > std::max(.045 * io, 3.) && c.wall(y, x) < .1f) || inner(y, x);
        maybe(y, x) = (near && (1 - c.wall(y, x) > S.faint + .02 || c.hair(y, x) > S.faint || m(y, x) > .06f)) || person(y, x);
    } });
    const Mat1b around = grown(maybe, 2);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
        const bool near = t(y, x) > .02f, fg = person(y, x); wall(y, x) = !around(y, x) || (!near && !fg && m(y, x) < .5f);
        person(y, x) = fg || (!near && m(y, x) >= .5f); open(y, x) = near && !person(y, x) && !wall(y, x);
    } });
    cv::Rect box = boundingRect(open);
    Layers base = makeLayers(I, m, io, box.empty());
    if (box.empty()) return {base.alpha, base.wall};
    box = grow(box, 4, I.size());
    Mat3f colour = I(box) * (1 / 255.); Mat1f prior(box.size()); for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) prior(y, x) = float(clamp01(1.04 - 1.12 * c.wall(box.y + y, box.x + x)));
    const Mat1f solved = closedFormMatte(colour, person(box), wall(box), prior);
    Mat1f share(H, W); eachRow(H, [&](int y) { for (int x = 0; x < W; x++) share(y, x) = smooth((t(y, x) - .1f) / .6f); });
    share = Mat1f(gauss(share, 1.5)); Matte out; out.alpha.create(H, W); Mat1b hole(H, W);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
        const bool in = box.contains(cv::Point(x, y)); const float v = clamp01(((in ? solved(y - box.y, x - box.x) : base.alpha(y, x)) - .1f) / .8f), k = share(y, x);
        const float a = base.alpha(y, x) * (1 - k) + v * k; out.alpha(y, x) = a < .03f ? 0.f : a; hole(y, x) = out.alpha(y, x) > 0;
    } });
    const Mat3f behind = transport(I, grown(hole, 1), S.wallDepth * io / 95, hole); out.wall = I.clone(); behind.copyTo(out.wall, hole);
    return out;
}
}
