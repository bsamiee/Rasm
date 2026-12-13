using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.Rhino.Objects;
using Rasm.Rhino.UI;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;

namespace Rasm.Rhino.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public interface ICommandInput<TSelf> where TSelf : CommandInput, ICommandInput<TSelf> {
    internal static abstract Command Plain(CommandDefinition<TSelf> definition);
}

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record SelectionAnswer {
    public sealed record Whole : SelectionAnswer;

    public sealed record Subobjects(IterableNE<ComponentIndex> Indices) : SelectionAnswer;

    public sealed record Skipped : SelectionAnswer;
}

[RegularUnion]
public abstract partial record CommandInput {
    internal virtual Unit Configure(Command command) => unit;

    public sealed record Run(Func<RhinoDoc, RunMode, Command, IO<Unit>> Body) : CommandInput, ICommandInput<Run> {
        static Command ICommandInput<Run>.Plain(CommandDefinition<Run> definition) => new PlainRunCommand(definition);
    }

    public sealed record Selection(Func<RhinoObject, bool> Filter) : CommandInput, ICommandInput<Selection> {
        public Option<Action<SelCommand>> Settings { get; init; }

        static Command ICommandInput<Selection>.Plain(CommandDefinition<Selection> definition) => new PlainSelectionCommand(definition);

        internal override Unit Configure(Command command) => command is SelCommand selector ? Settings.Iter(write => write(selector)) : unit;
    }

    public sealed record Subobjects(Func<RhinoObject, SelectionAnswer> Filter) : CommandInput, ICommandInput<Subobjects> {
        public Option<Action<SelCommand>> Settings { get; init; }

        static Command ICommandInput<Subobjects>.Plain(CommandDefinition<Subobjects> definition) => new PlainSubobjectsCommand(definition);

        internal override Unit Configure(Command command) => command is SelCommand selector ? Settings.Iter(write => write(selector)) : unit;
    }

    public sealed record Transformation(string Prompt, ObjectType Filter, Func<RhinoDoc, RunMode, TransformObjectList, IO<(Transform Xform, bool Copy)>> Body)
        : CommandInput, ICommandInput<Transformation> {
        static Command ICommandInput<Transformation>.Plain(CommandDefinition<Transformation> definition) => new PlainTransformationCommand(definition);
    }
}

public abstract record PlugInCommand(string EnglishName) {
    public Option<HistoryReplay> History { get; init; }
    public Option<HelpTopic> Help { get; init; }

    internal abstract Command Realized();

    internal abstract Unit Configure(Command command);
}

public sealed record CommandDefinition<TInput>(string EnglishName, TInput Input) : PlugInCommand(EnglishName) where TInput : CommandInput, ICommandInput<TInput> {
    public Option<Func<Command>> Shell { get; init; }

    internal override Command Realized() => Shell.Match(Some: static create => create(), None: () => TInput.Plain(this));

    internal override Unit Configure(Command command) {
        if (History.Exists(static history => history.ReplayOnAttributeChange))
            command.HistoryReplayOnObjectAttributeChange = true;
        return Input.Configure(command);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Results {

    // --- [ENDINGS]

    private static readonly Seq<Result> s_precedence = [Result.ExitRhino, Result.Cancel, Result.Nothing, Result.UnknownCommand];

    private static readonly FrozenDictionary<RhinoReason, Result> s_endings =
        s_precedence.Choose(static result => Ended(result) is Fin<Unit>.Fail(Fault<RhinoReason> fault) ? fault.Reason.Map(reason => KeyValuePair.Create(reason, result)) : None).ToFrozenDictionary();

    public static Fin<Unit> Ended(Result result, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => result switch {
            Result.Success => unit,
            Result.Cancel or Result.CancelModelessDialog => Errors.Cancelled,
            Result.Nothing => Fault.Of(RhinoReason.Nothing, (member, line)),
            Result.ExitRhino => Fault.Of(RhinoReason.Exited, (member, line)),
            Result.UnknownCommand => Fault.Of(RhinoReason.Unknown, (member, line)),
            _ => Fault.Of(RhinoReason.Declined, (member, line)),
        };

    public static Fin<Result> Of(Fin<Unit> outcome)
        => outcome.Map(static _ => Result.Success).BindFail(static error => s_precedence.Find(toHashSet(error.AsIterable().Choose(Ending)).Contains).ToFin(error));

    public static IO<Result> Of(IO<Unit> effect)
        => effect.Map(static _ => Result.Success).Catch(static error => IO.lift(Of(Fin.Fail<Unit>(error)))).As();

    internal static bool Ends(Error error) => error.AsIterable().Exists(static leaf => Reason(leaf).IsSome);

    private static Option<Result> Ending(Error leaf) => Reason(leaf) || Conversions.Present(leaf.Is(Errors.Cancelled), Result.Cancel);

    private static Option<Result> Reason(Error leaf)
        => leaf.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault ? fault.Reason.Bind(static reason => s_endings.TryGetValue(reason, out Result result) ? Some(result) : None) : None;
}

public static class ActiveCommands {

    // --- [OBSERVATION]

    public static readonly HostEvent<Seq<Guid>> Changed =
        Subscriptions.Merged(
                Subscriptions.On<CommandEventArgs>(static h => Command.BeginCommand += h, static h => Command.BeginCommand -= h),
                Subscriptions.On<CommandEventArgs>(static h => Command.EndCommand += h, static h => Command.EndCommand -= h))
            .Choose(static _ => Some(Conversions.Rows(Command.GetCommandStack())));

    // --- [PROXIES]

    public static IO<Unit> RunProxyCommand(IO<Unit> body)
        => from running in IO.lift(Command.InCommand)
        from answer in running ? body : Products.Captured<Unit>(capture => IO.lift(() => Command.RunProxyCommand(
            (_, _, _) => {
                Fin<Unit> result = Session.RunSafe(body, CancellationToken.None);
                capture(result);
                return Results.Of(result).IfFail(Result.Failure);
            }, doc: null, data: null)))
        select answer;
}
