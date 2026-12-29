import AVFoundation
import Foundation
import Testing
import simd
@testable import Naru

struct CameraOverlayTests {
    @Test func residualsApplyOnceBeforeRotationAndBothViewsUseTheSameRays() throws {
        let calibration=RoadCalibration(ns:10,rotation:.zero,wideRotation:.zero,height:1.5)
        for wide in [false,true] {
            let adjust=MountAdjustment(height:0.1,right:0.25,forward:0.5)
            let lens=try #require(RoadLens(sensor:3,wide:wide,calibration:calibration,adjustment:adjust))
            let p=try #require(lens.pixel(SIMD3(10.5,1.25,0)))
            #expect(abs(p.x-(672+lens.focal/10))<1e-9)
            #expect(abs(p.y-(380+1.6*lens.focal/10))<1e-9)
            let slope=try #require(lens.pixel(SIMD3(10.5,1.25,-0.5)))
            #expect(abs(slope.y-(380+1.1*lens.focal/10))<1e-9)
            let rotation=MountAdjustment(roll:2.1,pitch:8.8,yaw:1.7,height:0.13,right:0.06,forward:0.11)
            let tilted=try #require(RoadLens(sensor:3,wide:wide,calibration:calibration,adjustment:rotation))
            for f in [6.0,15,45,75] {
                for r in [-1.7,0,1.7] {
                    let surface=try #require(tilted.coordinate(forward:f,right:r))
                    let sensor=try #require(tilted.pixel(SIMD3(f,r,0)))
                    #expect(abs(surface.x*1344-sensor.x)<1e-9)
                    #expect(abs(surface.y*760-sensor.y)<1e-9)
                }
            }
            #expect(tilted.nearFade(at:0)==nil)
            let (start,end)=try #require(tilted.nearFade(at:5))
            #expect(end.y<start.y && start.x != end.x)
            let invalid=MountAdjustment(yaw:16)
            #expect(RoadLens(sensor:3,wide:wide,calibration:calibration,adjustment:invalid)==nil)
            #expect(!MountAdjustment(height:.nan).valid)
            #expect(!MountAdjustment(right:1.01).valid)
        }
    }

    @Test func cameraHeightAndClipping() throws {
        let sample=RoadCalibration(ns:0,rotation:.zero,wideRotation:.zero,height:1.4)
        let lens=try #require(RoadLens(sensor:3,wide:false,calibration:sample))
        let doc=SensorProjection(lens:lens)
        let line=[RoadVertex(12,0,z:1.4),RoadVertex(20,0,z:1.4)]
        let path=[RoadVertex(12,0),RoadVertex(20,0)]
        let lane=doc.strip(line,halfWidth:0.1,lane:true)
        let ribbon=doc.strip(path,halfWidth:0.1,lane:false)
        #expect(lane==ribbon && lane.count==4)
        #expect(abs(lane[0].y-(380+1.4*1141.5/12))<0.0001)
        #expect(lens.pixel(SIMD3(-1,0,0))==nil)
        #expect(doc.polygon([SIMD3(-2,0,0),SIMD3(-3,1,0),SIMD3(-2,1,0)]).isEmpty)
        let polygon=doc.polygon([SIMD3(-2,0,0),SIMD3(10,-20,0),SIMD3(20,20,0)])
        #expect(polygon.count>=3)
        for point in polygon {
            #expect((-0.001...1344.001).contains(point.x))
            #expect((-0.001...760.001).contains(point.y))
        }
        #expect(doc.polygon([.zero,SIMD3(.nan,0,0),SIMD3(20,0,0)]).isEmpty)
        let bar=doc.bar(at:RoadVertex(18,0),edges:(-0.9,0.9),path:path)
        #expect(bar.count==4)
        #expect(abs(bar[3].x-bar[0].x-1141.5*1.8/18)<1e-8)
        #expect((2.99...10.01).contains(bar[1].y-bar[0].y))
    }

    @Test @MainActor func presentationIsOptionalAndIndependentOfCameraFraming() throws {
        let encoder=JSONEncoder()
        var panel=BenchPanel(kind:.camera)
        let old=try encoder.encode(panel)
        #expect(!String(decoding:old,as:UTF8.self).contains("cameraOverlay"))
        #expect(try JSONDecoder().decode(BenchPanel.self,from:old).activeOverlay==nil)
        panel.zoom=2.25
        panel.panX=45
        panel.overlays.enabled=true
        panel.overlays.layers.remove(.edges)
        #expect(panel.zoom==2.25 && panel.panX==45 && !panel.fill)
        let loaded=try JSONDecoder().decode(BenchPanel.self,from:encoder.encode(panel))
        #expect(loaded==panel)
        panel.birdsEye=true
        #expect(panel.activeOverlay==nil)
        panel.birdsEye=false
        for source in ["Driver","QCamera","future"] {
            panel.source=source
            #expect(panel.activeOverlay==nil)
        }
        panel.source="Wide"
        #expect(panel.activeOverlay?.layers.contains(.edges)==false)
        let bench=BenchModel()
        bench.preset(7)
        let id=try #require(bench.root.ids.first)
        let config=try #require(bench.panels[id]?.activeOverlay)
        #expect(config.layers==[.lanes,.edges,.path,.leadBars,.stop])
        let suite=UUID().uuidString
        let prefs=try #require(UserDefaults(suiteName:suite))
        defer {prefs.removePersistentDomain(forName:suite)}
        let editor=StudioModel(defaults:prefs)
        let original=editor.items
        editor.addMiciCamera()
        let camera=try #require(editor.selected)
        #expect(camera.activeOverlay==config && camera.bounds==CGRect(origin:.zero,size:StudioGeometry.size))
        #expect(camera.fillCamera==false && camera.cropZoom==nil)
        #expect(StudioScene.needsModels(editor.items))
        let data=try encoder.encode(StudioDocument(items:editor.items))
        #expect(!String(decoding:data,as:UTF8.self).contains("mountAdjustment"))
        editor.undo()
        #expect(editor.items==original)
        editor.redo()
        editor.save()
        let reopened=StudioModel(defaults:prefs)
        #expect(reopened.items==editor.items)
        try reopened.applyTemplate(data)
        #expect(reopened.items==editor.items)
        reopened.update(camera.id){$0.visible=false}
        #expect(!StudioScene.needsModels(reopened.items))
    }

    @Test @MainActor func correctionFollowsRecordingNotDocumentAndFlushesOnSwitch() throws {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:url)}
        let library=CatalogModel(live:true,storageURL:url)
        for i in [11,22] {
            library.records[i]=CatalogRecord(id:i,connected:true,protected:false,indexed:true,audio:false,gps:false)
        }
        let mount=RouteMount()
        let correction=MountAdjustment(roll:0.5,pitch:1.3,yaw:0.2,height:0.1,right:0.12,forward:-0.17,roadStart:3.2)
        mount.open(library,route:11)
        mount.set(correction)
        mount.set(.init(roll:20))
        mount.open(library,route:22)
        #expect(mount.adjustment == .zero && library.records[11]?.mountAdjustment==correction)
        library.persist()
        let restored=CatalogModel(live:true,storageURL:url)
        mount.open(restored,route:11)
        #expect(mount.adjustment==correction && restored.records[22]?.mountAdjustment==nil)
        mount.set(.zero)
        mount.flush()
        restored.persist()
        #expect(CatalogModel(live:true,storageURL:url).records[11]?.mountAdjustment==nil)
    }

    // Fixed 1344×760 sensor coordinates independently evaluated with pycapnp
    // from the public Mici replay. This checks projection, not lab accuracy.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_GROUND_REPLAY"]=="1"))
    func originalSensorLandmarksAndFrameIdentity() async throws {
        let plan=RoutePlan(try RoadProjectionTests.replayFiles())
        let refs:[(Double,Int,String,Double,Double,Double,Double)]=[
            (74.45798,1472,"Road",630.25,264.47,662.41,243.98),
            (74.45798,1472,"Wide",655.25,334.65,667.25,327.01),
            (87.957974,1742,"Road",573.61,259.05,678.81,260.74),
            (87.957974,1742,"Wide",634.13,332.60,673.35,333.25),
            (23.808072,459,"Road",580.94,273.06,677.64,272.79),
            (23.808072,459,"Wide",636.86,337.86,672.91,337.77)
        ]
        var maxError=0.0
        for (time,id,camera,lx,ly,px,py) in refs {
            let drive=try await plan.snapshot(at:time,demand:.init(model:true))
            let stamp=try #require(drive.media.nearestStamp(camera,at:time))
            let frame=drive.inference(at:time,camera:stamp)
            #expect(stamp.frameID==id && frame.matchedFrame)
            let model=try #require(frame.model)
            let cal=try #require(frame.calibration)
            let wide=camera=="Wide"
            let lens=try #require(RoadLens(sensor:wide ? frame.wideSensor:frame.roadSensor,wide:wide,calibration:cal))
            for (key,x,y) in [("laneLines1",lx,ly),("position0",px,py)] {
                let raw=try #require(model.lines[key])
                try #require(raw.count>=33)
                let z=Double(raw[32])-(key=="laneLines1" ? cal.height:0)
                let p=try #require(lens.pixel(SIMD3(Double(raw[30]),Double(raw[31]),z)))
                let delta=hypot(p.x-x,p.y-y)
                maxError=max(maxError,delta)
                #expect(delta<0.01,"\(camera) \(id) \(key) \(p)")
            }
            if id==1472 {
                let lead=try #require(frame.selected.first)
                let p=try #require(lens.pixel(SIMD3(lead.forward,lead.right,0)))
                let delta=hypot(p.x-(wide ? 698.31:745.75),p.y-(wide ? 330.66:253.75))
                #expect(delta<0.01)
                maxError=max(maxError,delta)
            }
            let settings=CameraOverlay(enabled:true)
            let ink=try CameraInk.render(settings,drive:drive,stamp:stamp,width:1344,height:760,mount:.zero)
            #expect(ink.note==nil && ink.image != nil && ink.modelNS==model.ns && ink.calibrationNS==cal.ns)
            var fake=stamp
            fake.captureNS=(stamp.captureNS ?? 0)+1
            #expect(try CameraInk.render(settings,drive:drive,stamp:fake,width:1344,height:760,mount:.zero).image==nil)
            #expect(try CameraInk.render(settings,drive:drive,stamp:stamp,width:1280,height:720,mount:.zero).image==nil)
        }
        print("MICI REPLAY 14 independent coordinates, max delta px",maxError)
        let early=try await plan.snapshot(at:1.5,demand:.init(model:true))
        let stamp=try #require(early.media.nearestStamp("Road",at:1.5))
        let blank=try CameraInk.render(.init(enabled:true),drive:early,stamp:stamp,width:1344,height:760,mount:.init(height:0.12))
        #expect(blank.note?.contains("보정값")==true && blank.image==nil)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_GROUND_REPLAY"]=="1"))
    func projectionIsStableAcrossSourceBoundaries() async throws {
        let files=try RoadProjectionTests.replayFiles()
        let plan=RoutePlan(files)
        let continuous=try await plan.snapshot(at:59,demand:.init(model:true),neighbors:true)
        let next=try #require(continuous.slices.first{$0.id==1})
        let time=next.start+0.49
        let seek=try await RoutePlan(files).snapshot(at:time,demand:.init(model:true))
        #expect(seek.slices.contains(where:{$0.id==0}))
        for source in ["Road","Wide"] {
            func ink(_ data:DriveData) throws -> CameraInk {
                let stamp=try #require(data.media.nearestStamp(source,at:time))
                return try CameraInk.render(.init(enabled:true,showWhileInactive:true),drive:data,stamp:stamp,
                                            width:1344,height:760,mount:.zero)
            }
            let a=try ink(continuous),b=try ink(seek)
            let imageA=try #require(a.image?.dataProvider?.data) as Data
            let imageB=try #require(b.image?.dataProvider?.data) as Data
            #expect(a.calibrationNS==b.calibrationNS && a.modelNS==b.modelNS)
            #expect(imageA==imageB)
        }
    }
}
