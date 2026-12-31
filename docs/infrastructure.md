# Infrastructure changes

Everything in `infra/`, including the three commerce Lambdas it packages, is
applied by hand from the owner's machine. CI never has AWS access: it checks
`terraform fmt` and `terraform validate` only. The static site deploys
separately, through the **Deploy** workflow and CodeBuild.

The rule: **after a change to `infra/`, `lambda/`, `commerce/`, `shared/`, or
the dependencies merges, apply it the same day.** Until it is applied, `main`
describes infrastructure that does not exist.

## Applying a change

From a clean, current checkout of `main`:

```sh
git switch main && git pull --ff-only
git status                                  # must be clean
aws login
bun install --frozen-lockfile
bun run lambda:build                        # Terraform zips these bundles
terraform -chdir=infra init
terraform -chdir=infra apply
```

Read the plan before typing `yes`:

- The summary counts match what the change should do.
- Every replacement (`-/+`) and destroy (`-`) is expected. Stop on any you
  cannot explain, especially for buckets, the orders table, the certificate,
  or the distribution.
- Nothing unrelated to the change appears. Unrelated changes mean drift; see
  below.

Then confirm AWS matches the code:

```sh
terraform -chdir=infra plan                 # expect: No changes
```

CloudFront changes take several minutes to reach every edge. After an edge or
header change, check the live site with ordinary requests, for example
`curl -sI https://adamficke.com/`.

### Why this way

- **Build from `main`, clean.** Terraform zips whatever is in `dist-lambda/`,
  so a dirty tree or a stale build ships code that is not in `main`. Bun
  builds are reproducible, so a clean build of `main` makes no Lambda changes.
- **`--frozen-lockfile` and the committed `.terraform.lock.hcl`** keep
  dependency and provider versions the same as CI's.
- **Interactive apply, no saved plan.** A plan file contains every value in
  unredacted form, including the origin verification secrets. If you must save
  one, keep it off disk that is backed up or synced, and delete it right after.
- **Change defaults in code, not with `-var`.** A `-var` that is not committed
  is undone by the next apply. The one exception is the deliberate two-step
  rotation in [commerce-operations.md](commerce-operations.md).
- **Never print state.** `terraform show -json`, `terraform state pull`, and
  `terraform output -json` print sensitive values. Use them only when needed,
  never on a shared screen, and never paste the output anywhere.

## Drift

Run `terraform -chdir=infra plan` before starting infrastructure work. If it
shows changes you did not make:

- If `main` has unapplied changes, apply them first.
- If someone changed AWS in the console, put the change into code and apply,
  or apply to revert it. Do not leave it.

## CloudFront plan

The distribution, its web ACL, and the `adamficke.com` hosted zone are on
CloudFront's
[Free flat-rate plan](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/flat-rate-pricing-plan.html):
$0 a month, including the firewall, with no overage charges. The allowance is
1 million requests and 100 GB a month; sustained use above it can slow delivery
but never adds a charge. Terraform manages the subscription in
`infra/pricing-plan.tf`. Never change its tier from `FREE`: every other tier
costs money.

To leave the plan, remove that resource and apply. Free plans cancel
immediately, and the site returns to pay-as-you-go: about $7 a month for the
firewall and $0.50 for the hosted zone. While the plan is active, AWS refuses to
remove the web ACL or delete the distribution or zone.

The plan shapes the configuration:

- **Response headers.** Custom response headers policies are not included. The
  `security_headers` function sets the full set, and the AWS-managed
  SecurityHeadersPolicy is the baseline underneath. CloudFront skips the
  function when an origin answers 400 or higher, so those responses have no
  Content Security Policy, Permissions-Policy, or Cross-Origin-Opener-Policy
  header, allow same-origin framing, and send a shorter
  Strict-Transport-Security value. The 404 page carries its policy in a
  `<meta>` element instead.
- **Firewall.** At most five rules, with no custom block responses and no
  path, method, header, or regular expression matches. A per-IP limit can only
  cover the whole site, and a blocked request gets a plain 403.
- **Logs.** CloudFront access logs are not included. Firewall metrics and
  sampled requests remain in the WAF console.
- **Price class.** Only `PriceClass_All`. AWS's plan documentation omits this;
  subscribing with another class fails as "not eligible for this subscription
  tier".
- **Behaviors.** At most five cache behaviors, using AWS-managed cache and
  origin request policies only.

## Secrets

The SecureString parameters `/adamficke-com/commerce`,
`/adamficke-com/commerce-webhook`, and `/adamficke-com/commerce-test` are
created and updated with the AWS CLI, never with Terraform. If Terraform
managed them, even with a placeholder value and `ignore_changes`, the AWS
provider would read each one back decrypted on every refresh and store it in
state. Terraform only refers to them by name.

To create or replace one, reading the JSON from the terminal so it never lands
in shell history or a file:

```sh
aws ssm put-parameter --type SecureString --overwrite \
  --name /adamficke-com/commerce --value file:///dev/stdin
# paste the JSON, then Ctrl-D
```

Omit `--overwrite` when creating a parameter for the first time. Rotation
runbooks are in [commerce-operations.md](commerce-operations.md).

## One-time cleanup: secrets in old state

Before the parameters left Terraform, every refresh copied their decrypted
values into state, and the state bucket keeps every version. Do this once,
after the first apply that includes the `removed` blocks in
`infra/commerce.tf` (that apply reports the three parameters as no longer
managed; it does not delete them).

1. Confirm the current state is clean without printing it:

   ```sh
   bucket=adamficke-com-tfstate key=site/terraform.tfstate
   aws s3 cp "s3://$bucket/$key" - | grep -c -E 'rk_(live|test)_|sk_(live|test)_|whsec_'
   # expect 0
   ```

2. Delete the older versions:

   ```sh
   aws s3api list-object-versions --bucket "$bucket" --prefix "$key" \
     --query 'Versions[?Key==`'"$key"'` && IsLatest==`false`].VersionId' --output text |
     tr '\t' '\n' | while read -r version; do
       [ -n "$version" ] && [ "$version" != None ] &&
         aws s3api delete-object --bucket "$bucket" --key "$key" --version-id "$version"
     done
   ```

3. Delete any `infra/*.tfstate*` or `errored.tfstate` files on machines that
   have run Terraform.

4. Rotate what was exposed. Old versions may have been copied before they
   were deleted, so treat every value as leaked.

   **`/adamficke-com/commerce`.** In the Stripe Dashboard (live mode), create
   a restricted key with the same permissions as the current Checkout key.
   Then write a new document that keeps `stripeProductId` and replaces the
   other two fields:

   ```sh
   name=/adamficke-com/commerce
   product=$(aws ssm get-parameter --name "$name" --with-decryption \
     --query Parameter.Value --output text | jq -r .stripeProductId)
   read -rs STRIPE_API_KEY && export STRIPE_API_KEY   # paste the new rk_live_ key
   DOWNLOAD_TOKEN_KEY=$(openssl rand -base64 32) PRODUCT="$product" \
     jq -n '{stripeApiKey: env.STRIPE_API_KEY, stripeProductId: env.PRODUCT,
             downloadTokenKey: env.DOWNLOAD_TOKEN_KEY}' |
     aws ssm put-parameter --type SecureString --overwrite --name "$name" \
       --value file:///dev/stdin
   unset STRIPE_API_KEY
   ```

   Wait five minutes for the Lambda secret cache, open the store, and confirm
   that **Buy** reaches Stripe Checkout (no need to pay). Then delete the old
   key in Stripe. The new download token key voids links issued in the
   previous seven days; reissue any a buyer asks for with
   [Sending a new download link](commerce-operations.md#sending-a-new-download-link).

   **`/adamficke-com/commerce-webhook`.** Follow
   [Rotating the Stripe webhook secret](commerce-operations.md#rotating-the-stripe-webhook-secret),
   and in the same document replace `stripeReadApiKey` with a new restricted
   read-only key. Delete the old read key in Stripe once the test event
   succeeds.

   **`/adamficke-com/commerce-test`** holds test-mode keys only. Roll them in
   the Stripe sandbox when convenient.
