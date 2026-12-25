import { Array, Result, type Schema, SchemaIssue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const listIssues = SchemaIssue.makeFormatterStandardSchemaV1();
const refusedPaths = (read: Result.Result<unknown, Schema.SchemaError>) => Array.dedupe(listIssues(read.pipe(Result.flip, Result.getOrThrow).issue).issues.map(({ path }) => path));

// --- [EXPORTS] -------------------------------------------------------------------------

export { refusedPaths };
