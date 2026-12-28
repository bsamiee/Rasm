namespace Darkroom;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class FinishingReason : IFaultReason {
    public static readonly FinishingReason Missing = new("not found");
    public static readonly FinishingReason MissingLook = new("render look unavailable");
    public static readonly FinishingReason LookChannels = new("render channels unavailable");
    public static readonly FinishingReason LookOwner = new("look's object or material is unavailable in this document");
    public static readonly FinishingReason ColorDepth = new("file format has no such color depth");
    public static readonly FinishingReason Included = new("included looks stay as published");
    public static readonly FinishingReason NoStudioFolder = new("no studio looks folder is set");
    public static readonly FinishingReason Duplicate = new("another look holds this name here");
    public static readonly FinishingReason Address = new("not an absolute URI");
    public static readonly FinishingReason ProcessId = new("not a process id");
    public static readonly FinishingReason NoActiveEntries = new("render queue has no entry turned on");
    public static readonly FinishingReason Unplanned = new("entry cannot be planned");
    public static readonly FinishingReason NoAnimation = new("document has no animation");
    public static readonly FinishingReason Edited = new("untitled document has unsaved edits");
    public static readonly FinishingReason Unattended = new("linked block update style stops unattended renders");
    public static readonly FinishingReason Uncopied = new("file outside the document copy");
    public static readonly FinishingReason Refused = new("server refused the request");
    public static readonly FinishingReason Busy = new("work under way holds it");
    public static readonly FinishingReason Request = new("request failed");

    public string Message { get; }
}
