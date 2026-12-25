import { create, createFileRegistry, type DescFile, type MessageInitShape } from '@bufbuild/protobuf';
import { FileDescriptorProtoSchema } from '@bufbuild/protobuf/wkt';
import { Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const protoFile = ({ name, ...file }: MessageInitShape<typeof FileDescriptorProtoSchema> & { readonly name: string }, ...imports: readonly DescFile[]) => {
    const registry = createFileRegistry(create(FileDescriptorProtoSchema, { name, package: 'audit', syntax: 'proto3', ...file }), (dependency) => imports.find(({ proto }) => proto.name === dependency));
    return { file: Option.getOrThrow(Option.fromUndefinedOr(registry.getFile(name))), message: (type: string) => Option.getOrThrow(Option.fromUndefinedOr(registry.getMessage(`audit.${type}`))) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { protoFile };
