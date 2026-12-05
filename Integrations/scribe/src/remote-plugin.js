import packageInfo from '../package.json' with { type: 'json' };

export const PLUGIN_SCHEMA = 'https://agent-plugins.org/schemas/1.0.0/plugin.schema.json';
export const MCP_SCHEMA = 'https://agent-plugins.org/schemas/1.0.0/mcp.schema.json';

export const httpsURL = (value, label, { mcp = false } = {}) => {
  let url;
  try { url = new URL(value); } catch { throw new Error(`${label} must be an HTTPS URL.`); }
  if (url.protocol !== 'https:' || url.username || url.password || url.hash || (mcp && (url.search || url.pathname !== '/mcp'))) {
    throw new Error(mcp ? `${label} must be the exact HTTPS /mcp endpoint, such as https://relay.example.com/mcp.` : `${label} must be an HTTPS URL.`);
  }
  return url.href;
};

const PUBLISHER = 'Cooperativ Labs';

// The relay serves its own public pages (src/site.js, src/legal.js), so a package
// built for a relay links to that relay's pages unless told otherwise.
export function listingLinks(url, { website, privacy, terms, support } = {}) {
  const origin = new URL(url).origin;
  return { website: website ?? `${origin}/`, privacy: privacy ?? `${origin}/privacy`, terms: terms ?? `${origin}/terms`, support: support ?? `${origin}/support` };
}

export function chatGPTManifest({ website, privacy, terms, support } = {}) {
  const links = Object.fromEntries(Object.entries({ websiteURL: website, privacyPolicyURL: privacy, termsOfServiceURL: terms, supportURL: support })
    .filter(([, value]) => value).map(([key, value]) => [key, httpsURL(value, key)]));
  return {
    $schema: PLUGIN_SCHEMA, name: 'scribe', version: packageInfo.version,
    description: 'Read your Scribe meeting transcripts and turn them into grounded summaries, decisions and action items.',
    author: { name: PUBLISHER, ...(website ? { url: links.websiteURL } : {}) }, ...(website ? { homepage: links.websiteURL } : {}),
    repository: 'https://github.com/cooperativ-labs/Scribe', license: 'UNLICENSED',
    keywords: ['scribe', 'transcripts', 'meetings', 'notes', 'mcp'],
    extensions: { 'com.openai': { interface: {
      displayName: 'Scribe',
      shortDescription: 'Summarize your Scribe meetings',
      longDescription: 'Ask ChatGPT about the meetings you recorded with Scribe for Mac. Find recent meetings, search transcripts by topic or speaker, and turn timestamped conversations into summaries, decisions and action items that cite when each thing was said.\n\nYour transcripts stay on your Mac. Scribe connects out to its relay, and a connection reads only the library whose owner approved it with a one-time link code from Scribe. Access is read-only: ChatGPT cannot change or delete transcripts, and recording audio is never shared. Disconnect at any time from Scribe → Settings → Assistants.\n\nRequires Scribe for Mac (free, macOS 15 or later on Apple silicon) running on the Mac that holds your transcripts.',
      developerName: PUBLISHER, category: 'Productivity', capabilities: ['Read'], ...links,
      defaultPrompt: ['Summarize my most recent Scribe meeting with decisions and action items.',
        'Search my Scribe transcripts for what we decided about the launch date.',
        'List the action items and owners from my Scribe meetings this week.'],
      brandColor: '#5B6CF9', composerIcon: './assets/icon.png', logo: './assets/logo.png',
    } } },
  };
}

