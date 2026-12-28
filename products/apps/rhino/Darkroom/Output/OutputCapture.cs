using System.Text.Json.Serialization;
using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue.Planning;
using NodaTime;
using NodaTime.Text;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Output;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class NameField {
    public static readonly NameField Project = new(nameof(Project), static (_, _, _) => None);
    public static readonly NameField View = new(nameof(View), static (view, _, _) => Some(view));
    public static readonly NameField Look = new(nameof(Look), static (_, look, _) => look);
    public static readonly NameField Date = new(nameof(Date), static (_, _, date) => Some(LocalDatePattern.Iso.Format(date)));

    [UseDelegateFromConstructor]
    public partial Option<string> Text(string view, Option<string> look, LocalDate date);
}

internal sealed record OutputCapture(Seq<OutputTarget> Targets, OutputFolder Folder, Stem Stem, bool Overwrite) {
    public Seq<OutputTarget> Targets { get; init => field = Identified(value); } = Identified(Targets);

    public static OutputCapture Default { get; } = new([new OutputTarget.Png()], new OutputFolder.BesideDocument([]), new Stem.DocumentName(), Overwrite: false);
    public Seq<NameField> Naming { get; init; } = [NameField.View];
    public bool ExportLut { get; init; }
    public bool ExportStMap { get; init; }

    [JsonIgnore]
    public OutputTarget Primary {
        get => Targets.Head.IfNone(Default.Targets[0]);
        init => Targets = (value with { Recipe = Primary.Recipe }).Cons(Targets.Skip(1));
    }

    [JsonIgnore]
    public FileOutput Output
        => new(Folder, Stem, Overwrite ? FileWriteMode.Overwrite : FileWriteMode.CreateNew) {
            Version = Overwrite ? new OutputVersioning.Unversioned() : new OutputVersioning.Next(),
        };

    [JsonIgnore]
    public Fin<Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)>> Parts
        => Targets.Traverse(static target => target.Extension.Map(extension => (Target: target, Extension: extension))).As()
            .Map(static rows => {
                HashMap<FileExtension, int> first = toHashMap(rows.Map((row, index) => (row.Extension, index)).DistinctBy(static row => row.Extension));
                return rows.Map((row, index) => (row.Target, row.Extension, Parts: first[row.Extension] == index
                    ? Seq<NamePart>() : Seq(NamePart.Ordinal(index + 1)))).Strict();
            });

    public OutputCapture Added(OutputTarget target) => this with { Targets = Targets.Add(target with { Recipe = Guid.CreateVersion7() }) };

    private static Seq<OutputTarget> Identified(Seq<OutputTarget> targets) => targets.Map((target, index) => target.Recipe == Guid.Empty
        ? target with { Recipe = ContentKeys.Of(nameof(OutputCapture), hash => hash.Integer(index)).Id }
        : target).Strict();

    public IO<(Option<FilePath> Document, Func<QueuedRender, Fin<FileOutput>> Name)> Scoped(RhinoDoc doc, LookLibrary looks, Option<Guid> activeLook,
        EffectChain docStack, Option<LocalDate> date = default, Option<FilePath> original = default)
        => IO.lift(() => (doc.Path, doc.Name, Today: date.IfNone(() => DarkroomPlugIn.Today))).OnMainThread
            .Bind(model => IO.lift(NamingFor((model.Path, model.Name), looks, activeLook, docStack, model.Today, original)));

    internal Fin<(Option<FilePath> Document, Func<QueuedRender, Fin<FileOutput>> Name)> NamingFor((string Path, string Name) model,
        LookLibrary looks, Option<Guid> activeLook, EffectChain stack, LocalDate date, Option<FilePath> original = default)
        => original.Map(static path => Fin.Succ(Some(path)))
            .IfNone(() => Conversions.Present(model.Path).Traverse(FilePath.From).As())
            .Map<(Option<FilePath> Document, Func<QueuedRender, Fin<FileOutput>> Name)>(document => (Document: document,
                Name: entry => Named(entry, document, model.Name, date, () => entry.LookName(looks, activeLook, stack))));

    private Fin<FileOutput> Named(QueuedRender entry, Option<FilePath> document, string title, LocalDate date, Func<Option<string>> look) {
        return from scope in Naming.Choose(field => field.Text(entry.Label, field == NameField.Look ? look() : None, date)).Traverse(NamePart.From).As()
               from stem in Chosen(scope)
               select Output with { Stem = stem.Stem, Scope = stem.Scope };

        Fin<(Stem.Literal Stem, Seq<NamePart> Scope)> Chosen(Seq<NamePart> scope) => (Stem, scope) switch {
            (Stem.DocumentName, [var first, ..]) when !Naming.Exists(static field => field == NameField.Project) => (new Stem.Literal(first), scope.Tail),
            (Stem.DocumentName, _) => StemIn(document, title).Map(part => (new Stem.Literal(part), scope)),
            (Stem.Literal literal, _) => (literal, scope),
        };
    }

    internal Fin<NamePart> StemIn(Option<FilePath> document, string title)
        => (Stem is Stem.DocumentName name ? name with { FallbackToTitle = true } : Stem).Of(document, Conversions.Present(title));

    public IO<Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)>> Delivered(
        RhinoDoc doc, LookLibrary looks, Option<Guid> activeLook, EffectChain stack, Seq<QueuedRender> prints,
        Option<Func<FilePath, long, IO<Unit>>> onWritten = default)
        => prints.MapM(print => (from targeted in IO.lift(Fault.Unless(!Targets.IsEmpty, FinishingReason.NoActiveEntries, Folder))
                                 from plan in DeliveryPlan.For(doc, this with { ExportLut = false, ExportStMap = false }, looks, activeLook, stack, [print])
                                 from present in IO.lift(Fault.Unless(!plan.Files.IsEmpty, FinishingReason.Missing, print.Id))
                                 from files in DeliveryReading.Publish(doc, plan, onWritten)
                                 select (Print: print, Written: Fin.Succ(files.Files.Map(static file => file.Destination))))
            | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled),
                error => IO.pure((Print: print, Written: Fin.Fail<Seq<FilePath>>(error)))));

    public static CommandDefinition Command { get; } = new("DarkroomOutput", static run =>
        from queue in RenderQueue.Read(run.Document)
        from capture in (Stages.Edit(new OutputEdit(queue.Output, 0), Wording.Write(LocalText.Culture, "Files.Targets"), static edit => edit.Capture)
            with { PropertiesAt = Some(OutputEdit.Properties), Commands = OutputEdit.Commands(run.Document) }).Ask(run.Document)
        from written in RenderQueue.Of(run.Document).Write(new Commit<RenderQueue>(nameof(RenderQueue.Output), held => held with { Output = capture }))
        select written);
}

internal sealed record OutputEdit(OutputCapture Capture, int Current) {
    private sealed class CaseProperties : IShapeReader<Seq<Property<OutputEdit>>> {
        internal static CaseProperties Instance { get; } = new();

        public Seq<Property<OutputEdit>> Read<T>() where T : notnull
            => Property.Derived<T>().Map(static property => property.Under<OutputEdit>(
                static edit => edit.Target.Bind(static target => target is T held ? Some(held) : None),
                static (edit, held) => Conversions.Cast<OutputTarget>(held).Bind(target => edit.Edited(_ => target))));
    }

    private Option<OutputTarget> Target => Capture.Targets.At(Current);

    private Fin<OutputEdit> Edited(Func<OutputTarget, Option<OutputTarget>> change)
        => Target.ToFin(Fault.Of(FinishingReason.Missing, Current)).Map(change).Map(replacement => new OutputEdit(Capture with {
            Targets = Capture.Targets.Take(Current) + replacement.Map(next => next with { Recipe = Capture.Targets[Current].Recipe }).ToSeq() + Capture.Targets.Skip(Current + 1),
        }, replacement.IsSome ? Current : int.Max(Current - 1, 0)));

    public static Func<OutputEdit, Seq<Property<OutputEdit>>> Properties { get; } = static edit => [
        Property.Of(static (OutputEdit held) => held.Capture.Folder),
        Property.Of(static (OutputEdit held) => held.Capture.Stem),
        Property.Of(static (OutputEdit held) => held.Capture.Overwrite),
        Property.Of(static (OutputEdit held) => held.Capture.ExportLut),
        Property.Of(static (OutputEdit held) => held.Capture.ExportStMap),
        .. edit.Target.Map(static target => StateShape.Of(target.GetType()).Read(CaseProperties.Instance)).IfNone([]),
    ];

    private static Item<OutputTarget> Worded(OutputEdit edit, OutputTarget target)
        => target is OutputTarget.GainMap { Container: var container } ? new(Item.Of(container).Name + nameof(OutputTarget.GainMap)) : Item.Of(target);

    public static Seq<Command<OutputEdit>> Commands(RhinoDoc doc)
        => [
        new Command<OutputEdit>.Choose<OutputTarget>(static _ => OutputTarget.Offered, static (edit, target) => new OutputEdit(edit.Capture.Added(target), edit.Capture.Targets.Count)) {
            Name = "Add", Face = Worded,
        },
        new Command<OutputEdit>.Choose<int>(static edit => toSeq(Range(1, edit.Capture.Targets.Count)), static (edit, index) => edit with { Current = index - 1 }) { Name = "Target" },
        new Command<OutputEdit>.Choose<NameField>(static _ => toSeq(NameField.Items), static (edit, field) => edit with {
            Capture = edit.Capture with {
                Naming = edit.Capture.Naming.Exists(held => held == field) switch {
                    true => edit.Capture.Naming.Filter(held => held != field),
                    false => edit.Capture.Naming.Add(field),
                },
            },
        }) { Name = "Name" },
        new Command<OutputEdit>.Choose<OutputTarget>(static _ => OutputTarget.Offered,
            static (edit, kind) => edit.Edited(target => target.Retyped(kind))) { Name = "Format", Face = Worded },
        new Command<OutputEdit>.Change(static edit => edit.Edited(static _ => None)) { Name = "Remove" },
        Row.Run<OutputEdit>("Deliver", edit =>
            from workspaces in Workspace.Of(doc).Read
            from workspace in IO.lift(workspaces.Head.ToFin(Fault.Of(FinishingReason.Missing, nameof(Workspace))))
            from plan in DeliveryPlan.Of(workspace with { Queue = workspace.Queue with { Output = edit.Capture } })
            from delivered in DeliveryReading.Publish(doc, plan)
            from told in DeliveryReading.Reported(doc, delivered)
            select unit),
        Row.Run<OutputEdit>(nameof(OutputExport.Lut), _ => OutputExport.Lut.Default.Run(doc)),
        Row.Run<OutputEdit>(nameof(OutputExport.StMap), _ => new OutputExport.StMap().Run(doc)),
    ];
}
