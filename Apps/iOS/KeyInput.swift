import KadaCore
import SwiftUI
import UIKit

/// Invisible text field that brings up the system keyboard, so every input
/// method and dictation works. Text leaves as soon as it is committed.
final class KeyInputView: UITextView, UITextViewDelegate {
    private let model: DesktopModel
    private lazy var bar = HostedInput(KeyboardBar(model: model), height: KeyboardBar.height)

    init(model: DesktopModel) {
        self.model = model
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        accessibilityIdentifier = "keyInput"
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ on: Bool) {
        guard on != isFirstResponder else { return }
        if on { becomeFirstResponder(); return }
        text = ""
        resignFirstResponder()
        // Keys of a hardware keyboard go there.
        superview?.becomeFirstResponder()
    }

    override var inputAccessoryView: UIView? { get { bar } set {} }

    // Reported as non-empty, so holding delete keeps repeating.
    override var hasText: Bool { true }

    override func deleteBackward() {
        if text.isEmpty { model.press(KeyMap.delete) } else { super.deleteBackward() }
    }

    func textViewDidChange(_ textView: UITextView) {
        guard markedTextRange == nil else {
            model.composing = markedTextRange.flatMap(text(in:)) ?? ""
            return
        }
        model.composing = ""
        guard !text.isEmpty else { return }
        let committed: String = text
        text = ""
        model.commit(committed)
    }

    /// The system took the keyboard away, for example with its own dismiss key.
    func textViewDidEndEditing(_ textView: UITextView) {
        if model.keyboard == .text, window != nil { model.closeKeyboard() }
    }

    // With a hardware keyboard attached, special keys and shortcuts go through raw.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses {
            guard let key = p.key else { continue }
            let special = key.keyCode.rawValue >= 0x3A && key.keyCode.rawValue <= 0x52 || key.keyCode == .keyboardEscape || key.keyCode == .keyboardTab
            if special || !key.modifierFlags.isDisjoint(with: [.command, .control]) {
                model.session.chord(Self.modifiers(key.modifierFlags), UInt16(key.keyCode.rawValue))
                return
            }
        }
        super.pressesBegan(presses, with: event)
    }

    private static func modifiers(_ f: UIKeyModifierFlags) -> [UInt16] {
        let all: [(UIKeyModifierFlags, UInt16)] = [
            (.control, KeyMap.leftControl), (.alternate, KeyMap.leftOption), (.shift, KeyMap.leftShift), (.command, KeyMap.leftCommand),
        ]
        return all.filter { f.contains($0.0) }.map(\.1)
    }
}

/// SwiftUI content with a fixed height, usable as an accessory bar.
final class HostedInput: UIInputView {
    private let host: UIViewController
    private let height: CGFloat

    init(_ content: some View, height: CGFloat) {
        host = UIHostingController(rootView: AnyView(content))
        self.height = height
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: height), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        translatesAutoresizingMaskIntoConstraints = false
        let v = host.view!
        v.backgroundColor = .clear
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor), v.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            v.topAnchor.constraint(equalTo: topAnchor), v.heightAnchor.constraint(equalToConstant: height),
            bottomAnchor.constraint(greaterThanOrEqualTo: v.bottomAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: height) }
}
