namespace Darkroom;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class DarkroomReason : IFaultReason {
    public static readonly DarkroomReason Missing = new("not found");
    public static readonly DarkroomReason Unlisted = new("not a listed effect kind");
    public static readonly DarkroomReason HoldRange = new("outside the hold duration range");
    public static readonly DarkroomReason LineCount = new("under one scan line");
    public static readonly DarkroomReason TableShape = new("decodes to no single table of its format");
    public static readonly DarkroomReason Precision = new("invalid or past single-precision range");
    public static readonly DarkroomReason Frustum = new("viewport frustum invalid");
    public static readonly DarkroomReason Padded = new("differs from the padded frame size");
    public static readonly DarkroomReason Lights = new("flare anchor needs scene lights");
    public static readonly DarkroomReason ColorDepth = new("file format has no such color depth");
    public static readonly DarkroomReason WorkerTag = new("not a GUID");
    public static readonly DarkroomReason Address = new("not an absolute URI");
    public static readonly DarkroomReason ProcessId = new("not a process id");
    public static readonly DarkroomReason Unset = new("environment variable unset");
    public static readonly DarkroomReason Scripted = new("mode refused, command runs from scripts alone");
    public static readonly DarkroomReason Empty = new("render queue has no entry turned on");
    public static readonly DarkroomReason Unqueued = new("numbers no render queue entry");
    public static readonly DarkroomReason Unplanned = new("entry cannot be planned");
    public static readonly DarkroomReason Beyond = new("frame past the entry's frame count");
    public static readonly DarkroomReason SunStudy = new("document has no sun study");
    public static readonly DarkroomReason Running = new("process already runs the render queue");
    public static readonly DarkroomReason Untitled = new("document never saved");
    public static readonly DarkroomReason Unrendered = new("rendering failed");
    public static readonly DarkroomReason Unsaved = new("rendering ended unsaved");
    public static readonly DarkroomReason Unrecorded = new("rendering has no saved state");
    public static readonly DarkroomReason SystemCall = new("system call failed");
    public static readonly DarkroomReason Unviewed = new("names no view in the document");
    public static readonly DarkroomReason Overscan = new("sets overscan outside the active viewport");
    public static readonly DarkroomReason Unsized = new("has no valid render size");
    public static readonly DarkroomReason Renderer = new("render plug-in not installed");
    public static readonly DarkroomReason Off = new("turned off");
    public static readonly DarkroomReason Edited = new("untitled document has unsaved edits");
    public static readonly DarkroomReason Unattended = new("linked block update style stops unattended renders");
    public static readonly DarkroomReason Cpu = new("renders on the CPU in safe mode");
    public static readonly DarkroomReason Texture = new("texture file not found");
    public static readonly DarkroomReason Unreadable = new("linked file cannot be read");
    public static readonly DarkroomReason Stale = new("linked file out of date");
    public static readonly DarkroomReason Cyclic = new("linked files link each other");
    public static readonly DarkroomReason Units = new("linked file units differ from the block's");
    public static readonly DarkroomReason Uncopied = new("file outside the document copy");
    public static readonly DarkroomReason Reserve = new("free bytes under the reserve");
    public static readonly DarkroomReason Space = new("free bytes under the document copy size");
    public static readonly DarkroomReason JobType = new("job type missing from the Flamenco manager");
    public static readonly DarkroomReason Refused = new("server refused the request");
    public static readonly DarkroomReason Request = new("request failed");

    public string Message { get; }
}
