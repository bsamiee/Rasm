internal import Denoising
internal import Meshes

// --- [VALUES] --------------------------------------------------------------------------

public let denoisingDigest: UInt64 = interfaceDigestForDenoising

public let meshSize = MemoryLayout<mesh_body>.size
public let reachSize = MemoryLayout<denoising_reach>.size
