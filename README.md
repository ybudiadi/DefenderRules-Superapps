# Defender XDR custom detection CI/CD

GitHub Actions deploys Advanced Hunting custom detections to the [Defender portal](https://security.microsoft.com). PowerShell uses the supported [Microsoft Graph v1.0 detectionRules API](https://learn.microsoft.com/en-us/graph/api/security-rulesroot-post-detectionrules?view=graph-rest-1.0). Bicep and Terraform are **alternative owners of the deployment identity**, not native ARM resources for Defender rules. No Sentinel analytics rules are created.

## Repository layout

Publish **this folder's contents as the root of a standalone GitHub repository**. Workflows in a subfolder of the current parent repository will not be discovered. No repository was initialized, committed, or pushed by this setup.

- [rules](rules): reviewed JSON rule definitions with stable client-provided IDs.
- [schema](schemas/rule.schema.json): deliberately limited v1.0 subset: scheduled, device-based, alert-only detections with host mappings. Extend the schema and tests deliberately for other entity types, continuous schedules, or automated response actions.
- [PowerShell deployment](scripts/Deploy-DefenderRules.ps1): validate everything before writing, compare by ID, create/update, verify desired fields by reading back.
- [Bicep](infra/bicep/main.bicep) / [Terraform](infra/terraform/main.tf): user-assigned managed identity and GitHub environment federation.
- [validation](.github/workflows/validate.yml), [identity provisioning](.github/workflows/provision-identity.yml), [rule deployment](.github/workflows/deploy-rules.yml).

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

There is no automatic deletion. Removing a file leaves its remote rule intact; disable the rule in JSON before removal, or delete explicitly in the portal. Changing an ID creates a different rule. Existing portal rules should be adopted only after exporting/reviewing their actual IDs and configuration.

PATCH preserves omitted properties. Removing an optional JSON property is not a request to clear it. Existing automated response actions or unsupported entity mappings are not automatically removed; review and clear these explicitly before adopting an existing rule.

Rollback: revert the relevant JSON change through a reviewed PR and redeploy. Deployments are not transactional: if a later rule fails, earlier verified writes remain. Correct the failure and rerun; unchanged rules are skipped. Read/PATCH throttling receives bounded retries; POST failures are not retried because creation may already have succeeded. After an ambiguous create failure, rerun a read-only plan first. Persistent read-back drift fails deployment rather than reporting success.

## Local validation

PowerShell 7.4+, Azure CLI with Bicep, and Terraform **1.14.3** are required for their respective commands. The AzureRM provider is pinned and its checksum lock file is committed.

```powershell
.\scripts\Deploy-DefenderRules.ps1 -ValidateOnly
.\tests\DefenderRules.Tests.ps1
.\tests\Grant-GraphPermission.Tests.ps1
az bicep build --file .\infra\bicep\main.bicep --stdout
terraform -chdir=infra\terraform init -backend=false -lockfile=readonly
terraform -chdir=infra\terraform validate
```

Authenticated local plan/apply uses `.\scripts\Deploy-DefenderRules.ps1 -Plan` / `.\scripts\Deploy-DefenderRules.ps1`. Local users must have the delegated Graph permission and appropriate Defender RBAC permissions; a pipeline managed identity uses the application permission instead.

## Verification status

Verified locally: 12 offline deployment/validation cases, PowerShell parsing, Bicep compilation, Terraform formatting and validation with a read-only provider lock, and all three workflow files with actionlint.

Offline checks do not prove tenant licensing, permission propagation, KQL validity, or live Defender acceptance. Complete bootstrap and run a protected plan/deployment in your tenant to verify those. The workflows intentionally perform no live deployment merely from creating these files.
