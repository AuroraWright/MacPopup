// swift-tools-version:5.9
// The hooks package's Mac helper (macpopup-hooks), built by scripts/build-hooks.sh. A package of its own, apart from
// MacPopup's: it ships in the hooks package, not in the app.
import PackageDescription

let package = Package(
    name: "MacPopupHooks",
    platforms: [.macOS("15.0")],
    targets: [
        .executableTarget(name: "macpopup-hooks", path: "Sources/macpopup-hooks"),
    ]
)
