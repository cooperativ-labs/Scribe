import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { StoreError } from './store.js';

export const installedLauncher = '/Applications/Scribe.app/Contents/Helpers/scribe-mcp-launcher';

// The self-hosted bridge delegates disk access and transcript rendering to Swift.
export class LocalLibrary {
  constructor({ command = installedLauncher, env = {} } = {}) {
    this.command = command;
    this.env = env;
  }

  list(args) {
    return this.call(args.query === undefined ? 'scribe_recent_transcripts' : 'scribe_search_transcripts', args);
  }

  get(args) {
    return this.call('scribe_get_transcript', args);
  }

  async call(name, args) {
    const client = new Client({ name: 'scribe-http-bridge', version: '0.1.0' });
    const transport = new StdioClientTransport({ command: this.command, env: this.env });
    try {
      await client.connect(transport);
      const result = await client.callTool({ name, arguments: args });
      if (result.isError) {
        const message = result.content.find(item => item.type === 'text')?.text;
        throw new StoreError(message || 'Scribe could not read the transcript library.');
      }
      return result.structuredContent;
    } finally {
      await client.close();
    }
  }
}
