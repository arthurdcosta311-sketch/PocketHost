// swift-tools-version: 5.9
import PackageDescription

// llama.cpp built for iOS, so a GGUF file the user provides runs on the phone.
let package = Package(
    name: "LlamaRuntime",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "llama", targets: ["llama"])
    ],
    targets: [
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b13032/llama-b13032-xcframework.zip",
            checksum: "c42a9588bbcd2565f95d0f5c5c832f327396ffe40baa75e3316047d895bbb942"
        )
    ]
)
