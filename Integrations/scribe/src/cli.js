#!/usr/bin/env node
import { homedir } from 'node:os';
import path from 'node:path';
import { accessSync, constants, readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { randomBytes } from 'node:crypto';
import { installedLauncher, LocalLibrary } from './local-library.js';
import { createHTTPApp } from './http.js';
import { createRelayApp, DEFAULT_RELAY_REDIRECT_URIS } from './relay.js';
import { CHATGPT_CLIENT_METADATA } from './auth.js';

const [command = 'help'] = process.argv.slice(2);
const stateDir = process.env.SCRIBE_MCP_STATE_DIR || path.join(homedir(), 'Library/Application Support/Scribe/MCP');
const keyPath = path.join(stateDir, 'owner-key');
const redirectURIs = fallback => process.env.SCRIBE_OAUTH_REDIRECT_URIS ? JSON.parse(process.env.SCRIBE_OAUTH_REDIRECT_URIS) : fallback;
const port = fallback => {
  const value = Number(process.env.SCRIBE_MCP_PORT || process.env.PORT || fallback);
  if (!Number.isInteger(value) || value < 1 || value > 65535) throw new Error('Invalid SCRIBE_MCP_PORT.');
  return value;
};
const trustProxy = () => {
  const value = process.env.SCRIBE_TRUST_PROXY;
  if (!value) return undefined;
  if (!/^\d+$/.test(value)) throw new Error('SCRIBE_TRUST_PROXY must be the number of proxies in front of the relay.');
  return Number(value);
};
function listen(app, host, value, label) {
  const listener = app.listen(value, host, () => console.error(`${label} listening on ${host}:${value}; public resource ${process.env.SCRIBE_PUBLIC_URL.replace(/\/$/, '')}/mcp`));
  listener.on('error', () => { console.error('Scribe MCP could not bind its port. Is another instance running?'); process.exitCode = 1; });
  for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => { listener.closeAllConnections(); listener.close(); });
}
try {
  if (command === 'init') {
    mkdirSync(stateDir, { recursive: true, mode: 0o700 });
    writeFileSync(keyPath, randomBytes(32).toString('base64url') + '\n', { flag: 'wx', mode: 0o600 });
    console.error(`Owner key created at ${keyPath}. Use it only in the Scribe consent page, never in a chat. Existing keys are never overwritten.`);
  } else if (command === 'http') {
    if (!process.env.SCRIBE_PUBLIC_URL) throw new Error('Set SCRIBE_PUBLIC_URL to your HTTPS origin.');
    const helper = process.env.SCRIBE_MCP_HELPER;
    const command = helper || installedLauncher;
    try { accessSync(command, constants.X_OK); }
    catch { throw new Error('Install Scribe.app in /Applications or set SCRIBE_MCP_HELPER to an executable scribe-mcp helper.'); }
    const root = process.env.SCRIBE_TRANSCRIPTS_DIR;
    const library = new LocalLibrary({ command, env: root ? { SCRIBE_TRANSCRIPTS_DIR: root } : {} });
    const { app } = createHTTPApp(library, { origin: process.env.SCRIBE_PUBLIC_URL,
      ownerKey: readFileSync(keyPath, 'utf8').trim(), redirectURIs: redirectURIs([]), clientMetadataDocuments: [CHATGPT_CLIENT_METADATA],
      stateFile: path.join(stateDir, 'oauth-state.json') });
    listen(app, '127.0.0.1', port(8766), 'Scribe MCP');
  } else if (command === 'relay') {
    // The hosted service. It never reads a transcript folder.
    if (!process.env.SCRIBE_PUBLIC_URL) throw new Error('Set SCRIBE_PUBLIC_URL to the relay HTTPS origin.');
    const relayState = process.env.SCRIBE_RELAY_STATE_DIR;
    if (!relayState) throw new Error('Set SCRIBE_RELAY_STATE_DIR to a persistent, private directory.');
    const { app } = createRelayApp({ origin: process.env.SCRIBE_PUBLIC_URL, redirectURIs: redirectURIs(DEFAULT_RELAY_REDIRECT_URIS),
      stateFile: path.join(relayState, 'oauth-state.json'), ownersFile: path.join(relayState, 'owners.json'), trustProxy: trustProxy(),
      // Directory review: a reusable code for the synthetic demo library, and OpenAI's domain-verification token.
      reviewerCode: process.env.SCRIBE_REVIEWER_CODE || undefined, appsChallenge: process.env.OPENAI_APPS_CHALLENGE?.trim() || undefined });
    listen(app, process.env.SCRIBE_BIND_HOST || '127.0.0.1', port(8767), 'Scribe relay');
  } else if (command === 'help' || command === '--help') {
    console.log(`Scribe MCP: node cli.mjs <command>
  relay              Run the hosted relay service
  init, http         Self-hosted bridge using the Swift MCP helper
For local stdio, run Scribe.app's Contents/Helpers/scribe-mcp-launcher.
See Integrations/scribe/README.md.`);
  } else throw new Error('Unknown command. Run help for the list.');
} catch (error) { console.error(`Scribe MCP: ${error.code === 'ENOENT' ? 'Missing owner key. Run the init command first.' : error.message}`); process.exitCode = 1; }
