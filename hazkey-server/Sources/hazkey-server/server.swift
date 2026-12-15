import Foundation

class HazkeyServer: SocketManagerDelegate {
    private let processManager: ProcessManager
    private var socketManager: SocketManager
    private var protocolHandler: ProtocolHandler?
    private var state: HazkeyServerState?

    private let runtimeDir: URL
    private let socketPath: String
    private let lockFilePath: String
    private let forceRestart: Bool

    // Parses -r/--replace and --instance=NAME from `arguments`. An instance
    // name lets multiple independent hazkey-server processes coexist (e.g.
    // one spawned by fcitx5-hazkey, one dedicated to an Emacs client),
    // each with its own socket/lock file. Omitting --instance keeps the
    // exact socket/lock paths used before this flag existed.
    private static func parseCommandLineArguments(_ arguments: [String]) -> (
        forceRestart: Bool, instanceName: String?
    ) {
        var forceRestart = false
        var instanceName: String?
        for arg in arguments {
            if arg == "-r" || arg == "--replace" {
                forceRestart = true
            } else if arg.hasPrefix("--instance=") {
                instanceName = String(arg.dropFirst("--instance=".count))
            }
        }
        return (forceRestart, instanceName)
    }

    init() {
        let uid = getuid()
        let (forceRestart, instanceName) = Self.parseCommandLineArguments(CommandLine.arguments)
        self.forceRestart = forceRestart

        self.runtimeDir = URL(
            fileURLWithPath:
                ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"]
                ?? "/tmp/hazkey-runtime-\(uid)", isDirectory: true)

        let instanceSuffix = instanceName.map { ".\($0)" } ?? ""
        self.socketPath = "\(runtimeDir.path)/hazkey-server.\(uid)\(instanceSuffix).sock"
        self.lockFilePath = "\(runtimeDir.path)/hazkey-server.\(uid)\(instanceSuffix).lock"

        self.processManager = ProcessManager(lockFilePath: lockFilePath)
        self.socketManager = SocketManager(socketPath: socketPath)
        socketManager.delegate = self
    }

    func start() throws {
        if !FileManager.default.fileExists(atPath: runtimeDir.path) {
            try FileManager.default.createDirectory(
                at: runtimeDir, withIntermediateDirectories: true,
                attributes: [FileAttributeKey.posixPermissions: 0o700])
        }
        do {
            try processManager.tryLock(force: forceRestart)
        } catch ProcessManagerError.anotherInstanceRunning {
            // NSLogged by tryLock()
            // expected exit
            return
        } catch {
            NSLog("Failed to start hazkey-server: \(error)")
            exit(1)
        }
        self.state = HazkeyServerState()
        self.protocolHandler = ProtocolHandler(state: self.state!)
        try socketManager.setupSocket()
        // start main loop
        NSLog("start listening...")
        socketManager.startListening()
        // finish process
        let _ = state?.saveLearningData()
    }

    func socketManager(_ manager: SocketManager, didReceiveData data: Data, from clientFd: Int32)
        -> Data
    {
        guard let handler = protocolHandler else {
            NSLog("protocolHandler is nil! exiting...")
            exit(1)
        }
        return handler.processProto(data: data)
    }

    func socketManager(_ manager: SocketManager, clientDidConnect clientFd: Int32) {}

    func socketManager(_ manager: SocketManager, clientDidDisconnect clientFd: Int32) {}
}
