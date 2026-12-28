using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Grasshopper.Registration;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Registration;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnstoredObjectTests : CodeFixVerifier<RegistrationRule, RhinoCodeFix, CSharpCodeFixTest<RegistrationRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RegistrationRequiresAConstructedTypeAndRoundTripsStillRequireTheReaderAndWriter()
        => VerifyAnalyzerAsync("""
        using System;
        using Grasshopper2.Components;
        using Grasshopper2.UI;
        using GrasshopperIO;

        public abstract class Position : Component {
            protected Position(Nomen name) : base(name) { }
            protected Position(IReader reader) : base(reader) { }
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }
            protected override void Process(IDataAccess access) { }
        }

        public sealed class Offset<T> : Position {
            public Offset(IReader reader) : base(reader) { }
            public override void Store(IWriter writer) => base.Store(writer);
        }

        public sealed class {|TRH0606:DiscoveryOnly|}<T> : Position {
            public DiscoveryOnly(IReader reader) : base(reader) { }
        }

        public sealed class Forwarded<T> : Position {
            public Forwarded(IReader reader) : base(reader) { }
        }

        public sealed class Constructed<T> : Position {
            public Constructed(IReader reader) : base(reader) { }
        }

        internal sealed class {|TRH0606:Unread|}<T> : Position {
            public Unread(IReader reader) : base(Nomen.Empty) { }
        }

        internal sealed class {|TRH0606:Unwritten|}<T> : Position {
            public Unwritten(IReader reader) : base(reader) { }
            public override void Store(IWriter writer) { }
        }

        internal static class Catalog {
            internal static bool Register<T>(Guid id) => IO.RegisterRestorableType(typeof(Offset<T>), id);
            private static Type Host<T>() => typeof(Forwarded<T>);

            internal static void Load(Guid id) {
                Console.WriteLine(typeof(DiscoveryOnly<int>));
                IO.RegisterRestorableType(Host<int>(), id);
                IO.RegisterRestorableType(typeof(Constructed<>).MakeGenericType(typeof(int)), id);
                IO.RegisterRestorableType(typeof(Offset<int>), id);
                IO.RegisterRestorableType(typeof(Unread<int>), id);
                IO.RegisterRestorableType(typeof(Unwritten<int>), id);
                IO.RegisterRestorableType({|TRH0606:typeof(Offset<>)|}, id);
                Type open = typeof(Offset<>);
                IO.RegisterRestorableType({|TRH0606:open|});
                IO.RegisterRestorableType({|TRH0606:typeof(Offset<int>).GetGenericTypeDefinition()|}, id);
            }
        }
        """);

    public static TheoryData<string, string> BrokenRoundTrips
        => new() {
            { "", "base.Store(writer);" },
            { "internal Offset(IReader reader) : base(Nomen.Empty) { }", "base.Store(writer);" },
            { "internal Offset(IReader reader) : base(reader) { }", "base.Store(Other);" },
            { "internal Offset(IReader reader) : base(reader) { }", "if (Save) base.Store(writer);" },
        };

    [Theory]
    [MemberData(nameof(BrokenRoundTrips))]
    public Task EveryCopyMustReadAndWriteTheBaseStateOnEveryPath(string constructor, string store)
        => VerifyAnalyzerAsync($$"""
        using Grasshopper2.Components;
        using Grasshopper2.UI;
        using GrasshopperIO;

        internal abstract class Position : Component {
            protected Position(Nomen name) : base(name) { }
            protected Position(IReader reader) : base(reader) { }
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }
            protected override void Process(IDataAccess access) { }
        }

        internal sealed class {|#0:Offset|} : Position {
            internal Offset() : base(Nomen.Empty) { }
            {{constructor}}
            internal bool Save { get; set; }
            internal IWriter Other { get; set; } = null!;
            public override void Store(IWriter writer) { {{store}} }
        }

        internal sealed class Translation : Position {
            internal Translation() : base(Nomen.Empty) { }
            internal Translation(IReader reader) : this(reader, 0) { }
            private Translation(IReader reader, int index) : base(Prepare(reader, index)) { }
            private static IReader Prepare(IReader reader, int index) => reader;
            public override void Store(IWriter writer) {
                IWriter destination = writer;
                base.Store(destination);
            }
        }
        """,
        Diagnostic("TRH0606").WithLocation(0).WithArguments("Offset"));
}
