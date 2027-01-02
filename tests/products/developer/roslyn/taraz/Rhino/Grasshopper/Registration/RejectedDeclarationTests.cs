using Taraz.Rhino.Grasshopper.Registration;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Registration;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RejectedDeclarationTests : RhinoRuleTest<RegistrationRule> {
    [Fact]
    public Task TheDelegateClosesTheDeclaringTypeButCannotMakeAGenericMethodRegistrable()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Types.Conversion;

        public sealed class Conversions<T> : ConversionRepository {
            [Merit(Merit.Direct)]
            public static void Text(T input, out string result) => result = "";

            [Merit(Merit.Direct)]
            public static void {|TRH0609:DiscoveryOnly|}(T input, out double result) => result = 0;

            [Merit(Merit.Direct)]
            public static void {|TRH0609:Generic|}<TValue>(TValue input, out string result) => result = "";

            [Merit(Merit.Zilch)]
            public static void {|TRH0609:Missing|}(T input, out string result) => result = "";

            internal static bool Register() {
                _ = new ConversionDelegate<T, double>(DiscoveryOnly);
                ConversionDelegate<T, string> text = Text;
                return ConversionServer.TryAddConversion(text.Method)
                    && ConversionServer.TryAddConversion(new ConversionDelegate<T, string>(Generic<T>).Method)
                    && ConversionServer.TryAddConversion(new ConversionDelegate<T, string>(Missing).Method);
            }
        }

        internal static class Catalog {
            internal static bool Load() => ConversionServer.TryAddConversion(new ConversionDelegate<int, string>(Conversions<int>.Text).Method);
            internal static bool Open() => ConversionServer.TryAddConversion({|TRH0609:typeof(Conversions<>).GetMethod(nameof(Conversions<int>.Text))|}!);
            internal static bool Identity() {
                ConversionDelegate<string, string> same = Conversions<string>.Text;
                return ConversionServer.TryAddConversion({|TRH0609:same.Method|});
            }
        }
        """);

    [Fact]
    public Task ReplacingTheSandboxDelegateDropsPreviouslyRegisteredListeners()
        => VerifyAnalyzerAsync("""
        using System;
        using Grasshopper2;

        internal static class Listeners {
            internal static void Attach(EventHandler first, EventHandler second) {
                Settings.SandBoxChanged += first;
                {|TRH0609:Settings.SandBoxChanged|} = second;
                Settings.SandBoxChanged -= second;
            }
        }
        """);

    [Fact]
    public Task AConversionMustBindOneInputAndOneDifferentConcreteOutputWithNonZeroMerit()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Types.Conversion;

        public static class Conversions {
            [Merit(Merit.Fair)]
            public static int {|TRH0609:Count|}(string text) => text.Length;

            [Merit(Merit.Fair)]
            public static void {|TRH0609:Generic|}<T>(T text, out int count) => count = 0;

            [Merit(Merit.Fair)]
            public static void {|TRH0609:ByRef|}(string text, ref int count) => count = text.Length;

            [Merit(Merit.Fair)]
            public static void {|TRH0609:Identity|}(string text, out string copy) => copy = text;

            [Merit(Merit.Zilch)]
            public static void {|TRH0609:Unrated|}(string text, out int count) => count = text.Length;

            [Merit(Merit.Fair)]
            public static void Length(string text, out int count) => count = text.Length;
        }
        """);

    [Fact]
    public Task ConversionErrorsHaveTwoFormatArgumentsAndCanEscapeBraces()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Types.Conversion;

        internal static class Messages {
            internal static void Format(string supplied) {
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), {|TRH0609:"{0} to {2}"|});
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), {|TRH0609:"{1"|});
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), "{{2}} {0} to {1}");
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), supplied);
            }
        }
        """);

    [Fact]
    public Task SettingsNeedANamedFileEntryOfAReadableType()
        => VerifyAnalyzerAsync("""
        using Grasshopper2;

        internal static class Preferences {
            internal static void Register(SettingsFile file) {
                _ = new Settings.Setting<int>({|TRH0609:" "|}, file, 1);
                _ = new Settings.Setting<int>("Rows", {|TRH0609:null|}, 1);
                _ = {|TRH0609:new Settings.Setting<decimal>("Amount", file, 1m)|};
                _ = new Settings.Setting<double>("Amount", file, 1d);
            }
        }
        """);

    [Fact]
    public Task TheSameInputCannotBeRegisteredTwiceUnderDifferentPositions()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Parameters;

        internal static class Inputs {
            internal static void Declare(InputAdder inputs, IParameter first, IParameter second) {
                inputs.Add(first);
                inputs.Add(second);
                inputs.Add({|TRH0609:second|});
            }
        }
        """);

    [Fact]
    public Task AConversionRegistrationNeedsAnActualMethod()
        => VerifyAnalyzerAsync("""
        using System.Reflection;
        using Grasshopper2.Types.Conversion;

        internal static class Conversions {
            internal static bool Register(MethodInfo method)
                => ConversionServer.TryAddConversion(method) || ConversionServer.TryAddConversion({|TRH0609:null|});
        }
        """);

    [Fact]
    public Task RegistrationRefusalMustReachTheCaller()
        => VerifyAnalyzerAsync("""
        using System.Reflection;
        using Grasshopper2.Types.Assistant;
        using Grasshopper2.Types.Conversion;

        internal static class Registration {
            internal static void Load(MethodInfo method, ITypeAssistant assistant) {
                {|TRH0609:ConversionServer.TryAddConversion(method)|};
                _ = {|TRH0609:TypeAssistantServer.Register(assistant)|};
            }

            internal static bool TryLoad(MethodInfo method, ITypeAssistant assistant)
                => ConversionServer.TryAddConversion(method) && TypeAssistantServer.Register(assistant);
        }
        """);

    [Fact]
    public Task IntegerPresetHelpersRequireAnInt32BackedEnum()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Parameters.Standard;

        internal enum Signal : byte { Idle, Ready }
        internal enum Mode { Idle, Ready }

        internal static class Inputs {
            internal static void Add(InputAdder inputs, IntegerParameter existing) {
                {|TRH0609:inputs.AddEnum("Signal", "S", "Signal state", Signal.Ready)|};
                {|TRH0609:existing.SetEnum(Signal.Ready)|};
                inputs.AddEnum("Mode", "M", "Run mode", Mode.Ready);
                existing.SetEnum(Mode.Ready);
            }
        }
        """);

    [Fact]
    public Task AZeroBakeFlagCannotIncludeUnbakedObjectsWithAnotherState()
        => VerifyAnalyzerAsync("""
        using System.Linq;
        using Grasshopper2.Bake;
        using Rhino;

        internal static class Bakes {
            internal static int Count(RhinoDoc document)
                => BakeContext.FindBakedObjects(document, {|TRH0609:BakeDataState.None | BakeDataState.Valid|}).Count();

            internal static int Unbaked(RhinoDoc document)
                => BakeContext.FindBakedObjects(document, BakeDataState.None).Count();

            internal static int Baked(RhinoDoc document)
                => BakeContext.FindBakedObjects(document, BakeDataState.Valid | BakeDataState.Expired).Count();
        }
        """);

    [Fact]
    public Task AnInt32EntryMustBeWidenedAfterRetrieval()
        => VerifyAnalyzerAsync("""
        using System.Numerics;
        using Grasshopper2.Data.Meta;

        internal static class Metadata {
            internal static bool Widen(MetaData metadata, MetaName key, out BigInteger value)
                => {|TRH0609:metadata.Add(key, 31).Get(key, out value)|};

            internal static bool ReadInt(MetaData metadata, MetaName key, out int value)
                => metadata.Add(key, 31).Get(key, out value);

            internal static bool ReadBigInteger(MetaData metadata, MetaName key, out BigInteger value)
                => metadata.Add(key, new BigInteger(31)).Get(key, out value);
        }
        """);

    [Fact]
    public Task HashReadsRequireAValidatingSolution()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Doc;
        using Grasshopper2.Parameters;

        internal static class Solutions {
            internal static int Regular(SolutionServer server) => {|TRH0609:server.StartWait().InvalidParameters|};

            internal static bool Headless(SolutionServer server, IParameter parameter) {
                Solution solution = server.StartWait(null, SolutionMode.Headless);
                return {|TRH0609:solution.IsParameterHashValid(parameter)|};
            }

            internal static int Validating(SolutionServer server)
                => server.StartWait(null, SolutionMode.ValidatingSafe).InvalidParameters;
        }
        """);

    [Fact]
    public Task AHeadlessFileOpenCannotPromptForMissingPlugIns()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Doc;
        using Rhino;

        internal static class Files {
            internal static bool Load(Document document, string path) {
                if (RhinoApp.IsRunningHeadless) {
                    var loader = new DocumentIO(document);
                    return {|TRH0609:loader.Open(path)|};
                }
                return new DocumentIO(document).Open(path);
            }

            internal static bool LoadQuietly(Document document, string path)
                => RhinoApp.IsRunningHeadless && new DocumentIO(document, resolvePlugins: false).Open(path);
        }
        """);

    [Fact]
    public Task HistoryCursorsChangeDuringReplay()
        => VerifySourceAsync("""
            using Grasshopper2.Undo;
            internal static class Changes {
                internal static void Apply(History history) {
                    history.Undo({|TRH0609:history.FirstRedo|});
                    var first = history.FirstUndo;
                    if (first is null) return;
                    history.Redo({|TRH0609:first|});
                    var saved = history.FirstUndo;
                    if (saved is null) return;
                    history.Undo();
                    history.Redo(saved);
                }
            }
            """);

    [Fact]
    public Task OnlyRemovalOnTheOriginalSideCanDetachAnIndexedParameter()
        => VerifySourceAsync("""
            using Grasshopper2.Components;
            using Grasshopper2.Parameters;

            internal static class Ports {
                internal static void Reattach(Component owner, IParameter item, Grasshopper2.Undo.ActionList undo) {
                    owner.Parameters.AddInput(item, 0, undo);
                    owner.Parameters.RemoveInput(0, undo);
                    owner.Parameters.AddInput(item, 0, undo);
                }
                internal static void Reattach(ComponentParameters owner, ComponentParameters other, IParameter item, Grasshopper2.Undo.ActionList undo) {
                    owner.AddInput(item, 0, undo);
                    owner.RemoveInput(0, undo);
                    owner.AddInput(item, 0, undo);
                    owner.RemoveOutput(0, undo);
                    other.RemoveInput(0, undo);
                    owner.AddInput({|TRH0609:item|}, 0, undo);
                }
            }
            """);
}
