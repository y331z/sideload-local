// swift-tools-version:5.9
// Tests de la logique de Solo (codes 2FA, QR, texte, trajets), sans iPhone ni simulateur :
//   swift test
// L'app elle-même se compile avec SideloadLocal.xcodeproj (voir build.sh).
import PackageDescription

let package = Package(
    name: "SoloLogic",
    platforms: [.macOS(.v13)],
    dependencies: [.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"4.0.0")],
    targets: [
        // Sur Mac, CryptoKit fait partie du système : swift-crypto ne sert que sous Linux.
        .target(name: "SoloLogic", dependencies: [.product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))],
                path: "SideloadLocal/Logic"),
        .testTarget(name: "SoloLogicTests", dependencies: ["SoloLogic"], path: "Tests")
    ]
)
