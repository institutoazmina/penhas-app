import Foundation

/// Access to store and credentials is serialized with capture on NativeAudio.queue.
final class BackgroundUploader: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    static let identifier = "br.com.penhas.evidence.upload.v1"
    private let store: EvidenceStore
    private let queue: DispatchQueue
    private let event: ([String: Any]) -> Void
    private var responses: [Int: Data] = [:]
    private var eventsFinished = false
    private lazy var scheduler = TaskInventoryScheduler(inventory: { [weak self] callback in
        self?.requestInventory(callback)
    }, apply: { [weak self] active in
        self?.reconcileInventory(active) ?? []
    })
    var completion: (() -> Void)?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 24 * 60 * 60
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    init(store: EvidenceStore, queue: DispatchQueue, event: @escaping ([String: Any]) -> Void) {
        self.store = store; self.queue = queue; self.event = event
        super.init()
    }
    func reconnect() {
        reconcile()
    }
    func cancel(completion: @escaping () -> Void) {
        scheduler.pause()
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
            self.queue.async {
                self.scheduler.resume()
                completion()
            }
        }
    }
    func reconcile() {
        scheduler.request()
    }
    private func requestInventory(_ callback: @escaping (Set<String>) -> Void) {
        session.getAllTasks { tasks in
            let active = Set(tasks.compactMap(\.taskDescription))
            self.queue.async { callback(active) }
        }
    }
    private func reconcileInventory(_ active: Set<String>) -> Set<String> {
        defer { finishBackgroundEventsIfReady() }
        var started = Set<String>()
                do {
                    try self.store.cleanupStaging(activeIDs: active)
                    guard let config = try Credentials.load() else { return started }
                    for state in try self.store.sessions(owner: config.owner) {
                        let id = "signed:\(state.id)"
                        guard !active.contains(id),
                              let delivery = try self.store.delivery(owner: config.owner, session: state.id) else { continue }
                        let retry = try delivery.retryState.snapshot()
                        guard retry["status"] as? String != "action_required",
                              let upload = try delivery.prepare(endpoint: config.endpoint) else { continue }
                        var request = URLRequest(url: upload.url)
                        request.httpMethod = "POST"
                        request.setValue(upload.contentType, forHTTPHeaderField: "Content-Type")
                        request.setValue(config.token, forHTTPHeaderField: "X-Api-Key")
                        let task = self.session.uploadTask(with: request, fromFile: upload.file)
                        task.taskDescription = id
                        started.insert(id)
                        let next = (retry["nextRetryAtMs"] as? Double ?? 0) / 1000
                        if next > Date().timeIntervalSince1970 { task.earliestBeginDate = Date(timeIntervalSince1970: next) }
                        task.resume()
                    }
                    // Signed sessions have a single ordered delivery lane.
                    if !((try self.store.sessions(owner: config.owner)).isEmpty) { return started }
                    for r in try self.store.list(owner: config.owner) where r.status == "pending" && !active.contains(r.id) {
                        if try self.enqueue(r, config: config) { started.insert(r.id) }
                    }
                    for upload in try self.store.pendingAudit(owner: config.owner) {
                        let id = "audit:\(upload.event.id)"
                        guard !active.contains(id), !UserDefaults.standard.bool(forKey: "penhas.upload.blocked.\(id)") else { continue }
                        let file = self.store.root.appendingPathComponent("\(id).body")
                        try upload.data.write(to: file, options: .atomic)
                        var request = URLRequest(url: try upload.endpoint(config.endpoint))
                        request.httpMethod = "POST"
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        request.setValue(config.token, forHTTPHeaderField: "X-Api-Key")
                        let task = self.session.uploadTask(with: request, fromFile: file)
                        task.taskDescription = id
                        started.insert(id)
                        let next = UserDefaults.standard.double(forKey: "penhas.upload.next.\(id)")
                        if next > Date().timeIntervalSince1970 { task.earliestBeginDate = Date(timeIntervalSince1970: next) }
                        task.resume()
                    }
                } catch { self.event(["type": "uploadError", "message": error.localizedDescription]) }
        return started
    }
    private func enqueue(_ r: Evidence, config: UploadCredentials) throws -> Bool {
        let defaults = UserDefaults.standard
        let blocked = defaults.bool(forKey: "penhas.upload.blocked.\(r.id)")
        if blocked { return false }
        guard let url = URL(string: config.endpoint) else { throw StoreError.invalid }
        let body = try UploadBody.prepare(store: store, id: r.id, owner: config.owner)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(body.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(config.token, forHTTPHeaderField: "X-Api-Key")
        request.setValue("PenhasNativeAudio/0.1 iOS", forHTTPHeaderField: "User-Agent")
        let task = session.uploadTask(with: request, fromFile: body.file)
        task.taskDescription = r.id
        let next = defaults.double(forKey: "penhas.upload.next.\(r.id)")
        if next > Date().timeIntervalSince1970 { task.earliestBeginDate = Date(timeIntervalSince1970: next) }
        task.resume()
        return true
    }
    func retryBlocked() throws {
        guard let config = try Credentials.load() else { return }
        for r in try store.list(owner: config.owner) where r.status == "pending" {
            UserDefaults.standard.removeObject(forKey: "penhas.upload.blocked.\(r.id)")
        }
        for upload in try store.pendingAudit(owner: config.owner) {
            UserDefaults.standard.removeObject(forKey: "penhas.upload.blocked.audit:\(upload.event.id)")
        }
        for state in try store.sessions(owner: config.owner) {
            UserDefaults.standard.removeObject(forKey: "penhas.upload.blocked.signed:\(state.id)")
            try store.delivery(owner: config.owner, session: state.id)?.retryState.reset()
        }
        reconcile()
    }
    func urlSession(_ _: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.async {
            let existing = self.responses[dataTask.taskIdentifier] ?? Data()
            self.responses[dataTask.taskIdentifier] = existing + data.prefix(max(0, 65536 - existing.count))
        }
    }
    func urlSession(_ _: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        #if DEBUG
        NSLog("PenhasEvidence upload completion status=%ld error=%ld",
              (task.response as? HTTPURLResponse)?.statusCode ?? 0,
              (error as NSError?)?.code ?? 0)
        #endif
        queue.async {
            guard let id = task.taskDescription else { return }
            // Completion can arrive after logout cleared credentials. Sweep using
            // the live task inventory even when no account can consume a response.
            defer { self.scheduler.completed(id) }
            let response = self.responses.removeValue(forKey: task.taskIdentifier) ?? Data()
            if id.hasPrefix("signed:") {
                do {
                    let sessionID = String(id.dropFirst(7))
                    guard let config = try Credentials.load(),
                          try self.store.sessions(owner: config.owner).contains(where: { $0.id == sessionID }),
                          let delivery = try self.store.delivery(owner: config.owner, session: sessionID) else { return }
                    defer { try? FileManager.default.removeItem(at: delivery.file) }
                    let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
                    do {
                        guard error == nil else {
                            try delivery.retryState.failure(status: 0)
                            throw StoreError.invalid
                        }
                        let retryAfter = (task.response as? HTTPURLResponse)?
                            .value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                        try delivery.receive(status: status, body: response, retryAfterSeconds: retryAfter)
                        UserDefaults.standard.removeObject(forKey: "penhas.upload.attempts.\(id)")
                        UserDefaults.standard.removeObject(forKey: "penhas.upload.next.\(id)")
                    } catch {
                        let retry = try delivery.retryState.snapshot()
                        if retry["status"] as? String != "action_required",
                           (retry["nextRetryAtMs"] as? Double ?? 0) <= Date().timeIntervalSince1970 * 1000 {
                            try delivery.retryState.failure(status: 0)
                        }
                    }
                    self.event(["type": "signedUpload", "session": sessionID, "httpStatus": status])
                    self.reconcile()
                } catch { self.event(["type": "uploadError", "message": error.localizedDescription]) }
                return
            }
            do {
                try self.store.clearStaging(id)
                let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
                if id.hasPrefix("audit:") {
                    guard let config = try Credentials.load(),
                          let upload = try self.store.pendingAudit(owner: config.owner).first(where: { "audit:\($0.event.id)" == id }) else { return }
                    if error == nil { try self.store.receiveAudit(upload, status: status, body: response) }
                    let pending = try self.store.pendingAudit(owner: config.owner).contains { $0.event.id == upload.event.id }
                    if pending {
                        let defaults = UserDefaults.standard
                        if [400, 401, 403, 404, 409, 413, 422].contains(status) {
                            defaults.set(true, forKey: "penhas.upload.blocked.\(id)")
                        } else {
                            let attempts = min(defaults.integer(forKey: "penhas.upload.attempts.\(id)") + 1, 10)
                            defaults.set(attempts, forKey: "penhas.upload.attempts.\(id)")
                            defaults.set(Date().timeIntervalSince1970 + min(21600, pow(2, Double(attempts)) * 30),
                                         forKey: "penhas.upload.next.\(id)")
                        }
                    }
                    self.event(["type": "auditUpload", "id": upload.event.id,
                                "status": pending ? "pending" : "confirmed", "httpStatus": status])
                    self.reconcile()
                    return
                }
                if error == nil { try self.store.receiveUpload(id, status: status, body: response) }
                let record = try self.store.evidence(id)
                self.event(["type": "upload", "id": id, "status": record.status, "httpStatus": status])
                if record.status == "uploaded" {
                    try? FileManager.default.removeItem(at: self.store.audioURL(id).deletingLastPathComponent().appendingPathComponent("upload.body"))
                } else {
                    let defaults = UserDefaults.standard
                    if [400, 401, 403, 404, 413, 422].contains(status) {
                        defaults.set(true, forKey: "penhas.upload.blocked.\(id)")
                    } else {
                        let attempts = min(defaults.integer(forKey: "penhas.upload.attempts.\(id)") + 1, 10)
                        defaults.set(attempts, forKey: "penhas.upload.attempts.\(id)")
                        defaults.set(Date().timeIntervalSince1970 + min(21600, pow(2, Double(attempts)) * 30),
                                     forKey: "penhas.upload.next.\(id)")
                    }
                }
                self.reconcile()
            } catch { self.event(["type": "uploadError", "message": error.localizedDescription]) }
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession _: URLSession) {
        #if DEBUG
        NSLog("PenhasEvidence background URLSession events finished")
        #endif
        queue.async {
            self.eventsFinished = true
            self.reconcile()
        }
    }
    private func finishBackgroundEventsIfReady() {
        guard eventsFinished else { return }
        eventsFinished = false
        let callback = completion
        completion = nil
        DispatchQueue.main.async { callback?() }
    }
    func urlSession(_ _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
