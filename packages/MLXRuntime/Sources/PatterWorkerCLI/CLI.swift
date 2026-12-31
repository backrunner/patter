import PatterWorker

@main
enum CLI {
    static func main() async {
        await Worker.main()
    }
}
