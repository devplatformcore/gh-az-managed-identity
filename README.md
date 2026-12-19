# PlatformCore Azure landing-zone Terraform

This repository is the common Terraform source catalog and Azure DevOps (ADO) pipeline source. Each resource also has an independent GitHub repository and an Azure Repos mirror. GitHub is canonical. Provisioning creates the resource repositories and installs their scaffold, then registers one daily ADO sync pipeline per resource. Build and deploy YAML/templates are included as scaffold; repository provisioning does not create their pipeline definitions. There are no GitHub Actions workflows.

## Repository provisioning and resource discovery

`azure-pipelines/repository-provisioning.yml` discovers immediate resource folders under `terraform/`. The `scripts/provision-resource-repositories.ps1` orchestrator registers new folders, creates their GitHub and Azure Repos repositories, seeds the GitHub resource source and scaffold, mirrors it to ADO, creates one resource-sync pipeline per resource, and creates the repository-provisioning pipeline. Missing `main`, `feature`, or `local` branches are initialized from the provisioned resource branch; existing branch histories are preserved and their scaffold is refreshed.

Run the orchestrator once to bootstrap the repository-provisioning and resource-sync pipeline definitions. After bootstrap, changes under `terraform/`, `repository-map.json`, `scripts/`, or `azure-pipelines/` on `local` trigger provisioning. The build pipeline runs only after provisioning succeeds, so repository checks do not race repository creation. Each resource sync pipeline also runs daily at 02:00 UTC for `main`, `feature`, and `local`, synchronizing that branch's Terraform folder into the matching common GitHub branch and updating the matching resource and common Azure Repos branches. The sync pipeline does not merge one branch into another; promote changes between branches through the normal Git workflow.

For a new resource, use a lowercase kebab-case folder such as `terraform/az-key-vault`. Registration creates `metadata.json` at version `0.1.0` if missing, adds comment-only `dev.tfvars`, `stag.tfvars`, and `prod.tfvars` placeholders, adds default private repository names `gh-az-key-vault` and `ado-az-key-vault`, and updates the resource choices in the build/deploy YAML; existing entries in `repository-map.json` are preserved. Add a mapping before provisioning when custom repo names, branches, or dependencies are required.

Each resource source lives at `terraform/<resourceType>/` in the common repository and at the same path inside its GitHub and Azure Repos repositories. Each folder is a complete Terraform root with its own `main.tf`, `variables.tf`, `outputs.tf`, provider/version configuration, metadata, and `tfvars/` files. No Terraform files are required directly under `terraform/`, and all-resource mode does not require a central `modules/` folder. Add inter-resource dependencies to `repository-map.json`; all-resource mode applies in dependency order and destroys in reverse order.

All-resource mode reads every mapped resource under `terraform/` from the common repository. Resource mode checks out the selected resource’s mapped Azure Repos branch. Both modes select `tfvars/<environment>.tfvars` inside each resource root. When resource repositories are first created, the initializer copies resource configuration into this nested layout; existing root-level Terraform files are moved under `terraform/<resourceType>/`, and old per-resource module copies are removed.

## Build and deploy

- **Repository provisioning:** Automatically discovers and provisions GitHub and Azure Repos repositories through ADO Pipelines.
- **Build:** Checks repository existence and runs Terraform init/validate/plan for every resource in all mode or the selected root in resource mode. A dependent plan is deferred until its dependency state exists. It then updates `metadata.json.environment` for every resource or only the selected resource, publishes changed resources as Universal Packages, and commits metadata updates to canonical GitHub. Terraform plans are not published as artifacts.
- **Deploy:** Verifies the published name/version/environment manifest for every resource in all mode or the selected resource in resource mode. All mode runs each resource root from the common repository; resource mode checks out the selected mapped Azure Repos branch. Both run init/validate/plan/apply with the matching `tfvars/<environment>.tfvars`. Resources apply in dependency order; manual validation can approve destroy in reverse order or reject it to keep resources. A failed apply attempts to destroy the resource whose apply failed, then fails the pipeline.
- **Package contents:** A Universal Package contains only `release.json` with `name` and `version`; no Terraform configuration is staged. Deployment downloads this manifest once and passes it between pipeline stages as a pipeline artifact if deletion is approved.

Each resource `metadata.json` uses the fields `name`, `resourceType`, `version`, `environment`, and `description`; new resources default `environment` to `dev`. The build/deploy `environment` parameter selects each root’s environment-specific `.tfvars` file. Build updates metadata for the chosen resource scope and increments versions when source or environment changes. Resource dropdown choices are synchronized from discovered Terraform folders during registration. Deploy verifies manifests against current metadata and reuses the verified manifest artifact for the deletion stage. Source checkout intentionally uses the latest mapped branch; the manifest does not pin a Git commit.

## Terraform state and inputs

Terraform state is stored in the configured Azure Blob container; no state file is committed to Git.

- Each resource state key: `<terraform/<resourceType>/metadata.json name>.tfstate`.

Both all-resource and resource modes use one state per resource. All mode is an orchestrated deployment over those states, not a shared common state; it applies dependency first and destroys in reverse dependency order. AKS requires the managed identity and virtual network state blobs first. Avoid running overlapping deployments of the same resource.

Fill in each tracked environment-specific `.tfvars` file with the non-secret values required by that resource’s `variables.tf`; new placeholders contain comments only. Do not commit credentials or other secrets in `.tfvars`; map ADO secret variables into the Terraform task as `TF_VAR_*` environment variables when secret inputs are introduced.

**Important:** automatic destroy after a failed apply can remove resources already tracked by that deployment's state, not only resources created during the failed attempt. Review permissions and state ownership before enabling production applies.

## ADO and credential setup

1. Create an ADO project and Universal Package feed (default name `platformcore-universal`).
2. Create an ADO GitHub service connection with read/write access to the common and resource GitHub repositories. The repository-provisioning pipeline parameter `githubServiceConnection` defaults to `PlatformCoreGitHub`.
3. Configure the GitHub secrets `GitHubProvisioningToken` (organization repository creation and contents write) and `GitHubWriteToken` (contents write on the common repo for metadata version commits). Build/deploy repository checks use `GitHubReadToken` with read access.
4. Allow the pipeline Build Service identity to create Azure Repos repositories and ADO pipeline definitions, read/write the required mirrors, and publish/download Universal Packages. Enable the OAuth access token for scripts using `System.AccessToken`.
5. Create the Azure Resource Manager service connection. Grant it permission to provision the state resource group, storage account, and container, plus `Storage Blob Data Contributor` on the state storage account and the required Terraform resource permissions.
6. Bootstrap repository provisioning by running the local orchestrator below or by manually creating and running an ADO pipeline from `azure-pipelines/repository-provisioning.yml`. It creates the `platformcore-repository-provisioning` definition and one `sync-<resourceType>` definition per resource. It does not create build, deploy, or common-mirror pipeline definitions.
7. If build/deploy automation is needed, create those ADO pipelines separately from `azure-pipelines/build.yml` and `azure-pipelines/deploy.yml`; they are not part of repository provisioning.
8. Set ADO variables `AzureServiceConnection` and `AzureSubscriptionId` for automatically triggered builds; these are the defaults for manually queued build/deploy runs. The backend uses resource group `rg-tf-backend-platformcore`, storage account `platformcorestgbackend`, and container `tfstate`. Select `dev`, `stag`, or `prod` through the pipeline `environment` parameter. Set the Azure `location` value in the matching environment `.tfvars` file; location is derived from tfvars and is not a pipeline parameter.

Repository names, branch mappings, and resource dependencies are maintained in `repository-map.json`; organization/project and Azure details are pipeline parameters or ADO variables. Provisioning is idempotent and will not force-push over incompatible repository history.

## Repository provisioning scripts

- `scripts/register-terraform-resources.ps1` discovers Terraform resource folders and updates the catalog.
- `scripts/provision-resource-repositories.ps1` orchestrates GitHub/Azure repository creation, resource scaffold initialization, mirroring, and provisioning/sync pipeline definition creation.
- `scripts/ensure-github-repositories.ps1` and `scripts/ensure-azure-repos.ps1` provide read/check/create operations for their respective platforms.
- `scripts/initialize-github-resource-repository.ps1` seeds or migrates one resource repository.
- `scripts/sync-resource-repository.ps1` synchronizes resource changes back to the common and Azure Repositories.
- `scripts/ensure-azure-pipeline.ps1` creates missing Azure Pipeline definitions.

## Local commands and checks

Run the repository provisioner from the common repository when bootstrapping locally:

```powershell
$env:AZURE_DEVOPS_EXT_PAT = '<ADO token with repository and pipeline permissions>'
$env:GH_TOKEN = '<GitHub token with repository administration and contents write>'
./scripts/provision-resource-repositories.ps1 `
  -Organization 'https://dev.azure.com/your-organization' `
  -Project 'your-project' `
  -GitHubServiceConnection 'PlatformCoreGitHub' `
  -PushCatalog
```

## GitHub token troubleshooting

For a fine-grained GitHub personal access token, configure `githubToken` in the `PlatformCoreLZ`
Azure Pipelines variable group. The owner must match the authenticated GitHub account. The
current repository map uses the personal account `devplatformcore`.

- Configure repository access for all repositories or the repositories listed in
  `repository-map.json`.
- Grant repository administration read/write and contents read/write permissions.
- If the account is changed to an organization later, fine-grained organization administration
  access and SAML SSO authorization may also be required.

A classic PAT can use `repo` access. Fine-grained tokens are preferred.

A `404 Not Found` response can mean the account is wrong or the token cannot access the
repository. Verify the owner value in `repository-map.json` and test the token outside the
pipeline with:

```bash
curl -H "Authorization: Bearer <githubToken>" \
  "https://api.github.com/user/repos?affiliation=owner&per_page=1"
```

Focused checks:

```powershell
pwsh -NoProfile -File tests/register-terraform-resources.tests.ps1
pwsh -NoProfile -File tests/repository-provisioning.tests.ps1
pwsh -NoProfile -File tests/sync-resource-repository.tests.ps1
pwsh -NoProfile -File tests/build-resource-packages.tests.ps1
pwsh -NoProfile -File tests/download-universal-packages.tests.ps1
pwsh -NoProfile -File tests/checkout-resource-repository.tests.ps1
pwsh -NoProfile -File tests/deploy-terraform-resource.tests.ps1
pwsh -NoProfile -File tests/pipeline-contract.tests.ps1
```
