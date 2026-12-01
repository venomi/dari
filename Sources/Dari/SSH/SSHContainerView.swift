import AppKit

/// The terminal with the remote file panel beside it. The panel takes a share of
/// the tab's width (15% until the divider is dragged) and keeps it as the window
/// resizes and as tabs are switched. A dragged share is saved for every SSH tab.
final class SSHContainerView: NSSplitView, NSSplitViewDelegate {
    static let panelVisibleKey = "sshFilesPanelVisible"
    static var panelVisible: Bool {
        UserDefaults.standard.object(forKey: panelVisibleKey) as? Bool ?? true
    }

    static let panelShareKey = "sshFilesPanelShare"
    static let defaultPanelShare: CGFloat = 0.15
    static let shareRange: ClosedRange<CGFloat> = 0.05...0.8

    /// The saved share, or 15%.
    static var savedPanelShare: CGFloat {
        let value = CGFloat(UserDefaults.standard.double(forKey: panelShareKey))
        return value > 0 ? min(max(value, shareRange.lowerBound), shareRange.upperBound) : defaultPanelShare
    }
    static let minPanelWidth: CGFloat = 150
    static let minTerminalWidth: CGFloat = 300

    private let terminal: NSView
    private let panel: NSView
    private(set) var panelShare = SSHContainerView.savedPanelShare
    private var dragging = false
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
        ) { [weak self] _ in self?.defaultsChanged() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    func showPanel() {
        UserDefaults.standard.set(true, forKey: Self.panelVisibleKey)
        applyVisibility()
    }

    /// Another tab's drag, or the menu's show/hide.
    private func defaultsChanged() {
        let saved = Self.savedPanelShare
        if abs(saved - panelShare) > 0.0005 {
            panelShare = saved
            needsLayout = true
        }
        applyVisibility()
    }

    private func applyVisibility() {
        let visible = Self.panelVisible
        guard panel.isHidden == visible else { return }
        panel.isHidden = !visible
        adjustSubviews()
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

    /// Puts the divider back wherever the share says it belongs. Window resizes
    /// would otherwise go to one side, and a tab that is switched away shrinks to
    /// nothing, which leaves NSSplitView splitting it 50:50 when it comes back.
    /// Arranged subviews are laid out by Auto Layout, so this happens here.
    override func layout() {
        if !dragging, !panel.isHidden, bounds.width > 0,
           abs(panel.frame.width - panelWidth(forTotal: bounds.width)) > 1 {
            placeDivider()
        }
        super.layout()
    }

    /// NSSplitView tracks a divider drag inside mouseDown; where it ends is the
    /// new share. (Its resize notifications also fire for its own layout.)
    override func mouseDown(with event: NSEvent) {
        dragging = true
        super.mouseDown(with: event)
        dragging = false
        guard !panel.isHidden, bounds.width > 0 else { return }
        let share = panel.frame.width / bounds.width
        guard abs(share - panelShare) > 0.0005 else { return }
        panelShare = min(max(share, Self.shareRange.lowerBound), Self.shareRange.upperBound)
        UserDefaults.standard.set(Double(panelShare), forKey: Self.panelShareKey)
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        max(proposed, Self.minTerminalWidth)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        min(proposed, splitView.bounds.width - Self.minPanelWidth - splitView.dividerThickness)
    }
}
