using Rasm.Imaging.Color;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class FrameSet : IDisposable {
    private Map<PlaneRole, ImageBuffer> _planes;
    private readonly Lock _gate = new();

    public PixelExtent Extent { get; }
    public ColorMetadata Color { get; }
    public ulong Revision { get; }

    private FrameSet(PixelExtent extent, Map<PlaneRole, ImageBuffer> planes, ColorMetadata color, ulong revision)
        => (Extent, _planes, Color, Revision) = (extent, planes, color, revision);

    public Map<PlaneRole, ImageBuffer> Planes {
        get {
            lock (_gate) {
                ObjectDisposedException.ThrowIf(_planes.IsEmpty, this);
                return _planes;
            }
        }
    }

    public bool IsDisposed {
        get {
            lock (_gate)
                return _planes.IsEmpty;
        }
    }

    public static Fin<FrameSet> Create(PixelExtent extent, Map<PlaneRole, ImageBuffer> planes, ColorMetadata color, Option<ulong> revision = default)
        => from nonEmpty in Fault.Unless(!planes.IsEmpty, ImagingReason.NoSamples, extent)
           from valid in planes.ToSeq().Traverse(entry => Fault.Unless(
               !entry.Value.IsDisposed && entry.Value.Extent == extent, ImagingReason.Mismatch, (entry.Key, entry.Value.Extent, extent))).As()
           select new FrameSet(extent, planes, color, revision.IfNone(ImageBuffer.NextRevision));

    public static Fin<FrameSet> Single(PlaneRole role, ImageBuffer buffer, ColorMetadata color, Option<ulong> revision = default)
        => Create(buffer.Extent, Map((role, buffer)), color, revision);

    public Option<ImageBuffer> Plane(PlaneRole role) => Planes.Find(role);

    public Fin<ImageBuffer> Required(PlaneRole role) => Plane(role).ToFin(Fault.Of(ImagingReason.Missing, role));

    public Fin<FrameSet> Clone() {
        lock (_gate) {
            return _planes.IsEmpty ? Errors.Closed : _planes.ToSeq().FoldM(Map<PlaneRole, ImageBuffer>(), static (copies, item) =>
                item.Value.Clone().Map(copy => copies.Add(item.Key, copy)).MapFail(error => {
                    Release(copies);
                    return error;
                })).As().Map(planes => new FrameSet(Extent, planes, Color, ImageBuffer.NextRevision()));
        }
    }

    public PassDigest ContentDigest() {
        lock (_gate) {
            return PassDigest.Of(hash => {
                hash.ExtentValue(Extent);
                Color.AppendDigest(hash);
                hash.Sequence(Planes.ToSeq(), static (held, plane) => {
                    plane.Key.AppendDigest(held);
                    held.Digest(plane.Value.ContentDigest());
                });
            });
        }
    }

    private static void Release(Map<PlaneRole, ImageBuffer> planes) => toSeq(planes.Values).Iter(static plane => plane.Dispose());

    public void Dispose() {
        lock (_gate) {
            Map<PlaneRole, ImageBuffer> planes = _planes;
            _planes = Map<PlaneRole, ImageBuffer>();
            Release(planes);
        }
    }
}
