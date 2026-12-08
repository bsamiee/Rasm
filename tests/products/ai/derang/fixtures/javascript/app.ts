import { open, url } from 'node:inspector';
import { argv, pid, stdin, stdout } from 'node:process';
import { createInterface } from 'node:readline';
import { Readable } from 'node:stream';

// --- [COMPOSITION] ---------------------------------------------------------------------

const names = ['ada', 'grace', 'linus'];
const paced = argv.includes('--paced');
if (paced) {
    open(0, '127.0.0.1');
    stdout.write(`${url()}\n${pid}\n`);
}
await Readable.from(paced ? createInterface({ input: stdin }) : Iterator.from({ next: () => ({ done: false, value: '' }) })).reduce((value: number) => {
    const following = value + names.length;
    stdout.write(`${following}\n`);
    return value + 1;
}, 0);
