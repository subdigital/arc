import ArcCLI

/// The commands live in the package's ArcCLI module (Sources/arc).
@main
struct ArcTool {
    static func main() async {
        await Arc.main()
    }
}
