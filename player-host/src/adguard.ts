import { app } from 'electron';
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

interface RawRule {
  trigger?: {
    'url-filter'?: string;
    'resource-type'?: string[];
    'load-type'?: string[];
    'if-domain'?: string[];
  };
  action?: {
    type?: string;
    selector?: string;
  };
}

interface NetworkRule {
  regex: RegExp;
  thirdPartyOnly: boolean;
  resourceTypes: Set<string> | null;
  ifDomains: string[] | null;
  isAllow: boolean;
}

interface CosmeticRule {
  ifDomains: string[] | null;
  selector: string;
}

const IMA_STUB_HOSTS = ['sonyliv.com', 'zee5.com', 'fancode.com'];

export class AdGuardEngine {
  private readonly blockRules: NetworkRule[] = [];
  private readonly allowRules: NetworkRule[] = [];
  private readonly cosmeticRules: CosmeticRule[] = [];
  readonly scriptlets: string | null;
  readonly imaStub: string | null;

  constructor() {
    this.scriptlets = loadFirstText([
      join(app.getAppPath(), 'vendor', 'AdGuard', 'adguard-scriptlets.js'),
      join(app.getAppPath(), '..', 'Resources', 'AdGuard', 'adguard-scriptlets.js'),
    ]);
    this.imaStub = loadFirstText([
      join(app.getAppPath(), 'vendor', 'SonyLIV', 'google-ima3.js'),
      join(app.getAppPath(), '..', 'Resources', 'SonyLIV', 'google-ima3.js'),
    ]);

    const rawJSON = loadFirstText([
      join(homedir(), 'Library', 'Application Support', 'Streamy', 'adguard-rules.json'),
      join(app.getAppPath(), 'vendor', 'AdGuard', 'adguard-rules.json'),
      join(app.getAppPath(), '..', 'Resources', 'AdGuard', 'adguard-rules.json'),
    ]);
    if (rawJSON) this.parseRules(rawJSON);
  }

  private parseRules(rawJSON: string): void {
    let parsed: unknown;
    try {
      parsed = JSON.parse(rawJSON);
    } catch {
      return;
    }
    if (!Array.isArray(parsed)) return;

    for (const entry of parsed as RawRule[]) {
      const trigger = entry?.trigger;
      const action = entry?.action;
      if (!trigger || !action?.type) continue;

      if (action.type === 'css-display-none' && typeof action.selector === 'string') {
        this.cosmeticRules.push({
          ifDomains: normalizeDomains(trigger['if-domain']),
          selector: action.selector,
        });
        continue;
      }

      if (action.type !== 'block' && action.type !== 'ignore-previous-rules') continue;
      if (typeof trigger['url-filter'] !== 'string') continue;

      let regex: RegExp;
      try {
        regex = new RegExp(trigger['url-filter'], 'i');
      } catch {
        continue;
      }

      const rule: NetworkRule = {
        regex,
        thirdPartyOnly: Array.isArray(trigger['load-type']) && trigger['load-type'].includes('third-party'),
        resourceTypes: Array.isArray(trigger['resource-type']) ? new Set(trigger['resource-type']) : null,
        ifDomains: normalizeDomains(trigger['if-domain']),
        isAllow: action.type === 'ignore-previous-rules',
      };
      if (rule.isAllow) this.allowRules.push(rule);
      else this.blockRules.push(rule);
    }
  }

  shouldBlock(url: string, pageURL: string | null, resourceType: string): boolean {
    if (resourceType === 'mainFrame') return false;

    const reqHost = extractHost(url);
    const pageHost = pageURL ? extractHost(pageURL) : null;
    const isThirdParty = reqHost !== null && pageHost !== null && !sameSite(reqHost, pageHost);
    const mappedType = mapElectronResourceType(resourceType);

    for (const rule of this.allowRules) {
      if (matchesRule(rule, url, pageHost, isThirdParty, mappedType)) return false;
    }
    for (const rule of this.blockRules) {
      if (matchesRule(rule, url, pageHost, isThirdParty, mappedType)) return true;
    }
    return false;
  }

  cosmeticCSSForHost(hostname: string): string {
    const host = hostname.toLowerCase();
    const selectors: string[] = [];
    for (const rule of this.cosmeticRules) {
      if (!rule.ifDomains || matchesAnyDomain(host, rule.ifDomains)) {
        selectors.push(rule.selector);
      }
    }
    if (selectors.length === 0) return '';
    return `${selectors.join(', ')} { display: none !important; }`;
  }

  payloadForHost(hostname: string): { scriptlets: string | null; imaStub: string | null; css: string } {
    const host = hostname.toLowerCase();
    const needsIMA = IMA_STUB_HOSTS.some((d) => host === d || host.endsWith(`.${d}`));
    return {
      scriptlets: this.scriptlets,
      imaStub: needsIMA ? this.imaStub : null,
      css: this.cosmeticCSSForHost(host),
    };
  }
}

function loadFirstText(candidates: string[]): string | null {
  for (const candidate of candidates) {
    try {
      return readFileSync(candidate, 'utf8');
    } catch {
      /* try next */
    }
  }
  return null;
}

function normalizeDomains(domains: string[] | undefined): string[] | null {
  if (!Array.isArray(domains) || domains.length === 0) return null;
  return domains.map((d) => d.replace(/^\*/, '').toLowerCase());
}

function matchesAnyDomain(host: string, domains: string[]): boolean {
  for (const d of domains) {
    if (host === d || host.endsWith(`.${d}`)) return true;
  }
  return false;
}

function matchesRule(
  rule: NetworkRule,
  url: string,
  pageHost: string | null,
  isThirdParty: boolean,
  mappedType: string,
): boolean {
  if (rule.thirdPartyOnly && !isThirdParty) return false;
  if (rule.resourceTypes && !rule.resourceTypes.has(mappedType)) return false;
  if (rule.ifDomains && (!pageHost || !matchesAnyDomain(pageHost, rule.ifDomains))) return false;
  return rule.regex.test(url);
}

function mapElectronResourceType(type: string): string {
  switch (type) {
    case 'script': return 'script';
    case 'stylesheet': return 'style-sheet';
    case 'image': return 'image';
    case 'media': return 'media';
    case 'subFrame': return 'document';
    case 'xhr':
    case 'fetch': return 'raw';
    default: return 'raw';
  }
}

function extractHost(raw: string): string | null {
  try {
    return new URL(raw).hostname.toLowerCase();
  } catch {
    return null;
  }
}

function sameSite(a: string, b: string): boolean {
  if (a === b) return true;
  const rootA = a.split('.').slice(-2).join('.');
  const rootB = b.split('.').slice(-2).join('.');
  return rootA === rootB;
}
