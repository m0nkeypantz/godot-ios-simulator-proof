// Keep the compiled game and simulator captures private even on a public standard runner.
import { createCipheriv, createDecipheriv, randomBytes } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const [mode, source, destination] = process.argv.slice(2);
const secret = process.env.BUNDLE_KEY ?? '';
if (!['seal', 'open'].includes(mode) || !source || !destination || !/^[0-9a-f]{64}$/i.test(secret)) {
  throw new Error('Usage: set BUNDLE_KEY to a random 32-byte hex key, then run seal|open SOURCE DESTINATION.');
}
const key = Buffer.from(secret, 'hex');
const input = readFileSync(source);
let output;
if (mode === 'seal') {
  const nonce = randomBytes(12);
  const cipher = createCipheriv('aes-256-gcm', key, nonce);
  const ciphertext = Buffer.concat([cipher.update(input), cipher.final()]);
  output = Buffer.concat([nonce, cipher.getAuthTag(), ciphertext]);
} else {
  const decipher = createDecipheriv('aes-256-gcm', key, input.subarray(0, 12));
  decipher.setAuthTag(input.subarray(12, 28));
  output = Buffer.concat([decipher.update(input.subarray(28)), decipher.final()]);
}
writeFileSync(destination, output, {mode: 0o600});
