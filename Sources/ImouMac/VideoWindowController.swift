import AppKit
import Combine

/// Shows the current layout (one camera, or the two- or four-camera grid) outside the popover: full screen, or as a
/// small floating picture-in-picture window. Only one is open at a time, and the popover pauses its own players
/// meanwhile, so each camera keeps a single connection.
@MainActor
final class VideoWindowController: NSViewController, NSWindowDelegate {
    private static var window: NSWindow?

    static func toggle(_ mode: PreviewModel.VideoWindow, model: PreviewModel) {
        let exiting = model.videoWindow == mode
        window?.close()
        if exiting { return }
        let controller = VideoWindowController(model: model)
        let window: NSWindow
        switch mode {
        case .fullScreen:
            window = VideoWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
            window.collectionBehavior = [.fullScreenPrimary]
            window.setFrame(NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 720), display: false)
        case .pictureInPicture:
            let panel = VideoPanel(contentRect: .zero,
                                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
            panel.contentViewController = controller
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.isMovableByWindowBackground = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.updateLayout(model.layout)
            window = panel
        }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.delegate = controller
        self.window = window
        model.setVisible(true, view: controller.visibilityId)
        model.videoWindow = mode
        if mode == .fullScreen {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.toggleFullScreen(nil)
        } else {
            window.orderFrontRegardless()
        }
    }

    private final class VideoWindow: NSWindow {
        override func cancelOperation(_ sender: Any?) {
            if styleMask.contains(.fullScreen) { toggleFullScreen(nil) } else { close() }
        }
    }

    private final class VideoPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { close() }

        // Two cameras share one row. Keep the user's width and position when the layout changes.
        func updateLayout(_ layout: Int) {
            let ratio = NSSize(width: layout == 2 ? 32 : 16, height: 9)
            guard aspectRatio != ratio else { return }
            var rect = frame
            if aspectRatio == .zero {
                let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
                rect.size.width = layout == 2 ? 640 : 400
                rect.origin = NSPoint(x: visible.maxX - rect.width - 20, y: visible.minY + 20)
            }
            aspectRatio = ratio
            rect.size.height = (rect.width * ratio.height / ratio.width).rounded()
            setFrame(rect, display: isVisible)
        }
    }

    private let model: PreviewModel
    private let visibilityId = UUID()
    private var observation: AnyCancellable?
    private let grid = NSStackView()
    private var tiles: [String: Tile] = [:]
    private var tileOrder: [String] = []

    init(model: PreviewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        grid.orientation = .vertical
        grid.distribution = .fillEqually
        grid.spacing = 4
        root.addFilling(grid)
        view = root
        observation = model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.render() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        render()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        view.window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        observation = nil
        tiles.values.forEach { $0.close() }
        model.setVisible(false, view: visibilityId)
        model.videoWindow = nil
        Self.window = nil
    }

    /// The cameras on screen, with the stream and status each one shows.
    private var entries: [(camera: ImouCamera, stream: DirectStream?, status: String)] {
        if model.layout == 1 {
            return model.selected.map { [($0, model.stream, model.status)] } ?? []
        }
        return model.gridCameras.map { ($0, model.gridStreams[$0.id], model.gridStatus[$0.id] ?? "") }
    }

    private func render() {
        guard let window = view.window else { return }
        guard model.signedIn else { window.close(); return }
        let entries = entries
        let ids = entries.map(\.camera.id)
        if ids != tileOrder {
            (window as? VideoPanel)?.updateLayout(model.layout)
            tiles.values.forEach { $0.close() }
            tiles.removeAll()
            grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
            tileOrder = ids
            // Side by side on a wide screen: two cameras share one row, four make a 2 x 2 grid.
            let columns = ids.count > 1 ? 2 : 1
            var row: NSStackView?
            for (index, entry) in entries.enumerated() {
                if index % columns == 0 {
                    let next = NSStackView()
                    next.distribution = .fillEqually
                    next.spacing = 4
                    grid.addArrangedSubview(next)
                    row = next
                }
                let tile = Tile(name: entry.camera.name)
                tiles[entry.camera.id] = tile
                row?.addArrangedSubview(tile)
            }
            if let row, row.arrangedSubviews.count < columns { row.addArrangedSubview(NSView()) }
        }
        for entry in entries {
            let cameraId = entry.camera.id
            tiles[cameraId]?.update(stream: entry.stream, status: entry.status,
                                    onStatus: { [weak self] in self?.model.playbackStatus($0, for: cameraId) },
                                    onFailure: { [weak self] in self?.model.playbackFailed(for: cameraId) })
        }
    }

    private final class Tile: NSView {
        private var player: DirectPlayerView?
        private let name: NSTextField
        private let status = NSTextField(labelWithString: "")

        init(name title: String) {
            name = NSTextField(labelWithString: title)
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            name.font = .systemFont(ofSize: 13, weight: .semibold)
            name.textColor = .white
            name.lineBreakMode = .byTruncatingTail
            name.shadow = { let s = NSShadow(); s.shadowBlurRadius = 3; s.shadowColor = .black; return s }()
            status.font = .systemFont(ofSize: 13)
            status.textColor = NSColor.white.withAlphaComponent(0.75)
            status.alignment = .center
            for view in [status, name] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            NSLayoutConstraint.activate([
                status.centerXAnchor.constraint(equalTo: centerXAnchor),
                status.centerYAnchor.constraint(equalTo: centerYAnchor),
                status.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
                name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
                name.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
                name.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        // The embedded web view consumes drags. Let the panel move from anywhere on the picture.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard window is VideoPanel else { return super.hitTest(point) }
            return frame.contains(point) ? self : nil
        }

        func update(stream: DirectStream?, status text: String, onStatus: @escaping (String) -> Void,
                    onFailure: @escaping () -> Void) {
            if let stream {
                if let player { player.update(stream) } else {
                    let player = DirectPlayerView(stream: stream, onStatus: onStatus, onFailure: onFailure)
                    addFilling(player, below: status)
                    self.player = player
                }
            } else { close() }
            status.stringValue = player != nil && text == "Live" ? "" : text
        }

        func close() {
            player?.close()
            player = nil
        }
    }
}
