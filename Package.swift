// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AgentPet",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "AgentPet", targets: ["AgentPet"]),
        .executable(name: "AgentPetMCP", targets: ["AgentPetMCP"]),
        .library(name: "AgentPetCore", targets: ["AgentPetCore"])
    ],
    targets: [
        .target(
            name: "AgentPetCore",
            dependencies: [],
            path: "Sources/AgentPetCore"
        ),
        .executableTarget(
            name: "AgentPet",
            dependencies: ["AgentPetCore"],
            path: "Sources/AgentPetApp"
        ),
        .executableTarget(
            name: "AgentPetMCP",
            path: "Sources/AgentPetMCP"
        ),
        .testTarget(
            name: "AgentPetCoreTests",
            dependencies: ["AgentPetCore"],
            path: "Tests/AgentPetCoreTests"
        )
    ]
)
