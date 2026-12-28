namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MetalReason : IFaultReason {
    public static readonly MetalReason Missing = new("missing");
    public static readonly MetalReason Refused = new("refused by Metal");
    public static readonly MetalReason Invalid = new("invalid operation inputs");
    public static readonly MetalReason Unsupported = new("unsupported operation");
    public static readonly MetalReason Mismatch = new("mismatched extent");
    public static readonly MetalReason Oversize = new("over device texture limit");
    public static readonly MetalReason Failed = new("from command buffer");
    public static readonly MetalReason NoDenoiser = new("needs a denoiser, and this renderer was given none");
    public static readonly MetalReason Diverged = new("numerical solution diverged");
    public static readonly MetalReason OutOfMemory = new("out of memory");
    public static readonly MetalReason Overflow = new("over kernel stack depth");
    public static readonly MetalReason Timeout = new("over GPU watchdog budget");
    public static readonly MetalReason Interrupted = new("interrupted by other work on the GPU, and can run again");
    public static readonly MetalReason Stalled = new("still holding the GPU, which the end of this process may not free");
    public static readonly MetalReason Interrupted = new("interrupted by other work on the GPU, and can run again");

    public string Message { get; }
}
