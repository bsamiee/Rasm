using System.Diagnostics;
using System.Globalization;
using System.Reflection;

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
    public static readonly RuiReason Linked = new("RUI0012", "links to a toolbar from a menu, which cannot show a toolbar flyout");

    public string Message { get; }

    internal static (string Code, string Message)[] Diagnostics(Error error)
        => [.. error.FoldM(static leaf => Seq((leaf is Fault<RuiReason> fault ? fault.Reason.IfNone(Failed).Key : Failed.Key, Described(leaf)))).As()];

    private static readonly Option<string> s_repository = Repository(typeof(RuiReason).Assembly);

    private static string Described(Error error) => string.Join(": ", Seq(error.Messages().ReplaceLineEndings(": ")) + Origin(error).ToSeq());

    private static Option<string> Origin(Error error)
        => from thrown in error.Causes().Choose(static cause => cause.Exception).Last
           let frame = toSeq(new StackTrace(thrown, fNeedFileInfo: true).GetFrames())
               .Choose(static frame => Optional(frame.GetMethod()).Map(method => (Frame: frame, Method: method)))
               .Find(static held => Repository(held.Method.Module.Assembly).Exists(url => s_repository.Exists(own => string.Equals(own, url, StringComparison.Ordinal))))
           select string.Join(" at ", Seq(thrown.GetType().FullName ?? thrown.GetType().Name) + frame.Map(static held => string.Join(" in ",
               Seq($"{held.Method.DeclaringType}.{held.Method.Name}")
               + Optional(held.Frame.GetFileName()).Map(file => string.Create(CultureInfo.InvariantCulture, $"{file}:line {held.Frame.GetFileLineNumber()}")).ToSeq())).ToSeq());

    private static Option<string> Repository(Assembly assembly)
        => toSeq(assembly.GetCustomAttributes<AssemblyMetadataAttribute>()).Find(static held => held.Key is "RepositoryUrl").Bind(static held => Optional(held.Value));
}
