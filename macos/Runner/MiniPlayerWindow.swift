import Cocoa
import FlutterMacOS

/// macOS 小窗播放：把同一个 Flutter 视图（一个引擎、一路播放器）搬进一枚
/// 独立的悬浮小窗，与 Windows 的 MiniPlayerWindow（windows/runner/
/// flutter_window.cpp）同构——主窗口隐藏、小窗接管渲染，退小窗时视图搬回、
/// 主窗口复原。引擎与播放状态都在原 FlutterViewController 上，Dart 侧只是
/// 切到播放页的小窗布局（player_screen 的 _miniPlayer 形态），不需要任何
/// 跨窗口状态同步。
///
/// 通道 `apexduanju/mini_player` 的方法与 Windows 语义一致：
/// `enter(bool portrait)` / `exit` / `setOrientation(bool portrait)` /
/// `drag`。失败统一回 `window` 错误码，Dart 捕获后回滚 `_miniPlayer`。
///
/// 与 Windows 的一点结构差异：Windows 的全屏只是无边框窗口，主窗口带着
/// 全屏态隐藏即可；macOS 的原生全屏是独立 Space（window_manager 走
/// `toggleFullScreen`），带着全屏搬视图会和 Space 收缩动画撞车。所以这里
/// 在进小窗前先退全屏、等过渡结束再搬视图；Dart 的 `_isFullscreen` 全程
/// 不变，退小窗时由 Dart 经 window_manager 补回全屏——表现与 Windows 的
/// 「主窗口全程保持全屏」一致。
class MiniPlayerWindowManager: NSObject, NSWindowDelegate {
  private weak var mainWindow: NSWindow?

  /// 强引用：控制器不再挂在任何窗口的 contentViewController 上时，
  /// 唯一持有者就是这里，松手等于销毁引擎。
  private var flutterController: FlutterViewController?

  private var miniWindow: NSWindow?

  /// 小窗当前是否竖屏；横竖各记一份用户缩放过的小窗尺寸（与 Windows
  /// `sizes_[2]` 同一下标约定，初始 384×216 / 216×384）。
  private var portrait = false
  private var sizes: [NSSize] = [
    NSSize(width: 384, height: 216),
    NSSize(width: 216, height: 384),
  ]

  /// 拖动缩放 / 最小化期间收到的 setOrientation 先挂起，结束后再应用
  /// （与 Windows 的 pending_orientation_ 同构）。全屏进小窗时原生先退
  /// 全屏（见类注释），退小窗回到窗口态，补回全屏由 Dart 在 exit 返回后
  /// 经 window_manager 做——exit 保持纯同步，避免与 dispose 里的
  /// `_restoreWindowsWindow` 在全屏过渡中撞车。
  private var pendingOrientation: Bool?

  static func register(
    with registrar: FlutterPluginRegistrar,
    window: NSWindow,
    controller: FlutterViewController
  ) {
    let manager = MiniPlayerWindowManager()
    manager.mainWindow = window
    manager.flutterController = controller
    let channel = FlutterMethodChannel(
      name: "apexduanju/mini_player",
      binaryMessenger: registrar.messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "enter":
        guard let portrait = call.arguments as? Bool else {
          result(FlutterMethodNotImplemented)
          return
        }
        manager.enter(portrait: portrait) { ok in
          if ok {
            result(nil)
          } else {
            result(FlutterError(
              code: "window",
              message: "Could not enter mini player",
              details: nil))
          }
        }
      case "exit":
        if manager.exitMini() {
          result(nil)
        } else {
          result(FlutterError(
            code: "window",
            message: "Could not exit mini player",
            details: nil))
        }
      case "setOrientation":
        guard let portrait = call.arguments as? Bool else {
          result(FlutterMethodNotImplemented)
          return
        }
        if manager.setOrientation(portrait: portrait) {
          result(nil)
        } else {
          result(FlutterError(
            code: "window",
            message: "Could not change mini player mode",
            details: nil))
        }
      case "drag":
        manager.startDrag()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  // MARK: - 进入 / 退出

  private func enter(portrait: Bool, completion: @escaping (Bool) -> Void) {
    if miniWindow != nil {
      completion(true)  // 已在小窗：与 Windows 的 Enter() 一样按成功处理
      return
    }
    guard let main = mainWindow, let controller = flutterController else {
      completion(false)
      return
    }
    self.portrait = portrait
    if main.styleMask.contains(.fullScreen) {
      main.toggleFullScreen(nil)
      // 过渡约 0.4s，2s 超时兜底：宁可退到一半的窗口态开小窗，也不把
      // Dart 的 enter 挂在无响应上（Dart 持有 _windowBusy，期间不会重入）。
      waitFor(
        NSWindow.didExitFullScreenNotification, of: main,
        timeout: 2.0
      ) { [weak self] in
        self?.swapToMini(controller: controller, completion: completion)
      }
      return
    }
    swapToMini(controller: controller, completion: completion)
  }

  private func swapToMini(
    controller: FlutterViewController,
    completion: @escaping (Bool) -> Void
  ) {
    guard let main = mainWindow, miniWindow == nil else {
      completion(false)
      return
    }
    let mini = NSWindow(
      contentRect: miniFrame(portrait: portrait, current: nil),
      styleMask: [.borderless, .resizable],
      backing: .buffered,
      defer: false)
    mini.isReleasedWhenClosed = false
    // 所有 Space 都浮在最上层，对应 Windows 的 WS_EX_TOPMOST：既能跨
    // Space 跟随用户，也避免被遮挡后 AppKit 节流渲染导致画面定格、声音停。
    mini.level = .floating
    mini.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    mini.isMovable = false
    mini.isMovableByWindowBackground = false
    mini.minSize = NSSize(width: 208, height: 156)
    mini.backgroundColor = .black
    mini.isRestorable = false
    mini.tabbingMode = .disallowed
    mini.delegate = self
    // 控制器挂到小窗上：其视图随之成为小窗的 contentView，控制器同时留在
    // 小窗的响应链里（键盘事件才能继续进引擎）。主窗口先解绑——
    // flutter/flutter#186703：FlutterViewController 挂在窗口上会成环，
    // 搬走前必须先摘下来。
    main.contentViewController = nil
    mini.contentViewController = controller
    miniWindow = mini
    main.orderOut(nil)
    mini.makeKeyAndOrderFront(nil)
    completion(true)
  }

  private func exitMini() -> Bool {
    guard let mini = miniWindow, let main = mainWindow, let controller = flutterController else {
      return true  // 没开小窗：与 Windows 的 Exit() 一样按成功处理
    }
    let active = mini.isKeyWindow
    mini.contentViewController = nil
    main.contentViewController = controller
    if active {
      main.makeKeyAndOrderFront(nil)
    } else {
      // 用户焦点在别的应用：把主窗口摆回来但不抢焦点（对应 Windows 的
      // SW_SHOWNA）。
      main.orderFront(nil)
    }
    mini.orderOut(nil)
    miniWindow = nil
    pendingOrientation = nil
    return true
  }

  // MARK: - 尺寸 / 拖动

  private func setOrientation(portrait: Bool) -> Bool {
    self.portrait = portrait
    guard let mini = miniWindow else { return true }
    if mini.inLiveResize || mini.isMiniaturized {
      pendingOrientation = portrait
      return true
    }
    pendingOrientation = nil
    mini.setFrame(miniFrame(portrait: portrait, current: mini.frame), display: true)
    return true
  }

  private func startDrag() {
    guard let mini = miniWindow, let event = NSApp.currentEvent else { return }
    // 进入系统的移动循环，窗口跟随鼠标直至松开——对应 Windows 的
    // SC_MOVE | HTCAPTION。期间主线程跑在事件循环里，松开后才返回。
    mini.performDrag(with: event)
  }

  /// 小窗目标框。位置：已在屏幕上就保持原位（夹回可视区），首次进小窗放
  /// 工作区右下角，与 Windows 的 Place() 一致；visibleFrame 已扣掉菜单栏
  /// 与 Dock，等价于 Windows 的 rcWork。
  private func miniFrame(portrait: Bool, current: NSRect?) -> NSRect {
    let screen = miniWindow?.screen ?? mainWindow?.screen ?? NSScreen.main
    guard let visible = screen?.visibleFrame else {
      return current ?? NSRect(x: 0, y: 0, width: 384, height: 216)
    }
    let margin: CGFloat = 16
    let size = sizes[portrait ? 1 : 0]
    let width = min(size.width, max(1, visible.width - margin * 2))
    let height = min(size.height, max(1, visible.height - margin * 2))
    if let current = current {
      return NSRect(
        x: max(visible.minX, min(current.minX, visible.maxX - width)),
        y: max(visible.minY, min(current.minY, visible.maxY - height)),
        width: width,
        height: height)
    }
    return NSRect(
      x: visible.maxX - width - margin,
      y: visible.minY + margin,
      width: width,
      height: height)
  }

  // MARK: - NSWindowDelegate

  func windowDidEndLiveResize(_ notification: Notification) {
    guard let mini = miniWindow, mini === notification.object as? NSWindow else { return }
    sizes[portrait ? 1 : 0] = mini.frame.size
    applyPendingOrientation()
  }

  func windowDidDeminiaturize(_ notification: Notification) {
    guard let mini = miniWindow, mini === notification.object as? NSWindow else { return }
    applyPendingOrientation()
  }

  private func applyPendingOrientation() {
    guard let pending = pendingOrientation else { return }
    pendingOrientation = nil
    setOrientation(portrait: pending)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    // 小窗没有关闭按钮，这条兜的是 Cmd-W：视图此刻还在小窗里，真关掉会连
    // Flutter 视图一起摘掉，只能走 Dart 的 exit（返回播放窗口按钮 / Esc）。
    // 与 Windows 的 WM_CLOSE 转发主窗口不同——那是应用退出路径；macOS 的
    // Cmd-Q 不经过这里，不受影响。
    return false
  }

  // MARK: - 工具

  /// 等一份通知或超时，先到者触发 [then]（都回主线程，且只触发一次）。
  private func waitFor(
    _ name: Notification.Name,
    of object: AnyObject,
    timeout: TimeInterval,
    then: @escaping () -> Void
  ) {
    var done = false
    var observer: NSObjectProtocol?
    observer = NotificationCenter.default.addObserver(
      forName: name, object: object, queue: .main
    ) { _ in
      guard !done else { return }
      done = true
      if let observer = observer {
        NotificationCenter.default.removeObserver(observer)
      }
      then()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
      guard !done else { return }
      done = true
      if let observer = observer {
        NotificationCenter.default.removeObserver(observer)
      }
      then()
    }
  }
}
