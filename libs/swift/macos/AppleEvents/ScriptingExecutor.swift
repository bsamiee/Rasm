internal import Carbon.OpenScripting
internal import CoreServices.AE
internal import Encoding
public import Errors
public import Foundation
internal import OrderedCollections

// --- [CONSTANTS] -----------------------------------------------------------------------

private let getScriptingDefinitionEvent = AEEventID(0x6773_6466)

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScriptingDictionary {
    // --- [DEFINITIONS]

    public static func definition(of target: sending NSAppleEventDescriptor, within deadline: Duration? = nil) async throws(DomainError<AppleEventReason>) -> Data {
        let request = NSAppleEventDescriptor.event(class: AEEventClass(kASAppleScriptSuite), id: getScriptingDefinitionEvent, target: target)
        return try await NSAppleEventDescriptor.send(request, within: deadline) { reply in (reply.coerce(toDescriptorType: DescType(typeUTF8Text)) ?? reply).data }
    }

    @concurrent
    public static func definition(terminology bundle: URL) async throws(DomainError<AppleEventReason>) -> Data {
        let (status, definition): (OSStatus, Data?) = await withTaskExecutorPreference(appleEventQueue) {
            var copied: Unmanaged<CFData>?
            let code: OSStatus = unsafe OSACopyScriptingDefinitionFromURL(bundle as CFURL, Int32(kOSAModeNull), &copied)
            let data: Data? = unsafe copied?.takeRetainedValue() as Data?
            return (code, data)
        }
        guard status == noErr, let definition else {
            throw DomainError<AppleEventReason>(subject: bundle.path(percentEncoded: false), reason: .osa(AppleEventStatus(status)))
        }
        return definition
    }

    // --- [COMMANDS]

    func command(_ query: Command.Query?, taking arguments: Set<String>) throws(SearchError) -> Command {
        let matching: (Command) -> Bool =
            switch query {
                case .some(.name(let name)): { command in command.name == name || command.synonyms.contains(name) }
                case .some(.code(let code)): { command in command.code == code }
                case .none: { command in command == self.script }
            }
        let codes: [(argument: String, code: FourCharCode?)] = arguments.map { argument in (argument, FourCharCode(codeString: argument)) }
        let takes: (Command) -> Bool = { command in
            codes.allSatisfy { argument, code in command.parameters.contains { term in term.name == argument || term.synonyms.contains(argument) || term.code == code } }
        }
        let named: [[Command]] = [Command.language, commands].map { scope in scope.filter(matching) }
        let found: [Command] = named.map { scope in scope.filter(takes) }.first { scope in !scope.isEmpty } ?? []
        let kind = query == nil ? "script command" : "command"
        return try SearchError.single(
            found,
            subject: arguments.isEmpty ? kind : "\(kind) (\(arguments.sorted().joined(separator: ", ")))",
            query: query?.description,
            candidates: named.joined().isEmpty
                ? OrderedSet<String>([Command.language, commands].joined().filter { command in takes(command) && !command.hidden }.map(\.name)).elements
                : Scope(named.joined().flatMap(\.parameters)).visibleNames,
            named: \.code.codeString,
        )
        .get()
    }

    // --- [EVENTS]

    private func event(
        _ command: Command,
        arguments: [String: AppleEventValue],
        target: NSAppleEventDescriptor,
    ) throws(AggregateError<DomainError<AppleEventReason>>) -> NSAppleEventDescriptor {
        let scopes = [Scope(command.parameters)]
        let parameters: [(AEKeyword, NSAppleEventDescriptor)] = try AggregateError.traverse(arguments.sorted { left, right in left.key < right.key }) { key, value in
            Result { () throws(AggregateError<DomainError<AppleEventReason>>) in
                let term = try Self.resolve(key, in: scopes).get()
                return (term.code, try value.descriptor(as: term.types, in: self))
            }
        }
        .get()
        let event = NSAppleEventDescriptor.makeEvent(class: command.eventClass, id: command.eventID, target: target, parameters: parameters)
        event.setAttribute(.null(), forKeyword: AEKeyword(keySubjectAttr))
        let direct = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
        let activates: Bool =
            switch (command.eventClass, command.eventID, direct?.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue, direct?.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue) {
                case (AEEventClass(kAEMiscStandards), AEEventID(kAEActivate), _, _),
                    (AEEventClass(kAECoreSuite), AEEventID(kAESetData), FourCharCode(formPropertyID), FourCharCode(pIsFrontProcess)):
                    true
                case (AEEventClass(kAECoreSuite), AEEventID(kAESetData), FourCharCode(formPropertyID), FourCharCode(pProperties)):
                    event.paramDescriptor(forKeyword: AEKeyword(keyAEData))?.forKeyword(FourCharCode(pIsFrontProcess)) != nil
                default: false
            }
        guard !activates else {
            throw AggregateError(first: DomainError<AppleEventReason>(subject: "\(command.name) (\(command.code.codeString))", reason: .activating))
        }
        return event
    }

    private func resolveCommand(_ query: Command.Query?, taking arguments: Set<String>) throws(AggregateError<DomainError<AppleEventReason>>) -> Command {
        do throws(SearchError) {
            return try command(query, taking: arguments)
        } catch {
            throw AggregateError(first: DomainError<AppleEventReason>(subject: query?.description ?? error.subject, reason: .unmatched(error)))
        }
    }

    public func send(
        _ query: Command.Query?,
        arguments: [String: AppleEventValue],
        target: sending NSAppleEventDescriptor,
        within deadline: Duration? = nil,
    ) async throws(AggregateError<DomainError<AppleEventReason>>) -> AppleEventValue {
        let resolved = try resolveCommand(query, taking: Set(arguments.keys))
        let descriptor = try event(resolved, arguments: arguments, target: target)
        do throws(DomainError<AppleEventReason>) {
            return try await NSAppleEventDescriptor.send(
                descriptor,
                within: deadline,
                formatOffending: { object in
                    switch Result(catching: { try JSONLines.encoder().encode(AppleEventValue(object, in: self)) }) {
                        case .success(let data): String(decoding: data, as: UTF8.self)
                        case .failure(let error): error.localizedDescription
                    }
                },
                reading: { reply in AppleEventValue(reply, in: self) },
            )
        } catch {
            throw AggregateError(first: error)
        }
    }
}
