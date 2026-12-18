using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.DocObjects;

namespace Darkroom.Looks;

// --- [COMMANDS] ------------------------------------------------------------------------

internal static class DarkroomCommands {
    public static Seq<CommandDefinition> All { get; } = [
        new("DarkroomEffect", new CommandInput.Document(static run => Worked(run, "Command.Effect",
            ("Add", from kind in Chosen(run.Document, "Command.Which", EffectCatalog.Standard.Kinds, static kind => kind.Name)
                    from stack in ReadStack(run.Document)
                    from written in Written(run, stack, new EffectEdit.Insert(kind.First with { Id = Guid.CreateVersion7() }))
                    select written),
            ("Remove", Editing(run, static (_, _, effect) => IO.pure<EffectEdit>(new EffectEdit.Remove(effect.Id)))),
            ("On", Editing(run, static (_, _, effect) => IO.pure<EffectEdit>(new EffectEdit.Replace(effect with { On = !effect.On })))),
            ("Set", Set(run)),
            ("Preset", Preset(run)),
            ("Where", Editing(run, static (doc, _, effect) => Where(doc).Map<EffectEdit>(where => new EffectEdit.Replace(effect with { Where = where })))),
            ("Move", Editing(run, static (doc, stack, effect) => Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Command.Position"),
                new ValueRequest<int>(new Domain<int>.Measured(Scale.Count.Within(1d, stack.Effects.Count))) {
                    Default = stack.Effects.Map(static (entry, index) => (entry.Id, Position: index + 1)).Find(row => row.Id == effect.Id).Map(static row => row.Position),
                }).Ask(doc).Map<EffectEdit>(entered => new EffectEdit.Move(effect.Id, entered.Value - 1))))))),
        new("DarkroomLook", new CommandInput.Document(static run => Worked(run, "Command.Look",
            ("Apply", Looking(run, static library => library.Stacks.Map(static Look (stack) => stack), AppliedLook)),
            ("Keep", Kept(run)),
            ("Import", Imported(run)),
            ("Export", Looking(run, static library => library.Looks, static (command, _, look) => Export(command.Document, look))),
            ("Update", Looking(run, static library => library.Stacks.Filter(static look => look.Place.Writable).Map(static Look (look) => look),
                static (command, library, look) => ReadStack(command.Document)
                    .Bind(stack => Edited(command, library, new LookEdit.Updated(look.Id, stack))))),
            ("Place", Looking(run, WritableLooks, static (command, library, look) => Chosen(command.Document, "Command.Place",
                library.SavePlaces.Filter(place => place != look.Place), static place => DarkroomWords.Place(place, LocalText.Culture))
                .Bind(place => Edited(command, library, new LookEdit.Moved(look.Id, place))))),
            ("Rename", Looking(run, WritableLooks, static (command, library, look) =>
                Named(command.Document, Some(look.Name)).Bind(name => when(!string.Equals(name, look.Name, StringComparison.Ordinal),
                    Edited(command, library, new LookEdit.Renamed(look.Id, name))).As()))),
            ("Delete", Looking(run, WritableLooks, static (command, library, look) =>
                Edited(command, library, new LookEdit.Deleted(look.Id))))))),
    ];

    // --- [EFFECTS]

    private static IO<Unit> Editing(CommandRun run, Func<RhinoDoc, EffectChain, Effect, IO<EffectEdit>> edit)
        => from stack in ReadStack(run.Document)
           from effect in Chosen(run.Document, "Command.Which", stack.Effects, static effect => effect.Kind.Name)
           from changed in edit(run.Document, stack, effect)
           from written in Written(run, stack, changed)
           select written;

    private static IO<Unit> Set(CommandRun run)
        => from stack in ReadStack(run.Document)
           from effect in Chosen(run.Document, "Command.Which", stack.Effects, static effect => effect.Kind.Name)
           from changed in effect.Read(new Settings(run.Document))
           from written in Written(run, stack, new EffectEdit.Replace(changed.Effect), Some(changed.Said))
           select written;

    private static IO<Unit> Preset(CommandRun run)
        => from stack in ReadStack(run.Document)
           from effect in Chosen(run.Document, "Command.Which", stack.Effects, static effect => effect.Kind.Name)
           from looks in ReadLooks(run.Document)
           from look in Chosen(run.Document, "Command.WhichLook", looks.Fitting(effect.Kind), LookChoice)
           from applied in LookLibrary.Apply(run.Document, look, effect.Id, DarkroomWords.AppliedLook(look.Name, LocalText.Culture))
           select applied;

    private static IO<Coverage> Where(RhinoDoc doc)
        => Chosen(doc, "Command.Where", Coverage.Named.Map(static named => (named.Name, Then: IO.pure(named.Place)))
                .Add((nameof(CoverageSource.Objects), Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Command.Objects"),
                    new ObjectRequest(ObjectType.AnyObject) { End = new SelectionEnd.OnEnter() })
                    .Ask(doc).Map(static selected => (Coverage)new CoverageSource.Objects(selected.Map(static item => item.ObjectId).Distinct()))))
                .Add((nameof(CoverageSource.Materials), Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Command.Materials"),
                    new ObjectRequest(ObjectType.AnyObject) { End = new SelectionEnd.OnEnter() })
                    .Ask(doc).Bind(static selected => IO.lift(selected
                        .Choose(static item => Optional(item.Object()?.GetRenderMaterial(item.GeometryComponentIndex)).Map(static material => material.Id))
                        .Distinct() is { IsEmpty: false } ids
                            ? Fin.Succ<Coverage>(new CoverageSource.Materials(ids))
                            : Fault.Of(RhinoReason.Missing, typeof(CoverageSource.Materials)))))),
            static choice => choice.Name).Bind(static choice => choice.Then);

    private static IO<Unit> Written(CommandRun run, EffectChain before, EffectEdit edit, Option<string> text = default)
        => from next in IO.lift(() => Applied(before, edit))
           from name in text.Map(static value => IO.pure(value)).IfNone(() => IO.lift(() => DarkroomWords.Undo(edit, before, run.Document, RhinoQuantities.Of(run.Document))).OnMainThread)
           from committed in when(next != before,
               run.Commit(name, StackEffect.Of<DarkroomEffect>(run.Document).Write(new Commit<EffectChain>(name,
                   current => Fault.Unless(current == before, RhinoReason.Mismatched, name).Map(_ => next))))
               >> CommandRun.Tell(name)).As()
           select unit;

    private static Fin<EffectChain> Applied(EffectChain before, EffectEdit edit)
        => before.Applied(edit).MapFail(error => error.FoldM(leaf => edit is EffectEdit.Move { Effect: var id }
            && leaf is Fault<ImagingReason> { Reason: var reason } fault && reason == Some(ImagingReason.StageBorder)
                ? before.Find(id).Map<Error>(effect => fault with { Subject = effect.Kind.Stage }).ToSeq()
                : []).As().Head.IfNone(error));

    private static IO<EffectChain> ReadStack(RhinoDoc doc) => EffectList.State<DarkroomEffect, EffectChain>(doc);

    // --- [LOOKS]

    private static Seq<Look> WritableLooks(LookLibrary library) => library.Looks.Filter(static look => look.Place.Writable);

    private static IO<Unit> Looking(CommandRun run, Func<LookLibrary, Seq<Look>> offered, Func<CommandRun, LookLibrary, Look, IO<Unit>> act)
        => from library in ReadLooks(run.Document)
           from look in Chosen(run.Document, "Command.WhichLook", offered(library), LookChoice)
           from applied in act(run, library, look)
           select applied;

    private static IO<Unit> AppliedLook(CommandRun run, LookLibrary _, Look look) {
        string name = DarkroomWords.AppliedLook(look.DisplayName(LocalText.Culture), LocalText.Culture);
        return LookLibrary.Apply(run.Document, look, name);
    }

    private static IO<Unit> Kept(CommandRun run)
        => from library in ReadLooks(run.Document)
           from name in Named(run.Document)
           from place in Chosen(run.Document, "Command.Place", library.SavePlaces, static place => DarkroomWords.Place(place, LocalText.Culture))
           from stack in ReadStack(run.Document)
           from kept in Edited(run, library, new LookEdit.Saved(new Look.Stack(Guid.CreateVersion7(), name, place, stack)))
           select kept;

    private static IO<Unit> Imported(CommandRun run)
        => from file in LookFile(run.Document, FileChoice.Open)
           from look in LookLibrary.Import(file)
           from library in ReadLooks(run.Document)
           from kept in Edited(run, library, new LookEdit.Saved(look))
           select kept;

    internal static IO<Unit> Export(RhinoDoc doc, Look look)
        => from file in LookFile(doc, FileChoice.Save)
           from written in LookLibrary.Export(file, look)
           from said in CommandRun.Tell(DarkroomWords.Write(LocalText.Culture, "Notice.Look.Exported", ("file", Path.GetFileName(file.To()))))
           select unit;

    private static IO<FilePath> LookFile(RhinoDoc doc, FileChoice choice) {
        string suffix = $".{CodecKind.Json.Key}";
        string prompt = DarkroomWords.Write(LocalText.Culture, choice == FileChoice.Open ? "Look.Import" : "Look.Export");
        return from entered in Prompt.Of(prompt, new ValueRequest<string>(new Domain<string>.File(new FileRules(choice) {
                       Kinds = [(DarkroomWords.Write(LocalText.Culture, "Command.WhichLook"), [suffix])],
                   })).Ask(doc)
               let path = choice == FileChoice.Save && !Path.HasExtension(entered.Value) ? entered.Value + suffix : entered.Value
               from file in IO.lift(FilePath.From(path))
               from format in IO.lift(Fault.Unless(file.Extension.Exists(extension => CodecKind.TryGet(extension.Name, out CodecKind? kind) && kind == CodecKind.Json),
                   RhinoReason.Mismatched, suffix))
               select file;
    }

    private static IO<Unit> Edited(CommandRun run, LookLibrary library, LookEdit edit)
        => LookLibrary.Edit(run.Document, edit, DarkroomWords.Undo(edit, library, LocalText.Culture));

    private static string LookChoice(Look look)
        => DarkroomWords.Write(LocalText.Culture, "Command.LookChoice", ("name", look.DisplayName(LocalText.Culture)),
            ("place", DarkroomWords.Place(look.Place, LocalText.Culture)));

    private static IO<string> Named(RhinoDoc doc, Option<string> current = default)
        => Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Command.Name"), new ValueRequest<string>(new Domain<string>.Text(new TextRules())) {
            Default = current,
            Entry = TextEntry.Literal,
        }).Ask(doc).Map(static entered => entered.Value.Trim());

    private static IO<LookLibrary> ReadLooks(RhinoDoc doc) => LookLibrary.Of(doc).Read.Map(static rows => rows.Head.IfNone(LookLibrary.Empty));

    // --- [PROMPTS]

    private static IO<Unit> Worked(CommandRun run, string prompt, params Seq<(string Verb, IO<Unit> Work)> commands)
        => (Selected(run.Document, DarkroomWords.Write(LocalText.Culture, prompt),
                commands.Map<Command<Option<IO<Unit>>>>(choice => Row.Change<Option<IO<Unit>>>(choice.Verb, _ => Some(choice.Work))))
                .Flatten()
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                error => IO.lift(() => DarkroomWords.Refusal(error, RhinoQuantities.Of(run.Document), LocalText.Culture)).OnMainThread
                    .Bind(CommandRun.Tell) >> IO.fail<Unit>(error)))
            .OnMainThread;

    private static IO<T> Chosen<T>(RhinoDoc doc, string prompt, Seq<T> items, Func<T, string> named) where T : notnull
        => items.IsEmpty
            ? IO.fail<T>(Error.New(DarkroomWords.Write(LocalText.Culture, "Command.Empty")))
            : IO.lift(() => Choices(items, named)).Bind(commands => Selected(doc, DarkroomWords.Write(LocalText.Culture, prompt), commands));

    private static Seq<Command<Option<T>>> Choices<T>(Seq<T> items, Func<T, string> named) where T : notnull {
        Seq<(T Item, string Name, Option<string> Word)> labels = items.Map(item => {
            string name = named(item);
            return (item, name, ScriptValue.Word(name).ToOption().Map(static word => word.English));
        }).Strict();
        bool distinct = labels.Choose(static label => label.Word).ToImmutableHashSet(StringComparer.OrdinalIgnoreCase).Count == labels.Count;
        return labels.Map<Command<Option<T>>>((label, index) => Row.Change<Option<T>>(
            label.Word.Filter(_ => distinct).IfNone(() => DarkroomWords.Write(LocalText.Culture, "Command.Select", ("name", label.Name), ("position", index + 1))),
            _ => Some(label.Item)));
    }

    private static IO<T> Selected<T>(RhinoDoc doc, string prompt, Seq<Command<Option<T>>> commands) where T : notnull
        => new Stages<Option<T>, T>(None, _ => Menu<StageStep<Option<T>, T>>(prompt)) {
            Commands = commands,
            Changed = static (state, commit) => IO.lift(commit.Change(state).Bind(chosen => chosen.ToFin(Errors.Cancelled)))
                .Map(static StageStep<Option<T>, T> (chosen) => new StageStep<Option<T>, T>.Done(chosen)),
        }.Ask(doc);

    private static Prompt<T> Menu<T>(string prompt)
        => Prompt.Of(prompt, new ValueRequest<Unit>(new Domain<Unit>.Any()), static _ => IO.fail<T>(Errors.Cancelled)) with {
            Accepts = new() { Nothing = new NothingEntry<T>(None, IO.fail<T>(Errors.Cancelled)) },
            TransparentCommands = false,
        };

    private sealed record Settings(RhinoDoc Document) : EffectReader<IO<(Effect Effect, string Said)>> {
        public override IO<(Effect Effect, string Said)> Read<T>(Effect<T> effect) {
            Key state = Property.Of(static (Effect<T> entry) => entry.State).Key;
            Seq<Property<Effect<T>>> controls = [
                .. effect.Kind.Mixes ? Seq<Property<Effect<T>>>(
                    Property.Of(static (Effect<T> entry) => entry.Mix), Property.Of(static (Effect<T> entry) => entry.Blend)) : [],
                .. effect.Kind.Exposure.Map(_ => Property.Of(static (Effect<T> entry) => entry.Exposure)).ToSeq(),
                .. Property.Derived<Effect<T>>().Filter(property => property.Key.Within(state)),
            ];
            return controls.IsEmpty
                ? IO.fail<(Effect Effect, string Said)>(Error.New(DarkroomWords.Write(LocalText.Culture, "Command.NoSettings", ("name", effect.Kind.Name))))
                : new Stages<Effect<T>, (Effect Effect, string Said)>(effect, _ =>
                    Menu<StageStep<Effect<T>, (Effect, string)>>(DarkroomWords.Write(LocalText.Culture, "Command.Set"))) {
                    Properties = controls,
                    Changed = static (current, commit) => IO.lift(commit.Change(current))
                        .Map<StageStep<Effect<T>, (Effect Effect, string Said)>>(next => new StageStep<Effect<T>, (Effect Effect, string Said)>.Done((next, commit.Name))),
                }.Ask(Document);
        }
    }
}
