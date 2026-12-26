import HighballCLI

@main
struct HighballCLIExecutable {
    static func main() async {
        if HighballCommand.filterServerLogIfRequested() { return }
        await HighballCommand.main()
    }
}
