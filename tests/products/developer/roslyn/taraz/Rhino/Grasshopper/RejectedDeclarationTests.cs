using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino.Grasshopper;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper;

public sealed class RejectedDeclarationTests : CodeFixVerifier<RejectedDeclarationRule, RhinoCodeFix, CSharpCodeFixTest<RejectedDeclarationRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task TheDelegateClosesTheDeclaringTypeButCannotMakeAGenericMethodRegistrable()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Types.Conversion;

        public sealed class Conversions<T> : ConversionRepository {
            [Merit(Merit.Direct)]
            public static void Text(T input, out string result) => result = "";

            [Merit(Merit.Direct)]
            public static void {|TRZ2309:DiscoveryOnly|}(T input, out double result) => result = 0;

            [Merit(Merit.Direct)]
            public static void {|TRZ2309:Generic|}<TValue>(TValue input, out string result) => result = "";

            [Merit(Merit.Zilch)]
            public static void {|TRZ2309:Missing|}(T input, out string result) => result = "";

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
            internal static bool Open() => ConversionServer.TryAddConversion({|TRZ2309:typeof(Conversions<>).GetMethod(nameof(Conversions<int>.Text))|}!);
            internal static bool Identity() {
                ConversionDelegate<string, string> same = Conversions<string>.Text;
                return ConversionServer.TryAddConversion({|TRZ2309:same.Method|});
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
                {|TRZ2309:Settings.SandBoxChanged|} = second;
                Settings.SandBoxChanged -= second;
            }
        }
        """);

    public static TheoryData<string> RefusedConversions
        => [
            "int {|TRZ2309:Count|}(string text) => text.Length",
            "void {|TRZ2309:Count|}<T>(T text, out int count) => count = 0",
            "void {|TRZ2309:Count|}(string text, ref int count) => count = text.Length",
            "void {|TRZ2309:Count|}(string text, out string copy) => copy = text",
        ];

    [Theory]
    [MemberData(nameof(RefusedConversions))]
    public Task AConversionMustBindOneInputAndOneDifferentConcreteOutput(string declaration)
        => VerifyAnalyzerAsync($$"""
        using Grasshopper2.Types.Conversion;

        public static class Conversions {
            [Merit(Merit.Fair)]
            public static {{declaration}};

            [Merit(Merit.Fair)]
            public static void Length(string text, out int count) => count = text.Length;
        }
        """);

    [Fact]
    public Task ZeroMeritPreventsRegistrationEvenWhenTheSignatureFits()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Types.Conversion;

        public static class Conversions {
            [Merit(Merit.Zilch)]
            public static void {|TRZ2309:Count|}(string text, out int count) => count = text.Length;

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
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), {|TRZ2309:"{0} to {2}"|});
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), {|TRZ2309:"{1"|});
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
                _ = new Settings.Setting<int>({|TRZ2309:" "|}, file, 1);
                _ = new Settings.Setting<int>("Rows", {|TRZ2309:null|}, 1);
                _ = {|TRZ2309:new Settings.Setting<decimal>("Amount", file, 1m)|};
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
                inputs.Add({|TRZ2309:second|});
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
                => ConversionServer.TryAddConversion(method) || ConversionServer.TryAddConversion({|TRZ2309:null|});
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
                {|TRZ2309:ConversionServer.TryAddConversion(method)|};
                _ = {|TRZ2309:TypeAssistantServer.Register(assistant)|};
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
                {|TRZ2309:inputs.AddEnum("Signal", "S", "Signal state", Signal.Ready)|};
                {|TRZ2309:existing.SetEnum(Signal.Ready)|};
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
                => BakeContext.FindBakedObjects(document, {|TRZ2309:BakeDataState.None | BakeDataState.Valid|}).Count();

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
                => {|TRZ2309:metadata.Add(key, 31).Get(key, out value)|};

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
            internal static int Regular(SolutionServer server) => {|TRZ2309:server.StartWait().InvalidParameters|};

            internal static bool Headless(SolutionServer server, IParameter parameter) {
                Solution solution = server.StartWait(null, SolutionMode.Headless);
                return {|TRZ2309:solution.IsParameterHashValid(parameter)|};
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
                    return {|TRZ2309:loader.Open(path)|};
                }
                return new DocumentIO(document).Open(path);
            }

            internal static bool LoadQuietly(Document document, string path)
                => RhinoApp.IsRunningHeadless && new DocumentIO(document, resolvePlugins: false).Open(path);
        }
        """);
}
