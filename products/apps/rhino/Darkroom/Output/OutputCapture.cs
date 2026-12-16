using Darkroom.Looks;
using Darkroom.Queue;
using NodaTime;
using NodaTime.Text;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class NameField {
    public static readonly NameField View = new(nameof(View), static (view, _, _) => Some(view));
    public static readonly NameField Look = new(nameof(Look), static (_, look, _) => look);
    public static readonly NameField Date = new(nameof(Date), static (_, _, date) => Some(LocalDatePattern.Iso.Format(date)));

    [UseDelegateFromConstructor]
    public partial Option<string> Text(string view, Option<string> look, LocalDate date);
}

internal sealed record OutputCapture(Seq<OutputTarget> Targets, OutputFolder Folder, Stem Stem, bool Overwrite) {
    public static OutputCapture Default { get; } = new([new OutputTarget.Png()], new OutputFolder.BesideDocument([]), new Stem.DocumentName(), Overwrite: false);

    public Seq<NameField> Naming { get; init; } = [NameField.View];

    public FileOutput Output => new(Folder, Stem, Overwrite switch { true => FileWriteMode.Overwrite, false => FileWriteMode.CreateNew }) { Version = new OutputVersioning.Next() };

    public Seq<(OutputTarget Target, Seq<NamePart> Parts)> Parts
        => Targets.Map((target, index) => (target, Targets.Take(index).Exists(earlier => earlier.Extension == target.Extension) switch {
            true => Seq(NamePart.Ordinal(index + 1)),
            false => Seq<NamePart>(),
        }));

    public OutputCapture Added(OutputTarget target) => this with { Targets = Targets.Add(target) };

    public Func<TakeFrame, IO<IterableNE<StagedFile>>> Files(EffectChain stack) => frame => Staged(FramePrint.Of(frame), stack);

    public IO<Func<string, Fin<FileOutput>>> Scoped(RhinoDoc doc, EffectChain stack)
        => from look in Naming.Exists(static field => field == NameField.Look) switch {
               true => LookLibrary.Of(doc).Read.Map(found => found.Head.Bind(library => library.Matching(stack)).Map(static held => held.Name)),
               false => IO.pure(Option<string>.None),
           }
           from today in IO.lift(static () => DarkroomPlugIn.Clock.GetLocalNow().DateTime.ToLocalDateTime().Date)
           select (Func<string, Fin<FileOutput>>)(view => Naming.Choose(field => field.Text(view, look, today)).Traverse(static text => NamePart.From(text)).As().Map(scope => Output with { Scope = scope }));

    public IO<Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)>> Delivered(RhinoDoc doc, EffectChain stack, Seq<QueuedRender> prints)
        => Scoped(doc, stack).Bind(named => prints.MapM(print => IO.lift(named(print.Label))
            .Bind(output => toSeq(Range(0, print.Frames)).MapM(moment => Printed(doc, stack, output, print, moment)))
            .Map(written => (Print: print, Written: Fin.Succ(written.Flatten())))
            .Catch(static _ => true, error => IO.pure((Print: print, Written: Fin.Fail<Seq<FilePath>>(error))))));

    private IO<Seq<FilePath>> Printed(RhinoDoc doc, EffectChain stack, FileOutput output, QueuedRender print, int moment)
        => (from found in KeptFrames.Find(doc, print.Id, moment, KeptSize.Print)
            from frame in use(IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, (print.Label, moment)))))
            from kept in IO.lift(frame.Print)
            from staged in Staged(kept, stack)
            from written in RenderFrame.Published(doc, output, toSeq(staged).Map(file => file with { Parts = print.Series.Map(_ => NamePart.Ordinal(moment + 1)).ToSeq() + file.Parts }))
            select written.Map(static row => row.Path)).Bracket();

    private IO<IterableNE<StagedFile>> Staged(FramePrint print, EffectChain stack)
        => Parts.MapM(part => part.Target.Staged(print, stack, part.Parts))
            .Bind(staged => IO.lift(staged.AsIterableNE().ToFin(Fault.Of(DarkroomReason.Missing, nameof(Targets)))));

    // --- [COMMANDS]

    public static CommandDefinition Command { get; } = new("DarkroomOutput", new CommandInput.Document(static run =>
        from queue in RenderQueue.Of(run.Document).Read.Bind(static read => IO.lift(read.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(RenderQueue)))))
        from capture in new Stages<OutputEdit, OutputCapture>(new OutputEdit(queue.Output, 0), static edit => Prompt.Of(
                "Output targets", new ValueRequest<Unit>(new Domain<Unit>.Any()), _ => IO.pure<StageStep<OutputEdit, OutputCapture>>(new StageStep<OutputEdit, OutputCapture>.Done(edit.Capture))) with {
            Accepts = new() { Nothing = new NothingEntry<StageStep<OutputEdit, OutputCapture>>(None, IO.pure<StageStep<OutputEdit, OutputCapture>>(new StageStep<OutputEdit, OutputCapture>.Done(edit.Capture))) },
        }) { Properties = OutputEdit.Properties, Commands = OutputEdit.Commands }.Ask(run.Document)
        from written in RenderQueue.Of(run.Document).Write(new Commit<RenderQueue>(nameof(RenderQueue.Output), held => held with { Output = capture }))
        select written));
}

internal sealed record OutputEdit(OutputCapture Capture, int Current) {
    private Option<OutputTarget> Target => Capture.Targets.At(Current);

    internal Fin<OutputEdit> Edited(OutputTarget target)
        => Target.ToFin(Fault.Of(DarkroomReason.Missing, Current)).Map(_ => this with { Capture = Capture with { Targets = Capture.Targets.Take(Current).Add(target) + Capture.Targets.Skip(Current + 1) } });

    // --- [ROWS]

    public static Func<OutputEdit, Seq<Property<OutputEdit>>> Properties { get; } = static edit => [
        Property.Of(static (OutputEdit held) => held.Capture.Folder),
        Property.Of(static (OutputEdit held) => held.Capture.Stem),
        Property.Of(static (OutputEdit held) => held.Capture.Overwrite),
        .. edit.Target.ToSeq().Bind(static target => target switch {
            OutputTarget.Png => Lifted<OutputTarget.Png>(),
            OutputTarget.Tiff => Lifted<OutputTarget.Tiff>(),
            OutputTarget.Exr => Lifted<OutputTarget.Exr>(),
            OutputTarget.Dng => Lifted<OutputTarget.Dng>(),
            OutputTarget.Layered => Lifted<OutputTarget.Layered>(),
            OutputTarget.Jpeg => Lifted<OutputTarget.Jpeg>(),
            OutputTarget.GainMap => Lifted<OutputTarget.GainMap>(),
            OutputTarget.Bmp => Lifted<OutputTarget.Bmp>(),
            OutputTarget.Targa => Lifted<OutputTarget.Targa>(),
        }),
    ];

    public static Seq<Command<OutputEdit>> Commands { get; } = [
        new Offer<OutputEdit, OutputTarget>(static _ => OutputTarget.Offered, static (edit, target) => new OutputEdit(edit.Capture.Added(target), edit.Capture.Targets.Count)) {
            Name = "Add",
        },
        new Offer<OutputEdit, int>(static edit => toSeq(Range(1, edit.Capture.Targets.Count)), static (edit, index) => edit with { Current = index - 1 }) { Name = "Target" },
        new Offer<OutputEdit, NameField>(static _ => toSeq(NameField.Items), static (edit, field) => edit with {
            Capture = edit.Capture with {
                Naming = edit.Capture.Naming.Exists(held => held == field) switch {
                    true => edit.Capture.Naming.Filter(held => held != field),
                    false => edit.Capture.Naming.Add(field),
                },
            },
        }) { Name = "Name" },
        new Offer<OutputEdit, OutputTarget>(static _ => OutputTarget.Offered,
            static (edit, kind) => edit.Target.ToFin(Fault.Of(DarkroomReason.Missing, edit.Current)).Bind(target => edit.Edited(target.Retyped(kind)))) { Name = "Format" },
        new Update<OutputEdit>(static edit => edit.Target.ToFin(Fault.Of(DarkroomReason.Missing, edit.Current)).Map(_ => new OutputEdit(
            edit.Capture with { Targets = edit.Capture.Targets.Take(edit.Current) + edit.Capture.Targets.Skip(edit.Current + 1) }, int.Max(edit.Current - 1, 0)))) {
            Name = "Remove",
        },
    ];

    private static Seq<Property<OutputEdit>> Lifted<TCase>() where TCase : OutputTarget
        => Property.Derived<TCase>().Choose(static property => property.Open(new CaseProperty<TCase>(property)));
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed record CaseProperty<TCase>(Property<TCase> Property) : IShapeReader<Option<Property<OutputEdit>>> where TCase : OutputTarget {
    public Option<Property<OutputEdit>> Read<T>() where T : notnull
        => Conversions.Cast<Property<TCase, T>>(Property).ToOption().Map(Property<OutputEdit> (typed) => typed.Under<OutputEdit>(
            static edit => edit.Capture.Targets.At(edit.Current).Bind(static target => Optional(target as TCase)),
            static (edit, held) => edit.Edited(held)));
}
