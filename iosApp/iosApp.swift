/*
 * Metrolist Project (C) 2026
 * Licensed under GPL-3.0 | See git history for contributors
 */

import AVFoundation
import BackgroundTasks
import Combine
import Foundation
import MediaPlayer
import Sentry
import Shared
import SwiftUI
import UIKit
import WidgetKit

@main
struct MetrolistApp: App {
    @UIApplicationDelegateAdaptor(AutomaticBackupAppDelegate.self) private var appDelegate

    init() {
        IosCrashRecovery.shared.install()
        NSSetUncaughtExceptionHandler { exception in
            IosCrashRecovery.shared.recordNative(message: "\(exception.name.rawValue): \(exception.reason ?? "")\n\(exception.callStackSymbols.joined(separator: "\n"))")
        }
        IosCastNetwork.shared.register(provider: IosCastNetworkHost())
        configureAppAudioSession()
        IosNowPlayingAnimatedArtworkBridge.shared.register(provider: IosNowPlayingAnimatedArtworkHost())
        IosDisplayRegions.shared.register(provider: IosDisplayRegionHost())
        IosCompactNumbers.shared.register(provider: IosCompactNumberHost())
        IosWidgets.shared.register(reloader: WidgetTimelineReloader())
        if #available(iOS 17.0, *) {
            PlaybackControlIntent.handler = { IosNowPlayingWidget.shared.handle(command: $0) }
            IosWidgets.shared.previewProvider = WidgetPreviewHost()
            PlayPlaylistIntent.handler = { IosPlaylistWidget.shared.play(type: $0, id: $1, title: $2) }
        }
        if UserDefaults.standard.object(forKey: "iosOnboardingComplete") == nil {
            let existingDatabase = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("metrolist/metrolist.db")
            let isUpgrade = existingDatabase.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            UserDefaults.standard.set(isUpgrade, forKey: "iosOnboardingComplete")
        }
        if !IosCrashRecovery.shared.hasPendingReport {
            MetrolistPlatform.shared.initialize()
        }
        if UserDefaults.standard.bool(forKey: "sentryEnabled") {
            startSentryReporting()
        }
    }

    var body: some Scene {
        WindowGroup {
            AppHostView()
        }
    }

    private func configureAppAudioSession() {
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playback, mode: .default)
        } catch {
            IosApplicationLogBridgeKt.logIosApplicationError(
                tag: "AudioSession",
                message: "Audio session configuration error: \(error.localizedDescription)"
            )
        }
    }
}

private final class AutomaticBackupAppDelegate: NSObject, UIApplicationDelegate {
    private static let taskIdentifier = "com.metrolist.automatic-backup"
    private let settingsChanged = Notification.Name("com.metrolist.automaticBackupSettingsChanged")
    private var sentryConsentObserver: SentryConsentObserver?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil,
    ) -> Bool {
        sentryConsentObserver = SentryConsentObserver()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { [weak self] task in
            guard let task = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self?.run(task)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(schedule), name: settingsChanged, object: nil)
        schedule()
        return true
    }

    @objc private func schedule() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        guard !IosCrashRecovery.shared.hasPendingReport,
              IosAutomaticBackupBridgeKt.iosAutomaticBackupEnabled() else { return }

        let interval = TimeInterval(IosAutomaticBackupBridgeKt.iosAutomaticBackupIntervalMillis()) / 1000
        let lastSuccess = TimeInterval(IosAutomaticBackupBridgeKt.iosAutomaticBackupLastSuccessEpochMillis()) / 1000
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = IosAutomaticBackupBridgeKt.iosAutomaticBackupNeedsCleanup()
            ? Date(timeIntervalSinceNow: 5 * 60)
            : Date(timeIntervalSince1970: lastSuccess + interval)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    private func run(_ task: BGProcessingTask) {
        guard !IosCrashRecovery.shared.hasPendingReport else {
            task.setTaskCompleted(success: false)
            return
        }
        let completionLock = NSLock()
        var didComplete = false
        let complete: (Bool) -> Void = { [weak self] succeeded in
            completionLock.lock()
            let shouldComplete = !didComplete
            didComplete = true
            completionLock.unlock()
            guard shouldComplete else { return }
            task.setTaskCompleted(success: succeeded)
            self?.schedule()
        }
        task.expirationHandler = {
            IosAutomaticBackupBridgeKt.cancelIosAutomaticBackup()
            complete(false)
        }
        IosAutomaticBackupBridgeKt.createIosAutomaticBackup { succeeded in
            complete(succeeded.boolValue)
        }
    }
}

private final class WidgetTimelineReloader: NSObject, IosWidgetTimelineReloader {
    func reloadTimelines() {
        WidgetCenter.shared.reloadAllTimelines()
    }
}

private final class SentryConsentObserver: NSObject, @unchecked Sendable {
    private static let key = "sentryEnabled"
    private let lock = NSLock()
    private var enabled: Bool

    override init() {
        enabled = UserDefaults.standard.bool(forKey: Self.key)
        super.init()
        UserDefaults.standard.addObserver(self, forKeyPath: Self.key, options: [.new], context: nil)
    }

    deinit {
        UserDefaults.standard.removeObserver(self, forKeyPath: Self.key)
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == Self.key else { return }
        DispatchQueue.main.async { [weak self] in
            self?.sync()
        }
    }

    func sync() {
        let consent = UserDefaults.standard.bool(forKey: Self.key)
        lock.lock()
        let changed = consent != enabled
        if changed { enabled = consent }
        lock.unlock()
        guard changed else { return }
        if consent {
            startSentryReporting()
        } else {
            SentrySDK.close()
        }
    }
}

private struct AppHostView: View {
    @State private var statusBarHidden = false
    @State private var playerExpanded = false
    @Namespace private var artworkTransition
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            ComposeView()
                .ignoresSafeArea()
                .statusBarHidden(statusBarHidden)
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("com.metrolist.statusBarVisibilityChanged"))) { notification in
                    statusBarHidden = (notification.object as? NSNumber)?.boolValue ?? false
                }
                .onOpenURL { url in
                    // The recognizer widget opens this link because recording needs the app in the foreground.
                    // Links from anywhere else only open the app.
                    if url.scheme == "metrolist", url.host == "recognize" {
                        guard IosWidgets.shared.isRecognizeLink(url: url.absoluteString) else { return }
                        IosRecognitionWidget.shared.showListening()
                        Task {
                            let message = await IosRecognitionManager.shared.recognize()
                            IosRecognitionWidget.shared.showResult(message: message)
                        }
                        return
                    }
                    MainViewControllerKt.handleOpenUrl(url: url.absoluteString)
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    guard let url = activity.webpageURL else { return }
                    MainViewControllerKt.handleOpenUrl(url: url.absoluteString)
                }

            GeometryReader { geometry in
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let snapshot = IosNativeMiniPlayerBridge.shared.snapshot()
                    if snapshot.isNativePresented, snapshot.hasSong,
                       (snapshot.isMiniPlayerVisible || playerExpanded) {
                        if playerExpanded {
                            NativeNowPlayingView(snapshot: snapshot, artworkTransition: artworkTransition, onCollapse: {
                                playerExpanded = false
                            }, onUseCompose: {
                                playerExpanded = false
                                IosNativeMiniPlayerBridge.shared.setNativePresented(presented: false)
                            })
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else if snapshot.boundsWidth > 1, snapshot.boundsHeight > 1 {
                            NativeMiniPlayerView(snapshot: snapshot, artworkTransition: artworkTransition) {
                                playerExpanded = true
                            } onUseCompose: {
                                IosNativeMiniPlayerBridge.shared.setNativePresented(presented: false)
                            }
                            .frame(width: CGFloat(snapshot.boundsWidth), height: CGFloat(snapshot.boundsHeight))
                            .position(
                                x: CGFloat(snapshot.boundsX + snapshot.boundsWidth / 2),
                                y: CGFloat(snapshot.boundsY + snapshot.boundsHeight / 2)
                            )
                            .transition(.opacity)
                        }
                    }
                }
            }
            .ignoresSafeArea()
            .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.88), value: playerExpanded)
        }
    }
}

private struct NativeMiniPlayerView: View {
    let snapshot: IosNativeMiniPlayerSnapshot
    let artworkTransition: Namespace.ID
    let onExpand: () -> Void
    let onUseCompose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            NativeArtwork(url: snapshot.artworkUrl, size: 48)
                .matchedGeometryEffect(id: "native-player-artwork", in: artworkTransition)
            Button(action: onExpand) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(snapshot.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(snapshot.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing, \(snapshot.title), \(snapshot.artist)")
            Button(action: onUseCompose) {
                Image(systemName: "rectangle.stack")
                    .font(.caption.weight(.semibold))
                    .frame(width: 36, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Use Compose player")
            Button { IosNativeMiniPlayerBridge.shared.togglePlayback() } label: {
                Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(snapshot.isPlaying ? "Pause" : "Play")
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .secondarySystemBackground).opacity(0.96))
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.9), value: snapshot.songId)
    }
}

private struct NativeNowPlayingView: View {
    let snapshot: IosNativeMiniPlayerSnapshot
    let artworkTransition: Namespace.ID
    let onCollapse: () -> Void
    let onUseCompose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dismissOffset: CGFloat = 0
    @State private var seekPosition: Double = 0
    @State private var scrubbingSongID: String?

    private var duration: Double { Double(max(snapshot.durationMs, 1)) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geometry in
                if let url = snapshot.artworkUrl.flatMap({ URL(string: $0) }) {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill().blur(radius: 36)
                    } placeholder: {
                        Color.black
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                }
            }
            LinearGradient(
                colors: [Color.black.opacity(0.3), Color.black.opacity(0.72), Color.black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Button(action: onCollapse) {
                        Image(systemName: "chevron.down").font(.headline).frame(width: 44, height: 36)
                    }
                    .accessibilityLabel("Collapse player")
                    Spacer()
                    Text("NOW PLAYING").font(.caption2.weight(.bold)).tracking(1.5).foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Button(action: onUseCompose) {
                        Image(systemName: "rectangle.stack").font(.caption.weight(.semibold)).frame(width: 44, height: 36)
                    }
                    .accessibilityLabel("Use Compose player")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                Capsule()
                    .fill(.white.opacity(0.45))
                    .frame(width: 34, height: 4)
                    .frame(height: 18)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 8).onChanged { value in
                        dismissOffset = max(0, value.translation.height)
                    }.onEnded { value in
                        if value.translation.height > 120 {
                            dismissOffset = 0
                            onCollapse()
                        } else {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88)) {
                                dismissOffset = 0
                            }
                        }
                    })
                    .accessibilityHidden(true)
                Spacer(minLength: 16)
                NativeArtwork(url: snapshot.artworkUrl, size: 0)
                    .frame(maxWidth: 440)
                    .aspectRatio(1, contentMode: .fit)
                    .matchedGeometryEffect(id: "native-player-artwork", in: artworkTransition)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.horizontal, 30)
                    .accessibilityLabel("Artwork for \(snapshot.title)")
                Spacer(minLength: 20)
                VStack(alignment: .leading, spacing: 6) {
                    Text(snapshot.title).font(.title2.weight(.bold)).lineLimit(2)
                    Text(snapshot.artist).font(.body).foregroundStyle(.white.opacity(0.72)).lineLimit(1)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28)
                Slider(value: Binding(
                    get: { scrubbingSongID == snapshot.songId ? seekPosition : Double(snapshot.positionMs) },
                    set: { seekPosition = $0 }
                ), in: 0...duration, onEditingChanged: { editing in
                    if editing {
                        scrubbingSongID = snapshot.songId
                        seekPosition = Double(snapshot.positionMs)
                    } else {
                        let songID = scrubbingSongID
                        let target = Int64(seekPosition)
                        scrubbingSongID = nil
                        if let songID, songID == snapshot.songId {
                            IosNativeMiniPlayerBridge.shared.commitSeek(songId: songID, positionMs: target)
                        }
                    }
                })
                .tint(.white)
                .padding(.horizontal, 24)
                .accessibilityLabel("Playback position")
                .accessibilityValue("\(Int(snapshot.positionMs / 1000)) of \(Int(snapshot.durationMs / 1000)) seconds")
                HStack {
                    Text(Self.time(snapshot.positionMs)); Spacer(); Text(Self.time(snapshot.durationMs))
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.64)).padding(.horizontal, 30)
                HStack(spacing: 34) {
                    Button { IosNativeMiniPlayerBridge.shared.skipPrevious() } label: {
                        Image(systemName: "backward.end.fill").font(.title2).frame(width: 48, height: 56)
                    }.disabled(!snapshot.canSkipPrevious).accessibilityLabel("Previous track")
                    Button { IosNativeMiniPlayerBridge.shared.togglePlayback() } label: {
                        Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 25, weight: .bold)).frame(width: 68, height: 68)
                            .background(.white.opacity(0.16), in: Circle())
                    }.accessibilityLabel(snapshot.isPlaying ? "Pause" : "Play")
                    Button { IosNativeMiniPlayerBridge.shared.skipNext() } label: {
                        Image(systemName: "forward.end.fill").font(.title2).frame(width: 48, height: 56)
                    }.disabled(!snapshot.canSkipNext).accessibilityLabel("Next track")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .padding(.top, 12)
                Spacer(minLength: 24)
            }
            .padding(.top, 54)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .offset(y: dismissOffset)
        .contentShape(Rectangle())
        .onChange(of: snapshot.songId) { _ in scrubbingSongID = nil }
    }

    private static func time(_ milliseconds: Int64) -> String {
        let seconds = max(0, milliseconds / 1000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct NativeArtwork: View {
    let url: String?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: url.flatMap({ URL(string: $0) })) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.quaternary)
                .overlay(Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary))
        }
        .frame(width: size == 0 ? nil : size, height: size == 0 ? nil : size)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: size < 80 ? 12 : 20, style: .continuous))
        .accessibilityHidden(size < 80)
    }
}

private func startSentryReporting() {
    guard IosSentryKt.iosCrashReportingAvailable() else { return }
    IosSentryKt.applyOfflineModeToIosCrashReports()
    SentrySDK.start { options in
        options.dsn = IosSentryKt.iosSentryDsn()
        options.debug = false
        options.environment = "production"
        options.sendDefaultPii = false
        options.tracesSampleRate = 0.0
        options.failedRequestTargets = [
            try? NSRegularExpression(
                pattern: #"^https://(?:(?:[a-z0-9-]+\.)*metrolist\.cc|metroserverx\.meowery\.eu)(?::443)?(?:[/?#]|$)"#,
                options: .caseInsensitive
            )
        ].compactMap { $0 }
        options.failedRequestStatusCodes = [HttpStatusCodeRange(min: 500, max: 599)]
        options.attachScreenshot = false
        options.attachViewHierarchy = false
        options.releaseName = IosSentryKt.iosSentryRelease()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineModeURLProtocol.self] + (configuration.protocolClasses ?? [])
        options.urlSession = URLSession(configuration: configuration)
        options.beforeBreadcrumb = { breadcrumb in
            redactBreadcrumb(breadcrumb)
            return breadcrumb
        }
        options.beforeSend = { event in
            if event.exceptions?.contains(where: { $0.type == "HTTPClientError" }) == true,
               let status = event.context?["response"]?["status_code"] as? NSNumber,
               LyricsResponseKt.isExpectedLyricsServiceFailure(url: event.request?.url, statusCode: status.int32Value) {
                return nil
            }
            event.user = nil
            if let request = event.request {
                request.url = request.url.map(redactDiagnostic)
                request.queryString = nil
                request.fragment = nil
                request.cookies = nil
                request.headers = nil
            }
            event.message = event.message.map { SentryMessage(formatted: redactDiagnostic($0.formatted)) }
            event.extra = event.extra?.mapValues(redactDiagnosticValue)
            event.exceptions?.forEach { $0.value = $0.value.map(redactDiagnostic) }
            event.threads?.forEach { $0.name = $0.name.map(redactDiagnostic) }
            event.breadcrumbs?.forEach(redactBreadcrumb)
            return event
        }
    }
}

/// Refuses crash report uploads while offline mode blocks the internet. Sentry keeps a report that got no response and retries it later.
private final class OfflineModeURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        IosSentryKt.iosCrashReportsBlockedByOfflineMode()
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}

private func redactDiagnostic(_ text: String) -> String {
    DiagnosticRedactionKt.redactDiagnosticText(text: text)
}

private func redactBreadcrumb(_ breadcrumb: Breadcrumb) {
    breadcrumb.message = breadcrumb.message.map(redactDiagnostic)
    breadcrumb.data = breadcrumb.data?
        .filter { $0.key != "http.query" && $0.key != "http.fragment" }
        .mapValues(redactDiagnosticValue)
}

private func redactDiagnosticValue(_ value: Any) -> Any {
    (value as? String).map(redactDiagnostic) ?? value
}

struct ComposeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        MainViewControllerKt.MainViewController()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

/// Reads the iPhone Duo fold and bar placement for the shared layout, which is built against an older iOS SDK.
private final class IosDisplayRegionHost: NSObject, IosDisplayRegionProvider {
    func activeFoldFrames(view: UIView) -> [IosDisplayRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return MainActor.assumeIsolated {
            view.reservedRegions(kind: .division).map { region in
                IosDisplayRect(
                    x: Double(region.frame.minX),
                    y: Double(region.frame.minY),
                    width: Double(region.frame.width),
                    height: Double(region.frame.height)
                )
            }
        }
    }

    func usesVerticalBars(view: UIView) -> Bool {
        guard #available(iOS 27.1, *) else { return false }
        return MainActor.assumeIsolated { view.traitCollection.verticalBarEdge != .unspecified }
    }
}

private final class IosCompactNumberHost: NSObject, IosCompactNumberProvider {
    func format(value: Int64, localeIdentifier: String) -> String {
        value.formatted(
            .number
                .notation(.compactName)
                .precision(.significantDigits(1...3))
                .locale(Locale(identifier: localeIdentifier))
        )
    }
}

private final class IosNowPlayingAnimatedArtworkHost: NSObject, IosNowPlayingAnimatedArtworkProvider {
    var isSupported: Bool {
        if #available(iOS 26.0, *) {
            return !MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.isEmpty
        }
        return false
    }

    func createEntries(spec: IosNowPlayingAnimatedArtworkSpec, squareFallbackImage: UIImage?) -> [String: Any] {
        guard #available(iOS 26.0, *) else { return [:] }
        let supportedKeys = Set(MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys)
        var entries: [String: Any] = [:]
        if supportedKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork),
           let artworkId = spec.squareArtworkId,
           let videoUrl = spec.squareVideoUrl {
            entries[MPNowPlayingInfoProperty1x1AnimatedArtwork] = makeAnimatedArtwork(
                artworkId: artworkId,
                videoUrl: videoUrl,
                previewImageUrl: spec.squarePreviewImageUrl,
                preloadedPreview: spec.squarePreviewImage,
                squareFallback: squareFallbackImage,
                targetAspectRatio: 1.0
            )
        }
        if supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork),
           let artworkId = spec.tallArtworkId,
           let videoUrl = spec.tallVideoUrl {
            entries[MPNowPlayingInfoProperty3x4AnimatedArtwork] = makeAnimatedArtwork(
                artworkId: artworkId,
                videoUrl: videoUrl,
                previewImageUrl: spec.tallPreviewImageUrl,
                preloadedPreview: spec.tallPreviewImage,
                squareFallback: nil,
                targetAspectRatio: 3.0 / 4.0
            )
        }
        return entries
    }

    @available(iOS 26.0, *)
    private func makeAnimatedArtwork(
        artworkId: String,
        videoUrl: String,
        previewImageUrl: String?,
        preloadedPreview: UIImage?,
        squareFallback: UIImage?,
        targetAspectRatio: CGFloat
    ) -> MPMediaItemAnimatedArtwork {
        let readyPreview = preloadedPreview.flatMap { Self.normalizedPreviewImage($0, targetAspectRatio: targetAspectRatio) }
        let readyFallback = squareFallback.flatMap { Self.normalizedPreviewImage($0, targetAspectRatio: targetAspectRatio) }
        return MPMediaItemAnimatedArtwork(
            artworkID: artworkId,
            previewImageRequestHandler: { requestedSize, completion in
                let finish = OnceCompletion(completion)
                if let readyPreview {
                    finish.call(readyPreview)
                    return
                }
                if let previewImageUrl {
                    let (width, height) = Self.targetPreviewDimensions(requestedSize: requestedSize, targetAspectRatio: targetAspectRatio)
                    IosNowPlayingAnimatedArtworkKt.fetchIosAnimatedArtworkPreviewImage(
                        url: previewImageUrl,
                        targetWidth: Int32(width),
                        targetHeight: Int32(height)
                    ) { image in
                        if let valid = image.flatMap({ Self.normalizedPreviewImage($0, targetAspectRatio: targetAspectRatio) }) {
                            finish.call(valid)
                        } else if let readyFallback {
                            finish.call(readyFallback)
                        } else {
                            Self.extractVideoPreviewFrame(
                                artworkId: artworkId,
                                videoUrl: videoUrl,
                                targetAspectRatio: targetAspectRatio,
                                finish: finish
                            )
                        }
                    }
                    return
                }
                if let readyFallback {
                    finish.call(readyFallback)
                    return
                }
                Self.extractVideoPreviewFrame(
                    artworkId: artworkId,
                    videoUrl: videoUrl,
                    targetAspectRatio: targetAspectRatio,
                    finish: finish
                )
            },
            videoAssetFileURLRequestHandler: { _, completion in
                let finish = OnceCompletion(completion)
                IosNowPlayingAnimatedArtworkKt.fetchIosAnimatedArtworkVideoFilePath(
                    artworkId: artworkId,
                    sourceUrl: videoUrl
                ) { path in
                    guard let path, !path.isEmpty else {
                        finish.call(nil)
                        return
                    }
                    let fileURL = URL(fileURLWithPath: path)
                    Task {
                        let valid = await Self.matchesVideoAspectRatio(fileURL: fileURL, targetAspectRatio: targetAspectRatio)
                        finish.call(valid ? fileURL : nil)
                    }
                }
            }
        )
    }

    private static func targetPreviewDimensions(requestedSize: CGSize, targetAspectRatio: CGFloat) -> (Int, Int) {
        let defaultWidth = 768
        let defaultHeight = targetAspectRatio < 1.0 ? 1024 : 768
        guard requestedSize.width > 0, requestedSize.height > 0 else {
            return (defaultWidth, defaultHeight)
        }
        let maxSide = min(max(Int(requestedSize.width.rounded()), Int(requestedSize.height.rounded())), 1024)
        if targetAspectRatio < 1.0 {
            let height = max(maxSide, 256)
            let width = max(Int((CGFloat(height) * targetAspectRatio).rounded()), 192)
            return (width, height)
        }
        let side = max(maxSide, 256)
        return (side, side)
    }

    private static func normalizedPreviewImage(_ image: UIImage, targetAspectRatio: CGFloat) -> UIImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let ratio = size.width / size.height
        if abs(ratio - targetAspectRatio) <= 0.06 {
            return image
        }
        guard abs(targetAspectRatio - 1.0) < 0.01 else { return nil }
        let side = min(size.width, size.height)
        let origin = CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(at: origin)
        }
    }

    @available(iOS 26.0, *)
    private static func extractVideoPreviewFrame(
        artworkId: String,
        videoUrl: String,
        targetAspectRatio: CGFloat,
        finish: OnceCompletion<UIImage?>
    ) {
        IosNowPlayingAnimatedArtworkKt.fetchIosAnimatedArtworkVideoFilePath(
            artworkId: artworkId,
            sourceUrl: videoUrl
        ) { path in
            guard let path, !path.isEmpty else {
                finish.call(nil)
                return
            }
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            Task {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                do {
                    let result = try await generator.image(at: .zero)
                    let image = UIImage(cgImage: result.image)
                    finish.call(Self.normalizedPreviewImage(image, targetAspectRatio: targetAspectRatio))
                } catch {
                    finish.call(nil)
                }
            }
        }
    }

    @available(iOS 26.0, *)
    private static func matchesVideoAspectRatio(fileURL: URL, targetAspectRatio: CGFloat) async -> Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
        let asset = AVURLAsset(url: fileURL)
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else { return false }
            let naturalSize = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let oriented = naturalSize.applying(transform)
            let width = abs(oriented.width)
            let height = abs(oriented.height)
            guard width > 0, height > 0 else { return false }
            return abs((width / height) - targetAspectRatio) <= 0.06
        } catch {
            return false
        }
    }
}

private final class OnceCompletion<Value> {
    private let lock = NSLock()
    private var completion: ((Value) -> Void)?

    init(_ completion: @escaping (Value) -> Void) {
        self.completion = completion
    }

    func call(_ value: Value) {
        lock.lock()
        let handler = completion
        completion = nil
        lock.unlock()
        handler?(value)
    }
}
