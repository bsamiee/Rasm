using System.Globalization;
using System.Runtime.CompilerServices;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Pictures;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Controls.Images;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Output.Proofs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ComparisonLayout {
    public static readonly ComparisonLayout SideBySide = new("Files.Proof.SideBySide", None);
    public static readonly ComparisonLayout Wipe = new("Files.Proof.Wipe", Some("Files.Proof.WipeHint"));
    public static readonly ComparisonLayout Difference = new("Files.Proof.Difference", Some("Files.Proof.DifferenceHint"));

    public string Caption { get; }
    public Option<string> Hint { get; }
}

internal closed record OutputProof(FilePath Path) {
    internal sealed record Planned(FilePath Path, FileIdentity File) : OutputProof(Path) {
        internal Option<Detail> Focus { get; init; }
    }
    internal sealed record Reading(FilePath Path, Guid Request, Option<PublishedFile> Publication) : OutputProof(Path);
    internal sealed record Read(Reading File, Fin<Inspection> Result) : OutputProof(File.Path) {
        internal Option<Detail> Focus { get; init; }
    }

    internal sealed record Comparison(FilePath Path, Seq<ComparedPrint> Prints) : OutputProof(Path) {
        internal const int Most = 4;

        internal UnitPoint At { get; init; } = UnitPoint.Center;
        internal bool Enlarged { get; init; }
        internal ComparisonLayout Layout { get; init; } = ComparisonLayout.SideBySide;
        internal Seq<Fraction> Dividers { get; init; }
        internal float Gain { get; init; } = 1f;

        internal Seq<Fraction> Divided(int count)
            => Dividers.Count == count - 1 ? Dividers : toSeq(Range(1, count - 1)).Map(index => Fraction.Create((float)index / count)).Strict();

        internal Seq<(ComparedPrint Version, PlannedFile.Print Current, PlannedFile.Print Print)> Shown(DeliveryPlan plan)
            => Prints.Choose(version => toSeq(plan.Files.OfType<PlannedFile.Print>()).Find(print => ComparedPrint.Of(print) == version with { Render = None, Look = None })
                .Map(print => (version, print, version.Shown(print)))).Strict();

        internal Option<Comparison> Toggled(ComparedPrint version)
            => Prints.Exists(held => held == version)
                ? Some(this with { Prints = Prints.Filter(held => held != version).Strict() }).Filter(static next => !next.Prints.IsEmpty)
                : this with { Prints = Prints.Skip(int.Max(0, Prints.Count - Most + 1)).Add(version).Strict() };

        internal static IO<Unit> Toggle(Workspace workspace, DeliveryPlan plan, PlannedFile.Print print)
            => Workspace.Write(workspace.Document, view => {
                Comparison open = view.OutputProof.Bind(static proof => proof is Comparison held ? Some(held) : None).IfNone(() =>
                    new Comparison(print.Destination, view.OutputProof.Bind(proof => proof.Locate(plan))
                        .Bind(file => file is PlannedFile.Print other && other.Identity != print.Identity ? Some(ComparedPrint.Of(other)) : None).ToSeq()));
                return view with { OutputProof = open.Toggled(ComparedPrint.Of(print)).Map<OutputProof>(static next => next) };
            }) >> Cancel(workspace.Document);

        internal static IO<Unit> Change(RhinoDoc doc, Func<Comparison, Option<Comparison>> change)
            => Workspace.Write(doc, view => view with {
                OutputProof = view.OutputProof.Bind(proof => proof is Comparison held ? change(held).Map<OutputProof>(static next => next) : Some(proof)),
            });

        internal static IO<Unit> AddEarlier(RhinoDoc doc, ComparedPrint version, PlannedFile.Print print)
            => from pair in KeptFrames.Pair(print.View, print.Moment.To(), Some(print.Source))
               from kept in IO.lift(pair.Previous.ToFin(Fault.Of(FinishingReason.NoEarlierRender, print.View)))
               from render in EarlierRender.Read(kept)
               from added in Change(doc, held => held.Toggled(version with { Render = Some(render) }))
               select added;

        internal static IO<Unit> Use(RhinoDoc doc, PlannedFile.Print current, EarlierRender chosen)
            => from replaced in EarlierRender.Read(current.Source)
               from used in QueueRun.Use(doc, chosen.Kept)
               from moved in Change(doc, held => held with {
                   Prints = held.Prints.Map(row => row.View != current.View || row.Moment != current.Moment ? row
                       : row with { Render = row.Render == Some(chosen) ? None : row.Render || Some(replaced) }).Strict(),
               })
               select moved;
    }

    internal sealed record EarlierRender(KeptGeneration Kept, PixelExtent Extent, Seq<RenderChannel> Channels) {
        internal static IO<EarlierRender> Read(KeptGeneration kept)
            => KeptFrames.Metadata(kept, KeptSize.Print).Bind(archive => IO.lift((
                from held in archive
                from extent in PixelExtent.Validated(held.Window.Width, held.Window.Height).ToOption()
                select new EarlierRender(kept, extent, FrameSource.ChannelsFor(held.Guides))).ToFin(Fault.Of(FinishingReason.NoEarlierRender, kept.Entry))));
    }

    internal sealed record ComparedPrint(Guid View, SequenceNumber Moment, Guid Recipe) {
        internal Option<EarlierRender> Render { get; init; }
        internal Option<Guid> Look { get; init; }

        internal static ComparedPrint Of(PlannedFile.Print print) => new(print.View, print.Moment, print.Output.Recipe);

        internal PlannedFile.Print Shown(PlannedFile.Print print)
            => Render.Map(earlier => print with {
                Source = earlier.Kept,
                Extent = Some(earlier.Extent),
                Channels = Some(earlier.Channels),
                Receipt = None,
                Resolution = print.Resolution with {
                    PerInch = print.Resolution.PerInch * print.Extent.Map(current => (double)earlier.Extent.Width / current.Width).IfNone(1d),
                },
            }).IfNone(print);

        internal Fin<EffectChain> Grade(Workspace workspace, DeliveryPlan plan, PlannedFile.Print print)
            => Look.Filter(_ => print.Output.UsesGrade).Match(Some: look => workspace.Looks.Resolve(Some(look), workspace.Stack), None: () => plan.Grade(print));
    }

    internal sealed record PublishedFile(Guid Plan, FileIdentity File, FolderPath Folder, FileReceipt Receipt) {
        internal Option<PlannedFile> Locate(DeliveryPlan plan, FilePath path) => plan.Key == Plan
            ? plan.Files.Find(file => file.Identity == File && file.Destination == path && file.Receipt == Some(Receipt))
            : None;

        internal IO<Unit> Confirm(FilePath path)
            => DeliveryJournals.Standing(Folder, [Receipt]).Bind(standing => IO.lift(Fault.Unless(!standing.IsEmpty, StorageReason.Contended, path)));
    }

    internal sealed record Detail(Key Sheet, Option<string> Channel = default, float Exposure = 0f);
    internal sealed record Sheet(Key Key, string Label, Func<Option<Detail>, ItemPicture.Live> Picture) {
        internal Option<DisplayMapping> Mapping { get; init; }
        internal Seq<string> Channels { get; init; }
        internal Option<PixelExtent> Extent { get; init; }
        internal bool Deep { get; init; }
        internal Option<string> Lead { get; init; }
        internal Option<string> Note { get; init; }
        internal bool Omitted { get; init; }
        internal Seq<Command<Sheet>> Actions { get; init; }
    }
    internal sealed record Inspection(FileStamp Stamp, FileMetadata Metadata, Option<CameraView> Camera, Option<PrintResolution> Resolution, Seq<Sheet> Sheets) {
        internal Option<PixelExtent> Extent => Sheets.Choose(static sheet => sheet.Extent).Distinct().Strict() is [var only] ? Some(only) : None;
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Ref<Option<Owned<ForkIO<Unit>>>>> s_readings = [];

    internal Option<PlannedFile> Locate(DeliveryPlan plan) => this switch {
        Planned planned => plan.Files.Find(file => file.Identity == planned.File),
        Reading reading => reading.Publication.Bind(publication => publication.Locate(plan, Path)),
        Read { File: var file } => file.Locate(plan),
        Comparison comparison => comparison.Shown(plan).Head.Map(static shown => (PlannedFile)shown.Print),
    };

    // --- [READING]

    internal static IO<Unit> Open(Workspace workspace, DeliveryPlan plan, PlannedFile file)
        => file.Receipt.Map(receipt => Open(workspace, file.Destination, new PublishedFile(plan.Key, file.Identity, plan.Folder, receipt))).IfNone(unitIO);

    internal static IO<Unit> Open(Workspace workspace, FilePath path, Option<PublishedFile> publication = default) {
        Option<(FileStamp Stamp, Detail Focus)> shown = workspace.View.OutputProof.Bind(static proof => proof is Read { Result: var result, Focus: var focus }
            ? result.ToOption().Bind(file => focus.Map(held => (file.Stamp, held))) : None);
        CultureInfo culture = LocalText.Culture;
        return IO.lift(() => new Reading(path, Guid.CreateVersion7(), publication)).Bind(file =>
            Scopes.Replace(Work(workspace.Document), Scopes.Forked(Inspected(workspace.Document, file, shown, culture))).Scoped(Some(PictureCache.Of(workspace.Document).Lifetime)).Map(unit));
    }

    internal static IO<Unit> Cancel(RhinoDoc doc) => Scopes.Clear(Work(doc));

    private static Ref<Option<Owned<ForkIO<Unit>>>> Work(RhinoDoc doc) => s_readings.GetValue(doc, static _ => Ref(Option<Owned<ForkIO<Unit>>>.None));

    private static IO<Unit> Inspected(RhinoDoc doc, Reading file, Option<(FileStamp Stamp, Detail Focus)> shown, CultureInfo culture) {
        return (from announced in Workspace.Write(doc, view => view with { OutputProof = Some<OutputProof>(file) })
                from result in FileStamp.Of(file.Path).Bind(stamp => stamp.Held(file.Path, Inspected(file, stamp, culture))).Map(static read => Fin.Succ(read))
                    | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Inspection>(error)))
                let focus = shown.Filter(held => result.ToOption().Exists(read => read.Stamp == held.Stamp)).Map(static held => held.Focus)
                from adopted in Adopted(new Read(file, result) { Focus = focus })
                select unit)
            .Ensuring(outcome => when(outcome.IsFail, Adopted(None)));

        IO<Unit> Adopted(Option<OutputProof> next)
            => Workspace.Write(doc, view => view.OutputProof == Some<OutputProof>(file) ? view with { OutputProof = next } : view);
    }

    private static IO<Inspection> Inspected(Reading file, FileStamp stamp, CultureInfo culture)
        => from accepted in file.Publication.Traverse(published => published.Confirm(file.Path)).As()
           from metadata in PictureFile.Metadata(file.Path.To())
           from sheets in ProofImages.Read(file, stamp, metadata.Fields.ContainsKey(nameof(OutputExport.StMap)), culture)
           let camera = metadata.Fields.Find(nameof(CameraView)).Bind(static text => RhinoJson.Decoded<CameraView>(nameof(CameraView), text).ToOption())
           let units = metadata.Fields.Find(nameof(Rhino.Render.RenderSettings.ImageUnitSystem)).Bind(static text =>
               Enum.TryParse(text, out UnitSystem held) ? Some(held) : None)
           select new Inspection(stamp, metadata, camera, metadata.Density.Map(density => new PrintResolution(density, units.IfNone(UnitSystem.Inches))), sheets);

    // --- [CHOICE]

    internal static IO<Unit> Select(Workspace workspace, DeliveryPlan plan, PlannedFile file, bool inspectWritten = true)
        => (inspectWritten && file.Receipt.IsSome,
            workspace.View.OutputProof.Exists(proof => (proof is Reading or Read { Result.IsSucc: true }) && proof.Locate(plan) == Some(file))) switch {
                (true, true) => unitIO,
                (true, false) => Open(workspace, plan, file),
                _ => Show(workspace, new Planned(file.Destination, file.Identity)) >> Cancel(workspace.Document),
            };

    internal static IO<Unit> Show(Workspace workspace, OutputProof proof)
        => Workspace.Write(workspace.Document, view => view.OutputProof == workspace.View.OutputProof ? view with { OutputProof = Some(proof) } : view);

    internal static IO<Unit> Close(RhinoDoc doc)
        => Workspace.Write(doc, static view => view with { OutputProof = None }) >> Cancel(doc);

    internal static IO<Unit> Back(Func<Func<WorkspaceView, WorkspaceView>, IO<Unit>> write)
        => write(static view => view with {
            OutputProof = view.OutputProof.Bind(static proof => proof switch {
                Planned { Focus.IsSome: true } plan => Some<OutputProof>(plan with { Focus = None }),
                Read { Focus.IsSome: true } opened => Some<OutputProof>(opened with { Focus = None }),
                Comparison { Enlarged: true } comparison => Some<OutputProof>(comparison with { Enlarged = false }),
                Planned or Read or Reading or Comparison => None,
            })
        });
}
