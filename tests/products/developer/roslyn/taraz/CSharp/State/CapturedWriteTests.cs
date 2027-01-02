using Taraz.CSharp.State;
using Xunit;

namespace Taraz.Tests.CSharp.State;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CapturedWriteTests : CSharpRuleTest<CapturedWriteRule> {
    [Fact]
    public Task ReportsARangeVariableMutatedByOneClauseAndReadByALaterOne()
        => VerifyAnalyzerAsync(
            """
            using LanguageExt;

            internal static class Queries {
                internal static Seq<int> Direct(Seq<Atom<int>> cells) =>
                    from cell in cells
                    let changed = {|TNET0304:cell.Swap(value => value + 1)|}
                    select cell.Value;

                internal static Seq<int> Returned(Seq<Atom<int>> cells) =>
                    from cell in cells
                    let changed = cell.Swap(value => value + 1)
                    select changed;

                internal static Seq<int> Read(Seq<Atom<int>> cells) =>
                    from cell in cells
                    let current = cell.Value
                    select current + 1;
            }
            """);

    [Fact]
    public Task ReportsAWriteInAGeneratedSwitchCallbackReadAfterIt()
        => VerifyGeneratedAsync(
            MetadataReferences.Generators,
            """
            using Thinktecture;

            [SmartEnum<string>]
            internal sealed partial class Mode {
                public static readonly Mode One = new("one");
                public static readonly Mode Two = new("two");
            }

            internal static class Counted {
                internal static int Count(Mode mode) {
                    int count = 0;
                    mode.Switch(one: () => {|TNET0304:count = 1|}, two: () => count = 2);
                    return count;
                }
            }
            """);

    [Fact]
    public Task AReadAfterTheCallbackMakesTheCapturedWriteAnOutput()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;
            using LanguageExt;

            internal static class Reads {
                internal static List<int> After(Seq<int> values) {
                    List<int> cell = new();
                    values.Iter(value => {|TNET0304:cell.Add(value)|});
                    return cell;
                }

                internal static int Assigned(Seq<int> values) {
                    int result = 0;
                    values.Iter(value => {|TNET0304:result = value|});
                    return result;
                }

                internal static void InReadingCallback(Seq<int> values) {
                    List<int> cell = new();
                    values.Iter(value => {|TNET0304:cell.Add(value)|});
                    values.Iter(value => Consume(cell.Count));
                }

                internal static IO<List<int>> Lifted(Seq<int> values) => IO.lift(() => {
                    List<int> cell = new();
                    values.Iter(value => {|TNET0304:cell.Add(value)|});
                    return cell;
                });

                internal static List<int> Named(Seq<int> values) {
                    List<int> cell = new();
                    values.Iter(Append);
                    return cell;
                    void Append(int value) => {|TNET0304:cell.Add(value)|};
                }

                internal static IO<Seq<int>> Journaled(Atom<Seq<int>> journal, IO<int> read)
                    => from written in read.Bind(value => {|TNET0304:journal.SwapIO(held => held.Add(value))|})
                       select journal.Value;

                internal static void Consume(int value) { }
            }
            """);

    [Fact]
    public Task ReportsAWriteThroughAnAliasACastOrAnElement()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;
            using LanguageExt;

            internal static class Aliases {
                internal static int Aliased(Seq<int> values) {
                    List<int> cell = new();
                    List<int> alias = cell;
                    values.Iter(value => {|TNET0304:alias.Add(value)|});
                    return cell.Count;
                }

                internal static List<int> Cast(Seq<int> values) {
                    List<int> cell = new();
                    values.Iter(value => {|TNET0304:((ICollection<int>)cell).Add(value)|});
                    return cell;
                }

                internal static IList<int> Indexed(Seq<int> values) {
                    IList<int> cell = new List<int> { 0 };
                    values.Iter(value => {|TNET0304:cell[0]|} = value);
                    return cell;
                }

                internal static int[] Element(Seq<int> values) {
                    int[] cell = new int[1];
                    values.Iter(value => {|TNET0304:cell[0]|} = value);
                    return cell;
                }
            }
            """);

    [Fact]
    public Task KeepsAReadInsideTheCallbackThatWrote()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;
            using LanguageExt;
            using static LanguageExt.Prelude;

            internal static class Reads {
                internal static IO<Seq<int>> Reverted(IO<int> read)
                    => from first in read
                       from journal in atomIO(Seq<int>())
                       from written in Recorded(journal, IO.pure(first)).Catch(error => Undone(journal) >> IO.fail<Seq<int>>(error)).As()
                       select written;

                internal static void SameCallback(Seq<int> values) {
                    List<int> cell = new();
                    values.Iter(value => {
                        cell.Add(value);
                        Consume(cell.Count);
                    });
                }

                internal static void NeverObserved(Seq<int> values) {
                    int scratch = 0;
                    values.Iter(value => scratch = value);
                }

                internal static Seq<int> Read(Seq<int> values) {
                    IList<int> cell = new List<int> { 0 };
                    Seq<int> shifted = values.Map(value => cell[0] + value);
                    return cell.Count > 0 ? shifted : values;
                }

                internal static void Consume(int value) { }

                private static IO<Seq<int>> Recorded(Atom<Seq<int>> journal, IO<int> read)
                    => from written in read.Bind(value => journal.SwapIO(held => held.Add(value)))
                       select journal.Value;

                private static IO<Unit> Undone(Atom<Seq<int>> journal) => IO.pure(unit);
            }
            """);

    [Fact]
    public Task KeepsAWriteFollowedOnlyByFurtherWrites()
        => VerifyAnalyzerAsync(
            """
            using LanguageExt;

            internal static class Drivers {
                internal static Seq<int> Ranged(Seq<Atom<int>> cells) =>
                    from cell in cells
                    let first = cell.Swap(static _ => 1)
                    let second = cell.Swap(static _ => 2)
                    select first + second;

                internal static IO<int> Passed(Atom<int> cell, IO<int> read)
                    => from first in read.Bind(value => cell.SwapIO(_ => value))
                       from second in read.Bind(value => cell.SwapIO(_ => value + 1))
                       select first + second;
            }
            """);

    [Fact]
    public Task KeepsACopyAReassignedAliasAndADisjointPath()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;
            using System.Collections.Immutable;
            using System.Threading.Tasks;
            using LanguageExt;

            internal static class Aliases {
                internal static List<int> Copied(Seq<int> values) {
                    CopyOnConversion cell = new(new List<int>());
                    values.Iter(value => ((List<int>)cell).Add(value));
                    return cell.Values;
                }

                internal static int Reassigned(Seq<int> values) {
                    List<int> cell = new();
                    List<int> alias = cell;
                    alias = new();
                    values.Iter(value => alias.Add(value));
                    return cell.Count;
                }

                internal static ImmutableList<int> Persistent(Seq<int> values) {
                    ImmutableList<int> cell = ImmutableList<int>.Empty;
                    values.Iter(value => cell.Add(value));
                    return cell;
                }

                internal static int Disjoint(Seq<int> values, bool changed) {
                    List<int> cell = new();
                    if (changed) {
                        values.Iter(value => cell.Add(value));
                        return 0;
                    }

                    return cell.Count;
                }

                internal static async Task<List<int>> Scheduled() {
                    List<int> cell = new();
                    await Task.Run(() => cell.Add(1));
                    return cell;
                }
            }

            internal sealed class CopyOnConversion(List<int> values) {
                internal List<int> Values { get; } = values;

                public static implicit operator List<int>(CopyOnConversion source) => new(source.Values);
            }
            """);

    [Fact]
    public Task StateNeededByAnotherMemberOrTheConfiguredReleaseOutlivesTheCallback()
        => VerifyAsync(new() {
            TestCode = """
            using System;
            using System.Collections.Generic;
            using LanguageExt;
            using static LanguageExt.Prelude;

            internal static class Scopes {
                internal static IO<T> Acquired<T>(IO<T> acquire, Func<T, IO<Unit>> release) => use(acquire, release);
            }

            internal sealed class Registry {
                private readonly List<int> _rows = new();
                private readonly List<int> _scratch = new();
                private readonly Atom<Seq<int>> _layers = Atom(Seq<int>());

                internal int Count => _rows.Count;

                internal List<int> Registered(Seq<int> values) {
                    values.Iter(value => _rows.Add(value));
                    return _rows;
                }

                internal List<int> Collected(Seq<int> values) {
                    values.Iter(value => {|TNET0304:_scratch.Add(value)|});
                    return _scratch;
                }

                internal IO<int> Held(IO<int> read)
                    => Scopes.Acquired(
                        from value in read
                        from layered in _layers.SwapIO(held => held.Add(value))
                        select value,
                        _ => IO.lift(() => ignore(_layers.Value)));
            }
            """,
            MemberRoles = """
                M:Scopes.Acquired``1(LanguageExt.IO{``0},System.Func{``0,LanguageExt.IO{LanguageExt.Unit}});Cleanup
                T:Registry;NotARole
                T:Registry
                """,
        });

    [Fact]
    public Task WorkHandedToACallThatReturnsNoValueCanOnlyCarryItsResultToReadsInsideIt()
        => VerifyAnalyzerAsync(
            """
            using LanguageExt;
            using static LanguageExt.Prelude;

            internal static class Queue {
                internal static IO<Unit> Post(IO<Unit> work) => work;

                internal static IO<int> Run(IO<int> work) => work;

                internal static (int Value, Unit Posted) Reply(IO<int> work) => (work.Run(), unit);
            }

            internal static class Posts {
                internal static IO<Seq<int>> Posted(Atom<Seq<int>> journal, IO<int> read)
                    => from posted in Queue.Post(read.Bind(value => journal.SwapIO(held => held.Add(value))).Map(static _ => unit))
                       select journal.Value;

                internal static IO<int> Registered(Atom<int> runs, IO<int> read)
                    => from first in read
                       from posted in Queue.Post(runs.SwapIO(static count => count + 1).Map(static _ => unit))
                       from next in read
                       select runs.Value;

                internal static Seq<int> Deferred(Seq<Atom<int>> cells)
                    => from cell in cells
                       let posted = Queue.Post(cell.SwapIO(static count => count + 1).Map(static _ => unit))
                       select cell.Value;

                internal static IO<int> Lifted(Atom<int> cell, IO<int> read)
                    => from posted in read.Bind(value => Queue.Post(IO.lift(() => cell.Swap(_ => value)).Map(static _ => unit)))
                       select cell.Value;

                internal static IO<int> Eager(Atom<int> cell, IO<int> read)
                    => from posted in read.Bind(value => Queue.Post(IO.pure({|TNET0304:cell.Swap(_ => value)|}).Map(static _ => unit)))
                       select cell.Value;

                internal static Seq<int> Immediate(Seq<Atom<int>> cells)
                    => from cell in cells
                       let posted = Queue.Post(IO.pure({|TNET0304:cell.SwapIO(static count => count + 1)|}.Run()).Map(static _ => unit))
                       select cell.Value;

                internal static int BeforePosting(Seq<int> values) {
                    int result = 0;
                    Queue.Post(IO.pure(values.Iter(value => {|TNET0304:result = value|})));
                    return result;
                }

                internal static IO<int> WithReply(Atom<int> cell, IO<int> read)
                    => from reply in read.Map(value => Queue.Reply({|TNET0304:cell.SwapIO(_ => value)|}))
                       select cell.Value;

                internal static IO<int> Forwarded(Atom<int> cell, IO<int> read)
                    => from ran in read.Bind(value => Queue.Run({|TNET0304:cell.SwapIO(_ => value)|}))
                       select cell.Value;

                internal static IO<Seq<int>> Returned(Atom<Seq<int>> journal, IO<int> read)
                    => from ran in Queue.Run(read.Bind(value => {|TNET0304:journal.SwapIO(held => held.Add(value))|}).Map(static rows => rows.Count))
                       select journal.Value;

                internal static IO<Unit> ReadInside(Atom<Seq<int>> journal, IO<int> read)
                    => Queue.Post(
                        from written in read.Bind(value => {|TNET0304:journal.SwapIO(held => held.Add(value))|})
                        select ignore(journal.Value));
            }
            """);

    [Fact]
    public Task KeepsACellSiblingMembersOfAReturnedRecordShare()
        => VerifyAnalyzerAsync(
            """
            using System;
            using LanguageExt;
            using static LanguageExt.Prelude;

            internal sealed record Settlement(IO<Unit> Accept, IO<Unit> Discard);

            internal sealed record Source(IO<Seq<int>> Read, Func<int, IO<Unit>> Write) {
                internal Settlement Settlement { get; init; } = new(unitIO, unitIO);
            }

            internal static class Sources {
                internal static Source Deferred(Source source) {
                    Atom<Seq<int>> pending = Atom(Seq<int>());
                    IO<Seq<int>> read =
                        from targets in source.Read
                        from held in pending.ValueIO
                        select targets + held;
                    Settlement settlement = new(
                        pending.ValueIO.Bind(held => held.Traverse(value => source.Write(value).Bind(_ => pending.SwapIO(static rest => rest.Tail))).As()).Map(static _ => unit),
                        pending.SwapIO(static _ => Seq<int>()).Map(static _ => unit));
                    return new(
                        read,
                        value =>
                            from shown in read
                            from added in pending.SwapIO(held => held.Add(value))
                            select unit) { Settlement = settlement };
                }
            }
            """);

    [Fact]
    public Task AWriteInANestedQueryBelongsToItsOwnRangeVariable()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;

        internal static class Rows {
            internal static Seq<Seq<int>> Read(Seq<Seq<Atom<int>>> rows) =>
                from row in rows
                select (from item in row
                        let next = {|TNET0304:item.Swap(n => n + 1)|}
                        select item.Value);

            internal static Seq<Seq<int>> UseResult(Seq<Seq<Atom<int>>> rows) =>
                from row in rows
                select (from item in row
                        let next = item.Swap(n => n + 1)
                        select next);
        }
        """);
}
