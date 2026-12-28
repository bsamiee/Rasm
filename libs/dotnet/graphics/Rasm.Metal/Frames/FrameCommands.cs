using System.ComponentModel;
using Metal;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Commands a host lends for one frame. A compute encoder takes compute alone, and a buffer takes every step")]
public readonly union FrameCommands(IMTLCommandBuffer, IMTLComputeCommandEncoder, IMTL4CommandBuffer, IMTL4ComputeCommandEncoder);
