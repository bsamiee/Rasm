namespace Rasm.Rhino.Rui;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class RuiReason : IFaultReason {
    public static readonly RuiReason Malformed = new("RUI0001", "is not a <project> <plug-in> <toolbar file> <references> argument list");
    public static readonly RuiReason Unloadable = new("RUI0002", "fails to load with its references");
    public static readonly RuiReason Unidentified = new("RUI0003", "carries no GuidAttribute plug-in id");
    public static readonly RuiReason Unsupported = new("RUI0004", "carries an enabled or marked rule, which a toolbar button cannot update");
    public static readonly RuiReason Repeated = new("RUI0005", "names more than one distinct toolbar file element");
    public static readonly RuiReason Missing = new("RUI0006", "is no embedded resource of its assembly");
    public static readonly RuiReason Unregistered = new("RUI0007", "runs in a macro but is no command the plug-in registers");
    public static readonly RuiReason Failed = new("RUI0008", "failed");
    public static readonly RuiReason Ambiguous = new("RUI0009", "declares more than one plug-in definition");

    public string Message { get; }
}
