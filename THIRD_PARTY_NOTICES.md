# Licensing and third-party notices

## Project code

Copyright (C) 2026 albond. Original Locked Gaze source code and accompanying
documentation are licensed under the
[GNU Affero General Public License, version 3 only](LICENSE) (AGPL-3.0-only),
except where a file or directory states different terms.

In short: you may use, study, modify and share this code in free or paid
products, as long as you keep the copyright notices and credit albond, and you
release the complete source of your version under the AGPL-3.0, including when
people use it over a network. This summary does not replace the license text.

### Earlier releases

Locked Gaze 1.2.0 and earlier were published under the MIT License. Code as
published in those releases remains available under the MIT License; the last
MIT-licensed state of the public repository is commit
[`274f4e4`](https://github.com/albond/locked-gaze/tree/274f4e4744fc30005f471c44f626dbcc4ccdc5aa).
Every change made after version 1.2.0 is licensed only under AGPL-3.0-only.

### Models

Model weights, compiled models, and model packages are not covered by the
source-code license. Any separately supplied model artifacts require their own
applicable terms. The source-code license does not grant rights to third-party
models, datasets, trademarks, or services.

## OpenCV

The native pipeline uses OpenCV 4.12.0, licensed under Apache License 2.0.
The full license is preserved in [OpenCV-LICENSE.txt](LICENSES/OpenCV-LICENSE.txt).

- [OpenCV source](https://github.com/opencv/opencv/tree/4.12.0)
- [OpenCV licensing](https://opencv.org/license/)

## Carotene / Tegra HAL

The OpenCV build links its Carotene / Tegra HAL implementation. Applicable
BSD-style copyright and license headers are reproduced in
[Carotene-NOTICES.txt](LICENSES/Carotene-NOTICES.txt). This component retains
its own terms and is not relicensed under the project's AGPL-3.0-only license.

## MediaPipe selfie multiclass segmenter

The Away avatar uses the MediaPipe selfie multiclass (256 × 256) segmentation
network by Google, licensed under Apache License 2.0. It is converted to Core ML
with unchanged weights; the channel order is changed and the final softmax is
part of the converted model.

- [Model card](https://huggingface.co/litert-community/MediaPipe-ImageSegmenter-Selfie-Multiclass)

## Depth Anything V2 Small

The Away avatar uses the Depth Anything V2 Small network by Lihe Yang et al.,
licensed under Apache License 2.0. It is converted to Core ML with unchanged
weights, a fixed 770 × 770 input, and the input normalization inside the model.

- [Depth Anything V2 source](https://github.com/DepthAnything/Depth-Anything-V2)

## MediaPipe canonical face model

`Native/LGOneFrameFace.h` contains the points of the MediaPipe canonical face
model, Copyright The MediaPipe Authors, licensed under Apache License 2.0.

- [MediaPipe source](https://github.com/google-ai-edge/mediapipe)

The Apache License 2.0 text for both networks and the face model is the one preserved in
[OpenCV-LICENSE.txt](LICENSES/OpenCV-LICENSE.txt), which ships with the application.

## Apple frameworks

The application uses macOS frameworks including AppKit, SwiftUI, AVFoundation,
Core ML, Metal, Core Media I/O, IOSurface, WidgetKit, and App Intents. These
frameworks are supplied by Apple and are not relicensed by this repository.

## Redistribution

Keep the applicable third-party license texts and copyright notices with
redistributed source and binaries. Review the dependency inventory again when
changing the native build or preparing a release; this document does not
grant rights beyond the listed components' own terms.
