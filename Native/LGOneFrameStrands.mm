// Direction of the hair and evenly spaced strand chains from root to tip, from the picture alone.
#include "LGOneFrameCore.h"
#include "LGOneFrameMath.h"
#include <opencv2/imgproc.hpp>
#include <limits>
#include <queue>
#include <set>

using namespace cv;
namespace oneframe {
namespace {
constexpr int kRays = 21;                                 // from -100 to 100 degrees, 0 = over the head

/// The face frame of the strand code: its eye distance comes from the outer eye corners.
struct Face { double io; Point2d ex, ey, nose; };
Face faceOf(const Mesh &m) { const Point2d e = m.p[45] - m.p[36]; const double l = norm(e); return {l / 1.45, e / l, Point2d(-e.y, e.x) / l, m.p[27]}; }

Mat1b hairMask(const Mat1f &p, const Mat1b &mask, double io) {
    Mat1b near, some(H, W); dilate(mask > 127, near, Mat(), cv::Point(-1, -1), int(.35 * io));
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) some(y, x) = p(y, x) > .4f && near(y, x);
    Mat label, stats, centres; connectedComponentsWithStats(some, label, stats, centres);
    Mat1b out(H, W); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { const int i = label.at<int>(y, x); out(y, x) = i > 0 && stats.at<int>(i, CC_STAT_AREA) > .04 * io * io; }
    return out;
}

/// Double-angle field (cos 2t, sin 2t) of the strand axis inside the hair.
Mat2f axisField(const Mat3b &photo, const Mat1b &hair, const Mat1f &p, double io) {
    const cv::Size size = hair.size(); const cv::Rect all({0, 0}, size); Mat1b grey8; cvtColor(photo, grey8, COLOR_BGR2GRAY);
    Mat1f grey, w(size); grey8.convertTo(grey, CV_32F); for (int y = 0; y < size.height; y++) for (int x = 0; x < size.width; x++) w(y, x) = hair(y, x) ? p(y, x) : 0.f;
    auto blurred = [&](const Mat1f &a, double s) { return Mat1f(gauss(a, s, all)); };
    const double s = .07 * io; Mat1f fine(size);
    { const Mat1f n = blurred(w, s), g = blurred(Mat1f(grey.mul(w)), s); for (int y = 0; y < size.height; y++) for (int x = 0; x < size.width; x++) fine(y, x) = (grey(y, x) - g(y, x) / (n(y, x) + 1e-3f)) * w(y, x); }
    { const Mat1f e = blurred(Mat1f(fine.mul(fine)), 2 * s), n = blurred(w, 2 * s); for (int y = 0; y < size.height; y++) for (int x = 0; x < size.width; x++) fine(y, x) /= std::sqrt(e(y, x) / (n(y, x) + 1e-3f)) + 2; }
    Mat1f a = Mat1f::zeros(size), b = a.clone(), c = a.clone(), gx, gy;
    for (double q : {.011 * io, .022 * io}) {
        Sobel(fine, gx, CV_32F, 1, 0); Sobel(fine, gy, CV_32F, 0, 1); gx = blurred(gx, q) * q; gy = blurred(gy, q) * q;
        a += blurred(Mat1f(gx.mul(gx)), .035 * io); b += blurred(Mat1f(gx.mul(gy)), .035 * io); c += blurred(Mat1f(gy.mul(gy)), .035 * io);
    }
    // A thin loose strand has too few pixels inside: its own shape gives the axis.
    const Mat1f calm = blurred(w, .02 * io); Sobel(calm, gx, CV_32F, 1, 0); Sobel(calm, gy, CV_32F, 0, 1);
    Mat1f wide; dilate(distanceToZero(hair), wide, Mat(), cv::Point(-1, -1), int(.1 * io));
    const Mat1f pa = blurred(Mat1f(gx.mul(gx)), .06 * io), pb = blurred(Mat1f(gx.mul(gy)), .06 * io), pc = blurred(Mat1f(gy.mul(gy)), .06 * io);
    double most, mostShape; minMaxLoc(a + c, nullptr, &most); minMaxLoc(pa + pc, nullptr, &mostShape); const float k = float(4 * most / (mostShape + 1e-9));
    Mat2f seed = Mat2f::zeros(size), field;
    for (int y = 0; y < size.height; y++) for (int x = 0; x < size.width; x++) if (hair(y, x)) {
        const float t = clamp01(float(2 - wide(y, x) / (.06 * io))) * k, A = a(y, x) + t * pa(y, x), B = b(y, x) + t * pb(y, x), C = c(y, x) + t * pc(y, x);
        const float sure = std::sqrt((A - C) * (A - C) + 4 * B * B) / (A + C + 1e-4f); Vec2f q(C - A, -2 * B); q *= 1 / (float(norm(q)) + 1e-9f); seed(y, x) = q * (sure * sure);
    }
    field = seed;
    for (double r : {.3, .15, .08}) {                      // weak places take the axis of their neighbours
        Mat2f around = gauss(field, r * io, all), next = Mat2f::zeros(size);
        for (int y = 0; y < size.height; y++) for (int x = 0; x < size.width; x++) if (hair(y, x)) { const Vec2f v = around(y, x); next(y, x) = seed(y, x) + v * (.12f / (float(norm(v)) + 1e-9f)); }
        field = next;
    }
    for (int y = 0; y < size.height; y++) for (int x = 0; x < size.width; x++) field(y, x) *= 1 / (float(norm(field(y, x))) + 1e-9f);
    return field;
}

/// Hairline points, or crown points on the rays where a fringe covers the forehead.
std::vector<Point2d> roots(const Mat1b &hair, const Mat1f &p, const Mat1b &mask, const Mesh &mesh) {
    const Face f = faceOf(mesh); constexpr double step = .04; const int n = int(std::ceil((3.6 - .5) / step)); const Point2d c = f.nose + .1 * f.io * f.ey;
    Mat1f e(H, W), person(H, W); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        e(y, x) = hair(y, x) ? std::clamp(std::log(p(y, x) / (1 - p(y, x))), -3.f, 3.f) : -3.f; person(y, x) = mask(y, x) > 127 || hair(y, x) ? 255.f : 0.f;
    }
    Mat1b area = Mat1b::zeros(H, W); std::vector<cv::Point> line; for (int i = 0; i < 17; i++) line.emplace_back(int(mesh.p[size_t(i)].x), int(mesh.p[size_t(i)].y)); for (int i = 26; i > 16; i--) line.emplace_back(int(mesh.p[size_t(i)].x), int(mesh.p[size_t(i)].y));
    fillPoly(area, std::vector<std::vector<cv::Point>>{line}, Scalar(1)); const int r = 2 * int(.12 * f.io) + 1; dilate(area, area, getStructuringElement(MORPH_ELLIPSE, cv::Size(r, r)));
    Mat1f face; area.convertTo(face, CV_32F);
    Mat1f mx(kRays, n), my(kRays, n); std::vector<Point2d> way; std::vector<double> angle;
    for (int i = 0; i < kRays; i++) {
        const double a = (-100 + 10. * i) * CV_PI / 180; angle.push_back(a); way.push_back(std::sin(a) * f.ex - std::cos(a) * f.ey);
        for (int j = 0; j < n; j++) { const Point2d q = c + way.back() * (.5 + j * step) * f.io; mx(i, j) = float(q.x); my(i, j) = float(q.y); }
    }
    Mat1f evidence, inside, onFace; remap(e, evidence, mx, my, INTER_LINEAR, BORDER_CONSTANT, Scalar(0)); remap(person, inside, mx, my, INTER_LINEAR, BORDER_CONSTANT, Scalar(0)); remap(face, onFace, mx, my, INTER_LINEAR, BORDER_CONSTANT, Scalar(0));
    // The cheapest border skin -> hair over all rays; neighbours may not jump.
    constexpr double bend = 1.5; std::vector<int> last(kRays, 0); Mat1d cost(kRays, n), value(kRays, n);
    for (int i = 0; i < kRays; i++) {
        std::vector<double> sum(static_cast<size_t>(n)); double s = 0;
        for (int j = 0; j < n; j++) {
            const bool in = inside(i, j) > 127; double v = in ? std::clamp(evidence(i, j), -3.f, 3.f) : 0; if (onFace(i, j) > .5f) v = -3;      // brows and temples belong to the face
            if (in) last[size_t(i)] = j;
            value(i, j) = v; s += v; sum[size_t(j)] = s;
        }
        for (int j = 0; j < n; j++) cost(i, j) = j <= last[size_t(i)] ? 2 * sum[size_t(j)] - sum[size_t(last[size_t(i)])] : 1e3;
    }
    std::vector<double> total(static_cast<size_t>(n)); for (int j = 0; j < n; j++) total[size_t(j)] = cost(0, j);
    std::vector<std::vector<int>> back;
    for (int i = 1; i < kRays; i++) {
        std::vector<int> from(static_cast<size_t>(n), 0); std::vector<double> next(static_cast<size_t>(n));
        for (int j = 0; j < n; j++) { double best = 1e300; for (int k = 0; k < n; k++) { const double t = total[size_t(k)] + bend * std::abs(j - k); if (t < best) { best = t; from[size_t(j)] = k; } } next[size_t(j)] = cost(i, j) + best; }
        back.push_back(from); total = next;
    }
    std::vector<int> border(kRays); border[kRays - 1] = int(std::min_element(total.begin(), total.end()) - total.begin());
    for (int i = kRays - 2; i >= 0; i--) border[size_t(i)] = back[size_t(i)][size_t(border[size_t(i + 1)])];
    std::vector<Point2d> inner, outer; std::vector<double> sure; const double brow = (mesh.mean(17, 27) - f.nose).dot(f.ey);
    int middle = 0, low = 0;
    for (int i = 0; i < kRays; i++) {
        const int l = last[size_t(i)], k = std::min(border[size_t(i)], l); double s = 0; for (int j = k; j <= l; j++) s += value(i, j);
        sure.push_back(l > k ? s / (l - k + 1) : 0); inner.push_back(c + way[size_t(i)] * (.5 + k * step) * f.io); outer.push_back(c + way[size_t(i)] * (.5 + l * step) * f.io);
        if (sure.back() > .3 && std::abs(angle[size_t(i)]) < .6) { middle++; low += (brow - (inner.back() - f.nose).dot(f.ey)) / f.io < settings().fringe; }
    }
    const bool fringe = low >= std::max(2., .35 * middle); std::vector<Point2d> out;
    for (size_t i = 0; i < kRays; i++) if (sure[i] > .3 && std::abs(angle[i]) < .8) out.push_back(fringe ? outer[i] * .8 + inner[i] * .2 : inner[i]);
    return out;
}

/// Distance from the roots walked inside the hair; parts not joined to the head start at their highest point.
Mat1f walk(const Mat1b &hair, const std::vector<Point2d> &from) {
    constexpr int n = 4, w = W / n, h = H / n; Mat1b cell = Mat1b::zeros(h, w); std::vector<cv::Point> cells;
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) { for (int i = 0; i < n * n && !cell(y, x); i++) cell(y, x) = hair(y * n + i / n, x * n + i % n); if (cell(y, x)) cells.emplace_back(x, y); }
    Mat1d far(h, w, std::numeric_limits<double>::infinity()); using Item = std::pair<double, int>;
    auto spread = [&](const std::vector<cv::Point> &start) {
        std::priority_queue<Item, std::vector<Item>, std::greater<Item>> q; for (cv::Point p : start) { far(p) = 0; q.push({0, p.y * w + p.x}); }
        while (!q.empty()) {
            const auto [d, i] = q.top(); q.pop(); const int y = i / w, x = i % w; if (d > far(y, x)) continue;
            for (int v = std::max(y - 1, 0); v <= std::min(y + 1, h - 1); v++) for (int u = std::max(x - 1, 0); u <= std::min(x + 1, w - 1); u++) if (cell(v, u)) { const double t = d + n * std::hypot(double(u - x), double(v - y)); if (t < far(v, u)) { far(v, u) = t; q.push({t, v * w + u}); } }
        }
    };
    std::vector<cv::Point> start;
    if (!cells.empty()) for (Point2d r : from) { const cv::Point *best = nullptr; double least = 1e300; for (const cv::Point &p : cells) { const double d = std::pow(p.x - r.x / n, 2) + std::pow(p.y - r.y / n, 2); if (d < least) { least = d; best = &p; } } start.push_back(*best); }
    spread(start); for (cv::Point p : cells) if (std::isinf(far(p))) spread({p});      // cells come row by row: the first one is the highest
    Mat1f v = Mat1f::zeros(h, w), m = Mat1f::zeros(h, w), out; for (cv::Point p : cells) { v(p) = float(far(p)); m(p) = 1; }
    Mat1f a = gauss(v, 3), b = gauss(m, 3); for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) a(y, x) = cell(y, x) ? a(y, x) / (b(y, x) + 1e-6f) : 0.f;
    resize(a, out, cv::Size(W, H), 0, 0, INTER_LINEAR); return out;
}

/// One way along the axis from x until the hair ends, another line is near or the way turns sharply.
std::vector<Point2d> trace(const Mat2f &axis, const Mat1b &hair, Point2d x, double sign, const Mat1f &room, double gap) {
    std::vector<Point2d> out; Point2d last; bool moving = false;
    for (int step = 0; step < 900; step++) {
        const int i = int(std::nearbyint(x.y)), j = int(std::nearbyint(x.x)); if (i < 0 || i >= hair.rows || j < 0 || j >= hair.cols || !hair(i, j) || room(i, j) < gap) break;
        const double t = .5 * std::atan2(double(axis(i, j)[1]), double(axis(i, j)[0])); Point2d u = Point2d(std::cos(t), std::sin(t)) * sign;
        if (moving) { if (u.dot(last) < 0) u = -u; if (u.dot(last) < .5) break; u = .5 * u + .5 * last; }
        u /= norm(u) + 1e-9; out.push_back(x); x += 1.5 * u; last = u; moving = true;
    }
    return out;
}

/// Evenly spaced lines, seeded from the tips to the roots. `corner` is the place of the crop in the picture.
std::vector<Chain> chains(const Mat2f &axis, const Mat1f &walked, const Mat1b &hair, double io, cv::Point corner) {
    const Settings &S = settings(); const double gap = S.strandGap * io; Mat1f room(hair.size(), 1e3f);
    std::vector<cv::Point> seeds; for (int y = 0; y < hair.rows; y++) for (int x = 0; x < hair.cols; x++) if (hair(y, x)) seeds.emplace_back(x, y);
    std::stable_sort(seeds.begin(), seeds.end(), [&](cv::Point a, cv::Point b) { return walked(a) > walked(b); });
    std::set<std::pair<int, int>> used; std::vector<Chain> out;
    for (cv::Point s : seeds) {
        if (room(s) < gap) continue;
        if (!used.insert({int((s.y + corner.y) / (gap / 3)), int((s.x + corner.x) / (gap / 3))}).second) continue;
        const auto a = trace(axis, hair, s, -1, room, .45 * gap), b = trace(axis, hair, s, 1, room, .45 * gap);
        Chain line(a.rbegin(), a.rend()); if (b.size() > 1) line.insert(line.end(), b.begin() + 1, b.end());
        if (line.size() < 2) continue;
        std::vector<double> way(1, 0), xs, ys; for (size_t i = 1; i < line.size(); i++) way.push_back(way.back() + norm(line[i] - line[i - 1]));
        if (way.back() < S.strandLeast * io) continue;
        std::vector<cv::Point> drawn; for (Point2d p : line) { xs.push_back(p.x); ys.push_back(p.y); drawn.emplace_back(cvRound(p.x), cvRound(p.y)); }
        const int parts = std::max(int(std::nearbyint(way.back() / (S.strandStep * io))), 2); Chain even;
        for (int i = 0; i <= parts; i++) { const double t = way.back() * i / parts; even.emplace_back(interpolate(t, way, xs), interpolate(t, way, ys)); }
        out.push_back(even);
        // Room left by this line, only where it can matter.
        const cv::Rect box = grow(boundingRect(drawn), cvCeil(gap) + 3, hair.size()); Mat1b mark(box.size(), uchar(1)); for (cv::Point &p : drawn) p -= box.tl();
        polylines(mark, std::vector<std::vector<cv::Point>>{drawn}, false, Scalar(0), 1); const Mat1f left = distanceToZero(mark);
        for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) { float &r = room(box.y + y, box.x + x); r = std::min(r, left(y, x)); }
    }
    return out;
}

/// A strand grows away from its root: a line that comes towards the roots and leaves again is two.
std::vector<Chain> split(const std::vector<Chain> &lines, const Mat1f &walked, double io) {
    std::vector<Chain> out, todo = lines;
    while (!todo.empty()) {
        Chain p = std::move(todo.back()); todo.pop_back(); std::vector<float> v; for (Point2d q : p) v.push_back(walked(std::clamp(int(q.y), 0, walked.rows - 1), std::clamp(int(q.x), 0, walked.cols - 1)));
        const auto low = std::min_element(v.begin(), v.end()); const int k = int(low - v.begin()), n = int(p.size()); const float most = std::min(*std::max_element(v.begin(), low + 1), *std::max_element(low, v.end()));
        if (n > 4 && most - *low > .25 * io && k > 1 && k < n - 2) { Chain a(p.begin(), p.begin() + k + 1); std::reverse(a.begin(), a.end()); todo.push_back(a); todo.emplace_back(p.begin() + k, p.end()); }
        else out.push_back(p);
    }
    return out;
}

/// Which end is the tip: one sign per line. Its own vote is distance from the roots and hanging; neighbours side by side must agree.
void orient(std::vector<Chain> &lines, const Mat1f &walked, double io, Point2d ey) {
    const int n = int(lines.size()); if (!n) return;
    auto at = [&](Point2d p) { return double(walked(std::clamp(int(std::nearbyint(p.y)), 0, walked.rows - 1), std::clamp(int(std::nearbyint(p.x)), 0, walked.cols - 1))); };
    std::vector<double> own; struct Piece { Point2d x, v; int line; }; std::vector<Piece> pieces;
    for (int i = 0; i < n; i++) {
        const Chain &p = lines[size_t(i)]; own.push_back((at(p.back()) - at(p.front()) + .5 * (p.back() - p.front()).dot(ey)) / io);
        for (size_t j = 1; j < p.size(); j++) { const Point2d d = p[j] - p[j - 1]; pieces.push_back({(p[j] + p[j - 1]) / 2, d / (norm(d) + 1e-9), i}); }
    }
    Mat1d J = Mat1d::zeros(n, n); const double spread = 2 * std::pow(.13 * io, 2);
    parallel(n, 4, [&](int a, int b) { for (const Piece &p : pieces) if (p.line >= a && p.line < b) for (const Piece &q : pieces) { const Point2d d = p.x - q.x; const double e = d.dot(d) / spread; if (e < 40) J(p.line, q.line) += std::exp(-e) * p.v.dot(q.v); } });
    std::vector<double> m, next(static_cast<size_t>(n), 0); for (int i = 0; i < n; i++) { J(i, i) = 0; double s = .5; for (int j = 0; j < n; j++) s += std::abs(J(i, j)); for (int j = 0; j < n; j++) J(i, j) /= s; m.push_back(std::tanh(2 * own[size_t(i)])); }
    for (int round = 0; round < 300; round++) {
        for (int i = 0; i < n; i++) { double s = 0; for (int j = 0; j < n; j++) s += J(i, j) * m[size_t(j)]; next[size_t(i)] = .5 * m[size_t(i)] + .5 * std::tanh(1.2 * own[size_t(i)] + 2.5 * s); }
        std::swap(m, next);
    }
    for (int i = 0; i < n; i++) if (m[size_t(i)] < 0) std::reverse(lines[size_t(i)].begin(), lines[size_t(i)].end());
}
}

Strands findStrands(const Mat3b &photo, const Mat1f &probability, const Mat1b &mask, const Mesh &mesh) {
    const Face f = faceOf(mesh); Mat1f p = cv::max(cv::min(probability, 1 - 1e-3f), 1e-3f); Strands out; out.hair = hairMask(p, mask, f.io);
    const cv::Rect hair = boundingRect(out.hair); if (hair.empty()) return out;
    const Mat1f walked = walk(out.hair, roots(out.hair, p, mask, mesh));
    // The axis needs the picture around the hair as far as its widest blurs reach.
    const cv::Rect box = grow(hair, cvCeil(4 * .3 * f.io) + 8, out.hair.size());
    const Mat2f axis = axisField(photo(box), out.hair(box), p(box), f.io);
    auto lines = chains(axis, walked(box), out.hair(box), f.io, box.tl());
    for (Chain &c : lines) for (Point2d &q : c) q += Point2d(box.tl());
    out.chains = split(lines, walked, f.io); orient(out.chains, walked, f.io, f.ey); return out;
}
}
