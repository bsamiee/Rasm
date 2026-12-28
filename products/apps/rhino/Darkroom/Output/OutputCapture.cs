using System.ComponentModel;
using System.Text.Json.Serialization;
using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Queue;
using NodaTime;
using NodaTime.Text;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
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

    public static OutputCapture Default { get; } = new([new OutputTarget.Flat(ImageFormat.Png)], new OutputFolder.BesideDocument([]), new Stem.DocumentName(), Overwrite: false);
    public Seq<NameField> Naming { get; init; } = [NameField.View];
    public OutputConvention Numbering { get; init; } = OutputConvention.Default;
    [Description("Writes the files of each view as it renders, with nobody there to deliver them")]
    public bool Delivers { get; init; }
    public bool ExportLut { get; init; }
    public bool ExportStMap { get; init; }

    [Description("The paper of a sheet to print beside each still, and beside the first frame of a film")]
    public Option<ProofPaper> Proof { get; init; }

    [Description("What is written beside the pictures of a frame")]
    internal Seq<OutputExport> Beside
        => Conversions.Present<OutputExport>(ExportStMap, new OutputExport.StMap()).ToSeq() + Proof.Map<OutputExport>(static paper => new OutputExport.Proof(paper)).ToSeq();

    [Description("The numbering as a person writes it, by the end of a name")]
    internal static Property<OutputCapture, string> Numbers
        => Property.Of(static (OutputCapture held) => held.Numbering).Mapped(static held => held.ToValue(),
            static text => OutputConvention.From(text).MapFail(static error => Wording.Example(OutputConvention.Default.ToValue(), error)),
            Some<Func<OutputCapture, Domain<string>>>(static _ => new Domain<string>.Text(new TextRules())));

    [JsonIgnore]
    public OutputTarget Primary {
        get => Targets.Head.IfNone(Default.Targets[0]);
        init => Targets = (value with { Recipe = Primary.Recipe }).Cons(Targets.Skip(1));
    }

    [JsonIgnore]
    public FileOutput Output
        => new(Folder, Stem, Overwrite ? FileWriteMode.Overwrite : FileWriteMode.CreateNew) {
            Version = Overwrite ? new OutputVersioning.Unversioned() : new OutputVersioning.Next(),
            Convention = Numbering,
        };

    [JsonIgnore]
    public Fin<Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)>> Parts
        => Targets.Traverse(static target => target.Extension.Map(extension => (Target: target, Extension: extension))).As()
            .Map(static rows => {
                HashMap<FileExtension, int> first = toHashMap(rows.Map((row, index) => (row.Extension, index)).DistinctBy(static row => row.Extension));
                return rows.Map((row, index) => (row.Target, row.Extension, Parts: first[row.Extension] == index
                    ? Seq<NamePart>() : Seq(NamePart.Ordinal(index + 1)))).Strict();
            });

    [Description("The files of one frame: each format, and what goes beside it")]
    internal Fin<Seq<StagedFile>> Files(RenderedView print, EffectChain stack, Option<PrintResolution> resolution, Seq<string> caption, SequenceNumber moment)
        => from parts in Parts
           from pictures in parts.Traverse(part => part.Target.Staged(print, stack, part.Parts, resolution)).As()
           select pictures + Beside.Filter(export => export.Fits(print.Camera, stack, moment)).Choose(export => export.Extension.Map(extension =>
               StagedFile.Encoded(extension, stream => export.Encoded(print, stack, stream, resolution, caption), [export.Part])));

    public OutputCapture Added(OutputTarget target) => this with { Targets = Targets.Add(target with { Recipe = Guid.CreateVersion7() }) };

    private static Seq<OutputTarget> Identified(Seq<OutputTarget> targets) => targets.Map((target, index) => target.Recipe == Guid.Empty
        ? target with { Recipe = ContentKeys.Of(nameof(OutputCapture), hash => hash.Integer(index)).Id }
        : target).Strict();

    [Description("The file of the model, what it is called, and the output each view is written to")]
    public IO<(Option<FilePath> Document, string Title, Func<QueuedRender, Fin<FileOutput>> Name)> Scoped(RhinoDoc doc, LookLibrary looks, Option<Guid> activeLook,
        EffectChain docStack, Option<LocalDate> date = default, Option<FilePath> original = default)
        => from model in IO.lift(() => (File: original || doc.SavedFile, Title: doc.Name)).OnMainThread
           let name = fun((QueuedRender entry) => Named(entry, model.File, model.Title, date.IfNone(static () => DarkroomPlugIn.Today), () => entry.LookName(looks, activeLook, docStack)))
           select (model.File, model.Title, name);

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

    public static CommandDefinition Command { get; } = new("DarkroomOutput", static run =>
        from queue in ViewList.Read(run.Document)
        from capture in (Prompt.Edit(Wording.Write(LocalText.Culture, "Files.Targets"), new OutputEdit(queue.Output, 0), static edit => edit.Capture)
            with { Properties = OutputEdit.Properties, Rows = [.. OutputEdit.Commands(run.Document)] }).Ask(run.Document)
        from written in ViewList.Of(run.Document).Write(new Commit<ViewList>(nameof(ViewList.Output), held => held with { Output = capture }))
        select written);
}

internal sealed record OutputEdit(OutputCapture Capture, int Current) {
    private Option<OutputTarget> Target => Capture.Targets.At(Current);

    private Fin<OutputEdit> Edited(Func<OutputTarget, Option<OutputTarget>> change)
        => Target.ToFin(Fault.Of(FinishingReason.Missing, Current)).Map(change).Map(replacement => new OutputEdit(Capture with {
            Targets = Capture.Targets.Take(Current) + replacement.Map(next => next with { Recipe = Capture.Targets[Current].Recipe }).ToSeq() + Capture.Targets.Skip(Current + 1),
        }, replacement.IsSome ? Current : int.Max(Current - 1, 0)));

    public static Func<OutputEdit, Seq<Property<OutputEdit>>> Properties { get; } = static edit => [
        Property.Of(static (OutputEdit held) => held.Capture.Folder),
        Property.Of(static (OutputEdit held) => held.Capture.Stem),
        OutputCapture.Numbers.Under(Property.Of(static (OutputEdit held) => held.Capture)),
        Property.Of(static (OutputEdit held) => held.Capture.Overwrite),
        Property.Of(static (OutputEdit held) => held.Capture.Delivers),
        Property.Of(static (OutputEdit held) => held.Capture.ExportLut),
        Property.Of(static (OutputEdit held) => held.Capture.ExportStMap),
        Property.Of(static (OutputEdit held) => held.Capture.Proof),
        .. edit.Target.ToSeq().Bind(static target => target.Settings)
            .Map(static property => property.Under<OutputEdit>(static held => held.Target, static (held, target) => held.Edited(_ => target))),
    ];

    private static Item<OutputTarget> Worded(OutputEdit edit, OutputTarget target)
        => target switch {
            OutputTarget.Flat { Kind: var kind } => new(Item.Of(kind).Name),
            OutputTarget.GainMap { Container: var container } => new(Item.Of(container).Name + nameof(OutputTarget.GainMap)),
            OutputTarget.Exr or OutputTarget.Dng or OutputTarget.Layered => Item.Of(target),
        };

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
            from workspace in Workspace.Read(doc)
            from plan in DeliveryPlan.Of(workspace with { Queue = workspace.Queue with { Output = edit.Capture } })
            from delivered in DeliveryReading.Publish(doc, plan)
            from told in DeliveryReading.Reported(doc, delivered)
            select unit),
        Row.Run<OutputEdit>(nameof(OutputExport.Lut), _ => OutputExport.Lut.Default.Run(doc)),
        Row.Run<OutputEdit>(nameof(OutputExport.StMap), _ => new OutputExport.StMap().Run(doc)),
    ];
}
