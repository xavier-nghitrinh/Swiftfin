//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI
import UIKit

/// Reports every Siri Remote touch and button press in the window.
/// While `swallowInput` is set, the input is also kept from the focused control, so a wake press does not trigger a button.
struct MyTubeRemoteActivityMonitor: UIViewRepresentable {

    let swallowInput: Bool
    let onActivity: () -> Void

    func makeUIView(context: Context) -> MyTubeRemoteActivityView {
        MyTubeRemoteActivityView(onActivity: onActivity)
    }

    func updateUIView(_ view: MyTubeRemoteActivityView, context: Context) {
        view.onActivity = onActivity
        view.swallowInput = swallowInput
    }
}

/// Attaches a recognizer to the window it is in, and removes it when it leaves the window.
final class MyTubeRemoteActivityView: UIView {

    var onActivity: (() -> Void)?

    var swallowInput = false {
        didSet { recognizer?.swallowInput = swallowInput }
    }

    private var recognizer: MyTubeRemoteActivityRecognizer?
    private weak var attachedWindow: UIWindow?

    init(onActivity: @escaping () -> Void) {
        self.onActivity = onActivity
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isUserInteractionEnabled = false
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()

        if let recognizer, let attachedWindow {
            attachedWindow.removeGestureRecognizer(recognizer)
        }
        recognizer = nil
        attachedWindow = nil

        guard let window else { return }

        let recognizer = MyTubeRemoteActivityRecognizer { [weak self] in
            self?.onActivity?()
        }
        recognizer.swallowInput = swallowInput
        window.addGestureRecognizer(recognizer)
        self.recognizer = recognizer
        attachedWindow = window
    }
}

/// Sees touches and presses. It only recognizes a gesture while `swallowInput` is set, which keeps the input from the focused control.
final class MyTubeRemoteActivityRecognizer: UIGestureRecognizer {

    var swallowInput = false {
        didSet {
            cancelsTouchesInView = swallowInput
            cancelsPressesInView = swallowInput
        }
    }

    private let onActivity: () -> Void

    init(onActivity: @escaping () -> Void) {
        self.onActivity = onActivity
        super.init(target: nil, action: nil)

        delaysTouchesBegan = false
        delaysTouchesEnded = false
        allowedPressTypes = [
            UIPress.PressType.select,
            .menu,
            .playPause,
            .upArrow,
            .downArrow,
            .leftArrow,
            .rightArrow,
        ].map { NSNumber(value: $0.rawValue) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        didReceiveInput()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIEvent) {
        super.pressesBegan(presses, with: event)
        didReceiveInput()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        finishSwallowedInput()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        finishSwallowedInput()
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIEvent) {
        super.pressesEnded(presses, with: event)
        finishSwallowedInput()
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIEvent) {
        super.pressesCancelled(presses, with: event)
        finishSwallowedInput()
    }

    private func didReceiveInput() {
        onActivity()

        if swallowInput, state == .possible {
            state = .began
        }
    }

    private func finishSwallowedInput() {
        if state == .began || state == .changed {
            state = .ended
        }
    }
}
