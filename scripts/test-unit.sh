#!/bin/bash
# Unit tests of the application logic: no camera, no models, no network.
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/unit
mkdir -p "$out"
# suite NAME [compiler options and sources]: builds Tests/NAME/main.swift with them and runs it.
suite() {
    local name="$1"; shift
    echo "== $name =="
    xcrun swiftc -swift-version 5 -Onone -target arm64-apple-macos14.0 "$@" "Tests/$name/main.swift" -o "$out/$name"
    "$out/$name"
}
core=Sources/Core
suite FrameWorkerTests $core/LatestFrameWorker.swift
suite ReplyOnceTests $core/ReplyOnce.swift
suite GazeMicroMotionTests $core/GazeMicroMotion.swift
suite PolicyTests $core/GazeError.swift $core/CameraSelection.swift Sources/Shared/FrameMailbox.swift
suite PermissionTests -parse-as-library $core/PermissionGate.swift
suite LifecycleTests -parse-as-library $core/GazeError.swift $core/CameraLifecycle.swift
suite GazeModeTests -parse-as-library $core/GazeError.swift $core/CameraLifecycle.swift $core/GazeMode.swift $core/GazeModeController.swift
suite StartupRetryTests -parse-as-library $core/GazeError.swift $core/StartupRetry.swift Sources/Shared/CameraContract.swift
suite ControlStateTests $core/GazeMode.swift Sources/ControlSupport/ControlStateStore.swift
suite CameraReturnTests -parse-as-library $core/CameraReturn.swift
suite ConnectionGlitchTests $core/PixelCopy.swift $core/ConnectionGlitch.swift
suite PreviewFeedTests $core/PixelCopy.swift $core/PreviewFeed.swift
suite SourceCameraMenuTests $core/GazeError.swift $core/CameraSelection.swift Sources/App/SourceCameraMenu.swift
suite ModePanelTests $core/GazeError.swift $core/GazeMode.swift $core/CameraSelection.swift Sources/Shared/CameraContract.swift Sources/App/ModePanel.swift
echo 'All unit tests passed.'
