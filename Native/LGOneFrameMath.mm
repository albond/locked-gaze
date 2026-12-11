#include "LGOneFrameMath.h"
#include "LGOneFrameCore.h"
#include <opencv2/imgproc.hpp>
#include <Accelerate/Accelerate.h>
#include <limits>
#include <simd/simd.h>

using namespace cv;
namespace oneframe {

const Settings &settings() { static const Settings s; return s; }

double median(std::vector<double> v) {
    if (v.empty()) return 0;
    const size_t h = v.size() / 2;
    std::nth_element(v.begin(), v.begin() + h, v.end());
    const double high = v[h];
    return v.size() % 2 ? high : (high + *std::max_element(v.begin(), v.begin() + h)) / 2;
}

double interpolate(double x, const std::vector<double> &xs, const std::vector<double> &ys) {
    if (x <= xs.front()) return ys.front();
    if (x >= xs.back()) return ys.back();
    const size_t i = size_t(std::upper_bound(xs.begin(), xs.end(), x) - xs.begin());
    return ys[i - 1] + (ys[i] - ys[i - 1]) / (xs[i] - xs[i - 1]) * (x - xs[i - 1]);
}

// MARK: Filters

/// out[x] = k[0] m[x] + sum k[i] (a(i)[x] + b(i)[x]) for x in from..<to, 32 values at a time in registers.
template <class Low, class High> static inline void symmetric(const float *k, int r, int from, int to, float *out, const Low &low, const High &high) {
    int x = from;
    auto get = [](const float *p) { simd_float16 v; memcpy(&v, p, sizeof v); return v; };
    for (; x + 32 <= to; x += 32) {
        const float *c = low(0); simd_float16 a = get(c + x) * k[0], b = get(c + x + 16) * k[0];
        for (int i = 1; i <= r; i++) { const float *l = low(i) + x, *h = high(i) + x; const float q = k[i]; a += q * (get(l) + get(h)); b += q * (get(l + 16) + get(h + 16)); }
        memcpy(out + x, &a, sizeof a); memcpy(out + x + 16, &b, sizeof b);
    }
    for (; x < to; x++) { float a = low(0)[x] * k[0]; for (int i = 1; i <= r; i++) a += k[i] * (low(i)[x] + high(i)[x]); out[x] = a; }
}

Mat gauss(const Mat &source, double sigma, cv::Rect out) {
    CV_Assert(source.depth() == CV_32F && (out & frameOf(source)) == out);
    const int cn = source.channels(), n = cvRound(sigma * 8 + 1) | 1, r = n / 2, width = out.width * cn;
    Mat result(out.size(), source.type());
    if (out.empty()) return result;
    const Mat1d exact = getGaussianKernel(n, sigma, CV_64F);
    std::vector<float> k(size_t(r) + 1);
    for (int i = 0; i <= r; i++) k[size_t(i)] = float(exact(r + i, 0));
    // Rows that the vertical pass can ask for.
    int first = source.rows, last = -1;
    std::vector<int> row(size_t(out.height + 2 * r));
    for (int i = 0; i < out.height + 2 * r; i++) {
        const int y = borderInterpolate(out.y - r + i, source.rows, BORDER_REFLECT_101);
        row[size_t(i)] = y; first = std::min(first, y); last = std::max(last, y);
    }
    std::vector<int> column(size_t(out.width + 2 * r));
    for (int i = 0; i < out.width + 2 * r; i++) column[size_t(i)] = borderInterpolate(out.x - r + i, source.cols, BORDER_REFLECT_101);
    Mat rows(last - first + 1, width, CV_32F);
    parallel(rows.rows, 16, [&](int a, int b) {
        std::vector<float> padded(size_t((out.width + 2 * r) * cn));
        for (int y = a; y < b; y++) {
            const float *s = source.ptr<float>(first + y);
            for (int i = 0; i < out.width + 2 * r; i++) for (int c = 0; c < cn; c++) padded[size_t(i * cn + c)] = s[column[size_t(i)] * cn + c];
            const float *m = padded.data() + r * cn;
            symmetric(k.data(), r, 0, width, rows.ptr<float>(y), [=](int i) { return m - i * cn; }, [=](int i) { return m + i * cn; });
        }
    });
    parallel(out.height, 16, [&](int a, int b) {
        std::vector<const float *> around(size_t(2 * r + 1));
        for (int from = 0; from < width; from += 512) for (int y = a; y < b; y++) {
            for (int i = -r; i <= r; i++) around[size_t(r + i)] = rows.ptr<float>(row[size_t(y + r + i)] - first);
            const float *const *c = around.data() + r;
            symmetric(k.data(), r, from, std::min(from + 512, width), result.ptr<float>(y), [=](int i) { return c[-i]; }, [=](int i) { return c[i]; });
        }
    });
    return result;
}

Mat1f distanceToZero(const Mat1b &mask) { Mat1f d; distanceTransform(mask, d, DIST_L2, 5); return d; }

Nearest nearest(const Mat1b &set) {
    Nearest n; Mat1i label;
    distanceTransform(set == 0, n.distance, label, DIST_L2, 5, DIST_LABEL_PIXEL);
    double top; minMaxLoc(label, nullptr, &top);
    std::vector<int> at(size_t(top) + 1, 0);
    for (int y = 0; y < set.rows; y++) for (int x = 0; x < set.cols; x++) if (set(y, x)) at[size_t(label(y, x))] = y * set.cols + x;
    n.index.create(set.size());
    parallel(set.rows, 64, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < set.cols; x++) n.index(y, x) = at[size_t(label(y, x))]; });
    return n;
}

void relax(Mat &field, const Mat1b &fixed, const Mat &value, int steps) {
    CV_Assert(field.depth() == CV_32F && field.size() == value.size() && field.type() == value.type());
    const int cn = field.channels(), w = field.cols, h = field.rows;
    const cv::Rect box = boundingRect(fixed == 0);
    for (int y = 0; y < h; y++) {
        const uchar *f = fixed.ptr(y); const float *v = value.ptr<float>(y); float *o = field.ptr<float>(y);
        for (int x = 0; x < w; x++) if (f[x]) for (int c = 0; c < cn; c++) o[x * cn + c] = v[x * cn + c];
    }
    if (box.empty() || steps <= 0) return;
    Mat1f open(box.height, box.width * cn);
    for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) for (int c = 0; c < cn; c++) open(y, x * cn + c) = fixed(box.y + y, box.x + x) ? 0.f : 1.f;
    Mat next = field.clone();
    const int width = box.width * cn;
    const int strip = std::max(16, 40000 / std::max(width, 1));
    for (int step = 0; step < steps; step++) {
        parallel(box.height, strip, [&](int a, int b) {
            std::vector<float> sum(size_t(width + 2 * cn));
            for (int i = a; i < b; i++) {
                const int y = box.y + i;
                const float *u = field.ptr<float>(std::max(y - 1, 0)), *m = field.ptr<float>(y), *d = field.ptr<float>(std::min(y + 1, h - 1));
                for (int side : {-1, box.width}) {
                    const int x = std::clamp(box.x + side, 0, w - 1);
                    for (int c = 0; c < cn; c++) sum[size_t((side + 1) * cn + c)] = u[x * cn + c] + m[x * cn + c] + d[x * cn + c];
                }
                const int x0 = box.x * cn; float *__restrict s = sum.data() + cn;
                for (int x = 0; x < width; x++) s[x] = u[x0 + x] + m[x0 + x] + d[x0 + x];
                float *__restrict o = next.ptr<float>(y) + x0; const float *__restrict f = open.ptr<float>(i), *__restrict now = m + x0;
                for (int x = 0; x < width; x++) o[x] = now[x] + f[x] * ((s[x - cn] + s[x] + s[x + cn]) * (1.f / 9) - now[x]);
            }
        });
        std::swap(field, next);
    }
}

// MARK: Non-negative least squares

namespace {
/// Lowest value reachable from every pixel going up by `slope` per pixel, and highest going down.
void cones(Mat1f &low, Mat1f &high, const Mat1b &on, double slope) {
    const Mat square = Mat::ones(3, 3, CV_8U), cross = getStructuringElement(MORPH_CROSS, cv::Size(3, 3));
    for (int i = 0; i < 120; i++) {
        const float step = float(i % 2 ? slope : slope * 1.414); const Mat &shape = i % 2 ? cross : square; Mat1f below, above;
        erode(low, below, shape); dilate(high, above, shape); std::vector<float> change(size_t(on.rows), 0);
        eachRow(on.rows, [&](int y) {
            float most = 0;
            for (int x = 0; x < on.cols; x++) if (on(y, x)) {
                const float a = std::min(low(y, x), below(y, x) + step), b = std::max(high(y, x), above(y, x) - step);
                most = std::max({most, low(y, x) - a, b - high(y, x)}); low(y, x) = a; high(y, x) = b;
            }
            change[size_t(y)] = most;
        });
        if (*std::max_element(change.begin(), change.end()) < 1e-5f) break;
    }
}
}

void limitSlope(Mat1f &map, const Mat1b &on, double slope) {
    const cv::Rect box = grow(boundingRect(on), 122, map.size()); if (box.empty()) return;     // the cones reach 120 px
    const Mat1b in = on(box); Mat1f part = map(box), low(box.size()), high(box.size());
    auto start = [&] { eachRow(box.height, [&](int y) { for (int x = 0; x < box.width; x++) { low(y, x) = in(y, x) ? part(y, x) : 1e3f; high(y, x) = in(y, x) ? part(y, x) : -1e3f; } }); };
    start(); cones(low, high, in, slope);
    eachRow(box.height, [&](int y) { for (int x = 0; x < box.width; x++) if (in(y, x)) part(y, x) = (low(y, x) + high(y, x)) / 2; });
    start(); cones(low, high, Mat1b(box.size(), uchar(1)), slope);
    eachRow(box.height, [&](int y) { for (int x = 0; x < box.width; x++) if (!in(y, x)) part(y, x) = std::min(std::max(part(y, x), high(y, x)), std::max(low(y, x), high(y, x))); });
}

std::vector<double> nonNegative(const std::vector<double> &gram, const std::vector<double> &right) {
    const int n = int(right.size());
    std::vector<double> x(right.size(), 0), gradient(right);
    std::vector<bool> active(right.size(), false);
    std::vector<int> in;
    double largest = 0; for (double v : right) largest = std::max(largest, std::abs(v));
    const double tolerance = 1e-12 * largest;
    auto solve = [&] {
        const int m = int(in.size());
        std::vector<double> L(size_t(m * m)), z(size_t(m), 0);
        for (int i = 0; i < m; i++) for (int j = 0; j <= i; j++) {
            double s = gram[size_t(in[size_t(i)] * n + in[size_t(j)])];
            for (int k = 0; k < j; k++) s -= L[size_t(i * m + k)] * L[size_t(j * m + k)];
            L[size_t(i * m + j)] = i == j ? std::sqrt(std::max(s, 1e-300)) : s / L[size_t(j * m + j)];
        }
        for (int i = 0; i < m; i++) { double s = right[size_t(in[size_t(i)])]; for (int k = 0; k < i; k++) s -= L[size_t(i * m + k)] * z[size_t(k)]; z[size_t(i)] = s / L[size_t(i * m + i)]; }
        for (int i = m - 1; i >= 0; i--) { double s = z[size_t(i)]; for (int k = i + 1; k < m; k++) s -= L[size_t(k * m + i)] * z[size_t(k)]; z[size_t(i)] = s / L[size_t(i * m + i)]; }
        return z;
    };
    for (int round = 0; round < 10 * n; round++) {
        int best = -1; double top = tolerance;
        for (int i = 0; i < n; i++) if (!active[size_t(i)] && gradient[size_t(i)] > top) { top = gradient[size_t(i)]; best = i; }
        if (best < 0) break;
        active[size_t(best)] = true; in.push_back(best);
        while (true) {
            const auto z = solve();
            double alpha = 1; bool inside = true;
            for (size_t i = 0; i < in.size(); i++) if (z[i] <= 0) { inside = false; const double now = x[size_t(in[i])]; alpha = std::min(alpha, now / (now - z[i] + 1e-300)); }
            if (inside) { for (size_t i = 0; i < in.size(); i++) x[size_t(in[i])] = z[i]; break; }
            std::vector<int> kept;
            for (size_t i = 0; i < in.size(); i++) {
                double &v = x[size_t(in[i])]; v += alpha * (z[i] - v);
                if (z[i] <= 0 && v <= 1e-14 * (1 + std::abs(z[i]))) { v = 0; active[size_t(in[i])] = false; } else kept.push_back(in[i]);
            }
            if (kept.size() == in.size()) { x[size_t(kept.back())] = 0; active[size_t(kept.back())] = false; kept.pop_back(); }
            in = std::move(kept);
            if (in.empty()) break;
        }
        for (int i = 0; i < n; i++) { double s = right[size_t(i)]; for (int j : in) s -= gram[size_t(i * n + j)] * x[size_t(j)]; gradient[size_t(i)] = s; }
    }
    return x;
}

// MARK: Triangles

static double turnOf(Point2d a, Point2d b, Point2d c) { return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x); }

std::vector<Vec3i> delaunay(const std::vector<Point2d> &p) {
    // Bowyer and Watson with a point at infinity (-1), which keeps the hull exact.
    const int n = int(p.size());
    std::vector<Vec3i> t;
    int c = 2;
    while (c < n && std::abs(turnOf(p[0], p[1], p[size_t(c)])) < 1e-12) c++;
    if (c >= n) return t;
    int a = 0, b = 1; if (turnOf(p[0], p[1], p[size_t(c)]) < 0) std::swap(a, b);
    t = {{a, b, c}, {b, a, -1}, {c, b, -1}, {a, c, -1}};
    auto broken = [&](const Vec3i &v, Point2d q) {
        const Point2d A = p[size_t(v[0])] - q, B = p[size_t(v[1])] - q;
        if (v[2] < 0) { const double s = A.x * B.y - A.y * B.x; return s > 0 || (s == 0 && A.dot(B) < 0); }
        const Point2d C = p[size_t(v[2])] - q;
        return A.dot(A) * (B.x * C.y - B.y * C.x) - B.dot(B) * (A.x * C.y - A.y * C.x) + C.dot(C) * (A.x * B.y - A.y * B.x) > 0;
    };
    for (int i = 2; i < n; i++) {
        if (i == c) continue;
        const Point2d q = p[size_t(i)];
        std::vector<Vec2i> edges; std::vector<Vec3i> kept;
        for (const Vec3i &v : t) {
            if (broken(v, q)) for (int k = 0; k < 3; k++) edges.push_back({v[k], v[(k + 1) % 3]}); else kept.push_back(v);
        }
        for (const Vec2i &e : edges) {
            if (std::find(edges.begin(), edges.end(), Vec2i(e[1], e[0])) != edges.end()) continue;
            kept.push_back(e[0] < 0 ? Vec3i(e[1], i, -1) : e[1] < 0 ? Vec3i(i, e[0], -1) : Vec3i(e[0], e[1], i));
        }
        t = std::move(kept);
    }
    t.erase(std::remove_if(t.begin(), t.end(), [&](const Vec3i &v) { return v[2] < 0 || turnOf(p[size_t(v[0])], p[size_t(v[1])], p[size_t(v[2])]) <= 0; }), t.end());
    return t;
}

Mat1f triangulated(const std::vector<Point2d> &points, const std::vector<double> &values, cv::Size size, Point2d origin, double step) {
    Mat1f out(size, std::numeric_limits<float>::quiet_NaN());
    std::vector<Point2d> p; for (Point2d q : points) p.push_back((q - origin) / step);
    for (const Vec3i &v : delaunay(p)) {
        const Point2d a = p[size_t(v[0])], b = p[size_t(v[1])], c = p[size_t(v[2])];
        const double area = turnOf(a, b, c), slack = -1e-10;
        const int x0 = std::max(0, int(std::ceil(std::min({a.x, b.x, c.x}) - 1e-9))), x1 = std::min(size.width - 1, int(std::floor(std::max({a.x, b.x, c.x}) + 1e-9)));
        const int y0 = std::max(0, int(std::ceil(std::min({a.y, b.y, c.y}) - 1e-9))), y1 = std::min(size.height - 1, int(std::floor(std::max({a.y, b.y, c.y}) + 1e-9)));
        for (int y = y0; y <= y1; y++) for (int x = x0; x <= x1; x++) {
            const Point2d q(x, y);
            const double u = turnOf(b, c, q) / area, w = turnOf(c, a, q) / area, s = 1 - u - w;
            if (u >= slack && w >= slack && s >= slack) out(y, x) = float(u * values[size_t(v[0])] + w * values[size_t(v[1])] + s * values[size_t(v[2])]);
        }
    }
    return out;
}

// MARK: Thin-plate spline

static double plate(Point2d d) { const double r2 = d.dot(d); return r2 > 0 ? .5 * r2 * std::log(r2) : 0; }

PlateSpline::PlateSpline(std::vector<Point2d> points, const std::vector<Point2d> &values, double smoothing) : points_(std::move(points)) {
    const int n = int(points_.size());
    Point2d low = points_[0], high = low;
    for (Point2d p : points_) { low = {std::min(low.x, p.x), std::min(low.y, p.y)}; high = {std::max(high.x, p.x), std::max(high.y, p.y)}; }
    shift_ = (low + high) / 2; scale_ = (high - low) / 2;
    if (scale_.x == 0) scale_.x = 1;
    if (scale_.y == 0) scale_.y = 1;
    Mat1d A = Mat1d::zeros(n + 3, n + 3), B = Mat1d::zeros(n + 3, 2);
    for (int i = 0; i < n; i++) {
        for (int j = 0; j < n; j++) A(i, j) = plate(points_[size_t(i)] - points_[size_t(j)]);
        A(i, i) += smoothing;
        const Point2d q = points_[size_t(i)] - shift_;
        A(i, n) = A(n, i) = 1; A(i, n + 1) = A(n + 1, i) = q.x / scale_.x; A(i, n + 2) = A(n + 2, i) = q.y / scale_.y;
        B(i, 0) = values[size_t(i)].x; B(i, 1) = values[size_t(i)].y;
    }
    if (!solve(A, B, weights_, DECOMP_LU)) throw BadInput("The face points are degenerate");
}

Point2d PlateSpline::operator()(Point2d at) const {
    const int n = int(points_.size());
    const Point2d q = at - shift_; const double tail[3] = {1, q.x / scale_.x, q.y / scale_.y};
    Point2d out(0, 0);
    for (int i = 0; i < n; i++) { const double k = plate(at - points_[size_t(i)]); out += Point2d(weights_(i, 0), weights_(i, 1)) * k; }
    for (int i = 0; i < 3; i++) out += Point2d(weights_(n + i, 0), weights_(n + i, 1)) * tail[i];
    return out;
}

// MARK: Matting

Mat1f closedFormMatte(const Mat3f &colour, const Mat1b &person, const Mat1b &wall, const Mat1f &prior) {
    const Settings &S = settings();
    const int w = colour.cols, h = colour.rows, pad = 2, span = w + 2 * pad;
    const size_t cells = size_t(span) * size_t(h + 2 * pad);
    auto cell = [&](int y, int x) { return size_t(y + pad) * size_t(span) + size_t(x + pad); };
    Mat1b unsure = (person | wall) == 0, need, near;
    dilate(unsure, need, Mat());
    Mat1f widest; dilate(prior, widest, Mat::ones(5, 5, CV_8U));
    // The matrix is symmetric with a 5 x 5 stencil: the diagonal and the 12 neighbours that come after.
    const Vec2i after[12] = {{0, 1}, {0, 2}, {1, -2}, {1, -1}, {1, 0}, {1, 1}, {1, 2}, {2, -2}, {2, -1}, {2, 0}, {2, 1}, {2, 2}};
    int slot[3][5]; for (auto &r : slot) std::fill(r, r + 5, -1);
    for (int k = 0; k < 12; k++) slot[after[k][0]][after[k][1] + 2] = k;
    std::vector<double> diagonal(cells, 0);
    std::vector<std::vector<double>> side(12, std::vector<double>(cells, 0));
    // Windows write to three rows, so rows three apart can be filled at the same time.
    for (int phase = 0; phase < 3; phase++) parallel((h - 2 - phase + 2) / 3, 8, [&](int a, int b) {
        for (int i = a; i < b; i++) {
            const int y = 1 + phase + 3 * i;
            for (int x = 1; x < w - 1; x++) {
                if (!need(y, x)) continue;
                double d[9][3], mean[3] = {0, 0, 0};
                for (int k = 0; k < 9; k++) { const Vec3f &v = colour(y - 1 + k / 3, x - 1 + k % 3); for (int c = 0; c < 3; c++) mean[c] += (d[k][c] = v[c]); }
                for (double &m : mean) m /= 9;
                double s[6] = {S.matteSmooth / 9, 0, 0, S.matteSmooth / 9, 0, S.matteSmooth / 9};
                for (auto &q : d) {
                    for (int c = 0; c < 3; c++) q[c] -= mean[c];
                    s[0] += q[0] * q[0] / 9; s[1] += q[0] * q[1] / 9; s[2] += q[0] * q[2] / 9; s[3] += q[1] * q[1] / 9; s[4] += q[1] * q[2] / 9; s[5] += q[2] * q[2] / 9;
                }
                const double A = s[3] * s[5] - s[4] * s[4], B = s[2] * s[4] - s[1] * s[5], C = s[1] * s[4] - s[2] * s[3], det = s[0] * A + s[1] * B + s[2] * C;
                const double inv[6] = {A / det, B / det, C / det, (s[0] * s[5] - s[2] * s[2]) / det, (s[1] * s[2] - s[0] * s[4]) / det, (s[0] * s[3] - s[1] * s[1]) / det};
                for (int k = 0; k < 9; k++) {
                    const double *q = d[k];
                    const double v[3] = {inv[0] * q[0] + inv[1] * q[1] + inv[2] * q[2], inv[1] * q[0] + inv[3] * q[1] + inv[4] * q[2], inv[2] * q[0] + inv[4] * q[1] + inv[5] * q[2]};
                    const size_t at = cell(y - 1 + k / 3, x - 1 + k % 3);
                    for (int j = k; j < 9; j++) {
                        const double g = -(1 + v[0] * d[j][0] + v[1] * d[j][1] + v[2] * d[j][2]) / 9;
                        if (j == k) diagonal[at] += 1 + g; else side[size_t(slot[j / 3 - k / 3][j % 3 - k % 3 + 2])][at] += g;
                    }
                }
            }
        }
    });
    long offset[12]; for (int k = 0; k < 12; k++) offset[k] = long(after[k][0]) * span + after[k][1];
    // Conjugate gradient on the unsure pixels; certain ones stand at their value and move to the right side.
    std::vector<double> x(cells, 0), r(cells, 0), z(cells, 0), p(cells, 0), q(cells, 0), free(cells, 0), inverse(cells, 0), known(cells, 0);
    for (int y = 0; y < h; y++) for (int i = 0; i < w; i++) { const size_t c = cell(y, i); free[c] = unsure(y, i) ? 1 : 0; known[c] = person(y, i) ? 1 : 0; }
    // Rows are worked between their first and last unsure pixel.
    std::vector<int> from(size_t(h), 0), count(size_t(h), 0);
    for (int y = 0; y < h; y++) { int a = 0, b = w; while (a < b && !unsure(y, a)) a++; while (b > a && !unsure(y, b - 1)) b--; from[size_t(y)] = a; count[size_t(y)] = b - a; }
    auto each = [&](const auto &work) { eachRow(h, [&](int y) { if (count[size_t(y)]) work(cell(y, from[size_t(y)]), count[size_t(y)], y); }); };
    auto multiply = [&](const std::vector<double> &in, std::vector<double> &out, const auto &then) {
        each([&](size_t s, int n, int y) {
            const double *__restrict v = in.data() + s, *__restrict f = free.data() + s, *__restrict d = diagonal.data() + s; double *__restrict o = out.data() + s;
            for (int i = 0; i < n; i++) o[i] = d[i] * v[i];
            for (size_t k = 0; k < 12; k += 4) {
                const long e0 = offset[k], e1 = offset[k + 1], e2 = offset[k + 2], e3 = offset[k + 3];
                const double *__restrict m0 = side[k].data() + s, *__restrict m1 = side[k + 1].data() + s, *__restrict m2 = side[k + 2].data() + s, *__restrict m3 = side[k + 3].data() + s;
                for (int i = 0; i < n; i++) o[i] += m0[i] * v[i + e0] + m0[i - e0] * v[i - e0] + m1[i] * v[i + e1] + m1[i - e1] * v[i - e1] + m2[i] * v[i + e2] + m2[i - e2] * v[i - e2] + m3[i] * v[i + e3] + m3[i - e3] * v[i - e3];
            }
            for (int i = 0; i < n; i++) o[i] *= f[i];
            then(s, n, y);
        });
    };
    const auto nothing = [](size_t, int, int) {};
    multiply(known, q, nothing);
    double start = 0;
    for (int y = 0; y < h; y++) for (int i = 0; i < w; i++) {
        const size_t c = cell(y, i);
        if (!unsure(y, i)) { diagonal[c] = 0; continue; }
        const double pull = widest(y, i) < S.matteDoubt ? S.matteStrong : S.matteWeak;
        diagonal[c] += pull; inverse[c] = 1 / diagonal[c];
        r[c] = pull * prior(y, i) - q[c]; x[c] = prior(y, i); start += r[c] * r[c];
    }
    multiply(x, q, nothing);
    // Sums are kept per row, so the answer does not depend on the number of threads.
    std::vector<Vec2d> part(size_t(h), Vec2d(0, 0));
    auto total = [&] { Vec2d t(0, 0); for (const Vec2d &v : part) t += v; return t; };
    auto dot = [](const double *a, const double *b, int n) { double v; vDSP_dotprD(a, 1, b, 1, &v, vDSP_Length(n)); return v; };
    each([&](size_t s, int n, int y) {
        for (size_t c = s; c < s + size_t(n); c++) { r[c] -= q[c]; z[c] = r[c] * inverse[c]; p[c] = z[c]; }
        part[size_t(y)] = {dot(&r[s], &z[s], n), 0};
    });
    double rz = total()[0]; const double goal = start * S.matteTolerance * S.matteTolerance;
    for (int round = 0; round < 4000 && rz > 0; round++) {
        multiply(p, q, [&](size_t s, int n, int y) { part[size_t(y)] = {dot(&p[s], &q[s], n), 0}; });
        const double alpha = rz / total()[0];
        each([&](size_t s, int n, int y) {
            for (size_t c = s; c < s + size_t(n); c++) { x[c] += alpha * p[c]; r[c] -= alpha * q[c]; z[c] = r[c] * inverse[c]; }
            part[size_t(y)] = {dot(&r[s], &z[s], n), dot(&r[s], &r[s], n)};
        });
        const Vec2d next = total(); if (next[1] <= goal) break;
        const double beta = next[0] / rz; rz = next[0];
        each([&](size_t s, int n, int) { for (size_t c = s; c < s + size_t(n); c++) p[c] = z[c] + beta * p[c]; });
    }
    Mat1f share(h, w);
    for (int y = 0; y < h; y++) for (int i = 0; i < w; i++) share(y, i) = unsure(y, i) ? float(clamp01(x[cell(y, i)])) : person(y, i) ? 1.f : 0.f;
    return share;
}
}
