import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import path from 'node:path';

const read = (file: string) => readFileSync(path.join(import.meta.dir, '..', file), 'utf8');

describe('analytics never sees checkout credentials', () => {
  test('the purchase page opts out and the layout honors it', () => {
    expect(read('src/pages/purchase/index.astro')).toContain('analytics={false}');
    expect(read('src/layouts/Layout.astro')).toContain(
      '{analytics && <script src="../scripts/analytics.ts"></script>}',
    );
  });

  test('the sanitized location is set for every event, not only page_view', () => {
    const source = read('src/scripts/analytics.ts');
    const config = source.slice(source.indexOf("gtag('config'"), source.indexOf("gtag('event', 'page_view'"));
    expect(config).toContain('page_location: safePageLocation()');
  });
});
