// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Respaldo",
    platforms: [.macOS("15.0")],
    targets: [
        // zstd incluido en la app (BSD): no depende de nada instalado en el Mac del usuario.
        .target(name: "CZstd", path: "Sources/CZstd",
                exclude: ["LICENSE", "ORIGEN.txt"],
                publicHeadersPath: "include",
                cSettings: [.define("ZSTD_MULTITHREAD"), .define("ZSTD_DISABLE_ASM"), .define("ZSTD_LEGACY_SUPPORT", to: "0"),
                            .define("XXH_NAMESPACE", to: "ZSTD_")]),
        .executableTarget(name: "Respaldo", dependencies: ["CZstd"], path: "Sources/Respaldo"),
        .testTarget(name: "RespaldoTests", dependencies: ["Respaldo"], path: "Tests/RespaldoTests"),
    ]
)
