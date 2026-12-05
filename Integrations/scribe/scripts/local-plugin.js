import { chmod, cp, mkdir, rm, stat } from 'node:fs/promises';
import path from 'node:path';

// The local plugin: one directory that Claude Code, Codex / the ChatGPT desktop app and
// Cursor each install as it is. Every harness reads its own manifest and server config:
//
//   .claude-plugin/plugin.json  Claude Code, whose server is .mcp.json
//   .codex-plugin/plugin.json   Codex and ChatGPT desktop, whose server is mcp.json
//   .cursor-plugin/plugin.json  Cursor, whose server is .cursor-plugin/mcp.json
//
// Those files are checked in under local-plugin-template/ and copied as they are;
// Scripts/embed-assistant-connector.sh copies the same ones into Scribe.app. Their servers
// run `scribe-mcp-launcher`, which finds Scribe.app at every start and execs its read-only
// helper, so the tree holds no server code.

const LAUNCHER = 'scribe-mcp-launcher';
const TEMPLATE = 'local-plugin-template';
// Everything in the template except marketplace.json, which sits above the plugin.
const TEMPLATE_FILES = ['.claude-plugin/plugin.json', '.codex-plugin/plugin.json', '.cursor-plugin/plugin.json',
  '.cursor-plugin/mcp.json', '.mcp.json', 'mcp.json'];

// Writes the plugin to `plugin`, replacing whatever was there.
export async function writeLocalPlugin({ root, plugin, launcher }) {
  const info = launcher && await stat(launcher).catch(() => null);
  if (!info?.isFile() || !(info.mode & 0o111)) throw new Error(`--launcher is required and must be an executable file: ${launcher}`);
  await rm(plugin, { recursive: true, force: true }); // never keep files from an earlier package
  await mkdir(path.join(plugin, 'assets'), { recursive: true });
  for (const name of TEMPLATE_FILES) await cp(path.join(root, TEMPLATE, name), path.join(plugin, name));
  for (const name of ['skills', 'ui']) await cp(path.join(root, name), path.join(plugin, name), { recursive: true });
  // One icon serves as the server icon, the composer icon and the logo.
  await cp(path.join(root, 'assets/icon.png'), path.join(plugin, 'assets/icon.png'));
  await cp(launcher, path.join(plugin, LAUNCHER));
  await chmod(path.join(plugin, LAUNCHER), 0o755);
  return plugin;
}

// Writes the Claude Code marketplace that lists the plugin at <marketplace>/plugins/scribe.
export async function writeLocalMarketplace({ root, marketplace }) {
  await cp(path.join(root, TEMPLATE, 'marketplace.json'), path.join(marketplace, '.claude-plugin/marketplace.json'));
}
