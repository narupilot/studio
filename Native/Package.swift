// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "NaruStudio", platforms: [.macOS(.v26)],
  targets: [.executableTarget(name:"Naru"), .testTarget(name:"NaruTests",dependencies:["Naru"])],
  swiftLanguageModes:[.v5])
