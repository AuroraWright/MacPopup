// swift-tools-version:5.9
// The hooks package's Mac helper (macpopup-hooks), built by scripts/build-hooks.sh. A package of its own, apart from
// MacPopup's: it ships in the hooks package, not in the app. It links frida-core (Agent's scripts), from Frida's devkit,
// which build-hooks.sh puts in Frida/ first.
import Foundation
import PackageDescription

let frida = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Frida").path

let package = Package(
    name: "MacPopupHooks",
    platforms: [.macOS("15.0")],
    targets: [
        .systemLibrary(name: "CFrida", path: "Sources/CFrida"),
        .executableTarget(
            name: "macpopup-hooks", dependencies: ["CFrida"], path: "Sources/macpopup-hooks",
            linkerSettings: [
                .unsafeFlags(["-L", frida, "-Xlinker", "-no_warn_duplicate_libraries"]),
                .linkedFramework("Foundation"), .linkedFramework("AppKit"), .linkedFramework("Security"),
            ]
        ),
    ]
)
