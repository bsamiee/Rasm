namespace Rasm.RhinoCommon;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RhinoReason : IFaultReason {
    public static readonly RhinoReason Declined = new("host declined");
    public static readonly RhinoReason Missing = new("not found");
    public static readonly RhinoReason Invalid = new("fails validation");
    public static readonly RhinoReason OutOfRange = new("out of range");
    public static readonly RhinoReason Repeated = new("appears more than once");
    public static readonly RhinoReason Mismatched = new("wrong type");
    public static readonly RhinoReason Unavailable = new("unavailable in its plug-in state");
    public static readonly RhinoReason Unsupported = new("not supported by the host");
    public static readonly RhinoReason Raised = new("script raised");
    public static readonly RhinoReason Unfinished = new("did not complete");
    public static readonly RhinoReason Nothing = new("command ended with nothing");
    public static readonly RhinoReason Exited = new("command ended with Rhino exiting");
    public static readonly RhinoReason Unknown = new("unknown command");
    public static readonly RhinoReason Taken = new("already in use");
    public static readonly RhinoReason Unwritable = new("cannot be written");
    public static readonly RhinoReason Unreadable = new("cannot be read");
    public static readonly RhinoReason Unqualified = new("malformed");
    public static readonly RhinoReason OutOfMemory = new("out of memory");
    public static readonly RhinoReason Failed = new("failed");

    public string Message { get; }
}
