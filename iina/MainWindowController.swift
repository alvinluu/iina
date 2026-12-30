//
//  MainWindowController.swift
//  iina
//
//  Created by lhc on 8/7/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa
import Mustache
import WebKit

fileprivate let isMacOS11: Bool = {
  if #unavailable(macOS 12.0) {
      return true
  }
  return false
}()

fileprivate let InteractiveModeBottomViewHeight: CGFloat = 60

fileprivate let UIAnimationDuration = 0.25
fileprivate let OSDAnimationDuration = 0.5
fileprivate let CropAnimationDuration = 0.2

fileprivate extension NSStackView.VisibilityPriority {
  static let detachEarly = NSStackView.VisibilityPriority(rawValue: 850)
  static let detachEarlier = NSStackView.VisibilityPriority(rawValue: 800)
  static let detachEarliest = NSStackView.VisibilityPriority(rawValue: 750)
}

// The minimum distance that the user must drag before their click or tap gesture is interpreted as a drag gesture:
fileprivate let minimumInitialDragDistance: CGFloat = 3.0

fileprivate let layoutSides: [NSLayoutConstraint.Attribute] = [.top, .bottom, .leading, .trailing]

class MainWindowController: PlayerWindowController {

  override var windowNibName: NSNib.Name {
    return NSNib.Name("MainWindowController")
  }

  /** For Force Touch. */
  let minimumPressDuration: TimeInterval = 0.5

  // MARK: - Objects, Views

  override var videoView: VideoView {
    return _videoView
  }

  lazy private var _videoView: VideoView = VideoView(frame: window!.contentView!.bounds, player: player)

  /// Owns the sidebar panels, view controllers, and show/hide/resize logic.
  lazy var sidebars = SidebarController(mainWindow: self)

  private lazy var magnificationGestureRecognizer: NSMagnificationGestureRecognizer = {
    return NSMagnificationGestureRecognizer(target: self, action: #selector(MainWindowController.handleMagnifyGesture(recognizer:)))
  }()

  /// For auto hiding UI after a timeout.
  var hideControlTimer: Timer?
  var hideOSDTimer: Timer?

  /// For blacking out other screens.
  var screens: [NSScreen] = []
  var blackWindows: [NSWindow] = []
  var cachedScreens: [NSScreen] = []

  /// For hiding camera housing only in legacy full screen.
  var cameraHousingWindow: NSWindow?

  lazy var rotation: Int = {
    return player.mpv.getInt(MPVProperty.videoParamsRotate)
  }()


  var videoViewContainer: NSView!
  var titleBarView: Titlebar!
  var titleBarHeightConstraint: NSLayoutConstraint!
  var oscBottomView: OSCBottomView!
  var oscFloatingView: OSCFloatingView!

  var currentControlBar: NSView?

  var oscPlayControlView: NSStackView!
  var oscPlayControlMiddleView: NSStackView!
  var leftArrowButton: NSButton!
  var rightArrowButton: NSButton!
  var oscSpeedLabelLeftContainer: NSView!
  var oscSpeedLabelRightContainer: NSView!
  var oscSpeedLabelLeft: NSTextField!
  var oscSpeedLabelRight: NSTextField!

  var oscVolumeView: NSView!
  var oscToolbarView: NSStackView!
  private var oscToolbarWidthConstraint: NSLayoutConstraint!
  var oscSliderView: NSView!

  var osdView: OSDView!
  var additionalInfoView: AdditionalInfoView!
  var bufferIndicatorView: BufferIndicatorView!
  var timePreviewView: TimePreviewView!
  var titlebarOnTopButton: NSButton!
  var thumbnailPeekView: ThumbnailPeekView!

  // MARK: - Status

  override var isOntop: Bool {
    didSet {
      titleBarView.updateOnTopIcon()
      // Don't record state driven by the automatic "float on top while playing" feature — that's
      // a separate, play/pause-tied behavior, not the user's sticky manual preference.
      if !Preference.bool(for: .alwaysFloatOnTop) {
        Preference.set(isOntop, for: .rememberedStayOnTop)
      }
    }
  }

  /** For mpv's `geometry` option. We cache the parsed structure
   so never need to parse it every time. */
  var cachedGeometry: GeometryDef?

  var mousePosRelatedToWindow: CGPoint?
  var isDragging: Bool = false

  lazy var liveText = LiveTextController(mainWindow: self)
  lazy var interactiveMode = InteractiveModeController(mainWindow: self)
  var pipStatus = PIPStatus.notInPIP
  var isVideoLoaded: Bool = false

  var shouldApplyInitialWindowSize = true
  var isWindowHidden: Bool = false
  var isWindowMiniaturizedDueToPip = false

  var isMouseInWindow: Bool = false
  /** flag to ignore abrupt momentum scrolls */
  private var isMomentumScrollingAllowed = false

  var isFastforwarding: Bool = false

  var isPausedDueToInactive: Bool = false
  var isPausedDueToMiniaturization: Bool = false
  var isPausedPriorToInteractiveMode: Bool = false

  var lastMagnification: CGFloat = 0.0
  var frameWhenStartedPinching = NSRect()

  /** Views that will show/hide when cursor moving in/out the window. */
  let fadeableViews = FadeableViewController()

  private var fadeableWindowButtons: [NSButton] = []

  // Left and right arrow buttons

  /** The maximum pressure recorded when clicking on the arrow buttons. */
  var maxPressure: Int32 = 0

  /** The value of speedValueIndex before Force Touch. */
  var oldIndex: Int = AppData.availableSpeedValues.count / 2

  /** When the arrow buttons were last clicked. */
  var lastClick = Date()

  /** The index of current speed in speed value array. */
  var speedValueIndex: Int = AppData.availableSpeedValues.count / 2 {
    didSet {
      if speedValueIndex < 0 || speedValueIndex >= AppData.availableSpeedValues.count {
        speedValueIndex = AppData.availableSpeedValues.count / 2
      }
    }
  }

  /** For force touch action */
  var isCurrentPressInSecondStage = false

  /** Whether current osd needs user interaction to be dismissed */
  var isShowingPersistentOSD = false
  var osdContext: Any?

  /** Activated during interactive mode to prevent video view from being compressed */
  var aspectRatioConstraintForInteractiveMode: NSLayoutConstraint?

  // MARK: - Enums

  // Window state

  enum FullScreenState: Equatable {
    case windowed
    case animating(toFullscreen: Bool, legacy: Bool, priorWindowedFrame: NSRect)
    case fullscreen(legacy: Bool, priorWindowedFrame: NSRect)

    var isFullscreen: Bool {
      switch self {
      case .fullscreen: return true
      case let .animating(toFullscreen: toFullScreen, legacy: _, priorWindowedFrame: _): return toFullScreen
      default: return false
      }
    }

    var priorWindowedFrame: NSRect? {
      get {
        switch self {
        case .windowed: return nil
        case .animating(_, _, let p): return p
        case .fullscreen(_, let p): return p
        }
      }
      set {
        guard let newRect = newValue else { return }
        switch self {
        case .windowed: return
        case let .animating(toFullscreen, legacy, _):
          self = .animating(toFullscreen: toFullscreen, legacy: legacy, priorWindowedFrame: newRect)
        case let .fullscreen(legacy, _):
          self = .fullscreen(legacy: legacy, priorWindowedFrame: newRect)
        }
      }
    }

    mutating func startAnimatingToFullScreen(legacy: Bool, priorWindowedFrame: NSRect) {
      self = .animating(toFullscreen: true, legacy: legacy, priorWindowedFrame: priorWindowedFrame)
    }

    mutating func startAnimatingToWindow() {
      guard case .fullscreen(let legacy, let priorWindowedFrame) = self else { return }
      self = .animating(toFullscreen: false, legacy: legacy, priorWindowedFrame: priorWindowedFrame)
    }

    mutating func finishAnimating() {
      switch self {
      case .windowed, .fullscreen: assertionFailure("something went wrong with the state of the world. One must be .animating to finishAnimating. Not \(self)")
      case .animating(let toFullScreen, let legacy, let frame):
        if toFullScreen {
          self = .fullscreen(legacy: legacy, priorWindowedFrame: frame)
        } else {
          self = .windowed
        }
      }
    }
  }

  var fsState: FullScreenState = .windowed {
    didSet {
      // Must not access mpv while it is asynchronously processing stop and quit commands.
      guard player.info.state.active else { return }
      switch fsState {
      case .fullscreen: player.mpv.setFlag(MPVOption.Window.fullscreen, true)
      case .animating:  break
      case .windowed:   player.mpv.setFlag(MPVOption.Window.fullscreen, false)
      }
    }
  }

  // Animation state

  /// Animation state of he hide/show part
  enum UIAnimationState {
    case shown, hidden, willShow, willHide
  }

  var animationState: UIAnimationState = .shown
  var osdAnimationState: UIAnimationState = .hidden

  private var osdLastMessage: OSDMessage? = nil

  enum PIPStatus {
    case notInPIP
    case inPIP
    case intermediate
  }

  // MARK: - Observed user defaults

  // Cached user default values
  private lazy var oscPosition: Preference.OSCPosition = Preference.enum(for: .oscPosition)
  private lazy var arrowBtnFunction: Preference.ArrowButtonAction = Preference.enum(for: .arrowButtonAction)
  private lazy var pinchAction: Preference.PinchAction = Preference.enum(for: .pinchAction)
  lazy var displayTimeAndBatteryInFullScreen: Bool = Preference.bool(for: .displayTimeAndBatteryInFullScreen)

  private let localObservedPrefKeys: [Preference.Key] = [
    .oscPosition,
    .showChapterPos,
    .arrowButtonAction,
    .pinchAction,
    .blackOutMonitor,
    .useLegacyFullScreen,
    .displayTimeAndBatteryInFullScreen,
    .controlBarToolbarButtons,
    .alwaysShowOnTopIcon,
    .unlockWindowAspectRatio,
    .edgeToEdgeVideo,
    .compactUI,
    .dockedControlBarAndTitlebar,
    .useLiquidGlassOSC,
    .useLiquidGlassOSD,
    .useLiquidGlassSidebar,
    .enableLiveText,
    .trashAfterPlaybackFinished,
    .favorSameOrientation
  ]

  override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
    guard let keyPath, let change else { return }
    super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)

    switch keyPath {
    case PK.oscPosition.rawValue:
      if let newValue = change[.newKey] as? Int {
        setupOnScreenController(withPosition: Preference.OSCPosition(rawValue: newValue) ?? .floating)
        liveText.updateOverlayInsets()
      }
    case PK.showChapterPos.rawValue:
      if let newValue = change[.newKey] as? Bool {
        (playSlider.cell as! PlaySliderCell).drawChapters = newValue
      }
    case PK.verticalScrollAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        verticalScrollAction = Preference.ScrollAction(rawValue: newValue)!
      }
    case PK.horizontalScrollAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        horizontalScrollAction = Preference.ScrollAction(rawValue: newValue)!
      }
    case PK.arrowButtonAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        arrowBtnFunction = Preference.ArrowButtonAction(rawValue: newValue)!
        updateArrowButtons()
      }
    case PK.pinchAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        pinchAction = Preference.PinchAction(rawValue: newValue)!
      }
    case PK.blackOutMonitor.rawValue:
      if let newValue = change[.newKey] as? Bool {
        if fsState.isFullscreen {
          newValue ? blackOutOtherMonitors() : removeBlackWindow()
        }
      }
    case PK.useLegacyFullScreen.rawValue:
      resetCollectionBehavior()
    case PK.displayTimeAndBatteryInFullScreen.rawValue:
      if let newValue = change[.newKey] as? Bool {
        displayTimeAndBatteryInFullScreen = newValue
        if !newValue {
          additionalInfoView.isHidden = true
        }
        fadeableViews.update()
      }
    case PK.controlBarToolbarButtons.rawValue:
      if let newValue = change[.newKey] as? [Int] {
        setupOSCToolbarButtons(newValue.compactMap(Preference.ToolBarButton.init(rawValue:)))
      }
    case PK.alwaysShowOnTopIcon.rawValue:
      titleBarView.updateOnTopIcon()
    case PK.dockedControlBarAndTitlebar.rawValue:
      setupVideoContainerConstraints()
      fadeableViews.update()
    case PK.edgeToEdgeVideo.rawValue:
      setupVideoContainerConstraints()
      fallthrough
    case PK.unlockWindowAspectRatio.rawValue:
      fadeableViews.update()
      titleBarView.updateRemoveBlackBarButton()
      handleVideoSizeChange(keepWindowSize: true)
    case PK.compactUI.rawValue:
      setWindowToolbar()
    case PK.useLiquidGlassOSD.rawValue:
      [timePreviewView, osdView, additionalInfoView, bufferIndicatorView].forEach {
        $0?.setStyle(Preference.liquidGlass(.osd) ? .liquidGlass : .visualEffect)
      }
    case PK.enableLiveText.rawValue:
      if #available(macOS 13, *), let newValue = change[.newKey] as? Bool {
        let buttons = oscToolbarView.subviews.compactMap { $0 as? NSButton }
        if let btn = buttons.first(where: { $0.tag == Preference.ToolBarButton.liveText.rawValue }) {
          btn.image = newValue ? Preference.ToolBarButton.liveText.alternateImage() : Preference.ToolBarButton.liveText.image()
          (btn as? OSCToggleToolbarButton)?.isOn = newValue
        }
        if newValue {
          liveText.requestAnalysis()
        } else {
          liveText.clearAnalysis()
        }
      }
    case PK.favorSameOrientation.rawValue:
      if let newValue = change[.newKey] as? Bool {
        let buttons = oscToolbarView.subviews.compactMap { $0 as? NSButton }
        if let btn = buttons.first(where: { $0.tag == Preference.ToolBarButton.sameOrientation.rawValue }) {
          btn.image = newValue ? Preference.ToolBarButton.sameOrientation.alternateImage() : Preference.ToolBarButton.sameOrientation.image()
          (btn as? OSCToggleToolbarButton)?.isOn = newValue
        }
        if newValue {
          player.favorSameOrientationNext()
        }
      }
    case PK.trashAfterPlaybackFinished.rawValue:
      if let newValue = change[.newKey] as? Bool {
        let buttons = oscToolbarView.subviews.compactMap { $0 as? NSButton }
        if let btn = buttons.first(where: { $0.tag == Preference.ToolBarButton.trashAfterFinish.rawValue }) {
          btn.image = newValue ? Preference.ToolBarButton.trashAfterFinish.alternateImage() : Preference.ToolBarButton.trashAfterFinish.image()
          (btn as? OSCToggleToolbarButton)?.isOn = newValue
        }
      }
    default:
      return
    }
  }

  // MARK: - Outlets

  var standardWindowButtons: [NSButton] {
    get {
      return ([.closeButton, .miniaturizeButton, .zoomButton, .documentIconButton] as [NSWindow.ButtonType]).compactMap {
        window?.standardWindowButton($0)
      }
    }
  }

  private func registerWindowButtonsAsFadeable() {
    fadeableWindowButtons.forEach { fadeableViews.remove($0) }
    fadeableWindowButtons = standardWindowButtons
    fadeableWindowButtons.forEach {
      fadeableViews.add($0) { [unowned self] in
        if isTranslucentMode {
          return isTranslucentPanelHovered ? .alwaysShown : .alwaysHidden
        }
        if sidebars.leadingSidebar.status != .hidden {
          return .alwaysShown
        }
        return fsState == .windowed && !Preference.isDocked ? .auto : .alwaysShown
      }
    }
  }

  /** Get the `NSTextField` of widow's title. */
  var titleTextField: NSTextField? {
    get {
      return window?.standardWindowButton(.closeButton)?.superview?.subviews.compactMap({ $0 as? NSTextField }).first
    }
  }

  @IBOutlet weak var pipOverlayView: NSVisualEffectView!

  lazy var pluginOverlayViewContainer: NSView! = {
    guard let window, let cv = window.contentView else { return nil }
    let view = NSView(frame: .zero)
    view.translatesAutoresizingMaskIntoConstraints = false
    cv.addSubview(view, positioned: .below, relativeTo: bufferIndicatorView)
    Utility.quickConstraints(["H:|[v]|", "V:|[v]|"], ["v": view])
    return view
  }()

  private var videoViewConstraints: [NSLayoutConstraint.Attribute: NSLayoutConstraint] = [:]
  private var videoContainerConstraints: [NSLayoutConstraint.Attribute: NSLayoutConstraint] = [:]

  override var mouseActionDisabledViews: [NSView?] {
    sidebars.mouseActionDisabledViews + [currentControlBar, titleBarView]
  }

  // MARK: - PIP

  lazy var _pip: PIPViewController = {
    let pip = VideoPIPViewController()
    pip.delegate = self
    return pip
  }()

  var pip: PIPViewController {
    _pip
  }

  var pipVideo: NSViewController!

  // MARK: - Initialization

  override func windowDidLoad() {
    super.windowDidLoad()
    MemoryUsage.shared.logUsage("after window loaded")

    guard let window, let cv = window.contentView else { return }

    window.styleMask.insert(.fullSizeContentView)

    // need to deal with control bar, so we handle it manually
    // w.isMovableByWindowBackground  = true

    // set background color to black
    window.backgroundColor = window.effectiveAppearance.isDark ? .black : .white

    // size
    window.minSize = AppData.mainWindowMinSize
    window.aspectRatio = AppData.sizeWhenNoVideo
    setWindowToolbar()

    cv.autoresizesSubviews = false
    cv.addGestureRecognizer(magnificationGestureRecognizer)

    // Work around a bug in macOS Ventura where HDR content becomes dimmed when playing in full
    // screen mode once overlaying views are fully hidden (issue #3844). After applying this
    // workaround another bug in Ventura where an external monitor goes black could not be
    // reproduced (issue #4015). The workaround adds a tiny subview with such a low alpha level it
    // is invisible to the human eye. This workaround may not be effective in all cases.
    if #available(macOS 13, *), Preference.bool(for: .enableHdrWorkaround) {
      let view = NSView(frame: NSRect(origin: .zero, size: NSSize(width: 0.1, height: 0.1)))
      view.wantsLayer = true
      view.layer?.backgroundColor = NSColor.black.cgColor
      view.layer?.opacity = 0.01
      cv.addSubview(view)
    }

    videoViewContainer = NSView()
    videoViewContainer.translatesAutoresizingMaskIntoConstraints = false

    DispatchQueue.main.async { [weak self] in
      if #available(macOS 14, *) {
        self?.sidebars.quickSettingView.loadViewIfNeeded()
        self?.sidebars.playlistView.loadViewIfNeeded()
        self?.sidebars.pluginView.loadViewIfNeeded()
      } else {
        _ = self?.sidebars.quickSettingView.view
        _ = self?.sidebars.playlistView.view
        _ = self?.sidebars.pluginView.view
      }
    }

    // create translucent views
    oscBottomView = OSCBottomView(mainWindow: self)
    cv.addSubview(oscBottomView)
    oscFloatingView = OSCFloatingView(mainWindow: self)
    cv.addSubview(oscFloatingView)
    osdView = OSDView(mainWindow: self)
    cv.addSubview(osdView)
    additionalInfoView = AdditionalInfoView(mainWindow: self)
    cv.addSubview(additionalInfoView)
    bufferIndicatorView = BufferIndicatorView(mainWindow: self)
    cv.addSubview(bufferIndicatorView)
    titleBarView = Titlebar(mainWindow: self)
    cv.addSubview(titleBarView)

    // Restore the remembered "stay on top" state, unless the "always float on top while playing"
    // feature is controlling window level automatically instead. Must come after titleBarView is
    // created, since isOntop's didSet touches it.
    if !Preference.bool(for: .alwaysFloatOnTop) && Preference.bool(for: .rememberedStayOnTop) {
      setWindowFloatingOnTop(true)
    }
    sidebars.installSubviews(in: cv)

    // thumbnail peek view
    thumbnailPeekView = ThumbnailPeekView()
    cv.addSubview(thumbnailPeekView)
    self.timePreviewView = TimePreviewView(mainWindow: self)
    cv.addSubview(timePreviewView)
    thumbnailPeekView.isHidden = true
    timePreviewView.isHidden = true
    timePreviewView.textField.font = .monospacedDigitFont(for: .small)

    // osc

    oscBottomView.padding(.horizontal)

    self.oscVolumeView = NSView()
    oscVolumeView.translatesAutoresizingMaskIntoConstraints = false

    volumeSlider.size(width: 70)

    oscVolumeView.addSubview(muteButton)
    oscVolumeView.addSubview(volumeSlider)
    muteButton.size(width: 24, height: 24)
      .padding(.vertical, .leading(4)).spacing(.trailing(4), to: volumeSlider)
    volumeSlider.size(width: 70).center(.y)
      .padding(.trailing(6))

    self.oscPlayControlView = NSStackView()
    oscPlayControlView.translatesAutoresizingMaskIntoConstraints = false
    oscPlayControlView.orientation = .horizontal
    oscPlayControlView.alignment = .centerY
    oscPlayControlView.spacing = 0

    self.leftArrowButton = NSButton(image: .speedl, target: self, action: #selector(leftButtonAction))
    leftArrowButton.maxAcceleratorLevel = 5

    self.rightArrowButton = NSButton(image: .speed, target: self, action: #selector(rightButtonAction))
    rightArrowButton.maxAcceleratorLevel = 5

    [playButton, leftArrowButton, rightArrowButton].forEach { button in
      button!.translatesAutoresizingMaskIntoConstraints = false
      button!.bezelStyle = .smallSquare
      button!.isBordered = false
      button!.size(width: 24, height: 24)
    }

    self.oscSpeedLabelLeftContainer = NSView()
    self.oscSpeedLabelRightContainer = NSView()
    [oscSpeedLabelLeftContainer, oscSpeedLabelRightContainer].forEach { view in
      view!.translatesAutoresizingMaskIntoConstraints = false
      view!.size(width: 30)  // label: 26 + padding: 8
    }

    self.oscSpeedLabelLeft = NSTextField(labelWithString: "")
    self.oscSpeedLabelRight = NSTextField(labelWithString: "")
    [oscSpeedLabelLeft, oscSpeedLabelRight].forEach { label in
      label!.translatesAutoresizingMaskIntoConstraints = false
      label!.font = .systemFont(ofSize: 10)
      label!.textColor = .secondaryLabelColor
    }
    oscSpeedLabelLeftContainer.addSubview(oscSpeedLabelLeft)
    oscSpeedLabelLeft.padding(.vertical, .trailing(8))
    oscSpeedLabelRightContainer.addSubview(oscSpeedLabelRight)
    oscSpeedLabelRight.padding(.vertical, .leading(8))

    self.oscPlayControlMiddleView = NSStackView(views: [leftArrowButton, playButton, rightArrowButton])
    oscPlayControlMiddleView.translatesAutoresizingMaskIntoConstraints = false
    oscPlayControlMiddleView.orientation = .horizontal
    oscPlayControlMiddleView.alignment = .centerY
    oscPlayControlMiddleView.spacing = 24

    self.oscToolbarView = NSStackView()
    oscToolbarView.translatesAutoresizingMaskIntoConstraints = false
    oscToolbarView.orientation = .horizontal
    oscToolbarView.alignment = .centerY
    oscToolbarView.spacing = 0
    oscToolbarView.size(height: 24)
    // Fixed width (set in setupOSCToolbarButtons) so this stack can't stretch to its row's width.
    // When it did, its buttons were laid out at the far end of the stretched stack; after the next
    // video resized the window it shrank back without re-laying out its children, leaving the
    // buttons outside its bounds (clipped, invisible).
    oscToolbarWidthConstraint = oscToolbarView.widthAnchor.constraint(equalToConstant: 0)
    oscToolbarWidthConstraint.isActive = true

    self.oscSliderView = TimeLabelOverflowedView()
    [leftLabel, rightLabel].forEach { label in
      label!.textColor = .secondaryLabelColor
      label!.alignment = .center
      label!.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      label!.widthAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
    }
    oscSliderView.translatesAutoresizingMaskIntoConstraints = false
    oscSliderView.addSubview(leftLabel)
    oscSliderView.addSubview(rightLabel)
    oscSliderView.addSubview(playSlider)
    leftLabel.padding(.leading(2)).spacing(.trailing(2), to: playSlider)
      .center(.y, with: playSlider)
    rightLabel.padding(.trailing(2)).spacing(.leading(2), to: playSlider)
      .center(.y, with: playSlider)
    playSlider.padding(.vertical(6))

    // osd

    osdView.padding(.trailing(greaterThan: 8), .bottom(greaterThan: 8))
      .spacing(.top(8), to: titleBarView)
      .spacing(.leading(8), to: sidebars.leadingSidebar.view)

    // additional info view

    additionalInfoView.padding(.leading(greaterThan: 8), .bottom(greaterThan: 8))
      .spacing(.top(8), to: titleBarView)
      .spacing(.trailing(8), to: sidebars.trailingSidebar.view)
    additionalInfoView.isHidden = true

    // buffer indicator view

    bufferIndicatorView.center()
    bufferIndicatorView.update()

    [timePreviewView, osdView, additionalInfoView, bufferIndicatorView].forEach {
      $0?.setStyle(Preference.liquidGlass(.osd) ? .liquidGlass : .visualEffect)
    }

    // titlebar

    titleBarView.padding(.horizontal)

    // video view

    cv.addSubview(videoViewContainer, positioned: .below, relativeTo: nil)
    setupVideoContainerConstraints()

    addVideoViewToWindow()
    player.initVideo()
    videoView.postsFrameChangedNotifications = true

    // osc views

    oscFloatingView.setupConstraints()
    oscPlayControlView.addView(oscSpeedLabelLeftContainer, in: .center)
    oscPlayControlView.addView(oscPlayControlMiddleView, in: .center)
    oscPlayControlView.addView(oscSpeedLabelRightContainer, in: .center)
    // Video controllers and timeline indicators should not flip in a right-to-left language.
    oscPlayControlView.userInterfaceLayoutDirection = .leftToRight
    setupOnScreenController(withPosition: oscPosition, forced: true)
    let buttons = (Preference.array(for: .controlBarToolbarButtons) as? [Int] ?? []).compactMap(Preference.ToolBarButton.init(rawValue:))
    updateArrowButtons()
    setupOSCToolbarButtons(buttons)

    // fade-able views

    registerWindowButtonsAsFadeable()

    fadeableViews.add(titleBarView) { [unowned self] in
      // While translucent, the title bar only appears while the pointer is over the translucent panel.
      if isTranslucentMode {
        isTranslucentPanelHovered ? .alwaysShown : .alwaysHidden
      } else if fsState == .windowed {
        Preference.isDocked ? .alwaysShown : .auto
      } else { // full screen
        oscPosition == .top ? .auto : .alwaysHidden
      }
    }

    fadeableViews.add(additionalInfoView) { [unowned self] in
      if fsState == .windowed {
        .alwaysHidden
      } else {
        Preference.bool(for: .displayTimeAndBatteryInFullScreen) ? .auto : .alwaysHidden
      }
    }

    fadeableViews.add(oscBottomView) { [unowned self] in
      if isTranslucentMode && !isTranslucentPanelHovered {
        .alwaysHidden
      } else if oscPosition == .bottom {
        Preference.isDocked ? .alwaysShown : .auto
      } else {
        .alwaysHidden
      }
    }

    fadeableViews.add(oscFloatingView) { [unowned self] in
      if isTranslucentMode {
        // While hovered the floating OSC lives inside the translucent panel (always shown there).
        return oscPosition == .floating && isTranslucentPanelHovered ? .alwaysShown : .alwaysHidden
      }
      return oscPosition == .floating ? .auto : .alwaysHidden
    }

    fadeableViews.update()

    // other initialization
    cachedScreens = NSScreen.screens
    [pipOverlayView].forEach {
      $0?.state = .active
    }
    // hide other views
    osdView.isHidden = true
    oscSpeedLabelLeft.isHidden = true
    oscSpeedLabelRight.isHidden = true
    pipOverlayView.isHidden = true

    if player.disableUI { hideUI() }

    if let wf = windowFrameFromGeometry() {
      window.setFrame(wf, display: false)
    }

    // add user default observers
    observedPrefKeys.append(contentsOf: localObservedPrefKeys)
    localObservedPrefKeys.forEach { key in
      UserDefaults.standard.addObserver(self, forKeyPath: key.rawValue, options: .new, context: nil)
    }

    // add notification observers

    addObserver(to: .default, forName: NSView.frameDidChangeNotification, object: videoView) { [unowned self] _ in
      if case .animating(_, _, _) = fsState {
        forceDraw("window resized during animated enter or exit full screen")
      } else if !videoView.videoLayer.inLiveResize {
        forceDraw("window resized")
      } else if Preference.unlockWindowAspectRatio && videoView.isIdle {
        forceDraw("window resized with aspect ratio unlocked and paused")
      }
    }

    addObserver(to: .default, forName: NSApplication.didChangeScreenParametersNotification) { [unowned self] _ in
      // This observer handles a situation that the user connected a new screen or removed a screen
      let screens = NSScreen.screens

      // Activating extended dynamic range will cause notifications to be posted at a high rate
      // because the screen's maximumExtendedDynamicRangeColorComponentValue property keeps changing
      // as the display's brightness ramps up. This can continue to change if the display is
      // configured to automatically adjust brightness if ambient lighting is changing. Instruments
      // identified processing these notifications as a performance problem when they occur at a
      // high rate. Compare the current list of screens to the cached list and only process this
      // notification if changes require processing this notification.
      let screensChanged: Bool = {
        guard screens.count == cachedScreens.count else { return true }
        return zip(screens, cachedScreens).contains {
          $0.frame != $1.frame || $0.displayId != $1.displayId
        }
      }()
      guard screensChanged else { return }
      // Update the cached screens
      cachedScreens = screens

      log("Screen parameters have changed")
      DisplayController.shared.addNewDisplays()
      NSScreen.logAll(subsystem: subsystem)
      NSScreen.log("Window is on screen", window.screen, details: false, subsystem: subsystem)

      if fsState.isFullscreen && Preference.bool(for: .blackOutMonitor) {
        removeBlackWindow()
        blackOutOtherMonitors()
      }
      videoView.updateDisplayLink()
      repositionTranslucentPanel()
      // In normal full screen mode AppKit will automatically adjust the window frame if the window
      // is moved to a new screen such as when the window is on an external display and that display
      // is disconnected. In legacy full screen mode IINA is responsible for adjusting the window's
      // frame.
      if fsState.isFullscreen, Preference.bool(for: .useLegacyFullScreen) {
        setWindowFrameForLegacyFullScreen()
        return
      }
      // This notification also fires when another app's native fullscreen transition briefly
      // changes the screen's visibleFrame (e.g. the menu bar hiding), even though the screen
      // count is unchanged. AppKit's automatic frame constraining in that situation does not
      // respect this window's aspect ratio, which can leave the window's width unchanged while
      // its height no longer matches the video's aspect ratio. Correct the height here so the
      // video isn't left distorted.
      if !fsState.isFullscreen, window.aspectRatio != .zero {
        let targetAspect = window.aspectRatio.aspect
        var frame = window.frame
        if abs(frame.size.aspect - targetAspect) > 0.001 {
          frame.size.height = frame.size.width / targetAspect
          window.setFrame(frame, display: true)
        }
      }
    }

    // Observe the loop knobs on the progress bar and update mpv when the knobs move.
    addObserver(to: .default, forName: .iinaPlaySliderLoopKnobChanged, object: playSlider.abLoopA) { [weak self] _ in
      guard let self else { return }
      let seconds = self.percentToSeconds(self.playSlider.abLoopA.doubleValue)
      self.player.abLoopA = seconds
      self.player.sendOSD(.abLoopUpdate(.aSet, VideoTime(seconds).stringRepresentation))
    }
    addObserver(to: .default, forName: .iinaPlaySliderLoopKnobChanged, object: playSlider.abLoopB) { [weak self] _ in
      guard let self else { return }
      let seconds = self.percentToSeconds(self.playSlider.abLoopB.doubleValue)
      self.player.abLoopB = seconds
      self.player.sendOSD(.abLoopUpdate(.bSet, VideoTime(seconds).stringRepresentation))
    }

    // Observers for toolbar buttons
    let notifications: [Notification.Name] = [.iinaPIPStatusChanged, .iinaFullscreenChanged, .iinaSidebarStatusChanged]
    notifications.forEach {
      NotificationCenter.default
        .addObserver(forName: $0, object: nil, queue: .main) { [weak self] n in
          self?.updateOSCToolbarButtons(n)
        }
    }

    player.events.emit(.windowLoaded)

    // Must workaround an AppKit defect in some versions of macOS. This defect is known to exist in
    // Catalina and Big Sur. The problem was not reproducible in early versions of Monterey. It
    // reappeared in Ventura. The status of other versions of macOS is unknown, however the
    // workaround should be safe to apply in any version of macOS. The problem was reported in
    // issues #4229, #3159, #3097 and #3253. The titles of open windows shown in the "Window" menu
    // are automatically managed by the AppKit framework. To improve performance PlayerCore caches
    // and reuses player instances along with their windows. This technique is valid and recommended
    // by Apple. But in some versions of macOS, if a window is reused the framework will display the
    // title first used for the window in the "Window" menu even after IINA has updated the title of
    // the window. This problem can also be seen when right-clicking or control-clicking the IINA
    // icon in the dock. As a workaround reset the window's title to "Window" before it is reused.
    // This is the default title AppKit assigns to a window when it is first created. Surprising and
    // rather disturbing this works as a workaround, but it does.
    window.title = "Window"

    // As there have been issues in this area, log details about the screen selection process.
    NSScreen.logAll(subsystem: subsystem)
    NSScreen.log("Window is on screen", window.screen, details: false, subsystem: subsystem)

    // If a video is not actively playing then the initial drawing of the view needs to be forced.
    // The forceDraw method will check to see if drawing is actually needed.
    forceDraw("window loaded")
  }

  func setWindowToolbar() {
    guard let window else { return }

    let compactUI = Preference.bool(for: .compactUI)
    let hasLeadingSidebar = sidebars.leadingSidebar.status != .hidden

    if (compactUI && !hasLeadingSidebar) || fsState != .windowed {
      window.toolbar = nil
    } else if hasLeadingSidebar {
      window.toolbar = NSToolbar()
      window.toolbarStyle = .unified
      window.toolbar?.displayMode = .iconOnly
    } else {
      window.toolbar = NSToolbar()
      window.toolbarStyle = .unifiedCompact
      window.toolbar?.displayMode = .iconOnly
    }
  }

  /// Returns the position in seconds for the given percent of the total duration of the video the percentage represents.
  ///
  /// The number of seconds returned must be considered an estimate that could change. The duration of the video is obtained from
  /// the [mpv](https://mpv.io/manual/stable/) `duration` property. The documentation for this property cautions that
  /// mpv is not always able to determine the duration and when it does return a duration it may be an estimate. If the duration is
  /// unknown this method will fallback to using the current playback position, if that is known. Otherwise this method will return zero.
  /// - Parameter percent: Position in the video as a percentage of the duration.
  /// - Returns: The position in the video the given percentage represents.
  private func percentToSeconds(_ percent: Double) -> Double {
    if let duration = player.info.videoDuration?.second {
      return duration * percent / 100
    } else if let position = player.info.videoPosition?.second {
      return position * percent / 100
    } else {
      return 0
    }
  }

  func addVideoViewToWindow() {
    if videoView.superview != nil {
      videoView.removeFromSuperview()
    }
    videoViewContainer.addSubview(videoView)
    videoView.translatesAutoresizingMaskIntoConstraints = false

    for constraint in videoViewConstraints.values {
      constraint.isActive = false
    }
    videoViewConstraints = [
      .leading: videoView.leadingAnchor.constraint(equalTo: videoViewContainer.leadingAnchor),
      .trailing: videoViewContainer.trailingAnchor.constraint(equalTo: videoView.trailingAnchor),
      .top: videoView.topAnchor.constraint(equalTo: videoViewContainer.topAnchor),
      .bottom: videoViewContainer.bottomAnchor.constraint(equalTo: videoView.bottomAnchor)
    ]
    layoutSides.forEach { videoViewConstraints[$0]?.isActive = true }
    addVideoProgressLine()
  }

  func updateVideoViewConstraints(_ constraints: [NSLayoutConstraint.Attribute: CGFloat]) {
    for (attr, value) in constraints {
      videoViewConstraints[attr]?.constant = value
    }
  }

  private func setupVideoContainerConstraints() {
    guard let cv = window?.contentView else { return }

    layoutSides.forEach { videoContainerConstraints[$0].flatMap(cv.removeConstraint) }
    if Preference.bool(for: .edgeToEdgeVideo) {
      layoutSides.forEach { attr in
        videoContainerConstraints[attr] = NSLayoutConstraint(item: videoViewContainer!, attribute: attr, relatedBy: .equal,
                                                        toItem: cv, attribute: attr, multiplier: 1, constant: 0)
      }
    } else {
      let docked = Preference.bool(for: .dockedControlBarAndTitlebar)
      videoContainerConstraints[.top] = videoViewContainer.topAnchor
        .constraint(equalTo: docked ? titleBarView.bottomAnchor : cv.topAnchor)
      videoContainerConstraints[.bottom] = videoViewContainer.bottomAnchor
        .constraint(equalTo: docked ? oscBottomView.topAnchor : cv.bottomAnchor)
      videoContainerConstraints[.leading] = videoViewContainer.leadingAnchor
        .constraint(equalTo: sidebars.leadingSidebar.view.trailingAnchor)
      videoContainerConstraints[.trailing] = videoViewContainer.trailingAnchor
        .constraint(equalTo: sidebars.trailingSidebar.view.leadingAnchor)
    }
    layoutSides.forEach { videoContainerConstraints[$0]?.isActive = true }
  }

  private func updateVideoContainerConstraints(_ constraints: [NSLayoutConstraint.Attribute: CGFloat]) {
    for (attr, value) in constraints {
      videoContainerConstraints[attr]?.constant = value
    }
  }

  @objc func removeVideoViewBlackBars() {
    guard let window, Preference.unlockWindowAspectRatio, !fsState.isFullscreen else { return }

    let currentSize = videoViewContainer.frame.size
    let videoSize = player.videoSizeForDisplay
    let newSize = currentSize.crop(withAspect: CGFloat(videoSize.0) / CGFloat(videoSize.1))
    let dw = newSize.width - currentSize.width
    let dh = newSize.height - currentSize.height
    let currWindowSize = window.frame.size
    let newWindowSize = NSSize(width: currWindowSize.width + dw, height: currWindowSize.height + dh)
    let newFrame = window.frame.centeredResize(to: newWindowSize)

    window.setFrame(newFrame, display: true, animate: true)
    updateWindowParametersForMPV(withFrame: newFrame)
  }

  private func setupOSCToolbarButtons(_ buttons: [Preference.ToolBarButton]) {
    let effectiveButtons = buttons.filter { $0 != .liveText || Preference.isLiveTextEnabled }
    oscToolbarView.views.forEach { oscToolbarView.removeView($0) }
    let liveTextEnabled = Preference.bool(for: .enableLiveText)
    let trashAfterFinishEnabled = Preference.bool(for: .trashAfterPlaybackFinished)
    for buttonType in effectiveButtons {
      let button = buttonType.isToggle ? OSCToggleToolbarButton() : NSButton()
      OSCToolbarButton.setStyle(of: button, buttonType: buttonType, reducedWidth: false)
      if buttonType == .liveText && liveTextEnabled {
        button.image = Preference.ToolBarButton.liveText.alternateImage()
      }
      if buttonType == .trashAfterFinish && trashAfterFinishEnabled {
        button.image = Preference.ToolBarButton.trashAfterFinish.alternateImage()
      }
      if buttonType == .sameOrientation && Preference.bool(for: .favorSameOrientation) {
        button.image = Preference.ToolBarButton.sameOrientation.alternateImage()
      }
      if buttonType == .translucent && isTranslucentMode {
        button.image = Preference.ToolBarButton.translucent.alternateImage()
      }
      if let toggle = button as? OSCToggleToolbarButton {
        switch buttonType {
        case .liveText: toggle.isOn = liveTextEnabled
        case .trashAfterFinish: toggle.isOn = trashAfterFinishEnabled
        case .sameOrientation: toggle.isOn = Preference.bool(for: .favorSameOrientation)
        case .translucent: toggle.isOn = isTranslucentMode
        default: break
        }
      }
      // Explicit target: while translucent, the OSC lives in a panel that never becomes key and Nina
      // is usually inactive, so a nil-targeted action would find no responder and be dropped.
      button.target = self
      button.action = #selector(self.toolBarButtonAction(_:))
      if buttonType == .translucent {
        // Its own group, apart from the other buttons, with the opacity slider to its left.
        oscOpacitySlider.doubleValue = translucentOpacity
        oscToolbarView.addView(oscOpacitySlider, in: .leading)
        oscToolbarView.addView(button, in: .leading)
      } else {
        oscToolbarView.addView(button, in: .trailing)
      }
    }
    let opacityGroupWidth = effectiveButtons.contains(.translucent) ?
      MainWindowController.oscOpacitySliderWidth + MainWindowController.oscOpacityGroupGap : 0
    oscToolbarWidthConstraint.constant = CGFloat(effectiveButtons.count) * Preference.ToolBarButton.frameSize + opacityGroupWidth
    oscToolbarView.needsLayout = true

//    let menuButton = NSButton()
//    menuButton.bezelStyle = .regularSquare
//    menuButton.image = .sf("chevron.forward.2")
//    menuButton.isBordered = false
//    menuButton.refusesFirstResponder = true
//    menuButton.size(width: Preference.ToolBarButton.frameSize, height: Preference.ToolBarButton.frameSize)
//    oscToolbarView.addView(menuButton, in: .trailing)
  }

  @objc
  private func updateOSCToolbarButtons(_ notification: Notification) {
    func highlight(_ button: Preference.ToolBarButton, _ isHighlighted: Bool) {
      let buttons = oscToolbarView.subviews.compactMap { $0 as? NSButton }
      let currentButton = buttons.first(where: { $0.tag == button.rawValue })
      currentButton?.image = isHighlighted ? button.alternateImage() : button.image()
    }

    let enable = (notification.userInfo?["enable"] as? Bool ?? false)
    switch notification.name {
    case .iinaPIPStatusChanged:
      highlight(.pip, enable)
    case .iinaFullscreenChanged:
      highlight(.fullScreen, enable)
    case .iinaSidebarStatusChanged:
      // no userInfo is provided in this notification
      highlight(.settings, sidebars.isShowing(.settings))
      highlight(.plugins, sidebars.isShowing(.plugins))
      highlight(.playlist, sidebars.isShowing(.playlist))
      fadeableViews.update()
    default:
      break
    }
  }

  private func setupOnScreenController(withPosition newPosition: Preference.OSCPosition, forced: Bool = false) {
    guard forced || oscPosition != newPosition else { return }

    let isSwitchingToTop = newPosition == .top
    let isSwitchingFromTop = oscPosition == .top
    let isFloating = newPosition == .floating

    // reset
    [oscFloatingView, oscBottomView].forEach { $0.isHidden = true }

    oscFloatingView.isDragging = false

    // detach all fragment views
    [oscFloatingView.oscToolbarRowView, oscFloatingView.oscTopView, titleBarView.oscView, oscBottomView.oscView].forEach { stackView in
      stackView!.views.forEach {
        stackView!.removeView($0)
      }
    }
    [oscSliderView, oscPlayControlView, oscToolbarView, oscVolumeView].forEach {
        $0!.removeFromSuperview()
    }

    let isInFullScreen = fsState.isFullscreen
    titleBarView.update(hasOSC: isSwitchingToTop, inFullScreen: isInFullScreen)

    if isSwitchingFromTop && isInFullScreen {
      titleBarView.isHidden = true
    }

    oscBottomView.updateVerticalConstraint(isDisplaying: newPosition == .bottom)

    oscPosition = newPosition

    // add fragment views
    switch oscPosition {
    case .floating:
      currentControlBar = oscFloatingView
      oscPlayControlView.setVisibilityPriority(.detachOnlyIfNecessary, for: oscSpeedLabelLeftContainer)
      oscPlayControlView.setVisibilityPriority(.detachOnlyIfNecessary, for: oscSpeedLabelRightContainer)
      oscFloatingView.oscTopView.addView(oscVolumeView, in: .leading)
      oscFloatingView.oscTopView.addView(oscPlayControlView, in: .center)
      // On its own row above oscTopView, confirmed directly at the user's own request, instead of
      // sharing oscTopView's row with the volume/playback controls.
      oscFloatingView.oscToolbarRowView.addView(oscToolbarView, in: .trailing)

      // Setting the visibility priority to detach only will cause freeze when resizing the window
      // (and triggering the detach) in macOS 11.
      if !isMacOS11 {
        oscFloatingView.oscTopView.setVisibilityPriority(.mustHold, for: oscVolumeView)
        oscFloatingView.oscToolbarRowView.setVisibilityPriority(.mustHold, for: oscToolbarView)
        oscFloatingView.oscTopView.setClippingResistancePriority(.defaultLow, for: .horizontal)
        oscFloatingView.oscToolbarRowView.setClippingResistancePriority(.defaultLow, for: .horizontal)
      }
      oscFloatingView.oscBottomView.addSubview(oscSliderView)
      Utility.quickConstraints(["H:|[v]|", "V:|[v]|"], ["v": oscSliderView])
      Utility.quickConstraints(["H:|-(>=0)-[v]-(>=0)-|"], ["v": oscPlayControlView])
      oscFloatingView.initPosition()
    case .top:
      let oscTopMainView = titleBarView.oscView!
      currentControlBar = nil
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelLeftContainer)
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelRightContainer)
      oscTopMainView.addView(oscVolumeView, in: .trailing)
      oscTopMainView.addView(oscToolbarView, in: .trailing)
      oscTopMainView.addView(oscPlayControlView, in: .leading)
      oscTopMainView.addView(oscSliderView, in: .leading)
      oscTopMainView.setClippingResistancePriority(.defaultLow, for: .horizontal)
      oscTopMainView.setVisibilityPriority(.mustHold, for: oscSliderView)
      oscTopMainView.setVisibilityPriority(.mustHold, for: oscVolumeView)
      oscTopMainView.setVisibilityPriority(.mustHold, for: oscToolbarView)
    case .bottom:
      oscBottomView.isHidden = false
      let oscBottomMainView = oscBottomView.oscView!
      currentControlBar = oscBottomView
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelLeftContainer)
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelRightContainer)
      oscBottomMainView.addView(oscVolumeView, in: .trailing)
      oscBottomMainView.addView(oscToolbarView, in: .trailing)
      oscBottomMainView.addView(oscPlayControlView, in: .leading)
      oscBottomMainView.addView(oscSliderView, in: .leading)
      oscBottomMainView.setClippingResistancePriority(.defaultLow, for: .horizontal)
      oscBottomMainView.setVisibilityPriority(.mustHold, for: oscSliderView)
      oscBottomMainView.setVisibilityPriority(.mustHold, for: oscVolumeView)
      oscBottomMainView.setVisibilityPriority(.mustHold, for: oscToolbarView)
    }

    oscPlayControlMiddleView.spacing = isFloating ? 24: 16

    fadeableViews.update()
    showUI()
  }

  // MARK: - Mouse / Trackpad events

  override func keyDown(with event: NSEvent) {
    if isShowingPersistentOSD {
      let keyCode = KeyCodeHelper.mpvKeyCode(from: event)
      let normalizedKeyCode = KeyCodeHelper.normalizeMpv(keyCode)

      if normalizedKeyCode == "ESC", osdView.performKeyEquivalent(with: event) {
        log("ESC key was handled by OSD", level: .verbose)
        return
      }
    }

    super.keyDown(with: event)
  }

  @discardableResult
  override func handleKeyBinding(_ keyBinding: KeyMapping) -> Bool {
    let success = super.handleKeyBinding(keyBinding)
    if success && keyBinding.action.first! == MPVCommand.screenshot.rawValue {
      player.sendOSD(.screenshot)
    }

    if !keyBinding.isIINACommand {
      switch keyBinding.action.first! {
      case MPVCommand.showProgress.rawValue:
        player.sendOSD(.showTime(player.info.progress))
      default: ()
      }
    }

    return success
  }

  override func pressureChange(with event: NSEvent) {
    if isCurrentPressInSecondStage == false && event.stage == 2 {
      performMouseAction(Preference.enum(for: .forceTouchAction))
      isCurrentPressInSecondStage = true
    } else if event.stage == 1 {
      isCurrentPressInSecondStage = false
    }
  }

  /// Workaround for issue #4183, Cursor remains visible after resuming playback with the touchpad using secondary click
  ///
  /// When IINA hides the OSC it also calls the macOS AppKit method `NSCursor.setHiddenUntilMouseMoves` to hide the
  /// cursor. In macOS Catalina that method works as documented and keeps the cursor hidden until the mouse moves. Starting with
  /// macOS Big Sur the cursor becomes visible if mouse buttons are clicked without moving the mouse. To workaround this defect
  /// call this method again to keep the cursor hidden when the OSC is not visible.
  ///
  /// This erroneous behavior has been reported to Apple as: "Regression in NSCursor.setHiddenUntilMouseMoves"
  /// Feedback number FB11963121
  private func workaroundCursorDefect() {
    guard animationState == .hidden else { return }
    NSCursor.setHiddenUntilMouseMoves(true)
  }

  override func mouseDown(with event: NSEvent) {
    if Logger.isEmitting(.verbose) {
      log("MainWindow mouseDown @ \(event.locationInWindow)", level: .verbose)
    }
    workaroundCursorDefect()
    // do nothing if it's related to floating OSC
    guard !oscFloatingView.isDragging else { return }
    mousePosRelatedToWindow = event.locationInWindow
    let consumedBySidebar = sidebars.handleMouseDown(event, at: event.locationInWindow)
    // currently, it only passes the event to plugins in super
    if !consumedBySidebar {
      super.mouseDown(with: event)
    }
  }

  override func mouseDragged(with event: NSEvent) {
    if sidebars.handleMouseDragged(event) {
      return
    }
    if !fsState.isFullscreen {
      guard !oscFloatingView.isDragging else { return }

      if let mousePosRelatedToWindow {
        if !isDragging {
          /// Require that the user must drag the cursor at least a small distance for it to start a "drag" (`isDragging==true`)
          /// The user's action will only be counted as a click if `isDragging==false` when `mouseUp` is called.
          /// (Apple's trackpad in particular is very sensitive and tends to call `mouseDragged()` if there is even the slightest
          /// roll of the finger during a click, and the distance of the "drag" may be less than `minimumInitialDragDistance`)
          if mousePosRelatedToWindow.distance(to: event.locationInWindow) <= minimumInitialDragDistance {
            return
          }
          if Logger.isEmitting(.verbose) {
            log("MainWindow mouseDrag: minimum dragging distance was met", level: .verbose)
          }
          isDragging = true
        }
        window?.performDrag(with: event)
        super.informPluginMouseDragged(with: event)
      }
    }
  }

  override func mouseUp(with event: NSEvent) {
    if Logger.isEmitting(.verbose) {
      log("MainWindow mouseUp @ \(event.locationInWindow), isDragging: \(isDragging), resizingSidebar: \(String(describing: sidebars.resizingSidebarSide)), clickCount: \(event.clickCount)", level: .verbose)
    }
    workaroundCursorDefect()
    mousePosRelatedToWindow = nil
    if isDragging {
      // if it's a mouseup after dragging window
      isDragging = false
    } else if sidebars.handleMouseUp(event) {
      // sidebar handled it (resize finish or click-outside-to-dismiss)
    } else {
      if event.clickCount == 2 && event.inAnyOf([titleBarView]) {
        let userDefault = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        if userDefault == "Minimize" {
          window?.performMiniaturize(nil)
        } else if userDefault == "Maximize" {
          window?.performZoom(nil)
        }
        return
      }

      super.mouseUp(with: event)
    }
  }

  override func otherMouseDown(with event: NSEvent) {
    workaroundCursorDefect()
    super.otherMouseDown(with: event)
  }

  override func otherMouseUp(with event: NSEvent) {
    workaroundCursorDefect()
    super.otherMouseUp(with: event)
  }

  /// Workaround for issue #4183, Cursor remains visible after resuming playback with the touchpad using secondary click
  ///
  /// AppKit contains special handling for [rightMouseDown](https://developer.apple.com/documentation/appkit/nsview/event_handling/1806802-rightmousedown) having to do with contextual menus.
  /// Even though the documentation indicates the event will be passed up the responder chain, the event is not being received by the
  /// window controller. We are having to catch the event in the view. Because of that we do not call the super method and instead
  /// return to the view.`
  override func rightMouseDown(with event: NSEvent) {
    workaroundCursorDefect()
    super.rightMouseDown(with: event)
  }

  override func rightMouseUp(with event: NSEvent) {
    workaroundCursorDefect()
    // Right-click always shows the video-scale picker over the video itself, replacing the
    // configurable `rightClickAction` (default: pause) there -- requested directly by the user in
    // place of that default. Areas with their own right-click-adjacent behavior (OSC, sidebars,
    // title bar) and full screen (where window scale doesn't apply) still fall through to the
    // normal handling.
    guard !fsState.isFullscreen, !event.inAnyOf(mouseActionDisabledViews) else {
      super.rightMouseUp(with: event)
      return
    }
    showVideoScaleMenu(with: event)
  }

  /// Builds and shows the video-scale context menu, reusing the same tags/action
  /// (`menuChangeWindowSize(_:)`) as the Window Size menu bar items so the two stay in sync.
  func showVideoScaleMenu(with event: NSEvent, for view: NSView? = nil, includePIP: Bool = true) {
    let menuItems = AppDelegate.shared.menuController!
    let currentScale = player.info.cachedWindowScale
    let menu = NSMenu()
    menu.autoenablesItems = false
    for item in [menuItems.halfSize, menuItems.scale70, menuItems.normalSize,
                 menuItems.scale140, menuItems.scale170, menuItems.doubleSize] {
      guard let item else { continue }
      let sizeMap: [Int: Double] = [0: 0.5, 4: 0.7, 5: 1, 6: 1.3, 7: 1.7, 2: 2]
      let isCurrent = sizeMap[item.tag].map { abs($0 - currentScale) < 0.005 } ?? false
      menu.addItem(withTitle: item.title, action: #selector(menuChangeWindowSize(_:)), target: self,
                   tag: item.tag, stateOn: isCurrent)
    }
    menu.addItem(NSMenuItem.separator())
    if let fitToScreen = menuItems.fitToScreen {
      menu.addItem(withTitle: fitToScreen.title, action: #selector(menuChangeWindowSize(_:)),
                   target: self, tag: fitToScreen.tag)
    }
    if includePIP { menu.addItem(NSMenuItem.separator()) }
    if includePIP, let pictureInPicture = menuItems.pictureInPicture {
      menu.addItem(withTitle: pipStatus == .inPIP ? Constants.String.exitPIP : Constants.String.pip,
                   action: #selector(menuTogglePIP(_:)), target: self,
                   enabled: pictureInPicture.isEnabled)
    }
    NSMenu.popUpContextMenu(menu, with: event, for: view ?? videoView)
  }

  override internal func performMouseAction(_ action: Preference.MouseClickAction) {
    super.performMouseAction(action)
    switch action {
    case .fullscreen:
      toggleWindowFullScreen()
    case .hideOSC:
      hideUIAndCursor()
    case .togglePIP:
      menuTogglePIP(.dummy)
    case .abLoop:
      player.abLoop()
    case .resetSpeed:
      player.setSpeed(1.0)
    default:
      break
    }
  }

  override func scrollWheel(with event: NSEvent) {
    guard !interactiveMode.isActive else { return }
    if !isMomentumScrollingAllowed && !event.momentumPhase.isEmpty {
      // ignore delta caused by abrupt momentum phases
      return
    }
    /**
     reference: https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/EventOverview/HandlingTouchEvents/HandlingTouchEvents.html#//apple_ref/doc/uid/10000060i-CH13

     normal momentum scrolling will be like this:
        phase=Began momentumPhase=None
        phase=Changed momentumPhase=None
        ...
        **phase=Ended** momentumPhase=None
        **phase=None** momentumPhase=None
        phase=None **momentumPhase=Began**

     abnormal momentum scrolling, e.g. after dismissing notification banner quickly like:
        phase=None **momentumPhase=Began/Changed**
     */
    isMomentumScrollingAllowed = event.phase.contains(.ended) || isMouseInWindow // previous
    if event.inAnyOf([playSlider]) && playSlider.isEnabled {
      seekOverride = true
    } else if event.inAnyOf([volumeSlider]) && volumeSlider.isEnabled {
      volumeOverride = true
    } else {
      guard !event.inAnyOf([currentControlBar]) else { return }
    }

    guard !event.inAnyOf(sidebars.mouseActionDisabledViews + [titleBarView])
               || seekOverride || volumeOverride else { return }

    super.scrollWheel(with: event)

    seekOverride = false
    volumeOverride = false
  }

  override func mouseEntered(with event: NSEvent) {
    guard !interactiveMode.isActive else { return }
    guard let obj = event.trackingArea?.userInfo?["obj"] as? Int else {
      log("No data for tracking area", level: .warning)
      return
    }
    mouseExitEnterCount += 1
    if obj == 0 {
      // main window
      isMouseInWindow = true
      showUI()
      updateTimer()
    } else if obj == 1 {
      // slider
      if oscFloatingView.isDragging { return }
      refreshSeekTimeAndThumbnail(from: event)
    }
  }

  override func mouseExited(with event: NSEvent) {
    guard !interactiveMode.isActive else { return }
    guard let obj = event.trackingArea?.userInfo?["obj"] as? Int else {
      log("No data for tracking area", level: .warning)
      return
    }
    mouseExitEnterCount += 1
    if obj == 0 {
      // main window
      isMouseInWindow = false
      if oscFloatingView.isDragging { return }
      destroyTimer()
      hideUI()
      // reset after moved out of window
      isMomentumScrollingAllowed = false
    } else if obj == 1 {
      // slider
      refreshSeekTimeAndThumbnail(from: event)
    }
  }

  override func mouseMoved(with event: NSEvent) {
    guard !interactiveMode.isActive else { return }

    refreshSeekTimeAndThumbnail(from: event)
    if isMouseInWindow {
      showUI()
    }
    // check whether mouse is in osc
    if event.inAnyOf([currentControlBar, titleBarView]) {
      destroyTimer()
    } else {
      updateTimer()
    }
  }

  @objc func handleMagnifyGesture(recognizer: NSMagnificationGestureRecognizer) {
    guard pinchAction != .none else { return }
    guard !interactiveMode.isActive, let window, let screenFrame = NSScreen.main?.visibleFrame else { return }

    switch pinchAction {
    case .none:
      return
    case .fullscreen:
      // enter/exit fullscreen
      if recognizer.state == .began {
        let isEnlarge = recognizer.magnification > 0
        if isEnlarge != fsState.isFullscreen {
          recognizer.state = .recognized
          self.toggleWindowFullScreen()
        }
      }
    case .windowSize:
      if fsState.isFullscreen { return }

      // adjust window size
      if recognizer.state == .began {
        // began
        lastMagnification = recognizer.magnification
        videoView.videoLayer.inLiveResize = true
        frameWhenStartedPinching = window.frame
      } else if recognizer.state == .changed {
        // changed
        let offset = recognizer.magnification - lastMagnification + 1.0;
        let newWidth = window.frame.width * offset
        let newHeight = newWidth / frameWhenStartedPinching.size.aspect

        //Check against max & min threshold
        if newHeight < screenFrame.height && newHeight > AppData.mainWindowMinSize.height && newWidth > AppData.mainWindowMinSize.width {
          let newSize = NSSize(width: newWidth, height: newHeight);
          window.setFrame(frameWhenStartedPinching.centeredResize(to: newSize), display: true)
        }

        lastMagnification = recognizer.magnification
      } else if recognizer.state == .ended {
        updateWindowParametersForMPV()
        videoView.videoLayer.inLiveResize = false
      }
    }
  }

  // MARK: - Window delegate: Open / Close

  /// Displays the window.
  /// - Important: AppKit will refuse to move a window to a different screen before the window has been shown. If the origin
  ///     places the window on a screen other than `window.screen` then
  ///     [showWindow](https://developer.apple.com/documentation/appkit/nswindowcontroller/showwindow(_:))
  ///     will adjust the origin such that the window is within the current screen of the window. This will happen when
  ///     `determineScreenToUse` selects a different screen for the window based on `MainWindowLastPosition`.  To
  ///     workaround the AppKit behavior requires allowing `showWindow` to complete and then resetting the origin to display the
  ///     window on the correct screen. As of macOS Tahoe this AppKit defect has been fixed.
  /// - Parameter sender: The control sending the message; can be `nil`.
  override func showWindow(_ sender: Any?) {
    guard let window else { return }
    startProgressTimer()
    log("Showing window at \(window.frame)")
    let origin = window.frame.origin
    super.showWindow(sender)
    if #unavailable(macOS 26), Preference.bool(for: .enableWrongScreenWorkaround),
       NSScreen.screens.count > 1, window.frame.origin != origin {
      log("NSWindowController.showWindow changed origin from \(origin) to \(window.frame.origin)")
      if player.info.state == .loaded, Preference.bool(for: .fullScreenWhenOpen),
         !fsState.isFullscreen, !player.isInMiniPlayer {
        // PlayerCore.notifyWindowVideoSizeChanged will be toggling the window into full screen
        // mode. Merely resetting the origin works when NSWindow.toggleFullScreen is called.
        log("Resetting window origin to \(origin)")
        window.setFrameOrigin(origin)
      } else {
        // When not immediately toggling into full screen mode resetting the origin will not work
        // unless it is done in another task.
        log("Applying workaround for AppKit using the wrong screen")
        window.alphaValue = 0
        DispatchQueue.main.async {
          self.log("Resetting window origin to \(origin)")
          window.setFrameOrigin(origin)
          window.alphaValue = 1
        }
      }
    }
    resetCollectionBehavior()
    // update buffer indicator view
    bufferIndicatorView.update()
    // start tracking mouse event
    guard let cv = window.contentView else { return }
    if cv.trackingAreas.isEmpty {
      cv.addTrackingArea(NSTrackingArea(rect: cv.bounds,
                                        options: [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                        owner: self, userInfo: ["obj": 0]))
    }
    if playSlider.trackingAreas.isEmpty {
      playSlider.addTrackingArea(NSTrackingArea(rect: playSlider.bounds,
                                                options: [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                                owner: self, userInfo: ["obj": 1]))
    }
    // Track the thumbs on the progress bar representing the A-B loop points and treat them as part
    // of the slider.
    if playSlider.abLoopA.trackingAreas.count <= 1 {
      playSlider.abLoopA.addTrackingArea(NSTrackingArea(rect: playSlider.abLoopA.bounds, options:  [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: ["obj": 1]))
    }
    if playSlider.abLoopB.trackingAreas.count <= 1 {
      playSlider.abLoopB.addTrackingArea(NSTrackingArea(rect: playSlider.abLoopB.bounds, options: [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: ["obj": 1]))
    }

    // update timer
    updateTimer()
    // truncate middle for title
    if let attrTitle = titleTextField?.attributedStringValue.mutableCopy() as? NSMutableAttributedString, attrTitle.length > 0 {
      let p = attrTitle.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as! NSMutableParagraphStyle
      p.lineBreakMode = .byTruncatingMiddle
      attrTitle.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: attrTitle.length))
    }
  }

  func windowWillClose(_ notification: Notification) {
    // Detached full screen's exit path discards the old window outright (see that section's own
    // doc comment) rather than reusing it -- that old, already-hidden, now-content-less window is
    // ALSO a delegate of self, so closing it (during app quit, e.g.) would otherwise re-enter this
    // whole method a second time for a window that was never the active one. Only act on the
    // window that's actually current.
    guard notification.object as? NSWindow === window else { return }
    setTranslucentMode(false)
    progressTimer?.invalidate()
    progressTimer = nil
    shouldApplyInitialWindowSize = true
    // Close PIP
    if pipStatus == .inPIP {
      exitPIP()
    }
    // stop playing
    if case .fullscreen(legacy: true, priorWindowedFrame: _) = fsState {
      restoreDockSettings()
      cameraHousingWindow?.orderOut(self)
      cameraHousingWindow = nil
    }
    player.stop()
    // stop tracking mouse event
    guard let w = self.window, let cv = w.contentView else { return }
    cv.trackingAreas.forEach(cv.removeTrackingArea)
    playSlider.trackingAreas.forEach(playSlider.removeTrackingArea)
    UserDefaults.standard.set(NSStringFromRect(window!.frame), forKey: "MainWindowLastPosition")
    // Reset default visibilities
    thumbnailPeekView.isHidden = true
    timePreviewView.isHidden = true

    player.events.emit(.windowWillClose)
  }

  // MARK: - Window delegate: Full screen

  func customWindowsToEnterFullScreen(for window: NSWindow) -> [NSWindow]? {
    return [window]
  }

  func customWindowsToExitFullScreen(for window: NSWindow) -> [NSWindow]? {
    return [window]
  }

  func window(_ window: NSWindow, startCustomAnimationToEnterFullScreenOn screen: NSScreen, withDuration duration: TimeInterval) {
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = duration
      window.animator().setFrame(screen.frame, display: true, animate: !Preference.bool(for: PK.disableAnimations))
    }, completionHandler: nil)
  }

  func window(_ window: NSWindow, startCustomAnimationToExitFullScreenWithDuration duration: TimeInterval) {
    if NSMenu.menuBarVisible() {
      NSMenu.setMenuBarVisible(false)
    }
    let priorWindowedFrame = fsState.priorWindowedFrame!

    NSAnimationContext.runAnimationGroup({ context in
      context.duration = duration
      window.animator().setFrame(priorWindowedFrame, display: true, animate: !Preference.bool(for: PK.disableAnimations))
    }, completionHandler: nil)

    NSMenu.setMenuBarVisible(true)
  }

  /// The window is about to enter full screen mode.
  ///
  /// The `NSWindowDelegate` method
  /// [windowWillEnterFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowwillenterfullscreen(_:))
  /// is called after the AppKit
  /// [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// method has been called when the window is not in full screen mode. Prepare the window to start transitioning to full screen mode.
  /// - Attention: After altering this method you _must_ update the
  ///     [windowDidFailToEnterFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidfailtoenterfullscreen(_:))
  ///     method which is responsible for reverting changes made by this method should the transition to full screen mode fail.
  /// - Parameter notification: A notification named
  ///     [willEnterFullScreenNotification](https://developer.apple.com/documentation/appkit/nswindow/willenterfullscreennotification).
  func windowWillEnterFullScreen(_ notification: Notification) {
    log("Entering full screen mode")
    // The click-through window and its control panel don't carry over to a full-screen window.
    setTranslucentMode(false)
    // Don't let a width we trusted from before this full-screen cycle bleed into the anchor math
    // after returning -- see the KNOWN ISSUE comment above setWindowScale.
    lastAppliedWindowScaleFrame = nil
    // When playback is paused the display link is stopped in order to avoid wasting energy on
    // needless processing. It must be running while transitioning to full screen mode.
    videoView.displayActive()
    interactiveMode.exit()

    liveText.clearAnalysis()

    // Set the appearance to match the theme so the titlebar matches the theme
    let iinaTheme = Preference.enum(for: .themeMaterial) as Preference.Theme
    window?.appearance = NSAppearance(iinaTheme: iinaTheme)

    // show titlebar
    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: true)
    standardWindowButtons.forEach { $0.alphaValue = 0 }
    titleTextField?.alphaValue = 0

    setWindowFloatingOnTop(false, updateOnTopStatus: false)

    thumbnailPeekView.isHidden = true
    timePreviewView.isHidden = true

    let isLegacyFullScreen = notification.name == .iinaLegacyFullScreen
    fsState.startAnimatingToFullScreen(legacy: isLegacyFullScreen, priorWindowedFrame: window!.frame)
    setWindowToolbar()
    fadeableViews.update()
  }

  /// The window has entered full screen mode.
  ///
  /// The `NSWindowDelegate` method
  /// [windowDidEnterFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidenterfullscreen(_:))
  /// is called after the transition into full screen mode has finished. Finish configuring the window for full screen mode.
  /// - Parameter notification: A notification named
  ///     [didEnterFullScreenNotification](https://developer.apple.com/documentation/appkit/nswindow/didenterfullscreennotification).
  func windowDidEnterFullScreen(_ notification: Notification) {
    log("Entered full screen mode")
    fsState.finishAnimating()

    titleTextField?.alphaValue = 1
    for view in standardWindowButtons {
      view.alphaValue = 1
      view.isHidden = false
    }
    window?.titlebarAppearsTransparent = false

    liveText.requestAnalysis()

    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    forceDraw("entered full screen mode")

    if Preference.bool(for: .blackOutMonitor) {
      blackOutOtherMonitors()
    }
    fadeableViews.update()
    // The timer is stopped if the mouse was over the OSC or title bar. Restart it, or the OSC stays
    // visible until the mouse moves.
    updateTimer()

    if player.info.state == .paused {
      if Preference.bool(for: .playWhenEnteringFullScreen) {
        player.resume()
      } else {
        // When playback is paused the display link is stopped in order to avoid wasting energy on
        // needless processing. It must be running while transitioning to full screen mode. Now that
        // the transition has completed it can be stopped.
        videoView.displayIdle()
      }
    }

    player.touchBarSupport.toggleTouchBarEsc(enteringFullScr: true)

    updateWindowParametersForMPV()

    // Exit PIP if necessary
    if pipStatus == .inPIP {
      exitPIP()
    }

    additionalInfoView.update()
    player.events.emit(.windowFullscreenChanged, data: true)
    NotificationCenter.default.post(name: .iinaFullscreenChanged, object: nil, userInfo: ["enable": true])
  }

  /// Called if the window failed to enter full screen mode.
  ///
  /// The AppKit [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// method can fail. If that happens while transitioning into full screen mode the `NWWindowDelegate` method
  /// [windowDidFailToEnterFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidfailtoenterfullscreen(_:))
  /// is called. When this happens the changes made by `windowWillEnterFullScreen` must be reverted.
  /// - Parameter window: The window that failed to enter to full screen mode.
  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    log("AppKit failed to enter full screen mode! Restoring previous windowed state", level: .warning)
    guard case .animating(let toFullscreen, let legacy, let priorWindowedFrame) = fsState,
            toFullscreen, !legacy else {
      // Must not occur! Represents an error in IINA or AppKit.
      log("Unable to restore windowed state: \(fsState)", level: .error)
      return
    }

    liveText.requestAnalysis()

    // Reset the full screen state to indicate exiting full screen mode so that finishAnimating
    // will correctly set the state to windowed.
    fsState = .animating(toFullscreen: false, legacy: legacy, priorWindowedFrame: priorWindowedFrame)
    fsState.finishAnimating()

    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: false)
    setWindowToolbar()
    fadeableViews.update()
    showUI()
    updateTimer()

    // Gating this on play state only makes sense for the automatic "float on top while playing"
    // feature (alwaysFloatOnTop) -- a paused video should still un-skip restoring the user's own
    // sticky manual on-top preference (isOntop, persisted as rememberedStayOnTop), which isn't
    // play/pause-tied at all. See isOntop's own didSet comment for the same distinction. Without
    // this, a user with alwaysFloatOnTop off would silently lose "stay on top" every time they
    // happened to exit full screen while paused.
    if player.info.state == .playing || !Preference.bool(for: .alwaysFloatOnTop) {
      setWindowFloatingOnTop(isOntop, updateOnTopStatus: false)
    }

    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    forceDraw("failed to enter full screen mode")
  }

  /// The window is about to exit full screen mode.
  ///
  /// The `NSWindowDelegate` method [windowWillExitFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowwillexitfullscreen(_:))
  /// is called after the AppKit
  /// [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// method has been called when the window is in full screen mode. Prepare the window to start transitioning to windowed mode.
  /// - Attention: After altering this method you _must_ update the
  ///     [windowDidFailToExitFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidfailtoexitfullscreen(_:))
  ///     method which is responsible for reverting changes made by this method should the transition to windowed mode fail.
  /// - Parameter notification: A notification named
  ///     [willExitFullScreenNotification](https://developer.apple.com/documentation/appkit/nswindow/willexitfullscreennotification).
  func windowWillExitFullScreen(_ notification: Notification) {
    log("Exiting full screen mode")
    // When playback is paused the display link is stopped in order to avoid wasting energy on
    // needless processing. It must be running while transitioning from full screen mode.
    videoView.displayActive()
    interactiveMode.exit()

    liveText.clearAnalysis()

    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: false)

    thumbnailPeekView.isHidden = true
    timePreviewView.isHidden = true
    additionalInfoView.isHidden = true

    fsState.startAnimatingToWindow()
    fadeableViews.update()
  }

  /// The window has left full screen mode.
  ///
  /// The `NSWindowDelegate` method
  /// [windowDidExitFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidexitfullscreen(_:))
  /// is called after the transition to windowed mode initiated by calling
  /// [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// completes. Finish configuring IINA for windowed mode.
  /// - Important: The following unexpected sequence of calls from AppKit has been encountered:
  ///     - windowWillExitFullScreen
  ///     - windowDidFailToExitFullScreen
  ///     - windowDidExitFullScreen
  ///
  ///     As this AppKit behavior is very hard to trigger it is not entirely clear why is happening. The working assumption is that this
  ///     occurs when the app starts to terminate after failing to exit full screen mode. See issue
  ///     [#5368](https://github.com/iina/iina/issues/5368) for more details.
  /// - Parameter notification: A notification named
  ///     [didExitFullScreenNotification](https://developer.apple.com/documentation/appkit/nswindow/didexitfullscreennotification).
  func windowDidExitFullScreen(_ notification: Notification) {
    log("Exited full screen mode")

    if fsState.isFullscreen {
      // IINA should not be in full screen mode at this point. The fsState should indicate IINA is
      // animating to the windowed state. This happens when AppKit calls windowDidExitFullScreen
      // after having called windowDidFailToExitFullScreen. As we think this is triggered when the
      // app starts terminating we only change fsState to indicate IINA was animating to windowed
      // mode. If this is not done the call to finishAnimating below will trigger a fatal error.
      log("AppKit exited full screen mode without informing IINA", level: .warning)
      fsState.startAnimatingToWindow()
    }

    liveText.requestAnalysis()

    if Preference.bool(for: PK.disableAnimations) {
      // When animation is not used exiting full screen does not restore the previous size of the
      // window. Restore it now.
      window!.setFrame(fsState.priorWindowedFrame!, display: true, animate: false)
    }

    window?.titlebarAppearsTransparent = true

    fsState.finishAnimating()
    setWindowToolbar()
    fadeableViews.update()
    // The restored frame can come back at the wrong scale; correct it once things settle.
    scheduleWindowScaleSettle()

    if Preference.bool(for: .blackOutMonitor) {
      removeBlackWindow()
    }

    if player.info.state == .paused {
      // When playback is paused the display link is stopped in order to avoid wasting energy on
      // needless processing. It must be running while transitioning from full screen mode. Now that
      // the transition has completed it can be stopped.
      videoView.displayIdle()
    }

    player.touchBarSupport.toggleTouchBarEsc(enteringFullScr: false)

    // Must not access mpv while it is asynchronously processing stop and quit commands.
    // See comments in windowWillExitFullScreen for details.
    guard player.info.state.active else { return }
    showUI()
    updateTimer()

    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    // Playback being active normally means the view is already being redrawn continuously, so
    // forceDraw would skip. But immediately after a fullscreen exit the viewport can still be
    // mid-transition when mpv renders its next frame, baking incorrect letterboxing/pillarboxing
    // into that frame; since the video layer just stretches whatever it last rendered on
    // subsequent resizes, that bad frame then persists. Force an unconditional redraw once the
    // layout has settled to guarantee at least one correctly-sized render.
    forceDraw("exited full screen mode", always: true)

    if Preference.bool(for: .pauseWhenLeavingFullScreen) && player.info.state == .playing {
      player.pause()
    }

    // restore ontop status
    // Gating this on play state only makes sense for the automatic "float on top while playing"
    // feature (alwaysFloatOnTop) -- a paused video should still restore the user's own sticky
    // manual on-top preference (isOntop, persisted as rememberedStayOnTop), which isn't play/pause-
    // tied at all. See isOntop's own didSet comment for the same distinction, and this exact case is
    // a confirmed user report: "always on top" going missing "sometimes" after exiting full screen
    // turned out to depend on whether playback happened to be paused at that moment. This especially
    // matters for detached full screen (useDetachedFullScreen), whose exit creates a brand-new
    // window that starts at the OS default .normal level -- unlike native/legacy full screen, there
    // is no other code path that could coincidentally leave the level already correct.
    if player.info.state == .playing || !Preference.bool(for: .alwaysFloatOnTop) {
      setWindowFloatingOnTop(isOntop, updateOnTopStatus: false)
    }

    resetCollectionBehavior()
    updateWindowParametersForMPV()

    player.events.emit(.windowFullscreenChanged, data: false)
    NotificationCenter.default.post(name: .iinaFullscreenChanged, object: nil, userInfo: ["enable": false])
  }

  /// Called if the window failed to exit full screen mode.
  ///
  /// The AppKit [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// method can fail. If that happens while transitioning out of full screen mode the `NWWindowDelegate` method
  /// [windowDidFailToExitFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidfailtoexitfullscreen(_:))
  /// is called. When this happens the changes made by `windowWillExitFullScreen` must be reverted.
  /// - Parameter window: The window that failed to exit to full screen mode.
  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    log("AppKit failed to exit full screen mode! Restoring full screen state", level: .error)
    guard case .animating(let toFullscreen, let legacy, let priorWindowedFrame) = fsState,
            !toFullscreen, !legacy else {
      // Must not occur! Represents an error in IINA or AppKit.
      log("Unable to restore full screen state: \(fsState)", level: .error)
      return
    }

    liveText.requestAnalysis()

    // Reset the full screen state to indicate entering full screen mode so that finishAnimating
    // will correctly set the state to  full screen mode.
    fsState = .animating(toFullscreen: true, legacy: legacy, priorWindowedFrame: priorWindowedFrame)
    fsState.finishAnimating()

    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: true)
    setWindowToolbar()
    fadeableViews.update()
    showUI()
    updateTimer()

    additionalInfoView.update()

    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    forceDraw("failed to exit full screen mode")
  }

  func toggleWindowFullScreen() {
    guard let window = self.window else { fatalError("make sure the window exists before animating") }

    switch fsState {
    case .windowed:
      guard !player.isInMiniPlayer else { return }
      if Preference.bool(for: .useDetachedFullScreen) {
        log("Will enter detached full screen mode")
        self.enterDetachedFullScreen()
      } else if Preference.bool(for: .useLegacyFullScreen) {
        log("Will enter legacy full screen mode")
        self.legacyAnimateToFullscreen()
      } else {
        log("Requesting AppKit enter full screen mode")
        window.toggleFullScreen(self)
      }
    case let .fullscreen(legacy, oldFrame):
      if windowedModeWindow != nil {
        log("Will exit detached full screen mode")
        self.exitDetachedFullScreen()
      } else if legacy {
        log("Will exit legacy full screen mode")
        self.legacyAnimateToWindowed(framePriorToBeingInFullscreen: oldFrame)
      } else {
        log("Requesting AppKit exit full screen mode")
        window.toggleFullScreen(self)
      }
    case let .animating(toFullscreen, legacy, _):
      let legacyAppKit = legacy ? "IINA" : "AppKit"
      let enteringExiting = toFullscreen ? "entering" : "exiting"
      log("""
        \(legacyAppKit) is currently \(enteringExiting) full screen mode, \
        ignoring request to toggle full screen mode
        """)
    }
  }

  private func restoreDockSettings() {
    log("Restoring dock settings")
    NSApp.presentationOptions.remove(.autoHideMenuBar)
    NSApp.presentationOptions.remove(.autoHideDock)
  }

  private func legacyAnimateToWindowed(framePriorToBeingInFullscreen: NSRect) {
    guard let window = self.window else { fatalError("make sure the window exists before animating") }

    // call delegate
    windowWillExitFullScreen(Notification(name: .iinaLegacyFullScreen))
    // stylemask
    window.styleMask.remove(.borderless)
    window.styleMask.insert(.resizable)
    window.styleMask.insert(.titled)
    registerWindowButtonsAsFadeable()
    window.hasShadow = true
    (window as! MainWindow).forceKeyAndMain = false
    window.level = .normal

    restoreDockSettings()
    // restore window frame and aspect ratio
    let videoSize = player.videoSizeForDisplay
    let aspectRatio = NSSize(width: videoSize.0, height: videoSize.1)
    let useAnimation = {
      // Animation causes lagging under the macOS Tahoe beta, so don't allow it for now.
      guard #unavailable(macOS 26) else { return false }
      return !Preference.bool(for: .disableAnimations)
    }()
    if useAnimation {
      // firstly resize to a big frame with same aspect ratio for better visual experience
      let aspectFrame = aspectRatio.shrink(toSize: window.frame.size).centeredRect(in: window.frame)
      window.setFrame(aspectFrame, display: true, animate: false)
    }
    // then animate to the original frame
    window.setFrame(framePriorToBeingInFullscreen, display: true, animate: useAnimation)
    setWindowAspectRatio(aspectRatio)
    cameraHousingWindow?.orderOut(self)
    cameraHousingWindow = nil
    // call delegate
    windowDidExitFullScreen(Notification(name: .iinaLegacyFullScreen))
  }

  /// Set the window frame and if needed view frames to appropriately use the full screen.
  ///
  /// For screens that contain a camera housing views will be adjusted to not use that area of the screen.
  private func setWindowFrameForLegacyFullScreen() {
    guard let window,
          let screen = window.screen ?? NSScreen.main else {return }

    let unusable = screen.cameraHousingHeight ?? 0
    let frame = NSRect(
      x: screen.frame.minX,
      y: screen.frame.minY,
      width: screen.frame.width,
      height: screen.frame.height - unusable,
    )

    let useAnimation = {
      // Animation causes lagging under the macOS Tahoe beta, so don't allow it for now.
      guard #unavailable(macOS 26) else { return false }
      return !Preference.bool(for: .disableAnimations)
    }()

    window.setFrame(frame, display: true, animate: useAnimation)

    if unusable > 0 {
      // Force black background in camera housing. Cannot extend the window frame
      // to cover the area because window background is white in light theme.
      let housingWindow = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: false, screen: screen)
      housingWindow.backgroundColor = .black
      // the level must be exactly .mainMenu, otherwise the main menu will not show
      housingWindow.level = .mainMenu
      let cameraRect = NSRect(
        x: screen.frame.minX,
        y: screen.frame.maxY - unusable,
        width: screen.frame.width,
        height: unusable
      )
      housingWindow.setFrame(cameraRect, display: false)
      housingWindow.orderFront(self)
      self.cameraHousingWindow = housingWindow
    }
  }

  private func legacyAnimateToFullscreen() {
    guard let window = self.window else { fatalError("make sure the window exists before animating") }
    // call delegate
    windowWillEnterFullScreen(Notification(name: .iinaLegacyFullScreen))
    // stylemask
    window.styleMask.insert(.borderless)
    window.styleMask.remove(.resizable)
    window.styleMask.remove(.titled)
    window.hasShadow = false
    (window as! MainWindow).forceKeyAndMain = true
    window.level = .floating

    // cancel aspect ratio
    window.resizeIncrements = NSSize(width: 1, height: 1)
    // auto hide menubar and dock
    NSApp.presentationOptions.insert(.autoHideMenuBar)
    NSApp.presentationOptions.insert(.autoHideDock)
    // set window frame and in some cases content view frame
    setWindowFrameForLegacyFullScreen()

    // The volume slider and the toolbar views in the floating OSC will be detached and not shown in
    // the floating OSC if the window is too narrow. Once in full screen mode there is enough space
    // for the full OSC to be shown. Sometimes, but not always, the subview holding the pause/resume
    // and left/right buttons will not be centered after the OSC expands to full size. Forcing
    // layout corrects this. See issue #5244.
    if oscPosition == .floating {
      oscPlayControlView.needsLayout = true
    }

    // call delegate
    windowDidEnterFullScreen(Notification(name: .iinaLegacyFullScreen))
  }

  // MARK: - Detached full screen

  /// Opt-in workaround (`Preference.Key.useDetachedFullScreen`) for the AppKit bug documented
  /// above `setWindowScale`: a window's frame gets stuck after ANY style-mask-changing full-screen
  /// transition -- confirmed this applies even to our own "legacy" full screen, which only ever
  /// toggles `.titled`/`.borderless` on a single window and never touches the native `.fullScreen`
  /// flag or calls `toggleFullScreen()` at all.
  ///
  /// An earlier attempt used a disposable window only for the FULL-SCREEN side, then switched back
  /// to reusing the ORIGINAL windowed `NSWindow` instance on exit -- that still got poisoned with
  /// the identical `'NSWindow-current-width'` AppKit-private constraint (confirmed live via lldb),
  /// even though that window never itself went through a style-mask change; the current working
  /// theory is that's triggered by something in the shared enter/exit delegate methods this reuses
  /// (`NSApp.presentationOptions`, or some other side effect), not exclusively by a real transition
  /// on that specific window.
  ///
  /// This version never reuses ANY window instance across a windowed<->full-screen transition:
  /// every entry creates a fresh borderless `FullScreenWindow`, and every exit creates a fresh,
  /// ordinary bordered window from scratch, discarding whichever window was current. No window
  /// object here ever has its own style mask changed, and none of them are ever reused a second
  /// time for a different state -- so the specific condition that triggers the AppKit poisoning
  /// (confirmed above to require only ONE prior full-screen-adjacent transition on the SAME window)
  /// never has a chance to occur for any window this feature creates.
  private var windowedModeWindow: NSWindow?
  /// The frame of the screen detached full screen was entered on. Drift is corrected back to this,
  /// not to whatever screen the drifted window is on now, which may be a different monitor.
  private var detachedFullScreenFrame: NSRect?
  /// Remembers the OSC position before it was temporarily forced to `.bottom` (only set if it was
  /// `.top`), so it can be restored on exit -- `.top` OSC lives inside titleBarView, which isn't
  /// moved into the full-screen window at all.
  private var oscPositionToRestoreAfterDetachedFullScreen: Preference.OSCPosition?
  /// Set once a fresh `newWindow` (see exitDetachedFullScreen) becomes current -- that window never
  /// gets `NSWindow.aspectRatio` set (see the doc comment where it's created for why), so it needs
  /// `windowWillResize` to enforce the same "preserve the video's aspect ratio during a live drag"
  /// behavior manually instead of relying on AppKit's own native mechanism for it.
  private var windowNeedsManualAspectRatioLock = false

  private func enterDetachedFullScreen() {
    guard let mainWindow = self.window, windowedModeWindow == nil, !player.isInMiniPlayer else { return }

    // call delegate -- captures mainWindow.frame as fsState.priorWindowedFrame while it's still
    // the current (untouched) window
    windowWillEnterFullScreen(Notification(name: .iinaLegacyFullScreen))

    let screen = mainWindow.screen ?? NSScreen.main!
    detachedFullScreenFrame = screen.frame
    log("Entering detached full screen on \(screen.localizedName) at \(screen.frame)")
    let fullScreenWindow = FullScreenWindow(screen: screen)
    fullScreenWindow.delegate = self

    guard let targetView = fullScreenWindow.contentView else {
      log("enterDetachedFullScreen: FullScreenWindow has no contentView, aborting", level: .error)
      return
    }
    // Match showWindow's initial tracking-area setup, since this is a fresh content view that
    // never went through that one-time setup.
    targetView.addTrackingArea(NSTrackingArea(
      rect: targetView.bounds,
      options: [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
      owner: self, userInfo: ["obj": 0]))

    // Plain frame + autoresizing mask, deliberately NOT Auto Layout constraints -- matches how
    // VLC's own macOS full-screen window (confirmed by reading VLC's source) reparents its video
    // view, and avoids the separate cascade of constraint-survival bugs Auto-Layout-based
    // reparenting caused in an earlier attempt.
    videoViewContainer.removeFromSuperview()
    videoViewContainer.translatesAutoresizingMaskIntoConstraints = true
    targetView.addSubview(videoViewContainer)
    videoViewContainer.frame = targetView.bounds
    videoViewContainer.autoresizingMask = [.width, .height]

    // The OSC/OSD, unlike videoViewContainer, keep their own Auto-Layout-based positioning (they're
    // small overlay views, not the thing this window exists to avoid poisoning) -- this is safe
    // specifically because videoViewContainer's autoresizing mask still generates the synthetic
    // constraints AppKit needs to relate a constraint-based sibling to it.
    if oscPosition == .top {
      oscPositionToRestoreAfterDetachedFullScreen = .top
      setupOnScreenController(withPosition: .bottom)
    }
    switch oscPosition {
    case .floating:
      // xConstraint/yConstraint don't survive this reparent (videoViewContainer already moved to
      // targetView above, so by the time oscFloatingView itself moves, AppKit has silently dropped
      // them -- see setupConstraints()'s own doc comment) -- rebuild them fresh, then recompute the
      // actual position against the new (much wider) videoViewContainer size, forcing a layout pass
      // first so that size is actually resolved before reading it.
      oscFloatingView.removeFromSuperview()
      targetView.addSubview(oscFloatingView)
      oscFloatingView.setupConstraints()
      targetView.layoutSubtreeIfNeeded()
      oscFloatingView.updatePosition()
    case .bottom:
      oscBottomView.removeFromSuperview()
      targetView.addSubview(oscBottomView)
      oscBottomView.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        oscBottomView.leadingAnchor.constraint(equalTo: targetView.leadingAnchor),
        oscBottomView.trailingAnchor.constraint(equalTo: targetView.trailingAnchor),
      ])
      oscBottomView.updateVerticalConstraint(isDisplaying: true)
    case .top:
      break // switched to .bottom above before this point
    }

    // osdView's original constraints (see windowDidLoad) pin its leading edge past the leading
    // sidebar (left-aligned even in windowed mode, by original design) -- reparent it centered
    // instead, matching the same request confirmed earlier this session. Sidebars aren't present in
    // this window at all (only video + OSC + OSD are moved), so there's nothing to be relative to.
    osdView.removeFromSuperview()
    targetView.addSubview(osdView)
    osdView.translatesAutoresizingMaskIntoConstraints = false
    osdView.padding(.top(8), .leading(greaterThan: 8), .trailing(greaterThan: 8), .bottom(greaterThan: 8), from: targetView)
    osdView.center(.x, with: targetView)

    windowedModeWindow = mainWindow
    self.window = fullScreenWindow
    mainWindow.orderOut(nil)
    fullScreenWindow.makeKeyAndOrderFront(nil)
    NSApp.presentationOptions.insert([.autoHideMenuBar, .autoHideDock])

    // call delegate
    windowDidEnterFullScreen(Notification(name: .iinaLegacyFullScreen))
  }

  private func exitDetachedFullScreen() {
    guard let fullScreenWindow = self.window, let oldWindow = windowedModeWindow else { return }

    // call delegate
    windowWillExitFullScreen(Notification(name: .iinaLegacyFullScreen))

    let priorFrame = fsState.priorWindowedFrame ?? oldWindow.frame

    // A fresh, ordinary bordered window every time -- see this section's own doc comment above for
    // why never reusing `oldWindow` here is the point of this whole approach. Style mask matches
    // what windowDidLoad() sets up for the original window at app launch.
    let newWindow = MainWindow(contentRect: priorFrame,
                                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
    newWindow.isReleasedWhenClosed = false
    newWindow.delegate = self
    newWindow.title = oldWindow.title
    newWindow.minSize = oldWindow.minSize
    // Deliberately NOT copying oldWindow.aspectRatio -- confirmed by direct testing (removing both
    // this and minSize together stopped the crash; this doc comment records the follow-up isolation
    // test) that setting NSWindow.aspectRatio on this fresh window is what crashes AppKit internally
    // (EXC_BREAKPOINT inside -[NSWindow _adjustNeedsDisplayRegionForNewFrame:]) the next time
    // NSApp.presentationOptions changes and AppKit re-adjusts every window's frame for the screen.
    // Root cause not fully understood beyond that isolation -- possibly a degenerate aspect-ratio-
    // preserving frame computation when the visible screen frame changes out from under a window
    // with .aspectRatio set. windowWillResize enforces the same behavior manually instead (see
    // windowNeedsManualAspectRatioLock's own doc comment).
    windowNeedsManualAspectRatioLock = true

    guard let targetView = newWindow.contentView else {
      log("exitDetachedFullScreen: new window has no contentView, aborting", level: .error)
      return
    }

    // Swap self.window to the new window BEFORE anything below that implicitly reads self.window
    // (setupVideoContainerConstraints() does) -- otherwise it builds constraints against the wrong
    // (still-current, about-to-be-discarded) full-screen window's contentView.
    self.window = newWindow
    windowedModeWindow = nil
    detachedFullScreenFrame = nil

    videoViewContainer.removeFromSuperview()
    targetView.addSubview(videoViewContainer, positioned: .below, relativeTo: nil)
    videoViewContainer.translatesAutoresizingMaskIntoConstraints = false
    // Restores the user's actual edgeToEdgeVideo/dockedControlBarAndTitlebar/sidebar layout
    // preferences, unlike the always-edge-to-edge plain frame used while entering above.
    //
    // NOTE: with dockedControlBarAndTitlebar=true or edgeToEdgeVideo=false (neither is this app's
    // default), this would relate videoViewContainer to titleBarView/the sidebars -- views that
    // never move into newWindow at all (only video + OSC + OSD do) -- producing an invalid cross-
    // window constraint. Not hit under the default edgeToEdgeVideo=true config this was tested
    // against; a known limitation of this pass, not yet fixed.
    setupVideoContainerConstraints()

    // Mirrors enterDetachedFullScreen: rebuild fresh, don't assume anything survived the reparent.
    switch oscPosition {
    case .floating:
      oscFloatingView.removeFromSuperview()
      targetView.addSubview(oscFloatingView)
      oscFloatingView.setupConstraints()
      targetView.layoutSubtreeIfNeeded()
      oscFloatingView.updatePosition()
    case .bottom:
      oscBottomView.removeFromSuperview()
      targetView.addSubview(oscBottomView)
      oscBottomView.translatesAutoresizingMaskIntoConstraints = false
      oscBottomView.padding(.horizontal)
      oscBottomView.updateVerticalConstraint(isDisplaying: true)
    case .top:
      break
    }

    // titleBarView never moved during enterDetachedFullScreen (it stays behind on oldWindow, which
    // is about to be closed) -- reparent it into newWindow the same way videoViewContainer/OSC are
    // above. windowWillExitFullScreen already called titleBarView.update(...) once, but too early
    // (titleBarView was still on oldWindow at that point, so its internal vertical constraint bound
    // to the wrong superview) -- call it again now that the superview is actually newWindow. Missing
    // this reparent entirely is exactly what a user report caught: the custom titlebar (and its
    // accessory buttons, e.g. the on-top pin icon) simply never appeared again after the first
    // detached-full-screen exit.
    titleBarView.removeFromSuperview()
    targetView.addSubview(titleBarView)
    titleBarView.padding(.horizontal)
    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: false)

    // Can't restore osdView's ORIGINAL windowed-mode constraints here (relative to titleBarView/the
    // leading sidebar) -- neither ever moves into newWindow (only video + OSC + OSD do, per this
    // section's scope), so referencing them would be exactly the kind of invalid cross-window
    // constraint this whole feature exists to avoid creating. newWindow also has no custom titlebar
    // overlay at all (just native OS chrome from its .titled style mask), so "aligned under the
    // titlebar" doesn't have anything to mean here anyway -- use the same centered-near-top
    // treatment as the full-screen side instead, consistently, in both states.
    osdView.removeFromSuperview()
    targetView.addSubview(osdView)
    osdView.translatesAutoresizingMaskIntoConstraints = false
    osdView.padding(.top(8), .leading(greaterThan: 8), .trailing(greaterThan: 8), .bottom(greaterThan: 8), from: targetView)
    osdView.center(.x, with: targetView)

    newWindow.setFrame(priorFrame, display: false)
    // showWindow(_:), not a plain makeKeyAndOrderFront -- the override sets up cv's mouse-tracking
    // area (needed for the OSC to respond to mouse movement/interaction at all), among other
    // one-time-per-window setup. Confirmed directly via a live user report: without it, the OSC
    // never appeared in this fresh window no matter how the user interacted with it.
    self.showWindow(nil)
    oldWindow.orderOut(nil)

    if let restorePosition = oscPositionToRestoreAfterDetachedFullScreen {
      setupOnScreenController(withPosition: restorePosition)
      oscPositionToRestoreAfterDetachedFullScreen = nil
    }

    // NSApp.presentationOptions.remove(...) internally enumerates every one of the app's windows
    // and adjusts each one's frame for the restored screen layout -- confirmed via a real crash log
    // (EXC_BREAKPOINT inside -[NSWindow _adjustNeedsDisplayRegionForNewFrame:], reached through
    // _setPresentationOptions: -> -[NSApplication enumerateWindowsWithOptions:usingBlock:]). The
    // actual cause: fullScreenWindow was only ever `orderOut`, never `close`d -- ordering out does
    // NOT unregister a window from NSApp.windows, only close() does. Nothing here kept a strong
    // reference to it beyond this function's own local variable, so once this function returned,
    // ARC could deallocate it while AppKit's window list still held (what was) a pointer to it --
    // exactly the kind of dangling reference the enumeration above would trip on. Deferring only
    // changed *when* the crash happened (confirmed: identical crash site either way), which is why
    // it's the real fix here, not the deferral itself. Explicitly closing both discarded windows
    // (isReleasedWhenClosed = false on both, so this unregisters them without deallocating early)
    // before touching presentationOptions removes the dangling reference before anything can trip
    // over it.
    fullScreenWindow.close()
    oldWindow.close()
    NSApp.presentationOptions.remove([.autoHideMenuBar, .autoHideDock])

    // call delegate
    windowDidExitFullScreen(Notification(name: .iinaLegacyFullScreen))
  }

  /// `FullScreenWindow` should never move or resize away from its screen's full bounds while
  /// detached full screen is active -- there's no titlebar or other UI to deliberately drag/resize
  /// it, so any drift can only come from something external. Confirmed via a live `lldb` capture
  /// (breakpoints on `-[NSWindow setFrame:display:]`/`_setFrameCommon:display:fromServer:`): a
  /// window-management tool watching `kAXWindowCreatedNotification` can reposition/resize this
  /// window via the Accessibility API moments after it's created, before it's had a chance to be
  /// recognized and excluded by that tool's own "don't touch this app" logic. Rather than depend on
  /// every such tool getting that right, self-correct on our own side: called from `windowDidMove`/
  /// `windowDidResize`, both of which fire for an externally-driven `setFrame:` exactly as they
  /// would for one of our own, giving this a reliable hook to snap straight back.
  private func correctDetachedFullScreenFrameIfNeeded() {
    guard windowedModeWindow != nil, let window else { return }
    // The screen full screen started on, unless it has since been disconnected.
    let original = detachedFullScreenFrame.flatMap { frame in NSScreen.screens.contains { $0.frame == frame } ? frame : nil }
    let expected = original ?? window.screen?.frame ?? NSScreen.main?.frame ?? window.frame
    if window.frame != expected {
      log("Detached full screen window frame drifted to \(window.frame), correcting back to \(expected)", level: .warning)
      window.setFrame(expected, display: true)
    }
  }

  // MARK: - Window delegate: Size

  func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
    guard loaded, let window else { return frameSize }
    // disable resizing in interactive mode, little benefit but complicates the layout logic
    if interactiveMode.isActive {
      return window.frame.size
    }
    if !window.inLiveResize {
      liveText.clearAnalysis()
    }

    // Normally AppKit's own native window.aspectRatio has already constrained frameSize to the
    // correct aspect before this delegate method ever sees it -- windowNeedsManualAspectRatioLock
    // is only set for a detached-full-screen exit's fresh `newWindow`, which never gets
    // window.aspectRatio set at all (see where it's created for why), so that never happens for it.
    // Enforce the same "preserve the video's aspect ratio during a live drag" behavior manually here
    // instead for that one case, without ever touching the native property.
    var effectiveAspectRatio = currentWindowAspectRatio
    if windowNeedsManualAspectRatioLock && !Preference.unlockWindowAspectRatio {
      let (videoWidth, videoHeight) = player.videoSizeForDisplay
      if videoWidth > 0 && videoHeight > 0 {
        effectiveAspectRatio = NSSize(width: videoWidth, height: videoHeight)
      }
    }

    if frameSize.height <= AppData.mainWindowMinSize.height || frameSize.width <= AppData.mainWindowMinSize.width {
      return effectiveAspectRatio.grow(toSize: AppData.mainWindowMinSize)
    }

    if windowNeedsManualAspectRatioLock && !Preference.unlockWindowAspectRatio && effectiveAspectRatio.width > 0 && effectiveAspectRatio.height > 0 {
      let aspect = effectiveAspectRatio.width / effectiveAspectRatio.height
      let currentSize = window.frame.size
      let widthChanged = abs(frameSize.width - currentSize.width) > 0.5
      let heightChanged = abs(frameSize.height - currentSize.height) > 0.5
      if heightChanged && !widthChanged {
        // Only the height edge is being dragged -- derive width from it.
        return NSSize(width: frameSize.height * aspect, height: frameSize.height)
      } else {
        // Width edge, or a corner (both changed) -- derive height from width either way.
        return NSSize(width: frameSize.width, height: frameSize.width / aspect)
      }
    }

    return frameSize
  }

  func windowDidResize(_ notification: Notification) {
    guard loaded, let window else { return }
    correctDetachedFullScreenFrameIfNeeded()
    repositionTranslucentPanel()
    if !window.inLiveResize {
      liveText.requestAnalysis()
    }

    // update control bar position
    if oscPosition == .floating {
      oscFloatingView.updatePosition()
    }

    // Detach the views in oscFloatingTopView manually on macOS 11 only; as it will cause freeze
    if isMacOS11 && oscPosition == .floating {
      guard let maxWidth = [oscVolumeView, oscToolbarView].compactMap({ $0?.frame.width }).max() else {
        return
      }

      // window - 10 - controlBarFloating
      // controlBarFloating - 12 - oscFloatingTopView
      let margin: CGFloat = (10 + 12) * 2
      let hide = (window.frame.width
                    - oscPlayControlView.frame.width
                    - maxWidth*2
                    - margin) < 0

      let views = oscFloatingView.oscTopView.views
      let toolbarRowViews = oscFloatingView.oscToolbarRowView.views
      if hide {
        if views.contains(oscVolumeView)
            && toolbarRowViews.contains(oscToolbarView) {
          oscFloatingView.oscTopView.removeView(oscVolumeView)
          oscFloatingView.oscToolbarRowView.removeView(oscToolbarView)
        }
      } else {
        if !views.contains(oscVolumeView)
            && !toolbarRowViews.contains(oscToolbarView) {
          oscFloatingView.oscTopView.addView(oscVolumeView, in: .leading)
          oscFloatingView.oscToolbarRowView.addView(oscToolbarView, in: .trailing)
        }
      }
    }

    player.events.emit(.windowResized, data: window.frame)
  }

  func windowWillStartLiveResize(_ notification: Notification) {
    videoView.videoLayer.inLiveResize = true
    liveText.clearAnalysis()
  }

  // resize framebuffer in videoView after resizing.
  func windowDidEndLiveResize(_ notification: Notification) {
    // Must not access mpv while it is asynchronously processing stop and quit commands.
    // See comments in windowWillExitFullScreen for details.
    guard player.info.state.active else { return }
    videoView.videoLayer.inLiveResize = false
    saveLastWindowFrame()
    updateWindowParametersForMPV()
    player.sendOSD(.windowScale(player.info.cachedWindowScale))
    liveText.requestAnalysis()
  }

  func windowDidChangeBackingProperties(_ notification: Notification) {
    if let oldScale = (notification.userInfo?[NSWindow.oldScaleFactorUserInfoKey] as? NSNumber)?.doubleValue,
      oldScale != Double(window!.backingScaleFactor) {
      videoView.videoLayer.contentsScale = window!.backingScaleFactor
    }
  }

  override func windowDidChangeScreen(_ notification: Notification) {
    super.windowDidChangeScreen(notification)

    player.events.emit(.windowScreenChanged)
  }

  // MARK: - Window delegate: Activeness status
  func windowDidMove(_ notification: Notification) {
    guard loaded, let window else { return }
    correctDetachedFullScreenFrameIfNeeded()
    repositionTranslucentPanel()
    saveLastWindowFrame()
    player.events.emit(.windowMoved, data: window.frame)
  }

  func windowDidBecomeKey(_ notification: Notification) {
    window!.makeFirstResponder(window!)
    if Preference.bool(for: .pauseWhenInactive) && isPausedDueToInactive {
      player.resume()
      isPausedDueToInactive = false
    }
  }

  func windowDidResignKey(_ notification: Notification) {
    // keyWindow is nil: The whole app is inactive
    // keyWindow is another MainWindow: Switched to another video window
    if NSApp.keyWindow == nil ||
      (NSApp.keyWindow?.windowController is MainWindowController ||
        (NSApp.keyWindow?.windowController is MiniPlayerWindowController && NSApp.keyWindow?.windowController != player.miniPlayer)) {
      if Preference.bool(for: .pauseWhenInactive), player.info.state == .playing {
        player.pause()
        isPausedDueToInactive = true
      }
    }
  }

  override func windowDidBecomeMain(_ notification: Notification) {
    super.windowDidBecomeMain(notification)

    if fsState.isFullscreen && Preference.bool(for: .blackOutMonitor) {
      blackOutOtherMonitors()
    }
    player.events.emit(.windowMainStatusChanged, data: true)
  }

  override func windowDidResignMain(_ notification: Notification) {
    super.windowDidResignMain(notification)
    if Preference.bool(for: .blackOutMonitor) {
      removeBlackWindow()
    }
    player.events.emit(.windowMainStatusChanged, data: false)
  }

  func windowWillMiniaturize(_ notification: Notification) {
    if Preference.bool(for: .pauseWhenMinimized), player.info.state == .playing {
      isPausedDueToMiniaturization = true
      player.pause()
    }
  }

  func windowDidMiniaturize(_ notification: Notification) {
    if Preference.bool(for: .togglePipByMinimizingWindow) && (!Preference.bool(for: .togglePipByMinimizingWindowForVideoOnly) ||  player.info.isAudio == .notAudio) && !isWindowMiniaturizedDueToPip {
      enterPIP()
    }
    player.events.emit(.windowMiniaturized)
  }

  func windowDidDeminiaturize(_ notification: Notification) {
    if Preference.bool(for: .pauseWhenMinimized) && isPausedDueToMiniaturization {
      player.resume()
      isPausedDueToMiniaturization = false
    }
    if Preference.bool(for: .togglePipByMinimizingWindow) && (!Preference.bool(for: .togglePipByMinimizingWindowForVideoOnly) ||  player.info.isAudio == .notAudio) && !isWindowMiniaturizedDueToPip {
      exitPIP()
    }
    player.events.emit(.windowDeminiaturized)
  }

  // MARK: - UI: Show / Hide

  @objc func hideUIAndCursor() {
    // don't hide UI when dragging control bar
    if oscFloatingView.isDragging { return }
    hideUI()
    NSCursor.setHiddenUntilMouseMoves(true)
  }

  func hideUI(force: Bool = false) {
    // Don't hide UI when in PIP
    guard pipStatus == .notInPIP || animationState == .hidden else {
      return
    }
    // Don't hide UI when auto hide control bar is disabled
    guard force || Preference.bool(for: .enableControlBarAutoHide) else { return }

    animationState = .willHide
    player.refreshSyncUITimer()
    fadeableViews.forEach { (v) in
      v.isHidden = false
    }
    NSAnimationContext.runAnimationGroup({ (context) in
      context.duration = AccessibilityPreferences.adjustedDuration(UIAnimationDuration)
      fadeableViews.forEach { (v) in
        v.animator().alphaValue = 0
      }
      if !self.fsState.isFullscreen {
        titleTextField?.animator().alphaValue = 0
      }
    }) {
      // if no interrupt then hide animation
      if self.animationState == .willHide {
        self.fadeableViews.forEach { (v) in
          if let btn = v as? NSButton, self.standardWindowButtons.contains(btn) {
            v.alphaValue = 1e-100
          } else {
            v.isHidden = true
          }
        }
        self.animationState = .hidden
      }
    }
  }

  func showUI() {
    if player.disableUI { return }
    guard !liveText.isActive, !interactiveMode.isActive else { return }
    animationState = .willShow
    fadeableViews.forEach { (v) in
      v.isHidden = false
    }
    // The OSC may not have been updated while it was hidden to avoid wasting energy. Make sure it
    // is up to date.
    player.refreshSyncUITimer()
    standardWindowButtons.forEach { $0.isEnabled = true }
    NSAnimationContext.runAnimationGroup({ (context) in
      context.duration = AccessibilityPreferences.adjustedDuration(UIAnimationDuration)
      fadeableViews.forEach { (v) in
        v.animator().alphaValue = 1
      }
      if !fsState.isFullscreen {
        titleTextField?.animator().alphaValue = 1
      }
    }) {
      // if no interrupt then hide animation
      if self.animationState == .willShow {
        self.animationState = .shown
      }
    }
  }

  // MARK: - UI: Show / Hide Timer

  func updateTimer() {
    destroyTimer()
    createTimer()
  }

  private func destroyTimer() {
    // if timer exist, destroy first
    if hideControlTimer != nil {
      hideControlTimer!.invalidate()
      hideControlTimer = nil
    }
  }

  private func createTimer() {
    // create new timer
    let timeout = Preference.float(for: .controlBarAutoHideTimeout)
    hideControlTimer = Timer.scheduledTimer(timeInterval: TimeInterval(timeout), target: self, selector: #selector(self.hideUIAndCursor), userInfo: nil, repeats: false)
  }

  // MARK: - UI: Title

  @objc
  override func updateTitle() {
    if player.info.isNetworkResource {
      window?.representedURL = nil
      window?.title = player.getMediaTitle()
    } else {
      window?.representedURL = player.info.currentURL
      // Workaround for issue #3543, IINA crashes reporting:
      // NSInvalidArgumentException [NSNextStepFrame _displayName]: unrecognized selector
      // When running on an M1 under Big Sur and using legacy full screen.
      //
      // Changes in Big Sur broke the legacy full screen feature. The MainWindowController method
      // legacyAnimateToFullscreen had to be changed to get this feature working again. Under
      // Big Sur that method now calls "window.styleMask.remove(.titled)". Removing titled from the
      // style mask causes the AppKit method NSWindow.setTitleWithRepresentedFilename to trigger the
      // exception listed above. This appears to be a defect in the Cocoa framework. The window's
      // title can still be set directly without triggering the exception. The problem seems to be
      // isolated to the setTitleWithRepresentedFilename method, possibly only when running on an
      // Apple Silicon based Mac. Based on the Apple documentation setTitleWithRepresentedFilename
      // appears to be a convenience method. As a workaround for the issue directly set the window
      // title.
      //
      // This problem has been reported to Apple as:
      // "setTitleWithRepresentedFilename throws NSInvalidArgumentException: NSNextStepFrame _displayName"
      // Feedback number FB9789129
      if Preference.bool(for: .useLegacyFullScreen) {
        window?.title = player.info.currentURL?.lastPathComponent ?? ""
      } else {
        window?.setTitleWithRepresentedFilename(player.info.currentURL?.path ?? "")
      }
    }
    titleBarView?.updateTitle()

    // Sometimes the doc icon may not be available, eg. when opened an online video.
    // We should try to add it every time when window title changed.
    if let docIcon = window?.standardWindowButton(.documentIconButton) {
      fadeableViews.add(docIcon) { [unowned self] in
        fsState == .windowed ? .auto : .alwaysShown
      }
    }
  }

  // MARK: - UI: OSD

  /// Show a message in the on screen display.
  /// - Parameters:
  ///   - message: The `OSDMessage` to display.
  ///   - autoHide: If `true` (the default) the message will be hidden after a timeout.
  ///   - forcedTimeout: Timeout after which the message will be hidden (overrides user configured timeout).
  ///   - accessoryView: Custom view to display (if not supplied normal OSD views are used).
  ///   - context: Additional information associated with the message.
  /// - Attention: Do not call `displayOSD` directly, call `PlayerCore.sendOSD` instead.
  /// - Important: As per Apple's [Internationalization and Localization Guide](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPInternational/SupportingRight-To-LeftLanguages/SupportingRight-To-LeftLanguages.html)
  ///     timeline indicators should not flip in a right-to-left language. Thus OSD messages referencing a position within the video
  ///     must always use a left to right layout.
  func displayOSD(_ message: OSDMessage, autoHide: Bool = true, forcedTimeout: Float? = nil, accessoryView: NSView? = nil, context: Any? = nil) {
    guard player.displayOSD || message.alwaysEnabled, !isShowingPersistentOSD else { return }

    if hideOSDTimer != nil {
      hideOSDTimer!.invalidate()
      hideOSDTimer = nil
    }
    if osdAnimationState != .shown {
      osdAnimationState = .shown  /// set this before calling `refreshSyncUITimer()`
      player.refreshSyncUITimer()
    } else {
      osdAnimationState = .shown
    }

    osdView.updateViews(fromMessage: message, player: player)

    osdView.alphaValue = 1
    osdView.isHidden = false
    osdView.layoutSubtreeIfNeeded()

    if let accessoryView {
      isShowingPersistentOSD = true
      if context != nil {
        osdContext = context
      }

      let heightConstraint = NSLayoutConstraint(item: accessoryView, attribute: .height, relatedBy: .greaterThanOrEqual, toItem: nil, attribute: .notAnAttribute, multiplier: 1, constant: 300)
      heightConstraint.priority = .defaultLow
      heightConstraint.isActive = true

      osdView.addAccessoryView(accessoryView)

      // enlarge window if too small
      let winFrame = window!.frame
      var newFrame = winFrame
      if (winFrame.height < 300) {
        newFrame = winFrame.centeredResize(to: winFrame.size.satisfyMinSizeWithSameAspectRatio(NSSize(width: 500, height: 300)))
      }

      accessoryView.wantsLayer = true
      accessoryView.layer?.opacity = 0

      NSAnimationContext.runAnimationGroup({ context in
        context.duration = AccessibilityPreferences.adjustedDuration(0.3)
        context.allowsImplicitAnimation = true
        window!.setFrame(newFrame, display: true)
        osdView.layoutSubtreeIfNeeded()
      }, completionHandler: {
        accessoryView.layer?.opacity = 1
      })
    }

    if autoHide {
      let timeout = forcedTimeout ?? Preference.float(for: .osdAutoHideTimeout)
      hideOSDTimer = Timer.scheduledTimer(timeInterval: TimeInterval(timeout), target: self, selector: #selector(self.hideOSD), userInfo: nil, repeats: false)
    }
  }

  @objc
  func hideOSD() {
    NSAnimationContext.runAnimationGroup({ (context) in
      self.osdAnimationState = .willHide
      context.duration = OSDAnimationDuration
      osdView.animator().alphaValue = 0
    }) {
      if self.osdAnimationState == .willHide {
        self.osdAnimationState = .hidden
        self.osdView.isHidden = true
        self.osdView.removeAccessoryView()
      }
    }
    isShowingPersistentOSD = false
    osdContext = nil
    player.refreshSyncUITimer()
  }

  // MARK: - UI: Interactive mode

  /// This will either show & position, or hide, as appropriate, `thumbnailPeekView` and/or `timePreviewView`.
  private func refreshSeekTimeAndThumbnail(from event: NSEvent) {
    let isCoveredByOSD = !osdView.isHidden && event.inAnyOf([osdView])
    let isCoveredBySidebar = sidebars.isEventCoveringVisibleSidebar(event)
    // The OSC is hidden in translucent mode, so its (invisible) slider must not show previews.
    if !isTranslucentMode, !playSlider.isHidden && event.inAnyOf([playSlider]), !isCoveredByOSD, !isCoveredBySidebar {
      updateTimePreviewAndThumbnail(event.locationInWindow)
    } else {
      thumbnailPeekView.isHidden = true
      timePreviewView.isHidden = true
    }
  }

  /// Determine if the thumbnail preview can be shown above the progress bar in the on screen controller..
  ///
  /// Normally the OSC's thumbnail preview is shown above the time preview. This is the preferred location. However the
  /// thumbnail preview extends beyond the frame of the OSC. If the OSC is near the top of the window this could result
  /// in the thumbnail extending outside of the window resulting in clipping. This method checks if there is room for the
  /// thumbnail to fully fit in the window. Otherwise the thumbnail must be displayed below the OSC's progress bar.
  /// - Parameters:
  ///   - timePreviewYPos: The y-coordinate of the time preview `TextField`.
  ///   - thumbnailHeight: The height of the thumbnail.
  /// - Returns: `true` if the thumbnail can be shown above the slider, `false` otherwise.
  private func canShowThumbnailAbove(timePreviewYPos: Double, thumbnailHeight: Double) -> Bool {
    guard oscPosition != .bottom else { return true }
    guard oscPosition != .top else { return false }
    // The layout preference for the on screen controller is set to the default floating layout.
    // Must insure the top of the thumbnail would be below the top of the window.
    let topOfThumbnail = timePreviewYPos + timePreviewView.frame.height + thumbnailHeight
    // Normally the height of the usable area of the window can be obtained from the content
    // layout. But when the legacy full screen preference is enabled the layout height may be
    // larger than the content view if the display contains a camera housing. Use the lower of
    // the two heights.
    let windowContentHeight = min(window!.contentLayoutRect.height, window!.contentView!.frame.height)
    return topOfThumbnail <= windowContentHeight
  }

  // MARK: - UI: Window size / aspect

  private var currentWindowAspectRatio: NSSize {
    guard let window else { return .zero }
    return Preference.unlockWindowAspectRatio ? window.frame.size : window.aspectRatio
  }

  private func setWindowAspectRatio(_ aspectRatio: NSSize) {
    guard let window else { return }
    if Preference.unlockWindowAspectRatio {
      window.aspectRatio = .zero
      window.resizeIncrements = .init(width: 1, height: 1)
    } else {
      window.aspectRatio = aspectRatio
    }
  }

  /// Calculate the window frame from a parsed struct of mpv's `geometry` option.
  func windowFrameFromGeometry(newSize: NSSize? = nil, screen: NSScreen? = nil) -> NSRect? {
    guard let geometry = cachedGeometry ?? player.getGeometry(),
      let screenFrame = (screen ?? window?.screen)?.visibleFrame else { return nil }

    cachedGeometry = geometry
    var winFrame = window!.frame
    if let ns = newSize {
      winFrame.size.width = ns.width
      winFrame.size.height = ns.height
    }
    let winAspect = winFrame.size.aspect
    var widthOrHeightIsSet = false
    // w and h can't take effect at same time
    if let strw = geometry.w, strw != "0" {
      var w: CGFloat
      if strw.hasSuffix("%") {
        w = CGFloat(Double(String(strw.dropLast()))! * 0.01 * Double(screenFrame.width))
      } else {
        w = CGFloat(Int(strw)!)
      }
      w = max(AppData.mainWindowMinSize.width, w)
      winFrame.size.width = w
      winFrame.size.height = w / winAspect
      widthOrHeightIsSet = true
    } else if let strh = geometry.h, strh != "0" {
      var h: CGFloat
      if strh.hasSuffix("%") {
        h = CGFloat(Double(String(strh.dropLast()))! * 0.01 * Double(screenFrame.height))
      } else {
        h = CGFloat(Int(strh)!)
      }
      h = max(AppData.mainWindowMinSize.height, h)
      winFrame.size.height = h
      winFrame.size.width = h * winAspect
      widthOrHeightIsSet = true
    }
    // x, origin is window center
    if let strx = geometry.x, let xSign = geometry.xSign {
      let x: CGFloat
      if strx.hasSuffix("%") {
        x = CGFloat(Double(String(strx.dropLast()))! * 0.01 * Double(screenFrame.width)) - winFrame.width / 2
      } else {
        x = CGFloat(Int(strx)!)
      }
      winFrame.origin.x = xSign == "+" ? x : screenFrame.width - x
      // if xSign equals "-", need set right border as origin
      if (xSign == "-") {
        winFrame.origin.x -= winFrame.width
      }
    }
    // y
    if let stry = geometry.y, let ySign = geometry.ySign {
      let y: CGFloat
      if stry.hasSuffix("%") {
        y = CGFloat(Double(String(stry.dropLast()))! * 0.01 * Double(screenFrame.height)) - winFrame.height / 2
      } else {
        y = CGFloat(Int(stry)!)
      }
      winFrame.origin.y = ySign == "+" ? y : screenFrame.height - y
      if (ySign == "-") {
        winFrame.origin.y -= winFrame.height
      }
    }
    // if x and y are not specified
    if geometry.x == nil && geometry.y == nil && widthOrHeightIsSet {
      winFrame.origin.x = (screenFrame.width - winFrame.width) / 2
      winFrame.origin.y = (screenFrame.height - winFrame.height) / 2
    }
    // if the screen has offset
    winFrame.origin.x += screenFrame.origin.x
    winFrame.origin.y += screenFrame.origin.y

    return winFrame
  }

  /// Determine the screen to use for the window.
  /// - Parameter window: Window to determine the screen for.
  /// - Returns: Screen to use for the given window.
  private func determineScreenToUse(_ window: NSWindow) -> NSScreen {
    // If the window is currently showing on a screen, use this screen
    if window.isOnActiveSpace, let currentScreen = window.screen {
      NSScreen.log("Window is currently showing on screen", currentScreen, subsystem: subsystem)
      return currentScreen
    }
    guard let rectString = UserDefaults.standard.value(forKey: "MainWindowLastPosition") as? String else {
      let selected = window.selectDefaultScreen()
      NSScreen.log("MainWindowLastPosition not found, using default screen", selected,
                   subsystem: subsystem)
      return selected
    }
    let rect = NSRectFromString(rectString)
    guard let lastScreen = NSScreen.screens.first(where: { NSPointInRect(rect.origin, $0.frame) }) else {
      // The previous window origin is not on any screen. Could be an external screen is no longer
      // connected or the arrangement of the screens has changed.
      let selected = window.selectDefaultScreen()
      NSScreen.log("MainWindowLastPosition \(rect.origin) is not within any screens, using default screen",
                   selected, subsystem: subsystem)
      return selected
    }
    // Found a screen containing the previous window origin. Use that screen for the window.
    NSScreen.log("MainWindowLastPosition \(rect.origin) matched", lastScreen, subsystem: subsystem)
    return lastScreen
  }

  /// Frame for a window opening a file for the first time: centered on where the previous main window
  /// was (its center, so a different video size stays put), kept fully inside `screen`'s visible
  /// area. Centered on the screen when there is no usable saved position, e.g. none was saved or its
  /// display is no longer connected.
  private func initialWindowRect(size: NSSize, screen: NSScreen) -> NSRect {
    let screenRect = screen.visibleFrame
    var center = NSPoint(x: screenRect.midX, y: screenRect.midY)
    if let saved = UserDefaults.standard.string(forKey: "MainWindowLastPosition") {
      let last = NSRectFromString(saved)
      let lastCenter = NSPoint(x: last.midX, y: last.midY)
      if !last.isEmpty, screen.frame.contains(lastCenter) {
        center = lastCenter
      }
    }
    let rect = NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                      width: size.width, height: size.height).constrain(in: screenRect)
    log("Placed window at the last position (or screen center): \(rect)")
    return rect
  }

  /// Remembers the windowed frame as the place to open the next window, not only when the window
  /// closes: quitting Nina with the window open doesn't reliably close it first.
  private func saveLastWindowFrame() {
    guard loaded, let window, !shouldApplyInitialWindowSize, fsState == .windowed, window.isVisible else { return }
    UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: "MainWindowLastPosition")
  }

  override func handleVideoSizeChange() {
    handleVideoSizeChange(keepWindowSize: false)
  }

  private var windowScaleSettleWorkItem: DispatchWorkItem?

  /// mpv reports a new video's size several times while it loads, and some of those reports are
  /// stale, so the window can end up at the wrong scale. Shortly after the last one, check the
  /// window against the remembered scale and correct it.
  private func scheduleWindowScaleSettle() {
    windowScaleSettleWorkItem?.cancel()
    guard (Preference.enum(for: .resizeWindowOption) as Preference.ResizeWindowOption) == .rememberLast else { return }
    let item = DispatchWorkItem { [weak self] in self?.settleWindowScale() }
    windowScaleSettleWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
  }

  private func settleWindowScale() {
    guard let window, loaded, fsState == .windowed, pipStatus == .notInPIP,
          !interactiveMode.isActive, !window.inLiveResize,
          !Preference.unlockWindowAspectRatio else { return }
    let (width, height) = player.videoSizeForDisplay
    guard width > 0, height > 0 else { return }
    // The remembered scale is window width / raw video width (see updateWindowParametersForMPV), so
    // it is applied to the raw video size here too -- no "physical resolution" conversion, which
    // would make the same scale mean different sizes on 1x and 2x displays.
    let ratio = (Preference.enum(for: .resizeWindowOption) as Preference.ResizeWindowOption).ratio
    let screenRect = window.selectDefaultScreen().visibleFrame
    let target = NSSize(width: CGFloat(width), height: CGFloat(height)).multiply(CGFloat(ratio))
      .satisfyMaxSizeWithSameAspectRatio(screenRect.size)
      .satisfyMinSizeWithSameAspectRatio(AppData.mainWindowMinSize)
    let frame = window.frame
    guard abs(frame.width - target.width) > 2 else { return }
    // Whatever the window has beyond the video itself (e.g. a docked titlebar) is kept.
    let extraHeight = frame.height - videoViewContainer.frame.height
    var newSize = target
    newSize.height += extraHeight
    let rect = frame.centeredResize(to: newSize).constrain(in: screenRect)
    log("Correcting window scale: \(frame.size) -> \(rect.size) (remembered \(ratio)x)")
    window.setFrame(rect, display: true)
    updateWindowParametersForMPV(withFrame: rect, persistScale: false)
  }

  /** Set window size when info available, or video size changed. */
  func handleVideoSizeChange(keepWindowSize: Bool) {
    guard loaded, let window else { return }

    // When starting to play the file try and find the screen the window was previously on.
    let screen = player.info.justStartedFile ? determineScreenToUse(window) : window.selectDefaultScreen()
    let screenRect = screen.visibleFrame
    let screenSize = screenRect.size

    let (width, height) = player.videoSizeForDisplay

    // set aspect ratio
    let originalVideoSize = NSSize(width: width, height: height)
    setWindowAspectRatio(originalVideoSize)
    pip.aspectRatio = originalVideoSize

    var rect: NSRect
    let needResizeWindow: Bool

    let frame = fsState.priorWindowedFrame ?? window.frame

    if player.info.justStartedFile {
      // Many settings can require the window to be resized/repositioned:
      // - Initial window size
      // - Initial window position
      // - Resize the window to fit video size
      // - Use physical resolution on Retina displays
      // - Direct use of the mpv geometry option
      let resizeTiming = Preference.enum(for: .resizeWindowTiming) as Preference.ResizeWindowTiming
      switch resizeTiming {
      case .always:
        needResizeWindow = true
      case .onlyWhenOpen:
        needResizeWindow = player.info.justOpenedFile || shouldApplyInitialWindowSize
      case .never:
        needResizeWindow = shouldApplyInitialWindowSize
      }
    } else {
      // video size changed during playback
      needResizeWindow = !keepWindowSize
    }

    if needResizeWindow {
      log("Need to resize window")
      // get videoSize on screen
      var videoSize = originalVideoSize
      if Preference.bool(for: .usePhysicalResolution) {
        videoSize = window.convertFromBacking(
          NSMakeRect(window.frame.origin.x, window.frame.origin.y, CGFloat(width), CGFloat(height))).size
        if videoSize != originalVideoSize {
          log("""
            Adjusted size from \(originalVideoSize) to \(videoSize) based on physical \
            resolution of display
            """)
        }
      }
      let resizePreference = Preference.enum(for: .resizeWindowOption) as Preference.ResizeWindowOption
      if player.info.justStartedFile {
        let sizeBefore = videoSize
        if resizePreference == .fitScreen {
          videoSize = videoSize.shrink(toSize: screenSize)
          if sizeBefore != videoSize {
            log("Resized window to \(videoSize) to fit in screen")
          }
        } else {
          let resizeRatio = resizePreference.ratio
          videoSize = videoSize.multiply(CGFloat(resizeRatio))
          if sizeBefore != videoSize {
            log("Resized window to \(resizeRatio)x video size \(videoSize)")
          }
        }
      } else if resizePreference == .rememberLast {
        // mpv re-reports the video size shortly after a new file starts, once justStartedFile has
        // already been cleared. Without applying the remembered scale here, that late event snapped
        // the window to 100% every time before the next one put it back -- the "random" size jumps.
        let resizeRatio = resizePreference.ratio
        let sizeBefore = videoSize
        videoSize = videoSize.multiply(CGFloat(resizeRatio))
        if sizeBefore != videoSize {
          log("Resized window to remembered \(resizeRatio)x video size \(videoSize) after video size change")
        }
      }
      // check screen size
      videoSize = videoSize.satisfyMaxSizeWithSameAspectRatio(screenSize)
      // guard min size
      // must be slightly larger than the min size, or it will crash when the min size is auto saved as window frame size.
      videoSize = videoSize.satisfyMinSizeWithSameAspectRatio(AppData.mainWindowMinSize)
      if shouldApplyInitialWindowSize {
        // check if have geometry set (initial window position/size)
        if let wfg = windowFrameFromGeometry(newSize: videoSize, screen: screen) {
          rect = wfg
          log("Adjusted window frame based on geometry option: \(rect)")
        } else {
          rect = initialWindowRect(size: videoSize, screen: screen)
        }
      } else if player.info.justStartedFile, resizePreference == .fitScreen {
        rect = screenRect.centeredResize(to: videoSize)
        log("Centered window in screen and resized: \(rect)")
      } else {
        rect = frame.centeredResize(to: videoSize)
        log("Resized window preserving centering: \(rect)")
      }
    } else if shouldApplyInitialWindowSize {
      rect = initialWindowRect(size: originalVideoSize, screen: screen)
    } else {
      // user is navigating in playlist. remain same window area, anchored to nearest screen corner.
      rect = frame.areaPreservingResized(newWidth: CGFloat(width), height: CGFloat(height), screenFrame: screenRect)
      log("Adjusted height of window preserving area: \(rect)")
    }

    shouldApplyInitialWindowSize = false

    let rectBefore = rect
    rect = rect.constrain(in: screenRect)
    if rectBefore != rect {
      log("Constrained window frame to be in screen: \(rect)")
    }

    if player.info.justOpenedFile && !Preference.bool(for: .edgeToEdgeVideo) && Preference.bool(for: .dockedControlBarAndTitlebar) {
      rect.size.height += titleBarView.frame.height
      // The extra height can push the top edge past the screen; the window must never end up off it.
      rect = rect.constrain(in: screenRect)
    }

    if Preference.unlockWindowAspectRatio && !player.info.justOpenedFile {
      // do nothing when window aspect ratio is unlocked
      // however, if this is the first time opening the window, still apply the sizing logic
    } else if fsState.isFullscreen {
      log("In full screen mode, setting prior window frame")
      fsState.priorWindowedFrame = rect
    } else {
      log("Setting window frame to: \(rect)")
      if player.disableWindowAnimation || Preference.bool(for: .disableAnimations) || !window.isVisible {
        window.setFrame(rect, display: true, animate: false)
      } else {
        // animated `setFrame` can be inaccurate!
        window.setFrame(rect, display: true, animate: true)
        window.setFrame(rect, display: true)
      }
      // The remembered scale must survive auto-sizing for a new file (it is what produced this
      // size); only keep it in sync for resizes that weren't driven by it.
      updateWindowParametersForMPV(withFrame: rect, persistScale: !player.info.justStartedFile)
    }

    scheduleWindowScaleSettle()

    // On macOS 26 the floating OSC's glass content (toolbar buttons) can stop being composited
    // after a new video resizes the window even though every view's state is correct; re-asserting
    // the glass view's contentView recovers it (see TranslucentView.forceContentRefresh).
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      self?.oscFloatingView?.forceContentRefresh()
    }

    // generate thumbnails after video loaded if it's the first time
    if !isVideoLoaded {
      player.generateThumbnails()
      isVideoLoaded = true
    }

    // UI and slider
    updatePlayTime(withDuration: true, andProgressBar: true)
    player.events.emit(.windowSizeAdjusted, data: rect)
  }

  /// - Parameter persistScale: Whether to also save the resulting scale as `rememberedWindowScale`.
  ///   It is only ever saved from a windowed, user-driven size: saving the scale of a full-screen
  ///   frame, or of a frame auto-sized for a newly started file (which may have been clamped to
  ///   the screen and may belong to a different orientation than the previous video), made the
  ///   remembered scale compound from video to video (e.g. 0.79 -> 5.7 -> 3.2).
  func updateWindowParametersForMPV(withFrame frame: NSRect? = nil, persistScale: Bool = true) {
    guard let window else { return }
    // videoWidth can be 0 transiently while switching files; dividing by it produced an `inf`
    // that got persisted as rememberedWindowScale and later crashed AppKit with a NaN frame.
    if let videoWidth = player.info.videoWidth, videoWidth > 0 {
      let windowScale = Double((frame ?? window.frame).width) / Double(videoWidth)
      if windowScale.isFinite && windowScale > 0 {
        player.info.cachedWindowScale = windowScale
        player.mpv.setDouble(MPVOption.Window.windowScale, windowScale, level: .verbose)
        if persistScale && fsState == .windowed {
          Preference.set(windowScale, for: .rememberedWindowScale)
        }
      }
    }
    // For a single discrete resize (as opposed to a live drag, which fires windowDidResize
    // continuously and self-corrects), windowDidResize may run before Auto Layout has fully
    // resolved videoViewContainer's new frame, leaving the floating OSC positioned from a stale
    // width with nothing left to correct it afterward. Force layout, then reposition explicitly.
    window.contentView?.layoutSubtreeIfNeeded()
    if oscPosition == .floating {
      oscFloatingView.updatePosition()
    }
  }

  /// The frame `setWindowScale` itself last applied via `setFrame`, used to work around AppKit
  /// silently reverting `window.frame`'s width asynchronously afterward -- see the KNOWN ISSUE
  /// comment below. Reset on full-screen entry so a width trusted from before the cycle can't leak
  /// into the anchor math after returning.
  private var lastAppliedWindowScaleFrame: NSRect?

  // MARK: - Translucent click-through mode

  static let minTranslucentOpacity = 0.15
  private(set) var isTranslucentMode = false
  private var isTranslucentPanelHovered = false
  private var translucentPanel: TranslucentControlPanel?
  /// Keeps the progress line (and the translucent panel's ring) moving: `syncUITimer` stops while
  /// the OSC is hidden. Runs while the window is open.
  private var progressTimer: Timer?
  /// Thin line along the bottom of the video showing how much has played.
  private let videoProgressLine = VideoProgressLine()
  private static let oscOpacitySliderWidth: CGFloat = 70
  /// Space between the translucent toggle and the rest of the toolbar buttons.
  private static let oscOpacityGroupGap: CGFloat = 16
  /// Translucent window opacity, shown left of the translucent toggle in the OSC toolbar.
  private lazy var oscOpacitySlider: NSSlider = {
    let slider = NSSlider(value: translucentOpacity, minValue: MainWindowController.minTranslucentOpacity, maxValue: 1,
                          target: self, action: #selector(opacitySliderChanged(_:)))
    slider.controlSize = .small
    slider.isContinuous = true
    slider.toolTip = "Translucent window opacity"
    slider.translatesAutoresizingMaskIntoConstraints = false
    slider.widthAnchor.constraint(equalToConstant: MainWindowController.oscOpacitySliderWidth).isActive = true
    return slider
  }()
  private var translucentOpacity: Double {
    min(1, max(MainWindowController.minTranslucentOpacity, Double(Preference.float(for: .translucentWindowOpacity))))
  }

  // KNOWN ISSUE (unfixed, believed to be an AppKit bug, not ours): after this window has entered
  // and exited full screen at least once (native `toggleFullScreen` or our own "legacy" full
  // screen -- both reproduce identically), a call here that shrinks the window's width can appear
  // to succeed (window.frame reads back correctly immediately after setFrame) but silently revert
  // to the width the window had right after exiting full screen, anywhere from under a second to
  // several seconds later. Live lldb debugging traced this to AppKit itself, not app code: a
  // required 'NSWindow.ContentLayoutGuide.Width' constraint on the window's private NSThemeFrame
  // freezes at the post-fullscreen-exit width and gets continuously re-enforced by
  // `-[NSWindow(NSConstraintBasedLayoutInternal) _changeWindowFrameFromConstraintsIfNecessary]`,
  // called from `layoutIfNeeded` on essentially every display refresh -- independent of anything
  // this app does. Ruled out, each confirmed by direct rebuild+retest, as NOT the cause: removing
  // `.fullSizeContentView`/`titlebarAppearsTransparent` from this window's styleMask entirely,
  // removing its NSToolbar entirely, using the legacy (non-native) full-screen path instead of
  // `toggleFullScreen`, using a non-animated `setFrame`, and testing with a completely clean
  // UserDefaults domain. Directly overwriting the frozen constraint's `.constant` works only until
  // the next re-enforcement pass. No fix found from the app side. CONFIRMED via a live debug-log
  // capture that this also happens with NO full-screen transition involved at all, purely from
  // repeated `setWindowScale` calls once one of them lands near/at `AppData.mainWindowMinSize` --
  // and that only `window.frame`'s WIDTH goes stale; origin and height read back correctly. See
  // `lastAppliedWindowScaleFrame` below for the workaround.
  func setWindowScale(_ scale: Double) {
    guard loaded, let window, fsState == .windowed else { return }
    // Workaround for the KNOWN ISSUE above: don't trust window.frame's width, since AppKit can
    // silently revert it asynchronously between calls. If origin and height still match what we
    // ourselves set last time, nothing else has touched this window since (no manual drag/resize),
    // so it's safe to substitute the width we know we actually applied instead of AppKit's
    // possibly-stale readback. Confirmed via live debug log: the stale width was consistently the
    // window's width from several calls prior, and anchoredResize -- which anchors to the corner
    // this window is currently closest to -- used it to compute maxX (for a right/bottom-anchored
    // window), producing a newX shifted by exactly (stale width - true width) on every press.
    var currentFrame = window.frame
    if let last = lastAppliedWindowScaleFrame, last.origin == currentFrame.origin, last.height == currentFrame.height {
      currentFrame.size.width = last.width
    }
    log("setWindowScale(\(scale)) called. window.frame before=\(window.frame), using currentFrame=\(currentFrame)", level: .debug)
    let screenFrame = (window.screen ?? NSScreen.main!).visibleFrame
    let (videoWidth, videoHeight) = player.videoSizeForDisplay
    log("setWindowScale: videoSizeForDisplay=(\(videoWidth), \(videoHeight)), screenFrame=\(screenFrame)", level: .debug)
    let newFrame: NSRect
    // calculate 1x size
    let useRetinaSize = Preference.bool(for: .usePhysicalResolution)
    let logicalFrame = NSRect(x: currentFrame.origin.x,
                             y: currentFrame.origin.y,
                             width: CGFloat(videoWidth),
                             height: CGFloat(videoHeight))
    var finalSize = (useRetinaSize ? window.convertFromBacking(logicalFrame) : logicalFrame).size
    log("setWindowScale: useRetinaSize=\(useRetinaSize), logicalFrame=\(logicalFrame), 1x finalSize=\(finalSize)", level: .debug)
    // calculate scaled size
    let scalef = CGFloat(scale)
    finalSize.width *= scalef
    finalSize.height *= scalef
    log("setWindowScale: after applying scalef=\(scalef), finalSize=\(finalSize)", level: .debug)
    // set size
    if finalSize.width > screenFrame.size.width || finalSize.height > screenFrame.size.height {
      // if final size is bigger than screen
      let shrunkSize = currentFrame.size.shrink(toSize: screenFrame.size)
      log("setWindowScale: finalSize exceeds screen, shrinking CURRENT currentFrame.size=\(currentFrame.size) (not finalSize!) to screenFrame.size=\(screenFrame.size) -> shrunkSize=\(shrunkSize)", level: .debug)
      newFrame = currentFrame.anchoredResize(to: shrunkSize, screenFrame: screenFrame).constrain(in: screenFrame)
    } else {
      // otherwise, resize the window normally
      let targetSize = finalSize.satisfyMinSizeWithSameAspectRatio(AppData.mainWindowMinSize)
      log("setWindowScale: targetSize after satisfyMinSizeWithSameAspectRatio=\(targetSize)", level: .debug)
      newFrame = currentFrame.anchoredResize(to: targetSize, screenFrame: screenFrame).constrain(in: screenFrame)
    }
    log("setWindowScale: computed newFrame=\(newFrame)", level: .debug)
    window.setFrame(newFrame, display: true, animate: false)
    lastAppliedWindowScaleFrame = newFrame
    log("setWindowScale: after non-animated setFrame, window.frame=\(window.frame)", level: .debug)
    // NSWindow.setFrame finishing does not guarantee videoViewContainer's Auto Layout-driven bounds
    // (and therefore the GL viewport mpv renders into) have caught up yet. If mpv's next render
    // lands mid-transition, it can read a viewport that mixes the OLD width with the NEW height (or
    // vice versa), causing mpv to bake real pillarboxing/letterboxing into that frame — which then
    // persists visually on later resizes since the layer just stretches its last-rendered image.
    // Force layout to fully settle, then force a fresh render at the now-correct size.
    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    forceDraw("window scale changed", always: true)
    updateWindowParametersForMPV(withFrame: newFrame)
    // Read back the actual resulting scale, not the requested one — min/max size clamping above
    // can make them differ (e.g. a 200% request that gets shrunk to fit the screen).
    log("setWindowScale: cachedWindowScale after update=\(player.info.cachedWindowScale)", level: .debug)
    player.sendOSD(.windowScale(player.info.cachedWindowScale))
    MemoryUsage.shared.logUsage("after window scale changed (\(newFrame.width)x\(newFrame.height))")
  }

  // MARK: - UI: Others

  private func blackOutOtherMonitors() {
    screens = NSScreen.screens.filter { $0 != window?.screen }

    for window in blackWindows {
      window.orderOut(self)
    }
    blackWindows = []

    for screen in screens {
      var screenRect = screen.frame
      screenRect.origin = CGPoint(x: 0, y: 0)
      let blackWindow = NSWindow(contentRect: screenRect, styleMask: [], backing: .buffered, defer: false, screen: screen)
      blackWindow.backgroundColor = .black
      blackWindow.level = .iinaBlackScreen

      blackWindows.append(blackWindow)
      blackWindow.orderFront(self)
    }
  }

  private func removeBlackWindow() {
    for window in blackWindows {
      window.orderOut(self)
    }
    blackWindows = []
  }

  override func setWindowFloatingOnTop(_ onTop: Bool, updateOnTopStatus: Bool = true) {
    guard !fsState.isFullscreen else { return }
    super.setWindowFloatingOnTop(onTop, updateOnTopStatus: updateOnTopStatus)

    resetCollectionBehavior()
    // don't know why they will be disabled
    standardWindowButtons.forEach { $0.isEnabled = true }
  }

  func showSubChooseMenu(forView view: NSView, showLoadedSubs: Bool = false) {
    let activeSubs = player.info.trackList(.sub) + player.info.trackList(.secondSub)
    let menu = NSMenu()
    menu.autoenablesItems = false
    // loaded subtitles
    if showLoadedSubs {
      if player.info.subTracks.isEmpty {
        menu.addItem(withTitle: NSLocalizedString("subtrack.no_loaded", comment: "No subtitles loaded"), enabled: false)
      } else {
        menu.addItem(withTitle: NSLocalizedString("track.none", comment: "<None>"),
                     action: #selector(self.chosenSubFromMenu(_:)), target: self,
                     stateOn: player.info.sid == 0 ? true : false)

        for sub in player.info.subTracks {
          menu.addItem(withTitle: sub.readableTitle,
                       action: #selector(self.chosenSubFromMenu(_:)),
                       target: self,
                       obj: sub,
                       stateOn: sub.id == player.info.sid ? true : false)
        }
      }
      menu.addItem(NSMenuItem.separator())
    }
    // external subtitles
    let addMenuItem = { (sub: FileInfo) -> Void in
      let isActive = !showLoadedSubs && activeSubs.contains { $0.externalFilename == sub.path }
      menu.addItem(withTitle: "\(sub.filename).\(sub.ext)",
                   action: #selector(self.chosenSubFromMenu(_:)),
                   target: self,
                   obj: sub,
                   stateOn: isActive ? true : false)

    }
    if player.info.currentSubsInfo.isEmpty {
      menu.addItem(withTitle: NSLocalizedString("subtrack.no_external", comment: "No external subtitles found"),
                   enabled: false)
    } else {
      if let videoInfo = player.info.currentVideosInfo.first(where: { $0.url == player.info.currentURL }),
        !videoInfo.relatedSubs.isEmpty {
        videoInfo.relatedSubs.forEach(addMenuItem)
        menu.addItem(NSMenuItem.separator())
      }
      player.info.currentSubsInfo.sorted { (f1, f2) in
        return f1.filename.localizedStandardCompare(f2.filename) == .orderedAscending
      }.forEach(addMenuItem)
    }
    NSMenu.popUpContextMenu(menu, with: NSApp.currentEvent!, for: view)
  }

  @objc func chosenSubFromMenu(_ sender: NSMenuItem) {
    if let fileInfo = sender.representedObject as? FileInfo {
      player.loadExternalSubFile(fileInfo.url)
    } else if let sub = sender.representedObject as? MPVTrack {
      player.setTrack(sub.id, forType: .sub)
    } else {
      player.setTrack(0, forType: .sub)
    }
  }

  @objc func menuToggleLiveText(_ item: NSMenuItem) {
    Preference.set(!Preference.bool(for: .enableLiveText), for: .enableLiveText)
  }

  // MARK: - Sync UI with playback

  func isUITimerNeeded() -> Bool {
    let isShowingFadeableViews = animationState == .shown || animationState == .willShow
    let isShowingOSD = osdAnimationState == .shown || osdAnimationState == .willShow
    return isShowingFadeableViews || isShowingOSD
  }

  override func updatePlayTime(withDuration duration: Bool, andProgressBar: Bool) {
    super.updatePlayTime(withDuration: duration, andProgressBar: andProgressBar)
    syncPIPPlaybackState()
    let progress = (player.info.videoPosition / player.info.videoDuration) ?? 0
    translucentPanel?.setProgress(progress)
    videoProgressLine.setProgress(progress)

    if osdAnimationState == .shown, let osdLastMessage = self.osdLastMessage {
      let message: OSDMessage
      switch osdLastMessage {
      case .pause, .resume, .showTime(_):
        message = osdLastMessage
      case .seek(_, _, _):
        let current = player.info.videoPosition?.stringRepresentation ?? Constants.String.videoTimePlaceholder
        let total = player.info.videoDuration?.stringRepresentation ?? Constants.String.videoTimePlaceholder
        let percentage = (player.info.videoPosition / player.info.videoDuration) ?? 1
        message = .seek(current, total, percentage)
      default:
        return
      }

      self.osdLastMessage = message
      osdView.updateViews(fromMessage: message, player: player)
    }
  }

  override func updatePlayButtonState(paused: Bool) {
    super.updatePlayButtonState(paused: paused)
    if paused {
      speedValueIndex = AppData.availableSpeedValues.count / 2
    }
    syncPIPPlaybackState()
  }

  /// Configure the OSC arrow buttons based on IINA's `Use left/right button for` setting.
  ///
  /// For most settings the button is configured to be a
  /// [momentaryPushIn](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/momentarypushin)
  /// button. However if the button is set to control playback speed the button is configured to be a
  /// [multiLevelAccelerator](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/multilevelaccelerator)
  /// button. This allows the user to control the speed using pressure when using devices that support pressure sensitivity.
  func updateArrowButtons() {
    if arrowBtnFunction == .playlist {
      leftArrowButton.image = #imageLiteral(resourceName: "nextl")
      rightArrowButton.image = #imageLiteral(resourceName: "nextr")
    } else {
      leftArrowButton.image = #imageLiteral(resourceName: "speedl")
      rightArrowButton.image = #imageLiteral(resourceName: "speed")
    }
    if arrowBtnFunction == .speed {
      leftArrowButton.setButtonType(.multiLevelAccelerator)
      rightArrowButton.setButtonType(.multiLevelAccelerator)
    } else {
      leftArrowButton.setButtonType(.momentaryPushIn)
      rightArrowButton.setButtonType(.momentaryPushIn)
    }
  }

  override func updateVolume() {
    guard loaded else { return }
    super.updateVolume()
  }

  // MARK: - IBActions

  @IBAction override func playButtonAction(_ sender: NSButton) {
    super.playButtonAction(sender)
    if player.info.state == .paused {
      // speed is already reset by playerCore
      speedValueIndex = AppData.availableSpeedValues.count / 2
      // set speed to 0 if is fastforwarding
      if isFastforwarding {
        player.setSpeed(1)
        isFastforwarding = false
      }
    }
  }

  @IBAction override func muteButtonAction(_ sender: NSButton) {
    super.muteButtonAction(sender)
    player.sendOSD(player.info.isMuted ? .mute : .unMute)
  }

  /// User has triggered the left button in the OSC.
  ///
  /// The behavior of the button depends upon the `Use left/right button for` setting found in the
  /// `On Screen Controller` section on the `UI` tab of IINA's settings. For most settings the button is configured to be a
  /// [momentaryPushIn](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/momentarypushin)
  /// button. However if the button is set to control playback speed the button is configured to be a
  /// [multiLevelAccelerator](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/multilevelaccelerator)
  /// button. This allows the user to control the speed using pressure when using devices that support pressure sensitivity.
  /// - Parameter sender: The button invoking this action.
  @IBAction func leftButtonAction(_ sender: NSButton) {
    switch arrowBtnFunction {
    case .playlist, .seek:
      arrowButtonAction(left: true)
    case .speed:
      let speeds = AppData.availableSpeedValues.count

      if sender.intValue == 0 { // Released
        if maxPressure == 1 &&
          (speedValueIndex < speeds / 2 - 1 ||
          Date().timeIntervalSince(lastClick) < minimumPressDuration) { // Single click ended, step down one speed
          speedValueIndex = max(oldIndex - 1, 0)
        } else { // Force Touch or long press ended
          speedValueIndex = speeds / 2
        }
        maxPressure = 0
      } else {
        if sender.intValue == 1 && maxPressure == 0 { // First press
          oldIndex = speedValueIndex
          speedValueIndex = max(speedValueIndex - 1, 0)
          lastClick = Date()
        } else { // Force Touch
          speedValueIndex = max(oldIndex - Int(sender.intValue), 0)
        }
        maxPressure = max(maxPressure, sender.intValue)
      }
      arrowButtonAction(left: true)
    }
  }

  /// User has triggered the right button in the OSC.
  ///
  /// The behavior of the button depends upon the `Use left/right button for` setting found in the
  /// `On Screen Controller` section on the `UI` tab of IINA's settings. For most settings the button is configured to be a
  /// [momentaryPushIn](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/momentarypushin)
  /// button. However if the button is set to control playback speed the button is configured to be a
  /// [multiLevelAccelerator](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/multilevelaccelerator)
  /// button. This allows the user to control the speed using pressure when using devices that support pressure sensitivity.
  /// - Parameter sender: The button invoking this action.
  @IBAction func rightButtonAction(_ sender: NSButton) {
    switch arrowBtnFunction {
    case .playlist, .seek:
      arrowButtonAction(left: false)
    case .speed:
      let speeds = AppData.availableSpeedValues.count

      if sender.intValue == 0 { // Released
        if maxPressure == 1 &&
          (speedValueIndex > speeds / 2 + 1 ||
          Date().timeIntervalSince(lastClick) < minimumPressDuration) { // Single click ended, step up one speed
          speedValueIndex = min(oldIndex + 1, speeds - 1)
        } else { // Force Touch or long press ended
          speedValueIndex = speeds / 2
        }
        maxPressure = 0
      } else {
        if sender.intValue == 1 && maxPressure == 0 { // First press
          oldIndex = speedValueIndex
          speedValueIndex = min(speedValueIndex + 1, speeds - 1)
          lastClick = Date()
        } else { // Force Touch
          speedValueIndex = min(oldIndex + Int(sender.intValue), speeds - 1)
        }
        maxPressure = max(maxPressure, sender.intValue)
      }
      arrowButtonAction(left: false)
    }
  }

  /** handle action of both left and right arrow button */
  func arrowButtonAction(left: Bool) {
    switch arrowBtnFunction {
    case .speed:
      isFastforwarding = true
      let speedValue = AppData.availableSpeedValues[speedValueIndex]
      player.setSpeed(speedValue)
      // if is paused
      if player.info.state == .paused {
        player.resume()
      }

    case .playlist:
      player.navigateInPlaylist(nextMedia: !left)

    case .seek:
      player.seek(relativeSecond: left ? -10 : 10, option: .relative)

    }
  }

  func updateSpeedLabel(speed: Double) {
    if (speed == 1) {
      oscSpeedLabelLeft.isHidden = true
      oscSpeedLabelRight.isHidden = true
    } else if speed < 1 {
      oscSpeedLabelLeft.isHidden = false
      oscSpeedLabelRight.isHidden = true
      oscSpeedLabelLeft.stringValue = String(format: "%.2fx", speed)
    } else if speed > 1 {
      oscSpeedLabelLeft.isHidden = true
      oscSpeedLabelRight.isHidden = false
      let fmt = NumberFormatter()
      fmt.numberStyle = .decimal
      fmt.maximumSignificantDigits = 3
      oscSpeedLabelRight.stringValue = fmt.string(for: speed)! + "x"
    }
  }

  @objc func ontopButtonAction(_ sender: NSButton) {
    setWindowFloatingOnTop(!isOntop)
  }

  /** When slider changes */
  @IBAction override func playSliderChanges(_ sender: NSSlider) {
    // guard let event = NSApp.currentEvent else { return }
    guard player.info.state.active, player.info.state != .loading else { return }
    super.playSliderChanges(sender)

    updateTimePreview(sender.doubleValue / sender.maxValue)
  }

  @objc func toolBarButtonAction(_ sender: NSButton) {
    guard let buttonType = Preference.ToolBarButton(rawValue: sender.tag) else { return }
    log("Toolbar button clicked: \(buttonType) (translucent: \(isTranslucentMode), in window: \(sender.window === window))")
    switch buttonType {
    case .settings, .playlist, .plugins, .subTrack, .deleteAndNext:
      // These show UI inside the main window (a sidebar, a menu, an alert sheet), which is faint and
      // click-through while translucent -- so leave translucent mode first or they look dead.
      if isTranslucentMode { setTranslucentMode(false) }
    default:
      break
    }
    switch buttonType {
    case .fullScreen:
      toggleWindowFullScreen()
    case .musicMode:
      player.switchToMiniPlayer()
    case .pip:
      if pipStatus == .inPIP {
        exitPIP()
      } else if pipStatus == .notInPIP {
        enterPIP()
      }
    case .playlist:
      sidebars.show(sidebar: .playlist)
    case .settings:
      sidebars.show(sidebar: .settings)
    case .subTrack:
      showSubChooseMenu(forView: sender, showLoadedSubs: true)
    case .screenshot:
      player.screenshot()
    case .plugins:
      sidebars.show(sidebar: .plugins)
    case .liveText:
      Preference.set(!Preference.bool(for: .enableLiveText), for: .enableLiveText)
    case .trashAfterFinish:
      Preference.set(!Preference.bool(for: .trashAfterPlaybackFinished), for: .trashAfterPlaybackFinished)
    case .sameOrientation:
      Preference.set(!Preference.bool(for: .favorSameOrientation), for: .favorSameOrientation)
    case .translucent:
      toggleTranslucentMode()
    case .deleteAndNext:
      guard let window else {
        log("Delete and next: no window")
        return
      }
      let alert = NSAlert()
      alert.messageText = NSLocalizedString("alert.delete_and_next.title", comment: "Delete Current File")
      alert.informativeText = NSLocalizedString("alert.delete_and_next.message", comment: "")
      alert.addButton(withTitle: NSLocalizedString("general.yes", comment: "Yes"))
      alert.addButton(withTitle: NSLocalizedString("general.no", comment: "No"))
      alert.addButton(withTitle: NSLocalizedString("general.cancel", comment: "Cancel"))
      alert.beginSheetModal(for: window) { [weak self] response in
        guard let self else { return }
        // "Next" here means specifically looping back to the first entry when there's nothing
        // after the current one -- requested directly by the user, since mpv's own playlist-next/
        // playlist-remove commands just stop at the end of the playlist instead of wrapping,
        // regardless of the general "loop playlist" setting (which this deliberately doesn't touch,
        // so it doesn't change behavior for any other next/previous shortcut).
        // Ask mpv directly rather than trusting the cached info.playlist, which can lag behind.
        let playlistCount = self.player.mpv.getInt(MPVProperty.playlistCount)
        let currentIndex = self.player.mpv.getInt(MPVProperty.playlistPos)
        let isLastItem = playlistCount > 1 && currentIndex == playlistCount - 1
        self.log("Delete and next: response \(response.rawValue), playlist \(currentIndex + 1)/\(playlistCount), isLastItem \(isLastItem)")
        switch response {
        case .alertFirstButtonReturn:
          // Yes: mpv's playlist-remove auto-advances to the next item when the removed entry is
          // the one currently playing, so trashCurrentFile() alone accomplishes "delete and next" --
          // except when the removed entry was the last one, which it can't advance into.
          if self.player.trashCurrentFile(), isLastItem {
            self.player.playFileInPlaylist(0)
          }
        case .alertSecondButtonReturn:
          // No: keep the file, but still move on to the next item.
          if isLastItem {
            self.player.playFileInPlaylist(0)
          } else {
            self.player.navigateInPlaylist(nextMedia: true)
          }
        default:
          // Cancel: do nothing.
          break
        }
      }
    }
  }

  override func handleIINACommand(_ cmd: IINACommand) {
    super.handleIINACommand(cmd)
    switch cmd {
    case .toggleMusicMode:
      player.switchToMiniPlayer()
    case .liveText:
      menuToggleLiveText(.dummy)
    default:
      break
    }
  }

  // MARK: - Time Preveiew & Thumbnail

  /** Display time label when mouse over slider */
  private func updateTimePreviewAndThumbnail(_ posInWindow: NSPoint) {
    guard !isTranslucentMode, let duration = player.info.videoDuration else {
      thumbnailPeekView.isHidden = true
      timePreviewView.isHidden = true
      return
    }

    let mouseXPos = playSlider.convert(posInWindow, from: nil).x
    let percentage = Double((mouseXPos - 3) / (playSlider.bounds.width - 6)).clamped(to: (0...1))

    timePreviewView.isHidden = false
    let previewTime = duration * percentage
    updateTimePreview(percentage)
    let sliderFrameInWindow = playSlider.convert(playSlider.frame, to: nil)

    if player.info.thumbnailsReady, let image = player.info.getThumbnail(forSecond: previewTime.second)?.image {
      thumbnailPeekView.imageView.image = image.rotate(rotation)
      thumbnailPeekView.isHidden = false

      // In some formats (like most of Japanese TV video formats), display aspect ratios (DAR) are different from the
      // sample aspect ratio (SAR). A typical configuration is SAR 1440x1080i (4:3) w/ DAR 1920x1080 (16:9). We use video
      // display size to consider pixel formats as well as rotation from metadata properly display the thumbnail.
      let (videoWidth, videoHeight) = player.videoSizeForDisplay
      let displayAspectRatio = CGFloat(videoWidth) / CGFloat(videoHeight)

      let width = CGFloat(UserDefaults.standard.integer(forKey: "thumbnailWidth"))
      let height = round(width / displayAspectRatio)
      let showAbove = canShowThumbnailAbove(timePreviewYPos: timePreviewView.frame.origin.y, thumbnailHeight: height)
      let yPos = if showAbove {
        max(sliderFrameInWindow.maxY, timePreviewView.frame.maxY) + 5
      } else {
        min(sliderFrameInWindow.minY, timePreviewView.frame.minY) - height - 5
      }
      thumbnailPeekView.frame.size = NSSize(width: width, height: height)
      thumbnailPeekView.frame.origin = NSPoint(x: round(posInWindow.x - thumbnailPeekView.frame.width / 2), y: yPos)
    } else {
      thumbnailPeekView.isHidden = true
    }
  }

  private func updateTimePreview(_ percentage: Double) {
    guard let duration = player.info.videoDuration else { return }
    let time = duration * percentage
    let chapterTitle = if let chapter = player.info.getChapter(forVideoTime: time) {
      chapter.title + "\n"
    } else {
      ""
    }
    timePreviewView.textField.stringValue = chapterTitle + time.stringRepresentation

    let sliderFrame = playSlider.convert(playSlider.bounds, to: nil)
    let timeLabelYPos: CGFloat
    if oscPosition == .top {
      timeLabelYPos = sliderFrame.origin.y - timePreviewView.bounds.height - 5
    } else {
      timeLabelYPos = sliderFrame.origin.y + playSlider.frame.height + 5
    }
    timePreviewView.frame.origin = CGPoint(
      x: round(sliderFrame.origin.x + sliderFrame.size.width * percentage - timePreviewView.frame.width / 2),
      y: timeLabelYPos)
  }


  // MARK: - Utility

  private func resetCollectionBehavior() {
    guard !fsState.isFullscreen else { return }
    if Preference.bool(for: .useLegacyFullScreen) {
      window?.collectionBehavior = [.managed, .fullScreenAuxiliary]
    } else {
      window?.collectionBehavior = [.managed, .fullScreenPrimary]
    }
  }

}

// MARK: - Picture in Picture

extension MainWindowController: PIPViewControllerDelegate {

  func enterPIP() {
    guard pipStatus != .inPIP else { return }
    pipStatus = .inPIP
    liveText.clearAnalysis()
    showUI()

    pipVideo = NSViewController()
    pipVideo.view = videoView
    pip.playing = player.info.state == .playing
    pip.title = window?.title

    pip.presentAsPicture(inPicture: pipVideo)
    pipOverlayView.isHidden = false
    syncPIPPlaybackState()

    if let window = self.window {
      let windowShouldDoNothing = window.styleMask.contains(.fullScreen) || window.isMiniaturized
      let pipBehavior = windowShouldDoNothing ? .doNothing : Preference.enum(for: .windowBehaviorWhenPip) as Preference.WindowBehaviorWhenPip
      switch pipBehavior {
      case .doNothing:
        break
      case .hide:
        isWindowHidden = true
        window.orderOut(self)
        break
      case .minimize:
        isWindowMiniaturizedDueToPip = true
        window.miniaturize(self)
        break
      }
      if Preference.bool(for: .pauseWhenPip) {
        player.pause()
      }
    }

    player.events.emit(.pipChanged, data: true)
    NotificationCenter.default.post(name: .iinaPIPStatusChanged, object: self, userInfo: ["enable": true])
  }

  func exitPIP() {
    guard pipStatus == .inPIP else { return }
    prepareForPIPClosure(pip)
    // Prod Swift to pick the dismiss(_ viewController: NSViewController)
    // overload over dismiss(_ sender: Any?). A change in the way implicitly
    // unwrapped optionals are handled in Swift means that the wrong method
    // is chosen in this case. See https://bugs.swift.org/browse/SR-8956.
    pip.dismiss(pipVideo!)
  }

  func doneExitingPIP() {
    if isWindowHidden {
      window?.makeKeyAndOrderFront(self)
    }

    pipStatus = .notInPIP

    addVideoViewToWindow()
    oscFloatingView.updatePosition()

    // Similarly, we need to run a redraw here as well. We check to make sure we are paused, because
    // this causes a janky animation in either case but as it's not necessary while the video is
    // playing and significantly more noticeable, we only redraw if we are paused. The forceDraw
    // method checks to make sure drawing is required.
    forceDraw("exiting PiP")

    updateTimer()

    isWindowMiniaturizedDueToPip = false
    isWindowHidden = false
    liveText.requestAnalysis()
    player.events.emit(.pipChanged, data: false)
    NotificationCenter.default.post(name: .iinaPIPStatusChanged, object: self, userInfo: ["enable": false])
  }

  func prepareForPIPClosure(_ pip: PIPViewController) {
    guard pipStatus == .inPIP else { return }
    guard let window else { return }
    // This is called right before we're about to close the PIP
    pipStatus = .intermediate

    // Hide the overlay view preemptively, to prevent any issues where it does
    // not hide in time and ends up covering the video view (which will be added
    // to the window under everything else, including the overlay).
    pipOverlayView.isHidden = true

    // Set frame to animate back to
    let newVideoSize = videoView.frame.size.shrink(toSize: window.frame.size)
    pip.replacementRect = newVideoSize.centeredRect(in: .init(origin: .zero, size: window.frame.size))
    pip.replacementWindow = window

    // Bring the window to the front and deminiaturize it
    NSApp.activate(ignoringOtherApps: true)
    window.deminiaturize(pip)
  }

  func pipWillClose(_ pip: PIPViewController) {
    prepareForPIPClosure(pip)
  }

  func pipDidClose(_ pip: PIPViewController) {
    doneExitingPIP()
  }

  func pipActionPlay(_ pip: PIPViewController) {
    player.resume()
  }

  func pipActionPause(_ pip: PIPViewController) {
    player.pause()
  }

  func pipActionStop(_ pip: PIPViewController) {
    // Stopping PIP pauses playback
    player.pause()
  }

  func pipAction(_ pip: PIPViewController, skipInterval interval: TimeInterval) {
    player.seek(relativeSecond: interval, option: .relative)
  }

  func syncPIPPlaybackState() {
    guard pipStatus == .inPIP,
          pip.responds(to: NSSelectorFromString("updatePlaybackStateUsingBlock:")) else { return }
    let playing = player.info.state == .playing
    let elapsed = player.info.videoPosition?.second ?? 0
    let duration = player.info.videoDuration?.second ?? 0
    pip.updatePlaybackState { state in
      state.contentType = 1
      state.contentDuration = duration
      state.setPlaybackRate(playing ? player.info.playSpeed : 0, elapsedTime: elapsed, timeControlStatus: playing ? 2 : 0)
    }
  }
}


// MARK: - Translucent click-through mode

extension MainWindowController {
  /// Places the progress line along the bottom of the video container, above the video. Called each
  /// time the video view is (re)added, since that puts the video view on top.
  func addVideoProgressLine() {
    videoProgressLine.removeFromSuperview()
    videoViewContainer.addSubview(videoProgressLine, positioned: .above, relativeTo: videoView)
    videoProgressLine.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      videoProgressLine.leadingAnchor.constraint(equalTo: videoViewContainer.leadingAnchor),
      videoProgressLine.trailingAnchor.constraint(equalTo: videoViewContainer.trailingAnchor),
      videoProgressLine.bottomAnchor.constraint(equalTo: videoViewContainer.bottomAnchor),
      videoProgressLine.heightAnchor.constraint(equalToConstant: VideoProgressLine.height)
    ])
  }

  func startProgressTimer() {
    guard progressTimer == nil else { return }
    let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
      guard let self else {
        timer.invalidate()
        return
      }
      // Seeking while paused still updates the line and ring, through playbackRestarted.
      if player.info.state != .paused {
        player.syncUI(.time)
      }
    }
    timer.tolerance = 0.2
    progressTimer = timer
  }

  @objc func toggleTranslucentMode() {
    setTranslucentMode(!isTranslucentMode)
  }

  /// Saves the opacity for translucent mode, and applies it now if translucent mode is on.
  @objc func opacitySliderChanged(_ sender: NSSlider) {
    let opacity = min(1, max(MainWindowController.minTranslucentOpacity, sender.doubleValue))
    Preference.set(Float(opacity), for: .translucentWindowOpacity)
    guard isTranslucentMode else { return }
    window?.alphaValue = CGFloat(opacity)
  }

  /// While on, the whole window is translucent and ignores the mouse, so clicks go to whatever is
  /// behind it. A window that ignores the mouse can't host its own toggle, so a small separate
  /// panel stays centered over the titlebar with the same controls and remains clickable.
  func setTranslucentMode(_ on: Bool) {
    guard on != isTranslucentMode else { return }
    guard let window else { return }
    if !on, isTranslucentPanelHovered, oscPosition == .floating, let panel = translucentPanel {
      panel.collapse()
      oscFloatingView.restoreToMainWindow()
    }
    isTranslucentMode = on
    isTranslucentPanelHovered = false
    if on {
      thumbnailPeekView?.isHidden = true
      timePreviewView?.isHidden = true
    }
    let opacity = min(1, max(MainWindowController.minTranslucentOpacity,
                             Double(Preference.float(for: .translucentWindowOpacity))))
    if on {
      window.alphaValue = CGFloat(opacity)
      window.ignoresMouseEvents = true
      let panel = translucentPanel ?? TranslucentControlPanel(controller: self)
      translucentPanel = panel
      window.addChildWindow(panel, ordered: .above)
      repositionTranslucentPanel()
      panel.orderFront(nil)
      player.syncUI(.time)
    } else {
      window.alphaValue = 1
      window.ignoresMouseEvents = false
      if let panel = translucentPanel {
        window.removeChildWindow(panel)
        panel.orderOut(nil)
      }
      translucentPanel = nil
    }
    titleBarView?.updateTranslucency(isOn: on)
    if let btn = oscToolbarView.subviews.first(where: { $0.tag == Preference.ToolBarButton.translucent.rawValue }) as? NSButton {
      btn.image = on ? Preference.ToolBarButton.translucent.alternateImage() : Preference.ToolBarButton.translucent.image()
      (btn as? OSCToggleToolbarButton)?.isOn = on
    }
    // The OSC is hidden while translucent (the window can't be clicked through to use it anyway).
    fadeableViews.update()
  }

  /// The OSC is normally hidden while translucent, but is revealed (display only, the window is
  /// click-through) while the pointer is over the control panel.
  func translucentPanelHoverChanged(_ hovered: Bool) {
    guard isTranslucentMode, hovered != isTranslucentPanelHovered else { return }
    isTranslucentPanelHovered = hovered
    if hovered {
      // The title bar (shown only during this hover) may have been left faded out by auto-hide.
      titleBarView?.alphaValue = 1
      fadeableWindowButtons.forEach { $0.alphaValue = 1 }
    }
    if oscPosition == .floating, let panel = translucentPanel {
      // Replace the round button with the full floating OSC, exactly as it looks in the window;
      // collapse back to the round button when the pointer leaves.
      if hovered {
        oscFloatingView.alphaValue = 1
        panel.expand(osc: oscFloatingView)
      } else {
        panel.collapse()
        oscFloatingView.restoreToMainWindow()
      }
      fadeableViews.update()
      repositionTranslucentPanel()
      return
    }
    fadeableViews.update()
    if hovered {
      showUI()
    } else {
      hideUI(force: true)
    }
  }

  func repositionTranslucentPanel() {
    guard isTranslucentMode, let window, let panel = translucentPanel else { return }
    let size = panel.frame.size
    // Just below the title bar, so the title bar shown while hovering the panel isn't covered by it.
    let titleBarHeight = titleBarView?.frame.height ?? 0
    var origin = NSPoint(x: window.frame.midX - size.width / 2,
                         y: window.frame.maxY - titleBarHeight - size.height - 4)
    // Never let the panel leave the screen: it's the only way to turn click-through mode off, so
    // if the window is dragged partly off-screen, is narrower than the panel, or its screen goes
    // away, keep the panel inside the visible area of the screen the window mostly occupies.
    let screen = NSScreen.screens.max {
      $0.frame.intersection(window.frame).area < $1.frame.intersection(window.frame).area
    }.flatMap { $0.frame.intersects(window.frame) ? $0 : nil } ?? window.screen ?? NSScreen.main
    if let visible = screen?.visibleFrame {
      origin.x = min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - size.width))
      origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
    }
    panel.setFrameOrigin(origin)
  }
}

/// Small always-clickable round button (off switch + progress ring) shown below the titlebar while
/// the main window is in translucent click-through mode. On hover it shows the floating OSC instead.
final class TranslucentControlPanel: NSPanel {
  private let toggle: NSButton
  private let progressRing = TranslucentProgressRing()
  private var miniContent: TranslucentPanelBackground!
  private let expandedContent = TranslucentHoverContainer()
  private weak var embeddedOSC: OSCFloatingView?
  private(set) var isExpanded = false

  /// Collapsed: a circle holding the off switch and progress ring. Expanded: just the floating OSC.
  private static let miniSize = NSSize(width: 28, height: 28)

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init(controller: MainWindowController) {
    let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
    let dragButton = TranslucentDragButton(image: .sf("drop.fill", withConfiguration: config)!, target: controller,
                                           action: #selector(MainWindowController.toggleTranslucentMode))
    dragButton.windowToMove = { [weak controller] in controller?.window }
    dragButton.onContextMenu = { [weak controller] event, view in
      controller?.showVideoScaleMenu(with: event, for: view, includePIP: false)
    }
    toggle = dragButton
    toggle.isBordered = false
    toggle.imagePosition = .imageOnly
    toggle.bezelStyle = .smallSquare
    toggle.toolTip = "Turn off translucent click-through mode"

    let size = TranslucentControlPanel.miniSize
    super.init(contentRect: NSRect(origin: .zero, size: size),
               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    // The OSC's buttons have no explicit target (they rely on the responder chain reaching the
    // window controller), so while they are hosted here the chain must end at the controller too.
    nextResponder = controller
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    hidesOnDeactivate = false
    becomesKeyOnlyIfNeeded = true
    isReleasedWhenClosed = false

    let background = TranslucentPanelBackground(frame: NSRect(origin: .zero, size: size))
    background.windowToMove = { [weak controller] in controller?.window }
    background.onContextMenu = { [weak controller] event, view in
      controller?.showVideoScaleMenu(with: event, for: view, includePIP: false)
    }
    background.onHover = { [weak self, weak controller] hovered in
      guard self?.isExpanded == false else { return }
      controller?.translucentPanelHoverChanged(hovered)
    }
    expandedContent.onHover = { [weak self, weak controller] hovered in
      guard self?.isExpanded == true else { return }
      controller?.translucentPanelHoverChanged(hovered)
    }
    expandedContent.windowToMove = { [weak controller] in controller?.window }
    miniContent = background
    background.material = .hudWindow
    background.blendingMode = .behindWindow
    background.state = .active
    background.wantsLayer = true
    background.layer?.cornerRadius = size.height / 2
    background.layer?.masksToBounds = true

    // The ring fills the circle with the off switch centered inside it.
    [progressRing, toggle].forEach {
      $0.translatesAutoresizingMaskIntoConstraints = false
      background.addSubview($0)
      $0.centerYAnchor.constraint(equalTo: background.centerYAnchor).isActive = true
    }
    progressRing.leadingAnchor.constraint(equalTo: background.leadingAnchor).isActive = true
    progressRing.widthAnchor.constraint(equalToConstant: size.width).isActive = true
    progressRing.heightAnchor.constraint(equalToConstant: size.height).isActive = true
    toggle.centerXAnchor.constraint(equalTo: progressRing.centerXAnchor).isActive = true
    toggle.widthAnchor.constraint(equalToConstant: 20).isActive = true
    toggle.heightAnchor.constraint(equalToConstant: 20).isActive = true
    contentView = background
  }

  /// Replaces the round button with the floating OSC, at the same width it has in the window, so it
  /// looks exactly like the original. Its top edge is where the round button's was.
  func expand(osc: OSCFloatingView) {
    guard !isExpanded else { return }
    isExpanded = true
    embeddedOSC = osc
    // Read before embedding: the OSC shrinks below its normal 460pt in narrow windows.
    let width = osc.frame.width >= 200 ? osc.frame.width : 460
    osc.onEmbeddedMouseDown = { [weak expandedContent] event in
      expandedContent?.mouseDown(with: event)
    }
    contentView = expandedContent
    osc.embed(in: expandedContent)
    expandedContent.layoutSubtreeIfNeeded()
    setContentSize(NSSize(width: width, height: osc.fittingSize.height))
  }

  func collapse() {
    guard isExpanded else { return }
    isExpanded = false
    embeddedOSC?.onEmbeddedMouseDown = nil
    embeddedOSC = nil
    contentView = miniContent
    setContentSize(TranslucentControlPanel.miniSize)
  }

  /// - Parameter progress: How much of the video has played, from 0 to 1.
  func setProgress(_ progress: Double) {
    // A duration of 0 (some streams) divides out to infinity or NaN.
    progressRing.progress = progress.isFinite ? min(1, max(0, progress)) : 0
  }
}

/// Thin line along the bottom of the video showing how much has played. Display only: clicks and
/// drags pass through to the video below it.
final class VideoProgressLine: NSView {
  static let height: CGFloat = 2

  private var progress: Double = 0

  /// - Parameter progress: How much of the video has played, from 0 to 1.
  func setProgress(_ progress: Double) {
    // A duration of 0 (some streams) divides out to infinity or NaN.
    let progress = progress.isFinite ? min(1, max(0, progress)) : 0
    // Skip redraws for changes too small to see (under a point on a 2000pt-wide window).
    guard abs(progress - self.progress) >= 0.0005 else { return }
    self.progress = progress
    needsDisplay = true
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.white.withAlphaComponent(0.2).setFill()
    bounds.fill()
    guard progress > 0 else { return }
    OSCToggleToolbarButton.onColor.setFill()
    NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width * CGFloat(progress), height: bounds.height).fill()
  }
}

/// Ring around the translucent panel's off switch showing how much of the video has played, filling
/// clockwise from 12 o'clock. Display only: clicks and drags pass through to the views below it.
final class TranslucentProgressRing: NSView {
  private static let lineWidth: CGFloat = 2.5

  var progress: Double = 0 {
    didSet {
      // The ring is small, so skip redraws for changes too small to see.
      guard abs(progress - drawnProgress) >= 0.001 else { return }
      drawnProgress = progress
      needsDisplay = true
    }
  }
  private var drawnProgress: Double = 0

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    let lineWidth = TranslucentProgressRing.lineWidth
    let center = NSPoint(x: bounds.midX, y: bounds.midY)
    let radius = min(bounds.width, bounds.height) / 2 - lineWidth / 2 - 0.5

    let track = NSBezierPath()
    track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
    track.lineWidth = lineWidth
    NSColor.labelColor.withAlphaComponent(0.25).setStroke()
    track.stroke()

    guard drawnProgress > 0 else { return }
    let played = NSBezierPath()
    played.appendArc(withCenter: center, radius: radius, startAngle: 90,
                     endAngle: 90 - 360 * CGFloat(drawnProgress), clockwise: true)
    played.lineWidth = lineWidth
    played.lineCapStyle = .round
    OSCToggleToolbarButton.onColor.setStroke()
    played.stroke()
  }
}

private extension NSRect {
  var area: CGFloat { isNull || isEmpty ? 0 : width * height }
}

/// Runs a modal mouse-tracking loop that moves `target` with the pointer. Returns whether the
/// pointer moved far enough to count as a drag (otherwise the caller should treat it as a click).
private func trackDrag(of target: NSWindow, from trackingWindow: NSWindow) -> Bool {
  let startMouse = NSEvent.mouseLocation
  let startOrigin = target.frame.origin
  var dragged = false
  while let next = trackingWindow.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
    if next.type == .leftMouseUp { break }
    let mouse = NSEvent.mouseLocation
    let dx = mouse.x - startMouse.x
    let dy = mouse.y - startMouse.y
    if !dragged && hypot(dx, dy) < 4 { continue }
    dragged = true
    target.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
  }
  return dragged
}

/// The toggle in the control panel: a plain click toggles translucent mode, while dragging it
/// moves the (click-through, therefore otherwise unmovable) main window.
final class TranslucentDragButton: NSButton {
  var windowToMove: (() -> NSWindow?)?
  var onContextMenu: ((NSEvent, NSView) -> Void)?

  override func rightMouseDown(with event: NSEvent) {
    if let onContextMenu { onContextMenu(event, self) } else { super.rightMouseDown(with: event) }
  }

  override func mouseDown(with event: NSEvent) {
    guard let target = windowToMove?(), let trackingWindow = window else {
      super.mouseDown(with: event)
      return
    }
    if !trackDrag(of: target, from: trackingWindow), let action {
      NSApp.sendAction(action, to: self.target, from: self)
    }
  }
}

/// Panel background: dragging anywhere on it that isn't a control also moves the main window.
/// Content of the expanded translucent panel: hosts the floating OSC and reports pointer hover.
/// Dragging its empty areas moves the window, like the mini panel.
final class TranslucentHoverContainer: NSView {
  var windowToMove: (() -> NSWindow?)?
  var onHover: ((Bool) -> Void)?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                   owner: self, userInfo: nil))
  }

  override func mouseEntered(with event: NSEvent) { onHover?(true) }

  override func mouseExited(with event: NSEvent) { onHover?(false) }

  override func mouseDown(with event: NSEvent) {
    guard let target = windowToMove?(), let trackingWindow = window else {
      super.mouseDown(with: event)
      return
    }
    _ = trackDrag(of: target, from: trackingWindow)
  }
}

final class TranslucentPanelBackground: NSVisualEffectView {
  var windowToMove: (() -> NSWindow?)?
  var onContextMenu: ((NSEvent, NSView) -> Void)?
  var onHover: ((Bool) -> Void)?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                   owner: self, userInfo: nil))
  }

  override func mouseEntered(with event: NSEvent) { onHover?(true) }

  override func mouseExited(with event: NSEvent) { onHover?(false) }

  override func rightMouseDown(with event: NSEvent) {
    if let onContextMenu { onContextMenu(event, self) } else { super.rightMouseDown(with: event) }
  }

  override func mouseDown(with event: NSEvent) {
    guard let target = windowToMove?(), let trackingWindow = window else {
      super.mouseDown(with: event)
      return
    }
    _ = trackDrag(of: target, from: trackingWindow)
  }
}
