import AVFoundation
import BlinkBarCore
import SwiftUI

/// Feeds the display layer. Frames are shown as soon as they arrive.
@MainActor
final class VideoLayerController {
    let layer = AVSampleBufferDisplayLayer()
    private var factory = SampleBufferFactory()
    private var needsKeyframe = true

    init() {
        layer.videoGravity = .resizeAspect
    }

    func enqueue(_ unit: AccessUnit) {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            needsKeyframe = true
        }
        // If the display cannot keep up, drop frames until the next keyframe.
        if !renderer.isReadyForMoreMediaData { needsKeyframe = true }
        guard unit.isKeyframe || !needsKeyframe, let sample = factory.sampleBuffer(for: unit) else {
            return
        }
        if needsKeyframe { renderer.flush() }
        needsKeyframe = false
        sample.sampleAttachments[0][.displayImmediately] = true
        renderer.enqueue(sample)
    }

    func clear() {
        needsKeyframe = true
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
    }
}

struct VideoView: NSViewRepresentable {
    let controller: VideoLayerController

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = controller.layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
