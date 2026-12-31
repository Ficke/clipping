import { describe, expect, test } from 'bun:test';
import { readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';

/**
 * Security properties of the Terraform configuration that a refactor could
 * silently drop. `terraform validate` checks shape, not intent.
 */

const infra = path.resolve(import.meta.dir, '..', 'infra');
const read = (file: string) => readFileSync(path.join(infra, file), 'utf8');
const main = read('main.tf');
const commerce = read('commerce.tf');
const domain = read('domain.tf');
const waf = read('waf.tf');
const hardening = read('bucket-hardening.tf');
const allInfra = readdirSync(infra)
  .filter((file) => file.endsWith('.tf'))
  .map(read)
  .join('\n');

/** Body of the first `{ ... }` block that starts at `marker`, braces balanced. */
function block(source: string, marker: string, from = 0): string {
  const start = source.indexOf(marker, from);
  if (start < 0) throw new Error(`missing ${marker}`);
  let depth = 0;
  for (let i = source.indexOf('{', start); i < source.length; i += 1) {
    if (source[i] === '{') depth += 1;
    if (source[i] === '}' && --depth === 0) return source.slice(start, i + 1);
  }
  throw new Error(`unbalanced ${marker}`);
}

function blocks(source: string, marker: string): string[] {
  const found: string[] = [];
  for (let at = source.indexOf(marker); at >= 0; at = source.indexOf(marker, at + 1)) {
    found.push(block(source, marker, at));
  }
  return found;
}

interface EdgeRequest { method: string; uri: string; headers?: Record<string, { value: string }> }
interface EdgeResponse {
  statusCode: number;
  headers: Record<string, { value: string }>;
  body: { encoding: string; data: string };
}

const listedStrings = (source: string) => [...source.matchAll(/^\s*"([^"]+)",/gm)].map((match) => match[1]!);
const csp = listedStrings(main.match(/content_security_policy = join\("; ", \[([\s\S]*?)\n\s*\]\)/)![1]!).join('; ');
const removedHeaders = listedStrings(main.match(/removed_response_headers = \[([\s\S]*?)\n\s*\]/)![1]!);

/** Resolve the Terraform expressions the function sources use. An unknown one fails. */
function renderHeredoc(source: string): string {
  const code = source.match(/<<-EOT\n([\s\S]*?)\n\s*EOT/)?.[1];
  if (!code) throw new Error('missing heredoc code');
  const values: Record<string, () => string> = {
    'jsonencode(local.content_security_policy)': () => JSON.stringify(csp),
    'jsonencode(local.permissions_policy)': () =>
      JSON.stringify(main.match(/permissions_policy = "([^"]+)"/)![1]),
    'jsonencode(local.removed_response_headers)': () => JSON.stringify(removedHeaders),
    'indent(4, local.security_headers_js)': () =>
      renderHeredoc(main.slice(main.indexOf('security_headers_js = <<-EOT'))),
    'var.domain_name': () => 'adamficke.com',
  };
  return code.replace(/\$\{([^}]+)\}/g, (_, expression: string) => {
    const value = values[expression];
    if (!value) throw new Error(`unresolved Terraform expression: ${expression}`);
    return value();
  });
}

/** Load a CloudFront Function's source as Terraform will publish it. */
function edgeFunction<Event, Result>(name: string): (event: Event) => Result {
  const code = renderHeredoc(block(main, `resource "aws_cloudfront_function" "${name}"`));
  return new Function(`${code}\nreturn handler;`)();
}

const SITE_HEADERS = {
  'strict-transport-security': { value: 'max-age=31536000; includeSubDomains; preload' },
  'x-content-type-options': { value: 'nosniff' },
  'x-frame-options': { value: 'DENY' },
  'referrer-policy': { value: 'strict-origin-when-cross-origin' },
  'content-security-policy': { value: csp },
  'permissions-policy': {
    value: 'camera=(), microphone=(), geolocation=(), payment=(), usb=(), interest-cohort=()',
  },
  'cross-origin-opener-policy': { value: 'same-origin' },
};
const PURCHASE_HEADERS = { ...SITE_HEADERS, 'referrer-policy': { value: 'no-referrer' } };
const MEDIA_HEADERS = { ...SITE_HEADERS, 'cross-origin-resource-policy': { value: 'same-site' } };

describe('edge API guard', () => {
  const handler = edgeFunction<{ request: EdgeRequest }, EdgeRequest | EdgeResponse>('api_guard');
  const routes: Record<string, string> = {
    '/api/checkout': 'POST',
    '/api/fulfill': 'GET',
    '/api/download': 'GET',
    '/api/stripe-webhook': 'POST',
  };

  test('forwards exactly the routed method on each route', () => {
    for (const [uri, method] of Object.entries(routes)) {
      const request = { method, uri };
      expect(handler({ request })).toBe(request);
      expect(handler({ request: { method, uri: `${uri}/` } })).toMatchObject({ uri: `${uri}/` });
    }
  });

  test('answers every other method with 405 and an Allow header', () => {
    for (const [uri, allowed] of Object.entries(routes)) {
      for (const method of ['GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS']) {
        if (method === allowed) continue;
        const response = handler({ request: { method, uri } }) as EdgeResponse;
        expect(response.statusCode).toBe(405);
        expect(response.headers.allow?.value).toBe(allowed);
        expect(response.headers['cache-control']?.value).toBe('no-store, private');
        expect(response.headers).toMatchObject(SITE_HEADERS);
        expect(JSON.parse(response.body.data)).toEqual({ error: 'Method not allowed.' });
      }
    }
  });

  test('answers unrouted paths with a minimal 404', () => {
    for (const uri of ['/api/', '/api', '/api/nope', '/api/checkout/extra', '/api/constructor', '/api/__proto__']) {
      const response = handler({ request: { method: 'GET', uri } }) as EdgeResponse;
      expect(response.statusCode).toBe(404);
      expect(response.headers).toMatchObject(SITE_HEADERS);
      expect(JSON.parse(response.body.data)).toEqual({ error: 'Not found.' });
    }
  });

  test('runs on the api/* behavior', () => {
    const api = block(main, 'path_pattern               = "api/*"');
    expect(api).toContain('aws_cloudfront_function.api_guard.arn');
  });
});

describe('response headers', () => {
  type ViewerResponse = { headers: Record<string, { value: string }> };
  const respond = edgeFunction<{ request: { uri: string }; response: ViewerResponse }, ViewerResponse>('security_headers');
  const rewrite = edgeFunction<{ request: EdgeRequest }, EdgeRequest | EdgeResponse>('rewrite');

  test('every cache behavior has the managed baseline and the headers function', () => {
    const behaviors = [
      ...blocks(main, 'ordered_cache_behavior {'),
      block(main, 'default_cache_behavior {'),
    ];
    expect(behaviors.length).toBe(4);
    for (const behavior of behaviors) {
      expect(behavior).toContain('response_headers_policy_id = local.managed_security_headers_policy_id');
      expect(behavior).toMatch(
        /event_type\s+= "viewer-response"\s+function_arn = aws_cloudfront_function\.security_headers\.arn/,
      );
    }
  });

  test('sets the full header set for each path', () => {
    const expected = {
      '/index.html': SITE_HEADERS,
      '/store/index.html': SITE_HEADERS,
      '/api/fulfill': SITE_HEADERS,
      '/purchase/index.html': PURCHASE_HEADERS,
      '/media/album/photo.jpg': MEDIA_HEADERS,
    };
    for (const [uri, headers] of Object.entries(expected)) {
      const origin = { 'content-type': { value: 'text/html' }, 'x-frame-options': { value: 'SAMEORIGIN' } };
      expect(respond({ request: { uri }, response: { headers: origin } }).headers)
        .toEqual({ 'content-type': { value: 'text/html' }, ...headers });
    }
  });

  test('removes origin implementation headers', () => {
    for (const header of ['x-amzn-trace-id', 'x-amz-apigw-id', 'x-amz-version-id']) {
      expect(removedHeaders).toContain(header);
    }
    const headers = Object.fromEntries(removedHeaders.map((name) => [name, { value: 'internal' }]));
    expect(respond({ request: { uri: '/' }, response: { headers } }).headers).toEqual(SITE_HEADERS);
  });

  test('responses the rewrite function generates carry the headers for their path', () => {
    const answer = (uri: string, host = 'adamficke.com') =>
      rewrite({ request: { method: 'GET', uri, headers: { host: { value: host } } } }) as EdgeResponse;
    expect(answer('/downloads-catalog.json')).toMatchObject({ statusCode: 404, headers: SITE_HEADERS });
    expect(answer('/photography/salt-point-state-park')).toMatchObject({
      statusCode: 301,
      headers: { ...SITE_HEADERS, location: { value: '/photography/salt-point/' } },
    });
    expect(answer('/store/', 'www.adamficke.com')).toMatchObject({
      statusCode: 301,
      headers: { ...SITE_HEADERS, location: { value: 'https://adamficke.com/store/' } },
    });
    expect(answer('/purchase/', 'www.adamficke.com').headers).toMatchObject(PURCHASE_HEADERS);
  });

  test('the 404 page carries its own CSP because functions skip origin errors', () => {
    const page = readFileSync(path.resolve(infra, '..', 'src', 'pages', '404.astro'), 'utf8');
    expect(page).toContain('metaContentSecurityPolicy');
  });

  test('the CSP pins script-src and keeps the GA beacon wildcards', () => {
    expect(main).toContain(`"script-src 'self' https://www.googletagmanager.com"`);
    expect(main).not.toContain(`script-src 'self' https://*.`);
    expect(main).toContain('connect-src \'self\' https://*.google-analytics.com');
    expect(main).toContain(`"form-action 'self' https://checkout.stripe.com"`);
  });
});

describe('edge and API abuse limits', () => {
  test('the distribution has a WAF with IP reputation and a per-IP limit', () => {
    expect(main).toContain('web_acl_id          = aws_wafv2_web_acl.site.arn');
    expect(waf).toContain('scope       = "CLOUDFRONT"');
    expect(waf).toContain('name        = "AWSManagedRulesAmazonIpReputationList"');
    expect(waf).toMatch(/limit\s+= 1000\s+evaluation_window_sec = 300\s+aggregate_key_type\s+= "IP"/);
  });

  test('every stage method is throttled, including a stage-wide default', () => {
    expect(commerce).toContain('method_path = "*/*"');
    for (const route of ['checkout_post', 'fulfill_get', 'download_get', 'webhook_post']) {
      expect(block(commerce, `${route} = {`)).toMatch(/rate\s+= \d+[\s\S]*burst\s+= \d+/);
    }
  });

  test('gateway responses render outside the binary media types', () => {
    const response = block(commerce, 'resource "aws_api_gateway_gateway_response" "commerce_rest"');
    const binary = block(commerce, 'binary_media_types = [');
    expect(response).toContain('"application/problem+json"');
    expect(binary).not.toContain('application/problem+json');
  });

  test('the Buyer and Webhook have reserved concurrency; the Authorizer is not capped', () => {
    for (const name of ['commerce_buyer', 'commerce_webhook']) {
      expect(block(commerce, `resource "aws_lambda_function" "${name}"`)).toContain('reserved_concurrent_executions');
    }
    // API Gateway returns 500 to valid requests when the authorizer is throttled.
    expect(block(commerce, 'resource "aws_lambda_function" "commerce_authorizer"'))
      .not.toContain('reserved_concurrent_executions');
  });
});

describe('Free CloudFront plan limits', () => {
  // The plan refuses to attach, or later applies fail, if any of these return.
  test('no custom CloudFront policies, access logs, or paid WAF features', () => {
    expect(allInfra).not.toMatch(/resource "aws_cloudfront_(response_headers|cache|origin_request)_policy"/);
    expect(allInfra).not.toContain('resource "aws_cloudwatch_log_delivery');
    expect(waf).not.toMatch(/custom_response|scope_down_statement|byte_match_statement|single_header|regex_/);
  });

  test('the subscription is the Free tier and covers the site, firewall, and zone', () => {
    const subscription = block(read('pricing-plan.tf'), 'resource "aws_pricingplanmanager_subscription"');
    expect(subscription).toMatch(/plan_tier\s+= "FREE"/);
    expect(subscription).toContain('aws_cloudfront_distribution.site.arn');
    expect(subscription).toContain('aws_wafv2_web_acl.site.arn');
    expect(subscription).toContain('aws_route53_zone.site[var.domain_name].arn');
    expect(allInfra.match(/plan_tier\s+=/g)?.length).toBe(1);
  });

  test('the distribution uses every edge location', () => {
    expect(main).toMatch(/price_class\s+= "PriceClass_All"/);
  });

  test('at most 5 WAF rules and 5 cache behaviors', () => {
    expect(blocks(waf, '  rule {').length).toBeLessThanOrEqual(5);
    expect(blocks(main, 'cache_behavior {').length).toBeLessThanOrEqual(5);
  });
});

describe('storage', () => {
  test('the originals bucket is never a CloudFront origin and denies CloudFront', () => {
    for (const origin of blocks(main, '  origin {')) expect(origin).not.toContain('originals');
    expect(hardening).toContain('sid       = "DenyCloudFront"');
    expect(hardening).toContain('aws:PrincipalAccount');
  });

  test('CloudFront cannot read the private catalog from S3', () => {
    const at = main.indexOf('sid       = "DenyCloudFrontPrivateCatalog"');
    const statement = main.slice(at, main.indexOf('principals', at));
    expect(at).toBeGreaterThan(0);
    expect(statement).toContain('effect    = "Deny"');
    expect(statement).toContain('downloads-catalog.json');
  });
});

describe('domain policy records', () => {
  test('null SPF, strict DMARC, null MX, and Amazon-only CAA', () => {
    expect(domain).toContain('records = ["v=spf1 -all"]');
    expect(domain).toContain('"v=DMARC1; p=reject; sp=reject; adkim=s; aspf=s"');
    expect(domain).toContain('records = ["0 ."]');
    expect(domain).toContain('"0 issue \\"amazon.com\\""');
    expect(domain).not.toContain('letsencrypt');
  });
});

describe('secrets stay out of Terraform state', () => {
  // The AWS provider stores a managed SSM parameter's decrypted value in state
  // on every refresh. See docs/infrastructure.md#secrets.
  test('no SSM parameter is a Terraform resource or data source', () => {
    expect([...allInfra.matchAll(/^(resource|data) "aws_ssm_parameter"/gm)]).toEqual([]);
  });

  test('the former parameter resources are forgotten, not destroyed', () => {
    const removed = blocks(commerce, 'removed {');
    expect(removed.map((entry) => entry.match(/from = (\S+)/)?.[1])).toEqual([
      'aws_ssm_parameter.commerce',
      'aws_ssm_parameter.commerce_webhook',
      'aws_ssm_parameter.commerce_test',
    ]);
    for (const entry of removed) expect(entry).toMatch(/destroy = false/);
  });
});
