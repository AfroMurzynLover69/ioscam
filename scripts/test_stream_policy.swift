@main
struct StreamPolicyTests {
    static func main() {
        func check(_ running: Bool, _ count: Int, _ started: Bool, _ expected: Bool) {
            precondition(StreamPolicy.allowsTransmission(
                running: running, videoConnections: count, videoStarted: started
            ) == expected)
        }
        check(false, 1, true, false)
        check(true, 0, false, false)
        check(true, 1, false, false)
        check(true, 1, true, true)
        check(true, 2, true, false)
        check(true, 3, true, false)
        check(true, 1, true, true)
        print("Stream policy tests passed")
    }
}
