import { open, url } from 'node:inspector';
import { argv, pid, stdin, stdout } from 'node:process';
import { createInterface } from 'node:readline';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACED = '--paced';

// --- [COMPOSITION] ---------------------------------------------------------------------

const endless = function* () {
    for (;;) {
        yield;
    }
};

const names = ['ada', 'grace', 'linus'];
const paced = argv.includes(PACED);
if (paced) {
    open(0, '127.0.0.1');
    stdout.write(`${url()}\n${pid}\n`);
}
const ticks = paced ? createInterface({ input: stdin }) : endless();
let value = 0;
for await (const _ of ticks) {
    const following = value + names.length;
    stdout.write(`${following}\n`);
    value += 1;
}
