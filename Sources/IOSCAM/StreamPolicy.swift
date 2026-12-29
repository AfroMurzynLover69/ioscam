// Video sockets represent clients. The separate audio socket is not counted.
enum StreamPolicy {
    static func allowsTransmission(running: Bool, videoConnections: Int, videoStarted: Bool) -> Bool {
        running && videoConnections == 1 && videoStarted
    }
}
