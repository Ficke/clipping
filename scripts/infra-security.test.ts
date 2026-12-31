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

interface EdgeRequest { method: string; uri: string }
interface EdgeResponse {
  statusCode: number;
  headers: Record<string, { value: string }>;
  body: { encoding: string; data: string };
}

/** Load the CloudFront Function source exactly as Terraform will publish it. */
function apiGuard(): (event: { request: EdgeRequest }) => EdgeRequest | EdgeResponse {
  const resource = block(main, 'resource "aws_cloudfront_function" "api_guard"');
  const code = resource.match(/<<-EOT\n([\s\S]*?)\n\s*EOT/)?.[1];
  if (!code) throw new Error('api_guard has no heredoc code');
  return new Function(`${code}\nreturn handler;`)();
}

describe('edge API guard', () => {
  const handler = apiGuard();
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
        expect(JSON.parse(response.body.data)).toEqual({ error: 'Method not allowed.' });
      }
    }
  });

  test('answers unrouted paths with a minimal 404', () => {
    for (const uri of ['/api/', '/api', '/api/nope', '/api/checkout/extra', '/api/constructor', '/api/__proto__']) {
      const response = handler({ request: { method: 'GET', uri } }) as EdgeResponse;
      expect(response.statusCode).toBe(404);
      expect(JSON.parse(response.body.data)).toEqual({ error: 'Not found.' });
    }
  });

  test('runs on the api/* behavior', () => {
    const api = block(main, 'path_pattern               = "api/*"');
    expect(api).toContain('aws_cloudfront_function.api_guard.arn');
  });
});

describe('response headers', () => {
  test('every cache behavior has a response headers policy', () => {
    const behaviors = [
      ...blocks(main, 'ordered_cache_behavior {'),
      block(main, 'default_cache_behavior {'),
    ];
    expect(behaviors.length).toBe(4);
    for (const behavior of behaviors) expect(behavior).toContain('response_headers_policy_id');
  });

  test('the API and media behaviors use the intended policies', () => {
    expect(block(main, 'path_pattern               = "api/*"'))
      .toContain('aws_cloudfront_response_headers_policy.security["site"].id');
    expect(block(main, 'path_pattern               = "media/*"'))
      .toContain('aws_cloudfront_response_headers_policy.security["media"].id');
  });

  test('HSTS is preloadable, COOP is site-wide, CORP covers media', () => {
    const policy = block(main, 'resource "aws_cloudfront_response_headers_policy" "security"');
    expect(policy).toMatch(/preload\s+= true/);
    expect(policy).toMatch(/include_subdomains\s+= true/);
    expect(policy).toMatch(/access_control_max_age_sec = 31536000/);
    expect(policy).toContain('"Cross-Origin-Opener-Policy"');
    expect(policy).toContain('value    = "same-origin"');
    expect(block(main, 'media = {')).toContain('corp     = "same-site"');
  });

  test('strips API Gateway and S3 implementation headers', () => {
    const start = main.indexOf('removed_response_headers = [');
    const listed = [...main.slice(start, main.indexOf(']', start)).matchAll(/"([^"]+)"/g)].map((m) => m[1]!);
    for (const header of ['x-amzn-trace-id', 'x-amz-apigw-id']) expect(listed).toContain(header);
    // CloudFront rejects a policy that removes any of these ("Headers that you
    // can't remove", CloudFront Developer Guide, understanding response headers
    // policies). terraform validate cannot catch it; only the apply fails.
    const protectedHeader = new RegExp(
      '^(' +
        [
          'connection', 'content-encoding', 'content-length', 'expect', 'host', 'keep-alive',
          'proxy-authenticate', 'proxy-authorization', 'proxy-connection', 'trailer',
          'transfer-encoding', 'upgrade', 'via', 'warning', 'x-accel-buffering',
          'x-accel-charset', 'x-accel-limit-rate', 'x-accel-redirect', 'x-amz-cf-.*',
          'x-amzn-auth', 'x-amzn-cf-billing', 'x-amzn-cf-id', 'x-amzn-cf-xff',
          'x-amzn-errortype', 'x-amzn-fle-profile', 'x-amzn-header-count',
          'x-amzn-header-order', 'x-amzn-lambda-integration-tag', 'x-amzn-requestid',
          'x-edge-.*', 'x-forwarded-proto', 'x-real-ip',
        ].join('|') +
        ')$',
      'i',
    );
    expect(listed.filter((header) => protectedHeader.test(header))).toEqual([]);
    expect(main).toContain('remove_headers_config');
  });

  test('the CSP pins script-src and keeps the GA beacon wildcards', () => {
    expect(main).toContain(`"script-src 'self' https://www.googletagmanager.com"`);
    expect(main).not.toContain(`script-src 'self' https://*.`);
    expect(main).toContain('connect-src \'self\' https://*.google-analytics.com');
    expect(main).toContain(`"form-action 'self' https://checkout.stripe.com"`);
  });
});

describe('edge and API abuse limits', () => {
  test('the distribution has a WAF with per-IP limits on checkout and /api/*', () => {
    expect(main).toContain('web_acl_id          = aws_wafv2_web_acl.site.arn');
    expect(waf).toContain('scope       = "CLOUDFRONT"');
    expect(waf).toContain('search_string         = "/api/checkout"');
    expect(waf).toContain('search_string         = "/api/"');
    expect(waf.match(/aggregate_key_type\s+= "IP"/g)?.length).toBe(3);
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
