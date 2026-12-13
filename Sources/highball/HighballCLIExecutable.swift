import HighballCLI

@main
struct HighballCLIExecutable {
    static func main() async {
        await HighballCommand.main()
    }
}
