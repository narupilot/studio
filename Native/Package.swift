// swift-tools-version: 6.2
import PackageDescription
import Foundation

let sdk = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".build/sparkle").path
let package = Package(name: "NaruStudio", platforms: [.macOS(.v26)],
  targets: [
    .executableTarget(name:"Naru",
      swiftSettings: [.unsafeFlags(["-F",sdk])],
      linkerSettings: [
        .unsafeFlags(["-F",sdk,"-Xlinker","-rpath","-Xlinker","@executable_path/../Frameworks"]),
        .unsafeFlags(["-Xlinker","-rpath","-Xlinker",sdk], .when(configuration:.debug))
      ]),
    .testTarget(name:"NaruTests",dependencies:["Naru"],swiftSettings:[.unsafeFlags(["-F",sdk])],
      linkerSettings:[.unsafeFlags(["-F",sdk,"-Xlinker","-rpath","-Xlinker",sdk])])
  ],swiftLanguageModes:[.v5])
