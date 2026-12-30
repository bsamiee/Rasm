using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string ControlFlowCategory = "ControlFlow";

    private const string SentinelTitle = "Sentinel stands for absence, state absence in the type";

    private const string SentinelMessage = "`{1}` stands for absence in `{0}`, state absence through {2}";

    public static readonly DiagnosticDescriptor CoveredCatchAll = Create(
        "TNET0201", ControlFlowCategory,
        "Catch-all arm over covered enum, delete the arm",
        "Catch-all arm over `{0}` matches no declared member, delete the arm",
        "A fallback is redundant when every reachable enum value is a declared member and each member has an arm.",
        [Fixable]);

    public static readonly DiagnosticDescriptor FallbackCatchAll = Create(
        "TNET0202", ControlFlowCategory,
        "Catch-all arm or conditional dispatch over an enum, closed type, union or smart enum, name every case",
        "{0} over `{1}` hides the next case, {2}",
        "A catch-all gives a case added later the result of an older one. Name uncovered cases where the set is complete and each case is accessible. " +
            "An enum can have unnamed values. A union can hold no case. Keep a branch for each input the named cases cannot cover.",
        [Fixable]);

    public static readonly DiagnosticDescriptor TypeParameterTest = Create(
        "TNET0203", ControlFlowCategory,
        "Concrete type test on a constrained generic input",
        "`{0}` selects `{2}` from `{1}`, dispatch through the constraint",
        "A generic operation tied to a concrete subtype bypasses its source-defined constraint. An external override or interface can require the dispatch to remain at the boundary.");

    public static readonly DiagnosticDescriptor ValueFactoryOverload = Create(
        "TNET0204", ControlFlowCategory,
        "Overloads take a value and its factory, keep one overload",
        "`{0}` takes `{1}` as a value and `{2}` as a factory, which multiplies binds at calls passing a lambda in that position, keep one overload",
        "A value and its parameterless factory compete for the same generic slot only when the remaining parameters, defaults, passing modes and return contracts agree.");

    public static readonly DiagnosticDescriptor DroppedOutcome = Create(
        "TNET0205", ControlFlowCategory,
        "Dropped outcome beside an `out` value read afterward, branch on the outcome",
        "`{0}` returns its outcome beside an `out` value, and code reads that value with no test of the outcome, branch on what `{0}` returns",
        "Branch on the result before reading an output that can be invalid on failure. " +
            "A method with a `FilledOutput` row in MemberRoles or `Taraz.MemberRole` assembly metadata promises to populate it on every path.");

    public static readonly DiagnosticDescriptor BypassedFactory = Create(
        "TNET0206", ControlFlowCategory,
        "Constructor open beside a factory that refuses its arguments, make it private",
        "`{0}` can refuse arguments that the constructor of `{1}` accepts from equal callers, make that constructor private",
        "A caller can bypass factory validation when an equally accessible constructor takes the same inputs and performs no validation of its own, guard calls and helpers included.");

    public static readonly DiagnosticDescriptor RefusedArgument = Create(
        "TNET0207", ControlFlowCategory,
        "Member refuses the supplied argument",
        "`{0}` takes `{1}` for `{2}`, where it {3}",
        "Embedded Arguments tables name a member, its parameter, the refused values and the reason. A report needs every value reaching the parameter to match.");

    public static readonly DiagnosticDescriptor UntestedResult = Create(
        "TNET0208", ControlFlowCategory,
        "Failure result used without a test, test it first",
        "`{0}` can return {2}, and `{1}` uses its result with no test, test that result first",
        "Index searches return a negative index when nothing matches, and CultureInfo.LCID returns 4096 for an unassigned culture. " +
            "SkiaSharp factories and some native AppKit or Metal bindings return null with no nullable annotation. " +
            "Test the result before the dereference, subscript or argument that refuses it.");

    public static readonly DiagnosticDescriptor IntermediateValue = Create(
        "TNET0209", ControlFlowCategory,
        "Value built whole for a part, read the part directly",
        "`{0}` builds more than its readers use, {1}",
        "A decomposition, buffer, graph, window, quantity, or encoded image whose every reader takes one part costs work the library's direct member avoids. " +
            "Readers are followed through locals and query clauses, and a value read whole is kept.",
        [Fixable]);

    public static readonly DiagnosticDescriptor Sentinel = Create(
        "TNET0210", ControlFlowCategory,
        SentinelTitle,
        SentinelMessage,
        "An empty fallback or an optional default decoded as absence conflates a missing value with data. Use an option type, a nullable or a separate case.");

    public static readonly DiagnosticDescriptor SentinelRecord = Create(
        "TNET0211", ControlFlowCategory,
        SentinelTitle,
        SentinelMessage,
        "A value stored for a missing one and tested for later makes every reader repeat the test. Members no code tests against that value are left alone.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor QueryBind = Create(
        "TNET0212", ControlFlowCategory,
        "Query binds a value only to return it, call `Bind` or `SelectMany`",
        "`{0}` binds `{1}` only to return it, write `{2}.{3}({4} => {5})`",
        "A two-source query that selects its second variable unchanged can use a single Bind or SelectMany " +
            "when the replacement preserves the bound result and the caller does not capture the query.",
        [Fixable]);

    public static readonly DiagnosticDescriptor CachedCompilation = Create(
        "TNET0213", ControlFlowCategory,
        "Generator pipeline value holds compilation objects, extract the strings and numbers it reads",
        "`{0}` holds `{1}` between pipeline steps, so each edit reruns every later step and keeps the old compilation in memory, return plain values from this step",
        "Symbols, syntax, semantic models, and locations belong to one compilation and never equal those of the next one. " +
            "A step returning names, texts, and equatable records lets the driver reuse its cached output.");

    public static readonly DiagnosticDescriptor BannedSymbol = Create(
        "TNET0214", ControlFlowCategory,
        "Banned symbol used, use its replacement",
        "`{0}` is banned: {1}",
        "The symbol is listed in BannedSymbols.txt or BannedSymbols.Library.txt with the reason and replacement.");
}
