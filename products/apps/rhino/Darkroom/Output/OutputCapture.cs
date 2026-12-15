using Darkroom.Looks;
using Darkroom.Queue;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record OutputCapture(Seq<OutputTarget> Targets, OutputFolder Folder, Stem Stem, bool Overwrite) {
    public static OutputCapture Default { get; } = new([new OutputTarget.Png()], new OutputFolder.BesideDocument([]), new Stem.DocumentName(), Overwrite: false);

    public FileOutput Output
        => new(Folder, Stem, Overwrite switch { true => FileWriteMode.Overwrite, false => FileWriteMode.CreateNew }) { Version = new OutputVersioning.Next() };

    public Seq<(OutputTarget Target, Seq<NamePart> Parts)> Parts
        => Targets.Map((target, index) => (target, Targets.Take(index).Exists(earlier => earlier.Extension == target.Extension) switch {
            true => Seq(NamePart.Ordinal(index + 1)),
            false => Seq<NamePart>(),
        }));

    public OutputCapture Added(OutputTarget target) => this with { Targets = Targets.Add(target) };

    public Func<TakeFrame, IO<IterableNE<StagedFile>>> Files(EffectChain stack)
        => frame => Parts.MapM(part => part.Target.Staged(frame, stack, part.Parts))
            .Bind(staged => IO.lift(staged.AsIterableNE().ToFin(Fault.Of(DarkroomReason.Missing, nameof(Targets)))));

    // --- [COMMANDS]

    public static CommandDefinition Command { get; } = new("DarkroomOutput", new CommandInput.Document(static run =>
        from queue in RenderQueue.Of(run.Document).Read.Bind(static read => IO.lift(read.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(RenderQueue)))))
        from capture in new Stages<OutputEdit, OutputCapture>(new OutputEdit(queue.Output, 0), static edit => Prompt.Of(
                "Output targets", new ValueRequest<Unit>(new Domain<Unit>.Any()), (Entered<Unit> _) => IO.pure<StageStep<OutputEdit, OutputCapture>>(new StageStep<OutputEdit, OutputCapture>.Done(edit.Capture))) with {
            Options = PromptOptions.Of(OutputEdit.Properties(edit), edit, commit => IO.lift(commit.Change(edit))
                .Map(StageStep<OutputEdit, OutputCapture> (next) => new StageStep<OutputEdit, OutputCapture>.Next(next) { Undoable = false })),
            Accepts = new() { Nothing = new NothingEntry<StageStep<OutputEdit, OutputCapture>>(None, IO.pure<StageStep<OutputEdit, OutputCapture>>(new StageStep<OutputEdit, OutputCapture>.Done(edit.Capture))) },
        }) { Commands = OutputEdit.Commands }.Ask(run.Document)
        from written in RenderQueue.Of(run.Document).Write(new Commit<RenderQueue>(nameof(RenderQueue.Output), held => held with { Output = capture }))
        select written));
}

internal sealed record OutputEdit(OutputCapture Capture, int Current) {
    private Option<OutputTarget> Target => Capture.Targets.At(Current);

    internal Fin<OutputEdit> Edited(OutputTarget target)
        => Target.ToFin(Fault.Of(DarkroomReason.Missing, Current)).Map(_ => this with { Capture = Capture with { Targets = Capture.Targets.Take(Current).Add(target) + Capture.Targets.Skip(Current + 1) } });

    // --- [ROWS]

    public static Seq<Property<OutputEdit>> Properties(OutputEdit edit)
        => [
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
                OutputTarget.Bmp => Lifted<OutputTarget.Bmp>(),
                OutputTarget.Targa => Lifted<OutputTarget.Targa>(),
            }),
        ];

    public static Seq<Command<OutputEdit>> Commands { get; } = [
        new Offer<OutputEdit, OutputTarget>(static _ => OutputTarget.Offered, static (edit, target) => new OutputEdit(edit.Capture.Added(target), edit.Capture.Targets.Count)) {
            Name = "Add",
        },
        new Offer<OutputEdit, int>(static edit => toSeq(Range(1, edit.Capture.Targets.Count)), static (edit, index) => edit with { Current = index - 1 }) { Name = "Target" },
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
