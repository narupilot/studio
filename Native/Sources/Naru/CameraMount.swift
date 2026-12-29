import Foundation
import Observation
import simd

/// Fine adjustment relative to the *recorded* calibrated device. Position in
/// metres (+forward, +right, +up), angular residuals in degrees of logged RPY.
/// Nothing here supplies missing calibration or rewrites sensor measurements.
struct MountAdjustment: Codable, Sendable, Equatable {
    var roll = 0.0
    var pitch = 0.0
    var yaw = 0.0
    var height = 0.0
    var right = 0.0
    var forward = 0.0
    // A visual near limit, never an estimate of a vehicle's dimensions.
    // Zero shows the full projection, including pixels over the bonnet.
    var roadStart = 5.5
    static let zero = MountAdjustment()
    var valid: Bool {
        (0...10).contains(roadStart) && [roll,pitch,yaw].allSatisfy { abs($0) <= 15 } &&
            [height,right,forward].allSatisfy { abs($0) <= 1 }
    }
    func orientation(_ sample: RoadCalibration) -> SIMD3<Double> {
        sample.rotation + SIMD3(roll,pitch,yaw) * (.pi/180)
    }
}

/// One adjustment for the active catalog entry. Documents only own visible
/// layers. They must not transplant another car's installation on import.
@MainActor @Observable final class RouteMount {
    private(set) var adjustment = MountAdjustment.zero
    @ObservationIgnored private weak var catalog: CatalogModel?
    @ObservationIgnored private var route: Int?
    @ObservationIgnored private var write: Task<Void,Never>?

    func open(_ model: CatalogModel, route id: Int) {
        flush()
        catalog=model
        route=id
        if let saved=model.records[id]?.mountAdjustment,saved.valid {adjustment=saved}
        else {adjustment = .zero}
    }

    func set(_ value: MountAdjustment) {
        guard value.valid, value != adjustment else {return}
        adjustment=value
        write?.cancel()
        write=Task { [weak self] in
            do {try await Task.sleep(for:.milliseconds(280))} catch {return}
            self?.flush()
        }
    }

    func flush() {
        guard write != nil else {return}
        write?.cancel()
        write=nil
        guard let catalog,let route,let entry=catalog.records[route] else {return}
        let saved=adjustment == .zero ? nil : adjustment
        guard saved != entry.mountAdjustment else {return}
        catalog.recordDetails(route,for:entry.sources) { $0.mountAdjustment=saved }
    }
}
