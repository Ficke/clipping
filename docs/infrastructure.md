# Infrastructure changes

Everything in `infra/`, including the three commerce Lambdas it packages, is
applied by the **Infrastructure** workflow (`.github/workflows/infra.yml`). The
static site still deploys separately through the **Deploy** workflow and
CodeBuild. Nobody applies Terraform from a laptop except in the one-time
bootstrap and the break-glass procedure below.

## How a change ships

1. Open a pull request. CI runs the tests, builds the Lambdas, and checks
   `terraform fmt` and `terraform validate`. It has no AWS access: the
   repository is public and pull requests can come from forks.
2. Merge to `main`. If the merge touches `infra/`, `lambda/`, `commerce/`,
   `shared/`, or the dependencies, the **plan** job runs with a read-only role
   and prints the plan to its log.
3. Read the plan in the **Plan** step log. Check every replacement (`-/+`) and
   destroy (`-`), and that the counts match what the change should do.
4. Approve the waiting **apply** job (environment `production`). It re-plans,
   stops if that plan differs from the one you read, applies it, and fails
   unless a follow-up plan shows no changes.

To re-plan without a code change (for example after drift), run the workflow
from the Actions tab. If you do not approve, the run expires and nothing is
applied. Runs are serialized, and state is locked in S3 while one runs.

## What protects it

- **Short-lived credentials.** Each job assumes an IAM role through GitHub
  OIDC. There are no stored AWS keys.
- **Environment-bound trust.** The plan role trusts only the `terraform-plan`
  environment and the apply role only `production` (`infra/terraform-ci.tf`).
  Both environments admit only `main`, and `production` requires the owner's
  approval, so a branch, fork, or pull request cannot assume either role.
- **Least privilege.** The plan role is `ReadOnlyAccess` minus photographs,
  orders, logs, and secrets. The apply role is limited to this project's
  services and resource names, and it can never read SSM parameters or orders.
  It can change this project's IAM roles, including its own, which is why it
  sits behind approval.
- **Reviewed plan is the applied plan.** Plan files contain unredacted values,
  so they never leave the runner. The apply job compares a digest of its own
  plan with the reviewed one instead of downloading a plan.
- **No secrets in state.** The Stripe and token parameters are created outside
  Terraform; see below.

Because the repository is public, so are workflow logs. Terraform redacts
values marked sensitive, and the AWS account ID is masked, but resource names
and the shape of the change are visible to anyone.

## Secrets

The SecureString parameters `/adamficke-com/commerce`,
`/adamficke-com/commerce-webhook`, and `/adamficke-com/commerce-test` are
created and written with the AWS CLI, never with Terraform. If Terraform
managed them, even with a placeholder value and `ignore_changes`, the AWS
provider would read each one back decrypted on every refresh and store it in
state. Terraform only refers to them by name.

To create one in a new account:

```sh
aws ssm put-parameter --type SecureString --name /adamficke-com/commerce \
  --value file:///dev/stdin   # paste the JSON, then Ctrl-D
```

Rotation runbooks are in [commerce-operations.md](commerce-operations.md).

## One-time setup

Done once, from a trusted machine with administrator credentials, because
the workflow's roles must exist before the workflow can assume them.

1. Apply locally with the break-glass procedure below. Among other things this
   creates `adamficke-com-terraform-plan` and `adamficke-com-terraform-apply`,
   and moves the SSM parameters out of state.
2. In GitHub, **Settings → Environments**:
   - `terraform-plan`: deployment branches limited to `main`. No reviewers.
   - `production`: required reviewer is the owner, with **Prevent self-review**
     off (a sole maintainer approves their own runs), and deployment branches
     limited to `main`.
3. In **Settings → Secrets and variables → Actions → Variables**, add
   `TERRAFORM_PLAN_ROLE_ARN` and `TERRAFORM_APPLY_ROLE_ARN` with the values of
   `terraform -chdir=infra output -raw terraform_plan_role_arn` and
   `terraform_apply_role_arn`. Until these exist the workflow skips itself.
4. Run the workflow from the Actions tab. The plan should report no changes.
5. Remove the secrets that earlier state versions captured; see
   [Purging secrets from old state](#purging-secrets-from-old-state).

## Break-glass apply

Use only for the bootstrap, or when the workflow itself cannot run (for
example, the apply role is broken). Afterwards, let the workflow run once so it
confirms there is no drift.

```sh
git switch main && git pull && git status   # must be clean and current
aws login
bun install --frozen-lockfile
bun run lambda:build
terraform -chdir=infra init
terraform -chdir=infra apply                # review the diff, then yes
terraform -chdir=infra plan                 # expect: No changes
```

Apply interactively rather than saving a plan file: a saved plan contains
unredacted values. Never use `terraform show -json` or `terraform state pull`
on a shared screen for the same reason.

## Purging secrets from old state

Before the SSM parameters left Terraform, every refresh copied their decrypted
values into state, and the state bucket keeps old versions. After the bootstrap
apply, confirm the current state is clean without printing it, then delete
the older versions:

```sh
bucket=adamficke-com-tfstate key=site/terraform.tfstate
aws s3 cp "s3://$bucket/$key" - | grep -c -E 'rk_(live|test)_|sk_(live|test)_|whsec_'   # expect 0

aws s3api list-object-versions --bucket "$bucket" --prefix "$key" \
  --query 'Versions[?Key==`'"$key"'` && IsLatest==`false`].VersionId' --output text |
  tr '\t' '\n' | while read -r version; do
    [ -n "$version" ] && aws s3api delete-object --bucket "$bucket" --key "$key" --version-id "$version"
  done
```

Also delete any `infra/*.tfstate*` or `errored.tfstate` files on machines that
have run Terraform. Then rotate what was exposed: the live restricted API key,
the webhook signing secret and read key, and the download token key (rotating
it voids download links issued in the previous seven days).
