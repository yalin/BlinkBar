import SwiftUI

/// The content of the popover.
struct ViewerView: View {
    static let size = CGSize(width: 400, height: 225)

    let model: AppModel
    let openSettings: () -> Void

    var body: some View {
        ZStack {
            Color.black
            VideoView(controller: model.video)
                .opacity(model.screen == .live ? 1 : 0)
            if model.screen != .live {
                thumbnail
                overlay
            }
        }
        .overlay(alignment: .topTrailing) { badge }  // Blink's own logo is at the top left.
        .overlay(alignment: .bottomLeading) { cameraName }
        .animation(.easeInOut(duration: 0.3), value: model.screen)
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(.rect(cornerRadius: 10))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    /// The last photo: dimmed or labelled, so nobody takes it for live video.
    @ViewBuilder private var thumbnail: some View {
        if let image = model.thumbnail, model.screen != .signedOut {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .opacity(model.screen == .ready ? 0.8 : 0.35)
        }
    }

    @ViewBuilder private var overlay: some View {
        switch model.screen {
        case .closed, .live:
            EmptyView()
        case .ready:
            Button(action: model.play) {
                Label("Watch Live", systemImage: "play.fill")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.65), in: .capsule)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        case .connecting:
            VStack(spacing: 10) {
                ProgressView()
                Text("Connecting…").font(.callout)
            }
        case .signedOut:
            message("Sign in to see your cameras.", button: "Sign In…", action: openSettings)
        case .paused:
            message("Paused to save the camera's battery.", button: "Continue", action: model.play)
        case .failed(let text):
            message(text, button: "Retry", action: model.play)
        }
    }

    @ViewBuilder private var badge: some View {
        if model.screen == .live, model.isReceiving {
            badge("LIVE", color: .red)
        } else if model.screen == .ready, model.thumbnail != nil {
            badge("LAST PHOTO", color: .black.opacity(0.65))
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color, in: .rect(cornerRadius: 4))
            .padding(10)
    }

    @ViewBuilder private var cameraName: some View {
        if let camera = model.selectedCamera, model.screen != .signedOut {
            Text(camera.name)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.5), in: .rect(cornerRadius: 4))
                .padding(10)
        }
    }

    private func message(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 12) {
            Text(text)
                .font(.callout)
                .multilineTextAlignment(.center)
            Button(button, action: action)
        }
        .padding(24)
    }
}
