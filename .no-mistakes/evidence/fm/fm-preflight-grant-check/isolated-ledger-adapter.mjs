// Exercise the real exported gate CLI with its supported explicit ledger argument.
import {main} from '../.cursor/bin/ak-gate.mjs';
process.exitCode = main(process.argv.slice(2), {out: console.log, err: console.error}, process.cwd(), process.env.LAB_AK_LEDGER);
