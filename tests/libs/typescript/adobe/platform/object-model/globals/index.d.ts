interface FileConstructor {
    readonly prototype: File;
    readonly separator: string;
    new (path?: string): File;
    open(path: string): File;
}
declare const File: FileConstructor;
interface BaseFile {
    readonly exists: boolean;
}
interface File extends BaseFile {
    readonly opener: FileConstructor;
    write(text: string): boolean;
}
interface Math {
    readonly PI: number;
    abs(value: number): number;
}
declare const Math: Math;
