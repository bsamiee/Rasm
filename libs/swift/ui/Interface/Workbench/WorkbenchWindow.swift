internal import AppKit
internal import AsyncAlgorithms
internal import Foundation
internal import Logging
internal import Observation
internal import SwiftUI

// --- [VALUES] --------------------------------------------------------------------------

private let logger = Logger(label: "Interface.Workbench")

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class WorkbenchWindow<ID: Hashable & Sendable, Subject: Hashable> {
    struct Occurrence: Hashable, Sendable {
        let id: ID
        let opening: UUID
    }

    struct Closing {
        let overlays: OverlayController?
        let commit: @MainActor (ID) -> Void
    }

    private struct Opened {
        let subject: Subject
        let occurrence: Occurrence
    }

    private struct Request {
        let token: UUID
        let task: Task<Bool, Never>
    }

    private(set) var closing: Set<ID> = []

    @ObservationIgnored private(set) weak var window: NSWindow?
    @ObservationIgnored private var opened: [ID: Opened] = [:]
    @ObservationIgnored private var panels: [ID: WorkbenchPaneDescriptor] = [:]
    @ObservationIgnored private var requests: [ID: Request] = [:]
    @ObservationIgnored private var batch: Task<Void, Never>?

    isolated deinit { cancelRequests() }

    func attach(to window: NSWindow?) {
        self.window = window
        switch window {
        case .some: ()
        case nil: cancelRequests()
        }
    }

    private func cancelRequests() {
        batch?.cancel()
        requests.values.forEach { request in request.task.cancel() }
    }

    // --- [PRESENTATIONS]

    func adopt(_ subjects: [ID: Subject], panels: [ID: WorkbenchPaneDescriptor]) {
        let previous = opened
        opened = subjects.mapKeyedValues { id, subject in previous[id].flatMap { $0.subject == subject ? $0 : nil } ?? Opened(subject: subject, occurrence: Occurrence(id: id, opening: UUID())) }
        self.panels = panels
        previous.values.filter { occurrence(of: $0.occurrence.id) != $0.occurrence }.forEach { retired in withdraw(retired.occurrence.id)?.task.cancel() }
    }

    func occurrence(of id: ID) -> Occurrence? { opened[id]?.occurrence }

    private func panel(of occurrence: Occurrence) -> WorkbenchPaneDescriptor? {
        self.occurrence(of: occurrence.id) == occurrence ? panels[occurrence.id] ?? WorkbenchPaneDescriptor(describing: occurrence.id) : nil
    }

    // --- [CLOSING]

    @discardableResult func requestClose(_ id: ID, _ closing: Closing) -> Task<Bool, Never>? {
        switch (occurrence(of: id), requests[id]) {
        case (let occurrence?, nil):
            let token = UUID()
            let task = Task { @MainActor [weak self] in
                let isPermitted = await self?.permitsClose(occurrence, asking: closing.overlays) == true
                return self?.settle(occurrence, token: token, isPermitted: isPermitted, closing) == true
            }
            requests[id] = Request(token: token, task: task)
            self.closing.insert(id)
            return task
        case (nil, _), (.some, .some): return nil
        }
    }

    @discardableResult func close(_ id: ID, _ closing: Closing) async -> Bool {
        let task = requestClose(id, closing)
        return await withTaskCancellationHandler {
            await task?.value ?? false
        } onCancel: {
            task?.cancel()
        }
    }

    func requestClose(_ ids: [ID], _ closing: Closing) {
        batch =
            batch
            ?? Task { @MainActor [weak self] in
                await self?.close(ids, closing)
                self?.batch = nil
            }
    }

    func close(_ ids: [ID], _ closing: Closing) async { _ = await ids.compactMap(occurrence).async.allSatisfy { @MainActor occurrence in await self.closes(occurrence, closing) } }

    private func withdraw(_ id: ID) -> Request? {
        closing.remove(id)
        return requests.removeValue(forKey: id)
    }

    private func settle(_ occurrence: Occurrence, token: UUID, isPermitted: Bool, _ closing: Closing) -> Bool {
        let answered = requests[occurrence.id]?.token == token ? withdraw(occurrence.id) : nil
        switch answered.flatMap({ _ in isPermitted ? panel(of: occurrence) : nil }) {
        case let panel? where !panel.isPinned:
            opened[occurrence.id] = nil
            closing.commit(occurrence.id)
            return true
        case .some, nil: return false
        }
    }

    private func closes(_ occurrence: Occurrence, _ closing: Closing) async -> Bool {
        switch panel(of: occurrence) {
        case _ where Task.isCancelled: return false
        case let panel? where !panel.isPinned:
            let isClosed = await close(occurrence.id, closing)
            return !Task.isCancelled && (isClosed || self.occurrence(of: occurrence.id) != occurrence)
        case .some, nil: return true
        }
    }

    private func permitsClose(_ occurrence: Occurrence, asking overlays: OverlayController?) async -> Bool {
        let overlays = overlays ?? window.map { _ in OverlayController() }
        return await WorkbenchPaneDescriptor.permitsClose(
            { self.panel(of: occurrence) },
            ask: { question in
                switch overlays {
                case let overlays?: return await overlays.ask(question.title, message: question.message, answers: question.answers, on: window)
                case nil:
                    logger.warning("A pane stays open, as neither its window nor an overlay controller is there to ask with", metadata: ["pane": "\(String(localized: question.title))"])
                    return nil
                }
            },
            report: { error in
                _ = await overlays?.ask(
                    LocalizedStringResource("“\(String(localized: panel(of: occurrence)?.title ?? ""))” could not be saved.", bundle: .module), message: "\(error.localizedDescription)",
                    answers: [Overlay.Answer(LocalizedStringResource("OK", bundle: .module), value: ())], on: window)
            })
    }
}
