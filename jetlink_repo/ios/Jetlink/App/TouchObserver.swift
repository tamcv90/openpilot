import UIKit

/// Sees every touch in the window without taking any: Auto Dim waits its delay
/// after the last one, so it never dims the screen under a finger.
final class TouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
  private let onTouch: () -> Void

  init(onTouch: @escaping () -> Void) {
    self.onTouch = onTouch
    super.init(target: nil, action: nil)
    cancelsTouchesInView = false
    delaysTouchesBegan = false
    delaysTouchesEnded = false
    delegate = self
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    onTouch()
    state = .failed
  }

  func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
    true
  }

  /// Once, on the app's window.
  @MainActor static func install(_ onTouch: @escaping () -> Void) {
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    for window in windows where !(window.gestureRecognizers ?? []).contains(where: { $0 is TouchObserver }) {
      window.addGestureRecognizer(TouchObserver(onTouch: onTouch))
    }
  }
}
