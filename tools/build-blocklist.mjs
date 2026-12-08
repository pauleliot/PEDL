#!/usr/bin/env node
// Convertit des listes de filtres type Adblock Plus (EasyList, EasyPrivacy, liste FR)
// en listes de règles WebKit Content Blocker (JSON), découpées pour rester sous la limite par liste.
// Sortie : ios/StreamGrab/SGResources/Blocklists/blocklist-<n>.json
// Usage : node tools/build-blocklist.mjs [--max 50000] [--input fichier.txt ...]
import { writeFile, mkdir, readFile, readdir, unlink } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const outDir = join(root, 'ios/StreamGrab/SGResources/Blocklists');

const LISTS = [
  'https://easylist.to/easylist/easylist.txt',
  'https://easylist.to/easylist/easyprivacy.txt',
  'https://easylist-downloads.adblockplus.org/liste_fr.txt'
];

const args = process.argv.slice(2);
const maxIdx = args.indexOf('--max');
const MAX_PER_LIST = maxIdx >= 0 ? Number(args[maxIdx + 1]) : 50000;
const inputs = [];
for (let i = 0; i < args.length; i++) if (args[i] === '--input') inputs.push(args[++i]);

const TYPE_MAP = {
  script: ['script'], image: ['image'], stylesheet: ['style-sheet'], font: ['font'],
  media: ['media'], xmlhttprequest: ['fetch'], xhr: ['fetch'], websocket: ['websocket'],
  ping: ['ping'], subdocument: ['document'], document: ['document'], popup: ['popup'],
  other: ['other'], object: ['other']
};
const UNSUPPORTED_OPTS = new Set(['rewrite', 'redirect', 'redirect-rule', 'csp', 'removeparam', 'replace',
  'header', 'permissions', 'urltransform', 'elemhide', 'generichide', 'genericblock', 'specifichide',
  'match-case', 'sitekey', 'webrtc', 'empty', 'mp4', 'inline-script', 'inline-font', 'cname', 'all', 'badfilter']);

const escapeRe = (s) => s.replace(/[.+?${}()|[\]\\\/]/g, '\\$&');

function toUrlFilter(pattern) {
  let p = pattern;
  let prefix = '';
  let suffix = '';
  if (p.startsWith('||')) { p = p.slice(2); prefix = '^[^:]+://+([^:/]+\\.)?'; }
  else if (p.startsWith('|')) { p = p.slice(1); prefix = '^'; }
  if (p.endsWith('|')) { p = p.slice(0, -1); suffix = '$'; }
  let out = '';
  for (let i = 0; i < p.length; i++) {
    const ch = p[i];
    if (ch === '*') out += '.*';
    else if (ch === '^') out += (i === p.length - 1) ? '' : '[/:?=&]';
    else out += escapeRe(ch);
  }
  if (!out && !prefix) return null;
  // WebKit : ASCII uniquement, pas d'alternance.
  if (/[^\x20-\x7e]/.test(out)) return null;
  const re = prefix + out + suffix;
  return re.length > 0 ? re : null;
}

function parseDomains(list, sep) {
  const ifD = [], unlessD = [];
  for (const d of list.split(sep)) {
    if (!d) continue;
    if (d.startsWith('~')) unlessD.push('*' + d.slice(1).toLowerCase());
    else ifD.push('*' + d.toLowerCase());
  }
  return { ifD, unlessD };
}

function convertNetwork(line) {
  const exception = line.startsWith('@@');
  let body = exception ? line.slice(2) : line;
  if (body.startsWith('/') && body.lastIndexOf('/') > 0 && /\/(\$|$)/.test(body)) return null; // regex brute : ignoré
  let opts = '';
  const dollar = body.lastIndexOf('$');
  if (dollar > 0 && !/^\$/.test(body.slice(dollar + 1, dollar + 2))) { opts = body.slice(dollar + 1); body = body.slice(0, dollar); }
  const trigger = {};
  const types = [];
  let notTypes = false;
  if (opts) {
    for (const raw of opts.split(',')) {
      const [name, value] = raw.split('=');
      const neg = name.startsWith('~');
      const key = (neg ? name.slice(1) : name).toLowerCase();
      if (UNSUPPORTED_OPTS.has(key)) return null;
      if (key === 'third-party' || key === '3p') trigger['load-type'] = [neg ? 'first-party' : 'third-party'];
      else if (key === 'first-party' || key === '1p') trigger['load-type'] = [neg ? 'third-party' : 'first-party'];
      else if (key === 'domain') {
        const { ifD, unlessD } = parseDomains(value || '', '|');
        if (ifD.length) trigger['if-domain'] = ifD; else if (unlessD.length) trigger['unless-domain'] = unlessD;
      } else if (TYPE_MAP[key]) { if (neg) notTypes = true; else types.push(...TYPE_MAP[key]); }
      else if (key === 'important') { /* sans effet ici */ }
      else return null;
    }
  }
  if (notTypes && !types.length) return null; // "~script" seul : pas exprimable proprement
  const filter = toUrlFilter(body);
  if (!filter) return null;
  trigger['url-filter'] = filter;
  if (types.length) trigger['resource-type'] = [...new Set(types)];
  return { exception, rule: { trigger, action: { type: exception ? 'ignore-previous-rules' : 'block' } } };
}

function convert(text) {
  const blocks = [], exceptions = [], genericCss = [], domainCss = new Map();
  for (let raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith('!') || line.startsWith('[')) continue;
    const cosmetic = line.match(/^([^#]*)##(.+)$/);
    if (cosmetic) {
      const [, domains, selector] = cosmetic;
      if (selector.startsWith('+js') || /:(has|xpath|-abp|style|matches|upward|remove|min-text|watch)/.test(selector)) continue;
      if (/[^\x20-\x7e]/.test(selector)) continue;
      if (!domains) genericCss.push(selector);
      else {
        const key = domains;
        if (!domainCss.has(key)) domainCss.set(key, []);
        domainCss.get(key).push(selector);
      }
      continue;
    }
    if (line.includes('#@#') || line.includes('#?#') || line.includes('#$#') || line.includes('#%#')) continue;
    const r = convertNetwork(line);
    if (!r) continue;
    (r.exception ? exceptions : blocks).push(r.rule);
  }
  const css = [];
  for (let i = 0; i < genericCss.length; i += 200) {
    css.push({ trigger: { 'url-filter': '.*' }, action: { type: 'css-display-none', selector: genericCss.slice(i, i + 200).join(', ') } });
  }
  for (const [domains, sels] of domainCss) {
    const { ifD, unlessD } = parseDomains(domains, ',');
    const trigger = { 'url-filter': '.*' };
    if (ifD.length) trigger['if-domain'] = ifD; else if (unlessD.length) trigger['unless-domain'] = unlessD; else continue;
    css.push({ trigger, action: { type: 'css-display-none', selector: sels.join(', ') } });
  }
  return { blocks, exceptions, css };
}

async function fetchText(url) {
  const res = await fetch(url, { headers: { 'User-Agent': 'StreamGrab-blocklist-builder' } });
  if (!res.ok) throw new Error(`${url}: HTTP ${res.status}`);
  return res.text();
}

const texts = [];
if (inputs.length) for (const f of inputs) texts.push(await readFile(f, 'utf8'));
else for (const url of LISTS) {
  try { console.log('Téléchargement', url); texts.push(await fetchText(url)); }
  catch (e) { console.warn('  !', e.message); }
}
if (!texts.length) { console.error('Aucune liste disponible.'); process.exit(1); }

const { blocks, exceptions, css } = convert(texts.join('\n'));
console.log(`Règles : ${blocks.length} blocage, ${exceptions.length} exceptions, ${css.length} cosmétiques`);

// Chaque liste contient ses règles de blocage + cosmétiques puis TOUTES les exceptions
// (ignore-previous-rules ne s'applique qu'à l'intérieur d'une même liste).
const budget = Math.max(1000, MAX_PER_LIST - exceptions.length);
const all = [...blocks, ...css];
await mkdir(outDir, { recursive: true });
for (const f of await readdir(outDir)) if (/^blocklist-\d+\.json$/.test(f)) await unlink(join(outDir, f));
let n = 0;
for (let i = 0; i < all.length; i += budget) {
  n++;
  const chunk = [...all.slice(i, i + budget), ...exceptions];
  const file = join(outDir, `blocklist-${n}.json`);
  await writeFile(file, JSON.stringify(chunk));
  console.log('  ->', file.replace(root, '.'), chunk.length, 'règles');
}
console.log('OK');
