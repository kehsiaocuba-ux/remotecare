// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RemoteCareKit",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "RemoteCareKit", targets: ["RemoteCareKit"])],
    targets: [.target(name: "RemoteCareKit")]
)
