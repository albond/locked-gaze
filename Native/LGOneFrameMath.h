// Small numeric tools of the one-frame avatar.
#pragma once
#include <opencv2/core.hpp>
#include <dispatch/dispatch.h>
#include <algorithm>
#include <cmath>
#include <vector>

namespace oneframe {
/// Runs body(begin, end) over 0..<count on several threads. The body must not throw.
template <class Body> void parallel(int count, int grain, const Body &body) {
    const int parts = std::min((count + grain - 1) / std::max(grain, 1), 24);
    if (parts <= 1) { if (count > 0) body(0, count); return; }
    const Body *b = &body;
    dispatch_apply(size_t(parts), DISPATCH_APPLY_AUTO, ^(size_t i) {
        (*b)(int(int64_t(count) * int64_t(i) / parts), int(int64_t(count) * int64_t(i + 1) / parts));
    });
}
/// body(y) for every row of a picture, on several threads.
template <class Body> void eachRow(int rows, const Body &body) { parallel(rows, 32, [&](int a, int b) { for (int y = a; y < b; y++) body(y); }); }
template <class T> inline T clamp01(T t) { return t < 0 ? T(0) : t > 1 ? T(1) : t; }
template <class T> inline T smooth(T t) { t = clamp01(t); return t * t * (3 - 2 * t); }
inline cv::Rect frameOf(const cv::Mat &m) { return {0, 0, m.cols, m.rows}; }
inline cv::Rect grow(cv::Rect r, int by, cv::Size limit) { return cv::Rect(r.x - by, r.y - by, r.width + 2 * by, r.height + 2 * by) & cv::Rect({0, 0}, limit); }
double median(std::vector<double> v);
/// Linear interpolation with constant ends; xs ascending.
double interpolate(double x, const std::vector<double> &xs, const std::vector<double> &ys);

/// Gaussian blur of a float picture with any channel count: the kernel and border (reflect 101) of
/// cv::GaussianBlur, on several threads. Only `out` is computed; the result has its size.
cv::Mat gauss(const cv::Mat &source, double sigma, cv::Rect out);
inline cv::Mat gauss(const cv::Mat &source, double sigma) { return gauss(source, sigma, frameOf(source)); }
/// Distance in px from every pixel to the nearest zero pixel.
cv::Mat1f distanceToZero(const cv::Mat1b &mask);
/// For every pixel the distance to the set and the linear index of the nearest pixel of the set.
struct Nearest { cv::Mat1f distance; cv::Mat1i index; };
Nearest nearest(const cv::Mat1b &set);
/// `steps` rounds of: 3 x 3 mean (replicated border), then `fixed` pixels back to `value`.
void relax(cv::Mat &field, const cv::Mat1b &fixed, const cv::Mat &value, int steps);

/// The nearest map on `on` that climbs by no more than `slope` per pixel (the middle of the closest
/// one below and the closest one above). Outside, the map only comes to meet the rim of `on`.
void limitSlope(cv::Mat1f &map, const cv::Mat1b &on, double slope);

/// Non-negative least squares from the normal equations: min x'Gx - 2h'x, x >= 0 (Lawson and Hanson).
std::vector<double> nonNegative(const std::vector<double> &gram, const std::vector<double> &right);

/// Delaunay triangles of plane points, counter-clockwise in a frame with y up.
std::vector<cv::Vec3i> delaunay(const std::vector<cv::Point2d> &points);
/// Values at the points carried linearly over their Delaunay triangles; NaN outside the hull.
/// Pixel (i, j) of the grid is the place origin + step * (i, j).
cv::Mat1f triangulated(const std::vector<cv::Point2d> &points, const std::vector<double> &values, cv::Size size, cv::Point2d origin, double step);

/// Thin-plate spline with a linear part through (or, smoothed, near) values at points.
class PlateSpline {
public:
    PlateSpline(std::vector<cv::Point2d> points, const std::vector<cv::Point2d> &values, double smoothing);
    cv::Point2d operator()(cv::Point2d at) const;
private:
    std::vector<cv::Point2d> points_;
    cv::Mat1d weights_;
    cv::Point2d shift_, scale_;
};

/// Closed-form matting (Levin, Lischinski, Weiss 2008) with a pull to `prior`: the share of the
/// person at every pixel; `person` and `wall` pixels are certain. `colour` is 0...1.
cv::Mat1f closedFormMatte(const cv::Mat3f &colour, const cv::Mat1b &person, const cv::Mat1b &wall, const cv::Mat1f &prior);
}
