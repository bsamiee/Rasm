

namespace Darkroom;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class DarkroomReason : IFaultReason {
    public static readonly DarkroomReason Missing = new("not found");
    public static readonly DarkroomReason MissingLook = new("render look unavailable");
    public static readonly DarkroomReason LookChannels = new("render channels unavailable");
    public static readonly DarkroomReason LookOwner = new("look's object or material is unavailable in this document");
    public static readonly DarkroomReason ColorDepth = new("file format has no such color depth");
    public static readonly DarkroomReason Included = new("included looks stay as published");
    public static readonly DarkroomReason NoStudioFolder = new("no studio looks folder is set");
    public static readonly DarkroomReason Duplicate = new("another look holds this name here");
    public static readonly DarkroomReason Address = new("not an absolute URI");
    public static readonly DarkroomReason ProcessId = new("not a process id");
    public static readonly DarkroomReason NoActiveEntries = new("render queue has no entry turned on");
    public static readonly DarkroomReason Unplanned = new("entry cannot be planned");
    public static readonly DarkroomReason NoAnimation = new("document has no animation");
    public static readonly DarkroomReason Edited = new("untitled document has unsaved edits");
    public static readonly DarkroomReason Unattended = new("linked block update style stops unattended renders");
    public static readonly DarkroomReason Uncopied = new("file outside the document copy");
    public static readonly DarkroomReason Refused = new("server refused the request");
    public static readonly DarkroomReason Busy = new("work under way holds it");
    public static readonly DarkroomReason Request = new("request failed");

    public string Message { get; }
}
