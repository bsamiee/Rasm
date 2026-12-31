using Microsoft.CodeAnalysis;
using Taraz.CSharp;
using Taraz.CSharp.Reflection;
using Xunit;

namespace Taraz.Tests.CSharp.Reflection;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TypeNameTextTests : CSharpRuleTest<TypeNameTextRule> {
    [Fact]
    public Task ReportsTypeNameStoredAsDataButNotTextRenderedForAPerson()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Reflection;
        using LanguageExt;
        using LanguageExt.Common;

        internal sealed record Label(string? Text);

        internal sealed record Held {
            internal string Text { get; set; } = "";
        }

        internal readonly record struct DisplayText(string Text) {
            public static implicit operator DisplayText(string text) => new("display");
        }

        internal sealed record DisplayedLabel(DisplayText Text);

        internal sealed class Caption(string text) {
            internal string Text { get; } = text;

            public static implicit operator Caption(string text) => new(text);
        }

        internal sealed class Tag(string text) {
            internal string Text { get; } = text;
        }

        internal static class Labels {
            internal static Label Direct(Type type) => new({|#0:type.Name|});
            internal static Label Generic<T>() => new({|#1:nameof(T)|});
            internal static Label Named() => new(nameof(Labels));
            internal static System.Resources.ResourceManager Resources(Type type) => new(type.FullName!, type.Assembly);
            internal static Label Interpolated(Type type) => new($"name: {{|#2:type.FullName|}}");
            internal static Tag Tagged(Type type) => new({|#3:type.Name|});
            internal static Label Overridden(RenderedType type) => new({|#4:type.ToString()|});
            internal static Held Initialized(Type type) => new() { Text = {|#5:type.Name|} };
            internal static Held Assigned(Type type) {
                Held held = new();
                held.Text = {|#6:type.AssemblyQualifiedName|} ?? "unknown";
                return held;
            }

            internal static Label Hidden(DisplayType type) => new(type.ToString());
            internal static Label MethodName(MethodInfo method) => new(method.Name);
            internal static Label Counted(Type type) => new(type.Name.Length.ToString());
            internal static Exception Thrown(Type type) => new InvalidOperationException(type.Name);
            internal static Error Failure(Type type) => new Expected(type.Name, 0, default);
            internal static Either<Label, int> Lifted(Option<int> count, Type type) => count.ToEither(new Label(type.Name));
            internal static Caption Captioned(Type type) => new(type.Name);
            internal static DisplayedLabel Converted(Type type) => new(type.Name);
        }

        internal sealed class DisplayType(Type type) : TypeDelegator(type) {
            public new string ToString() => "display";
        }

        internal sealed class RenderedType(Type type) : TypeDelegator(type) {
            public override string ToString() => base.ToString();
        }
        """,
            Diagnostic("TNET0702").WithLocation(0).WithArguments("type.Name", "Label"),
            Diagnostic("TNET0702").WithLocation(1).WithArguments("nameof(T)", "Label"),
            Diagnostic("TNET0702").WithLocation(2).WithArguments("type.FullName", "Label"),
            Diagnostic("TNET0702").WithLocation(3).WithArguments("type.Name", "Tag"),
            Diagnostic("TNET0702").WithLocation(4).WithArguments("type.ToString()", "Label"),
            Diagnostic("TNET0702").WithLocation(5).WithArguments("type.Name", "Held"),
            Diagnostic("TNET0702").WithLocation(6).WithArguments("type.AssemblyQualifiedName", "Held"));

    [Fact]
    public Task ReportsTypeNameWhoseValueReachesStorageButNotOneOverwrittenFirst()
        => VerifyAnalyzerAsync(
            """
        using System;

        internal sealed record Label(string Text);

        internal static class Flows {
            internal static Label Kept(Type type) {
                string name = {|#0:type.Name|};
                return new(name.Length > 0 ? name : "display");
            }
            internal static Label Reassigned(Type type) {
                string name = type.Name;
                name = "display";
                return new(name);
            }
            internal static Label StoredBefore(Type type) {
                string name = {|#1:type.Name|};
                Label held = new(name);
                name = "display";
                return held;
            }
            internal static Label Disjoint(Type type, bool replaced) {
                string name = {|#2:type.Name|};
                if (replaced) {
                    name = "display";
                    return new(name);
                }
                return new(name);
            }
            internal static Label Replaced(Type type, bool replaced) {
                string name = {|#6:type.Name|};
                if (replaced) name = "display";
                return new(name);
            }
            internal static Func<Label> Captured(Type type) {
                string name = {|#5:type.Name|};
                return () => new(name);
            }
            internal static Func<Label> CapturedThenReassigned(Type type) {
                string name = type.Name;
                Func<Label> made = () => new(name);
                name = "display";
                return made;
            }
            internal static void OverwrittenFinally<T>(bool stop) {
                string name = typeof(T).Name;
                string next = "display";
                try {
                    if (stop) return;
                    name = "display";
                }
                finally {
                    string alias = name;
                    next = alias;
                }
                _ = new Label(next);
            }
            internal static Label StoredFinally<T>() {
                string name = {|#3:typeof(T).Name|};
                string next;
                try { }
                finally {
                    string alias = name;
                    next = alias;
                }
                return new(next);
            }
            internal static Label SkippedFinally<T>(bool replaced) {
                string name = {|#7:typeof(T).Name|};
                string next;
                try { }
                finally {
                    string alias = name;
                    if (replaced) alias = "display";
                    next = alias;
                }
                return new(next);
            }
            internal static Label Relayed(Type type) => Pass("display", {|#4:type.Name|});
            internal static Label Ignored(Type type) => Pass(type.Name, "display");
            internal static Label Cyclic(Type type) => Cycle(type.Name);
            private static Label Build(string text) => new(text);
            private static Label Pass(string trace, string stored) => Build(stored);
            private static Label Cycle(string text) => Cycle(text);
        }
        """,
            Diagnostic("TNET0702").WithLocation(0).WithArguments("type.Name", "Label"),
            Diagnostic("TNET0702").WithLocation(1).WithArguments("type.Name", "Label"),
            Diagnostic("TNET0702").WithLocation(2).WithArguments("type.Name", "Label"),
            Diagnostic("TNET0702").WithLocation(3).WithArguments("typeof(T).Name", "Label"),
            Diagnostic("TNET0702").WithLocation(4).WithArguments("type.Name", "Label"),
            Diagnostic("TNET0702").WithLocation(5).WithArguments("type.Name", "Label"),
            Diagnostic("TNET0702").WithLocation(6).WithArguments("type.Name", "Label"),
            Diagnostic("TNET0702").WithLocation(7).WithArguments("typeof(T).Name", "Label"));

    [Fact]
    public Task ReportsATypeNameStoredInItsOwnProjectButNotInARecordOfAReferencedOne()
        => new CSharpCodeFixTest<TypeNameTextRule, CSharpCodeFix> {
            TestCode = """
        using Vendor;

        internal sealed record Label(string Text);

        internal static class Keys {
            internal static Key Setting<T>() => new(typeof(T).Name);
            internal static Label Shown<T>() => new({|TNET0702:typeof(T).Name|});
        }
        """,
            TestState = {
                AdditionalProjects = {
                    ["Dependency"] = {
                        DocumentationMode = DocumentationMode.Parse,
                        Sources = { """
        namespace Vendor;

        public sealed record Key(string Name);
        """ },
                    },
                },
                AdditionalProjectReferences = { "Dependency" },
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheOverloadChosenAcrossFilesDeterminesWhetherTheTypeNameIsStored()
        => new CSharpCodeFixTest<TypeNameTextRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Models.cs", """
            using System;

            internal sealed partial record Entry(Guid Key, string Text);

            internal static partial class Flow {
                internal static Entry Build(string text, Guid key) => new(key, text);
                internal static Entry Build(Guid id, string caption) {
                    Console.WriteLine(caption);
                    return new(id, string.Empty);
                }
            }
            """),
                ("/Calls.cs", """
            using System;

            internal static partial class Flow {
                internal static Entry Typed(Type type, Guid key) => Build(key: key, text: {|#0:type.Name|});
                internal static Entry Printed(Type type, Guid key) => Build(key, type.Name);
            }
            """),
            }, },
            ExpectedDiagnostics = {
                Diagnostic("TNET0702").WithLocation(0).WithArguments("type.Name", "Entry"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);
}
