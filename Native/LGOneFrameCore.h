// Internals of the one-frame avatar. Not part of the public interface.
// Units: "io" is the eye distance of the photo; picture axes are x right, y down, z towards the camera.
#pragma once
#include <opencv2/core.hpp>
#include <array>
#include <stdexcept>
#include <vector>

namespace oneframe {
constexpr int W = 1280, H = 720;
constexpr int kSegmenterSide = 256, kSegmenterClasses = 6, kSegmenterBoxes = 5, kDepthSide = 770;

/// The numbers of the avatar; lengths are in io unless marked px.
struct Settings {
    // Input checks
    double minEyeDistance = 24, maxEyeDistance = 330;   // px
    double minFaceCover = .6;                            // share of the face oval the person mask must cover
    // Choice between the person mask and the cut-out of the main subject
    double subjectKeep = .97;                            // least share of the face the cut-out must hold
    double subjectNear = 1.3, subjectAdd = 2.3;          // around the face: where the two are compared, io2 it may add there
    double subjectBody = .5, subjectWall = .3;           // adds more io2 than this and less of it is wall: somebody else or a hand
    // Person segmenter
    double segmenterBox = 3.6;                           // side of a box
    double boxSkip = .02, boxFade = .15;                 // share of a box side: unused border, then fade-in
    double hatFrom = -.1, hatSpan = .2;                  // height above the brows from which "others" counts as hair
    double trustFace = .8;                               // least person share on the face, else the answer is dropped
    double widerFrom = .35, widerSpan = .2;              // how far beyond the person mask the segmenter may add hair
    double colourReach = .5, colourSoft = .015;          // distance over which hair and wall colours are gathered
    double likeFrom = .55, likeSpan = .2;                // colour vote: start and width
    double hairNear = .35;                               // how far from hair the segmenter overrules the person mask
    // Depth network
    double depthBox = 4.2, depthUp = .35;                // side of the box, how far it stands above the eyes
    double reliefWide = .45, reliefSoft = .02;           // forms finer than this come from the network; final blur
    double reliefNet = .7, reliefOwn = .5;               // share of the network's small forms, of the face model's
    double reliefHair = 1.2;                             // share of the network's small forms inside hair
    double reliefLow = -.5, reliefHigh = .6;             // limits of a small form
    double slope = 4;                                    // steepest height of the head per io along the picture; a steeper step folds
    // Head outline
    double headSure = .3;                                // hair or face answer from which a place is seen as head
    double room = .7;                                    // so sure of the wall and the mask in doubt: the outline ran into a thing behind
    double skull = 1.35;                                 // to each side of the face the outline is believed, further only with hair or face
    double hairGap = .12;                                // hair further than this from the head and other hair is not its hair
    // Head depth
    double rim = -1.05, crown = -1.45;                   // depth of the head outline at the sides and at the top
    double sidePower = 2, crownPower = 4;                // fullness of the dome
    double crownFrom = .3, crownTo = 1.1;                // height above the eyes where the crown shape fades in
    double chinFull = .10, chinEnd = .34;                // share of the face width: full chin, end of the chin
    double fitSmoothing = .02;                           // of the spline that brings the model onto the face
    int domeSteps = 300;                                 // relaxation steps per level
    double hairDepth = -.8;                              // hair that hangs beside the neck
    // Share of the head motion
    double headReach = .7, headNear = .25;               // how far beyond the oval hair, ears and hats belong to the head; how far unseen
    double beardMax = 1.2, chinMax = .2, jawEdge = .02;  // how far below the chin a beard or a full chin may hang; margin below the face
    double beardLies = .45, beardRests = .75;            // below the chin: where a long beard begins to lie on the chest, way to full rest
    double hairSoft = .1;                                // passage from hanging hair to the clothes under it
    double jawStrip = .16;                               // strip of neck skin where the jaw lets go
    double neckShare = .45, neckFade = .42;              // share of the jaw's move in the neck, and its fade length
    double collarFrom = .8, collarSpan = .9;             // where skin goes under clothes, 1 = shoulder line
    double outline = 3;                                  // px outside the person over which the field is softened
    // Beard: strands + .5 darkness + 2 lost redness, against the bare skin of the same face
    double beardLimit = .40;
    // Breath
    double garmentTop = .55, garmentSpan = 1;            // rise at the shoulder line (chest = 1), height to full rise
    double headShare = .2;                               // part of the rise passed on to neck and head
    double wide = .4;                                    // outward move of the sides
    double chest = 7;                                    // rise in px at an eye distance of 95 px
    // Turns: centres from the point between the eyes, in the frame of the head
    cv::Vec3d pivotRoll{0, .85, -1.4}, pivotYaw{0, .85, -1.9}, pivotPitch{0, .6, -1.1};
    double focal = 914;                                  // px at a width of 1280: a webcam of about 70 degrees
    // Desk in front of the person
    double deskBlur = 8;                                 // px, half width of the soft edge
    double deskNear = .3;                                // how far beside the clothes they are mirrored
    // Person layer and wall; px at an eye distance of 95 px
    double wispReach = 12, rimReach = 8;                 // how far wisps may reach; strip next to the mask always solved
    double wispGrow = 2, wispThin = 7;                   // margin around a wisp, widest wisp
    double wispGain = 2.5, wispFloor = 2.5;              // how far a wisp must beat the detail of the wall
    double solidFrom = 2, solidTo = 7;                   // inside the mask the person becomes opaque between these
    double clear = 3, plainLevels = 8, plainCosine = .3; // strip pixels that are certainly wall
    double seam = 1.5, quiet = 2, alike = 22;            // seam of the wall; grey levels that are noise; colour trust
    double wallDepth = 28;                               // how far the wall is continued along its own lines
    // Strand matte
    double thing = .05;                                  // blur of the hair answer: without hair near, the cut-out of the subject decides
    double inner = .12, thingInner = .02;                // inside the head outline and inside such a thing nothing can be wall
    double faint = .06;                                  // faintest answer that makes a pixel unsure
    double matteSmooth = 1e-5, matteWeak = 4e-3, matteStrong = .3, matteDoubt = .16;
    double matteTolerance = 1e-6;                        // relative residual of the solver
    // Hair strands
    double strandGap = .11, strandStep = .15, strandLeast = .3;   // between chains, between points of one, shortest chain
    double fringe = .38;                                 // hair edge closer than this above the brows: roots are at the crown
    // Light
    double shadeSkin = .8, shadeHair = .7, shadeSoft = .12;
    int lampCount = 140, fillCount = 64, fillStep = 3;
    double lampBehind = -.35, lampSoft = 12, keyNear = 35;   // degrees for the last two
    double rayReach = 2.2, rayStep = .035, rayGrowth = 1.09, ridge = .02, lightFloor = .2, lightTurn = 3;
    double displayGamma = 2.2;
};
const Settings &settings();

struct BadInput : std::runtime_error { using std::runtime_error::runtime_error; };

struct Box { double x, y, side; };

/// Segmenter answers blended over the boxes, 0...1.
struct Classes { cv::Mat1f wall, hair, known, face; };

/// 106 points: 68 face, 18 hair outline, 10 shoulders, 6 neck, 4 head sides.
struct Mesh {
    std::vector<cv::Point2d> p;
    double io = 0;
    cv::Point2d ex, ey;                                  // along the eyes, down the face
    std::vector<double> shoulderX, shoulderY;            // the shoulder line, sorted by x
    double shoulder(double x) const;
    cv::Point2d mean(int from, int to) const;
};

/// What the photo hides behind a desk or laptop at its lower edge.
struct Occluder { cv::Mat1f desk; cv::Mat3f source, rest, fine; cv::Mat1b low, band; cv::Mat1f alpha; bool present = false; };

using Chain = std::vector<cv::Point2d>;
struct Strands { cv::Mat1b hair; std::vector<Chain> chains; };

struct Matte { cv::Mat1f alpha; cv::Mat3f wall; };

struct Pose3 { double scale = 0; cv::Matx33d R; cv::Point2d t; };
/// Head outline without what its rays ran into, the places the networks see as hair, hat or face,
/// and the hair that hangs on this head.
struct HeadArea { cv::Mat1b oval, sure; cv::Mat1f hair; };
struct HeadShape { cv::Mat1b oval; cv::Mat1f small, depth; Pose3 pose; };

/// All the renderer needs.
struct Maps {
    cv::Mat3b photo;
    cv::Mat1f alpha, depth, weight;
    cv::Mat3f wall, person;                              // person = source - (1 - alpha) wall
    std::array<cv::Mat2f, 5> fields;                     // px per radian of roll, yaw, pitch; per breath; per io of lift
    cv::Mat3f light;                                     // log brightness per radian of roll, yaw, pitch
    Occluder occluder;
    std::array<cv::Vec2d, 5> bandMean{};                 // mean field over the visible clothes behind the desk edge
    double io = 0;
};

// LGOneFrameHead.mm
Mesh makeMesh(const std::vector<cv::Point2d> &face, const cv::Mat1b &smallMask);
cv::Mat1b onePerson(const cv::Mat1b &smallMask, const std::vector<cv::Point2d> &face);
bool takeSubject(cv::Mat1b &subject, const cv::Mat1b &person, const cv::Mat1f &wall, const Mesh &mesh);
cv::Mat1b headOutline(const Mesh &mesh);
HeadArea findHead(const cv::Mat1b &mask, const Classes &classes, const Mesh &mesh);
bool bearded(const cv::Mat3b &photo, const cv::Mat1f &face, const Mesh &mesh);
HeadShape headShape(const Mesh &mesh, const cv::Mat1b &oval);
void addRelief(HeadShape &head, const Mesh &mesh, const cv::Mat1f &networkDepth, const cv::Mat1f &hair);
cv::Mat3f lightChange(const cv::Mat3b &photo, const cv::Mat1b &on, const HeadShape &head, const Mesh &mesh, const cv::Mat1f &hair);

// LGOneFrameMatte.mm
std::vector<Box> segmenterBoxes(const Mesh &mesh);
Box depthBox(const Mesh &mesh);
void segmenterInput(const cv::Mat3b &photo, Box box, float *rgb);
void depthInput(const cv::Mat3b &photo, Box box, float *rgb);
Classes blendClasses(const std::vector<Box> &boxes, const std::vector<float> &probabilities, const Mesh &mesh);
cv::Mat1f placeDepth(Box box, const std::vector<float> &depth);
Occluder findOccluder(const cv::Mat3b &photo, const cv::Mat1b &mask, const cv::Mat1f &hair, const Mesh &mesh);
Matte strandMatte(const cv::Mat3f &source, const cv::Mat1f &mask, const Classes &classes, const Mesh &mesh, bool subject);

// LGOneFrameStrands.mm
Strands findStrands(const cv::Mat3b &photo, const cv::Mat1f &hair, const cv::Mat1b &mask, const Mesh &mesh);

// LGOneFrameFields.mm
void makeFields(Maps &maps, const cv::Mat1b &mask, const cv::Mat1f &face, const HeadArea &area, bool beard, const HeadShape &head, const Strands &strands, const Mesh &mesh);
}
