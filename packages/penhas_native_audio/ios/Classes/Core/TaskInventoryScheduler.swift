import Foundation

/// All calls, including inventory callbacks, run on the native serial queue.
public final class TaskInventoryScheduler {
    private let inventory: (@escaping (Set<String>) -> Void) -> Void
    private let apply: (Set<String>) -> Set<String>
    private var reading = false
    private var dirty = false
    private var paused = false
    private var owned = Set<String>()

    public init(inventory: @escaping (@escaping (Set<String>) -> Void) -> Void,
                apply: @escaping (Set<String>) -> Set<String>) {
        self.inventory = inventory
        self.apply = apply
    }

    public func pause() { paused = true; dirty = true }
    public func resume() { paused = false; request() }
    public func completed(_ id: String) {
        owned.remove(id)
        request()
    }
    public func request() {
        guard !paused else { dirty = true; return }
        guard !reading else { dirty = true; return }
        reading = true
        dirty = false
        inventory { [self] observed in
            guard !paused, !dirty else {
                reading = false
                if !paused { request() }
                return
            }
            // Keep bodies until completion processing, even after the OS drops
            // a task from its inventory. A new process starts from OS inventory.
            owned.formUnion(observed)
            owned.formUnion(apply(owned))
            reading = false
            if dirty { request() }
        }
    }
}
