// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PhotoMetadataCore",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PhotoMetadataCore", targets: ["PhotoMetadataCore"]),
    ],
    targets: [
        .target(
            name: "PhotoMetadataCore",
            path: "PhotoMetadataAgent",
            exclude: [
                "App",
                "Automation",
                "Views",
                "Services/ImageMetadataReader.swift",
                "Services/PhotoImageExporter.swift",
                "Services/PhotoMetadataExporter.swift",
                "Services/PickedPhotoStore.swift",
                "Services/OnDeviceTextSearcher.swift",
                "Services/LocalBridgeController.swift",
                "Assets.xcassets",
                "AppIcon.icon",
                "Info.plist",
                "PrivacyInfo.xcprivacy",
            ],
            sources: [
                "Domain/JSONValue.swift",
                "Domain/AgentContract.swift",
                "Domain/ImageExportContract.swift",
                "Domain/PhotoMetadataRecord.swift",
                "Domain/LocalBridgeContract.swift",
                "Services/MetadataFileEncoder.swift",
                "Services/EphemeralExportManager.swift",
                "Services/PhotoExportExecutionGate.swift",
                "Services/HTTPMessage.swift",
                "Services/HTTPRequestParser.swift",
                "Services/BridgeSecurity.swift",
                "Services/BridgeWebPage.swift",
                "Services/BridgeAPIRouter.swift",
                "Services/LocalBridgeHTTPServer.swift",
                "Services/LocalTLSIdentity.swift",
                "Services/BridgeSessionManager.swift",
            ],
            resources: [
                .process("en.lproj"),
                .process("zh-Hans.lproj"),
            ]
        ),
        .testTarget(
            name: "PhotoMetadataCoreTests",
            dependencies: ["PhotoMetadataCore"],
            path: "PhotoMetadataAgentTests"
        ),
    ]
)
