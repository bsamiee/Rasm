using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Runs;
using Rasm.Editing.Values;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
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
        internal Option<(LayerKey Layer, float Exposure)> Focus { get; init; }
    }
    internal sealed record Reading(FilePath Path, Guid Request, Option<PublishedFile> Publication) : OutputProof(Path);
    internal sealed record Read(FilePath Path, Guid Request, Option<PublishedFile> Publication, Fin<Inspection> Result) : OutputProof(Path) {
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
            => Cancel(workspace.Document) >> Workspace.Write(workspace.Document, view => {
                Comparison open = view.OutputProof.Bind(static proof => proof is Comparison held ? Some(held) : None).IfNone(() =>
                    new Comparison(print.Destination, view.OutputProof.Bind(proof => proof.Locate(plan))
                        .Bind(file => file is PlannedFile.Print other && other.Identity != print.Identity ? Some(ComparedPrint.Of(other)) : None).ToSeq()));
                return view with { OutputProof = open.Toggled(ComparedPrint.Of(print)).Map<OutputProof>(static next => next) };
            });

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
               from used in QueueRun.Act(doc, new RunAct.Use(chosen.Kept))
               from moved in Change(doc, held => held with {
                   Prints = held.Prints.Map(row => row.View != current.View || row.Moment != current.Moment ? row
                       : row with { Render = row.Render == Some(chosen) ? None : row.Render || Some(replaced) }).Strict(),
               })
               select moved;
    }

    internal sealed record EarlierRender(KeptGeneration Kept, PixelExtent Extent, Option<Seq<RenderChannel>> Channels) {
        internal static IO<EarlierRender> Read(KeptGeneration kept)
            => KeptFrames.Metadata(kept, KeptSize.Print).Bind(metadata => IO.lift((
                from held in metadata
                from size in held.Region.Map(static region => region.Size) | held.Camera.Map(static camera => camera.Pixels)
                from extent in PixelExtent.Validated(size.Width, size.Height).ToOption()
                select new EarlierRender(kept, extent, held.Channels)).ToFin(Fault.Of(FinishingReason.NoEarlierRender, kept.Entry))));
    }

    internal sealed record ComparedPrint(Guid View, SequenceNumber Moment, Guid Recipe) {
        internal Option<EarlierRender> Render { get; init; }
        internal Option<Guid> Look { get; init; }

        internal static ComparedPrint Of(PlannedFile.Print print) => new(print.View, print.Moment, print.Output.Recipe);

        internal PlannedFile.Print Shown(PlannedFile.Print print)
            => Render.Map(earlier => print with {
                Source = earlier.Kept,
                Extent = Some(earlier.Extent),
                Channels = earlier.Channels,
                Receipt = None,
                Resolution = print.Resolution with {
                    PerInch = print.Resolution.PerInch * print.Extent.Map(current => (double)earlier.Extent.Width / current.Width).IfNone(1d),
                },
            }).IfNone(print);

        internal Fin<EffectChain> Grade(Workspace workspace, DeliveryPlan plan, PlannedFile.Print print)
            => Look.Filter(_ => print.Output.UsesGrade).Match(Some: look => workspace.Looks.Resolve(Some(look), plan.Stack), None: () => plan.Grade(print));
    }

    internal sealed record PublishedFile(Guid Plan, FileIdentity File, FolderPath Folder, FileReceipt Receipt) {
        internal Option<PlannedFile> Locate(DeliveryPlan plan, FilePath path) => plan.Key == Plan
            ? plan.Files.Find(file => file.Identity == File && file.Destination == path && file.Receipt == Some(Receipt))
            : None;

        internal IO<Unit> Confirm(FilePath path) => new FolderAddress(Folder, Owner: FolderOwner.Caller).Use(IO.lift(static () => DarkroomPlugIn.Now),
            store => store.Run(Receipt.Confirm()).Bind(found => IO.lift(Fault.Unless(found, StorageReason.Contended, path))));
    }

    internal closed record SheetSource {
        internal sealed record Picture : SheetSource;
        internal sealed record Exr(int Part, Option<string> Layer, Seq<string> Channels) : SheetSource;
        internal sealed record Document(int Layer, Seq<string> Path, bool Mask = false) : SheetSource;
    }

    internal sealed record Detail(SheetSource Sheet, Option<string> Channel = default, float Exposure = 0f);
    internal sealed record Sheet(SheetSource Source, string Label, IO<PixelFrame> Image, Option<DisplayMapping> Mapping = default) {
        internal Seq<(string Name, IO<PixelFrame> Image)> Components { get; init; }
        internal Option<ExrPlane> Plane { get; init; }
        internal Option<PixelExtent> Extent => Plane.Bind(static plane => plane.DisplayExtent);
        internal bool Deep => Plane.Exists(static plane => plane.Deep);
    }
    internal sealed record Inspection(FileStamp Stamp, Option<CameraView> Camera, Option<PrintResolution> Resolution, Seq<Sheet> Sheets) {
        internal Option<PixelExtent> Extent => Sheets.Choose(static sheet => sheet.Extent).Distinct().Strict() is [var only] ? Some(only) : None;
    }

    private sealed class Inspector {
        private readonly Lock _gate = new();
        private CancellationTokenSource? _active;

        internal CancellationTokenSource Start() {
            CancellationTokenSource next = new();
            lock (_gate) {
                _active?.Cancel();
                _active = next;
            }

            return next;
        }

        internal void Finish(CancellationTokenSource finished) {
            lock (_gate) {
                _active = ReferenceEquals(_active, finished) ? null : _active;
                finished.Dispose();
            }
        }

        internal void Cancel() {
            lock (_gate) _active?.Cancel();
        }
    }

    internal sealed record FileStamp(Option<(ulong VolumeId, ulong FileId)> Identity, long Length, DateTime Changed) {
        internal static IO<FileStamp> Read(FilePath path) => from identity in FilePublication.Identity(path, follow: true)
                                                             from metadata in IO.lift(() => new FileInfo(path.To()))
                                                             from result in IO.lift(() => new FileStamp(identity, metadata.Length, metadata.LastWriteTimeUtc))
                                                             select result;

        internal IO<Unit> Check(FilePath path)
            => Read(path).Bind(current => IO.lift(Fault.Unless(current == this, StorageReason.Contended, path)));

        internal IO<T> Held<T>(FilePath path, IO<T> read)
            => Check(path) >> read.Bind(value => Check(path).Map(_ => value));
    }

    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();
    private static readonly ConditionalWeakTable<RhinoDoc, Inspector> s_inspectors = [];

    internal Option<PlannedFile> Locate(DeliveryPlan plan) => this switch {
        Planned planned => plan.Files.Find(file => file.Identity == planned.File),
        Reading reading => reading.Publication.Bind(publication => publication.Locate(plan, Path)),
        Read read => read.Publication.Bind(publication => publication.Locate(plan, Path)),
        Comparison comparison => comparison.Shown(plan).Head.Map(static shown => (PlannedFile)shown.Print),
    };

    internal static IO<Unit> Open(Workspace workspace, FilePath path) => Inspect(workspace, path);

    internal static IO<Unit> Open(Workspace workspace, DeliveryPlan plan, PlannedFile file)
        => file.Receipt.Map(receipt => Inspect(workspace, file.Destination, Some(new PublishedFile(plan.Key, file.Identity, plan.Folder, receipt))))
            .IfNone(unitIO);

    internal static IO<Unit> Retry(Workspace workspace, Read proof) => Inspect(workspace, proof.Path, proof.Publication);

    private static IO<Unit> Inspect(Workspace workspace, FilePath path, Option<PublishedFile> publication = default)
        => IO.lift(() => s_inspectors.GetOrCreateValue(workspace.Document)).Bind(inspector =>
            IO.lift(() => inspector.Start()).Bind(source => {
                Reading pending = new(path, Guid.CreateVersion7(), publication);
                Option<Read> prior = workspace.View.OutputProof.Bind(proof => proof is Read opened && opened.Path == path && opened.Publication == publication
                    ? Some(opened) : None);
                IO<Unit> inspection = ReadFile(workspace.Document, pending, prior, LocalText.Culture, source.Token);
                return IO.lift(() => ignore(Session.StartAsync(inspection, nameof(OutputProof)).ContinueWith(
                    _ => inspector.Finish(source), CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default)));
            }).Uninterrupted);

    private static IO<Unit> ReadFile(RhinoDoc doc, Reading pending, Option<Read> prior, CultureInfo culture, CancellationToken token)
        => from announced in Workspace.Write(doc, view => token.IsCancellationRequested ? view : view with { OutputProof = Some<OutputProof>(pending) })
           from started in Session.Detached(IO.liftVAsync(async scope => {
               using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, scope.Token);
               return await ReadInspection(pending.Path, pending.Publication, culture).RunAsync(linked.Token).ConfigureAwait(false);
           }))
           from result in IO.liftAsync(() => started).Uninterrupted
           let focus = from next in result.ToOption()
                       from previous in prior
                       from saved in previous.Result.ToOption()
                       where saved.Stamp == next.Stamp
                       from held in previous.Focus
                       where next.Sheets.Exists(sheet => sheet.Source == held.Sheet && held.Channel.ForAll(channel =>
                           sheet.Components.Exists(component => string.Equals(component.Name, channel, StringComparison.Ordinal))))
                       select held
           from adopted in Workspace.Write(doc, view => view.OutputProof == Some<OutputProof>(pending) ? view with {
               OutputProof = Conversions.Present<OutputProof>(!token.IsCancellationRequested,
                   new Read(pending.Path, pending.Request, pending.Publication, result) { Focus = focus }),
           } : view)
           select unit;

    private static IO<Inspection> ReadInspection(FilePath path, Option<PublishedFile> published, CultureInfo culture)
        => from stamp in FileStamp.Read(path)
           from accepted in published.Traverse(receipt => receipt.Confirm(path)).As()
           from metadata in Rasm.Imaging.Files.ImageFile.Metadata(path.To())
           let camera = metadata.Fields.Find(nameof(CameraView)).Bind(text =>
               s_camera.Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text))).ToOption())
           let units = metadata.Fields.Find(nameof(Rhino.Render.RenderSettings.ImageUnitSystem)).Bind(static text =>
               Enum.TryParse(text, out UnitSystem held) ? Some(held) : None)
           from sheets in ProofImages.Read(path, metadata.Fields.ContainsKey(nameof(OutputExport.StMap)), culture)
           from stable in stamp.Check(path)
           select new Inspection(stamp, camera, metadata.Density.Map(density => new PrintResolution(density, units.IfNone(UnitSystem.Inches))),
               sheets.Map(sheet => sheet with {
                   Image = stamp.Held(path, sheet.Image),
                   Components = sheet.Components.Map(component => (component.Name, stamp.Held(path, component.Image))).Strict(),
               }).Strict());

    internal static IO<Unit> Cancel(RhinoDoc doc)
        => IO.lift(() => {
            _ = s_inspectors.TryGetValue(doc, out Inspector? inspector);
            inspector?.Cancel();
        });

    internal static IO<Unit> Select(Workspace workspace, DeliveryPlan plan, PlannedFile file, bool inspectWritten = true)
        => (inspectWritten && file.Receipt.IsSome,
            workspace.View.OutputProof.Exists(proof => (proof is Reading or Read { Result.IsSucc: true }) && proof.Locate(plan) == Some(file))) switch {
                (true, true) => unitIO,
                (true, false) => Open(workspace, plan, file),
                _ => Cancel(workspace.Document) >> Plan(workspace, file),
            };

    internal static IO<Unit> Plan(Workspace workspace, PlannedFile file, Option<(LayerKey Layer, float Exposure)> focus = default)
        => Workspace.Write(workspace.Document, view => view.OutputProof == workspace.View.OutputProof ? view with {
            OutputProof = Some<OutputProof>(new Planned(file.Destination, file.Identity) { Focus = focus }),
        } : view);

    internal static IO<Unit> SetFocus(RhinoDoc doc, Read proof, Func<Option<Detail>, Option<Detail>> change)
        => Workspace.Write(doc, view => view.OutputProof.Map(current => current is Read live && live.Request == proof.Request
            ? live with { Focus = change(live.Focus) } : current).Map(next => view with { OutputProof = Some(next) }).IfNone(view));

    internal static IO<Unit> Close(RhinoDoc doc)
        => Cancel(doc) >> Workspace.Write(doc, static view => view with { OutputProof = None });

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
