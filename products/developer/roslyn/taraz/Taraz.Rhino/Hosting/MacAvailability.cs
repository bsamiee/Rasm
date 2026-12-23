using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Documents.Lifetimes;

namespace Taraz.Rhino.Hosting;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MacGuardRule() : CompilationStartAnalyzer(Descriptors.MacGuard) {
    private static readonly char[] s_versionChars = ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', '.'];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        ImmutableArray<ISymbol> plugInTypes = host.Members("T:Rhino.PlugIns.PlugIn", "T:Grasshopper2.Framework.Plugin");
        if (sdk.Document is null && plugInTypes.IsEmpty) return [];

        INamedTypeSymbol? supportedPlatform = host.Type("T:System.Runtime.Versioning.SupportedOSPlatformAttribute");
        INamedTypeSymbol? unsupportedPlatform = host.Type("T:System.Runtime.Versioning.UnsupportedOSPlatformAttribute");
        ImmutableArray<ISymbol> floatingViews = host.Members("P:Rhino.Display.RhinoView.Floating");
        ImmutableArray<ISymbol> documentOpens = host.Members("M:Rhino.RhinoDoc.Open(System.String,System.Boolean@)", "M:Rhino.RhinoDoc.OpenInteractive(System.String,System.Boolean@)");
        ImmutableArray<ISymbol> commandLines = host.Members("O:System.Environment.GetCommandLineArgs");
        const string Guard = "guard it with `!OperatingSystem.IsMacOS()`";
        ImmutableArray<ISymbol> headlessTests = host.Members("P:Rhino.RhinoApp.IsRunningHeadless");
        bool isLibrary = host.Compilation.Options.OutputKind is OutputKind.DynamicallyLinkedLibrary;
        bool isPlugIn = !plugInTypes.IsEmpty
            && CallGraph.Types(host.Compilation.Assembly.GlobalNamespace).Any(type => BaseTypesAndSelf(type).Any(ancestor => IsOneOf(ancestor, plugInTypes)));
        ImmutableDictionary<ISymbol, (string Fact, string Remedy)> limits = new[] {
            (Members: host.Members("O:Rhino.DocObjects.Tables.NamedViewTable.RestoreWithAspectRatio"),
                Fact: "asserts and aborts Rhino when a docked target's aspect differs from its named view's", Remedy: Guard),
            (Members: floatingViews, Fact: "destroys a floated view in place of docking it", Remedy: Guard),
            (Members: host.Members("P:Rhino.Display.RhinoView.Size"), Fact: "resizes nothing", Remedy: Guard),
            (Members: isLibrary ? sdk.ActiveDocument : [], Fact: "sets a target only a headless Rhino reads",
                Remedy: "pass the document itself or guard it with `RhinoApp.IsRunningHeadless`"),
            (Members: isPlugIn ? commandLines : [], Fact: "returns only Rhino's .NET startup assembly",
                Remedy: host.Type("T:Foundation.NSProcessInfo") is null ? "read an environment variable or a plug-in setting" : "read `NSProcessInfo.ProcessInfo.Arguments`"),
            (Members: documentOpens, Fact: "can return null before the document window opens", Remedy: "wait for document readiness before treating null as a failure"),
        }.SelectMany(static row => row.Members.Select(member => (Member: OriginalDeclaration(member), row.Fact, row.Remedy)))
            .ToImmutableDictionary(static row => row.Member, static row => (row.Fact, row.Remedy), SymbolEqualityComparer.Default);
        if (limits.IsEmpty) return [];

        ImmutableArray<ISymbol> otherTests = [
            .. host.Type(typeof(OperatingSystem))?.GetMembers()
                .Where(static member => member is IMethodSymbol { IsStatic: true, ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: var versions }
                    && versions.All(static version => version.Type.SpecialType is SpecialType.System_Int32))
                .Except(host.Members("M:System.OperatingSystem.IsMacOS", "O:System.OperatingSystem.IsMacOSVersionAtLeast"), SymbolEqualityComparer.Default) ?? [],
            .. host.Members(
                "P:Rhino.Runtime.HostUtils.RunningOnWindows", "P:Rhino.Runtime.HostUtils.RunningOnLinux", "P:Rhino.Runtime.HostUtils.RunningOniOS",
                "P:Eto.Platform.IsWpf", "P:Eto.Platform.IsWinForms", "P:Eto.OperatingSystemPlatform.IsWindows", "P:Eto.OperatingSystemPlatform.IsLinux"),
        ];
        ImmutableArray<ISymbol> platformTests = host.Members("M:System.Runtime.InteropServices.RuntimeInformation.IsOSPlatform(System.Runtime.InteropServices.OSPlatform)");
        ImmutableArray<ISymbol> macPlatforms = host.Members("P:System.Runtime.InteropServices.OSPlatform.OSX");
        ImmutableArray<ISymbol> otherPlatforms = host.Members(
            "P:System.Runtime.InteropServices.OSPlatform.Windows", "P:System.Runtime.InteropServices.OSPlatform.Linux", "P:System.Runtime.InteropServices.OSPlatform.FreeBSD");
        ImmutableArray<ISymbol> nameTests = host.Members("M:System.OperatingSystem.IsOSPlatform(System.String)");
        ImmutableArray<ISymbol> versionTests = host.Members("O:System.OperatingSystem.IsOSPlatformVersionAtLeast");
        EffectSdk effects = host.Table(static start => new EffectSdk(start));
        ImmutableArray<ISymbol> branchWhen = host.Members("O:LanguageExt.Prelude.when");
        ImmutableArray<ISymbol> branchUnless = host.Members("O:LanguageExt.Prelude.unless");
        ImmutableArray<ISymbol> branchIf = host.Members("O:LanguageExt.Prelude.iff");
        bool hasSelectors = !branchWhen.IsEmpty || !branchUnless.IsEmpty || !branchIf.IsEmpty;
        INamedTypeSymbol? supportedGuard = host.Type("T:System.Runtime.Versioning.SupportedOSPlatformGuardAttribute");
        INamedTypeSymbol? unsupportedGuard = host.Type("T:System.Runtime.Versioning.UnsupportedOSPlatformGuardAttribute");

        static (bool IsMac, bool IsEveryMac) Platform(string platform)
            => platform.TrimEnd(s_versionChars) switch {
                var name when string.Equals(name, "macos", StringComparison.OrdinalIgnoreCase) || string.Equals(name, "osx", StringComparison.OrdinalIgnoreCase)
                    => (true, name.Length == platform.Length),
                _ => default,
            };

        static ImmutableArray<(bool IsMac, bool IsEveryMac)> Platforms(ISymbol member, INamedTypeSymbol? attribute)
            => [
                .. from data in member.GetAttributes()
                   where IsSame(data.AttributeClass, attribute)
                   select Platform(data.ConstructorArguments is [{ Value: string platform }] ? platform : ""),
            ];

        static bool IsMacExcluded(ISymbol member, INamedTypeSymbol? supported, INamedTypeSymbol? unsupported)
            => Platforms(member, unsupported).Any(static platform => platform.IsEveryMac)
            || (Platforms(member, supported) is { IsEmpty: false } platforms && platforms.All(static platform => !platform.IsMac));

        bool ExcludesMac(IOperation condition, bool outcome)
            => SkipConversions(condition) switch {
                IInvocationOperation { Arguments: [var argument] } call when IsOneOf(call.TargetMethod, platformTests)
                    => IsOneOf(TargetSymbol(SkipConversions(argument.Value)), outcome ? otherPlatforms : macPlatforms),
                IInvocationOperation call when (IsOneOf(call.TargetMethod, nameTests) || IsOneOf(call.TargetMethod, versionTests))
                    && Argument(call, 0)?.ConstantValue is { HasValue: true, Value: string name }
                    => outcome ? !Platform(name).IsMac : Platform(name).IsEveryMac && IsOneOf(call.TargetMethod, nameTests),
                var test when TargetSymbol(test) is { } member => IsOneOf(member, outcome ? otherTests : sdk.MacTests)
                    || (outcome ? IsMacExcluded(member, supportedGuard, unsupportedGuard) : Platforms(member, supportedGuard).Any(static platform => platform.IsEveryMac)),
                _ => false,
            };

        bool ProvesSafe(ISymbol member, IOperation condition, bool outcome)
            => ExcludesMac(condition, outcome) || (outcome && IsOneOf(member, sdk.ActiveDocument) && IsOneOf(TargetSymbol(SkipConversions(condition)), headlessTests));

        bool IsSelectedByTest(ISymbol member, IOperation site, DataFlow flow)
            => hasSelectors && Iterate(site.Parent, static child => child.Parent).OfType<IArgumentOperation>().Any(passed => passed.Parent is IInvocationOperation call
                && ((call.TargetMethod, passed.Parameter?.Ordinal) switch {
                    (var target, 1) when IsOneOf(target, branchWhen) || IsOneOf(target, branchIf) => (bool?)true,
                    (var target, 1) when IsOneOf(target, branchUnless) => false,
                    (var target, 2) when IsOneOf(target, branchIf) => false,
                    _ => null,
                }) is { } expected && Argument(call, 0) is { } condition
                && flow.ReachingDefinitions(condition, effects.Unwrap) is { IsEmpty: false } flags
                && flags.All(flag => flow.Proves(flag, expected, (test, outcome) => ProvesSafe(member, test, outcome))));

        static bool Throws(IOperation? branch)
            => branch switch {
                null => false,
                IBlockOperation { Operations: [.., var last] } => Throws(last),
                IExpressionStatementOperation statement => Throws(statement.Operation),
                _ => SkipConversions(branch) is IThrowOperation,
            };

        static bool ThrowsWhenNull(IConditionalOperation choice, bool nullIsTrue)
            => nullIsTrue ? Throws(choice.WhenTrue)
                : Throws(choice.WhenFalse) || (choice.WhenFalse is null && AlwaysExits(choice.WhenTrue)
                    && choice.Parent is IBlockOperation { Operations: var statements }
                    && statements.IndexOf(choice) is >= 0 and var index && index + 1 < statements.Length && Throws(statements[index + 1]));

        bool FailsOnNull(IOperation read)
            => (ExplicitParent(read) is IArgumentOperation argument ? argument.Parent : ExplicitParent(read)) switch {
                ICoalesceOperation { Value: var document, WhenNull: var fallback } => SkipConversions(document) == read && Throws(fallback),
                IIsPatternOperation { Parent: IConditionalOperation choice, Pattern: var pattern } test when choice.Condition == test
                    && RhinoCommonSymbols.NullPatternPolarity(pattern) is { } nullIsTrue => ThrowsWhenNull(choice, nullIsTrue),
                { Parent: IConditionalOperation choice } test when choice.Condition == test
                    && DataFlow.Compared(test, sdk.Equalities) is (var left, var right, var equal) && IsNullConstant(left) != IsNullConstant(right)
                    => ThrowsWhenNull(choice, equal),
                _ => false,
            };

        bool IsUnreadyDocument(IOperation open, DataFlow flow)
            => open is IInvocationOperation && flow.Copies(open).Any(read => ContainingBody(read) == ContainingBody(open) && FailsOnNull(read)
                && flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == open.Syntax && !flow.Guarded(read, ExcludesMac));

        bool IsBroken(ISymbol member, IOperation site, DataFlow flow)
            => (!IsOneOf(member, documentOpens) || IsUnreadyDocument(site, flow))
            && (!IsOneOf(member, floatingViews) || site is not ISimpleAssignmentOperation { Value: var assigned }
                || (flow.ReachingDefinitions(assigned) is { IsEmpty: false } values && values.All(static origin => origin.ConstantValue is { HasValue: true, Value: false })))
            && !IsSelectedByTest(member, site, flow) && !flow.Guarded(site, (condition, outcome) => ProvesSafe(member, condition, outcome));

        return [
            new AnalyzerAction.MemberReference([.. limits.Keys], (operation, analysis)
                => TargetSymbol(operation) is { } member && limits.TryGetValue(OriginalDeclaration(member), out (string Fact, string Remedy) limit)
                    && !ContainingSymbols(analysis.ContainingSymbol).Any(container => IsMacExcluded(container, supportedPlatform, unsupportedPlatform))
                    && (operation switch {
                        IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } => write.Target == operation ? write : null,
                        IPropertyReferenceOperation => null,
                        _ => operation,
                    }) is { } site && IsBroken(member, site, host.Flow(site, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.MacGuard, site.Syntax.GetLocation(), site.Syntax, limit.Fact, limit.Remedy)]
                    : []),
        ];
    }
}
