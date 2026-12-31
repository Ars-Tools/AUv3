// swift-tools-version: 6.4
import PackageDescription

let commonCSettings: [CSetting] = [
    .define("ACCELERATE_NEW_LAPACK"),
    .define("ACCELERATE_LAPACK_ILP64"),
]

let commonSwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ApproachableConcurrency"),
]

let package = Package(
    name: "AUv3",
    platforms: [
        .iOS(.v27),
        .macCatalyst(.v27),
        .macOS(.v27),
    ],
    products: [
        .library(name: "AUv3.Stage", targets: ["Stage"]),
        .library(name: "AUv3.Effector", targets: ["Effector"]),
        .library(name: "AUv3.EQ", targets: ["EQ"]),
        .library(name: "AUv3.Dynamics", targets: ["Dynamics"]),
        .library(name: "AUv3.Modulation", targets: ["Modulation"]),
        .library(name: "AUv3.Space", targets: ["Space"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ars-tools/muge.git", branch: "experimental"),
        .package(url: "https://github.com/ars-tools/muce.git", branch: "release"),
        .package(url: "https://github.com/ars-tools/mute.git", branch: "experimental"),
        .package(url: "https://github.com/ars-tools/muie.git", branch: "experimental"),
    ],
    targets: [
        .target(
            name: "EffectorKernels",
            path: "EffectorKernels",
            sources: ["Sources"],
            publicHeadersPath: "include",
            cSettings: commonCSettings
        ),
        .target(
            name: "Stage",
            dependencies: [
                "EffectorKernels", "Effector", "EQ", "Dynamics",
                .product(name: "MUCE.Auxiliary", package: "muce"),
                .product(name: "MUTE.DSP", package: "mute"),
                .product(name: "MUTE.FSP", package: "mute"),
                .product(name: "MUTE.PSP", package: "mute"),
                .product(name: "MUGE.Viewport", package: "muge"),
                .product(name: "MUIE.Style", package: "muie"),
                .product(name: "MUIE.Controls", package: "muie"),
                .product(name: "MUIE.Panels", package: "muie"),
                .product(name: "MUIE.Visualizers", package: "muie"),
            ],
            path: "Stage/Sources",
            cSettings: commonCSettings,
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "StageTests",
            dependencies: [
                "Stage", "EQ", "Dynamics", "Effector",
                .product(name: "MUTE.DSP", package: "mute"),
                .product(name: "MUTE.PSP", package: "mute"),
                .product(name: "MUIE.Visualizers", package: "muie"),
            ],
            path: "Stage/Tests",
            cSettings: commonCSettings, swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "Effector",
            dependencies: [
                "EffectorKernels",
                .product(name: "MUCE.Auxiliary", package: "muce"),
                .product(name: "MUCE.Signal", package: "muce"),
                .product(name: "MUTE.ASP", package: "mute"),
                .product(name: "MUTE.DSP", package: "mute"),
                .product(name: "MUTE.FSP", package: "mute"),
                .product(name: "MUIE.Style", package: "muie"),
                .product(name: "MUIE.Controls", package: "muie"),
                .product(name: "MUIE.Panels", package: "muie"),
            ],
            path: "Effector/Sources",
            cSettings: commonCSettings,
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "EQ",
            dependencies: [
                "EffectorKernels", "Effector",
                .product(name: "MUCE.Auxiliary", package: "muce"),
                .product(name: "MUTE.KSP", package: "mute"),
                .product(name: "MUTE.DSP", package: "mute"),
                .product(name: "MUTE.ESP", package: "mute"),
                .product(name: "MUTE.FSP", package: "mute"),
                .product(name: "MUIE.Style", package: "muie"),
                .product(name: "MUIE.Controls", package: "muie"),
                .product(name: "MUIE.Panels", package: "muie"),
                .product(name: "MUIE.Visualizers", package: "muie"),
            ],
            path: "EQ/Sources",
            cSettings: commonCSettings,
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "Dynamics",
            dependencies: [
                "EffectorKernels", "Effector",
                .product(name: "MUCE.Auxiliary", package: "muce"),
                .product(name: "MUTE.DSP", package: "mute"),
                .product(name: "MUTE.FSP", package: "mute"),
                .product(name: "MUIE.Style", package: "muie"),
                .product(name: "MUIE.Controls", package: "muie"),
                .product(name: "MUIE.Panels", package: "muie"),
                .product(name: "MUIE.Visualizers", package: "muie"),
            ],
            path: "Dynamics/Sources",
            cSettings: commonCSettings,
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "Modulation",
            dependencies: [
                "EffectorKernels", "Effector",
                .product(name: "MUCE.Auxiliary", package: "muce"),
                .product(name: "MUTE.DSP", package: "mute"),
                .product(name: "MUTE.FSP", package: "mute"),
                .product(name: "MUIE.Style", package: "muie"),
                .product(name: "MUIE.Controls", package: "muie"),
                .product(name: "MUIE.Panels", package: "muie"),
            ],
            path: "Modulation/Sources",
            cSettings: commonCSettings,
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "Space",
            dependencies: [
                "EffectorKernels", "Effector",
                .product(name: "MUCE.Auxiliary", package: "muce"),
                .product(name: "MUTE.DSP", package: "mute"),
                .product(name: "MUTE.FSP", package: "mute"),
                .product(name: "MUIE.Style", package: "muie"),
                .product(name: "MUIE.Controls", package: "muie"),
                .product(name: "MUIE.Panels", package: "muie"),
            ],
            path: "Space/Sources",
            cSettings: commonCSettings,
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "EffectorTests",
            dependencies: [
                "EffectorKernels", "Effector", "EQ", "Dynamics", "Modulation", "Space",
                .product(name: "MUCE.Auxiliary", package: "muce"),
                .product(name: "MUCE.Signal", package: "muce"),
                .product(name: "MUTE.ASP", package: "mute"),
                .product(name: "MUTE.DSP", package: "mute"),
                .product(name: "MUIE.Controls", package: "muie"),
                .product(name: "MUIE.Style", package: "muie"),
            ],
            path: "Effector/Tests",
            cSettings: commonCSettings,
            swiftSettings: commonSwiftSettings
        ),
    ]
)
