import SwiftUI
import AppKit

/// A persistent transport for both timelines. Only the fixed-width time field
/// subscribes to the clock. Menus are built when opened, including at narrow widths.
struct PlaybackControls: NSViewRepresentable {
    let clock: RouteClock
    let expanded: Bool
    let toggle: () -> Void
    let edit: (RouteMarker) -> Void

    func makeNSView(context: Context) -> Transport { Transport(clock: clock) }
    func updateNSView(_ view: Transport, context: Context) {
        view.configure(expanded: expanded, playing: clock.playing, rate: clock.playbackRate,
                       duration: clock.duration, confirmed: clock.durationKnown,
                       hasMarkers: !clock.markers.isEmpty, loop: clock.loop != nil,
                       toggle: toggle, edit: edit)
    }
    static func dismantleNSView(_ view: Transport, coordinator: ()) { view.stop() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Transport, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 560, height: 37)
    }

    @MainActor final class Transport: NSView {
        private enum Action: Int {
            case tracks, previous, play, next, rate, add, markers, smaller, larger, fit, more
            case fitAnalysis, fitOutput, repeatAnalysis, clearLoop, follow
        }
        private static let rates = [0.25, 0.5, 1, 2, 4]
        private let clock: RouteClock
        private let subscription = UUID()
        private var buttons: [Action: NSButton] = [:]
        private let current = NSTextField(labelWithString: "")
        private let total = NSTextField(labelWithString: "")
        private var toggle: (() -> Void)?
        private var edit: ((RouteMarker) -> Void)?
        private var hasMarkers = false
        private var digits: CGFloat = 0
        private var totalWidth: CGFloat = 0

        init(clock: RouteClock) {
            self.clock = clock
            super.init(frame: .zero)
            add(.previous, "backward.frame.fill", "이전 프레임", "←")
            add(.next, "forward.frame.fill", "다음 프레임", "→")
            add(.add, "bookmark", "마커 추가", "M")
            add(.markers, "list.bullet", "마커 편집")
            add(.smaller, "minus.magnifyingglass", "시간축 축소")
            add(.larger, "plus.magnifyingglass", "시간축 확대")
            add(.fit, "arrow.left.and.right.square", "전체 구간 맞춤")
            add(.rate, "chevron.down", "재생 속도")
            if let button = buttons[.rate] {
                button.imagePosition = .imageTrailing
                button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                button.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
            }
            current.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
            current.alignment = .right
            current.setAccessibilityLabel("현재 재생 위치")
            current.stringValue = RouteClock.timestamp(clock.time, precise: true)
            total.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            total.textColor = .secondaryLabelColor
            total.setAccessibilityLabel("전체 주행 시간")
            for label in [current, total] {
                label.lineBreakMode = .byClipping
                addSubview(label)
            }
            clock.subscribe(subscription) { [weak self] t in
                self?.current.stringValue = RouteClock.timestamp(t, precise: true)
            }
        }
        required init?(coder: NSCoder) { nil }
        func stop() { clock.unsubscribe(subscription) }

        private func add(_ action: Action, _ symbol: String, _ title: String, _ key: String? = nil) {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            let button: NSButton
            if let existing = buttons[action] {
                button = existing
            } else {
                button = NSButton(frame: .zero)
                button.title = ""
                button.target = self
                button.action = #selector(press(_:))
                button.tag = action.rawValue
                button.setAccessibilityIdentifier("naru.transport.\(action)")
                button.bezelStyle = .accessoryBarAction
                button.showsBorderOnlyWhileMouseInside = true
                button.imagePosition = .imageOnly
                button.symbolConfiguration = .init(pointSize: action == .play ? 15 : 13, weight: .medium)
                buttons[action] = button
                addSubview(button)
            }
            button.image = image
            button.setAccessibilityLabel(title)
            button.toolTip = title + (key.map { " · " + $0 } ?? "")
        }
        private func speed(_ value: Double) -> String {
            value.formatted(.number.precision(.fractionLength(0...2))) + "×"
        }
        func configure(expanded: Bool, playing: Bool, rate: Double, duration: Double,
                       confirmed: Bool, hasMarkers: Bool, loop: Bool,
                       toggle: @escaping () -> Void, edit: @escaping (RouteMarker) -> Void) {
            self.toggle = toggle
            self.edit = edit
            self.hasMarkers = hasMarkers
            add(.tracks, expanded ? "chevron.down" : "chevron.up", expanded ? "트랙 접기" : "구간과 트랙 펼치기")
            add(.play, playing ? "pause.fill" : "play.fill", playing ? "일시 정지" : "재생", "Space")
            add(.more, loop ? "repeat.circle.fill" : "ellipsis.circle", loop ? "반복 중 · 구간 설정" : "구간 맞춤 및 반복")
            buttons[.rate]?.title = speed(rate)
            buttons[.rate]?.setAccessibilityValue(speed(rate))
            total.stringValue = (confirmed ? "/ " : "/ ≈ ") + RouteClock.timestamp(duration)
            let longest = RouteClock.timestamp(duration, precise: true) as NSString
            digits = ceil(longest.size(withAttributes: [.font: current.font ?? NSFont.systemFont(ofSize: 14)]).width) + 6
            totalWidth = ceil(total.intrinsicContentSize.width) + 4
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let width = bounds.width
            var left: CGFloat = 6
            func place(_ action: Action, _ size: CGFloat = 29, show: Bool = true) {
                guard let button = buttons[action] else { return }
                button.isHidden = !show
                guard show else { return }
                button.frame = NSRect(x: left, y: floor(bounds.midY - 13), width: size, height: 26)
                left += size
            }
            place(.tracks)
            left += 6
            place(.previous)
            place(.play, 32)
            place(.next)
            left += 4
            current.frame = NSRect(x: left, y: floor(bounds.midY - 9), width: digits, height: 19)
            left += digits + 3
            total.isHidden = width < left + totalWidth + 145
            if !total.isHidden {
                total.frame = NSRect(x: left, y: floor(bounds.midY - 8), width: totalWidth, height: 17)
                left += totalWidth
            }
            place(.rate, 61)
            left += 7
            place(.add, show: width >= left + 71)
            place(.markers, show: hasMarkers && width >= left + 71)
            let zoom = width >= left + 132
            left = width - (zoom ? 122 : 35)
            place(.smaller, show: zoom)
            place(.larger, show: zoom)
            place(.fit, show: zoom)
            place(.more)
        }

        @objc private func press(_ sender: NSButton) {
            guard let action = Action(rawValue: sender.tag) else { return }
            if action == .rate || action == .markers || action == .more {
                menu(for: action).popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
            } else { performAction(action) }
        }
        private func performAction(_ action: Action) {
            switch action {
            case .tracks: toggle?()
            case .previous: clock.step(-1)
            case .play: clock.toggle()
            case .next: clock.step(1)
            case .add: clock.mark()
            case .smaller: clock.zoom(0.7)
            case .larger: clock.zoom(1.4)
            case .fit: clock.fit()
            case .follow: clock.followPlayhead.toggle()
            case .fitAnalysis: clock.fitSelection(.analysis)
            case .fitOutput: clock.fitSelection(.output)
            case .repeatAnalysis: clock.copyRange(from: .analysis, to: .loop)
            case .clearLoop: clock.setRange(.loop, nil)
            case .more, .markers, .rate: break
            }
        }
        private func menu(for action: Action) -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            @discardableResult func item(_ title: String, _ key: Action, enabled: Bool = true) -> NSMenuItem {
                let entry = menu.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
                entry.target = self
                entry.tag = key.rawValue
                entry.isEnabled = enabled
                return entry
            }
            if action == .rate {
                for rate in Self.rates {
                    let entry = item(speed(rate), .rate)
                    entry.representedObject = rate
                    entry.state = clock.playbackRate == rate ? .on : .off
                }
            } else if action == .markers {
                for marker in clock.markers {
                    item(marker.title + " · " + RouteClock.timestamp(marker.time, precise: true), .markers)
                        .representedObject = marker.id
                }
            } else {
                if buttons[.add]?.isHidden == true { item("마커 추가", .add) }
                if hasMarkers && buttons[.markers]?.isHidden == true {
                    item("마커 편집", .markers).submenu = self.menu(for: .markers)
                }
                if buttons[.fit]?.isHidden == true {
                    item("시간축 축소", .smaller)
                    item("시간축 확대", .larger)
                    item("전체 구간 맞춤", .fit)
                    menu.addItem(.separator())
                }
                item("재생 위치 따라가기", .follow).state = clock.followPlayhead ? .on : .off
                item("분석 구간 맞춤", .fitAnalysis, enabled: clock.range(.analysis) != nil)
                item("내보내기 구간 맞춤", .fitOutput, enabled: clock.range(.output) != nil)
                menu.addItem(.separator())
                item("분석 구간 반복", .repeatAnalysis, enabled: clock.range(.analysis) != nil)
                if clock.loop != nil { item("반복 해제", .clearLoop) }
            }
            return menu
        }
        @objc private func choose(_ sender: NSMenuItem) {
            guard let key = Action(rawValue: sender.tag) else { return }
            if key == .rate, let value = sender.representedObject as? Double {
                clock.playbackRate = value
            } else if key == .markers, let id = sender.representedObject as? UUID,
                      let marker = clock.markers.first(where: { $0.id == id }) {
                edit?(marker)
            } else { performAction(key) }
        }
    }
}
