# Defender XDR custom detection CI/CD

GitHub Actions deploys Advanced Hunting custom detections to the [Defender portal](https://security.microsoft.com). PowerShell uses the supported [Microsoft Graph v1.0 detectionRules API](https://learn.microsoft.com/en-us/graph/api/security-rulesroot-post-detectionrules?view=graph-rest-1.0). Bicep and Terraform are **alternative owners of the deployment identity**, not native ARM resources for Defender rules. No Sentinel analytics rules are created.

## Repository layout

Keep this folder's contents at the root of the GitHub repository. Workflows in a subfolder of the repository will not be discovered.

- [rules](rules): reviewed JSON rule definitions with stable client-provided IDs.
- [schema](schemas/rule.schema.json): deliberately limited v1.0 subset: scheduled, device-based, alert-only detections with host mappings. Extend the schema and tests deliberately for other entity types, continuous schedules, or automated response actions.
- [PowerShell deployment](scripts/Deploy-DefenderRules.ps1): validate everything before writing, compare by ID, create/update, verify desired fields by reading back.
- [Bicep](infra/bicep/main.bicep) / [Terraform](infra/terraform/main.tf): user-assigned managed identity and GitHub environment federation.
- [validation](.github/workflows/validate.yml), [identity provisioning](.github/workflows/provision-identity.yml), [rule deployment](.github/workflows/deploy-rules.yml).

## Pipeline outputs

| Workflow | Trigger | Produces or changes |
| --- | --- | --- |
| **Validate Defender rules** | Pull requests, pushes to `main`, or manual dispatch | Offline rule and source-consistency checks, PowerShell tests, Bicep compilation, and Terraform format/validation results. It does not deploy resources or run KQL. |
| **Defender PR historical preflight** | Pull requests targeting `main` | A required check with candidate counts for added or modified rules across five four-hour hunting windows. If no rules require testing, it reports that no hunting query was needed. It does not create rules. |
| **Provision Defender deployment identity** | Manual dispatch from `main` | A managed identity and GitHub federated credential using either Bicep or Terraform, plus client, principal, and tenant IDs in the job output. A tenant administrator must separately grant Graph permission. |
| **Deploy Defender rules** | Relevant pushes to `main`, or manual dispatch from `main` | Validates rules and runs the full offline PowerShell suite before using Graph to create or update detections. Manual dispatch defaults to a read-only comparison; push runs apply changes. Production environment protections apply to both. |
| **Prepare a Defender rule for human review** | Manual dispatch | Intended to propose a disabled rule in a draft PR. The exact generator command was denied in a recent run, so PR creation is currently unreliable; use local authoring until the permission mismatch is resolved. |

Validation and preflight checks are not proof that a query detects the intended behavior or that tenant data is complete. A passing preflight on a PR without changed rules does not mean a hunting query ran. Rule deployment does not delete remote rules when files are removed. Check the `production` and `bootstrap` environment settings in GitHub: required reviewers and prevention of self-review are configured there, not enforced by these workflow files.

Changes to rules, sources, schemas, scripts, tests, or the deployment workflow itself trigger an apply run when pushed to `main`, even if the change is not to a rule. The production environment gate still applies.

## Prerequisites and trust boundaries

1. Commercial-cloud tenant with appropriate Defender licensing, Advanced Hunting data, and custom detection access. National clouds are not supported by this API.
2. GitHub repository with default branch `main`. Protect it with required validation checks and review; add CODEOWNERS for rules, scripts, and workflows.
3. Create GitHub environments **production** and **bootstrap** with required reviewers, prevent self-review, and restrict deployment branches to `main`. Environment approval features depend on GitHub plan/repository visibility.
4. Existing Azure resource group for the identity. A separate, administrator-provisioned bootstrap app or managed identity must trust:
   - issuer: `https://token.actions.githubusercontent.com`
   - audience: `api://AzureADTokenExchange`
   - subject: the exact `sub` claim emitted for the `bootstrap` environment, including immutable owner/repository IDs when present (see below).
5. Bootstrap needs Contributor on the target resource group; it does **not** need Defender permissions or tenant-admin permissions. The routine Defender identity needs **no Azure subscription RBAC role**.
6. Terraform only: existing private state storage/container with Azure AD authentication, blob versioning and restricted access. Grant bootstrap **Storage Blob Data Contributor** on the container. Hosted runners must have permitted network access to the backend. Never put storage keys in backend configuration.

No client secrets are used. Rule contents and KQL must not contain credentials or personal data. Workflows do not print Graph tokens or API response bodies. The bootstrap outputs contain non-secret identity IDs.

## One-time setup

Set environment variables in GitHub **bootstrap** (these are non-secret configuration IDs/names):

| Variable | Meaning |
| --- | --- |
| `BOOTSTRAP_CLIENT_ID` | Existing bootstrap identity client ID |
| `AZURE_TENANT_ID` | Tenant ID |
| `AZURE_SUBSCRIPTION_ID` | Subscription hosting the managed identity |
| `AZURE_RESOURCE_GROUP` | Existing target resource group |
| `DEFENDER_FEDERATED_SUBJECT` | Exact OIDC subject for the **production** environment; used to provision the Defender identity credential |
| `TF_STATE_RESOURCE_GROUP` | Terraform backend resource group (Terraform only) |
| `TF_STATE_STORAGE_ACCOUNT` | Terraform backend storage account (Terraform only) |
| `TF_STATE_CONTAINER` | Terraform backend container (Terraform only) |

Run **Provision Defender deployment identity** from `main`, choosing **bicep** or **terraform**. Do not manage the same identity with both; switching requires an explicit import/ownership migration.

Alternatively, provision locally using Azure CLI and Bicep:

```powershell
az login
az deployment group create --resource-group $env:AZURE_RESOURCE_GROUP `
  --template-file .\infra\bicep\main.bicep `
  --parameters "githubRepository=$env:GITHUB_REPOSITORY" "githubSubject=$env:DEFENDER_FEDERATED_SUBJECT"
```

### Match GitHub immutable OIDC subjects

New GitHub repositories can emit `repo:OWNER@OWNER_ID/REPOSITORY@REPOSITORY_ID:environment:NAME` instead of the older name-only subject. Entra matches the issuer, audience, and subject exactly, including case. `AADSTS700213` at `azure/login` means no matching credential was found on the identity selected by the configured client ID; interactive login in the runner is not the fix.

Check the repository configuration without retrieving a token:

```powershell
gh api repos/OWNER/REPOSITORY/actions/oidc/customization/sub
```

For this repository, the returned prefix is `repo:ybudiadi@28953525/DefenderRules-Superapps@1511918378`. Configure:

| Identity/configuration | Exact subject |
| --- | --- |
| Existing bootstrap identity's Entra federated credential | `repo:ybudiadi@28953525/DefenderRules-Superapps@1511918378:environment:bootstrap` |
| GitHub **bootstrap** variable `DEFENDER_FEDERATED_SUBJECT` | `repo:ybudiadi@28953525/DefenderRules-Superapps@1511918378:environment:production` |

In Entra, locate the app registration or user-assigned managed identity whose **client ID** equals `BOOTSTRAP_CLIENT_ID`. Add an exact-subject federated credential using issuer `https://token.actions.githubusercontent.com` and audience `api://AzureADTokenExchange`. If the GitHub wizard generates a name-only subject, use the Other issuer option to enter the exact subject. Verify the configured tenant too. The bootstrap credential must exist before the workflow can provision anything.

Push the updated provisioning files and run a new **Provision Defender deployment identity** workflow. It passes `DEFENDER_FEDERATED_SUBJECT` into either IaC alternative so the newly provisioned production credential also matches immutable subjects. Direct Bicep/Terraform users should pass `githubSubject` / `github_subject` explicitly; omitting these overrides retains the legacy name-based defaults for existing callers. Do not disable immutable subjects or introduce a wildcard to bypass the mismatch. After successful authentication, retire obsolete name-only credentials through a reviewed administrator change.

Record the returned client ID, principal/object ID, and tenant ID. A tenant administrator must then grant the managed identity Microsoft Graph's **CustomDetection.ReadWrite.All application permission**:

```powershell
az login --tenant $env:AZURE_TENANT_ID
.\scripts\Grant-GraphPermission.ps1 -PrincipalId $env:DEFENDER_PRINCIPAL_ID
```

Use an appropriately authorized administrator (for Microsoft Graph application permissions, typically Privileged Role Administrator or Global Administrator); organizational consent policies also apply. This assignment is tenant-wide, not an Azure RBAC assignment. The script resolves the permission ID from Graph rather than embedding it, and does not grant admin permissions to CI. Allow identity/permission propagation before the first run.

### Troubleshooting Graph permission setup

Run `.\scripts\Grant-GraphPermission.ps1 -PrincipalId $env:DEFENDER_PRINCIPAL_ID -WhatIf` to verify Graph reads without granting permissions. The ID must be the managed identity's **principal/object ID**, not its client ID, and Azure CLI must be signed into that identity's tenant.

The script reports the failed HTTP operation with a sanitized diagnostic:

- **Authorization denied:** use an authorized tenant administrator; activate the required role in PIM if applicable and sign in again to refresh authentication. Azure Contributor/Owner alone is not sufficient.
- **Authentication required / AADSTS code:** run `az login --tenant <tenant-id>` and complete MFA/Conditional Access requirements.
- **Service principal not found:** check the principal/object ID and tenant, then allow time for a new identity to propagate.
- **Invalid request:** check the assignment IDs. The script sends JSON from a UTF-8 temporary file to avoid PowerShell/`az.cmd` quote loss on Windows.

`-WhatIf` does not prove write authorization. Rerun without it only when ready to grant the tenant-wide application permission. Raw CLI response bodies are not logged.

Set **production** environment variables:

| Variable | Meaning |
| --- | --- |
| `DEFENDER_CLIENT_ID` | Newly provisioned managed identity client ID |
| `AZURE_TENANT_ID` | Its tenant ID |

The provisioned identity trusts exactly the configured `DEFENDER_FEDERATED_SUBJECT`. Repository/owner/environment changes require review of federation and workflow configuration.

## Rule lifecycle

1. Run each query in your tenant's Advanced Hunting and check results, query cost, and entity columns. Offline JSON validation **does not execute or compile KQL**.
2. Copy/adapt the [disabled example](rules/office-encoded-powershell.json); use a unique, stable `id`. For device tables, return the original `Timestamp`, `DeviceId`, and `ReportId`, plus all mapped columns.
3. Open a pull request. Validation checks JSON and offline deployment behavior, compiles Bicep, and validates Terraform without Azure login.
4. On `main`, manually run **Deploy Defender rules** with `plan=true` for read-only comparison. The protected environment approval still applies.
5. Merge rule changes to `main`; after validation and production approval, the deployment job creates or patches by ID and verifies the saved desired fields. Initially the sample remains **disabled**. Enable only after tuning and review.

### Author a rule from KQL

In VS Code Copilot Chat, select an editing agent and run `/prepare-defender-rule` with your KQL. The prompt asks Copilot to recommend a description, severity, schedule, and MITRE tactic and parent technique, explain uncertainty, and request your approval. Recommendations are not authoritative: verify the MITRE mapping, query, alert noise, schedule, and entity columns in your tenant. The prompt does not call an AI service itself; it uses the selected Copilot agent. Do not include secrets or personal data in queries.

After you approve the proposed metadata, the agent creates two files outside `rules/`:

- `rule-sources/<id>.kql`: the query. Use a single supported table, preserve `Timestamp`, `DeviceId`, `ReportId`, and mapped columns, and follow the historical preflight restrictions below.
- `rule-sources/<id>.metadata.json`: the normal rule JSON **without** `queryCondition`. Its `id` must match both filenames. Specify the display name, status, schedule, alert template, host mappings, and tactics as required by the [schema](schemas/rule.schema.json); use a unique alert title and begin with `status: "disabled"`. The generator requires parent technique IDs (such as `T1059`, not `T1059.001`); it cannot verify that the parent is valid for the chosen tactic.

The agent previews the exact JSON, asks for your approval, then generates it. You can perform those steps yourself:

```powershell
.\scripts\New-DefenderRule.ps1 -Id my-rule
# Review the complete preview before writing; -Write can replace an existing rule with the same ID.
.\scripts\New-DefenderRule.ps1 -Id my-rule -Write
.\scripts\New-DefenderRule.ps1 -Check
.\scripts\Deploy-DefenderRules.ps1 -ValidateOnly
```

Commit both source files and `rules/<id>.json` in the same PR. The `rules` check and deployment validation reject missing source pairs or JSON that differs from the generated output. Line endings are normalized and trailing line breaks in KQL are omitted. Existing JSON-only rules remain supported and are not checked against KQL sources; do not remove a source pair to bypass review. Protect scripts, workflows, source files, and rules with appropriate reviewers. The historical preflight still checks the changed JSON, not the source files, and uses trusted base code. Configure the GitHub ruleset to require the checks and approval: local approval of a preview is not a PR review or production deployment approval.

### Generate a draft PR in GitHub

The [agentic workflow](.github/workflows/prepare-kql-rule.md) runs manually in GitHub Actions. Copilot recommends metadata and opens a **draft** PR with a disabled rule; it cannot approve, merge, or deploy it. This is separate from the VS Code prompt. Commit and merge the workflow source, its compiled `.lock.yml`, the KQL generator, its tests, and the existing historical preflight dependencies through a reviewed PR before trying to run it.

Setup for a personal GitHub repository:

1. Enable GitHub Actions and Copilot CLI access. Create a fine-grained PAT for your user account with **Copilot Requests: Read** and store it as the Actions secret `COPILOT_GITHUB_TOKEN`. Do not paste the token into a file, command history, issue, or log.
2. Create and install a dedicated GitHub App on **only this repository**. Grant the permissions requested by the compiled workflow: **Actions: Read**, **Contents: Read and write**, **Issues: Read and write**, and **Pull requests: Read and write**. Store its client ID as Actions variable `DEFENDER_RULE_PR_APP_CLIENT_ID` and its private key as Actions secret `DEFENDER_RULE_PR_APP_PRIVATE_KEY`. The App publishes the draft PR and a CI-trigger commit; it must not have ruleset bypass or production environment access.
3. Configure `rules`, `terraform`, and `Defender historical preflight` as required status checks in the `main` ruleset, require an independent review, and retain the separate `production` environment approval. The `preflight` environment and hunting identity must already be configured. Verify these protections actually apply to the App's PRs.

From **Actions → Prepare a Defender rule for human review → Run workflow**, select `main`, enter a new lowercase `rule_id`, the KQL, and any useful detection context, and run it. Do not enter credentials, personal data, or sensitive tenant information: workflow inputs, source files, PRs, logs, artifacts, and the configured Copilot service can expose submitted content. Review your organization's data-handling and Copilot terms before enabling the workflow. The workflow uses a 50-AI-credit per-run inference limit; Actions and model usage may incur charges.

The agent proposes one draft PR containing the KQL, metadata, and generated JSON. The local generator rejects existing IDs, enabled status, and query shapes unsupported by historical preflight; it does not run a live hunt or verify the MITRE mapping. Compare the PR's query with the submitted input, inspect the JSON and recommendations, mark the PR ready, and have a separate reviewer approve only after all required checks pass. The model and its instructions are not a security boundary: retain human review and do not give the App bypass privileges. A merge can trigger production deployment, subject to your environment protections; a disabled rule can still be created in Defender.

The generator is allowlisted only as a standalone shell command. If the agent reports a permission denial, inspect the denied command in the run's agent log; commands combined with `cd`, pipes, or redirection can be rejected. The exact standalone command was also denied in run 52120208660; the reason for the permission mismatch is not established, and the workflow may fail without creating a PR. Do not broaden the PowerShell allowlist to bypass a denial. Until the mismatch is resolved, use the [local authoring steps](#author-a-rule-from-kql) and open a draft PR for the three generated files. Avoid repeated agentic workflow runs solely to retry the same denial, because they consume AI credits.

The workflow uses [GitHub Agentic Workflows](https://docs.github.com/en/actions/tutorials/develop-agentic-workflows-in-github-actions). After editing its Markdown, regenerate the lock with `gh aw compile prepare-kql-rule --dir .github\workflows` using gh-aw 1.4.8, review the generated actions and secrets, and include both files in the PR. The compiler-generated workflow uses pinned actions and references the Copilot token and App private key only as GitHub secrets. The App key is used by downstream publication jobs, not provided to the agent. Review the compiled lock, requested App permissions, model data handling, and any newly introduced actions or secrets before enabling it.

For the initial PR security review, the compiler adds `COPILOT_GITHUB_TOKEN` and `DEFENDER_RULE_PR_APP_PRIVATE_KEY` plus optional gh-aw GitHub/telemetry secret references. It pins `actions/checkout`, `actions/create-github-app-token`, `actions/download-artifact`, `actions/github-script`, `actions/setup-node`, `actions/upload-artifact`, and `github/gh-aw-actions/setup`, and digest-pinned gh-aw containers. No redirects are configured by the authored workflow. The upstream action implementations, container contents, model data handling, and live credential isolation have not been independently audited; a human should review them and the compiled lock before enabling the workflow.

### Local historical preflight before opening a PR

[New-DefenderPullRequest.ps1](scripts/New-DefenderPullRequest.ps1) tests committed, added or modified rule JSON files against live Advanced Hunting data before calling `gh pr create`. For each changed rule it fixes one UTC end time and runs **five sequential, non-overlapping, four-hour windows** (20 hours total). It sums the matching rows; each rule passes only after all five windows complete and its total is **less than five**. The script prints only rule IDs and counts, not query results. It does not create, enable, or run Defender detections.

The [GitHub historical preflight](.github/workflows/pr-backtest.yml) uses the same window count and threshold. It runs trusted code from the PR base, so changes to the backtest take effect there only after they are merged into `main`.

These are **estimated alert candidates**, not actual alerts: normal hourly rules use overlapping lookbacks, and alert generation, deduplication, caps, and processing can differ. This is a noise estimate, not a measure of detection effectiveness; independently test known-positive scenarios. A 20-hour lookback can miss intermittent activity visible over longer periods. Confirm that your tenant has retained and ingested **at least 20 hours** of data for every queried table and that your account has access to the full intended device/data scope. A zero count cannot prove data completeness. Allow for ingestion delay. `-ConfirmCoverage` records your acknowledgment; it cannot verify coverage.

Prerequisites:

1. PowerShell 7.4+, Git, GitHub CLI authenticated with permission to open PRs, and Azure CLI.
2. Sign in to the correct Defender tenant using a user with appropriate Defender Advanced Hunting data permissions and the delegated Microsoft Graph **ThreatHunting.Read.All** permission, with any required administrator consent. For example:

   ```powershell
   az login --tenant "<tenant-id>" --scope "https://graph.microsoft.com/ThreatHunting.Read.All" --allow-no-subscriptions
   ```

   Organizational policies and the Azure CLI application's consent configuration may require administrator action; a successful login alone does not establish hunting access. Do not grant the deployment identity extra permission just for this local check.
3. Use a committed feature branch pushed to `origin`, with a clean tracked working tree and no untracked files under `rules`. The script fetches `origin/main`, compares the branch's committed rules against its merge base with `main`, and rechecks local/remote branch tips and cleanliness immediately before creating the PR. Deleted rules have no query to backtest. If no rules are added or modified, it opens the PR without a hunting query.

```powershell
git switch -c feature/my-rule
# Edit and test rules, then commit and push the feature branch.
git add rules\my-rule.json
git commit -m "Add custom detection" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
git push -u origin feature/my-rule

.\scripts\New-DefenderPullRequest.ps1 -Title "Add custom detection" `
  -Body "Describe the rule and its validation." -ConfirmCoverage
```

Each supported query must contain a single `DeviceEvents`, `DeviceProcessEvents`, `DeviceNetworkEvents`, `DeviceFileEvents`, `DeviceRegistryEvents`, or `DeviceLogonEvents` table, followed by simple `where` column-to-literal comparisons or literal lists and one final `project` of unmodified column names including `Timestamp`, `DeviceId`, and `ReportId`. The [example rule](rules/office-encoded-powershell.json) is supported. Joins, `let`, `ago()`, `now()`, aggregation, row limits, computed columns, and complex predicates are rejected rather than evaluated incorrectly. The script inserts half-open timestamp bounds **before** the filters and uses a server-side count. Unsupported valid KQL requires a separately reviewed backtest approach; it is not silently passed.

Authentication errors, invalid/incomplete responses, unsupported queries, changed branch tips, and exhausted retries stop PR creation. The hunting API can throttle requests; five calls per rule can take time and consume tenant quota. Counts can change on a rerun as data arrives. This local command is **not a GitHub enforcement rule**: users can bypass it with the GitHub UI or `gh pr create`. Use a separate required GitHub status check if enforcement before merge is needed. There remains a small race between the final remote-tip check and GitHub processing PR creation; reviewers must confirm the tested commit.

There is no automatic deletion. Removing a file leaves its remote rule intact; disable the rule in JSON before removal, or delete explicitly in the portal. Changing an ID creates a different rule. Existing portal rules should be adopted only after exporting/reviewing their actual IDs and configuration.

PATCH preserves omitted properties. Removing an optional JSON property is not a request to clear it. Existing automated response actions or unsupported entity mappings are not automatically removed; review and clear these explicitly before adopting an existing rule.

Rollback: revert the relevant JSON change through a reviewed PR and redeploy. Deployments are not transactional: if a later rule fails, earlier verified writes remain. Correct the failure and rerun; unchanged rules are skipped. Read/PATCH throttling receives bounded retries; POST failures are not retried because creation may already have succeeded. After an ambiguous create failure, rerun a read-only plan first. Persistent read-back drift fails deployment rather than reporting success.

## Local validation

PowerShell 7.4+, Azure CLI with Bicep, and Terraform **1.14.3** are required for their respective commands. The AzureRM provider is pinned and its checksum lock file is committed.

```powershell
.\scripts\Deploy-DefenderRules.ps1 -ValidateOnly
.\tests\DefenderRules.Tests.ps1
.\tests\Grant-GraphPermission.Tests.ps1
.\tests\DefenderBacktest.Tests.ps1
.\tests\New-DefenderRule.Tests.ps1
az bicep build --file .\infra\bicep\main.bicep --stdout
terraform -chdir=infra\terraform init -backend=false -lockfile=readonly
terraform -chdir=infra\terraform validate
```

Authenticated local plan/apply uses `.\scripts\Deploy-DefenderRules.ps1 -Plan` / `.\scripts\Deploy-DefenderRules.ps1`. Local users must have the delegated Graph permission and appropriate Defender RBAC permissions; a pipeline managed identity uses the application permission instead.

## Verification status

Verified locally: 12 offline deployment/validation cases, PowerShell parsing, Bicep compilation, Terraform formatting and validation with a read-only provider lock, and all three workflow files with actionlint.

Offline checks do not prove tenant licensing, permission propagation, KQL validity, or live Defender acceptance. Complete bootstrap and run a protected plan/deployment in your tenant to verify those. The workflows intentionally perform no live deployment merely from creating these files.
