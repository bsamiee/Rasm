using Taraz.CSharp.ControlFlow;
using Xunit;

namespace Taraz.Tests.CSharp.ClosedDispatch;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TypeParameterTestTests : CSharpRuleTest<TypeParameterTestRule> {
    [Fact]
    public Task OnlyConcreteDispatchThroughAnOwnedConstraintIsReported()
        => VerifyAnalyzerAsync(
            """
        internal abstract record Stage;

        internal sealed record Dither(int Levels) : Stage;

        internal static class Tests {
            internal static bool Is<TState>(TState state) where TState : Stage => {|TNET0203:state is Dither|};

            internal static int Matched<TState>(TState state) where TState : Stage => state switch { {|TNET0203:Dither dither|} => dither.Levels, _ => 0 };

            internal static Dither? Cast<TState>(TState state) where TState : Stage => {|TNET0203:state as Dither|};

            internal static bool Declared(Stage stage) => stage is Dither;

            internal static bool Abstract<TState>(TState state) => state is Stage;

            internal static bool Referenced<TState>(TState state) => state is string;
        }
        """);

    [Fact]
    public Task ATypeComparisonMustStillReferToTheOriginalTypeParameter()
        => VerifyAnalyzerAsync(
            """
        using System;

        internal abstract record Stage;

        internal sealed record Dither(int Levels) : Stage;

        internal static class Kinds {
            internal static bool Direct<TState>() where TState : Stage => {|TNET0203:typeof(Dither) != typeof(TState)|};

            internal static bool Aliased<TState>() where TState : Stage {
                Type kind = typeof(TState);
                return {|TNET0203:kind == typeof(Dither)|};
            }

            internal static bool Reassigned<TState>() where TState : Stage {
                Type kind = typeof(TState);
                kind = typeof(Stage);
                return kind == typeof(Dither);
            }

            internal static bool Runtime(Type state) => state == typeof(Dither);

            internal static bool Dispatched<TState>(TState state) where TState : Stage => {|TNET0203:state.GetType() == typeof(Dither)|};
        }
        """);

    [Fact]
    public Task OnlyAnExternalOverrideCanRequireTheConcreteTypeTest()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Text.Json;
        using System.Text.Json.Serialization;

        internal abstract record Stage;

        internal sealed record Dither(int Levels) : Stage;

        internal sealed class StageConverter<TState> : JsonConverter<TState> where TState : Stage {
            public override bool CanConvert(Type typeToConvert) => typeof(TState) == typeof(Dither);

            public override TState? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => null;

            public override void Write(Utf8JsonWriter writer, TState value, JsonSerializerOptions options) {
                if (value is Dither dither) writer.WriteNumberValue(dither.Levels);
            }
        }

        internal abstract class Accepting<TState> where TState : Stage {
            internal abstract bool Accepts();
        }

        internal sealed class Owned<TState> : Accepting<TState> where TState : Stage {
            internal override bool Accepts() => {|TNET0203:typeof(TState) == typeof(Dither)|};
        }
        """);
}
