import AppKit
import QuartzCore

enum OperationMascotAnimation: String, CaseIterable {
    case idle
    case indexing
    case searching
    case searchRefining
    case optimizing
    case updating
    case fileChanged
    case success
    case error

    var resourceName: String {
        switch self {
        case .idle: "NibOperationIdleStrip"
        case .indexing: "NibOperationIndexingStrip"
        case .searching: "NibOperationSearchingStrip"
        case .searchRefining: "NibOperationSearchRefiningStrip"
        case .optimizing: "NibOperationOptimizingStrip"
        case .updating: "NibOperationFileChangedStrip"
        case .fileChanged: "NibOperationFileChangedStrip"
        case .success: "NibOperationSuccessStrip"
        case .error: "NibOperationErrorStrip"
        }
    }

    var frameCount: Int {
        switch self {
        case .idle: 8
        case .indexing: 16
        case .searching: 16
        case .searchRefining: 16
        case .optimizing: 16
        case .updating: 6
        case .fileChanged: 6
        case .success: 8
        case .error: 6
        }
    }

    var framesPerSecond: Double {
        switch self {
        case .idle: 4
        case .indexing: 5
        case .searching: 8
        case .searchRefining: 8
        case .optimizing: 5
        case .updating: 6
        case .fileChanged: 6
        case .success: 6
        case .error: 5
        }
    }

    var loops: Bool {
        switch self {
        case .idle, .indexing, .searching, .searchRefining, .optimizing, .updating:
            true
        case .fileChanged, .success, .error:
            false
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .idle: "Idle"
        case .indexing: "Indexing files"
        case .searching: "Searching files"
        case .searchRefining: "Refining search results"
        case .optimizing: "Optimizing files"
        case .updating: "Updating changed paths"
        case .fileChanged: "File changed"
        case .success: "Operation completed"
        case .error: "Operation needs attention"
        }
    }

    var playbackPriority: Int {
        switch self {
        case .idle:
            0
        case .searching, .searchRefining, .updating, .fileChanged, .success, .error:
            1
        case .indexing, .optimizing:
            2
        }
    }
}

enum OperationMascotIdleClip: String, CaseIterable {
    case mainLoop
    case blink
    case antennaWiggle
    case fileFinderSpark
    case victoryBounce

    var resourceName: String {
        switch self {
        case .mainLoop: "NibIdleMainLoopStrip"
        case .blink: "NibIdleBlinkFidgetStrip"
        case .antennaWiggle: "NibIdleAntennaFidgetStrip"
        case .fileFinderSpark: "NibIdleFileFinderSparkStrip"
        case .victoryBounce: "NibIdleVictoryBounceStrip"
        }
    }

    var frameCount: Int {
        switch self {
        case .mainLoop, .blink, .antennaWiggle: 8
        case .fileFinderSpark, .victoryBounce: 10
        }
    }

    var framesPerSecond: Double {
        switch self {
        case .mainLoop: 1.5
        case .blink: 4
        case .antennaWiggle: 3
        case .fileFinderSpark: 5
        case .victoryBounce: 5
        }
    }

    var loops: Bool {
        self == .mainLoop
    }

    var isFidget: Bool {
        switch self {
        case .blink, .antennaWiggle: true
        case .mainLoop, .fileFinderSpark, .victoryBounce: false
        }
    }

    var isFlourish: Bool {
        switch self {
        case .fileFinderSpark, .victoryBounce: true
        case .mainLoop, .blink, .antennaWiggle: false
        }
    }

    var idleSelectionWeight: Int {
        switch self {
        case .mainLoop: 84
        case .blink, .antennaWiggle: 6
        case .fileFinderSpark, .victoryBounce: 2
        }
    }

}

enum OperationMascotStandaloneClip: String, CaseIterable {
    case introWelcome
    case flydown

    var resourceName: String {
        switch self {
        case .introWelcome: "NibIntroWelcomeStrip"
        case .flydown: "NibFlydownStrip"
        }
    }

    var frameCount: Int {
        switch self {
        case .introWelcome: 32
        case .flydown: 10
        }
    }

    var framesPerSecond: Double {
        switch self {
        case .introWelcome: 4
        case .flydown: 14
        }
    }

    var loops: Bool {
        switch self {
        case .introWelcome: true
        case .flydown: false
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .introWelcome: "Nib says hello"
        case .flydown: "Nib flies into place"
        }
    }
}

struct OperationMascotAnimationController {
    enum Frame: Equatable {
        case animation(OperationMascotAnimation, index: Int)
        case idleClip(OperationMascotIdleClip, index: Int)
    }

    enum AdvanceResult: Equatable {
        case advanced
        case changedIdleClip
        case completedOneShot
    }

    static let idleSelectionTable: [(clip: OperationMascotIdleClip, weight: Int)] = OperationMascotIdleClip.allCases
        .map { clip in (clip, clip.idleSelectionWeight) }

    private let idleClipSelector: () -> OperationMascotIdleClip

    private(set) var persistentAnimation: OperationMascotAnimation = .idle
    private(set) var activeAnimation: OperationMascotAnimation = .idle
    private(set) var activeIdleClip: OperationMascotIdleClip = .mainLoop
    private(set) var lastIdleFidget: OperationMascotIdleClip?
    private(set) var lastIdleFlourish: OperationMascotIdleClip?
    private var frameIndex = 0

    init(idleClipSelector: @escaping () -> OperationMascotIdleClip = OperationMascotAnimationController.weightedIdleClip) {
        self.idleClipSelector = idleClipSelector
    }

    var currentFrame: Frame {
        if activeAnimation == .idle {
            return .idleClip(activeIdleClip, index: frameIndex)
        }

        return .animation(activeAnimation, index: frameIndex)
    }

    var currentFramesPerSecond: Double {
        activeAnimation == .idle ? activeIdleClip.framesPerSecond : activeAnimation.framesPerSecond
    }

    var currentPlaybackFrameCount: Int {
        activeAnimation == .idle ? activeIdleClip.frameCount : activeAnimation.frameCount
    }

    var isIdleMainLoop: Bool {
        activeAnimation == .idle && activeIdleClip == .mainLoop
    }

    var canBeginIdleFidget: Bool {
        isIdleMainLoop
    }

    var canBeginIdleFlourish: Bool {
        isIdleMainLoop
    }

    mutating func setPersistentAnimation(_ animation: OperationMascotAnimation) -> Bool {
        persistentAnimation = animation

        guard activeAnimation != animation else {
            return false
        }

        if animation.playbackPriority > activeAnimation.playbackPriority || activeAnimation.loops {
            start(animation)
            return true
        }

        return false
    }

    @discardableResult
    mutating func playTransient(_ animation: OperationMascotAnimation) -> Bool {
        guard animation.playbackPriority >= activeAnimation.playbackPriority else {
            return false
        }

        start(animation)
        return true
    }

    mutating func start(_ animation: OperationMascotAnimation) {
        activeAnimation = animation
        activeIdleClip = .mainLoop
        frameIndex = 0
    }

    mutating func beginIdleFidget(_ clip: OperationMascotIdleClip? = nil) {
        guard canBeginIdleFidget else { return }

        let selectedClip: OperationMascotIdleClip
        if let clip, clip.isFidget {
            selectedClip = clip
        } else {
            selectedClip = nextIdleFidget()
        }

        activeIdleClip = selectedClip
        lastIdleFidget = selectedClip
        frameIndex = 0
    }

    mutating func beginIdleFlourish(_ clip: OperationMascotIdleClip? = nil) {
        guard canBeginIdleFlourish else { return }

        let selectedClip: OperationMascotIdleClip
        if let clip, clip.isFlourish {
            selectedClip = clip
        } else {
            selectedClip = nextIdleFlourish()
        }

        activeIdleClip = selectedClip
        lastIdleFlourish = selectedClip
        frameIndex = 0
    }

    mutating func advanceFrame() -> AdvanceResult {
        frameIndex += 1

        if frameIndex < currentPlaybackFrameCount {
            return .advanced
        }

        if activeAnimation == .idle {
            if activeIdleClip.loops {
                frameIndex = 0
                selectNextIdleClip()
                return .changedIdleClip
            }

            activeIdleClip = .mainLoop
            frameIndex = 0
            return .changedIdleClip
        }

        if activeAnimation.loops {
            frameIndex = 0
            return .advanced
        }

        return .completedOneShot
    }

    static func weightedIdleClip() -> OperationMascotIdleClip {
        let totalWeight = idleSelectionTable.reduce(0) { $0 + max(0, $1.weight) }
        guard totalWeight > 0 else { return .mainLoop }

        var roll = Int.random(in: 1...totalWeight)
        for entry in idleSelectionTable {
            roll -= max(0, entry.weight)
            if roll <= 0 {
                return entry.clip
            }
        }

        return .mainLoop
    }

    private mutating func selectNextIdleClip() {
        let selectedClip = idleClipSelector()
        activeIdleClip = selectedClip

        if selectedClip.isFidget {
            lastIdleFidget = selectedClip
        }
        if selectedClip.isFlourish {
            lastIdleFlourish = selectedClip
        }
    }

    private func nextIdleFidget() -> OperationMascotIdleClip {
        let fidgets = OperationMascotIdleClip.allCases.filter(\.isFidget)
        let eligibleFidgets = fidgets.filter { $0 != lastIdleFidget }
        return (eligibleFidgets.isEmpty ? fidgets : eligibleFidgets).randomElement() ?? .blink
    }

    private func nextIdleFlourish() -> OperationMascotIdleClip {
        let flourishes = OperationMascotIdleClip.allCases.filter(\.isFlourish)
        let eligibleFlourishes = flourishes.filter { $0 != lastIdleFlourish }
        return (eligibleFlourishes.isEmpty ? flourishes : eligibleFlourishes).randomElement() ?? .fileFinderSpark
    }
}

@MainActor
final class MascotSpriteSheet {
    static let shared = MascotSpriteSheet()

    private let resourceDirectoryURL: URL?
    private var loadedStripsByResourceName: [String: [NSImage]] = [:]
    private var attemptedResourceNames: Set<String> = []

    convenience init() {
        self.init(resourceDirectoryURL: Bundle.main.resourceURL)
    }

    init(resourceDirectoryURL: URL? = nil) {
        self.resourceDirectoryURL = resourceDirectoryURL
    }

    func frame(for animation: OperationMascotAnimation, index: Int) -> NSImage? {
        guard let animationFrames = stripFrames(resourceName: animation.resourceName, frameCount: animation.frameCount),
              !animationFrames.isEmpty else {
            return nil
        }

        let wrappedIndex = ((index % animationFrames.count) + animationFrames.count) % animationFrames.count
        return animationFrames[wrappedIndex]
    }

    func loadedFrameCount(for animation: OperationMascotAnimation) -> Int {
        stripFrames(resourceName: animation.resourceName, frameCount: animation.frameCount)?.count ?? 0
    }

    func frame(for idleClip: OperationMascotIdleClip, index: Int) -> NSImage? {
        guard let frames = stripFrames(resourceName: idleClip.resourceName, frameCount: idleClip.frameCount),
              !frames.isEmpty else { return nil }

        let wrappedIndex = ((index % frames.count) + frames.count) % frames.count
        return frames[wrappedIndex]
    }

    func loadedFrameCount(for idleClip: OperationMascotIdleClip) -> Int {
        stripFrames(resourceName: idleClip.resourceName, frameCount: idleClip.frameCount)?.count ?? 0
    }

    func frame(for standaloneClip: OperationMascotStandaloneClip, index: Int) -> NSImage? {
        guard let frames = stripFrames(resourceName: standaloneClip.resourceName, frameCount: standaloneClip.frameCount),
              !frames.isEmpty else { return nil }

        let wrappedIndex = ((index % frames.count) + frames.count) % frames.count
        return frames[wrappedIndex]
    }

    func loadedFrameCount(for standaloneClip: OperationMascotStandaloneClip) -> Int {
        stripFrames(resourceName: standaloneClip.resourceName, frameCount: standaloneClip.frameCount)?.count ?? 0
    }

    private func stripFrames(resourceName: String, frameCount: Int) -> [NSImage]? {
        if let cached = loadedStripsByResourceName[resourceName] {
            return cached
        }
        guard attemptedResourceNames.insert(resourceName).inserted, let directoryURL = resourceDirectoryURL else {
            return nil
        }

        let url = directoryURL
            .appendingPathComponent(resourceName, isDirectory: false)
            .appendingPathExtension("png")
        guard let stripFrames = Self.sliceStripFrames(from: url, frameCount: frameCount) else {
            return nil
        }
        loadedStripsByResourceName[resourceName] = stripFrames
        return stripFrames
    }

    private static func sliceStripFrames(from url: URL, frameCount: Int) -> [NSImage]? {
        guard let image = NSImage(contentsOf: url) else {
            return nil
        }

        return sliceStripFrames(from: image, frameCount: frameCount)
    }

    private static func sliceStripFrames(from image: NSImage, frameCount: Int) -> [NSImage]? {
        var proposedRect = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return nil
        }

        var frames: [NSImage] = []
        frames.reserveCapacity(frameCount)

        for column in 0..<frameCount {
            let x0 = floor(Double(column) * Double(cgImage.width) / Double(frameCount))
            let x1 = column == frameCount - 1
                ? Double(cgImage.width)
                : floor(Double(column + 1) * Double(cgImage.width) / Double(frameCount))
            let rect = CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: Double(cgImage.height))

            guard let frameImage = cgImage.cropping(to: rect) else {
                continue
            }

            let image = NSImage(cgImage: frameImage, size: NSSize(width: rect.width, height: rect.height))
            image.isTemplate = false
            frames.append(image)
        }

        return frames.count == frameCount ? frames : nil
    }
}

@MainActor
final class StandaloneMascotCoordinator {
    private let imageView: NSImageView
    private let spriteSheet: MascotSpriteSheet
    private let clip: OperationMascotStandaloneClip
    private let displaySize: CGFloat
    private var frameIndex = 0
    private var isActive = false
    private var playbackSuspended = false
    private nonisolated(unsafe) var frameTimer: Timer?
    private nonisolated(unsafe) var accessibilityObserver: NSObjectProtocol?
    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    init(
        imageView: NSImageView,
        spriteSheet: MascotSpriteSheet = .shared,
        clip: OperationMascotStandaloneClip,
        displaySize: CGFloat
    ) {
        self.imageView = imageView
        self.spriteSheet = spriteSheet
        self.clip = clip
        self.displaySize = displaySize
        configureImageView()
        renderCurrentFrame()
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.accessibilityDisplayOptionsDidChange()
            }
        }
    }

    deinit {
        frameTimer?.invalidate()
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }

        isActive = active
        if active, !playbackSuspended {
            start()
        } else {
            stop()
        }
    }

    func setPlaybackSuspended(_ suspended: Bool) {
        guard playbackSuspended != suspended else { return }

        playbackSuspended = suspended
        if suspended {
            stop()
        } else if isActive {
            configureTimer()
        }
    }

    func restart() {
        frameIndex = 0
        renderCurrentFrame()
        if isActive, !playbackSuspended {
            configureTimer()
        }
    }

    private func configureImageView() {
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.wantsLayer = true
        imageView.layer?.masksToBounds = false
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityLabel(clip.accessibilityLabel)

        let widthConstraint = imageView.widthAnchor.constraint(equalToConstant: displaySize)
        let heightConstraint = imageView.heightAnchor.constraint(
            equalToConstant: OperationMascotCoordinator.displayHeight(for: displaySize)
        )
        NSLayoutConstraint.activate([widthConstraint, heightConstraint])
    }

    private func start() {
        frameIndex = 0
        renderCurrentFrame()
        guard !playbackSuspended else { return }
        configureTimer()
    }

    private func stop() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    private func configureTimer() {
        frameTimer?.invalidate()
        frameTimer = nil

        guard !reduceMotion, !playbackSuspended, clip.frameCount > 1 else { return }

        let frameInterval = 1 / clip.framesPerSecond
        let timer = Timer(timeInterval: frameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.advanceFrame()
            }
        }
        timer.tolerance = min(0.04, frameInterval * 0.2)
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func accessibilityDisplayOptionsDidChange() {
        renderCurrentFrame()
        if isActive, !playbackSuspended {
            configureTimer()
        } else {
            stop()
        }
    }

    private func advanceFrame() {
        let nextIndex = frameIndex + 1
        if nextIndex >= clip.frameCount {
            if clip.loops {
                frameIndex = 0
            } else {
                frameIndex = max(0, clip.frameCount - 1)
                stop()
                return
            }
        } else {
            frameIndex = nextIndex
        }
        renderCurrentFrame()
    }

    private func renderCurrentFrame() {
        if !reduceMotion, !playbackSuspended, imageView.image != nil {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = min(0.08, 0.4 / clip.framesPerSecond)
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            imageView.layer?.add(transition, forKey: "standaloneMascotFrameBlend")
        }

        let frame = reduceMotion ? 0 : frameIndex
        imageView.image = spriteSheet.frame(for: clip, index: frame)
    }
}

@MainActor
final class OperationMascotCoordinator {
    static let statusDisplaySize: CGFloat = 40
    static let footerSlotHeight: CGFloat = 28
    static let heroDisplaySize: CGFloat = 86
    static let expandedDisplaySize: CGFloat = statusDisplaySize * 4
    nonisolated static let spriteFrameAspectRatio: CGFloat = 96.0 / 160.0

    private let imageView: NSImageView
    private let spriteSheet: MascotSpriteSheet
    private let displaySize: CGFloat
    private var widthConstraint: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?
    private var animationController = OperationMascotAnimationController()
    private var scaleTransitionActive = false
    private var playbackSuspended = false
    private nonisolated(unsafe) var frameTimer: Timer?
    private nonisolated(unsafe) var accessibilityObserver: NSObjectProtocol?
    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    nonisolated static func displayHeight(for displayWidth: CGFloat) -> CGFloat {
        displayWidth * spriteFrameAspectRatio
    }

    init(
        imageView: NSImageView,
        spriteSheet: MascotSpriteSheet = .shared,
        displaySize: CGFloat = OperationMascotCoordinator.statusDisplaySize
    ) {
        self.imageView = imageView
        self.spriteSheet = spriteSheet
        self.displaySize = displaySize
        configureImageView()
        start(.idle)
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.accessibilityDisplayOptionsDidChange()
            }
        }
    }

    deinit {
        frameTimer?.invalidate()
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    func setPersistentAnimation(_ animation: OperationMascotAnimation) {
        if animationController.setPersistentAnimation(animation) {
            didStartPlayback()
        }
    }

    func playTransient(_ animation: OperationMascotAnimation) {
        if animationController.playTransient(animation) {
            didStartPlayback()
        }
    }

    func setDisplaySize(_ size: CGFloat, animated: Bool = false) {
        let height = Self.displayHeight(for: size)
        if animated {
            widthConstraint?.animator().constant = size
            heightConstraint?.animator().constant = height
        } else {
            widthConstraint?.constant = size
            heightConstraint?.constant = height
        }
    }

    func setScaleTransitionActive(_ active: Bool) {
        guard scaleTransitionActive != active else { return }

        scaleTransitionActive = active
        if active {
            frameTimer?.invalidate()
            frameTimer = nil
            clearMotionAccent()
        } else {
            configureMotionAccent()
            configureTimers()
        }
    }

    func setPlaybackSuspended(_ suspended: Bool) {
        guard playbackSuspended != suspended else { return }

        playbackSuspended = suspended
        if suspended {
            frameTimer?.invalidate()
            frameTimer = nil
            clearMotionAccent()
        } else {
            configureMotionAccent()
            renderCurrentFrame()
            configureTimers()
        }
    }

    private func configureImageView() {
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.wantsLayer = true
        imageView.layer?.masksToBounds = false
        imageView.setAccessibilityRole(.image)

        let widthConstraint = imageView.widthAnchor.constraint(equalToConstant: displaySize)
        let heightConstraint = imageView.heightAnchor.constraint(equalToConstant: Self.displayHeight(for: displaySize))
        self.widthConstraint = widthConstraint
        self.heightConstraint = heightConstraint
        NSLayoutConstraint.activate([widthConstraint, heightConstraint])
    }

    private func start(_ animation: OperationMascotAnimation) {
        animationController.start(animation)
        didStartPlayback()
    }

    private func didStartPlayback() {
        imageView.setAccessibilityLabel(animationController.activeAnimation.accessibilityLabel)
        configureMotionAccent()
        renderCurrentFrame()
        configureTimers()
    }

    private func configureTimers() {
        frameTimer?.invalidate()
        frameTimer = nil

        guard !scaleTransitionActive, !playbackSuspended else { return }

        if reduceMotion {
            if !animationController.activeAnimation.loops {
                let holdDuration = max(
                    0.4,
                    Double(animationController.currentPlaybackFrameCount)
                        / max(1, animationController.currentFramesPerSecond)
                )
                let timer = Timer(timeInterval: holdDuration, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.start(self.animationController.persistentAnimation)
                    }
                }
                timer.tolerance = min(0.1, holdDuration * 0.2)
                RunLoop.main.add(timer, forMode: .common)
                frameTimer = timer
            }
            return
        }

        configureFrameTimer()
    }

    private func accessibilityDisplayOptionsDidChange() {
        configureMotionAccent()
        renderCurrentFrame()
        configureTimers()
    }

    private func configureFrameTimer() {
        frameTimer?.invalidate()
        frameTimer = nil

        guard !reduceMotion, !playbackSuspended, animationController.currentPlaybackFrameCount > 1 else { return }

        let frameInterval = 1 / animationController.currentFramesPerSecond
        let timer = Timer(
            timeInterval: frameInterval,
            repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.advanceFrame()
            }
        }
        timer.tolerance = min(0.03, frameInterval * 0.2)
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func advanceFrame() {
        let result = animationController.advanceFrame()
        if result == .completedOneShot {
            start(animationController.persistentAnimation)
            return
        }

        renderCurrentFrame()

        if result == .changedIdleClip {
            configureFrameTimer()
        }
    }

    private func renderCurrentFrame() {
        if !reduceMotion, !scaleTransitionActive, !playbackSuspended, imageView.image != nil {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = min(0.08, 0.4 / animationController.currentFramesPerSecond)
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            imageView.layer?.add(transition, forKey: "mascotFrameBlend")
        }

        switch animationController.currentFrame {
        case let .animation(animation, index):
            imageView.image = spriteSheet.frame(for: animation, index: index)
        case let .idleClip(clip, index):
            imageView.image = spriteSheet.frame(for: clip, index: index)
        }
    }

    private func configureMotionAccent() {
        guard let layer = imageView.layer else { return }
        layer.removeAnimation(forKey: "mascotAccentSettle")
        layer.removeAnimation(forKey: "mascotFloat")
        layer.removeAnimation(forKey: "mascotTilt")

        guard !reduceMotion, !scaleTransitionActive, !playbackSuspended else { return }

        let amplitude: CGFloat
        let duration: CFTimeInterval
        let tilt: CGFloat
        switch animationController.activeAnimation {
        case .idle:
            amplitude = 0.6
            duration = 2.8
            tilt = 0.004
        case .indexing, .searching, .searchRefining, .optimizing:
            amplitude = 2.4
            duration = 1.15
            tilt = 0.025
        case .updating, .fileChanged, .success:
            amplitude = 2.0
            duration = 0.75
            tilt = 0.02
        case .error:
            amplitude = 1.2
            duration = 0.55
            tilt = 0.018
        }

        let float = CABasicAnimation(keyPath: "transform.translation.y")
        float.fromValue = amplitude
        float.toValue = -amplitude
        float.duration = duration
        float.autoreverses = true
        float.repeatCount = .infinity
        float.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(float, forKey: "mascotFloat")

        let rotate = CABasicAnimation(keyPath: "transform.rotation.z")
        rotate.fromValue = -tilt
        rotate.toValue = tilt
        rotate.duration = duration * 1.4
        rotate.autoreverses = true
        rotate.repeatCount = .infinity
        rotate.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(rotate, forKey: "mascotTilt")
    }

    private func clearMotionAccent() {
        guard let layer = imageView.layer else { return }

        let currentTransform = layer.presentation()?.transform ?? layer.transform
        layer.removeAnimation(forKey: "mascotFloat")
        layer.removeAnimation(forKey: "mascotTilt")
        layer.removeAnimation(forKey: "mascotAccentSettle")
        layer.transform = CATransform3DIdentity

        guard !reduceMotion else { return }

        let settle = CABasicAnimation(keyPath: "transform")
        settle.fromValue = NSValue(caTransform3D: currentTransform)
        settle.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        settle.duration = 0.08
        settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(settle, forKey: "mascotAccentSettle")
    }
}
