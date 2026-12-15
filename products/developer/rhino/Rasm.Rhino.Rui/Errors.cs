namespace Rasm.Rhino.Rui;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class RuiReason : IFaultReason {
    internal const string ArgumentsCode = "RUI0001";
    internal const string ArgumentsMessage = "expects <project> <plug-in> <toolbar file> <references> as full paths";
    internal const string UnloadableCode = "RUI0002";
    internal const string UnloadableMessage = "fails to load with its references";

    public static readonly RuiReason Arguments = new(ArgumentsCode, ArgumentsMessage);
    public static readonly RuiReason Unloadable = new(UnloadableCode, UnloadableMessage);
    public static readonly RuiReason Unidentified = new("RUI0003", "carries no GuidAttribute plug-in id");
    public static readonly RuiReason Unsupported = new("RUI0004", "carries an enabled or marked rule, which a toolbar button cannot update");
    public static readonly RuiReason Repeated = new("RUI0005", "names more than one distinct toolbar file element");
    public static readonly RuiReason Missing = new("RUI0006", "is no embedded resource of its assembly");
    public static readonly RuiReason Unregistered = new("RUI0007", "runs in a macro but is no command the plug-in registers");
    public static readonly RuiReason Failed = new("RUI0008", "failed");
    public static readonly RuiReason Ambiguous = new("RUI0009", "declares more than one plug-in definition");
    public static readonly RuiReason Refused = new("RUI0010", "assigns an option its command lacks, or a value the option refuses");
    public static readonly RuiReason Ignored = new("RUI0011", "ends in mac, win, or linux, which Rhino reads as a file of that system alone");
    public static readonly RuiReason Linked = new("RUI0012", "holds a link to a toolbar of another file, which a menu cannot show");

    public string Message { get; }
}
