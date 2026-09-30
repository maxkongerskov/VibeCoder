//
//  ComposerTextView.swift
//
//  AppKit composer field. SwiftUI TextEditor swallows Return as a newline
//  and does not publish AX set-value into the SwiftUI Binding — C2 send
//  stayed disabled after fill. This view wraps NSTextView so:
//    • AX set-value updates the draft (send enables)
//    • Return sends; Shift+Return inserts a newline
//    • wrap-count height still comes from SwiftUI (1…6 lines)
//

import AppKit
import SwiftUI

struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    var fontSize: CGFloat
    var isFocused: Bool
    var scrollingEnabled: Bool
    var onSubmit: (String) -> Void
    var onTab: (Bool) -> Bool
    var onMove: (Int) -> Bool
    var onEscape: () -> Bool

    func makeCoordinator() -> ComposerTextCoordinator {
        ComposerTextCoordinator()
    }

    func makeNSView(context: Context) -> ComposerScrollView {
        let scroll = ComposerScrollView()
        let tv = scroll.textView
        context.coordinator.scroll = scroll
        applyChrome(tv, fontSize: fontSize)
        bindCoordinator(context.coordinator)
        tv.string = text
        return scroll
    }

    func updateNSView(_ scroll: ComposerScrollView, context: Context) {
        context.coordinator.scroll = scroll
        bindCoordinator(context.coordinator)
        let tv = scroll.textView
        applyChrome(tv, fontSize: fontSize)
        scroll.hasVerticalScroller = scrollingEnabled
        scroll.verticalScroller?.isHidden = !scrollingEnabled
        if tv.string != text {
            tv.suppressDraftPublish = true
            tv.string = text
            tv.suppressDraftPublish = false
        }
        if isFocused {
            if !context.coordinator.didTakeFocus,
               let window = scroll.window, window.isKeyWindow {
                window.makeFirstResponder(tv)
                context.coordinator.didTakeFocus = true
            }
        } else {
            context.coordinator.didTakeFocus = false
        }
    }

    private func bindCoordinator(_ coordinator: ComposerTextCoordinator) {
        coordinator.text = $text
        let tv = coordinator.scroll?.textView
        tv?.onDraftChange = { [weak coordinator] value in
            coordinator?.publish(value)
        }
        tv?.onSubmit = { [weak coordinator] value in
            coordinator?.publish(value)
            onSubmit(value)
        }
        tv?.onTab = onTab
        tv?.onMove = onMove
        tv?.onEscape = onEscape
    }

    private func applyChrome(_ tv: ComposerNSTextView, fontSize: CGFloat) {
        let font = NSFont.systemFont(ofSize: fontSize)
        if tv.font != font {
            tv.font = font
        }
        let color = NSColor(Theme.Palette.primary)
        tv.textColor = color
        tv.insertionPointColor = color
        tv.selectedTextAttributes = [
            .backgroundColor: NSColor.selectedTextBackgroundColor,
            .foregroundColor: color,
        ]
    }
}

final class ComposerTextCoordinator {
    var text: Binding<String> = .constant("")
    weak var scroll: ComposerScrollView?
    var didTakeFocus = false

    func publish(_ value: String) {
        if text.wrappedValue != value {
            text.wrappedValue = value
        }
    }
}

final class ComposerScrollView: NSScrollView {
    let textView = ComposerNSTextView(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        backgroundColor = .clear
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        focusRingType = .none
        contentView.drawsBackground = false
        contentView.backgroundColor = .clear

        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        documentView = textView

        setAccessibilityElement(false)
        setAccessibilityRole(.scrollArea)
        setAccessibilityIdentifier("composer-input-scroll")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        textView.setAccessibilityValue(accessibilityValue)
    }

    override func accessibilityValue() -> Any? {
        textView.string
    }
}

final class ComposerNSTextView: NSTextView {
    var onSubmit: ((String) -> Void)?
    var onDraftChange: ((String) -> Void)?
    var onTab: ((Bool) -> Bool)?
    var onMove: ((Int) -> Bool)?
    var onEscape: (() -> Bool)?
    var suppressDraftPublish = false

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configure() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        smartInsertDeleteEnabled = false
        usesFindBar = false
        drawsBackground = false
        focusRingType = .none
        textContainerInset = NSSize(width: 0, height: 1)
        textContainer?.lineFragmentPadding = 0
        textContainer?.lineBreakMode = .byWordWrapping
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Message")
        setAccessibilityIdentifier("composer-input")
    }

    override var intrinsicContentSize: NSSize {
        if let layout = layoutManager, let container = textContainer {
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            return NSSize(
                width: NSView.noIntrinsicMetric,
                height: ceil(used.height + textContainerInset.height * 2)
            )
        }
        return super.intrinsicContentSize
    }

    override func didChangeText() {
        super.didChangeText()
        invalidateIntrinsicContentSize()
        guard !suppressDraftPublish else { return }
        onDraftChange?(string)
    }

    override func doCommand(by selector: Selector) {
        if selector == #selector(insertNewline(_:))
            || selector == #selector(insertNewlineIgnoringFieldEditor(_:)) {
            handleReturn()
            return
        }
        if selector == #selector(insertLineBreak(_:)) {
            super.insertNewline(nil)
            return
        }
        if selector == #selector(insertTab(_:)) {
            if onTab?(false) == true { return }
        }
        if selector == #selector(insertBacktab(_:)) {
            if onTab?(true) == true { return }
        }
        if selector == #selector(moveUp(_:)) {
            if onMove?(-1) == true { return }
        }
        if selector == #selector(moveDown(_:)) {
            if onMove?(1) == true { return }
        }
        if selector == #selector(cancelOperation(_:)) {
            if onEscape?() == true { return }
        }
        super.doCommand(by: selector)
    }

    /// Tests and AX call this directly. Shift+Return is a newline.
    override func insertNewline(_ sender: Any?) {
        handleReturn()
    }

    private func handleReturn() {
        let shift = NSEvent.modifierFlags.contains(.shift)
        switch ComposerReturnKey.action(shift: shift) {
        case .newline:
            super.insertNewline(nil)
        case .send:
            let draft = string
            if !suppressDraftPublish {
                onDraftChange?(draft)
            }
            onSubmit?(draft)
        }
    }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        let next: String
        if let value = accessibilityValue as? String {
            next = value
        } else if let value = accessibilityValue as? NSString {
            next = value as String
        } else if accessibilityValue == nil {
            next = ""
        } else {
            super.setAccessibilityValue(accessibilityValue)
            return
        }
        if string != next {
            string = next
            didChangeText()
        }
    }

    override func accessibilityValue() -> String? {
        string
    }
}
