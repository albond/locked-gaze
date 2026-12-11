// Points, depth and light of the head: mesh of 106 points, 3D face model with a skull, small forms
// from the depth network, and how a turn changes the light.
#include "LGOneFrameCore.h"
#include "LGOneFrameFace.h"
#include "LGOneFrameMath.h"
#include <opencv2/imgproc.hpp>
#define ACCELERATE_NEW_LAPACK
#include <Accelerate/Accelerate.h>

using namespace cv;
namespace oneframe {

// MARK: Mesh

double Mesh::shoulder(double x) const { return interpolate(x, shoulderX, shoulderY); }
Point2d Mesh::mean(int from, int to) const { Point2d s(0, 0); for (int i = from; i < to; i++) s += p[size_t(i)]; return s / double(to - from); }

Mat1b onePerson(const Mat1b &mask, const std::vector<Point2d> &face) {
    Mat1i label; connectedComponents(mask > 127, label);
    const double sx = double(W) / mask.cols, sy = double(H) / mask.rows;
    const int k = label(std::clamp(int(face[30].y / sy), 0, mask.rows - 1), std::clamp(int(face[30].x / sx), 0, mask.cols - 1));
    if (k == 0) return mask;
    Mat1b piece = label == k, out; dilate(piece, piece, Mat::ones(5, 5, CV_8U));
    bitwise_and(mask, piece, out); return out;
}

// MARK: Which pixels are the person and the head

bool takeSubject(Mat1b &subject, const Mat1b &person, const Mat1f &wall, const Mesh &mesh) {
    const Settings &S = settings(); const auto &f = mesh.p; const double io = mesh.io; Mat1i label; connectedComponents(subject > 127, label);
    const int k = label(std::clamp(int(f[30].y), 0, H - 1), std::clamp(int(f[30].x), 0, W - 1)); if (k == 0) return false;
    Mat1b piece = label == k; dilate(piece, piece, Mat::ones(7, 7, CV_8U)); bitwise_and(subject, piece, subject);
    std::vector<cv::Point> line; for (int i = 0; i < 17; i++) line.emplace_back(int(f[size_t(i)].x), int(f[size_t(i)].y)); for (int i = 26; i > 16; i--) line.emplace_back(int(f[size_t(i)].x), int(f[size_t(i)].y));
    Mat1b face = Mat1b::zeros(H, W); fillPoly(face, std::vector<std::vector<cv::Point>>{line}, Scalar(1)); const Mat1f away = distanceToZero(face == 0);
    const int chin = int(std::min(f[8].y, double(H))); int all = 0, held = 0, added = 0; double wallShare = 0;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        const bool in = subject(y, x) > 127; if (face(y, x)) { all++; held += in; }
        if (in && person(y, x) < 60 && y < chin && away(y, x) < S.subjectNear * io) { added++; wallShare += wall(y, x); }
    }
    const double add = added / (io * io);
    return all && held >= S.subjectKeep * all && add <= S.subjectAdd && !(add > S.subjectBody && wallShare < S.subjectWall * added);
}

Mat1b headOutline(const Mesh &mesh) {
    // The jaw closed over the hair outline, which may run either way round: the order with the shorter joints.
    const auto &f = mesh.p; std::vector<cv::Point> line; auto add = [&](int i) { line.emplace_back(cvRound(f[size_t(i)].x), cvRound(f[size_t(i)].y)); };
    for (int i = 0; i < 17; i++) add(i);
    if (norm(f[85] - f[16]) + norm(f[68] - f[0]) < norm(f[68] - f[16]) + norm(f[85] - f[0])) for (int i = 85; i >= 68; i--) add(i); else for (int i = 68; i < 86; i++) add(i);
    Mat1b out = Mat1b::zeros(H, W); fillPoly(out, std::vector<std::vector<cv::Point>>{line}, Scalar(1)); return out;
}

HeadArea findHead(const Mat1b &mask, const Classes &c, const Mesh &mesh) {
    const Settings &S = settings(); const auto &f = mesh.p; const double io = mesh.io; HeadArea out; const Mat1b outline = headOutline(mesh);
    const Mat1f seen = gauss(Mat1f(cv::max(c.hair, c.face)), .05 * io), wall = gauss(c.wall, .02 * io); out.sure.create(H, W); Mat1b head(H, W);
    std::vector<bool> looked(W, false); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) if (c.known(y, x) > .5f) looked[size_t(x)] = true;
    const Point2d nose = mesh.mean(27, 31);
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) {
        // Above the boxes of the segmenter nobody has looked: a tall hat or hair stays one piece.
        const bool sure = seen(y, x) > S.headSure || (c.known(y, x) <= .5f && y < f[27].y && mask(y, x) >= 230 && looked[size_t(x)]); out.sure(y, x) = sure;
        head(y, x) = outline(y, x) && (sure || !((wall(y, x) > S.room && mask(y, x) < 230) || std::abs((Point2d(x, y) - nose).dot(mesh.ex)) > S.skull * io));
    } });
    const int side = int(.1 * io) | 1; morphologyEx(head, head, MORPH_OPEN, getStructuringElement(MORPH_ELLIPSE, cv::Size(side, side)));
    const cv::Point tip(std::clamp(int(f[30].x), 0, W - 1), std::clamp(int(f[30].y), 0, H - 1)); Mat1i label; connectedComponents(head, label);
    if (const int k = label(tip)) out.oval = (label == k) / 255; else out.oval = outline;
    // Hair hangs on the head or on other hair; a shine on wet clothes or somebody else's hair does not.
    Mat1b apart(H, W); eachRow(H, [&](int y) { for (int x = 0; x < W; x++) apart(y, x) = c.hair(y, x) < S.headSure && !out.oval(y, x); });
    connectedComponents(distanceToZero(apart) < S.hairGap * io, label); const int mine = label(tip); out.hair = c.hair.clone();
    eachRow(H, [&](int y) { for (int x = 0; x < W; x++) if (label(y, x) != mine) out.hair(y, x) = 0; });
    return out;
}

bool bearded(const Mat3b &photo, const Mat1f &face, const Mesh &mesh) {
    const Settings &S = settings(); const auto &f = mesh.p; const double io = mesh.io; const Mat1b skin = face > .5f;
    const cv::Rect box = grow(boundingRect(skin), cvCeil(.3 * io) + 8, skin.size()); if (box.empty()) return false;
    Mat1b inside, lips = Mat1b::zeros(H, W); erode(skin, inside, Mat::ones(3, 3, CV_8U), cv::Point(-1, -1), std::max(int(.03 * io), 1)); inside = inside(box);
    Mat1f in; inside.convertTo(in, CV_32F, 1 / 255.);
    auto mean = [&](const Mat1f &a, double s) { // smoothing that never looks outside the face
        const double sigma = std::max(s * io, .5); Mat1f v = gauss(Mat1f(a.mul(in)), sigma); const Mat1f w = gauss(in, sigma); eachRow(v.rows, [&](int y) { for (int x = 0; x < v.cols; x++) v(y, x) /= std::max(w(y, x), 1e-3f); }); return v;
    };
    Mat1f part[3], light(box.size()); for (Mat1f &p : part) p.create(box.size());
    eachRow(box.height, [&](int y) { for (int x = 0; x < box.width; x++) {
        const Vec3b &v = photo(box.y + y, box.x + x); float sum = 0; for (int k = 0; k < 3; k++) sum += part[k](y, x) = std::pow(v[k] / 255.f, 2.2f) + .002f; light(y, x) = std::log(sum / 3);
    } });
    Mat1f smoothed[3]; for (int k = 0; k < 3; k++) smoothed[k] = mean(part[k], .03);
    Mat1f fine = mean(light, .008) - mean(light, .02); fine = mean(Mat1f(fine.mul(fine)), .05); Mat1f strands(box.size()), dark(box.size()), red(box.size()), score = Mat1f::zeros(box.size());
    eachRow(box.height, [&](int y) { for (int x = 0; x < box.width; x++) {
        const float b = smoothed[0](y, x) + 1e-4f, g = smoothed[1](y, x) + 1e-4f, r = smoothed[2](y, x) + 1e-4f; strands(y, x) = .5f * std::log(fine(y, x) + 1e-7f); dark(y, x) = std::log((b + g + r) / 3); red(y, x) = std::log(r / g);
    } });
    Point2d down = f[8] - f[27]; down /= norm(down); auto below = [&](int y, int x) { return (Point2d(box.x + x, box.y + y) - f[33]).dot(down) / io; };
    auto aside = [&](int y, int x) { const Point2d d = Point2d(box.x + x, box.y + y) - f[33]; return std::abs(d.x * down.y - d.y * down.x) / io; };
    std::vector<double> own[3]; for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) if (inside(y, x)) { const double h = below(y, x); if (h < -.05 && h > -.6 && aside(y, x) < .45) { own[0].push_back(strands(y, x)); own[1].push_back(dark(y, x)); own[2].push_back(red(y, x)); } }
    if (own[0].size() < 50) return false;
    const double bare[3] = {median(own[0]), median(own[1]), median(own[2])};
    eachRow(box.height, [&](int y) { for (int x = 0; x < box.width; x++) if (inside(y, x)) score(y, x) = float(strands(y, x) - bare[0] - .5 * std::clamp(dark(y, x) - bare[1], -1.6, 1.) - 2 * std::clamp(red(y, x) - bare[2], -.6, .5)); });
    score = mean(score, .03);
    std::vector<cv::Point> line; for (int i = 48; i < 60; i++) line.emplace_back(cvRound(f[size_t(i)].x), cvRound(f[size_t(i)].y)); fillPoly(lips, std::vector<std::vector<cv::Point>>{line}, Scalar(1)); dilate(lips, lips, Mat::ones(3, 3, CV_8U), cv::Point(-1, -1), std::max(int(.05 * io), 1));
    const double lip = (f[57] - f[33]).dot(down) / io, chin = (f[8] - f[33]).dot(down) / io, from = std::max(lip + .12 * (chin - lip) + .05, .08); std::vector<double> found;
    for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) if (inside(y, x) && !lips(box.y + y, box.x + x) && below(y, x) > from && aside(y, x) < .38) found.push_back(score(y, x));
    return found.size() > 20 && median(found) > S.beardLimit;
}

namespace {
/// A line of samples of the softened mask, at places given in px of the full picture.
struct Sampler {
    Mat1f soft;
    explicit Sampler(const Mat1b &mask) { mask.convertTo(soft, CV_32F, 1 / 255.); GaussianBlur(soft, soft, cv::Size(3, 3), 0); }
    std::vector<float> operator()(const std::vector<Point2d> &at) const {
        Mat1f x(1, int(at.size())), y(1, int(at.size())), v;
        for (int i = 0; i < x.cols; i++) { x(0, i) = float(at[size_t(i)].x / 2); y(0, i) = float(at[size_t(i)].y / 2); }
        remap(soft, v, x, y, INTER_LINEAR, BORDER_CONSTANT, Scalar(0));
        return {v.begin(), v.end()};
    }
};
}

Mesh makeMesh(const std::vector<Point2d> &f, const Mat1b &mask) {
    constexpr double step = .01, start = .3, rad = CV_PI / 180;
    Mesh m; m.p = f;
    const Sampler sample(mask);
    const Point2d c = (m.mean(36, 48) + m.mean(27, 31)) / 2, across = f[45] - f[36];
    const double scale = norm(across), roll = std::atan2(across.y, across.x);
    auto ray = [&](double angle, double stop) {
        std::vector<Point2d> at(size_t(std::ceil((stop - start) / step)));
        for (size_t i = 0; i < at.size(); i++) at[i] = c + (start + double(i) * step) * scale * Point2d(std::cos(angle), std::sin(angle));
        return at;
    };
    auto exitOf = [](const std::vector<float> &v) { size_t k = 0; while (k < v.size() && !(v[k] < .5f)) k++; return k < v.size() ? k : 0; };
    auto radius = [&](const std::vector<float> &v, size_t k) {
        const double r0 = (start + double(k - 1) * step) * scale, r1 = (start + double(k) * step) * scale;
        return r0 + (double(v[k - 1]) - .5) / std::max(double(v[k - 1] - v[k]), 1e-6) * (r1 - r0);
    };
    // Hair outline: where 18 rays over the head leave the person.
    double first = 0, last = 0;
    for (int i = 0; i < 18; i++) {
        const double a = (-175 + 10. * i) * rad + roll;
        const auto at = ray(a, 6); auto v = sample(at);
        for (size_t k = 0; k < v.size(); k++) { const double x = at[k].x / 2, y = at[k].y / 2; if (!(x >= 0 && x < W / 2 - 1 && y >= 0 && y < H / 2 - 1)) v[k] = -1; }
        const size_t k = exitOf(v);
        const double r = k > 0 && v[k] >= 0 ? radius(v, k) : (start + double(k > 0 ? k : v.size() - 1) * step) * scale;
        m.p.push_back(c + r * Point2d(std::cos(a), std::sin(a)));
        if (i == 0) first = r;
        last = r;
    }
    // Shoulders: ten columns, first place below the chin where the person begins and stays.
    const Mat1f &soft = sample.soft;
    const double chin = f[8].y;
    const int b0 = std::clamp(int((chin + .5 * scale) / 2), 0, H / 2), b1 = std::clamp(int(std::min(chin + 2 * scale, 715.) / 2), 0, H / 2);
    double sum = 0; int64_t count = 0;
    for (int y = b0; y < b1; y++) for (int x = 0; x < soft.cols; x++) if (soft(y, x) > .5f) { sum += x; count++; }
    const double middle = count ? sum / double(count) * 2 : (f[5].x + f[11].x) / 2, top = chin + .2 * scale;
    const int rows = int(std::ceil(719 - top)), run = std::max(int(.4 * scale / 2), 1);
    if (rows < 1) throw BadInput("The chin is at the lower edge of the picture");
    double highest = H;
    for (double k : {-3.2, -2.9, -2.6, -2.3, -2., 2., 2.3, 2.6, 2.9, 3.2}) {
        const double x = middle + k * scale;
        std::vector<Point2d> at; for (int i = 0; i < rows; i++) at.emplace_back(x, top + i);
        const auto v = sample(at);
        int found = rows - 1, inside = 0;
        for (int i = 0; i < rows; i++) {
            inside += v[size_t(i)] > .5f; if (i >= run) inside -= v[size_t(i - run)] > .5f;
            if (i >= run - 1 && inside >= run * .95) { found = i - run + 1; break; }
        }
        m.p.emplace_back(x, top + found); highest = std::min(highest, top + found);
    }
    // Neck: both edges of the person in three rows between the jaw corners and the shoulders.
    const double upper = std::min(f[4].y, f[12].y);
    const int centre = std::clamp(int(middle / 2), 0, soft.cols - 1), left = std::max(int((f[4].x - .3 * scale) / 2), 0), right = std::min(int((f[12].x + .3 * scale) / 2), soft.cols - 1);
    for (double k : {.25, .5, .75}) {
        const double y = upper + k * std::max(highest - upper, 1.);
        const float *row = soft.ptr<float>(std::clamp(int(std::min(y, 718.) / 2), 0, soft.rows - 1));
        if (!(row[centre] > .5f)) { m.p.emplace_back(middle, y); m.p.emplace_back(middle, y); continue; }
        int l = centre, r = centre;
        while (l > left && row[l - 1] > .5f) l--;
        while (r < right && row[r + 1] > .5f) r++;
        m.p.emplace_back(l * 2., y); m.p.emplace_back(r * 2. + 2, y);
    }
    // Sides of the head below the horizontal.
    for (double degrees : {15., 35., 145., 165.}) {
        const double a = degrees * rad + roll; const auto v = sample(ray(a, 2)); const size_t k = exitOf(v);
        m.p.push_back(c + (k > 0 ? radius(v, k) : degrees < 90 ? last : first) * Point2d(std::cos(a), std::sin(a)));
    }
    const Point2d e = m.mean(42, 48) - m.mean(36, 42);
    m.io = norm(e); m.ex = e / m.io; m.ey = {-m.ex.y, m.ex.x};
    std::vector<Point2d> s(m.p.begin() + 86, m.p.begin() + 96);
    std::stable_sort(s.begin(), s.end(), [](Point2d a, Point2d b) { return a.x < b.x; });
    for (Point2d q : s) { m.shoulderX.push_back(q.x); m.shoulderY.push_back(q.y); }
    return m;
}

// MARK: Depth

namespace {
/// The 68 face points on the canonical model.
constexpr int kModelOf68[68] = {162,234,93,58,172,136,149,148,152,377,378,365,397,288,323,454,389, 71,63,105,66,107,336,296,334,293,301, 168,197,5,4, 75,97,2,326,305,
    33,160,158,133,153,144, 362,385,387,263,373,380, 61,39,37,0,267,269,291,405,314,17,84,181, 78,82,13,312,308,317,14,87};

/// The model in eye distances from the point between the eyes, y down.
const std::vector<Point3d> &model() {
    static const std::vector<Point3d> points = [] {
        std::vector<Point3d> v; for (auto &p : kFacePoints) v.emplace_back(p[0], -p[1], p[2]);
        const Point3d a = (v[33] + v[133]) * .5, b = (v[362] + v[263]) * .5, middle = (a + b) * .5; const double unit = norm(b - a);
        for (auto &p : v) p = (p - middle) * (1 / unit);
        return v;
    }();
    return points;
}

/// Scaled orthographic pose of the model on the points, robust; lips are left out.
Pose3 fitPose(const std::vector<Point2d> &f) {
    constexpr int n = 48;
    Mat1d P(n, 4), q(n, 2); std::vector<double> w(n, 1), e(n);
    for (int i = 0; i < n; i++) { const Point3d &v = model()[size_t(kModelOf68[i])]; P(i, 0) = v.x; P(i, 1) = v.y; P(i, 2) = v.z; P(i, 3) = 1; q(i, 0) = f[size_t(i)].x; q(i, 1) = f[size_t(i)].y; }
    Pose3 out;
    for (int round = 0; round < 10; round++) {
        Mat1d A = P.clone(), b = q.clone(), M;
        for (int i = 0; i < n; i++) { A.row(i) *= w[size_t(i)]; b.row(i) *= w[size_t(i)]; }
        solve(A, b, M, DECOMP_SVD);
        SVD svd(Mat(M.rowRange(0, 3).t()));
        const Mat1d R2 = svd.u * svd.vt; out.scale = (svd.w.at<double>(0) + svd.w.at<double>(1)) / 2;
        const Vec3d r0(R2(0, 0), R2(0, 1), R2(0, 2)), r1(R2(1, 0), R2(1, 1), R2(1, 2)), r2 = r0.cross(r1);
        for (int k = 0; k < 3; k++) { out.R(0, k) = r0[k]; out.R(1, k) = r1[k]; out.R(2, k) = r2[k]; }
        auto place = [&](int i) { const Vec3d v(P(i, 0), P(i, 1), P(i, 2)); return Point2d(r0.dot(v), r1.dot(v)) * out.scale; };
        Point2d t(0, 0); double total = 0;
        for (int i = 0; i < n; i++) { const double k = w[size_t(i)] * w[size_t(i)]; t += (f[size_t(i)] - place(i)) * k; total += k; }
        out.t = t / total;
        for (int i = 0; i < n; i++) e[size_t(i)] = norm(f[size_t(i)] - place(i) - out.t);
        const double typical = median(e) + 1e-6;
        for (int i = 0; i < n; i++) w[size_t(i)] = 1 / std::sqrt(1 + std::pow(e[size_t(i)] / typical / 2, 2));
    }
    return out;
}

void erode3(const Mat1b &in, Mat1b &out, int times) { erode(in, out, Mat(), cv::Point(-1, -1), times); }
}

HeadShape headShape(const Mesh &mesh, const Mat1b &oval) {
    const Settings &S = settings();
    const auto &f = mesh.p; const double io = mesh.io;
    HeadShape head; head.oval = oval;
    // The rest works on every fourth pixel.
    constexpr int step = 4, offset = 1, w = W / step, h = H / step;
    Mat1b outline(h, w); for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) outline(y, x) = head.oval(offset + step * y, offset + step * x);
    const Pose3 pose = head.pose = fitPose(std::vector<Point2d>(f.begin(), f.begin() + 68));
    std::vector<Point2d> xy; std::vector<double> z;
    for (const Point3d &v : model()) { const Vec3d q = pose.R * Vec3d(v.x, v.y, v.z) * pose.scale; xy.push_back(Point2d(q[0], q[1]) + pose.t); z.push_back(q[2] / io); }
    // Bring the model onto this face.
    std::vector<Point2d> at, off; std::vector<cv::Point> seen;
    for (int i = 0; i < 68; i++) {
        const Point2d q = xy[size_t(kModelOf68[i])]; const cv::Point key(cvRound(q.x * 10), cvRound(q.y * 10));
        if (std::find(seen.begin(), seen.end(), key) != seen.end()) continue;
        seen.push_back(key); at.push_back(q / io); off.push_back(f[size_t(i)] - q);
    }
    const PlateSpline move(at, off, S.fitSmoothing);
    for (Point2d &q : xy) q += move(q / io);
    const Mat1f face = triangulated(xy, z, cv::Size(w, h), Point2d(offset, offset), step);
    std::vector<Point2f> flat(xy.begin(), xy.end()), around; convexHull(flat, around);
    std::vector<cv::Point> hullLine; for (Point2f q : around) hullLine.emplace_back(cvRound((q.x - offset) / step), cvRound((q.y - offset) / step));
    Mat1b hull = Mat1b::zeros(h, w), rim, inner; fillPoly(hull, std::vector<std::vector<cv::Point>>{hullLine}, Scalar(1));
    erode3(hull, rim, 1); erode3(hull, inner, std::max(int(.10 * io / step), 1));
    Mat1b ok(h, w); for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) ok(y, x) = rim(y, x) && std::isfinite(face(y, x));
    if (!countNonZero(ok)) throw BadInput("The face points are degenerate");
    const Nearest near = nearest(ok);
    // The jaw is bone of the face and keeps its depth up to the edge; from the ears up the outline goes back.
    const double low = (f[2].y + f[14].y) / 2, width = norm(f[14] - f[2]);
    Mat1f jaw(h, w);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        const double down = smooth((offset + step * y - low) / (.45 * io)), aside = std::abs(offset + step * x - f[8].x) / width;
        jaw(y, x) = float(down * (1 - smooth((aside - S.chinFull) / (S.chinEnd - S.chinFull))));
        inner(y, x) = (inner(y, x) || (rim(y, x) && jaw(y, x) > .5f)) && std::isfinite(face(y, x));
    }
    Mat1b fixed(h, w); Mat1f innerShare(h, w);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) { fixed(y, x) = inner(y, x) || !outline(y, x); innerShare(y, x) = inner(y, x) ? 1.f : 0.f; }
    const Mat1f blend = gauss(innerShare, .06 * io / step);
    // A skull is round: smooth is a power of the height above the outline.
    auto dome = [&](double edge, double power) {
        Mat1f E(h, w), Z(h, w);
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
            const double v = face.at<float>(near.index(y, x) / w, near.index(y, x) % w);
            E(y, x) = float(edge * (1 - jaw(y, x)) + v * jaw(y, x));
            Z(y, x) = inner(y, x) ? float(std::pow(std::max(double(face(y, x)) - E(y, x), 0.), power)) : 0.f;
        }
        Mat share; fixed.convertTo(share, CV_32F);
        Mat level;
        for (int s : {8, 4, 2, 1}) {
            const cv::Size size(std::max(w / s, 2), std::max(h / s, 2)); Mat1f part, value;
            resize(share, part, size, 0, 0, INTER_AREA); resize(Z, value, size, 0, 0, INTER_AREA);
            Mat now; if (level.empty()) now = value.clone(); else resize(level, now, size);
            relax(now, part > .5f, value, S.domeSteps); level = now;
        }
        Mat1f smoothForm(h, w), fine(h, w);
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
            smoothForm(y, x) = E(y, x) + float(std::pow(std::max(level.at<float>(y, x), 0.f), 1 / power));
            fine(y, x) = inner(y, x) ? face(y, x) : smoothForm(y, x);
        }
        const Mat1f a = gauss(smoothForm, .1 * io / step), b = gauss(fine, .04 * io / step);
        Mat1f out(h, w);
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) out(y, x) = a(y, x) * (1 - blend(y, x)) + b(y, x) * blend(y, x);
        return out;
    };
    Mat1f forms[2]; Mat1f *shape = forms;
    dispatch_apply(2, DISPATCH_APPLY_AUTO, ^(size_t i) { shape[i] = i ? dome(S.crown, S.crownPower) : dome(S.rim, S.sidePower); });
    const Point2d eyes = mesh.mean(36, 48);
    head.small.create(h, w);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        const double up = -(Point2d(offset + step * x, offset + step * y) - eyes).dot(mesh.ey) / io, u = smooth((up - S.crownFrom) / (S.crownTo - S.crownFrom));
        head.small(y, x) = float(forms[0](y, x) * (1 - u) + forms[1](y, x) * u);
    }
    resize(head.small, head.depth, cv::Size(W, H), 0, 0, INTER_CUBIC);
    return head;
}

/// Mean of v over the mask m (0 or 1) with Gaussian weights, inside `box`.
static Mat1f lowOver(const Mat1f &v, const Mat1f &m, double sigma, cv::Rect box, const Mat1f &weight) {
    Mat1f masked = v.mul(m); Mat1f sum = gauss(masked, sigma, box);
    parallel(box.height, 32, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < box.width; x++) sum(y, x) /= std::max(weight(y, x), 1e-4f); });
    return sum;
}

static void mixRelief(HeadShape &head, const Mesh &mesh, const Mat1f &network, const Mat1f &hair) {
    const Settings &S = settings(); const double io = mesh.io, sigma = S.reliefWide * io;
    Mat1f &Z = head.depth;
    const double chin = mesh.p[8].y;
    Mat1f whole = Mat1f::zeros(H, W), known = Mat1f::zeros(H, W), d = Mat1f::zeros(H, W); Mat1b on = Mat1b::zeros(H, W);
    for (int y = 0; y < H && y < chin; y++) for (int x = 0; x < W; x++) if (head.oval(y, x)) {
        whole(y, x) = 1; if (std::isfinite(network(y, x))) { on(y, x) = 1; known(y, x) = 1; d(y, x) = network(y, x); }
    }
    const cv::Rect box = boundingRect(whole > 0);
    if (box.empty() || !countNonZero(on)) return;
    const Mat1f weight = gauss(known, sigma, box), lowZ = lowOver(Z, known, sigma, box, weight), lowD = lowOver(d, known, sigma, box, weight);
    std::vector<Point2f> f; for (int i = 0; i < 68; i++) f.emplace_back(Point2f(mesh.p[size_t(i)])); std::vector<Point2f> hullLine; convexHull(f, hullLine);
    std::vector<cv::Point> line; for (Point2f q : hullLine) line.emplace_back(int(q.x), int(q.y));
    Mat1b hull = Mat1b::zeros(H, W); fillPoly(hull, std::vector<std::vector<cv::Point>>{line}, Scalar(1));
    double own = 0, other = 0;
    for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) if (on(box.y + y, box.x + x) && hull(box.y + y, box.x + x)) {
        own += std::pow(double(Z(box.y + y, box.x + x)) - lowZ(y, x), 2); other += std::pow(double(d(box.y + y, box.x + x)) - lowD(y, x), 2);
    }
    if (!(other > 1e-20)) return;                          // a flat answer has no small forms
    const double scale = std::sqrt(own / other);
    const Mat1f rim = distanceToZero(on), soft = gauss(hair, .05 * io, box);
    Mat1f mixed = Mat1f::zeros(H, W);
    parallel(box.height, 16, [&](int a, int b) {
        for (int i = a; i < b; i++) for (int j = 0; j < box.width; j++) {
            const int y = box.y + i, x = box.x + j; if (whole(y, x) == 0) continue;
            const double h = soft(i, j), net = S.reliefNet + (S.reliefHair - S.reliefNet) * h, ours = S.reliefOwn * (1 - .5 * h);
            const double hz = Z(y, x) - lowZ(i, j), hd = d(y, x) - lowD(i, j);
            mixed(y, x) = float(Z(y, x) + clamp01(rim(y, x) / (.12 * io)) * (net * std::clamp(scale * hd, S.reliefLow, S.reliefHigh) - (1 - ours) * hz));
        }
    });
    const double fine = S.reliefSoft * io; const Mat1f final = lowOver(mixed, whole, fine, box, gauss(whole, fine, box));
    for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) if (whole(box.y + y, box.x + x) > 0) Z(box.y + y, box.x + x) = final(y, x);
}

void addRelief(HeadShape &head, const Mesh &mesh, const Mat1f &network, const Mat1f &hair) {
    mixRelief(head, mesh, network, hair);
    // A real step, a hat brim in front of the crown, would fold the moving picture: there is no hidden part to show.
    Mat1b on = head.oval.clone(); for (int y = std::clamp(cvCeil(mesh.p[8].y), 0, H); y < H; y++) on.row(y) = 0;
    limitSlope(head.depth, on, settings().slope / mesh.io);
}

// MARK: Light

namespace {
std::vector<Vec3d> directions(int count) {
    std::vector<Vec3d> all;
    for (int k = 0; k < 4 * count; k++) {
        const double z = 1 - 2 * (k + .5) / (4 * count), a = CV_PI * (1 + std::sqrt(5.)) * (k + .5), r = std::sqrt(1 - z * z);
        if (z > settings().lampBehind) all.emplace_back(r * std::cos(a), r * std::sin(a), z);
    }
    const int n = std::min(count, int(all.size())); std::vector<Vec3d> out;
    for (int i = 0; i < n; i++) out.push_back(all[size_t(double(all.size() - 1) / (n - 1) * i)]);
    return out;
}

Matx33d rotation(Vec3d a, double t) {
    a *= 1 / norm(a); const Matx33d K(0, -a[2], a[1], a[2], 0, -a[0], -a[1], a[0], 0);
    return Matx33d::eye() + std::sin(t) * K + (1 - std::cos(t)) * (K * K);
}

/// The height map at half size with its normals, and the places where light is wanted.
struct Relief {
    Mat1f Z; double io = 0;
    Mat1f x, y, z, nx, ny, nz;                           // places (as a table) and their depth and normal
    /// 0...1: how much of a far source in direction L every place sees.
    Mat1f seen(Vec3d L) const {
        const Settings &S = settings(); Mat1f out(x.size(), 1.f);
        if (std::hypot(L[0], L[1]) < .03) return out;
        const float spread = float(std::tan(S.lampSoft * CV_PI / 180));
        Mat1f m(x.size(), 9.f), px(x.size()), py(x.size()), q;
        for (double t = S.rayStep * 1.5; t < S.rayReach; t *= S.rayGrowth) {
            const float dx = float(L[0] * t * io), dy = float(L[1] * t * io), lift = float(L[2] * t), length = float(t);
            const int n = int(x.total()); const float *__restrict sx = x.ptr<float>(), *__restrict sy = y.ptr<float>(); float *__restrict ox = px.ptr<float>(), *__restrict oy = py.ptr<float>();
            for (int i = 0; i < n; i++) { ox[i] = sx[i] + dx; oy[i] = sy[i] + dy; }
            remap(Z, q, px, py, INTER_LINEAR, BORDER_CONSTANT, Scalar(-9));
            const float *__restrict h = q.ptr<float>(), *__restrict s = z.ptr<float>(); float *__restrict o = m.ptr<float>();
            for (int i = 0; i < n; i++) o[i] = std::min(o[i], (s[i] + .012f + lift - h[i]) / length);
        }
        const int n = int(x.total()); const float *__restrict s = m.ptr<float>(); float *__restrict o = out.ptr<float>();
        for (int i = 0; i < n; i++) o[i] = clamp01(.5f + .5f * s[i] / spread);
        return out;
    }
    float facing(int i, Vec3f d) const { return std::max(nx.ptr<float>()[i] * d[0] + ny.ptr<float>()[i] * d[1] + nz.ptr<float>()[i] * d[2], 0.f); }
    Relief subset(const std::vector<cv::Point> &at) const {
        const int n = int(at.size()), wide = 512, rows = (n + wide - 1) / wide; Relief r; r.Z = Z; r.io = io;
        for (Mat1f *m : {&r.x, &r.y, &r.z, &r.nx, &r.ny, &r.nz}) *m = Mat1f::zeros(rows, wide);
        for (int i = 0; i < rows * wide; i++) {
            const cv::Point p = at[size_t(std::min(i, n - 1))];
            r.x.ptr<float>()[i] = x(p); r.y.ptr<float>()[i] = y(p); r.z.ptr<float>()[i] = z(p); r.nx.ptr<float>()[i] = nx(p); r.ny.ptr<float>()[i] = ny(p); r.nz.ptr<float>()[i] = nz(p);
        }
        return r;
    }
};

/// Non-negative robust fit of brightness y by the rows of B; the last row is light from everywhere.
std::vector<double> mixOf(const Mat1d &B, const std::vector<double> &y) {
    const int m = B.rows, n = B.cols; const double ridge = settings().ridge;
    double mean = 0; for (double v : y) mean += v / n;
    std::vector<double> weight(y.size(), 1), p;
    for (int round = 0; round < 6; round++) {
        Mat1d A(m, n); for (int i = 0; i < m; i++) for (int j = 0; j < n; j++) A(i, j) = B(i, j) * std::sqrt(weight[size_t(j)]);
        std::vector<double> G(size_t(m * m)), h(size_t(m), 0);
        cblas_dsyrk(CblasRowMajor, CblasUpper, CblasNoTrans, m, n, 1, A.ptr<double>(), int(A.step1()), 0, G.data(), m);
        for (int i = 0; i < m; i++) { for (int j = 0; j < i; j++) G[size_t(i * m + j)] = G[size_t(j * m + i)]; const double r = ridge * std::sqrt(double(n)) * mean * (i == m - 1 ? .3 : 1); G[size_t(i * m + i)] += r * r; }
        for (int i = 0; i < m; i++) for (int j = 0; j < n; j++) h[size_t(i)] += B(i, j) * weight[size_t(j)] * y[size_t(j)];
        p = nonNegative(G, h);
        std::vector<double> r(y), size(y.size());
        for (int i = 0; i < m; i++) if (p[size_t(i)] != 0) for (int j = 0; j < n; j++) r[size_t(j)] -= p[size_t(i)] * B(i, j);
        for (size_t j = 0; j < r.size(); j++) size[j] = std::abs(r[j]);
        const double typical = 2 * median(size) + 1e-9;
        for (size_t j = 0; j < r.size(); j++) weight[j] = 1 / (1 + std::pow(r[j] / typical, 2));
    }
    return p;
}

struct Lamps { Vec3d key; double keyWeight = 0; std::vector<double> fill; };
std::vector<Vec3d> fillDirections() { std::vector<Vec3d> out; const auto all = directions(settings().fillCount); for (size_t i = 0; i < all.size(); i += size_t(settings().fillStep)) out.push_back(all[i]); return out; }

/// The strongest source makes the shadow, all others only lift the light.
Lamps findLamps(const Relief &skin, const std::vector<double> &y) {
    const Settings &S = settings(); const int n = int(y.size());
    const auto lamps = directions(S.lampCount), fill = fillDirections(); const int m = int(lamps.size()), f = int(fill.size());
    Mat1d B(m + 1, n, 1.);
    parallel(m, 1, [&](int a, int b) { for (int j = a; j < b; j++) { const Mat1f s = skin.seen(lamps[size_t(j)]); for (int i = 0; i < n; i++) B(j, i) = double(skin.facing(i, Vec3f(lamps[size_t(j)])) * s.ptr<float>()[i]); } });
    Mat1d F(f + 2, n, 1.);                                // row 0 is the key
    for (int j = 0; j < f; j++) for (int i = 0; i < n; i++) F(j + 1, i) = std::max(double(skin.nx.ptr<float>()[i]) * fill[size_t(j)][0] + double(skin.ny.ptr<float>()[i]) * fill[size_t(j)][1] + double(skin.nz.ptr<float>()[i]) * fill[size_t(j)][2], 0.);
    const auto all = mixOf(B, y);
    Vec3d middle(0, 0, 0); for (int j = 0; j < m; j++) middle += lamps[size_t(j)] * all[size_t(j)];
    middle *= 1 / (norm(middle) + 1e-9);
    double most = -2; for (const Vec3d &d : lamps) most = std::max(most, d.dot(middle));
    std::vector<int> near; for (int j = 0; j < m; j++) if (lamps[size_t(j)].dot(middle) >= std::min(std::cos(S.keyNear * CV_PI / 180), most)) near.push_back(j);
    const int every = std::max(n / 1500, 1), k = (n + every - 1) / every; double mean = 0; for (double v : y) mean += v / n;
    std::vector<double> miss(near.size());
    parallel(int(near.size()), 1, [&](int from, int to) {
        for (int c = from; c < to; c++) {
            Mat1d A(f + 2, k); for (int i = 0; i < f + 2; i++) for (int j = 0; j < k; j++) A(i, j) = i ? F(i, j * every) : B(near[size_t(c)], j * every);
            const int q = f + 2; std::vector<double> G(size_t(q * q), 0), h(size_t(q), 0);
            for (int i = 0; i < q; i++) { for (int j = 0; j < q; j++) vDSP_dotprD(A.ptr<double>(i), 1, A.ptr<double>(j), 1, &G[size_t(i * q + j)], vDSP_Length(k)); G[size_t(i * q + i)] += std::pow(S.ridge * mean, 2) * k; for (int j = 0; j < k; j++) h[size_t(i)] += A(i, j) * y[size_t(j * every)]; }
            const auto p = nonNegative(G, h); double e = 0;
            for (int j = 0; j < k; j++) { double r = y[size_t(j * every)]; for (int i = 0; i < q; i++) r -= p[size_t(i)] * A(i, j); e += std::abs(r); }
            miss[size_t(c)] = e / k;
        }
    });
    const int best = near[size_t(std::min_element(miss.begin(), miss.end()) - miss.begin())];
    B.row(best).copyTo(F.row(0)); const auto p = mixOf(F, y);
    return {lamps[size_t(best)], p[0], std::vector<double>(p.begin() + 1, p.end())};
}

/// Change of log brightness per radian of a turn about the axis: the lamps stay, so for the head they turn back.
Mat1f turnLight(const Relief &head, const Lamps &lamps, Vec3d axis) {
    const Settings &S = settings(); const double t = S.lightTurn * CV_PI / 180; const auto fill = fillDirections();
    double typical = lamps.keyWeight; for (size_t i = 0; i + 1 < lamps.fill.size(); i++) typical += lamps.fill[i];
    const float floor = float(S.lightFloor * (.5 * typical + lamps.fill.back())); const int n = int(head.x.total());
    Mat1f light[2];
    for (int side = 0; side < 2; side++) {
        const Matx33d R = rotation(axis, side ? -t : t); const Vec3d d = R * lamps.key; const Mat1f s = head.seen(d);
        light[side] = Mat1f(head.x.size(), float(lamps.fill.back())); float *e = light[side].ptr<float>();
        const float k = float(lamps.keyWeight); const Vec3f key(d);
        for (int i = 0; i < n; i++) e[i] += k * head.facing(i, key) * s.ptr<float>()[i];
        for (size_t j = 0; j < fill.size(); j++) if (lamps.fill[j] > 0) { const Vec3f v(Vec3d(R * fill[j])); const float w = float(lamps.fill[j]); for (int i = 0; i < n; i++) e[i] += w * head.facing(i, v); }
    }
    Mat1f out(head.x.size());
    for (int i = 0; i < n; i++) out.ptr<float>()[i] = float((std::log(std::max(light[1].ptr<float>()[i], floor)) - std::log(std::max(light[0].ptr<float>()[i], floor))) / (2 * t));
    return out;
}

/// Bare skin: forehead, cheeks and nose without eyes, brows, lips and chin.
Mat1b bareSkin(const Mesh &mesh) {
    const auto &f = mesh.p; const double io = mesh.io; const Point2d e(0, .25 * io);
    Mat1b skin = Mat1b::zeros(H, W), no = Mat1b::zeros(H, W);
    auto fill = [](Mat1b &m, const std::vector<Point2d> &p) { std::vector<Point2f> q(p.begin(), p.end()), c; convexHull(q, c); std::vector<cv::Point> l; for (Point2f v : c) l.emplace_back(int(v.x), int(v.y)); fillPoly(m, std::vector<std::vector<cv::Point>>{l}, Scalar(1)); };
    auto around = [&](int a, int b, double up, double down) { std::vector<Point2d> p; for (int i = a; i < b; i++) { p.push_back(f[size_t(i)] - e * up); p.push_back(f[size_t(i)] + e * down); } return p; };
    std::vector<Point2d> outer; for (int i : {1, 2, 3, 13, 14, 15}) outer.push_back(f[size_t(i)]); for (int i = 17; i < 27; i++) outer.push_back(f[size_t(i)] - 2 * e);
    fill(skin, outer); erode3(skin, skin, std::max(int(.1 * io), 1));
    fill(no, around(36, 42, .5, .4)); fill(no, around(42, 48, .5, .4)); fill(no, around(17, 22, .4, .6)); fill(no, around(22, 27, .4, .6));
    fill(no, around(48, 60, 0, 0)); std::vector<Point2d> nose; for (int i = 31; i < 36; i++) nose.push_back(f[size_t(i)] + e * .1); fill(no, nose);
    dilate(no, no, Mat(), cv::Point(-1, -1), std::max(int(.07 * io), 1));
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) skin(y, x) = skin(y, x) && !no(y, x) && y < f[33].y + .1 * io;
    return skin;
}
}

Mat3f lightChange(const Mat3b &photo, const Mat1b &on, const HeadShape &head, const Mesh &mesh, const Mat1f &hair) {
    const Settings &S = settings(); const double io = mesh.io; const cv::Size half(W / 2, H / 2);
    Mat3f out = Mat3f::zeros(H, W);
    Mat1b solid = head.oval & on, solid2; resize(solid, solid2, half);
    Mat1f Z2; resize(head.depth, Z2, half, 0, 0, INTER_AREA);
    const cv::Rect person = boundingRect(solid2 > 0); if (person.empty()) return out;
    // Only the head counts: K fades out at its outline. One px more for the enlargement.
    const cv::Rect box = grow(person, 2, half);
    Mat1f inside(half, 0.f), masked = Mat1f::zeros(half), Zr(half, -9.f);
    for (int y = 0; y < half.height; y++) for (int x = 0; x < half.width; x++) if (solid2(y, x)) { inside(y, x) = 1; masked(y, x) = Zr(y, x) = Z2(y, x); }
    Relief relief; relief.Z = Zr; relief.io = io / 2;
    const cv::Rect wide = grow(box, 1, half); Mat1f form = gauss(masked, .06 * io / 2, wide); const Mat1f share = gauss(inside, .06 * io / 2, wide);
    for (int y = 0; y < wide.height; y++) for (int x = 0; x < wide.width; x++) form(y, x) /= std::max(share(y, x), 1e-3f);
    for (Mat1f *m : {&relief.x, &relief.y, &relief.z, &relief.nx, &relief.ny, &relief.nz}) m->create(box.size());
    for (int i = 0; i < box.height; i++) for (int j = 0; j < box.width; j++) {
        const int y = box.y + i, x = box.x + j, r = y - wide.y, c = x - wide.x;
        auto slope = [](float a, float m, float b, bool low, bool high) { return low && high ? (b - a) / 2 : high ? b - m : m - a; };
        const bool l = x > 0, rr = x + 1 < half.width, u = y > 0, d = y + 1 < half.height;
        const float m = form(r, c);
        const float gx = slope(l ? form(r, c - 1) : m, m, rr ? form(r, c + 1) : m, l, rr) * float(io / 2), gy = slope(u ? form(r - 1, c) : m, m, d ? form(r + 1, c) : m, u, d) * float(io / 2);
        const float k = 1 / std::sqrt(gx * gx + gy * gy + 1);
        relief.x(i, j) = float(x); relief.y(i, j) = float(y); relief.z(i, j) = Zr(y, x); relief.nx(i, j) = -gx * k; relief.ny(i, j) = -gy * k; relief.nz(i, j) = k;
    }
    // Brightness of the bare skin, linear light.
    Mat1b grey; cvtColor(photo, grey, COLOR_BGR2GRAY);
    double table[256]; for (int i = 0; i < 256; i++) table[i] = std::pow(i / 255., S.displayGamma);
    const Mat1b skin = bareSkin(mesh); std::vector<cv::Point> places; std::vector<double> y; double mean = 0;
    for (int r = 0; r < half.height; r++) for (int c = 0; c < half.width; c++) if (solid2(r, c) && skin(2 * r, 2 * c)) {
        const double v = (table[grey(2 * r, 2 * c)] + table[grey(2 * r, 2 * c + 1)] + table[grey(2 * r + 1, 2 * c)] + table[grey(2 * r + 1, 2 * c + 1)]) / 4;
        places.emplace_back(c - box.x, r - box.y); y.push_back(v); mean += v;
    }
    mean /= double(std::max(y.size(), size_t(1)));
    if (y.size() < 50 || !(mean > 1e-6)) return out;       // no bare skin to read the light from: the light stays
    for (double &v : y) v /= mean;
    const Lamps lamps = findLamps(relief.subset(places), y);
    const Matx33d &R = head.pose.R; const Vec3d axes[3] = {{R(0, 2), R(1, 2), R(2, 2)}, {R(0, 1), R(1, 1), R(2, 1)}, {-R(0, 0), -R(1, 0), -R(2, 0)}};
    const Mat1f edge = distanceToZero(solid);
    std::array<Mat1f, 3> change; auto *c = &change; const Relief *rel = &relief; const Lamps *lam = &lamps; const Vec3d *ax = axes; const Mat1f *rim = &edge, *h = &hair; const double soft = S.shadeSoft * io;
    const cv::Rect reach = grow(boundingRect(solid), cvCeil(soft * 4) + 2, cv::Size(W, H));
    dispatch_apply(3, DISPATCH_APPLY_AUTO, ^(size_t k) {
        Mat1f small = Mat1f::zeros(half), full; turnLight(*rel, *lam, ax[k]).copyTo(small(box)); resize(small, full, cv::Size(W, H), 0, 0, INTER_LINEAR);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) full(y, x) = (*rim)(y, x) == 0 ? 0.f : float(full(y, x) * clamp01((*rim)(y, x) / (.12 * io)) * (settings().shadeSkin * (1 - (*h)(y, x)) + settings().shadeHair * (*h)(y, x)));
        (*c)[k] = gauss(full, soft, reach);
    });
    for (int y = 0; y < reach.height; y++) for (int x = 0; x < reach.width; x++) for (int k = 0; k < 3; k++) out(reach.y + y, reach.x + x)[k] = float(change[size_t(k)](y, x) / S.displayGamma);
    return out;
}
}
