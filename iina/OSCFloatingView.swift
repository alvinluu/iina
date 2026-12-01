//
//  OSCFloatingView.swift
//  iina
//
//  Created by Hechen Li on 2026-06-09.
//  Copyright © 2026 lhc. All rights reserved.
//

fileprivate extension LayoutValue {
  static let oscPaddingTop = LayoutValue(14, 10)
  static let oscPaddingBottom = LayoutValue(8, 5)
}


class OSCFloatingView: TranslucentView {
  private let width: CGFloat = 460
  weak var mainWindow: MainWindowController!
  private let prefObserver = Preference.Observer()

  /// Confirmed directly at the user's own request: holds just the toolbar buttons (PIP,
  /// trash-after-finish, etc.), on its own row above oscTopView, instead of sharing oscTopView's
  /// row with the volume/playback controls.
  var oscToolbarRowView: NSStackView!
  var oscTopView: NSStackView!
  var oscBottomView: TimeLabelOverflowedStackView!

  private var xConstraint: NSLayoutConstraint!
  private var yConstraint: NSLayoutConstraint!
  private var boundaryConstraints: [NSLayoutConstraint] = []

  var mousePosRelatedToView: CGPoint?

  var isDragging: Bool = false

  private var isAlignFeedbackSent = false

  /// True while the translucent control panel hosts this view instead of the main window.
  private(set) var isEmbedded = false
  /// Called instead of the usual OSC dragging while embedded, so the panel can move the window.
  var onEmbeddedMouseDown: ((NSEvent) -> Void)?
  private var embeddedConstraints: [NSLayoutConstraint] = []

  init(mainWindow: MainWindowController) {
    self.mainWindow = mainWindow

    let container = NSView()
    container.translatesAutoresizingMaskIntoConstraints = false

    let cornerRadius: CGFloat = if #available(macOS 26.0, *) { 12 } else { 6 }
    super.init(liquidGlassCornerRadius: cornerRadius, vevCornerRadius: cornerRadius, padding: (0, 0))

    self.oscToolbarRowView = NSStackView()
    oscToolbarRowView.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(oscToolbarRowView)
    oscToolbarRowView.padding(.top(.oscPaddingTop), .horizontal(12))

    self.oscTopView = NSStackView()
    oscTopView.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(oscTopView)
    oscTopView.padding(.horizontal(12))
      .spacing(.top(8), to: oscToolbarRowView)

    self.oscBottomView = TimeLabelOverflowedStackView()
    oscBottomView.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(oscBottomView)
    oscBottomView.padding(.bottom(.oscPaddingBottom), .horizontal(8))
      .spacing(.top(8), to: oscTopView)

    let widthConstraint = widthAnchor.constraint(equalToConstant: width)
    widthConstraint.priority = .init(300)
    widthConstraint.isActive = true

    setContent(container)

    widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

    prefObserver.add(.useLiquidGlassOSC, runNow: true) { [unowned self] _ in
      setStyle(Preference.liquidGlass(.osc) ? .liquidGlass : .visualEffect)
    }

    NotificationCenter.default
      .addObserver(forName: .iinaSidebarStatusChanged, object: nil, queue: .main) { [weak self] _ in
      self?.initPosition()
    }
  }

  /// Safe to call more than once (e.g. after reparenting into a different window) -- explicitly
  /// tears down any existing xConstraint/yConstraint/boundaryConstraints first rather than assuming
  /// the old ones are gone. They otherwise are NOT: `removeFromSuperview()` only auto-deactivates a
  /// constraint when the view it's called on is removed while the constraint's other item is still
  /// in that same hierarchy. Detached full screen's reparenting briefly puts this view and
  /// `videoView` in two disconnected windows, so by the time this view itself is removed/re-added,
  /// AppKit no longer recognizes the old constraints as tied to that removal at all. Confirmed
  /// directly via a live user report: without deactivating the old boundaryConstraints pair before
  /// creating a new one on each call, they pile up across repeated enter/exit cycles until the
  /// window's width becomes unresponsive to manual dragging.
  func setupConstraints() {
    xConstraint?.isActive = false
    yConstraint?.isActive = false
    NSLayoutConstraint.deactivate(boundaryConstraints)

    let videoView = mainWindow.videoViewContainer!
    let leadingBoundary = leadingAnchor.constraint(greaterThanOrEqualTo: videoView.leadingAnchor, constant: 1)
    let trailingBoundary = trailingAnchor.constraint(lessThanOrEqualTo: videoView.trailingAnchor, constant: -1)
    boundaryConstraints = [leadingBoundary, trailingBoundary]
    NSLayoutConstraint.activate(boundaryConstraints)

    xConstraint = centerXAnchor.constraint(equalTo: videoView.leadingAnchor)
    xConstraint.priority = .defaultLow
    xConstraint.isActive = true

    yConstraint = videoView.bottomAnchor.constraint(equalTo: bottomAnchor)
    yConstraint.priority = .defaultHigh
    yConstraint.isActive = true
  }

  /// Moves this view into `container` (the translucent control panel's content), pinned to its
  /// top and sides. Undone by `restoreToMainWindow()`.
  func embed(in container: NSView) {
    xConstraint?.isActive = false
    yConstraint?.isActive = false
    NSLayoutConstraint.deactivate(boundaryConstraints)
    NSLayoutConstraint.deactivate(embeddedConstraints)
    removeFromSuperview()
    container.addSubview(self)
    embeddedConstraints = [
      leadingAnchor.constraint(equalTo: container.leadingAnchor),
      trailingAnchor.constraint(equalTo: container.trailingAnchor),
      topAnchor.constraint(equalTo: container.topAnchor)
    ]
    NSLayoutConstraint.activate(embeddedConstraints)
    isEmbedded = true
    // In the panel there's nothing of its own window to blur, so blur what's behind the panel instead.
    (container as? NSVisualEffectView)?.blendingMode = .behindWindow
  }

  func restoreToMainWindow() {
    NSLayoutConstraint.deactivate(embeddedConstraints)
    embeddedConstraints = []
    isEmbedded = false
    (container as? NSVisualEffectView)?.blendingMode = .withinWindow
    removeFromSuperview()
    guard let contentView = mainWindow.window?.contentView else { return }
    contentView.addSubview(self, positioned: .below, relativeTo: mainWindow.osdView)
    setupConstraints()
    contentView.layoutSubtreeIfNeeded()
    updatePosition()
  }

  func initPosition() {
    let videoView = mainWindow.videoViewContainer!
    let cph = Preference.float(for: .controlBarPositionHorizontal)
    let cpv = Preference.float(for: .controlBarPositionVertical)
    xConstraint.constant = videoView.frame.width * CGFloat(cph)
    yConstraint.constant = videoView.frame.height * CGFloat(cpv)
  }

  func updatePosition() {
    let videoView = mainWindow.videoViewContainer!
    let windowWidth = videoView.frame.width
    let windowHeight = videoView.frame.height
    let cph = Preference.float(for: .controlBarPositionHorizontal)
    let cpv = Preference.float(for: .controlBarPositionVertical)

    let margin: CGFloat = 0
    let minWindowWidth: CGFloat = width
    var xPos: CGFloat

    if windowWidth < minWindowWidth {
      // osc is compressed
      xPos = windowWidth / 2
    } else {
      // osc has full width
      let oscHalfWidth: CGFloat = width * 0.5
      xPos = windowWidth * CGFloat(cph)
      if xPos - oscHalfWidth < margin {
        xPos = oscHalfWidth + margin
      } else if xPos + oscHalfWidth + margin > windowWidth {
        xPos = windowWidth - oscHalfWidth - margin
      }
    }

    var yPos = windowHeight * CGFloat(cpv)
    let oscHeight: CGFloat = 67
    let yMargin: CGFloat = 25

    if yPos < 0 {
      yPos = 0
    } else if yPos + oscHeight + yMargin > windowHeight {
      yPos = windowHeight - oscHeight - yMargin
    }

    xConstraint.constant = xPos
    yConstraint.constant = yPos
  }

  override func mouseDown(with event: NSEvent) {
    if isEmbedded {
      onEmbeddedMouseDown?(event)
      return
    }
    mousePosRelatedToView = NSEvent.mouseLocation
    mousePosRelatedToView!.x -= frame.origin.x
    mousePosRelatedToView!.y -= frame.origin.y
    isAlignFeedbackSent = abs(frame.origin.x - (window!.frame.width - frame.width) / 2) <= 5
    isDragging = true
  }

  override func mouseDragged(with event: NSEvent) {
    guard !isEmbedded, let mousePos = mousePosRelatedToView else { return }
    let windowFrame = mainWindow.videoViewContainer.frame
    let currentLocation = NSEvent.mouseLocation
    var newOrigin = CGPoint(
      x: currentLocation.x - mousePos.x,
      y: currentLocation.y - mousePos.y
    )
    // stick to center
    if Preference.bool(for: .controlBarStickToCenter) {
      let xPosWhenCenter = (windowFrame.width - frame.width) / 2
      if abs(newOrigin.x - xPosWhenCenter) <= 5 {
        newOrigin.x = xPosWhenCenter
        if !isAlignFeedbackSent {
          NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
          isAlignFeedbackSent = true
        }
      } else {
        isAlignFeedbackSent = false
      }
    }
    // bound to window frame
    let xMax = windowFrame.width - frame.width - 10
    let yMax = windowFrame.height - frame.height - 25
    newOrigin = newOrigin.constrained(to: NSRect(x: 10, y: 0, width: xMax, height: yMax))
    // apply position
    let newConstraint = newOrigin.x + frame.width / 2
    xConstraint.constant = userInterfaceLayoutDirection == .rightToLeft ?
      windowFrame.width - newConstraint : newConstraint
    yConstraint.constant = newOrigin.y
  }

  override func mouseUp(with event: NSEvent) {
    guard !isEmbedded else { return }
    isDragging = false
    let windowFrame = mainWindow.videoViewContainer.frame
    // save final position
    Preference.set(xConstraint.constant / windowFrame.width, for: .controlBarPositionHorizontal)
    Preference.set(yConstraint.constant / windowFrame.height, for: .controlBarPositionVertical)
  }

  @MainActor required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}
