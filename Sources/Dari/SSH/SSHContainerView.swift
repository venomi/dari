import AppKit

/// The terminal with the remote file panel beside it. The panel takes a share of
/// the tab's width (15% to start) and keeps that share as the window resizes;
/// dragging the divider sets a new share for this tab.
final class SSHContainerView: NSSplitView, NSSplitViewDelegate {
    static let panelVisibleKey = "sshFilesPanelVisible"
    static var panelVisible: Bool {
        UserDefaults.standard.object(forKey: panelVisibleKey) as? Bool ?? true
    }

    static let defaultPanelShare: CGFloat = 0.15
    static let minPanelWidth: CGFloat = 150
    static let minTerminalWidth: CGFloat = 300

    private let terminal: NSView
    private let panel: NSView
    private(set) var panelShare = SSHContainerView.defaultPanelShare
    private var defaultsObserver: NSObjectProtocol?

    init(terminal: NSView, panel: NSView) {
        self.terminal = terminal
        self.panel = panel
        super.init(frame: CGRect(x: 0, y: 0, width: 1100, height: 500))
        isVertical = true
        dividerStyle = .thin
        delegate = self
        addArrangedSubview(terminal)
        addArrangedSubview(panel)
        panel.isHidden = !Self.panelVisible
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.applyVisibility() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    func showPanel() {
        UserDefaults.standard.set(true, forKey: Self.panelVisibleKey)
        applyVisibility()
    }

    private func applyVisibility() {
        let visible = Self.panelVisible
        guard panel.isHidden == visible else { return }
        panel.isHidden = !visible
        adjustSubviews()
        placedForWidth = 0
        needsLayout = true
        placeDivider()
    }

    /// The panel's width for the current share, kept within the minimum sizes.
    func panelWidth(forTotal total: CGFloat) -> CGFloat {
        let wanted = (total * panelShare).rounded()
        let most = total - dividerThickness - Self.minTerminalWidth
        return max(Self.minPanelWidth, min(wanted, most))
    }

    private func placeDivider() {
        guard !panel.isHidden, bounds.width > 0 else { return }
        let width = panelWidth(forTotal: bounds.width)
        setPosition(bounds.width - width - dividerThickness, ofDividerAt: 0)
    }

    private var placedForWidth: CGFloat = 0

    /// Window resizes keep the share, rather than giving all the change to one
    /// side. Arranged subviews are laid out by Auto Layout, so this happens here.
    override func layout() {
        if bounds.width != placedForWidth, bounds.width > 0 {
            placedForWidth = bounds.width
            placeDivider()
        }
        super.layout()
    }

    /// NSSplitView tracks a divider drag inside mouseDown; where it ends is the
    /// new share. (Its resize notifications also fire for its own layout.)
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard !panel.isHidden, bounds.width > 0 else { return }
        panelShare = panel.frame.width / bounds.width
        placedForWidth = bounds.width
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        max(proposed, Self.minTerminalWidth)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        min(proposed, splitView.bounds.width - Self.minPanelWidth - splitView.dividerThickness)
    }
}
