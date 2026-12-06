import { describe, expect, test } from 'bun:test';
import { readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';

/**
 * Contract for how Terraform reaches AWS (docs/infrastructure.md). These are
 * the properties that keep a public repository's CI from being able to
 * change, or read secrets from, production.
 */

const repoRoot = path.resolve(import.meta.dir, '..');
const read = (...parts: string[]) => readFileSync(path.join(repoRoot, ...parts), 'utf8');
const workflow = read('.github', 'workflows', 'infra.yml');
const prWorkflow = read('.github', 'workflows', 'pr.yml');
const ci = read('infra', 'terraform-ci.tf');
const infraSources = readdirSync(path.join(repoRoot, 'infra'))
  .filter((file) => file.endsWith('.tf'))
  .map((file) => read('infra', file))
  .join('\n');

/** The text of one top-level job in the workflow. */
function job(name: string): string {
  const start = workflow.indexOf(`\n  ${name}:\n`);
  if (start < 0) throw new Error(`missing job ${name}`);
  const next = workflow.slice(start + 1).search(/\n  [a-z][\w-]*:\n/);
  return next < 0 ? workflow.slice(start) : workflow.slice(start, start + 1 + next);
}

describe('Infrastructure workflow', () => {
  test('runs only for main, one run at a time, never cancelling an apply', () => {
    expect(workflow).toContain('branches: [main]');
    expect(workflow).toMatch(/concurrency:\n\s+group: terraform\n\s+cancel-in-progress: false/);
    expect(job('plan')).toContain("github.ref == 'refs/heads/main'");
  });

  test('plans in a read-only environment and applies only behind approval', () => {
    expect(job('plan')).toContain('environment: terraform-plan');
    expect(job('plan')).toContain('vars.TERRAFORM_PLAN_ROLE_ARN');
    expect(job('plan')).not.toContain('terraform -chdir=infra apply');
    expect(job('apply')).toContain('environment: production');
    expect(job('apply')).toContain('needs: plan');
    expect(job('apply')).toContain('vars.TERRAFORM_APPLY_ROLE_ARN');
  });

  test('applies only the plan that matches the reviewed digest, then checks drift', () => {
    const apply = job('apply');
    const guard = apply.indexOf('"$digest" != "$REVIEWED_DIGEST"');
    const applyStep = apply.indexOf('terraform -chdir=infra apply -lock-timeout=5m tfplan');
    expect(guard).toBeGreaterThan(0);
    expect(applyStep).toBeGreaterThan(guard);
    expect(apply.slice(applyStep)).toContain('plan -lock-timeout=5m -detailed-exitcode');
  });

  test('never moves plan files off the runner or into the public summary', () => {
    expect(workflow).not.toContain('upload-artifact');
    expect(workflow).not.toContain('show -json');
    expect(workflow).not.toMatch(/show[^\n]*>>\s*"?\$GITHUB_STEP_SUMMARY/);
    expect(workflow).not.toContain('auto-approve');
  });

  test('masks the account ID and does not persist the checkout token', () => {
    expect(workflow.match(/mask-aws-account-id: true/g)?.length).toBe(2);
    expect(workflow.match(/persist-credentials: false/g)?.length).toBe(2);
  });

  test('pull request CI still has no way to obtain AWS credentials', () => {
    const code = prWorkflow.replace(/#.*$/gm, '');
    expect(code).not.toContain('id-token: write');
    expect(code).not.toContain('configure-aws-credentials');
  });
});

describe('Terraform CI roles', () => {
  test('each role trusts exactly one GitHub environment', () => {
    expect(ci).toContain('plan  = "terraform-plan"');
    expect(ci).toContain('apply = "production"');
    expect(ci).toContain('"repo:${var.github_repository}:environment:${each.value}"');
    const subjects = [...ci.matchAll(/variable = "token\.actions\.githubusercontent\.com:sub"\s+values\s+= \[([^\]]*)\]/g)];
    expect(subjects.map((match) => match[1])).toEqual(['"repo:${var.github_repository}:environment:${each.value}"']);
    expect(ci).not.toContain('StringLike');
  });

  test('neither role can read secrets, and the plan role cannot read data', () => {
    expect(ci).toContain('sid    = "DenySecretReads"');
    expect(ci).toContain('sid    = "DenySecrets"');
    expect(ci).toContain('sid    = "DenyDataReads"');
    expect(ci).toContain('sid    = "DenyOrderReads"');
    expect(ci).toContain('sid    = "DenyOrderData"');
  });
});

describe('secrets stay out of Terraform state', () => {
  test('no SSM parameter is a Terraform resource or data source', () => {
    const declared = [...infraSources.matchAll(/^(resource|data) "aws_ssm_parameter"/gm)];
    expect(declared).toEqual([]);
    for (const name of ['commerce', 'commerce_webhook', 'commerce_test']) {
      expect(infraSources).toContain(`from = aws_ssm_parameter.${name}`);
    }
    expect(infraSources.match(/destroy = false/g)?.length).toBeGreaterThanOrEqual(3);
  });
});
