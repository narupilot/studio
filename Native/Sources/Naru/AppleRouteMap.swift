import AppKit
import MapKit
import SwiftUI

private enum RouteInk {
    static let base = NSColor(srgbRed: 0.10, green: 0.31, blue: 0.53, alpha: 1).cgColor
    static let comparison = NSColor(srgbRed: 0.94, green: 0.45, blue: 0.12, alpha: 1).cgColor
    static let analysis = NSColor(srgbRed: 0.66, green: 0.23, blue: 0.77, alpha: 1).cgColor
    static let progress = NSColor(srgbRed: 0.00, green: 0.57, blue: 0.63, alpha: 1).cgColor
    static let halo = NSColor.white.withAlphaComponent(0.9).cgColor
}

private func mapPoint(_ point: CGPoint, in rect: MKMapRect) -> MKMapPoint {
    MKMapPoint(x: rect.minX + Double(point.x) * rect.size.width,
               y: rect.minY + Double(point.y) * rect.size.height)
}

private func routePath(_ samples: [MapSample], in rect: MKMapRect) -> CGPath {
    let path = CGMutablePath()
    for (i, sample) in samples.enumerated() {
        let p = mapPoint(sample.point, in: rect)
        let q = CGPoint(x: p.x, y: p.y)
        if i == 0 || sample.breakBefore { path.move(to: q) }
        else { path.addLine(to: q) }
    }
    return path
}

private struct RouteChunk {
    let start: Int
    let end: Int
    let path: CGPath
}

/// One overlay keeps the map's own labels and attribution unobstructed.
private final class AppleRouteOverlay: NSObject, MKOverlay {
    let boundingMapRect: MKMapRect
    var coordinate: CLLocationCoordinate2D { MKMapPoint(x: boundingMapRect.midX, y: boundingMapRect.midY).coordinate }
    let rect: MKMapRect
    let samples: [MapSample]
    let base: CGPath
    let comparison: CGPath
    let chunks: [RouteChunk]
    private let lock = NSLock()
    private var highlight: CGPath
    private var completed = 0
    private var partial: CGPath = CGMutablePath()

    init(projection: GPSProjection, rect: MKMapRect, analysis: ClosedRange<Double>) {
        self.rect = rect
        // A little room around the route also covers strokes at the edge.
        boundingMapRect = rect.insetBy(dx: -rect.size.width * 0.02, dy: -rect.size.height * 0.02)
        samples = projection.primary
        base = routePath(projection.primary, in: rect)
        comparison = routePath(projection.comparison, in: rect)
        highlight = CGMutablePath()
        var pieces: [RouteChunk] = []
        if projection.primary.count > 1 {
            var start = 0
            while start < projection.primary.count - 1 {
                let end = min(start + 64, projection.primary.count - 1)
                pieces.append(RouteChunk(start: start, end: end,
                    path: routePath(Array(projection.primary[start...end]), in: rect)))
                start = end
            }
        }
        chunks = pieces
        super.init()
        setAnalysis(projection, range: analysis)
    }

    func setAnalysis(_ projection: GPSProjection, range: ClosedRange<Double>) {
        let transform = CGAffineTransform(a: rect.size.width, b: 0, c: 0, d: rect.size.height,
                                          tx: rect.minX, ty: rect.minY)
        let path = projection.section(range).cgPath.copy(using: [transform]) ?? CGMutablePath()
        lock.lock()
        highlight = path
        lock.unlock()
    }

    // Reuse complete chunks and construct only the currently traversed piece.
    func setTime(_ time: Double) {
        let path = CGMutablePath()
        var count = 0
        for chunk in chunks {
            if time >= samples[chunk.end].t {
                count += 1
                continue
            }
            guard time >= samples[chunk.start].t else { break }
            let start = mapPoint(samples[chunk.start].point, in: rect)
            path.move(to: CGPoint(x: start.x, y: start.y))
            if chunk.start < chunk.end {
                for i in (chunk.start + 1)...chunk.end {
                    let a = samples[i - 1], b = samples[i]
                    let p = mapPoint(b.point, in: rect)
                    if time >= b.t {
                        if b.breakBefore { path.move(to: CGPoint(x: p.x, y: p.y)) }
                        else { path.addLine(to: CGPoint(x: p.x, y: p.y)) }
                    } else {
                        if !b.breakBefore && b.t > a.t {
                            let f = max(0, min(1, (time - a.t) / (b.t - a.t)))
                            let q = mapPoint(a.point, in: rect)
                            path.addLine(to: CGPoint(x: q.x + f * (p.x - q.x), y: q.y + f * (p.y - q.y)))
                        }
                        break
                    }
                }
            }
            break
        }
        lock.lock()
        completed = count
        partial = path
        lock.unlock()
    }

    // Restrict redraws during playback to the segments that changed.
    func dirtyRect(from old: Double, to new: Double, padding: Double) -> MKMapRect? {
        guard samples.count > 1, old.isFinite, new.isFinite, old != new else { return nil }
        func lowerBound(_ time: Double) -> Int {
            var lo = 0, hi = samples.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if samples[mid].t < time { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        let first = max(0, lowerBound(min(old, new)) - 1)
        let last = min(samples.count - 1, lowerBound(max(old, new)))
        guard first <= last else { return nil }
        let p = mapPoint(samples[first].point, in: rect)
        var minX = p.x, maxX = p.x, minY = p.y, maxY = p.y
        for i in first...last {
            let q = mapPoint(samples[i].point, in: rect)
            minX = min(minX, q.x); maxX = max(maxX, q.x)
            minY = min(minY, q.y); maxY = max(maxY, q.y)
        }
        return MKMapRect(x: minX - padding, y: minY - padding,
                         width: maxX - minX + 2 * padding, height: maxY - minY + 2 * padding)
    }

    func paths() -> (CGPath, Int, CGPath) {
        lock.lock()
        defer { lock.unlock() }
        return (highlight, completed, partial)
    }
}

private final class AppleRouteRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let route = overlay as? AppleRouteOverlay, zoomScale > 0 else { return }
        let origin = point(for: MKMapPoint(x: 0, y: 0))
        let unit = point(for: MKMapPoint(x: 1, y: 1))
        let scale = CGFloat(zoomScale)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: unit.x - origin.x, y: unit.y - origin.y)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        func stroke(_ path: CGPath, color: CGColor, width: CGFloat, dash: [CGFloat] = []) {
            context.setStrokeColor(color)
            context.setLineWidth(width / scale)
            context.setLineDash(phase: 0, lengths: dash.map { $0 / scale })
            context.addPath(path)
            context.strokePath()
        }
        let (highlight, completed, partial) = route.paths()
        stroke(route.base, color: RouteInk.halo, width: 7)
        stroke(route.base, color: RouteInk.base, width: 4)
        stroke(route.comparison, color: RouteInk.halo, width: 5, dash: [5, 5])
        stroke(route.comparison, color: RouteInk.comparison, width: 3, dash: [5, 5])
        stroke(highlight, color: RouteInk.analysis, width: 5)
        for chunk in route.chunks.prefix(completed) {
            let bounds = chunk.path.boundingBoxOfPath
            if !bounds.isNull && bounds.intersects(CGRect(x: mapRect.minX, y: mapRect.minY, width: mapRect.size.width, height: mapRect.size.height).insetBy(dx: -10 / scale, dy: -10 / scale)) {
                stroke(chunk.path, color: RouteInk.progress, width: 3)
            }
        }
        stroke(partial, color: RouteInk.progress, width: 3)
    }
}

private final class RoutePin: NSObject, MKAnnotation {
    enum Kind { case start, end, playhead }
    let kind: Kind
    @objc dynamic var coordinate: CLLocationCoordinate2D
    init(_ kind: Kind, point: MKMapPoint) {
        self.kind = kind
        coordinate = point.coordinate
    }
}

private final class RoutePinView: MKAnnotationView {
    override func draw(_ dirtyRect: NSRect) {
        guard let pin = annotation as? RoutePin else { return }
        let color: NSColor
        switch pin.kind {
        case .start: color = .systemGreen
        case .end: color = .systemRed
        case .playhead: color = .systemTeal
        }
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2))
        NSColor.white.setFill()
        circle.fill()
        color.setStroke()
        circle.lineWidth = 2
        circle.stroke()
        if pin.kind == .playhead {
            color.setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 5, dy: 5)).fill()
        }
    }
}

/// Observe gestures without consuming MapKit's native event handling.
private final class InteractiveRouteMap: MKMapView {
    var onInteraction: (() -> Void)?
    var prepareTap: ((CGPoint) -> (() -> Void)?)?
    var fitRect: MKMapRect?
    private var fittedSize = CGSize.zero
    func fit(_ rect: MKMapRect) {
        fitRect = rect
        fittedSize = .zero
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let fitRect, bounds.width > 32, bounds.height > 32,
              bounds.size != fittedSize else { return }
        fittedSize = bounds.size
        let pad = min(32, min(bounds.width,bounds.height) * 0.15)
        setVisibleMapRect(fitRect, edgePadding: NSEdgeInsets(top: pad, left: pad, bottom: pad, right: pad), animated: false)
    }

    private func takeControl() {
        pendingTap?.cancel()
        fitRect = nil
        onInteraction?()
    }
    private var monitor: Any?
    private var down: CGPoint?
    private var dragged = false
    private var pendingTap: DispatchWorkItem?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        pendingTap?.cancel()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .scrollWheel, .magnify]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            let p = self.convert(event.locationInWindow, from: nil)
            switch event.type {
            case .leftMouseDown:
                self.down = self.bounds.contains(p) ? p : nil
                self.dragged = false
                if event.clickCount > 1 {
                    self.pendingTap?.cancel()
                    if self.down != nil { self.takeControl() }
                }
            case .leftMouseDragged:
                if let down = self.down, hypot(p.x - down.x, p.y - down.y) > 4, !self.dragged {
                    self.dragged = true
                    self.takeControl()
                }
            case .leftMouseUp:
                if self.down != nil && !self.dragged && self.bounds.contains(p) && event.clickCount == 1 {
                    self.pendingTap?.cancel()
                    // Hit-test now, before following the car moves the map.
                    self.down = nil
                    guard let fire = self.prepareTap?(p) else { return event }
                    let work = DispatchWorkItem(block: fire)
                    self.pendingTap = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
                }
                self.down = nil
            case .scrollWheel, .magnify:
                if self.bounds.contains(p) { self.takeControl() }
            default: break
            }
            return event
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        pendingTap?.cancel()
    }
}

struct AppleRouteMap: NSViewRepresentable {
    let projection: GPSProjection
    let time: Double
    let analysis: ClosedRange<Double>
    @Binding var follow: Bool
    let fitToken: Int
    let onPick: ([Double]) -> Void
    let onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> MKMapView {
        let map = InteractiveRouteMap(frame: .zero)
        map.delegate = context.coordinator
        map.mapType = .standard
        map.showsUserLocation = false
        map.userTrackingMode = .none
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.showsCompass = false
        map.showsScale = true
        let coordinator = context.coordinator
        map.onInteraction = { [weak coordinator] in coordinator?.userInteraction() }
        map.prepareTap = { [weak coordinator, weak map] p in
            guard let coordinator, let map, let rect = coordinator.overlay?.rect else { return nil }
            // Build the normalized-route to screen transform from three map points.
            func screen(_ x: Double, _ y: Double) -> CGPoint {
                let coordinate = MKMapPoint(x: rect.minX + x * rect.size.width,
                                            y: rect.minY + y * rect.size.height).coordinate
                return map.convert(coordinate, toPointTo: map)
            }
            let a = screen(0, 0), b = screen(1, 0), c = screen(0, 1)
            let transform = CGAffineTransform(a: b.x - a.x, b: b.y - a.y,
                c: c.x - a.x, d: c.y - a.y, tx: a.x, ty: a.y)
            let candidates = coordinator.parent.projection.candidates(at: p, transform: transform)
            guard !candidates.isEmpty else { return nil }
            return { [weak coordinator] in coordinator?.parent.onPick(candidates) }
        }
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let rect = projection.geographicRect else { return }
        let changed = c.projectionID != projection.id
        if changed {
            if let overlay = c.overlay { map.removeOverlay(overlay) }
            map.removeAnnotations(c.pins)
            let overlay = AppleRouteOverlay(projection: projection, rect: rect, analysis: analysis)
            overlay.setTime(time)
            c.overlay = overlay
            c.projectionID = projection.id
            c.analysis = analysis
            c.lastTime = time
            c.pins = []
            if let first = projection.primary.first {
                c.pins.append(RoutePin(.start, point: mapPoint(first.point, in: rect)))
            }
            if let last = projection.primary.last {
                c.pins.append(RoutePin(.end, point: mapPoint(last.point, in: rect)))
            }
            let playhead = RoutePin(.playhead, point: MKMapPoint(x: rect.midX, y: rect.midY))
            c.playhead = playhead
            map.addOverlay(overlay, level: .aboveRoads)
            map.addAnnotations(c.pins)
        } else if c.analysis != analysis, let overlay = c.overlay {
            overlay.setAnalysis(projection, range: analysis)
            c.analysis = analysis
            map.renderer(for: overlay)?.setNeedsDisplay()
        }
        if c.lastTime != time, let overlay = c.overlay {
            let previous = c.lastTime
            overlay.setTime(time)
            c.lastTime = time
            if let renderer = map.renderer(for: overlay) {
                let padding = max(1, map.visibleMapRect.size.width / Double(max(1, map.bounds.width))) * 12
                if let previous, let dirty = overlay.dirtyRect(from: previous, to: time, padding: padding) {
                    renderer.setNeedsDisplay(dirty)
                } else {
                    renderer.setNeedsDisplay()
                }
            }
        }
        if let playhead = c.playhead {
            if let point = projection.point(at: time) {
                let coordinate = mapPoint(point, in: rect).coordinate
                if playhead.coordinate.latitude != coordinate.latitude || playhead.coordinate.longitude != coordinate.longitude {
                    playhead.coordinate = coordinate
                }
                if !c.pins.contains(where: { $0 === playhead }) {
                    c.pins.append(playhead)
                    map.addAnnotation(playhead)
                }
            } else if c.pins.contains(where: { $0 === playhead }) {
                map.removeAnnotation(playhead)
                c.pins.removeAll { $0 === playhead }
            }
        }
        let fit = c.fitToken != fitToken
        let interactive = map as? InteractiveRouteMap
        if fit { c.fitToken = fitToken; c.automaticFit = true }
        if follow { c.automaticFit = false; interactive?.fitRect = nil }
        if c.automaticFit && (fit || changed) {
            interactive?.fit(projection.geographicBounds ?? rect)
        } else if follow && (changed || c.lastFollowTime != time || !c.wasFollowing),
                  let point = projection.point(at: time) {
            map.setCenter(mapPoint(point, in: rect).coordinate, animated: false)
        }
        c.lastFollowTime = time
        c.wasFollowing = follow
    }

    static func dismantleNSView(_ map: MKMapView, coordinator: Coordinator) {
        if let interactive = map as? InteractiveRouteMap {
            interactive.onInteraction = nil
            interactive.prepareTap = nil
        }
        map.delegate = nil
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: AppleRouteMap
        fileprivate var overlay: AppleRouteOverlay?
        var projectionID: UUID?
        var analysis: ClosedRange<Double>?
        var lastTime: Double?
        var lastFollowTime: Double?
        var fitToken: Int?
        var automaticFit = true
        var wasFollowing = false
        fileprivate var pins: [RoutePin] = []
        fileprivate var playhead: RoutePin?
        init(_ parent: AppleRouteMap) { self.parent = parent }

        func userInteraction() {
            automaticFit = false
            guard parent.follow else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.parent.follow = false
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if overlay is AppleRouteOverlay { return AppleRouteRenderer(overlay: overlay) }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let pin = annotation as? RoutePin else { return nil }
            let key = "NaruRoutePin"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: key) as? RoutePinView)
                ?? RoutePinView(annotation: pin, reuseIdentifier: key)
            view.annotation = pin
            let size: CGFloat = pin.kind == .playhead ? 20 : 14
            view.frame = CGRect(x: 0, y: 0, width: size, height: size)
            view.centerOffset = .zero
            view.canShowCallout = false
            view.layer?.zPosition = pin.kind == .playhead ? 10 : 1
            view.needsDisplay = true
            return view
        }

        func mapViewDidFailLoadingMap(_ mapView: MKMapView, withError error: Error) {
            let message = "지도 데이터를 불러오지 못했습니다. 오프라인 경로를 표시합니다."
            DispatchQueue.main.async { [weak self] in self?.parent.onFailure(message) }
        }
    }
}
