internal import Concurrency
internal import Encoding
internal import Foundation
internal import HamvarMeasurements
internal import NIOCore
internal import NIOHTTP1
internal import NIOPosix
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated final class ScrollPage: Sendable {
    struct Reading: Decodable, Sendable {
        let sequence: Int
        let position: Double
        let events: Int
        let frames: Int
        let up: Double
        let down: Double
        let clipped: Bool
    }

    enum Action: String, Encodable, Sendable { case center, read, finish }

    private struct Command: Encodable, Sendable {
        let sequence: Int
        let action: Action
    }

    private struct Request: Sendable {
        let command: Command
        let ready = Deferred<Reading?, Never>()
        let next = Deferred<Command, Never>()
    }

    private let request = Mutex(Request(command: Command(sequence: 0, action: .read)))
    private let ended = Deferred<Bool, Never>()
    private let clients = Mutex<[ObjectIdentifier: NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>]?>([:])
    private let path: String
    private let extent: Double

    init(id: UUID, extent: Double) { (path, self.extent) = ("/" + id.uuidString, extent) }

    var active: Bool { !ended.isResolved }

    private func advance(_ action: Action) -> Request {
        let (previous, pending) = request.withLock { current in
            let pending = Request(command: Command(sequence: current.command.sequence + 1, action: action))
            return (exchange(&current, with: pending), pending)
        }
        previous.next.resolve(pending.command)
        return pending
    }

    func measure(_ action: Action) async throws(any Error) -> Reading {
        let pending = advance(action)
        try Archive.MeasurementError.require(active, .missing("visible measurement page"))
        return try await Archive.MeasurementError.require(pending.ready.value(), or: .missing("visible measurement page"))
    }

    @MainActor func serve(_ body: @MainActor (URL) async throws(any Error) -> [String]) async throws(any Error) -> Experiment.Report {
        let host = "127.0.0.1"
        let server = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup).bind(host: host, port: 0) { [self] channel in
            channel.pipeline.configureHTTPServerPipeline().flatMapThrowing { try self.admit(channel) }
        }
        defer { await closePending() }
        let report: (lines: [String], closed: Bool) = try await server.executeThenClose { arrivals in
            let port = try Archive.MeasurementError.require(server.channel.localAddress?.port, or: .unavailable)
            let url = try Archive.MeasurementError.require(URL(string: "http://\(host):\(port)\(path)"), or: .unavailable)
            return try await withThrowingDiscardingTaskGroup { group in
                defer { group.cancelAll() }
                group.addTask { [self] in
                    do {
                        try await withThrowingDiscardingTaskGroup { children in
                            defer { children.cancelAll() }
                            try await arrivals.forEach { client in
                                try Task.checkCancellation()
                                children.addTask { try await self.serve(client) }
                            }
                        }
                    } catch where Task.isCancelled {}
                }
                let result = await Result { () async throws(any Error) in try await body(url) }
                let connected = request.withLock { $0.ready.isResolved }
                _ = advance(.finish)
                let grace = connected ? Experiment.limit - Experiment.budget : .zero
                let closed = try await Task.withDeadline(in: grace, clock: ContinuousClock()) { [ended = self.ended] in try await ended.value() }
                return (try result.get(), closed == true)
            }
        }
        let status = report.closed ? "measurement page: closed" : "measurement page: close unconfirmed"
        return .init(lines: report.lines + [status], clean: report.closed && !server.channel.isActive)
    }

    // --- [CONNECTIONS]

    private func admit(_ channel: any Channel) throws(any Error) -> NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart> {
        do {
            return try clients.withLock { held in
                try Archive.MeasurementError.require(held != nil, .unavailable)
                let client = try NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>(wrappingChannelSynchronously: channel)
                held?[ObjectIdentifier(channel)] = client
                return client
            }
        } catch {
            channel.close(promise: nil)
            throw error
        }
    }

    private func closePending() async {
        let pending = clients.withLock { $0.take() } ?? [:]
        await withDiscardingTaskGroup { group in
            pending.values.forEach { client in group.addTask { do { try await client.executeThenClose { _, _ in } } catch { client.channel.close(promise: nil) } } }
        }
    }

    private func serve(_ client: NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>) async throws(any Error) {
        defer { clients.withLock { $0?[ObjectIdentifier(client.channel)] = nil } }
        try await client.executeThenClose { incoming, outgoing in
            var head: HTTPRequestHead?
            var body = ByteBuffer()
            try await incoming.forEach { part in
                switch part {
                case .head(let request):
                    head = request
                    body.clear()
                case .body(let bytes): body.writeImmutableBuffer(bytes)
                case .end:
                    let request = try Archive.MeasurementError.require(head.take(), or: .unavailable)
                    let (status, type, payload) = try await response(to: request, body: body)
                    let headers: HTTPHeaders = ["content-type": type, "content-length": String(payload.readableBytes), "cache-control": "no-store"]
                    let response = HTTPResponseHead(version: request.version, status: status, headers: headers)
                    try await outgoing.write(contentsOf: [.head(response), .body(.byteBuffer(payload)), .end(nil)])
                }
            }
        }
    }

    private func response(to head: HTTPRequestHead, body: ByteBuffer) async throws(any Error) -> (HTTPResponseStatus, String, ByteBuffer) {
        switch (head.method, head.uri) {
        case (.GET, path): return (.ok, "text/html; charset=utf-8", ByteBuffer(string: content))
        case (.POST, path + "/end"):
            let current = request.withLock { $0 }
            let closed = try JSONDecoder().decode(Bool.self, from: Data(body.readableBytesView))
            ended.resolve(current.command.action == .finish && closed)
            current.ready.resolve(nil)
            return (.noContent, "text/plain", ByteBuffer())
        case (.POST, path):
            let reading = try JSONDecoder().decode(Reading.self, from: Data(body.readableBytesView))
            let pending = request.withLock { $0 }
            let command: Command
            switch reading.sequence {
            case pending.command.sequence:
                pending.ready.resolve(reading)
                command = try await pending.next.value()
            default: command = pending.command
            }
            return try (.ok, "application/json", ByteBuffer(bytes: JSONEncoder().encode(command)))
        default: return (.notFound, "text/plain", ByteBuffer())
        }
    }

    // --- [PAGE]

    private var content: String {
        """
        <!doctype html><meta charset="utf-8"><title>\(path.dropFirst())</title>
        <style>
        :root{color-scheme:light dark;font-family:system-ui;overscroll-behavior:none}
        body{margin:0}output{position:fixed;inset:0;display:grid;place-items:center;text-align:center}
        </style>
        <output role="status">Measuring scroll distance…</output>
        <script>
        const output = document.querySelector("output")
        const end = () => document.scrollingElement.scrollHeight - innerHeight
        const frame = () => new Promise(requestAnimationFrame)
        const signal = closed => navigator.sendBeacon(location.pathname + "/end", JSON.stringify(closed))
        let events = 0, frames = 0, sequence = 0, previous = 0, up = 0, down = 0, clipped = false, scrolling = false, finishing = false
        document.body.style.height = (innerHeight + 2 * (innerHeight + \(extent))) + "px"
        addEventListener("pagehide", () => signal(true), { once: true })
        document.addEventListener("visibilitychange", () => {
          if (!finishing && document.hidden) signal(false)
        })
        addEventListener("wheel", () => events++, { passive: true })
        addEventListener("scroll", () => {
          scrolling = true
          frames++
          const distance = scrollY - previous
          previous = scrollY
          up += Math.max(0, -distance)
          down += Math.max(0, distance)
          clipped ||= scrollY <= 0 || scrollY >= end()
        }, { passive: true })
        addEventListener("scrollend", () => { scrolling = false })
        async function observe() {
          if (document.hidden) return signal(false)
          while (!finishing) {
            const body = JSON.stringify({sequence, position:scrollY, events, frames, up, down, clipped})
            const response = await fetch(location.pathname, {method:"POST", body})
            const next = await response.json()
            finishing = next.action === "\(Action.finish.rawValue)"
            if (finishing) {
              output.textContent = "Measurement finished. You can close this tab."
              window.close()
              await frame()
              return signal(false)
            }
            const center = next.action === "\(Action.center.rawValue)"
            if (center) scrollTo(0, end() / 2)
            await frame()
            await frame()
            while (scrolling) await frame()
            if (center) {
              previous = scrollY
              events = frames = up = down = 0
              clipped = false
            }
            sequence = next.sequence
          }
        }
        observe().catch(() => { output.textContent = "Measurement stopped. You can close this tab." })
        </script>
        """
    }
}
