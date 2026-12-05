import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { Router } from 'express';
import { createZip } from './plugin-zip.js';
import { chatGPTManifest, listingLinks, MCP_SCHEMA } from './remote-plugin.js';

const codexPath = '/plugins/scribe-codex.zip';
const claudePath = '/plugins/scribe-claude-code.zip';
const skillPath = 'skills/scribe-transcripts/SKILL.md';
const json = value => JSON.stringify(value, null, 2) + '\n';
const read = path => readFile(new URL('../' + path, import.meta.url));
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');

export async function buildMarketplaceRelease(origin) {
  const endpoint = new URL('/mcp', origin).href;
  const manifest = chatGPTManifest(listingLinks(endpoint));
  const { name, version, description, author, homepage, repository, license, keywords } = manifest;
  const [skill, icon, logo] = await Promise.all([read(skillPath), read('assets/icon.png'), read('assets/logo.png')]);
  const codex = createZip([
    ['scribe/plugin.json', json(manifest)],
    ['scribe/mcp.json', json({ $schema: MCP_SCHEMA, mcpServers: { scribe: { type: 'streamable-http', url: endpoint } } })],
    ['scribe/' + skillPath, skill],
    ['scribe/assets/icon.png', icon],
    ['scribe/assets/logo.png', logo],
  ]);
  const claude = createZip([
    ['.claude-plugin/plugin.json', json({ name, version, description, author, homepage, repository, license, keywords })],
    ['.mcp.json', json({ mcpServers: { scribe: { type: 'http', url: endpoint } } })],
    [skillPath, skill],
  ]);
  const index = {
    name: 'Scribe',
    version,
    mcp_url: endpoint,
    codex: { plugin_package: new URL(codexPath, origin).href, plugin_package_sha256: sha256(codex) },
    claude: { claude_code: { plugin_package: new URL(claudePath, origin).href, plugin_package_sha256: sha256(claude) } },
  };
  return { index, codex, claude };
}

export function createMarketplaceRouter(origin) {
  const router = Router();
  let release;
  const send = (path, type, select) => router.get(path, async (_req, res) => {
    release ??= buildMarketplaceRelease(origin).catch(error => {
      release = undefined;
      throw error;
    });
    const body = select(await release);
    res.set('Cache-Control', 'public, max-age=300').type(type).send(body);
  });
  send('/plugins/index.json', 'application/json', release => release.index);
  send(codexPath, 'application/zip', release => release.codex);
  send(claudePath, 'application/zip', release => release.claude);
  return router;
}
