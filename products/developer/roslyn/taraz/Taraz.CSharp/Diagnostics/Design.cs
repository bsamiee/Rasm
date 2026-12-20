using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string DesignCategory = "Design";

    private const string FoldMessage = "Fold `{0}` into its one reader `{1}` and rebuild `{1}` around it";

    public static readonly DiagnosticDescriptor SingleReader = Create(
        "TNET0101", DesignCategory,
        "Private member with one reader, fold it into the reader",
        FoldMessage,
        "Fold a private implementation into its only reader when binding, evaluation order and nesting permit it. A constant can carry meaning through its name.",
        [Fixable]);

    public static readonly DiagnosticDescriptor FoldedMember = Create(
        "TNET0102", DesignCategory,
        "Member with one reader in its assembly, fold it into the reader",
        FoldMessage,
        "A nonprivate member with one reader and no external contract can fold into that reader under the private folding rules. A method group folds as a lambda.",
        [WellKnownDiagnosticTags.CompilationEnd, Fixable]);

    public static readonly DiagnosticDescriptor ShadowedName = Create(
        "TNET0103", DesignCategory,
        "Project declaration hides a package name, rename the declaration",
        "`{0}` is written qualified because project declaration `{1}` hides it, rename `{1}`",
        "A declaration in the current lookup scope can hide a package member and force qualification. Identify the declaration from the bound reference and active imports. " +
            "A name an external base or interface fixes cannot change.");

    public static readonly DiagnosticDescriptor ForwardingProperty = Create(
        "TNET0104", DesignCategory,
        "Forwarding property, read member at its uses",
        "`{0}` forwards `{1}`, read `{1}` at each use",
        "A getter that exposes another accessible member can give way to direct reads when no contract or external use requires the property.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor ForwardingMethod = Create(
        "TNET0105", DesignCategory,
        "Forwarding method, call the target directly",
        "`{0}` forwards its arguments unchanged to `{1}`, call `{1}` directly",
        "When every call can bind directly to the same implementation, a nonpublic static relay adds an unnecessary call. " +
            "Recursive chains and pinned declarations keep their entry points.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor DuplicateBody = Create(
        "TNET0106", DesignCategory,
        "Repeated method implementation",
        "`{0}` repeats the implementation of `{1}`, share one implementation",
        "Methods in one type can share an implementation when their signatures and bound operations agree after matching parameters and locals by position.");

    public static readonly DiagnosticDescriptor AliasDeclaration = Create(
        "TNET0107", DesignCategory,
        "Alias declaration, use the declared name or type shape",
        "`{0}` renames a type, write its declared name or type shape at each use",
        "Use an alias to distinguish two referenced types with the same name when both occur in its scope, each through an alias of its own included. " +
            "Global aliases can cover uses across files.");

    public static readonly DiagnosticDescriptor FuncEquivalentDelegate = Create(
        "TNET0108", DesignCategory,
        "Delegate restates a `Func` or `Action`, use the generic delegate",
        "Delegate `{0}` restates a `Func` or `Action` signature, use the matching `Func` or `Action`",
        "Use the runtime delegate when it can express the entire signature. " +
            "Attributes, event contracts, constraints, optional parameters and unsupported type arguments require a declaration. " +
            "So do native signatures and function pointers, which marshal no generic delegate.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor SameNameEnumMapping = Create(
        "TNET0109", DesignCategory,
        "Enum converted to another enum by member name, keep one enum",
        "`{0}` converts to `{1}` by member name, {2}",
        "A switch, parse or selection that maps names unchanged between known enum types duplicates their vocabulary. " +
            "A numeric format, an unknown destination, or a fallback value has different semantics.");

    public static readonly DiagnosticDescriptor NamedValue = Create(
        "TNET0110", DesignCategory,
        "Single switch arm can be inlined",
        "`{0} switch` has one arm and it always matches, so it decides nothing, {1}",
        "Inline a value that the only arm reads first and once. A discarded subject can disappear only when evaluating it has no observable effect.",
        [Fixable]);

    public static readonly DiagnosticDescriptor TrySibling = Create(
        "TNET0111", DesignCategory,
        "Throwing member with a `Try` sibling, call the `Try` form",
        "`{0}` throws where `{1}` does not, call `{1}`",
        "Use the matching Try member for incoming data, names read from a folder, and keys another thread can add before an atom transition runs. " +
        "A test of the same stable key and receiver already establishes membership.");

    public static readonly DiagnosticDescriptor TrySiblingAcross = Create(
        "TNET0112", DesignCategory,
        "Throwing wrapper declared in another file with a `Try` sibling, call the `Try` form",
        "`{0}` calls a wrapper that throws where `{1}` returns the failure as data, call `{1}`",
        "A forwarding member in another file can expose a matching Try operation. Use it when the wrapper returns the output on success and throws on failure.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor DeclaredSignature = Create(
        "TNET0113", DesignCategory,
        "Delegate call prepared from its target method's parameters, read them from the delegate type",
        "`{0}` reads the parameters of the method `{1}` targets, and a call takes those of its delegate type, read them from `Invoke` of that type",
        "A delegate closed over its first argument takes one parameter fewer than its target method, and a contravariant target declares wider parameter types.");

    public static readonly DiagnosticDescriptor UnassignedMemberRead = Create(
        "TNET0114", DesignCategory,
        "Constructor uses its own member before assigning what that member reads",
        "`{0}` reads `{1}`, which this constructor has not assigned yet, assign `{1}` first",
        "A property or method of the object under construction sees null in each reference member the constructor has not reached. " +
            "Nullable analysis checks the constructor alone and skips the body of the member it uses.");

    public static readonly DiagnosticDescriptor RecursiveToString = Create(
        "TNET0115", DesignCategory,
        "Generated `ToString` follows a recursive record property",
        "`{0}` returns `{1}`, whose generated `ToString` reaches `{0}` again and overflows the stack",
        "A generated `ToString` prints every public property, computed ones included. " +
            "A computed property returning a record that prints the same property overflows the stack when the record is printed.");
}
