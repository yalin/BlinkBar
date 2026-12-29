import AppKit
import BlinkBarCore
import Observation

/// Connects the user interface with the account and the live view engine.
@MainActor
@Observable
final class AppModel {
    enum Screen: Equatable {
        case closed
        case signedOut
        /// Shows the last photo and waits for the button.
        case ready
        case connecting
        case live
        case paused
        case failed(String)
    }

    enum SignInStep: Equatable {
        case credentials
        case code
        case done
    }

    static let autoStopChoices = [1, 2, 3, 5]

    private(set) var screen = Screen.closed
    private(set) var signInStep = SignInStep.credentials
    private(set) var isBusy = false
    /// Sign-in and camera list problems, shown in Settings.
    private(set) var accountMessage: String?
    private(set) var cameras: [Camera] = []
    private(set) var thumbnail: NSImage?
    /// False while video is expected but no pictures arrive.
    private(set) var isReceiving = false

    var autoStopMinutes: Int {
        didSet { UserDefaults.standard.set(autoStopMinutes, forKey: "autoStopMinutes") }
    }

    /// When set, opening the popover shows the last photo until the user
    /// presses the button. The camera stays asleep until then.
    var waitsForButton: Bool {
        didSet { UserDefaults.standard.set(waitsForButton, forKey: "waitsForButton") }
    }

    private(set) var selectedID: Camera.ID? {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(selectedID), forKey: "selectedCamera")
        }
    }

    var selectedCamera: Camera? {
        cameras.first { $0.id == selectedID }
    }

    let video = VideoLayerController()

    private let auth: BlinkAuth
    private let api: BlinkAPI
    private let engine: LiveViewEngine
    private var isOpen = false
    /// Counts play and stop requests, so that only the latest one takes effect.
    private var request = 0
    private var transition: Task<Void, Never>?
    private var autoStop: Task<Void, Never>?
    private var lastFrame = ContinuousClock.now

    init() {
        auth = BlinkAuth(store: KeychainStore(service: "Blink Bar"))
        api = BlinkAPI(auth: auth)
        engine = LiveViewEngine(api: api)
        let defaults = UserDefaults.standard
        let minutes = defaults.integer(forKey: "autoStopMinutes")
        autoStopMinutes = Self.autoStopChoices.contains(minutes) ? minutes : 2
        waitsForButton = defaults.bool(forKey: "waitsForButton")
        selectedID = defaults.data(forKey: "selectedCamera")
            .flatMap { try? JSONDecoder().decode(Camera.ID.self, from: $0) }
        Task { await self.followEngine() }
    }

    // MARK: - Popover

    func open() {
        guard !isOpen else { return }
        isOpen = true
        present()
    }

    func close() {
        isOpen = false
        screen = .closed
        stopStream()
    }

    private func present() {
        if waitsForButton { showPhoto() } else { play() }
    }

    /// Shows the newest photo Blink has. This does not wake the camera.
    private func showPhoto() {
        request += 1
        let current = request
        screen = .ready
        showCachedThumbnail()
        Task {
            do {
                guard try await auth.isSignedIn() else { throw BlinkError.notSignedIn }
                try await fetchCameras()
                guard let camera = selectedCamera else {
                    if current == request { screen = .failed("No camera found.") }
                    return
                }
                loadThumbnail(of: camera)
            } catch {
                // Live view reports its own problems once it is started.
                if current == request { show(error) }
            }
        }
    }

    /// Starts live view: on opening, or with Watch Live, Retry and Continue.
    func play() {
        guard isOpen else { return }
        request += 1
        let current = request
        autoStop?.cancel()
        isReceiving = false
        screen = .connecting
        showCachedThumbnail()
        let previous = transition
        transition = Task {
            await previous?.value
            guard current == request else { return }
            await engine.stop()  // One session at a time, also when switching.
            do {
                guard try await auth.isSignedIn() else {
                    signInStep = .credentials
                    if current == request { screen = .signedOut }
                    return
                }
                if selectedCamera == nil { try await fetchCameras() }
            } catch {
                if current == request { show(error) }
                return
            }
            guard current == request else { return }
            guard let camera = selectedCamera else {
                screen = .failed("No camera found.")
                return
            }
            loadThumbnail(of: camera)
            await engine.start(camera)
        }
    }

    private func stopStream() {
        request += 1
        autoStop?.cancel()
        isReceiving = false
        let previous = transition
        transition = Task {
            // The engine first: it interrupts whatever is still starting.
            await engine.stop()
            await previous?.value
            await engine.stop()
            video.clear()
        }
    }

    /// Ends the stream and returns once Blink knows about it.
    func shutDown() async {
        close()
        await transition?.value
    }

    private func followEngine() async {
        for await event in engine.events {
            switch event {
            case .video(let unit):
                lastFrame = .now
                video.enqueue(unit)
            case .state(.requesting):
                isReceiving = false
                video.clear()
            case .state(.live) where screen == .connecting:
                screen = .live
                isReceiving = true
                startAutoStop()
            case .state(.failed(let error)) where isOpen && screen != .paused:
                autoStop?.cancel()
                show(error)
            case .state(.stopping):
                isReceiving = false
            default:
                break
            }
        }
    }

    /// Protects the camera battery, and notices when pictures stop arriving.
    private func startAutoStop() {
        autoStop?.cancel()
        let end = ContinuousClock.now + .seconds(autoStopMinutes * 60)
        autoStop = Task {
            while ContinuousClock.now < end {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
                isReceiving = lastFrame.duration(to: .now) < .seconds(2)
            }
            stopStream()
            screen = .paused
        }
    }

    private func show(_ error: any Error) {
        if error as? BlinkError == .sessionExpired || error as? BlinkError == .notSignedIn {
            signInStep = .credentials
            screen = .signedOut
        } else {
            screen = .failed(error.localizedDescription)
        }
    }

    // MARK: - Cameras

    /// Loads the list at launch, when Settings opens and on request. Never polls.
    func refreshCameras() {
        guard !isBusy else { return }
        Task {
            do {
                guard try await auth.isSignedIn() else {
                    signInStep = .credentials
                    return
                }
                signInStep = .done
                isBusy = true
                defer { isBusy = false }
                try await fetchCameras()
                accountMessage = nil
            } catch {
                if error as? BlinkError == .sessionExpired { signInStep = .credentials }
                accountMessage = error.localizedDescription
            }
        }
    }

    func select(_ id: Camera.ID) {
        guard id != selectedID else { return }
        selectedID = id
        thumbnail = nil
        guard isOpen else { return }
        if screen == .live || screen == .connecting { play() } else { present() }
    }

    private func fetchCameras() async throws {
        cameras = try await api.cameras()
        signInStep = .done
        if selectedCamera == nil {
            selectedID = (cameras.first(where: \.isOnline) ?? cameras.first)?.id
        }
    }

    // MARK: - Thumbnails

    /// The path changes with every new photo, so it tells whether one is current.
    private var thumbnails: [Camera.ID: (path: String?, image: NSImage)] = [:]

    private func showCachedThumbnail() {
        thumbnail = selectedID.flatMap { thumbnails[$0]?.image }
    }

    private func loadThumbnail(of camera: Camera) {
        guard thumbnails[camera.id].map({ $0.path != camera.thumbnailPath }) ?? true else { return }
        Task {
            guard let data = try? await api.thumbnail(of: camera), let image = NSImage(data: data)
            else { return }
            thumbnails[camera.id] = (camera.thumbnailPath, image)
            showCachedThumbnail()
        }
    }

    // MARK: - Account

    func signIn(email: String, password: String) {
        perform {
            let result = try await self.auth.signIn(email: email, password: password)
            if result == .needsCode {
                self.signInStep = .code
            } else {
                try await self.finishSignIn()
            }
        }
    }

    func submit(code: String) {
        perform {
            try await self.auth.submit(code: code)
            try await self.finishSignIn()
        }
    }

    func cancelSignIn() {
        accountMessage = nil
        signInStep = .credentials
    }

    func signOut() {
        perform {
            if self.isOpen { self.close() }
            await self.transition?.value
            try await self.auth.signOut()
            self.cameras = []
            self.thumbnails = [:]
            self.thumbnail = nil
            self.selectedID = nil
            self.signInStep = .credentials
        }
    }

    private func finishSignIn() async throws {
        signInStep = .done
        try await fetchCameras()
        if isOpen { present() }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        accountMessage = nil
        Task {
            defer { isBusy = false }
            do {
                try await action()
            } catch {
                accountMessage = error.localizedDescription
            }
        }
    }
}
