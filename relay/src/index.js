// DIT Monitor's relay, between the Mac and the phone page. It holds only data encrypted by one
// side for the other, and can read none of it.
//
// /pair/<id>  A mailbox for adding a phone. The page leaves the phone's push address there,
//             encrypted to the Mac's public key, under an id made from that key. The Mac
//             collects it once, which deletes it; anything not collected goes after 10 minutes.
// /live/<id>  A Mac's live status for its phones' page, encrypted with a key only those phones
//             have. Written only by the Mac that first wrote it (its write key, kept hashed), at
//             most every 5 seconds; read by the page; deleted a day after the last update.
//
// One Durable Object per id, so a new box or status is seen at once (KV can lag a minute).
// On Cloudflare's free plan, going over the daily limit pauses the relay; it never bills.

const PAGE_ORIGINS = ["https://briantoma.github.io"];
const ID = /^[A-Za-z0-9_-]{22,64}$/;
const LIMITS = { pair: 4096, live: 32768 };
const PAIR_KEEP_MS = 10 * 60 * 1000;
const LIVE_KEEP_MS = 24 * 60 * 60 * 1000;
const LIVE_EVERY_MS = 5000;

async function sha256(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return btoa(String.fromCharCode(...new Uint8Array(digest)));
}

export class Pair {
  constructor(state) {
    this.storage = state.storage;
  }

  async fetch(request) {
    if (request.method === "PUT") {
      await this.storage.put("box", await request.text());
      await this.storage.setAlarm(Date.now() + PAIR_KEEP_MS);
      return new Response(null, { status: 204 });
    }
    const box = await this.storage.get("box");
    if (box === undefined) return new Response(null, { status: 404 });
    await this.storage.deleteAll();
    return new Response(box, { headers: { "content-type": "text/plain" } });
  }

  async alarm() {
    await this.storage.deleteAll();
  }
}

export class Live {
  constructor(state) {
    this.storage = state.storage;
  }

  async fetch(request) {
    if (request.method === "PUT") {
      const key = request.headers.get("x-write-key");
      if (!key || key.length < 22) return new Response("Write key needed\n", { status: 401 });
      const owner = await this.storage.get("owner");
      const hashed = await sha256(key);
      if (owner !== undefined && owner !== hashed) return new Response("Not yours\n", { status: 403 });
      const last = (await this.storage.get("at")) ?? 0;
      if (Date.now() - last < LIVE_EVERY_MS) return new Response("Too often\n", { status: 429 });
      await this.storage.put({ owner: hashed, at: Date.now(), status: await request.text() });
      await this.storage.setAlarm(Date.now() + LIVE_KEEP_MS);
      return new Response(null, { status: 204 });
    }
    const status = await this.storage.get("status");
    if (status === undefined) return new Response(null, { status: 404 });
    const at = await this.storage.get("at");
    return new Response(status, { headers: { "content-type": "text/plain", "x-updated": String(at), "cache-control": "no-store" } });
  }

  async alarm() {
    await this.storage.deleteAll();
  }
}

function cors(request, methods) {
  const origin = request.headers.get("origin");
  if (!PAGE_ORIGINS.includes(origin)) return {};
  return {
    "access-control-allow-origin": origin,
    "access-control-allow-methods": methods,
    "access-control-allow-headers": "content-type",
    "access-control-expose-headers": "x-updated",
    "access-control-max-age": "86400",
    vary: "origin",
  };
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/") return new Response("DIT Monitor relay\n");
    const match = url.pathname.match(/^\/(pair|live)\/([^/]+)$/);
    if (!match || !ID.test(match[2])) return new Response("Not found\n", { status: 404 });
    const [, kind, id] = match;
    // The page leaves pairing boxes and reads live status; the Mac does the rest, without CORS.
    const headers = cors(request, kind === "pair" ? "PUT" : "GET");
    if (request.method === "OPTIONS") return new Response(null, { status: 204, headers });
    if (request.method === "PUT") {
      const length = Number(request.headers.get("content-length") ?? LIMITS[kind] + 1);
      if (!(length > 0 && length <= LIMITS[kind])) return new Response("Too large\n", { status: 413, headers });
    } else if (request.method !== "GET") {
      return new Response(null, { status: 405, headers });
    }
    const space = kind === "pair" ? env.PAIRS : env.LIVE;
    const response = await space.get(space.idFromName(id)).fetch(request);
    return new Response(response.body, { status: response.status, headers: { ...Object.fromEntries(response.headers), ...headers } });
  },
};
