internal import CDarwin.Process
public import Darwin
internal import Encoding
public import Subprocess
public import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension audit_token_t {
    public var pid: pid_t { audit_token_to_pid(self) }
    public var pidVersion: Int32 { audit_token_to_pidversion(self) }
    public var auditSessionID: au_asid_t { audit_token_to_asid(self) }
    public var auditUID: uid_t { audit_token_to_auid(self) }
    public var effectiveUID: uid_t { audit_token_to_euid(self) }
    public var effectiveGID: gid_t { audit_token_to_egid(self) }
    public var realUID: uid_t { audit_token_to_ruid(self) }
    public var realGID: gid_t { audit_token_to_rgid(self) }

    init(ofTask pid: pid_t) throws(ProcessError) {
        var token = Self()
        func copyToken(from name: mach_port_name_t) -> kern_return_t { unsafe copyAuditToken(of: name, into: &token) }
        func copyRemoteToken() throws(ProcessError) -> kern_return_t {
            var name = mach_port_name_t()
            let acquired = unsafe task_name_for_pid(mach_task_self_, pid, &name)
            try ProcessError.require(acquired == KERN_SUCCESS, .mach(MachStatus(acquired)))
            return Mach.Port<Mach.SendRight>(name: name).withBorrowedName(body: copyToken)
        }
        let copied = pid == getpid() ? unsafe copyToken(from: mach_task_self_) : try copyRemoteToken()
        try ProcessError.require(copied == KERN_SUCCESS, .mach(MachStatus(copied)))
        self = token
    }

    public init(peerOf socket: FileDescriptor) throws(Errno) { self = try socket.localOption(LOCAL_PEERTOKEN) }

    public static func current() throws(ProcessError) -> Self { try Self(ofTask: getpid()) }

    public func executable() throws(Errno) -> FilePath {
        var token = self
        return try executablePath { path, capacity in unsafe proc_pidpath_audittoken(&token, &path, capacity) }
    }

    @discardableResult public func requestTermination(_ manner: ProcessInstance.Termination = .request) throws(Errno) -> Signal {
        var token = self
        let requested: Signal
        switch manner {
        case .request:
            var number: Int32 = 0
            try checkPOSIX(unsafe proc_terminate_with_audittoken(&token, &number))
            return Signal(rawValue: number)
        case .force: requested = .kill
        case .signal(let value): requested = value
        }
        try checkPOSIX(unsafe proc_signal_with_audittoken(&token, requested.rawValue))
        return requested
    }
}
