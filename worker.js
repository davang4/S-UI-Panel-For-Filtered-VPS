// sui-sub worker: fixed workers.dev endpoint for the s-ui VPN.
// GET /sub/<uuid-or-name>          -> base64 vless subscription for that user
// GET /sub/<secret>/<uuid-or-name> -> same, when a SUB_SECRET worker
//                     variable is set (see below). From KV key sub:<uuid>
//                     or sub:<name>; s-ui builds the panel subscription
//                     link from the client NAME, so sync.py publishes both
//                     keys for every client.
//                     sing-box official apps (UA contains "sing-box"/"sfa") instead
//                     get a full sing-box JSON profile built from the same link,
//                     because SFA remote profiles need JSON, not a base64 blob.
// SUB_SECRET: plain client names are guessable, so without a secret
// anyone who knows this worker's address can try common names (admin,
// test, ...) and download a working VPN config. When the SUB_SECRET
// variable is set, only /sub/<secret>/<id> works. The installer
// generates the secret, deploys it as a worker variable, and writes it
// into the panel's subURI, so panel links carry it automatically.
// Existing installs without SUB_SECRET deliberately keep working rather
// than failing closed and breaking every subscription on upgrade; that
// leaves the guessable-name tradeoff above until they set a secret.
// GET /health      -> plain "ok"
// scheduled        -> optional external alert monitor (see below)
// GET /geoip-ir.srs -> the geoip-ir rule-set, served from this worker
//                     (fetched from GitHub once, cached on the edge —
//                     see serveCachedSrs). The file is public data (Iran
//                     IP ranges), so this path needs no secret.
// GET /geosite-ir.srs -> the known panel category-ir rule-set, likewise
//                     cached and served by this worker.
// Any other path   -> reverse-proxy to the s-ui panel's current quick-tunnel
//                     hostname (KV key panel:host, written by sync.py on the VPS).
//                     The panel itself enforces its secret webPath and returns
//                     404 for every path outside it, so the panel stays hidden.
// KV values are written by sync.py on the VPS whenever the tunnel hostname,
// the panel hostname, the client set, or the panel routing changes. This
// worker never sees the VPS IP. Panel routing lives in KV panel:subjson:
// sync.py reads every routing setting in the panel (`subJsonExt`, the
// `subJson` template, and the core config — `config` route/dns before
// s-ui 1.7.0, base config plus routing tables from 1.7.0) and the
// worker merges
// them into the sing-box profile, translating s-ui's "proxy" outbound tag
// to the client's real outbound tag. Panel rules naming an outbound the
// profile does not have are dropped, so a bad panel rule can never break
// the profile for every client.
function isPlainObject(value) {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

// KV tunnel hosts are written by sync.py, but a corrupt or tampered value
// must never turn the panel proxy (or monitor) into a fetch to an arbitrary
// host, port, or URL. Quick tunnels are one DNS label under this suffix.
function normalizeTrycloudflareHost(value) {
  if (typeof value !== "string") return null;
  const host = value.trim().toLowerCase();
  return /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.trycloudflare\.com$/.test(host)
    ? host : null;
}

// Panel rules use s-ui's outbound tags ("proxy" for the VPN, "direct",
// legacy "block"/"dns"); our profile names the VPN outbound after the
// client, so translate those tags when merging panel rules in.
function translatePanelTags(value, name) {
  if (Array.isArray(value)) return value.map((v) => translatePanelTags(v, name));
  if (value && typeof value === "object") {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      if ((k === "outbound" || k === "detour" || k === "download_detour") && v === "proxy") out[k] = name;
      else if (k === "final" && v === "proxy") out[k] = name;
      else if (k === "outbound" && (v === "block" || v === "dns")) continue; // handled by translatePanelRule
      else out[k] = translatePanelTags(v, name);
    }
    return out;
  }
  return value;
}

function translatePanelRule(rule, name) {
  if (!rule || typeof rule !== "object" || Array.isArray(rule)) return null;
  // A panel rule naming an outbound the profile does not have (a
  // server-side tag from the core config, a typo) would make sing-box
  // reject the whole profile — drop it instead of breaking every
  // client. Rules without an outbound (action-only: sniff, reject,
  // hijack-dns) pass through unchanged.
  if (typeof rule.outbound === "string"
      && !["proxy", "direct", "block", "dns"].includes(rule.outbound)) return null;
  const r = translatePanelTags(rule, name);
  if (rule.outbound === "block") r.action = "reject";
  if (rule.outbound === "dns") r.action = "hijack-dns";
  return r;
}

// One malformed panel rule-set (null, untagged, no URL, or naming an HTTP
// client / detour this profile does not have) would make sing-box reject
// the whole profile, so drop just that entry; rules referencing it are
// then dropped by the defined-set check below.
function validRuleSet(rs) {
  if (!isPlainObject(rs) || typeof rs.tag !== "string" || !rs.tag) return false;
  if (rs.http_client !== undefined
      && !["proxy-http", "direct-http"].includes(rs.http_client)) return false;
  if (rs.download_detour !== undefined
      && !["proxy", "direct"].includes(rs.download_detour)) return false;
  if (rs.type === "remote") return typeof rs.url === "string" && /^https?:\/\//.test(rs.url);
  if (rs.type === "inline") {
    return Array.isArray(rs.rules) && rs.rules.length > 0 && rs.rules.every(isPlainObject);
  }
  if (rs.type === "local") return typeof rs.path === "string" && !!rs.path;
  return false;
}

// Logical rules nest sub-rules; an undefined rule-set or unknown outbound
// anywhere in the tree breaks the profile just as a top-level one would.
function panelRuleRefsValid(value, defined, name) {
  if (Array.isArray(value)) return value.every((v) => panelRuleRefsValid(v, defined, name));
  if (!isPlainObject(value)) return true;
  for (const [k, v] of Object.entries(value)) {
    if (k === "rule_set") {
      const refs = Array.isArray(v) ? v : [v];
      if (!refs.every((t) => typeof t === "string" && defined.has(t))) return false;
    } else if (k === "outbound") {
      if (v !== name && v !== "direct") return false;
    } else if (!panelRuleRefsValid(v, defined, name)) return false;
  }
  return true;
}


// --- Leak guards (docs/LEAKS_AND_UPDATES.md) ---------------------------
// Explicit panel rules for named destinations still apply, direct ones
// included. What a panel template may no longer do is leak globally:
// a direct final, a catch-all / network-only / inverted / /0 direct
// rule, a kernel bypass, a local resolve action, or DNS that is not
// provably proxied. A stock server-side template line must not turn a
// VPN profile into a direct profile with a VPN icon.
const DESTINATION_KEYS = [
  "domain", "domain_suffix", "domain_keyword", "rule_set",
  "process_name", "process_path", "package_name",
];

function hasValues(value) {
  return Array.isArray(value) ? value.length > 0
    : typeof value === "string" ? !!value : value !== undefined && value !== null;
}

function valuesOf(rule, key) {
  return !hasValues(rule[key]) ? [] : Array.isArray(rule[key]) ? rule[key] : [rule[key]];
}

// A /0 is only the bluntest catch-all: 0.0.0.0/1 + 128.0.0.0/1 is the
// whole IPv4 internet too, and ".com" is most of the web by name.
function narrowCidr(value) {
  if (typeof value !== "string") return false;
  const m = value.match(/^([^/]+)(?:\/(\d+))?$/);
  if (!m) return false;
  if (m[2] === undefined) return true; // one address
  const bits = Number(m[2]);
  return m[1].includes(":") ? bits >= 16 && bits <= 128 : bits >= 8 && bits <= 32;
}

function narrowSuffix(value) {
  if (typeof value !== "string") return false;
  const v = value.toLowerCase().replace(/^\./, "");
  return v === "ir" || v === "local"
    || (v.includes(".") && v.split(".").every(Boolean));
}

function destinationConstrained(rule, directSafeSets = new Set()) {
  if (!isPlainObject(rule) || rule.invert === true) return false;
  if (rule.type === "logical") {
    if (!Array.isArray(rule.rules) || !rule.rules.length) return false;
    // AND needs one real constraint; OR is only as narrow as its
    // widest branch, so every branch must be constrained.
    return rule.mode === "or"
      ? rule.rules.every((r) => destinationConstrained(r, directSafeSets))
      : rule.mode === "and"
        && rule.rules.some((r) => destinationConstrained(r, directSafeSets));
  }
  // Regexes cannot be proved narrow ("." and "x|.*" are catch-alls),
  // and geosite/geoip fields no longer exist in current sing-box.
  if (["domain_regex", "package_name_regex", "geosite", "geoip"]
      .some((k) => hasValues(rule[k]))) return false;
  if (!valuesOf(rule, "ip_cidr").every(narrowCidr)) return false;
  if (!valuesOf(rule, "domain_suffix").every(narrowSuffix)) return false;
  if (!valuesOf(rule, "domain_keyword")
      .every((v) => typeof v === "string" && v.length >= 4)) return false;
  if (!valuesOf(rule, "rule_set").every((t) => directSafeSets.has(t))) return false;
  return DESTINATION_KEYS.some((k) => hasValues(rule[k]))
    || rule.ip_is_private === true || hasValues(rule.ip_cidr);
}

// Rule-sets a direct/reject rule may name. Built-ins cannot be replaced;
// a remote set is the operator's explicit list (the Worker cannot fetch
// and inspect it per profile); an inline set is right here, so a
// catch-all hiding in one is refused; a local file on the phone is
// unknowable. Sets not in this list may still route to the proxy.
function directSafeRuleSets(ruleSets) {
  const safe = new Set();
  for (const rs of ruleSets || []) {
    if (!isPlainObject(rs)) continue;
    if (rs.tag === "site-ir" || rs.tag === "geoip-ir" || rs.type === "remote"
        || (rs.type === "inline" && Array.isArray(rs.rules) && rs.rules.length
            && rs.rules.every((r) => destinationConstrained(r)))) safe.add(rs.tag);
  }
  return safe;
}

function panelRuleLeakSafe(rule, directSafeSets, nested = false) {
  if (!isPlainObject(rule)) return false;
  if (![undefined, "default", "logical"].includes(rule.type)) return false;
  if (hasValues(rule.geosite) || hasValues(rule.geoip)) return false;
  if (rule.type === "logical") {
    if (!["and", "or"].includes(rule.mode) || !Array.isArray(rule.rules)
        || !rule.rules.length
        || !rule.rules.every((r) => panelRuleLeakSafe(r, directSafeSets, true))) return false;
  } else if (rule.rules !== undefined) return false;
  if (nested) return rule.action === undefined && rule.outbound === undefined;
  // Whitelist, not a denylist: bypass (kernel), resolve (local lookup),
  // route-options (destination override), a redundant panel hijack-dns
  // and anything unknown are all refused. The built-in sniff/hijack
  // already ran. A reject must name a destination too, so a stock
  // template cannot block all UDP/QUIC/STUN and break calls.
  if (rule.action === "sniff") {
    return rule.outbound === undefined && rule.override_destination !== true;
  }
  if (rule.action === "reject") {
    return rule.outbound === undefined
      && destinationConstrained(rule, directSafeSets);
  }
  if (rule.action !== undefined && rule.action !== "route") return false;
  if (typeof rule.outbound !== "string" || !rule.outbound) return false;
  return rule.outbound !== "direct"
    || destinationConstrained(rule, directSafeSets);
}

// A local-resolver DNS rule is allowed only for Iranian names: the
// built-in/panel Iran sets, or .ir domains themselves.
function iranConstrained(rule, iranSets = new Set(["site-ir"])) {
  if (!isPlainObject(rule) || rule.invert === true) return false;
  if (rule.type === "logical") {
    if (!Array.isArray(rule.rules) || !rule.rules.length) return false;
    return rule.mode === "or"
      ? rule.rules.every((r) => iranConstrained(r, iranSets))
      : rule.mode === "and" && rule.rules.some((r) => iranConstrained(r, iranSets));
  }
  // Matchers in one rule are OR-ed: every destination matcher present
  // must itself be Iranian, or a site-ir rule with a foreign suffix
  // beside it would resolve that suffix locally too.
  const matchers = ["domain", "domain_suffix", "domain_keyword",
    "domain_regex", "rule_set", "geosite", "geoip", "ip_cidr"]
    .filter((k) => hasValues(rule[k]));
  if (!matchers.length || rule.ip_is_private !== undefined) return false;
  return matchers.every((key) => {
    const values = Array.isArray(rule[key]) ? rule[key] : [rule[key]];
    if (key === "rule_set") {
      return values.every((t) => iranSets.has(t));
    }
    if (key === "domain" || key === "domain_suffix") {
      // Bare "ir" as a suffix would also match names merely ending in
      // those letters; only the .ir namespace itself is Iranian.
      return values.every((v) => typeof v === "string"
        && ((key === "domain" && v.toLowerCase() === "ir")
            || v.toLowerCase() === ".ir" || v.toLowerCase().endsWith(".ir")));
    }
    return false;
  });
}

// Panel DNS, accepted only when provably leak-safe; null keeps the
// built-in DNS. The panel's core config DNS is server-side DNS, so a
// typed section is not evidence it belongs on a phone: every non-local
// server must detour through the proxy, the final server must be
// proxied, a local server may be referenced only by Iran-constrained
// rules, and fake-IP / client_subnet (ECS) are not accepted. Returns
// the normalised DNS plus a local bootstrap resolver tag — the tunnel
// hostname must resolve before any proxy exists, so the bootstrap
// resolver is never the proxied one.
function safePanelDns(rawDns, name, definedRuleSets, wantedResolver, iranSets) {
  if (!isPlainObject(rawDns) || !Array.isArray(rawDns.servers)
      || !rawDns.servers.length || rawDns.client_subnet !== undefined
      || rawDns.fakeip !== undefined) return null;
  const dns = translatePanelTags(rawDns, name);
  const byTag = new Map();
  for (const server of dns.servers) {
    if (!isPlainObject(server) || typeof server.tag !== "string" || !server.tag
        || server.tag === "proxy" || byTag.has(server.tag)
        || typeof server.type !== "string"
        || server.client_subnet !== undefined) return null;
    const proxied = server.detour === name;
    const local = server.type === "local"
      && (server.detour === undefined || server.detour === "direct");
    if (!["https", "tls", "tcp", "udp", "quic", "h3"].includes(server.type)
        && !local) return null;
    if (!proxied && !local) return null;
    // A proxied resolver must be an IP literal: a hostname would need a
    // resolver of its own (a local leak of that name at best, a bootstrap
    // loop at worst), and a missing server would make sing-box reject
    // the whole profile. The built-in DoH covers both cases.
    if (proxied && !(typeof server.server === "string"
        && (/^(\d{1,3}\.){3}\d{1,3}$/.test(server.server)
            || /^[0-9a-f:]+$/i.test(server.server) && server.server.includes(":")))) return null;
    delete server.domain_resolver;
    if (local) delete server.server;
    byTag.set(server.tag, { server, proxied, local });
  }
  const proxiedTags = [...byTag].filter(([, v]) => v.proxied).map(([t]) => t);
  if (!proxiedTags.length) return null;
  if (dns.rules !== undefined && !Array.isArray(dns.rules)) return null;
  for (const rule of dns.rules || []) {
    if (!isPlainObject(rule) || rule.client_subnet !== undefined) return null;
    if (rule.action !== undefined
        && !["route", "reject", "predefined"].includes(rule.action)) return null;
    // A DNS rule naming an undefined rule-set rejects the whole profile.
    const refs = [];
    (function collect(v) {
      if (Array.isArray(v)) return v.forEach(collect);
      if (!isPlainObject(v)) return;
      for (const [k, x] of Object.entries(v)) {
        if (k === "rule_set") refs.push(...(Array.isArray(x) ? x : [x]));
        else collect(x);
      }
    })(rule);
    if (!refs.every((t) => definedRuleSets.has(t))) return null;
    if (JSON.stringify(rule).includes('"client_subnet"')) return null;
    // A per-rule strategy could quietly undo ipv4_only; an outbound
    // matcher naming a server-side tag can reject the profile.
    delete rule.strategy; delete rule.disable_cache;
    if (rule.outbound !== undefined
        && !valuesOf(rule, "outbound").every((t) => [name, "direct", "any"].includes(t))) return null;
    // A catch-all reject/predefined would break every lookup.
    if (["reject", "predefined"].includes(rule.action)
        && !Object.keys(rule).some((k) => !["action", "server", "rcode", "answer",
             "ns", "extra", "type", "mode", "invert"].includes(k))) return null;
    if (rule.server !== undefined) {
      const target = byTag.get(rule.server);
      if (!target) return null;
      if (target.local && !iranConstrained(rule, iranSets)) return null;
    } else if (rule.action === undefined || rule.action === "route") {
      return null;
    }
  }
  if (dns.final !== undefined && !proxiedTags.includes(dns.final)) return null;
  dns.final = dns.final || proxiedTags[0];
  dns.strategy = "ipv4_only";
  dns.reverse_mapping = true;
  delete dns.disable_cache; delete dns.independent_cache;
  let bootstrap = [...byTag].find(([, v]) => v.local)?.[0];
  if (!bootstrap) {
    bootstrap = byTag.has("local") ? "bootstrap-local" : "local";
    if (byTag.has(bootstrap)) return null;
    dns.servers.push({ tag: bootstrap, type: "local", detour: "direct" });
  }
  const resolver = byTag.get(wantedResolver)?.local ? wantedResolver : bootstrap;
  return { dns, resolver };
}

// One rule list, with or without panel rules, so the order can never
// drift: sniff first (without it `protocol: dns` and domain rules have
// nothing to match on a TUN), DNS hijacked by protocol or port 53,
// multicast rejected, Iran and private addresses direct, then guarded
// panel rules. The final outbound is always the proxy.
function builtInRules() {
  return [
    { action: "sniff" },
    { type: "logical", mode: "or",
      rules: [{ protocol: "dns" }, { port: 53 }], action: "hijack-dns" },
    { ip_cidr: ["224.0.0.0/3", "ff00::/8"], action: "reject" },
    { rule_set: ["site-ir", "geoip-ir"], outbound: "direct" },
    { ip_is_private: true, outbound: "direct" },
  ];
}

// Merge the panel's routing (KV key panel:subjson, written by sync.py
// from s-ui's panel routing sources) into the profile s-ui itself
// would have built. The built-in
// Iran bypass comes FIRST: a panel template can route the Iran lists to
// the proxy (seen in practice), which would silently undo the bypass,
// so panel rules only apply to traffic the bypass does not match. When
// there is no panel routing, the built-in bypass is the whole story.
function applyPanelRoutes(profile, ext, name, origin) {
  if (!ext || typeof ext !== "object") return;
  if (Array.isArray(ext.rule_set) && ext.rule_set.length) {
    const seen = new Set();
    const merged = [];
    // Built-ins first: a panel template commonly carries its own
    // geoip-ir/site-ir definitions (often on a third-party CDN). Those
    // duplicates must never replace the worker-served/inline sets that
    // make startup independent of that CDN and of the VPN tunnel.
    for (const rs of [...profile.route.rule_set, ...ext.rule_set]) {
      if (!validRuleSet(rs) || seen.has(rs.tag)) continue;
      seen.add(rs.tag);
      const t = translatePanelTags(rs, name);
      // Preserve the panel's known Iran geosite list, but serve a cached
      // copy from this worker instead of depending on the panel template's
      // CDN at every sing-box startup. Only the exact known public file is
      // rewritten; custom rule-sets keep their own URLs.
      if (t && t.tag === "geosite-ir" && t.type === "remote"
          && typeof t.url === "string"
          && t.url.includes("MetaCubeX/meta-rules-dat@sing/geo/geosite/category-ir.srs")) {
        t.url = origin + GEOSITE_SRS_PATH;
        t.http_client = "direct-http";
        delete t.download_detour;
      }
      // Current sing-box downloads rule-sets through a named HTTP
      // client; download_detour is the deprecated spelling. Translate
      // it (keeping an explicit direct download direct) and make the
      // client explicit, so neither spelling can break client startup.
      if (t && t.type === "remote") {
        if (!t.http_client) {
          t.http_client = t.download_detour === "direct" ? "direct-http" : "proxy-http";
        }
        delete t.download_detour;
      }
      merged.push(t);
    }
    profile.route.rule_set = merged;
  }
  // Rule-sets first, so DNS rules can be checked against what is
  // actually defined. Unsafe or legacy panel DNS keeps the built-in
  // DNS: never a local final, never an unproxied foreign resolver.
  const definedSets = new Set(
    (profile.route.rule_set || []).map((rs) => rs && rs.tag).filter(Boolean));
  // Only the built-in Iran set and the known Worker-served category-ir
  // file may resolve locally: a panel set merely *tagged* geosite-ir
  // can contain anything.
  const iranSets = new Set(["site-ir"]);
  if ((profile.route.rule_set || []).some((rs) => rs.tag === "geosite-ir"
      && rs.url === origin + GEOSITE_SRS_PATH)) iranSets.add("geosite-ir");
  const panelDns = safePanelDns(ext.dns, name, definedSets,
                                ext.default_domain_resolver, iranSets);
  if (panelDns) {
    profile.dns = panelDns.dns;
    profile.route.default_domain_resolver = panelDns.resolver;
  }
  if (Array.isArray(ext.rules) && ext.rules.length) {
    // A rule referencing a rule-set that is not defined anywhere would
    // make sing-box reject the whole profile — drop it, like an unknown
    // outbound. The built-in site-ir / geoip-ir always count as defined.
    const defined = new Set(
      (profile.route.rule_set || []).map((rs) => rs && rs.tag).filter(Boolean));
    const panelRules = ext.rules
      .map((r) => translatePanelRule(r, name))
      .filter(Boolean)
      .filter((r) => panelRuleRefsValid(r, defined, name))
      .filter((r) => panelRuleLeakSafe(r, directSafeRuleSets(profile.route.rule_set)));
    if (panelRules.length) {
      profile.route.rules = [...builtInRules(), ...panelRules];
    }
  }
  // ext.final is deliberately not honoured: "proxy" is already the
  // final, and "direct" would leak everything no rule matched.
  profile.route.final = name;
}

// The Iran IP list (geoip-ir.srs) used to be downloaded by every client
// straight from GitHub at startup — through the VPN (proxy detour), so a
// server reboot (tunnel still down) or a GitHub 502 made sing-box refuse
// to start at all. This worker serves the file itself instead: it fetches
// it from GitHub once and keeps it on Cloudflare's edge cache (Cache API,
// fresh 24 h), so the phone downloads it from the same workers.dev host
// as the subscription — which the phone already reaches directly, without
// the VPN — and startup no longer depends on GitHub or on the tunnel.
// If GitHub is unreachable when the fresh copy expires, the long-lived
// stale copy (30 d) is served instead; only with no copy at all does the
// client get a 502 (the same failure as before, but only once — after a
// single good download the phone keeps its own cached copy too).
const GEOIP_SRS_URL = "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-ir.srs";
const GEOIP_SRS_PATH = "/geoip-ir.srs";
const GEOSITE_SRS_URL = "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/category-ir.srs";
const GEOSITE_SRS_PATH = "/geosite-ir.srs";
const SRS_CACHE_TTL = 86400;       // 24 h: the fresh copy
const SRS_STALE_TTL = 30 * 86400;  // 30 d: the stale fallback copy
const SRS_MIN_BYTES = 1024;

// A 200 is not proof of a rule-set: an error/landing page or a truncated
// body cached for 24 h (plus 30 d stale) would break every client start.
// The real Iran sets are well over 1 KB of binary. No SRS magic check:
// the magic bytes are not verified anywhere in this codebase, and guessing
// them could reject the real files — size plus not-HTML/XML is the safe cut.
function looksLikeSrs(body, contentType) {
  if (!body || body.byteLength <= SRS_MIN_BYTES) return false;
  if ((contentType || "").toLowerCase().includes("text/html")) return false;
  const head = new TextDecoder()
    .decode(new Uint8Array(body, 0, Math.min(512, body.byteLength)))
    .trimStart().toLowerCase();
  return !head.startsWith("<!doctype") && !head.startsWith("<html")
    && !head.startsWith("<?xml");
}

async function cachedSrs(cache, key) {
  try {
    const hit = await cache.match(key);
    if (!hit) return null;
    // Validate copies too, so a bad body cached before this check existed
    // is refetched instead of served until it expires.
    const body = await hit.clone().arrayBuffer();
    return looksLikeSrs(body, hit.headers.get("content-type")) ? hit : null;
  } catch {
    return null;
  }
}

async function serveCachedSrs(url, path, upstreamUrl, label) {
  const cache = typeof caches !== "undefined" ? caches.default : null;
  const key = new Request(url.origin + path);
  const staleKey = new Request(url.origin + path + "?stale=1");
  if (cache) {
    const hit = await cachedSrs(cache, key);
    if (hit) return hit;
  }
  let body = null;
  try {
    const upstream = await fetch(upstreamUrl, {
      headers: { "user-agent": "filtersui-worker/1.0" },
      signal: AbortSignal.timeout(10000),
    });
    if (upstream.status === 200) {
      const candidate = await upstream.arrayBuffer();
      if (looksLikeSrs(candidate, upstream.headers.get("content-type"))) body = candidate;
    }
  } catch {
    body = null; // timeout, network error, or a body that died mid-read
  }
  if (body) {
    const fresh = new Response(body, {
      headers: {
        "content-type": "application/octet-stream",
        "cache-control": "public, max-age=" + SRS_CACHE_TTL,
      },
    });
    if (cache) {
      try {
        await cache.put(key, fresh.clone());
        await cache.put(staleKey, new Response(body, {
          headers: {
            "content-type": "application/octet-stream",
            "cache-control": "public, max-age=" + SRS_STALE_TTL,
          },
        }));
      } catch {
        // A cache write must never break serving the file.
      }
    }
    return fresh;
  }
  if (cache) {
    const stale = await cachedSrs(cache, staleKey);
    if (stale) {
      // The stored copy carries a 30 d max-age for the edge cache; clients
      // must not keep this fallback that long, or they would never pick up
      // the fresh file once GitHub is back.
      const headers = new Headers(stale.headers);
      headers.set("cache-control", "public, max-age=300");
      return new Response(stale.body, { status: stale.status, headers });
    }
  }
  return new Response(label + " rule-set unavailable\n", { status: 502 });
}

// Tags this profile (or s-ui's panel rules) already use. A client actually
// named e.g. "direct" would otherwise collide with the direct outbound —
// sing-box rejects duplicate tags, and panel "direct" rules would be
// ambiguous. Only those names are suffixed, so normal clients keep their
// display name as the outbound tag and a reserved one stays recognisable
// ("direct-proxy"). "proxy" itself is fine: it is the VPN tag panel rules
// already mean. No extra display-name field is added, as sing-box rejects
// unknown profile fields.
const RESERVED_TAGS = new Set([
  "direct", "block", "dns", "remote", "local", "tun-in", "mixed-in",
  "proxy-http", "direct-http", "site-ir", "geoip-ir", "geosite-ir",
]);

// Build a full sing-box client profile from one base64-encoded vless:// link.
function singboxProfile(b64, panelExt, origin) {
  try {
    const link = atob(b64.trim()).trim();
    const u = new URL(link);
    if (u.protocol !== "vless:") return null;
    const uuid = decodeURIComponent(u.username);
    const host = u.hostname;
    const path = u.searchParams.get("path") || "/";
    const sni = u.searchParams.get("sni") || host;
    const displayName = decodeURIComponent(u.hash ? u.hash.slice(1) : "proxy");
    // Every reference below (route final, HTTP clients, DNS detour, panel
    // translation) uses this one tag, so they can never drift apart.
    const name = !displayName.trim() ? "proxy"
      : RESERVED_TAGS.has(displayName) ? displayName + "-proxy" : displayName;
    const profile = {
      log: { level: "info" },
      // sing-box 1.14: rule-set downloads go through a named HTTP client,
      // not the deprecated download_detour (removed in 1.16).
      // "direct-http" has no detour: it downloads straight from the
      // internet, which is how the geoip-ir rule-set is fetched from
      // this worker itself (see serveGeoipSrs) — the download must not
      // depend on the VPN being up.
      http_clients: [{ tag: "proxy-http", detour: name }, { tag: "direct-http" }],
      dns: {
        // New (sing-box >= 1.12) DNS server format: legacy address strings
        // were removed in 1.14, so servers must carry an explicit "type".
        servers: [
          // detour must be the real vless outbound tag (the client name),
          // not a literal "proxy" — there is no outbound with that tag.
          { tag: "remote", type: "https", server: "1.1.1.1", detour: name },
          { tag: "local", type: "local", detour: "direct" },
        ],
        // 1.12+ dns rules use action-based routing (no "outbound" field).
        // Iranian domains resolve through the local resolver (direct),
        // everything else through the remote DoH server (via proxy).
        rules: [
          { rule_set: "site-ir", action: "route", server: "local" },
        ],
        // The default is the proxied resolver, stated once — not a
        // local final shadowed by a catch-all rule. IPv4-only because
        // the installer never proves VPS IPv6 egress (see
        // docs/LEAKS_AND_UPDATES.md); reverse mapping lets an
        // unsniffable connection still match a domain rule.
        final: "remote",
        strategy: "ipv4_only",
        reverse_mapping: true,
      },
      inbounds: [
        { type: "tun", tag: "tun-in", address: ["172.19.0.1/30"], auto_route: true, strict_route: true, stack: "mixed" },
        { type: "mixed", tag: "mixed-in", listen: "127.0.0.1", listen_port: 2080 },
      ],
      outbounds: [
        {
          type: "vless",
          tag: name,
          server: host,
          server_port: 443,
          uuid,
          tls: {
            enabled: true,
            server_name: sni,
            utls: { enabled: true, fingerprint: "chrome" },
          },
          transport: { type: "ws", path, headers: { Host: host } },
        },
        { type: "direct", tag: "direct" },
      ],
      route: {
        // Iran bypass (sing-box >= 1.12 only knows rule-sets: the old
        // geosite/geoip databases were removed in 1.12, and there is no
        // geosite-ir.srs file — verified 404 — so domains are matched by
        // an inline rule-set: every .ir domain plus the big Iranian
        // services on .com/.org, and IPs by the geoip-ir .srs, which
        // does exist). Iranian traffic goes direct, never via the VPN.
        rule_set: [
          { tag: "site-ir", type: "inline", rules: [{ domain_suffix: [".ir", "digikala.com", "aparat.com", "filimo.com", "torob.com", "sheypoor.com", "varzesh3.com", "tgju.org", "snapptrip.com", "flightio.com", "zarinpal.com", "tamasha.com", "telewebion.com", "bale.ai", "gap.im", "igap.net", "eitaa.com"] }] },
          // Served by this worker itself (serveCachedSrs), downloaded
          // directly — the phone already reaches this workers.dev host
          // without the VPN (it fetches the subscription here), so the
          // rule-set download works even while the server is rebooting
          // and the tunnel is down. (An explicit http_client also keeps
          // applyPanelRoutes from assigning it the proxy client.)
          { tag: "geoip-ir", type: "remote", format: "binary", url: origin + GEOIP_SRS_PATH, http_client: "direct-http" },
        ],
        // sing-box >= 1.11 rule actions: the legacy "dns" and "block"
        // special outbounds were removed in 1.13, so DNS is intercepted
        // with hijack-dns and multicast is rejected with a rule action.
        rules: builtInRules(),
        final: name,
        default_domain_resolver: "local",
        default_http_client: "proxy-http",
        auto_detect_interface: true,
      },
    };
    applyPanelRoutes(profile, panelExt, name, origin);
    return profile;
  } catch {
    return null;
  }
}

// --- Optional external alert monitor -----------------------------------
// A two-minute Cron Trigger is configured only when alerts are enabled.
// It reads dedicated vpn:host/panel:host keys (never subscriptions or the
// secret panel path), checks the light tunnel roots, and alerts after two
// consecutive failures. KV state is written only when a counter or alert
// state changes: a healthy run writes nothing. One down message, a
// reminder at most every six hours, and one recovery message per incident.
// Messages never contain a hostname, link, secret path, UUID or IP.
const ALERT_STATE_KEY = "alert:state";
const ALERT_THRESHOLD = 2;
const ALERT_REMINDER_MS = 6 * 60 * 60 * 1000;
// Telegram delivery failure: next two-minute tick, then bounded backoff. This
// also bounds KV writes; a steady delivered incident writes nothing.
const ALERT_RETRY_MS = [90 * 1000, 10 * 60 * 1000, 30 * 60 * 1000,
                        60 * 60 * 1000];
const HEALTHY_VPN_CODES = new Set([400, 404, 405]);

function alertTime(now) {
  const d = new Date(now);
  let tehran = "";
  try {
    tehran = new Intl.DateTimeFormat("en-GB", {
      timeZone: "Asia/Tehran", dateStyle: "medium", timeStyle: "medium",
      hour12: false,
    }).format(d);
  } catch { /* UTC below is always present. */ }
  return d.toISOString() + (tehran ? ` (Tehran: ${tehran})` : "");
}

async function alertFetchStatus(url) {
  try {
    const r = await fetch(url, {
      redirect: "manual",
      headers: { "user-agent": "filtersui-external-monitor/1.0" },
      signal: AbortSignal.timeout(8000),
      cf: { cacheTtl: 0 },
    });
    try { await r.body?.cancel(); } catch { /* status is enough */ }
    return r.status;
  } catch {
    return 0;
  }
}

async function sendExternalAlert(env, subject, text) {
  const jobs = [];
  if (env.ALERT_TELEGRAM_TOKEN && env.ALERT_TELEGRAM_CHAT_ID) {
    jobs.push(["telegram", fetch(
      `https://api.telegram.org/bot${env.ALERT_TELEGRAM_TOKEN}/sendMessage`,
      { method: "POST", signal: AbortSignal.timeout(8000),
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ chat_id: env.ALERT_TELEGRAM_CHAT_ID, text: subject + "\n" + text,
                               disable_web_page_preview: true }) })]);
  }
  const settled = await Promise.allSettled(jobs.map(([, job]) => job));
  const results = {};
  settled.forEach((result, i) => {
    results[jobs[i][0]] = result.status === "fulfilled" && result.value.ok;
  });
  return results;
}

// KV state can be corrupt, hand-edited, or from an older worker. Keep only
// known fields with sane types/ranges, so e.g. failures:"9" or down:"yes"
// can neither wedge the monitor nor fire a bogus alert. `alerted` records
// that a down message was actually delivered; legacy state proves it with
// lastAlert, which was only set on delivery.
function sanitizeAlertItem(raw) {
  const existed = isPlainObject(raw);
  const r = existed ? raw : {};
  const num = (v, max) => Number.isFinite(v)
    ? Math.min(max, Math.max(0, Math.floor(v))) : 0;
  const lastAlert = num(r.lastAlert, Number.MAX_SAFE_INTEGER);
  return {
    existed,
    item: {
      failures: num(r.failures, ALERT_THRESHOLD),
      down: r.down === true,
      lastAlert,
      // State written before seen existed proves the host was known.
      seen: typeof r.seen === "boolean" ? r.seen : existed,
      pending: ["down", "still down", "recovered"].includes(r.pending) ? r.pending : "",
      attempts: num(r.attempts, 1000),
      nextRetry: num(r.nextRetry, Number.MAX_SAFE_INTEGER),
      alerted: typeof r.alerted === "boolean" ? r.alerted : lastAlert > 0,
      failedChannels: Array.isArray(r.failedChannels)
        ? r.failedChannels.filter((c) => c === "telegram") : [],
    },
  };
}

async function runExternalMonitor(env, now = Date.now()) {
  if (env.ALERTS_ENABLED !== "1") return;
  const [vpnHost, panelHost, panelEnabled, serverCode, rawState] = await Promise.all([
    env.SUB_KV.get("vpn:host"), env.SUB_KV.get("panel:host"),
    env.SUB_KV.get("health:panel_enabled"),
    env.SUB_KV.get("server:code"), env.SUB_KV.get(ALERT_STATE_KEY),
  ]);
  let parsed = {};
  try { parsed = JSON.parse(rawState || "{}"); } catch { parsed = {}; }
  if (!isPlainObject(parsed)) parsed = {};
  const state = {};
  // Cap and flatten the label: it lands in every Telegram message, so a
  // huge or multi-line value must not bloat or spoof the message.
  const label = String(env.ALERT_LABEL || serverCode || "filtersui")
    .replace(/[\u0000-\u001f\u007f]/g, " ").trim().slice(0, 64) || "filtersui";
  const specs = [
    { name: "vpn", title: "VPN tunnel/configs", host: vpnHost,
      healthy: (c) => HEALTHY_VPN_CODES.has(c),
      meaning: "Users may be unable to connect." },
    { name: "panel", title: "Panel tunnel", host: panelHost,
      healthy: (c) => c === 404,
      meaning: "The fixed panel address may be unavailable." },
  ];
  let changed = false;
  for (const spec of specs) {
    const { existed, item } = sanitizeAlertItem(parsed[spec.name]);
    if (spec.name === "panel" && panelEnabled === "0") {
      // Turning the panel off ends any panel incident: without this, a
      // stale pending/down would fire a bogus alert or recovery when it
      // is turned back on. Keep `seen` so a missing host still alerts.
      if (existed) {
        Object.assign(item, { failures: 0, down: false, lastAlert: 0, pending: "",
                              attempts: 0, nextRetry: 0, alerted: false, failedChannels: [] });
        state[spec.name] = item;
        if (JSON.stringify(item) !== JSON.stringify(parsed[spec.name])) changed = true;
      }
      continue;
    }
    state[spec.name] = item;
    const host = normalizeTrycloudflareHost(spec.host);
    const validHost = !!host;
    const present = typeof spec.host === "string" && !!spec.host.trim();
    // Setup grace: before the first force sync writes a health host, a
    // missing key is not an outage. Once seen, disappearance alerts. A
    // present-but-invalid host is never grace — setup ran and wrote junk,
    // which would otherwise stay silent forever.
    if (!present && !item.seen) continue;
    if (present && !item.seen) { item.seen = true; changed = true; }
    const code = validHost ? await alertFetchStatus(`https://${host}/`) : 0;
    const healthy = validHost && spec.healthy(code);
    const detail = validHost ? `HTTP ${code || "000"}` : "missing/invalid KV host";
    const message = (kind) =>
      `filtersui ${kind}\nServer: ${label}\nSource: external monitor\n` +
      `Component: ${spec.title}\nStatus: ${detail}\nTime: ${alertTime(now)}\n` +
      (kind === "recovered" ? "The component answers again." : spec.meaning);
    const queue = (kind) => {
      if (item.pending !== kind) {
        item.pending = kind; item.attempts = 0; item.nextRetry = 0;
        changed = true;
      }
    };
    const clearPending = () => {
      if (item.pending || item.attempts || item.nextRetry) changed = true;
      item.pending = ""; item.attempts = 0; item.nextRetry = 0;
    };
    const deliver = async () => {
      if (!item.pending || now < item.nextRetry) return;
      const kind = item.pending;
      const results = await sendExternalAlert(
        env, `[${label}] ${spec.title} ${kind}`, message(kind));
      const names = Object.keys(results);
      changed = true;
      // No channels at all (alerts enabled but Telegram unconfigured) is
      // a failed delivery, not a delivered one: keep it pending with
      // backoff so configuring Telegram later still surfaces the outage.
      if (!names.length) item.failedChannels = ["telegram"];
      else item.failedChannels = names.filter((name) => !results[name]).sort();
      if (names.some((name) => results[name])) {
        if (kind === "down" || kind === "still down") {
          item.lastAlert = now; item.alerted = true;
        }
        if (kind === "recovered") { item.alerted = false; item.lastAlert = 0; }
        item.pending = ""; item.attempts = 0; item.nextRetry = 0;
        return;
      }
      item.attempts += 1;
      item.nextRetry = now + ALERT_RETRY_MS[
        Math.min(item.attempts - 1, ALERT_RETRY_MS.length - 1)];
    };
    if (healthy) {
      const wasDown = item.down;
      if (item.failures || item.down) changed = true;
      item.failures = 0; item.down = false;
      // Only an incident whose down message was delivered gets a recovery;
      // one still pending (Telegram down/unconfigured) is suppressed
      // whole, not announced as "recovered" out of nowhere.
      if ((wasDown || item.pending === "recovered") && item.alerted) queue("recovered");
      else clearPending();
      await deliver();
      if (!item.pending && (item.lastAlert || item.alerted)) {
        item.lastAlert = 0; item.alerted = false; changed = true;
      }
      continue;
    }
    const next = Math.min(ALERT_THRESHOLD, item.failures + 1);
    if (next !== item.failures) { item.failures = next; changed = true; }
    // Down again before a pending recovery was delivered: the incident
    // never ended for the reader, so drop the recovery instead of sending it.
    if (item.pending === "recovered" && item.failures >= ALERT_THRESHOLD) clearPending();
    if (item.failures >= ALERT_THRESHOLD && !item.down) {
      item.down = true; changed = true; queue("down");
    } else if (item.down && !item.pending && !item.alerted) {
      queue("down"); // pending lost/corrupt, never delivered: not "still down"
    } else if (item.down && !item.pending &&
               now - item.lastAlert >= ALERT_REMINDER_MS) {
      queue("still down");
    }
    await deliver();
  }
  if (changed) await env.SUB_KV.put(ALERT_STATE_KEY, JSON.stringify(state));
}

// Isolate cache for panel:host: every panel asset/API request otherwise
// costs a KV read. 30 s bounds how long a changed tunnel hostname can be
// stale. Only a valid host is cached, so setup/repair is picked up at once;
// the monitor deliberately reads KV fresh.
let panelHostCache = { host: null, expiresAt: 0 };
async function getPanelHost(env) {
  if (panelHostCache.host && Date.now() < panelHostCache.expiresAt) {
    return panelHostCache.host;
  }
  const host = normalizeTrycloudflareHost(await env.SUB_KV.get("panel:host"));
  if (host) panelHostCache = { host, expiresAt: Date.now() + 30000 };
  return host;
}

function isSameOrigin(value, url) {
  try { return new URL(value).origin === url.origin; } catch { return false; }
}

// Build an Xray JSON profile for Happ (UA contains "happ"). The plain
// base64 link carries no DNS settings, so Happ resolved names with the
// phone's local resolver; in Iran that returns poisoned answers
// (10.10.34.x) which then dial out through the tunnel and time out --
// the app shows "connected" but nothing loads. Xray JSON carries a
// remote DoH resolver reached through the proxy, sniffing with
// destination override, and IPIfNonMatch routing, so names are
// resolved cleanly and never depend on the local resolver.
function xrayProfile(b64) {
  try {
    const link = atob(b64.trim()).trim();
    const u = new URL(link);
    if (u.protocol !== "vless:") return null;
    const uuid = decodeURIComponent(u.username);
    const host = u.hostname;
    const path = u.searchParams.get("path") || "/";
    const sni = u.searchParams.get("sni") || host;
    const remarks = decodeURIComponent(u.hash ? u.hash.slice(1) : "proxy") || "proxy";
    return [{
      remarks,
      log: { loglevel: "warning" },
      dns: {
        servers: [
          { address: "https://cloudflare-dns.com/dns-query", skipFallback: false },
          { address: "localhost", domains: ["geosite:category-ir"], skipFallback: true },
        ],
        queryStrategy: "UseIPv4",
      },
      inbounds: [{
        tag: "socks", port: 10808, listen: "127.0.0.1", protocol: "socks",
        settings: { udp: true },
        sniffing: { enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: false },
      }],
      outbounds: [
        {
          tag: "proxy", protocol: "vless",
          settings: { vnext: [{ address: host, port: 443,
            users: [{ id: uuid, encryption: "none" }] }] },
          streamSettings: {
            network: "ws", security: "tls",
            tlsSettings: { serverName: sni, fingerprint: "chrome" },
            wsSettings: { path, headers: { Host: host } },
          },
        },
        { tag: "direct", protocol: "freedom" },
        { tag: "block", protocol: "blackhole" },
      ],
      routing: {
        domainStrategy: "IPIfNonMatch",
        rules: [
          { type: "field", domain: ["geosite:category-ir"], outboundTag: "direct" },
          { type: "field", ip: ["geoip:ir", "geoip:private"], outboundTag: "direct" },
          { type: "field", network: "tcp,udp", outboundTag: "proxy" },
        ],
      },
    }];
  } catch { return null; }
}

const methodNotAllowed = () => new Response("method not allowed\n", {
  status: 405, headers: { allow: "GET, HEAD" },
});

export default {
  async scheduled(controller, env, ctx) {
    ctx.waitUntil(runExternalMonitor(env, controller.scheduledTime || Date.now()));
  },
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return new Response("ok\n", { headers: { "content-type": "text/plain" } });
    }
    const readOnly = request.method === "GET" || request.method === "HEAD";
    if (url.pathname === GEOIP_SRS_PATH || url.pathname === GEOSITE_SRS_PATH) {
      if (!readOnly) return methodNotAllowed();
      return url.pathname === GEOIP_SRS_PATH
        ? serveCachedSrs(url, GEOIP_SRS_PATH, GEOIP_SRS_URL, "geoip-ir")
        : serveCachedSrs(url, GEOSITE_SRS_PATH, GEOSITE_SRS_URL, "geosite-ir");
    }
    const m = url.pathname.match(/^\/sub\/([^/]+)(?:\/([^/]+))?$/);
    if (m) {
      if (!readOnly) return methodNotAllowed();
      // UUIDs are stored lowercase; names are stored exactly as typed in
      // the panel (percent-decoded from the URL path).
      let rawId;
      if (m[2] !== undefined) {
        if (!env.SUB_SECRET || m[1] !== env.SUB_SECRET) {
          return new Response("not found\n", { status: 404 });
        }
        rawId = m[2];
      } else {
        if (env.SUB_SECRET) {
          return new Response("not found\n", { status: 404 });
        }
        rawId = m[1];
      }
      let id;
      try { id = decodeURIComponent(rawId); } catch {
        return new Response("not found\n", { status: 404 }); // malformed % escapes
      }
      if (id.length > 256) return new Response("not found\n", { status: 404 });
      const key = /^[0-9a-fA-F-]{36}$/.test(id)
        ? "sub:" + id.toLowerCase()
        : "sub:" + id;
      const value = await env.SUB_KV.get(key);
      // Usage/expiry metadata synced from s-ui (meta:all); served as the
      // standard Subscription-Userinfo header apps and status pages read.
      let userinfo = null;
      try {
        const rawAll = await env.SUB_KV.get("meta:all");
        let meta = rawAll ? (JSON.parse(rawAll) || {})[key.slice(4)] : null;
        if (!meta) {  // pre-1.6.4 per-client key
          const rawMeta = await env.SUB_KV.get("meta:" + key.slice(4));
          meta = rawMeta ? JSON.parse(rawMeta) : null;
        }
        if (meta) userinfo =
          `upload=${meta.upload|0}; download=${meta.download|0}; ` +
          `total=${meta.total|0}; expire=${meta.expire|0}`;
      } catch { userinfo = null; }
      if (!value) {
        return new Response("not found\n", { status: 404,
          headers: userinfo ? { "subscription-userinfo": userinfo } : {} });
      }
      const ua = (request.headers.get("user-agent") || "").toLowerCase();
      if (ua.includes("happ")) {
        const profile = xrayProfile(value);
        if (profile) {
          return new Response(JSON.stringify(profile), {
            headers: {
              "content-type": "application/json; charset=utf-8",
              "cache-control": "no-store",
              ...(userinfo ? { "subscription-userinfo": userinfo } : {}),
            },
          });
        }
      }
      if (ua.includes("sing-box") || ua.includes("sfa")) {
        // Panel routing (KV panel:subjson, synced from s-ui by sync.py
        // every 60s) merges into the profile; without it the built-in
        // Iran bypass below is used unchanged.
        let panelExt = null;
        try {
          const raw = await env.SUB_KV.get("panel:subjson");
          if (raw) panelExt = JSON.parse(raw);
        } catch {
          panelExt = null;
        }
        const profile = singboxProfile(value, panelExt, url.origin);
        if (profile) {
          return new Response(JSON.stringify(profile), {
            headers: {
              "content-type": "application/json; charset=utf-8",
              "cache-control": "no-store",
              ...(userinfo ? { "subscription-userinfo": userinfo } : {}),
            },
          });
        }
        // fall through to the base64 form if the link cannot be parsed
      }
      return new Response(value, {
        headers: {
          "content-type": "text/plain; charset=utf-8",
          "cache-control": "no-store",
          ...(userinfo ? { "subscription-userinfo": userinfo } : {}),
        },
      });
    }
    // Panel proxy: everything else goes to the panel tunnel hostname.
    // Rewriting a foreign Origin to the tunnel host (as this once did for
    // every request) would defeat s-ui's SameOrigin/CSRF guard for any
    // site posting here with the admin's cookies. Only our own origin is
    // rewritten; a foreign (or unparseable) Origin on a non-GET is refused.
    const origin = request.headers.get("origin");
    if (request.method !== "GET" && origin && !isSameOrigin(origin, url)) {
      return new Response("forbidden\n", { status: 403 });
    }
    const panelHost = await getPanelHost(env);
    if (!panelHost) {
      return new Response("panel not available\n", { status: 503 });
    }
    const target = "https://" + panelHost + url.pathname + url.search;
    // s-ui's SameOrigin guard rejects POSTs whose Origin host differs from
    // the Host header, so rewrite our own Origin/Referer to the tunnel host.
    const headers = new Headers(request.headers);
    if (origin && isSameOrigin(origin, url)) {
      headers.set("origin", "https://" + panelHost);
    }
    const referer = headers.get("referer");
    if (referer && isSameOrigin(referer, url)) {
      const ref = new URL(referer);
      headers.set("referer", "https://" + panelHost + ref.pathname + ref.search + ref.hash);
    }
    const init = {
      method: request.method,
      headers,
      redirect: "manual",
    };
    if (request.method !== "GET" && request.method !== "HEAD") {
      init.body = request.body;
    }
    let resp;
    try {
      resp = await fetch(target, init);
    } catch {
      return new Response("panel unavailable\n", { status: 502 });
    }
    if (resp.webSocket) return resp; // 101 upgrade: must pass through as-is
    // An absolute redirect naming the tunnel host would send the browser
    // to the raw quick-tunnel address (leaking it, and breaking when it
    // rotates); bring it back to this worker's origin. Relative and
    // genuinely external Locations are untouched.
    const location = resp.headers.get("location");
    if (location) {
      try {
        const loc = new URL(location);
        if (loc.hostname.toLowerCase() === panelHost) {
          const out = new Headers(resp.headers);
          out.set("location", url.origin + loc.pathname + loc.search + loc.hash);
          return new Response(
            [204, 205, 304].includes(resp.status) ? null : resp.body,
            { status: resp.status, statusText: resp.statusText, headers: out });
        }
      } catch { /* relative Location */ }
    }
    return resp;
  },
};
