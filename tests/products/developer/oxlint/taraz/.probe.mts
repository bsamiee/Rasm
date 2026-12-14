import { RuleTester } from 'oxlint/plugins-dev';
import plugin from 'oxlint-plugin-taraz';
import fs from 'node:fs';
const [,, parserPath, mode, only] = process.argv;
const { parseSync } = await import(parserPath);
const file = new URL('./rules.test.ts', import.meta.url).pathname;
const text = fs.readFileSync(file, 'utf8');
const ast = parseSync('a.ts', text, { range: true }).program;
const decl = ast.body.flatMap((s) => s.type === 'VariableDeclaration' ? s.declarations : []).find((d) => d.id.name === 'CASES');
const key = (p) => p.key.name ?? p.key.value;
const get = (o, k) => o.properties.find((p) => key(p) === k);
const src = (n) => text.slice(n.start, n.end);
const ev = (n) => (0, eval)('(' + src(n) + ')');
const run = (name, kase) => { let err; RuleTester.describe = (_, f) => f(); RuleTester.it = (_, f) => { try { f(); } catch (e) { err ??= e; } }; RuleTester.it.only = RuleTester.it;
  new RuleTester({ languageOptions: { sourceType: 'module', parserOptions: { lang: 'ts' } } }).run(name, plugin.rules[name], { valid: [], invalid: [kase] }); return err; };
const valid = (name, code, options) => { let err; RuleTester.describe = (_, f) => f(); RuleTester.it = (_, f) => { try { f(); } catch (e) { err ??= e; } };
  new RuleTester({ languageOptions: { sourceType: 'module', parserOptions: { lang: 'ts' } } }).run(name, plugin.rules[name], { valid: [{ code, ...(options && { options }) }], invalid: [] }); return err; };
const lit = (s) => '`' + s.replaceAll('\\', '\\\\').replaceAll('`', '\\`').replaceAll('${', '\\${').replaceAll('\n', '\\n').replaceAll('\r', '\\r') + '`';
const edits = [];
const suggested = (name, code, options, errors, at) => { const e = run(name, { code, output: null, errors: errors.map((x, i) => i === at ? { ...x, suggestions: [{ messageId: x.messageId, output: '@@none' }] } : { messageId: x.messageId, line: x.line }), ...(options && { options }) }); return e && e.expected === '@@none' ? e.actual : undefined; };
for (const rule of decl.init.properties) {
  const name = key(rule); if (only && !only.split(',').includes(name)) continue;
  for (const c of get(rule.value, 'invalid').value.elements) {
    const code = ev(get(c, 'code').value); const options = get(c, 'options') ? ev(get(c, 'options').value) : undefined;
    const errs = get(c, 'errors').value.elements.map((e) => e.elements);
    const errors = errs.map(([m, l, s]) => ({ messageId: ev(m), line: ev(l), ...(s && { suggestions: ev(s) }) }));
    const held = get(c, 'output') ? ev(get(c, 'output').value) : null;
    if (held === null) errs.forEach((e, i) => { if (e.length > 2) return; const out = suggested(name, code, options, errors, i); if (typeof out === 'string') { console.log('?? ' + name + '\n  in : ' + code.replaceAll('\n', '\\n') + '\n  sug: ' + out.replaceAll('\n', '\\n')); if (mode === 'write') edits.push([e[1].end, e[1].end, ', [{ messageId: ' + src(e[0]) + ', output: ' + lit(out) + ' }]']); } });
    let output = held; let e = run(name, { code, output, errors, ...(options && { options }) });
    if (!e) { if (mode === 'all' && output !== null) console.log('OK', name); continue; }
    const probe = run(name, { code, output: '@@none', errors, ...(options && { options }) });
    const bare = errors.map(({ messageId, line }) => ({ messageId, line }));
    let sug = null;
    if (probe && typeof probe.actual === 'string' && probe.expected === '@@none') output = probe.actual; else if (/fix/i.test(probe?.message ?? '')) output = null;
    e = run(name, { code, output, errors, ...(options && { options }) });
    const after = output === null ? undefined : valid(name, output, options);
    const rest = after === undefined ? '' : String(after.message).split('\n')[0].slice(0, 200);
    console.log('## ' + name + '\n  in : ' + code.replaceAll('\n', '\\n') + '\n  out: ' + (output ?? '(none)').replaceAll('\n', '\\n') + (rest ? '\n  again: ' + rest : '') + (e ? '\n  ERR: ' + e.message.slice(0, 500) : ''));
    if (mode === 'write' && !e) { const p = get(c, 'output'); if (output === null) { if (p) edits.push([p.start, p.end, '']); } else if (p) edits.push([p.value.start, p.value.end, lit(output)]); else { const at = get(c, 'code').end; edits.push([at, at, ', output: ' + lit(output)]); } }
  }
}
if (mode === 'write') { let t = text; for (const [a, b, s] of edits.toSorted((x, y) => y[0] - x[0])) t = t.slice(0, a) + s + t.slice(b); fs.writeFileSync(file, t); console.log('wrote', edits.length); }
