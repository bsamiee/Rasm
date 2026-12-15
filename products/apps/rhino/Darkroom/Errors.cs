namespace Darkroom;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class DarkroomReason : IFaultReason {
    public static readonly DarkroomReason Missing = new("not found");
    public static readonly DarkroomReason ColorDepth = new("file format has no such color depth");
    public static readonly DarkroomReason Included = new("included looks stay as published");
    public static readonly DarkroomReason Duplicate = new("another look holds this name here");
    public static readonly DarkroomReason Address = new("not an absolute URI");
    public static readonly DarkroomReason ProcessId = new("not a process id");
    public static readonly DarkroomReason Unset = new("environment variable unset");
    public static readonly DarkroomReason NoActiveEntries = new("render queue has no entry turned on");
    public static readonly DarkroomReason Unqueued = new("numbers no render queue entry");
    public static readonly DarkroomReason Unplanned = new("entry cannot be planned");
    public static readonly DarkroomReason SunStudy = new("document has no sun study");
    public static readonly DarkroomReason Running = new("process already runs the render queue");
    public static readonly DarkroomReason Unviewed = new("names no view in the document");
    public static readonly DarkroomReason Edited = new("untitled document has unsaved edits");
    public static readonly DarkroomReason Unattended = new("linked block update style stops unattended renders");
    public static readonly DarkroomReason Uncopied = new("file outside the document copy");
    public static readonly DarkroomReason Space = new("free bytes under the document copy size");
    public static readonly DarkroomReason Refused = new("server refused the request");
    public static readonly DarkroomReason Request = new("request failed");

    public string Message { get; }
}
