using System.Numerics;
using Rasm.UI.Editing;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Datum(int Index, Vector2 Value);

public sealed record Nearest(Seq<Key> Plot, HashMap<Key, Datum> Data);
