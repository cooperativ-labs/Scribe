import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { constants } from 'node:fs';
import { access, readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import path from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import { createRelayApp } from '../src/relay.js';
import { fixture } from './fixture.js';

export const CALLBACK = 'https://chatgpt.com/connector_platform_oauth_redirect';
const binDir = process.env.SCRIBE_MCP_BIN_DIR || fileURLToPath(new URL('../../../Workers/ScribeMCP/.build/debug', import.meta.url));
const bin = path.resolve(binDir, 'scribe-relay-test-client');

export async function startRelay(t, root, options = {}) {
  const listener = createServer(); await new Promise(resolve => listener.listen(0, '127.0.0.1', resolve));
  t.after(() => { listener.closeAllConnections(); listener.close(); });
  const origin = `http://127.0.0.1:${listener.address().port}`;
  const relay = createRelayApp({ origin, redirectURIs: [CALLBACK], stateFile: path.join(root, 'relay/oauth.json'), ownersFile: path.join(root, 'relay/owners.json'),
    hubOptions: { pollTimeoutMs: 200, callTimeoutMs: 2000, offlineAfterMs: 1000 }, ...options });
  listener.on('request', relay.app);
  return { origin, ...relay };
}

// Exercise the same Swift client that runs inside Scribe.app.
export async function startSwiftClient(t, relayURL, root) {
  try {
    await access(bin, constants.X_OK);
  } catch (error) {
    throw new Error(`Missing executable ${bin}. Run npm run build:swift or set SCRIBE_MCP_BIN_DIR.`, { cause: error });
  }
  const credentials = path.join(root, 'state/relay.json');
  const child = spawn(bin, [relayURL, root, credentials], { env: { ...process.env, PATH: '/usr/bin:/bin' } });
  const closed = new Promise(resolve => child.once('close', resolve));
  const stop = async () => { child.kill(); await closed; };
  t.after(stop);
  let stderr = '';
  child.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  child.stdin.on('error', error => { stderr += error.message + '\n'; });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  await once(child, 'spawn');

  async function next(prefix) {
    let timer;
    const deadline = new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`Timed out waiting for ${prefix}. Swift client stderr: ${stderr}`)), 8000);
    });
    try {
      while (true) {
        const { value, done } = await Promise.race([lines.next(), deadline]);
        if (done) throw new Error(`Swift client exited while waiting for ${prefix}. Stderr: ${stderr}`);
        if (value.startsWith('error: ')) throw new Error(value.slice('error: '.length));
        if (value.startsWith(prefix)) return value.slice(prefix.length);
      }
    } finally {
      clearTimeout(timer);
    }
  }

  function command(input, prefix) {
    child.stdin.write(input + '\n');
    return next(prefix);
  }

  await next('connected');
  return {
    credentials, stop,
    linked: JSON.parse(await readFile(credentials, 'utf8')),
    linkCode: () => command('code', 'code: '),
    grants: async () => JSON.parse(await command('grants', 'grants: ')),
    revoke: id => command(id ? `revoke ${id}` : 'revoke', 'revoked'),
    unlink: () => command('unlink', 'unlinked: '),
  };
}

export async function startMac(t, relayURL, name) {
  const { root, add } = await fixture(t);
  const transcript = await add({ title: `${name} planning`, text: `${name} ships on Friday.` });
  return { transcript, ...await startSwiftClient(t, relayURL, root) };
}
