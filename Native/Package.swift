// swift-tools-version: 6.2
import PackageDescription
import Foundation

let sdk = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".build/sparkle").path
let stream = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".build/stream").path
let package = Package(name: "NaruStudio", platforms: [.macOS(.v26)],
  targets: [
    .target(name:"CerealStream",
      cxxSettings:[.unsafeFlags(["-I",stream])],
      linkerSettings:[.unsafeFlags(["-L",stream,"-lcereal","-lcapnp","-lkj","-lzstd","-lbz2"])]),
    .executableTarget(name:"Naru", dependencies:["CerealStream"],
      swiftSettings: [.unsafeFlags(["-F",sdk])],
      linkerSettings: [
        .unsafeFlags(["-F",sdk,"-Xlinker","-rpath","-Xlinker","@executable_path/../Frameworks"]),
        .unsafeFlags(["-Xlinker","-rpath","-Xlinker",sdk], .when(configuration:.debug))
      ]),
    .testTarget(name:"NaruTests",dependencies:["Naru"],resources:[.copy("Fixtures")],swiftSettings:[.unsafeFlags(["-F",sdk])],
      linkerSettings:[.unsafeFlags(["-F",sdk,"-Xlinker","-rpath","-Xlinker",sdk])])
  ],swiftLanguageModes:[.v5], cxxLanguageStandard:.cxx20)
