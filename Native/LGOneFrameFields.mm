// The five motion fields: turns of the head with its hair and neck, breath, lift.
#include "LGOneFrameCore.h"
#include "LGOneFrameMath.h"
#include <opencv2/imgproc.hpp>

using namespace cv;
namespace oneframe {
namespace {
/// How much every point of a chain follows the head (1) or the body (0): a light strand held at the
/// skull, down to ear height, and at the shoulder line follows the straight mix of the two.
std::vector<double> chainHold(const Chain &p, const Mesh &mesh) {
    const auto &f = mesh.p; const Point2d e = f[45] - f[36], ey = Point2d(-e.y, e.x) / norm(e); const double ear = ((f[1] + f[15]) / 2 - f[27]).dot(ey);
    int skull = -1, body = -1; std::vector<double> way(1, 0);
    for (int i = 0; i < int(p.size()); i++) {
        if (i) way.push_back(way.back() + norm(p[size_t(i)] - p[size_t(i) - 1]));
        if (skull < 0 && (p[size_t(i)] - f[27]).dot(ey) > ear) skull = i;
        if (body < 0 && p[size_t(i)].y > mesh.shoulder(p[size_t(i)].x)) body = i;
    }
    std::vector<double> out(p.size(), 1); if (body < 0) return out;
    const double end = way[size_t(body)]; double start = skull > 0 && skull < body ? way[size_t(skull)] : 0;
    if (skull == 0) start = -((p[0] - f[27]).dot(ey) - ear);         // the way from ear height to the first point hangs too
    for (size_t i = 0; i < out.size(); i++) out[i] = clamp01((end - way[i]) / std::max(end - start, 1e-6));
    return out;
}

/// Chain values as a dense map: weighted mean of the chain points around.
Mat1f spreadHold(const std::vector<Chain> &chains, const Mesh &mesh, cv::Rect box) {
    Mat2f v = Mat2f::zeros(H, W); const double s = .1 * mesh.io;
    for (const Chain &p : chains) {
        const auto h = chainHold(p, mesh);
        for (size_t i = 1; i < p.size(); i++) for (int k = 0; k < 8; k++) {
            const double t = k / 7.; const Point2d q = p[i - 1] + (p[i] - p[i - 1]) * t;
            v(std::clamp(int(std::nearbyint(q.y)), 0, H - 1), std::clamp(int(std::nearbyint(q.x)), 0, W - 1)) = {float(h[i - 1] + (h[i] - h[i - 1]) * t), 1};
        }
    }
    const Mat2f near = gauss(v, s, box), far = gauss(v, 4 * s, box); Mat1f out = Mat1f::zeros(H, W);
    for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) {
        const double a = near(y, x)[0] + 1e-4 * far(y, x)[0], b = near(y, x)[1] + 1e-4 * far(y, x)[1]; if (b > 1e-9) out(box.y + y, box.x + x) = float(a / b);
    }
    return out;
}

/// Picture move per radian of a turn of the solid head about an axis through a point in the neck.
struct Turn {
    Vec3d axis, pivot; Point2d centre; double distance;
    Vec2d operator()(double x, double y, double z) const {
        const Vec3d v = axis.cross(Vec3d(x, y, z) - pivot); return {v[0] + (x + centre.x) * v[2] / distance, v[1] + (y + centre.y) * v[2] / distance};
    }
};
}

void makeFields(Maps &maps, const Mat1b &mask, const Mat1f &face, const HeadArea &area, bool beard, const HeadShape &head, const Strands &strands, const Mesh &mesh) {
    const Settings &S = settings(); const auto &f = mesh.p; const double io = mesh.io; const Mat1b on = mask > 127;
    // Shoulder line and jaw under every column.
    std::vector<double> line(W), jaw(W), jx, jy; std::vector<Point2d> bone(f.begin(), f.begin() + 17); std::stable_sort(bone.begin(), bone.end(), [](Point2d a, Point2d b) { return a.x < b.x; });
    for (Point2d p : bone) { jx.push_back(p.x); jy.push_back(p.y); }
    for (int x = 0; x < W; x++) { line[size_t(x)] = mesh.shoulder(x); jaw[size_t(x)] = interpolate(x, jx, jy); }
    const double neckLeft = (f[96].x + f[98].x + f[100].x) / 3, neckRight = (f[97].x + f[99].x + f[101].x) / 3;
    // The solid head: the oval, what the segmenter calls face beyond it (beard, ears), and hair and hats
    // above the ears; further out only what the networks see as head, else it is a raised arm or a shoulder.
    Mat1b joined(H, W), solid(H, W); const double chin = f[8].y;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { solid(y, x) = face(y, x) > .5f && on(y, x) && y < chin + (beard ? S.beardMax : S.chinMax) * io; joined(y, x) = solid(y, x) || head.oval(y, x); }
    Mat1i label; connectedComponents(joined, label); const int mine = label(std::clamp(int(f[57].y), 0, H - 1), std::clamp(int(f[57].x), 0, W - 1));
    const Mat1f fromOval = distanceToZero(head.oval == 0); const Point2d ears = (f[2] + f[14]) / 2;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++)
        solid(y, x) = head.oval(y, x) || (solid(y, x) && label(y, x) == mine) || (on(y, x) && (Point2d(x, y) - ears).dot(mesh.ey) < 0 && fromOval(y, x) < S.headReach * io && (fromOval(y, x) < S.headNear * io || area.sure(y, x)));
    const Mat1f away = distanceToZero(solid == 0); Mat1b core(H, W); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) core(y, x) = away(y, x) / io <= S.jawEdge;
    // Hair that hangs below the ears has its own law.
    const bool hanging = !strands.chains.empty(); Mat1f hair = Mat1f::zeros(H, W), hold = hair;
    if (hanging) {
        // Where hair lies on clothes the passage is soft, towards the wall it is not.
        Mat1f h(H, W); Mat2f lying(H, W); eachRow(H, [&](int y) { for (int x = 0; x < W; x++) { const float v = h(y, x) = strands.hair(y, x) ? 1.f : 0.f, o = on(y, x) ? 1.f : 0.f; lying(y, x) = {v * o, o}; } });
        const cv::Rect box = grow(boundingRect(strands.hair), cvCeil(4 * S.hairSoft * io) + 2, h.size()); hold = spreadHold(strands.chains, mesh, box); const Mat1f sharp = gauss(h, .04 * io, box); const Mat2f soft = gauss(lying, S.hairSoft * io, box); const Point2d ear = (f[1] + f[15]) / 2;
        hair = Mat1f::zeros(H, W);
        for (int y = 0; y < box.height; y++) for (int x = 0; x < box.width; x++) {
            const cv::Point p(box.x + x, box.y + y); const float v = on(p) ? soft(y, x)[0] / std::max(soft(y, x)[1], 1e-3f) : sharp(y, x); hair(p) = float(v * clamp01((Point2d(p) - ear).dot(mesh.ey) / (.2 * io)));
        }
    }
    // Share of the head's move: all of it on the head, then the neck repeats the jaw less and less towards the collar.
    Mat1f share(H, W), rise(H, W), past(H, W);
    parallel(H, 16, [&](int a, int b) {
        for (int y = a; y < b; y++) for (int x = 0; x < W; x++) {
            const double l = line[size_t(x)], s = (y - jaw[size_t(x)]) / std::max(l - jaw[size_t(x)], .3 * io), p = std::max(away(y, x) / io - S.jawEdge, 0.), bare = 1 - smooth(p / S.jawStrip);
            const double lies = beard ? 1 - smooth(((Point2d(x, y) - f[8]).dot(mesh.ey) / io - S.beardLies) / S.beardRests) : 1, go = bare * lies;      // a long beard comes to rest on the chest
            past(y, x) = float(p); share(y, x) = float((bare + (1 - bare) * S.neckShare * std::exp(-p / S.neckFade)) * (1 - smooth((s - S.collarFrom) / S.collarSpan) * (1 - bare)) * lies);
            // Breath: chest, shoulders and the lower picture edge rise as one garment, less towards the arms and the neck.
            const double xr = (x - f[8].x) / io, yr = (y - l) / io, outside = std::max({neckLeft - x, x - neckRight, 0.}) / io, k = hair(y, x), q = hold(y, x);
            double side = (S.garmentTop + (1 - S.garmentTop) * smooth((yr + .2) / S.garmentSpan)) / (1 + std::pow(std::abs(xr) / 3.2, 3.2));
            if (yr < -.2) side = std::max(side * (1 + std::clamp(yr + .2, -.6, 0.)), S.headShare);
            const double middle = std::exp(-std::pow((x - (neckLeft + neckRight) / 2) / (.55 * (neckRight - neckLeft)), 2)), centre = S.headShare + (1 - S.headShare) * smooth(yr / .8);
            double v = side * (1 - middle) + (yr > 1 ? side : std::min(centre, std::max(side, S.headShare))) * middle; const double rigid = std::max(go, outside < .02 ? clamp01(1 - s) : 0.);
            v = v * (1 - rigid) + S.headShare * rigid; if (hanging) v = v * (1 - k) + (q * S.headShare + (1 - q) * side) * k; rise(y, x) = float(v);
        }
    });
    rise = Mat1f(gauss(rise, .05 * io));
    const Matx33d &R = head.pose.R; const Point2d eyes = (mesh.mean(36, 42) + mesh.mean(42, 48)) / 2, centre = (eyes - Point2d(W / 2., H / 2.)) / io; const double far = S.focal / io;
    const Turn turns[3] = {{{R(0, 2), R(1, 2), R(2, 2)}, R * S.pivotRoll, centre, far}, {{R(0, 1), R(1, 1), R(2, 1)}, R * S.pivotYaw, centre, far}, {{-R(0, 0), -R(1, 0), -R(2, 0)}, R * S.pivotPitch, centre, far}};
    const Vec2d lift(-io * mesh.ey.x, -io * mesh.ey.y); const Nearest toCore = nearest(core), toPerson = nearest(on);
    for (int k = 0; k < 5; k++) {
        Mat2f raw(H, W);
        if (k == 3) parallel(H, 16, [&](int a, int b) {
            for (int y = a; y < b; y++) for (int x = 0; x < W; x++) {
                const double xr = (x - f[8].x) / io, yr = (y - line[size_t(x)]) / io, sign = xr > 0 ? 1 : xr < 0 ? -1 : 0;
                raw(y, x) = {float(S.wide * sign * smooth((std::abs(xr) - .5) / 1.2) * smooth((yr + .3) / .9) * (1 - hair(y, x) * hold(y, x)) * io), float(-rise(y, x) * io)};
            }
        }); else {
            const int turn = k == 4 ? -1 : k; const Mat1f &Z = head.depth;
            auto move = [&](int y, int x, double z) { const Vec2d v = turn < 0 ? lift : turns[turn]((x - eyes.x) / io, (y - eyes.y) / io, z) * io; return Vec2f(float(v[0]), float(v[1])); };
            Mat2f carried(H, W);
            parallel(H, 16, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < W; x++) { const int at = toCore.index(y, x), v = at / W, u = at % W; carried(y, x) = move(v, u, Z(v, u)); } });
            const Mat2f calm = gauss(carried, .06 * io);
            parallel(H, 16, [&](int a, int b) {
                for (int y = a; y < b; y++) for (int x = 0; x < W; x++) {
                    const float soft = clamp01(past(y, x) / .08f); Vec2f v = (carried(y, x) * (1 - soft) + calm(y, x) * soft) * share(y, x);
                    if (hanging) { const float q = hair(y, x); v = v * (1 - q) + move(y, x, S.hairDepth) * (hold(y, x) * q); } raw(y, x) = v;
                }
            });
        }
        // Outside the outline every point moves like the nearest point of the person; the wall itself stands in its own layer.
        Mat2f carried(H, W), out(H, W); parallel(H, 16, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < W; x++) { const int at = toPerson.index(y, x); carried(y, x) = raw(at / W, at % W); } });
        const Mat2f calm = gauss(carried, 3);
        parallel(H, 16, [&](int a, int b) { for (int y = a; y < b; y++) for (int x = 0; x < W; x++) { const float m = clamp01(toPerson.distance(y, x) / float(S.outline)); out(y, x) = raw(y, x) * (1 - m) + calm(y, x) * m; } });
        maps.fields[size_t(k)] = out;
    }
    maps.weight = share; if (hanging) for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) maps.weight(y, x) = share(y, x) * (1 - hair(y, x)) + hold(y, x) * hair(y, x);
}
}
