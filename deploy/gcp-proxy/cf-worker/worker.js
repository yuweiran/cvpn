/**
 * Optional domainless Clash Verge HTTPS subscription host for Cloudflare Workers.
 *
 * Setup in Cloudflare Dashboard -> Workers & Pages -> Create Worker:
 * 1. Paste this script and deploy.
 * 2. In Worker Settings -> Variables and Secrets, add two Secret variables:
 *    - SUB_TOKEN  : Your random subscription token (from runtime/secrets.env)
 *    - CLASH_YAML : Full contents of deploy/gcp-proxy/runtime/sub/clash-verge.yaml
 * 3. Import into Clash Verge as:
 *    https://<your-worker-subdomain>.workers.dev/<SUB_TOKEN>/clash.yaml
 *
 * Security notes:
 * - Never hardcode SUB_TOKEN or CLASH_YAML inside this file.
 * - Any path other than /<SUB_TOKEN>/clash.yaml returns 404.
 */

function timingSafeEqualString(a, b) {
  const encoder = new TextEncoder();
  const aBytes = encoder.encode(a);
  const bBytes = encoder.encode(b);
  if (aBytes.byteLength !== bBytes.byteLength) {
    return false;
  }
  if (typeof crypto !== 'undefined' && crypto.subtle && typeof crypto.subtle.timingSafeEqual === 'function') {
    return crypto.subtle.timingSafeEqual(aBytes, bBytes);
  }
  let diff = 0;
  for (let i = 0; i < aBytes.byteLength; i += 1) {
    diff |= aBytes[i] ^ bBytes[i];
  }
  return diff === 0;
}

export default {
  async fetch(request, env) {
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response('Method Not Allowed', { status: 405 });
    }

    const token = typeof env.SUB_TOKEN === 'string' ? env.SUB_TOKEN.trim() : '';
    const yaml = typeof env.CLASH_YAML === 'string' ? env.CLASH_YAML : '';

    if (!token || !yaml) {
      return new Response('Subscription not configured', { status: 503 });
    }

    const url = new URL(request.url);
    const expectedPath = `/${token}/clash.yaml`;

    if (!timingSafeEqualString(url.pathname, expectedPath)) {
      return new Response('Not Found', { status: 404 });
    }

    const headers = {
      'Content-Type': 'text/yaml; charset=utf-8',
      'Cache-Control': 'no-store, max-age=0',
      'X-Content-Type-Options': 'nosniff',
      'Content-Disposition': 'attachment; filename="cvpn-gcp.yaml"',
      'Profile-Update-Interval': '24',
    };

    if (request.method === 'HEAD') {
      return new Response(null, { status: 200, headers });
    }

    return new Response(yaml, { status: 200, headers });
  },
};
