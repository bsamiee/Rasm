using System.ComponentModel;
using System.Globalization;
using Darkroom.Looks;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Darkroom.Grading;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class GradeCommands {
    private sealed record Settings(RhinoDoc Document) : EffectReader<IO<(Effect Effect, string Said)>> {
        public override IO<(Effect Effect, string Said)> Read<T>(Effect<T> effect) {
            Key state = Property.Of(static (Effect<T> entry) => entry.State).Key;
            Seq<Property<Effect<T>>> controls = [
                .. effect.Kind.Mixes ? Seq<Property<Effect<T>>>(
                    Property.Of(static (Effect<T> entry) => entry.Mix.Value), Property.Of(static (Effect<T> entry) => entry.Blend)) : [],
                .. effect.Kind.Exposure.Map(_ => Property.Of(static (Effect<T> entry) => entry.Exposure)).ToSeq(),
                .. Property.Derived<Effect<T>>().Filter(property => property.Key.Within(state)),
            ];
            return controls.IsEmpty
                ? IO.fail<(Effect Effect, string Said)>(Error.New(Wording.Write(LocalText.Culture, "Command.NoSettings", ("name", effect.Kind.Name))))
                : new Stages<Effect<T>, (Effect Effect, string Said)>(effect, _ =>
                    Prompt.Choose(Wording.Write(LocalText.Culture, "Command.Set"), IO.fail<Next<Effect<T>, (Effect Effect, string Said)>>(Errors.Cancelled)) with { TransparentCommands = false }) {
                    Properties = _ => controls,
                    Changed = static (current, commit) => IO.lift(commit.Change(current))
                        .Map(next => Next.Done<Effect<T>, (Effect Effect, string Said)>((next, commit.Name))),
                }.Ask(Document);
        }
    }

    public static Seq<CommandDefinition> All { get; }

    static GradeCommands() {
        All = [
        new("DarkroomEffect", static run => Worked(run, "Command.Effect",
            ("Add", from kind in Chosen(run.Document, "Command.Which", EffectCatalog.Standard.Kinds, static kind => kind.Name)
                    from stack in ReadStack(run.Document)
                    from written in Written(run, stack, new EffectEdit.Insert(kind.First with { Id = Guid.CreateVersion7() }))
                    select written),
            ("Remove", Editing(run, static (_, _, effect) => IO.pure<EffectEdit>(new EffectEdit.Remove(effect.Id)))),
            ("On", Switched(run, on: true)),
            ("Off", Switched(run, on: false)),
            ("Set", Set(run)),
            ("Preset", Preset(run)),
            ("Where", Editing(run, static (doc, _, effect) => Where(doc).Map<EffectEdit>(where => new EffectEdit.Replace(effect with { Where = where })))),
            ("Move", Editing(run, static (doc, stack, effect) => Prompt.Of(Wording.Write(LocalText.Culture, "Command.Position"),
                new ValueRequest<int>(new Domain<int>.Measured(Scale.Count.Within(1d, stack.Effects.Count))) {
                    Default = stack.Effects.Map(static (entry, index) => (entry.Id, Position: index + 1)).Find(row => row.Id == effect.Id).Map(static row => row.Position),
                }).Ask(doc).Map<EffectEdit>(entered => new EffectEdit.Move(effect.Id, entered - 1)))))) { Refusal = Refused },
        new("DarkroomLook", static run => Worked(run, "Command.Look",
            ("Restore", Looking(run, static library => library.Stacks, (_, look) => LookLibrary.Apply(run.Document, look))),
            ("Save", Saved(run)),
            ("Import", Imported(run)),
            ("Export", Looking(run, static library => library.Looks, (_, look) => Export(run.Document, look))),
            ("Update", Looking(run, static library => library.Stacks.Filter(static look => look.Location.IsSome),
                (_, look) => ReadStack(run.Document).Bind(stack => LookLibrary.Edit(run.Document, look, held => held with { Effects = stack })))),
            ("MoveTo", Looking(run, Writable, (library, look) => Chosen(run.Document, "Command.Place",
                library.Places.Filter(place => Some(place) != look.Location), static place => Wording.Place(place, LocalText.Culture))
                .Bind(place => LookLibrary.Edit(run.Document, look, held => held with { Location = place })))),
            ("Rename", Looking(run, Writable, (_, look) =>
                Named(run.Document, Some(look.Name)).Bind(name => when(!string.Equals(name, look.Name, StringComparison.Ordinal),
                    LookLibrary.Edit(run.Document, look, held => held with { Name = name })).As()))),
            ("Delete", Looking(run, Writable, (_, look) => LookLibrary.Delete(run.Document, look))))) { Refusal = Refused },
        ];

        static IO<Unit> Set(CommandRun run)
            => Target(run.Document).Bind(target => target.Effect.Read(new Settings(run.Document))
                .Bind(changed => Written(run, target.Stack, new EffectEdit.Replace(changed.Effect), Some(changed.Said))));

        static IO<Unit> Preset(CommandRun run)
            => from target in Target(run.Document)
               from looks in LookLibrary.Read(run.Document)
               from look in Chosen(run.Document, "Command.WhichLook", looks.Fitting(target.Effect.Kind), LookChoice)
               from applied in LookLibrary.Apply(run.Document, look, target.Effect.Id)
               select applied;

        static IO<Unit> Switched(CommandRun run, bool on) => Editing(run, (_, _, effect) => IO.pure<EffectEdit>(new EffectEdit.Replace(effect with { On = on })));

        static IO<Unit> Saved(CommandRun run)
            => from current in LookLibrary.ReadWithGrade(run.Document)
               from name in Named(run.Document)
               from place in Chosen(run.Document, "Command.Place", current.Looks.Places, static place => Wording.Place(place, LocalText.Culture))
               from saved in LookLibrary.Save(run.Document, new Look.Stack(Guid.CreateVersion7(), name, place, current.Grade.Stack))
               select saved;

        static IO<Unit> Imported(CommandRun run)
            => LookFile(run.Document, FileChoice.Open).Bind(file => LookLibrary.Import(run.Document, file));
    }

    // --- [EFFECTS]

    [Description("Asks for an effect by the name of its kind. The second of a kind and those after it carry their number, so a macro reaches each")]
    private static IO<(EffectChain Stack, Effect Effect)> Target(RhinoDoc doc)
        => from stack in ReadStack(doc)
           from chosen in Chosen(doc, "Command.Which", stack.Effects.Map((effect, at) => (Effect: effect, Number: stack.Effects.Take(at).Count(prior => prior.Kind == effect.Kind) + 1)).Strict(),
               static row => row.Number is 1 ? row.Effect.Kind.Name : string.Create(CultureInfo.InvariantCulture, $"{row.Effect.Kind.Name} {row.Number}"))
           select (stack, chosen.Effect);

    private static IO<Unit> Editing(CommandRun run, Func<RhinoDoc, EffectChain, Effect, IO<EffectEdit>> edit)
        => Target(run.Document).Bind(target => edit(run.Document, target.Stack, target.Effect).Bind(changed => Written(run, target.Stack, changed)));

    private static IO<Coverage> Where(RhinoDoc doc) {
        IO<Seq<ObjRef>> Find(string key, Option<SelectionScope> scope = default) => Prompt.Of(Wording.Write(LocalText.Culture, key),
            new ObjectRequest(ObjectType.AnyObject) { Maximum = None, Scope = scope }).Ask(doc);

        return Chosen(doc, "Command.Where", [
            .. Coverage.Named.Map(static named => (named.Name, Then: IO.pure(named.Place))),
            (Name: nameof(CoverageSource.Objects), Then: Find("Command.Objects").Map(static selected => (Coverage)new CoverageSource.Objects(selected.Map(static item => item.ObjectId).Distinct()))),
            (Name: nameof(CoverageSource.Materials), Then:
                from selected in Find("Command.Materials", Some(SelectionScope.SubObjects))
                from assignments in selected.MapM(static item => Calls.Of(item.Object).Bind(owner => ObjectMaterial.Assignments(owner, item.GeometryComponentIndex)))
                let ids = assignments.Bind(static slots => toSeq(slots.Values)).Distinct().Strict()
                from present in IO.lift(Fault.Unless(!ids.IsEmpty, RhinoReason.Missing, nameof(CoverageSource.Materials)))
                select (Coverage)new CoverageSource.Materials(ids)),
        ], static choice => choice.Name).Bind(static choice => choice.Then);
    }

    private static IO<Unit> Written(CommandRun run, EffectChain before, EffectEdit edit, Option<string> text = default)
        => from next in IO.lift(() => Applied(before, edit))
           from name in text.Map(static value => IO.pure(value)).IfNone(() => IO.lift(() => Wording.Undo(edit, before, run.Document, RhinoQuantities.Of(run.Document))).OnMainThread)
           from committed in when(next != before,
               run.Commit(name, EffectList.Source<GradeEffect, EffectChain>(run.Document).Write(new Commit<EffectChain>(name,
                   current => Fault.Unless(current == before, RhinoReason.Mismatched, name).Map(_ => next))))
               >> Notice.Tell(name)).As()
           select unit;

    private static Fin<EffectChain> Applied(EffectChain before, EffectEdit edit)
        => before.Applied(edit).MapFail(error => error.FoldM(leaf => edit is EffectEdit.Move { Effect: var id }
            && leaf is Fault<ImagingReason> { Reason: var reason } fault && reason == Some(ImagingReason.StageBorder)
                ? before.Find(id).Map<Error>(effect => fault with { Subject = effect.Kind.Stage }).ToSeq()
                : []).As().Head.IfNone(error));

    private static IO<EffectChain> ReadStack(RhinoDoc doc) => EffectList.State<GradeEffect, EffectChain>(doc);

    // --- [LOOKS]

    private static Seq<Look> Writable(LookLibrary library) => library.Looks.Filter(static look => look.Location.IsSome);

    private static IO<Unit> Looking<TLook>(CommandRun run, Func<LookLibrary, Seq<TLook>> offered, Func<LookLibrary, TLook, IO<Unit>> act) where TLook : Look
        => from library in LookLibrary.Read(run.Document)
           from look in Chosen(run.Document, "Command.WhichLook", offered(library), LookChoice)
           from applied in act(library, look)
           select applied;

    internal static IO<Unit> Export(RhinoDoc doc, Look look)
        => from file in LookFile(doc, FileChoice.Save)
           from written in LookLibrary.Export(look, file)
           from said in Notice.Tell(Wording.Write(LocalText.Culture, "Notice.Look.Exported", ("file", Path.GetFileName(file.To()))))
           select unit;

    private static IO<FilePath> LookFile(RhinoDoc doc, FileChoice choice)
        => Filed(doc, choice, choice == FileChoice.Open ? "Look.Import" : "Look.Export", "Command.WhichLook", CodecKind.Json.Key);

    private static string LookChoice(Look look) => Placed(look.DisplayName(LocalText.Culture), look.Location);

    // --- [PROMPTS]

    internal static string Placed(string name, Option<PresetLocation> location)
        => Wording.Write(LocalText.Culture, "Command.LookChoice", ("name", name), ("place", Wording.Place(location, LocalText.Culture)));

    internal static IO<string> Named(RhinoDoc doc, Option<string> current = default, string prompt = "Command.Name")
        => Prompt.Of(Wording.Write(LocalText.Culture, prompt), new ValueRequest<string>(new Domain<string>.Text(new TextRules())) {
            Default = current,
            Literal = true,
        }).Ask(doc).Map(static entered => entered.Trim());

    internal static IO<FilePath> Filed(RhinoDoc doc, FileChoice choice, string prompt, string kind, params Seq<string> extensions)
        => Prompt.Of(Wording.Write(LocalText.Culture, prompt), new FileRequest(new FileRules(choice) {
            Kinds = [(Wording.Write(LocalText.Culture, kind), extensions.Map(static extension => $".{extension.TrimStart('.')}"))],
        })).Ask(doc);

    internal static IO<Unit> Worked(CommandRun run, string prompt, params Seq<(string Verb, IO<Unit> Work)> commands)
        => Chosen(run.Document, prompt, commands, static command => command.Verb).Bind(static command => command.Work).OnMainThread;

    internal static string Refused(RhinoDoc doc, Error error) => Wording.Refusal(error, RhinoQuantities.Of(doc), LocalText.Culture);

    internal static IO<T> Chosen<T>(RhinoDoc doc, string prompt, Seq<T> items, Func<T, string> named) where T : notnull
        => items.IsEmpty
            ? IO.fail<T>(Error.New(Wording.Write(LocalText.Culture, "Command.Empty")))
            : (Prompt.Choose(Wording.Write(LocalText.Culture, prompt), items, named) with { TransparentCommands = false }).Ask(doc);
}
