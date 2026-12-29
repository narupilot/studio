import CoreGraphics
import Foundation
import Testing
@testable import Naru

struct VehicleCaptionTests {
    private let view=CGRect(x:0,y:0,width:640,height:540)
    private let size=CGSize(width:86,height:32)

    @Test func glyphAndArrowStayClearEvenOnACurve() throws {
        let plane=RoadPlane(size:view.size,distance:40)
        for angle:Double? in [nil,0,0.45,-0.7] {
            let glyph=VehicleGlyph(.init(slot:1,track:nil,distance:18,left:0,speed:0),
                                   plane:plane,course:angle,acceleration:0.5)
            let box=try #require(VehicleCaptionLayout.frame(size:size,above:glyph.footprint,in:view,avoiding:[]))
            #expect(box.midX==glyph.footprint.midX)
            #expect(box.maxY<=glyph.footprint.minY-5)
            #expect(!box.intersects(glyph.footprint))
        }
    }

    @Test func cameraCaptionsFollowDistanceAndMountWithoutMovingContact() throws {
        let calibration=RoadCalibration(ns:1,rotation:SIMD3(0.01,0.16,0.003),wideRotation:.zero,height:1.38)
        for wide in [true,false] {
            for correction in [MountAdjustment.zero,MountAdjustment(pitch:0.6,right:0.18)] {
                let lens=try #require(RoadLens(sensor:3,wide:wide,calibration:calibration,adjustment:correction))
                let projection=SensorProjection(lens:lens)
                let scale=lens.sensorSize.height/540
                let room=CGRect(x:0,y:0,width:lens.sensorSize.width/scale,height:540)
                var lastHeight=CGFloat.infinity
                for x in [10.0,20,40,75] {
                    let ground=SIMD3(x,1.2,0.15)
                    let contact=try #require(lens.pixel(ground))
                    let mark=try #require(projection.vehicleMark(at:ground,scale:scale))
                    let tag=try #require(VehicleCaptionLayout.frame(size:size,above:mark.clearance,in:room,avoiding:[]))
                    #expect(abs(mark.center.y-5-contact.y/scale)<1e-8)
                    #expect(abs(tag.midX-contact.x/scale)<1e-8)
                    #expect(tag.maxY<mark.clearance.minY)
                    #expect(mark.clearance.height<lastHeight)
                    lastHeight=mark.clearance.height
                }
                #expect(projection.vehicleMark(at:SIMD3(-10,0,0),scale:scale)==nil)
                #expect(projection.vehicleMark(at:SIMD3(12,0,0),scale:0)==nil)
            }
        }
    }

    @Test func clusteredReadoutsShareNeitherSpaceNorRowsBelowVehicles() throws {
        let cars=(0..<6).map { i in CGRect(x:204+i*42,y:270+i%2*3,width:36,height:50) }
        var occupied=cars
        for car in cars {
            let box=try #require(VehicleCaptionLayout.frame(size:size,above:car,in:view,avoiding:occupied))
            #expect(box.maxY<car.minY)
            #expect(view.contains(box))
            #expect(occupied.allSatisfy{!box.intersects($0)})
            #expect(VehicleCaptionLayout.frame(size:size,above:car,in:view,avoiding:occupied)==box)
            occupied.append(box.insetBy(dx:-1,dy:-1))
        }
    }

    @Test func crowdedWideAngleReadoutsAreFannedOutInVehicleOrder() throws {
        // Primary and secondary arrive before the other tracks. They must
        // not steal the space needed to label a car between them.
        let xs=[334,301,267,355]
        let items=xs.enumerated().map { (i,x) in
            VehicleCaptionLayout.Item(target:CGRect(x:x-8,y:266+i*3,width:16,height:27),
                                      size:i<2 ? size:CGSize(width:73,height:27))
        }
        let cars=items.map(\.target)
        let layout=VehicleCaptionLayout.frames(items,in:view,avoiding:cars)
        let reversed=VehicleCaptionLayout.frames(Array(items.reversed()),in:view,avoiding:cars)
        #expect(layout==Array(reversed.reversed()))
        let row=try [2,1,0,3].map { i in try #require(layout[i]) }
        for (i,box) in row.enumerated() {
            #expect(box.maxY==row[0].maxY && box.maxY<266)
            if i>0 { #expect(box.minX>row[i-1].maxX) }
            #expect(!cars.contains{$0.intersects(box)})
        }
        let narrow=CGRect(x:236,y:0,width:164,height:540)
        let stacked=VehicleCaptionLayout.frames(items,in:narrow,avoiding:cars)
        #expect(stacked.compactMap{$0}.count==4)
        for (i,r) in stacked.enumerated() {
            let box=try #require(r)
            #expect(narrow.contains(box) && box.maxY<cars[i].minY)
            #expect(!stacked.prefix(i).compactMap{$0}.contains{$0.intersects(box)})
        }
    }

    @Test func nearViewportEdgesTheTopRowWinsOverTheRoadBelow() throws {
        for x in [-4,42,315,586,620] {
            let vehicle=CGRect(x:x,y:-6,width:24,height:55)
            let tag=try #require(VehicleCaptionLayout.frame(size:size,above:vehicle,in:view,avoiding:[vehicle]))
            #expect(view.contains(tag) && tag.minY==2)
            #expect(!tag.intersects(vehicle))
        }
        let car=CGRect(x:50,y:45,width:20,height:42)
        let blocker=CGRect(x:0,y:0,width:640,height:44)
        #expect(VehicleCaptionLayout.frame(size:size,above:car,in:view,avoiding:[blocker])==nil)
        #expect(VehicleCaptionLayout.frame(size:size,above:car,in:CGRect(x:0,y:0,width:45,height:160),avoiding:[])==nil)
    }
}
