namespace Darkroom;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class DarkroomReason : IFaultReason {
    public static readonly DarkroomReason Unlisted = new("not a listed effect kind");
    public static readonly DarkroomReason Lights = new("no scene lights");
    public static readonly DarkroomReason Empty = new("no entry");
    public static readonly DarkroomReason Unviewed = new("no such view in the document");
    public static readonly DarkroomReason Overscan = new("overscan needs the active viewport");
    public static readonly DarkroomReason Unrenderable = new("cannot render");
    public static readonly DarkroomReason Space = new("exceeds the free space");
    public static readonly DarkroomReason Reserve = new("under the free-space reserve");
    public static readonly DarkroomReason Unreadable = new("cannot be read");
    public static readonly DarkroomReason Missing = new("not found");
    public static readonly DarkroomReason Off = new("turned off");
    public static readonly DarkroomReason Running = new("already running");
    public static readonly DarkroomReason Edited = new("unsaved edits");
    public static readonly DarkroomReason Unattended = new("stops unattended renders");
    public static readonly DarkroomReason Stale = new("out of date");
    public static readonly DarkroomReason Cyclic = new("links each other");
    public static readonly DarkroomReason Units = new("mixed unit systems");
    public static readonly DarkroomReason Cpu = new("runs on CPU");
    public static readonly DarkroomReason Uncopied = new("outside the document copy");
    public static readonly DarkroomReason Invalid = new("fails validation");
    public static readonly DarkroomReason Beyond = new("past the entry's frames");
    public static readonly DarkroomReason Refused = new("refused by its server");
    public static readonly DarkroomReason Failed = new("did not succeed");
    public static readonly DarkroomReason Unsaved = new("ended without a saved rendering");

    public string Message { get; }
}
