/**
 * Content Security Policy (CSP) that the edge sends with every page. It must
 * match `content_security_policy` in infra/main.tf; a contract test compares them.
 */
export const CONTENT_SECURITY_POLICY_DIRECTIVES = [
  "default-src 'none'",
  "script-src 'self' https://www.googletagmanager.com",
  "style-src 'self' 'unsafe-inline'",
  "img-src 'self' https://*.google-analytics.com https://*.googletagmanager.com",
  "font-src 'self'",
  "connect-src 'self' https://*.google-analytics.com https://*.analytics.google.com https://*.googletagmanager.com",
  "frame-ancestors 'none'",
  "base-uri 'none'",
  "form-action 'self' https://checkout.stripe.com",
];

/** The policy for a `<meta>` element, where browsers ignore `frame-ancestors`. */
export const META_CONTENT_SECURITY_POLICY = CONTENT_SECURITY_POLICY_DIRECTIVES
  .filter((directive) => !directive.startsWith('frame-ancestors'))
  .join('; ');
