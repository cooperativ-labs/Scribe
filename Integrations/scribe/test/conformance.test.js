import { test } from 'node:test';
import assert from 'node:assert/strict';
import { accessSync, constants } from 'node:fs';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { createScribeServer } from '../src/server.js';
import { LocalLibrary } from '../src/local-library.js';
import { fixture, swiftBinDir } from './fixture.js';

const helper = path.join(swiftBinDir, 'scribe-mcp');
const launcher = path.join(swiftBinDir, 'scribe-mcp-launcher');
for (const binary of [helper, launcher]) {
  try { accessSync(binary, constants.X_OK); }
  catch { throw new Error(`Missing executable ${binary}. Run npm run build:swift or set SCRIBE_MCP_BIN_DIR.`); }
}

test('Swift stdio and Node HTTP publish the same transcript catalog and retrieve the same data', async t => {
  const { root, add } = await fixture(t);
  const { id } = await add({ text: 'Ship the project on Friday. 😀 '.repeat(100) });
  const env = { SCRIBE_TRANSCRIPTS_DIR: root, SCRIBE_MCP_HELPER: helper, PATH: '/usr/bin:/bin' };
  const swift = new Client({ name: 'conformance', version: '1' });
  t.after(() => swift.close());
  await swift.connect(new StdioClientTransport({ command: launcher, env }));

  const library = new LocalLibrary({ command: launcher, env });
  const server = createScribeServer(library, { profile: { id: 'conformance' } });
  const http = new Client({ name: 'conformance', version: '1' });
  const [httpTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  t.after(async () => { await http.close(); await server.close(); });
  await server.connect(serverTransport);
  await http.connect(httpTransport);

  const localTools = (await swift.listTools()).tools;
  const remoteTools = (await http.listTools()).tools;
  assert.equal(localTools.length, 5);
  assert.deepEqual(remoteTools.filter(tool => !tool._meta['openai/profile']).map(({ execution, ...tool }) => {
    assert.deepEqual(execution, { taskSupport: 'forbidden' });
    assert.deepEqual(tool._meta.securitySchemes, [{ type: 'oauth2', scopes: ['transcripts.read'] }]);
    return { ...tool, _meta: { ...tool._meta, securitySchemes: [{ type: 'noauth' }] } };
  }), localTools);
  assert.equal(remoteTools.find(tool => tool.name === 'scribe_profile')._meta['openai/profile'], true);
  // The loopback transport passes objects directly, so omit undefined fields as HTTP does.
  assert.deepEqual(JSON.parse(JSON.stringify(await http.listPrompts())), await swift.listPrompts());
  assert.deepEqual(JSON.parse(JSON.stringify(await http.listResources())), await swift.listResources());
  const resource = await swift.readResource({ uri: 'ui://scribe/transcripts-v1.html' });
  assert.match(resource.contents[0].text, /ui\/initialize/);

  for (const [name, args] of [
    ['scribe_recent_transcripts', { after: '2026-09-20T11:00:00+01:00' }],
    ['scribe_search_transcripts', { query: '  Friday  ' }],
    ['search', { query: 'Friday' }],
    ['fetch', { id }],
    ['scribe_get_transcript', { id, max_chars: 1000, revision: 1 }],
  ]) {
    const request = { name, arguments: args };
    const local = await swift.callTool(request);
    const remote = await http.callTool(request);
    assert.ok(local.structuredContent, local.content[0]?.text);
    assert.deepEqual(remote.structuredContent, local.structuredContent);
    assert.deepEqual(JSON.parse(local.content[0].text), local.structuredContent);
  }

  for (const request of [
    { name: 'scribe_recent_transcripts', arguments: { limit: 51 } },
    { name: 'scribe_search_transcripts', arguments: { query: '   ' } },
    { name: 'scribe_get_transcript', arguments: { id, revision: 2 } },
  ]) {
    assert.equal((await http.callTool(request)).isError, true);
    assert.equal((await swift.callTool(request)).isError, true);
  }
});

// The helper answers requests already written when a client closes stdin.
test('Swift helper answers requests written before stdin closes', async t => {
  const { root, add } = await fixture(t); await add();
  const requests = [{ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 't', version: '1' } } },
    { jsonrpc: '2.0', method: 'notifications/initialized' },
    { jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: 'scribe_recent_transcripts', arguments: {} } },
    { jsonrpc: '2.0', id: 3, method: 'tools/list' }].map(message => JSON.stringify(message)).join('\n') + '\n';
  const answers = (command, args, env) => {
    const { status, stdout } = spawnSync(command, args, { input: requests, env, encoding: 'utf8', timeout: 20_000 });
    assert.equal(status, 0);
    return stdout.trim().split('\n').map(line => JSON.parse(line).id).sort();
  };
  assert.deepEqual(answers(launcher, [], { SCRIBE_TRANSCRIPTS_DIR: root, SCRIBE_MCP_HELPER: helper, PATH: '/usr/bin:/bin' }), [1, 2, 3]);
});

test('launcher explains a missing helper in one line', () => {
  const { status, stdout, stderr } = spawnSync(launcher, [], { input: '', env: { SCRIBE_MCP_HELPER: '/nonexistent/scribe-mcp' }, encoding: 'utf8' });
  assert.notEqual(status, 0); assert.equal(stdout, '');
  assert.match(stderr, /^scribe-mcp-launcher: .+\n$/);
});
