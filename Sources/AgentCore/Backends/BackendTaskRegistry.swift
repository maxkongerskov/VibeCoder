import Foundation

/// Lock-protected per-backend stream task registry for nonisolated stream()
/// implementations on actor backends.
final class BackendTaskRegistry: @unchecked Sendable {
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private let lock = NSLock()

    func set(_ task: Task<Void, Never>, for id: UUID) {
        lock.lock(); tasks[id] = task; lock.unlock()
    }

    func cancel(_ id: UUID) {
        lock.lock()
        let task = tasks.removeValue(forKey: id)
        lock.unlock()
        task?.cancel()
    }
}
