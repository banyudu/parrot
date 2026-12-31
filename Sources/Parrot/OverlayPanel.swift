import AppKit
import QuartzCore

private let kMinHUDW: CGFloat = 176
private let kMaxHUDW: CGFloat = 520
private let kHeaderH: CGFloat = 36
private let kPadH: CGFloat = 14
private let kPadV: CGFloat = 8
private let kBarCount = 11
private let kBarWidth: CGFloat = 3
private let kBarGap: CGFloat = 2.5
private let kBarMaxH: CGFloat = 20
private let kBarMinH: CGFloat = 4
private let kIdleH: CGFloat = 6

final class OverlayPanel {
    private enum Mode {
        case hidden
        case waking
        case recording
        case processing
        case done
        case copied
        case error
        case notice
        case learn
    }

    private let panel: NSPanel
    private let glassView: NSVisualEffectView
    private let waveView: WaveBarView
    private let dotView: DotView
    private let statusLabel: NSTextField
    private let hintLabel: NSTextField
    private let previewLabel: NSTextField
    private let actionRow: NSStackView
    private let rememberButton: NSButton
    private let dismissButton: NSButton

    private var animTimer: Timer?
    private var dismissTimer: Timer?
    private var recordingStartTime: Date?
    private var mode: Mode = .hidden

    private var confirmedPreview = ""
    private var provisionalPreview = ""
    private var modeHint = ""
    private var onLearnRemember: (() -> Void)?
    private var onLearnDismiss: (() -> Void)?

    var audioLevel: Float = 0
    private var anchorRect: CGRect?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: kMinHUDW, height: kHeaderH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating + 1
        panel.isOpaque = false
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0

        glassView = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: kMinHUDW, height: kHeaderH))
        glassView.material = .hudWindow
        glassView.blendingMode = .behindWindow
        glassView.state = .active
        glassView.appearance = NSAppearance(named: .vibrantDark)
        glassView.wantsLayer = true
        glassView.layer?.cornerRadius = 18
        glassView.layer?.masksToBounds = true
        glassView.layer?.borderWidth = 1
        glassView.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        panel.contentView = glassView

        let barsW = CGFloat(kBarCount) * kBarWidth + CGFloat(kBarCount - 1) * kBarGap
        waveView = WaveBarView(frame: NSRect(x: kPadH, y: (kHeaderH - kBarMaxH) / 2, width: barsW, height: kBarMaxH))
        waveView.isHidden = true
        glassView.addSubview(waveView)

        let dotSize: CGFloat = 9
        dotView = DotView(frame: NSRect(x: kPadH, y: (kHeaderH - dotSize) / 2, width: dotSize, height: dotSize))
        dotView.isHidden = true
        glassView.addSubview(dotView)

        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 1
        glassView.addSubview(statusLabel)

        hintLabel = NSTextField(labelWithString: "")
        hintLabel.font = .systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        hintLabel.alignment = .right
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.maximumNumberOfLines = 1
        glassView.addSubview(hintLabel)

        previewLabel = NSTextField(wrappingLabelWithString: "")
        previewLabel.font = .systemFont(ofSize: 13, weight: .regular)
        previewLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        previewLabel.lineBreakMode = .byTruncatingHead
        previewLabel.maximumNumberOfLines = 3
        previewLabel.isHidden = true
        glassView.addSubview(previewLabel)

        rememberButton = NSButton(title: "Remember", target: nil, action: nil)
        rememberButton.bezelStyle = .rounded
        rememberButton.controlSize = .small
        rememberButton.font = .systemFont(ofSize: 11.5, weight: .semibold)

        dismissButton = NSButton(title: "Dismiss", target: nil, action: nil)
        dismissButton.bezelStyle = .rounded
        dismissButton.controlSize = .small
        dismissButton.font = .systemFont(ofSize: 11.5, weight: .regular)

        actionRow = NSStackView(views: [rememberButton, dismissButton])
        actionRow.orientation = .horizontal
        actionRow.spacing = 8
        actionRow.isHidden = true
        glassView.addSubview(actionRow)

        rememberButton.target = self
        rememberButton.action = #selector(onTapRemember)
        dismissButton.target = self
        dismissButton.action = #selector(onTapDismiss)
    }

    // MARK: - Anchor

    func setAnchor(_ rect: CGRect?) {
        anchorRect = rect
        if mode != .hidden {
            layoutAndPosition()
        }
    }

    private func activeScreen() -> NSScreen? {
        if let anchor = anchorRect {
            let center = NSPoint(x: anchor.midX, y: anchor.midY)
            if let hit = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return hit
            }
        }
        let mouse = NSEvent.mouseLocation
        if let hit = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return hit
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func layoutAndPosition() {
        let hasPreview = !previewLabel.isHidden && !previewLabel.stringValue.isEmpty
        let hasActions = !actionRow.isHidden

        let indicatorW: CGFloat
        if !waveView.isHidden {
            indicatorW = waveView.frame.width
        } else if !dotView.isHidden {
            indicatorW = dotView.frame.width
        } else {
            indicatorW = 0
        }

        let statusSize = statusLabel.attributedStringValue.size()
        let hintSize = hintLabel.stringValue.isEmpty ? .zero : hintLabel.attributedStringValue.size()
        let headerContentW = kPadH * 2
            + (indicatorW > 0 ? indicatorW + 10 : 0)
            + ceil(statusSize.width)
            + (hintSize.width > 0 ? 14 + ceil(hintSize.width) : 0)

        var targetW = max(kMinHUDW, min(kMaxHUDW, headerContentW))

        var previewH: CGFloat = 0
        if hasPreview {
            let naturalW = ceil(previewLabel.attributedStringValue.size().width) + kPadH * 2 + 6
            targetW = max(targetW, min(kMaxHUDW, naturalW))
            let innerW = targetW - kPadH * 2
            let fitted = previewLabel.sizeThatFits(NSSize(width: innerW, height: 68))
            previewH = min(64, max(18, ceil(fitted.height)))
        }
        if hasActions {
            targetW = max(targetW, 280)
        }

        let actionH: CGFloat = hasActions ? 26 : 0
        var totalH = kHeaderH
        if hasPreview { totalH += previewH + kPadV }
        if hasActions { totalH += actionH + kPadV }

        // Position inside the active screen's visibleFrame (multi-monitor safe).
        let visible = activeScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let centerX: CGFloat
        let targetY: CGFloat
        if let anchor = anchorRect, anchor.width > 0 || anchor.height > 0 {
            centerX = anchor.midX
            let belowY = anchor.minY - totalH - 10
            if belowY >= visible.minY + 12 {
                targetY = belowY
            } else {
                targetY = anchor.maxY + 10
            }
        } else {
            centerX = visible.midX
            targetY = visible.minY + min(96, visible.height * 0.11)
        }

        let clampedX = max(visible.minX + 12, min(centerX - targetW / 2, visible.maxX - targetW - 12))
        let clampedY = max(visible.minY + 12, min(targetY, visible.maxY - totalH - 12))

        panel.setFrame(NSRect(x: clampedX, y: clampedY, width: targetW, height: totalH), display: false)
        glassView.frame = NSRect(x: 0, y: 0, width: targetW, height: totalH)
        glassView.layer?.cornerRadius = totalH <= kHeaderH + 2 ? kHeaderH / 2 : 14

        let headerY = totalH - kHeaderH
        var x = kPadH
        if !waveView.isHidden {
            waveView.frame.origin = NSPoint(x: x, y: headerY + (kHeaderH - waveView.frame.height) / 2)
            x += waveView.frame.width + 10
        } else if !dotView.isHidden {
            dotView.frame.origin = NSPoint(x: x, y: headerY + (kHeaderH - dotView.frame.height) / 2)
            x += dotView.frame.width + 10
        }

        let hintW = hintSize.width > 0 ? min(130, ceil(hintSize.width) + 2) : 0
        let statusW = max(20, targetW - x - kPadH - (hintW > 0 ? hintW + 8 : 0))
        let statusH = ceil(statusLabel.fittingSize.height)
        statusLabel.frame = NSRect(
            x: x,
            y: headerY + (kHeaderH - statusH) / 2,
            width: statusW,
            height: statusH
        )
        if hintW > 0 {
            let hintH = ceil(hintLabel.fittingSize.height)
            hintLabel.frame = NSRect(
                x: targetW - kPadH - hintW,
                y: headerY + (kHeaderH - hintH) / 2,
                width: hintW,
                height: hintH
            )
            hintLabel.isHidden = false
        } else {
            hintLabel.isHidden = true
        }

        var cursorY = headerY
        if hasPreview {
            cursorY -= previewH + 2
            previewLabel.frame = NSRect(x: kPadH, y: cursorY, width: targetW - kPadH * 2, height: previewH)
        }

        if hasActions {
            actionRow.frame = NSRect(x: kPadH, y: kPadV, width: targetW - kPadH * 2, height: actionH)
        }
    }

    // MARK: - Public

    func showWakingModel(_ message: String = "Waking model…") {
        clearLearnHandlers()
        dismissTimer?.invalidate()
        dismissTimer = nil
        stopWaveAnimation()
        mode = .waking
        confirmedPreview = ""
        provisionalPreview = ""
        panel.ignoresMouseEvents = true
        waveView.isHidden = true
        dotView.isHidden = false
        dotView.color = .systemOrange
        statusLabel.stringValue = message
        hintLabel.stringValue = "Esc cancel"
        previewLabel.isHidden = true
        previewLabel.stringValue = ""
        actionRow.isHidden = true

        layoutAndPosition()
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        startPulse()
    }

    func showRecording(modeHint: String = "Esc cancel", startupTrace: RecordingStartupTrace? = nil) {
        clearLearnHandlers()
        dismissTimer?.invalidate()
        dismissTimer = nil
        stopPulse()
        mode = .recording
        self.modeHint = modeHint
        recordingStartTime = Date()
        confirmedPreview = ""
        provisionalPreview = ""
        panel.ignoresMouseEvents = true
        dotView.isHidden = true
        waveView.isHidden = false
        waveView.startupTrace = startupTrace
        statusLabel.stringValue = "0:00"
        hintLabel.stringValue = modeHint
        previewLabel.isHidden = true
        previewLabel.stringValue = ""
        actionRow.isHidden = true

        layoutAndPosition()
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        startWaveAnimation()
    }

    func showProcessing(stage: String = "Transcribing…") {
        clearLearnHandlers()
        dismissTimer?.invalidate()
        dismissTimer = nil
        stopWaveAnimation()
        mode = .processing
        panel.ignoresMouseEvents = true
        waveView.isHidden = true
        dotView.isHidden = false
        dotView.color = .systemBlue
        statusLabel.stringValue = stage
        hintLabel.stringValue = "Esc cancel"
        actionRow.isHidden = true

        layoutAndPosition()
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        startPulse()
    }

    func showDone(_ preview: String? = nil) {
        clearLearnHandlers()
        stopWaveAnimation()
        stopPulse()
        mode = .done
        panel.ignoresMouseEvents = true
        waveView.isHidden = true
        dotView.isHidden = false
        dotView.color = .systemGreen
        dotView.layer?.opacity = 1.0
        statusLabel.stringValue = "Inserted"
        hintLabel.stringValue = ""
        actionRow.isHidden = true
        if let preview, !preview.isEmpty {
            setPreviewAttributed(confirmed: preview, provisional: "")
        }
        layoutAndPosition()
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: false) { [weak self] _ in
            self?.hide()
        }
    }

    func showError(_ message: String = "Transcription failed") {
        clearLearnHandlers()
        stopWaveAnimation()
        stopPulse()
        mode = .error
        panel.ignoresMouseEvents = true
        waveView.isHidden = true
        dotView.isHidden = false
        dotView.color = .systemRed
        dotView.layer?.opacity = 1.0
        statusLabel.stringValue = message
        hintLabel.stringValue = ""
        previewLabel.isHidden = true
        actionRow.isHidden = true

        layoutAndPosition()
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 2.4, repeats: false) { [weak self] _ in
            self?.hide()
        }
    }

    func showCopied(_ preview: String? = nil) {
        clearLearnHandlers()
        stopWaveAnimation()
        stopPulse()
        mode = .copied
        panel.ignoresMouseEvents = true
        waveView.isHidden = true
        dotView.isHidden = false
        dotView.color = .systemGreen
        dotView.layer?.opacity = 1.0
        statusLabel.stringValue = "Copied — Press ⌘V"
        hintLabel.stringValue = ""
        actionRow.isHidden = true
        if let preview, !preview.isEmpty {
            setPreviewAttributed(confirmed: preview, provisional: "")
        } else {
            previewLabel.isHidden = true
        }

        layoutAndPosition()
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: false) { [weak self] _ in
            self?.hide()
        }
    }

    func showNotice(_ message: String, duration: TimeInterval = 2.0) {
        clearLearnHandlers()
        stopWaveAnimation()
        stopPulse()
        mode = .notice
        panel.ignoresMouseEvents = true
        waveView.isHidden = true
        dotView.isHidden = true
        statusLabel.stringValue = message
        hintLabel.stringValue = ""
        previewLabel.isHidden = true
        actionRow.isHidden = true

        layoutAndPosition()
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            self?.hide()
        }
    }

    func showLearnPrompt(
        summary: String,
        duration: TimeInterval = 8.0,
        onRemember: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        stopWaveAnimation()
        stopPulse()
        mode = .learn
        onLearnRemember = onRemember
        onLearnDismiss = onDismiss
        panel.ignoresMouseEvents = false
        waveView.isHidden = true
        dotView.isHidden = false
        dotView.color = .systemYellow
        dotView.layer?.opacity = 1.0
        statusLabel.stringValue = "Learn correction?"
        hintLabel.stringValue = ""
        setPreviewAttributed(confirmed: summary, provisional: "")
        actionRow.isHidden = false

        layoutAndPosition()
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            self?.hide()
        }
    }

    func updateText(_ confirmed: String, provisional: String) {
        confirmedPreview = confirmed
        provisionalPreview = provisional
        let combined = (confirmed + provisional).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combined.isEmpty else {
            previewLabel.isHidden = true
            previewLabel.stringValue = ""
            if mode != .hidden { layoutAndPosition() }
            return
        }
        setPreviewAttributed(confirmed: confirmed, provisional: provisional)
        if mode != .hidden {
            layoutAndPosition()
        }
    }

    func hideText() {
        confirmedPreview = ""
        provisionalPreview = ""
        previewLabel.isHidden = true
        previewLabel.stringValue = ""
        if mode != .hidden { layoutAndPosition() }
    }

    func hide() {
        clearLearnHandlers()
        stopWaveAnimation()
        stopPulse()
        dismissTimer?.invalidate()
        dismissTimer = nil
        recordingStartTime = nil
        mode = .hidden
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        panel.alphaValue = 0
        previewLabel.isHidden = true
        previewLabel.stringValue = ""
        actionRow.isHidden = true
    }

    // MARK: - Internals

    @objc private func onTapRemember() {
        let cb = onLearnRemember
        hide()
        cb?()
    }

    @objc private func onTapDismiss() {
        let cb = onLearnDismiss
        hide()
        cb?()
    }

    private func clearLearnHandlers() {
        onLearnRemember = nil
        onLearnDismiss = nil
    }

    private func setPreviewAttributed(confirmed: String, provisional: String) {
        let attr = NSMutableAttributedString()
        let font = NSFont.systemFont(ofSize: 13, weight: .regular)
        if !confirmed.isEmpty {
            attr.append(NSAttributedString(string: confirmed, attributes: [
                .font: font,
                .foregroundColor: NSColor.white.withAlphaComponent(0.94),
            ]))
        }
        if !provisional.isEmpty {
            attr.append(NSAttributedString(string: provisional, attributes: [
                .font: font,
                .foregroundColor: NSColor.white.withAlphaComponent(0.55),
            ]))
        }
        previewLabel.attributedStringValue = attr
        previewLabel.isHidden = false
    }

    private func updateElapsedTimer() {
        guard mode == .recording, let start = recordingStartTime else { return }
        let elapsed = max(0, Int(Date().timeIntervalSince(start)))
        let mins = elapsed / 60
        let secs = elapsed % 60
        let formatted = String(format: "%d:%02d", mins, secs)
        if statusLabel.stringValue != formatted {
            statusLabel.stringValue = formatted
        }
    }

    private func startPulse() {
        stopPulse()
        dotView.wantsLayer = true
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.25
        anim.duration = 0.55
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dotView.layer?.add(anim, forKey: "pulse")
    }

    private func stopPulse() {
        dotView.layer?.removeAnimation(forKey: "pulse")
        dotView.layer?.opacity = 1.0
    }

    private func startWaveAnimation() {
        stopWaveAnimation()
        animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.waveView.audioLevel = self.audioLevel
            self.waveView.tick()
            self.updateElapsedTimer()
        }
    }

    private func stopWaveAnimation() {
        animTimer?.invalidate()
        animTimer = nil
    }
}

// MARK: - WaveBarView

private final class WaveBarView: NSView {
    private var phases: [Double] = (0..<kBarCount).map { _ in Double.random(in: 0...(.pi * 2)) }
    private var time: Double = 0
    var audioLevel: Float = 0
    var startupTrace: RecordingStartupTrace?

    func tick() {
        time += 0.07
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if let trace = startupTrace {
            startupTrace = nil
            trace.mark("First waveform draw")
        }
        let raw = Double(min(audioLevel / 0.04, 1.0))
        let level = sqrt(raw)
        let dynamicMax = kIdleH + CGFloat(level) * (kBarMaxH - kIdleH)

        for i in 0..<kBarCount {
            let freq = 1.6 + Double(i) * 0.4
            let norm = (sin(time * freq + phases[i]) + 1) / 2
            let h = kBarMinH + CGFloat(norm) * (dynamicMax - kBarMinH)
            let x = CGFloat(i) * (kBarWidth + kBarGap)
            let y = (bounds.height - h) / 2

            let rect = NSRect(x: x, y: y, width: kBarWidth, height: h)
            let path = NSBezierPath(roundedRect: rect, xRadius: kBarWidth / 2, yRadius: kBarWidth / 2)

            let alpha = 0.75 + 0.25 * CGFloat(norm)
            NSColor.systemBlue.blended(withFraction: 0.45, of: .white)?.withAlphaComponent(alpha).setFill()
            path.fill()
        }
    }
}

// MARK: - DotView

private final class DotView: NSView {
    var color: NSColor = .white { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}
