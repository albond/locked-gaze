import Foundation
import CoreMediaIO

// Exit at once on SIGTERM. When macOS replaces this extension, the new version starts within
// milliseconds; while this process is still exiting launchd refuses it, and no camera runs
// until a restart.
CMIOExtensionProvider.ignoreSIGTERM()
signal(SIGTERM) { _ in _exit(0) }

let provider = try CameraProvider(queue: DispatchQueue(label: "local.lockedgaze.camera", qos: .userInteractive))
CMIOExtensionProvider.startService(provider: provider.provider)
CFRunLoopRun()
