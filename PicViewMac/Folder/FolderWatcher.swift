import Foundation

/// One directory or selected file per watcher. The main queue serializes events,
/// invalidation and debounce. Only the cancel handler owns the descriptor.
@MainActor
public final class FolderWatcher {
    private final class Observation {
        let source: DispatchSourceFileSystemObject
        init(_ source: DispatchSourceFileSystemObject) { self.source = source }
        deinit { source.cancel() }
    }

    private var observation: Observation?
    private var debounceWorkItem: DispatchWorkItem?
    private var generation = 0

    public var debounceInterval: TimeInterval = 0.35
    public var onChange: (@MainActor () -> Void)?

    public init() {}

    public func start(watching url: URL) {
        stop()
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename],
            queue: .main
        )
        let token = generation
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                self.scheduleNotification()
            }
        }
        // Sole owner of the descriptor: cancel is the only place that closes it.
        source.setCancelHandler { close(descriptor) }
        observation = Observation(source)
        source.resume()
    }

    public func stop() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        generation &+= 1
        observation = nil
    }

    private func scheduleNotification() {
        debounceWorkItem?.cancel()
        let token = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.onChange?()
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}
