import SwiftUI
struct PredictionPanel:View {
    let clock:RouteClock
    @State private var lines:[String:[[Double]]]=[:]
    @State private var distance=60.0
    var body:some View {
        VStack {
            HStack {
                Text("modelV2 · m").font(.caption.monospaced())
                Spacer()
                Picker("전방",selection:$distance){
                    ForEach([30.0,60,100,150],id:\.self){Text("\(Int($0)) m")}
                }.fixedSize()
            }
            Canvas {ctx,size in
                let k=size.height/distance
                let center=size.width/2
                for m in stride(from:10.0,through:distance,by:10){
                    let y=size.height-k*m
                    ctx.fill(Path(CGRect(x:0,y:y,width:size.width,height:1)),with:.color(.secondary.opacity(0.22)))
                    ctx.draw(Text("\(Int(m))").font(.caption2),at:CGPoint(x:10,y:y+7))
                }
                for key in lines.keys.sorted() {
                    let isPrediction=key.hasPrefix("position")
                    var path=Path()
                    for p in lines[key] ?? [] where p.count>=2 {
                        let pos=CGPoint(x:center+k*p[1],y:size.height-k*p[0])
                        if path.isEmpty {path.move(to:pos)} else {path.addLine(to:pos)}
                    }
                    ctx.stroke(path,with:.color(isPrediction ? .accentColor : key.hasPrefix("lane") ? .primary : .orange),lineWidth:isPrediction ? 3:1.2)
                }
            }.clipped().overlay {if lines.isEmpty {Text("현재 시각의 모델 데이터 없음").foregroundStyle(.secondary)}}
            HStack {Text("예측 경로").foregroundStyle(Color.accentColor);Text("차선");Text("도로 경계").foregroundStyle(.orange)}.font(.caption)
        }.padding(8).task(id:clock.drive.map(ObjectIdentifier.init)){
            lines=[:]
            guard let drive=clock.drive else{return}
            var last = -1.0
            while !Task.isCancelled {
                let t=clock.time
                if t != last {
                    last=t
                    let result=await Task.detached {drive.model(at:t)}.value
                    guard !Task.isCancelled else{return}
                    lines=result
                }
                try? await Task.sleep(for:.milliseconds(70))
            }
        }
    }
}
