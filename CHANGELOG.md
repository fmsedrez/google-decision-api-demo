# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Added `agy.sh` to configure Antigravity CLI (`agy`) with a Google AI Studio / Gemini Developer API key (`modelProvider: "gemini"` + `GEMINI_API_KEY`) billed to a Google Cloud project, including Cloud Billing verification/linking, `generativelanguage.googleapis.com` API restriction, `settings.json` configuration, `0600` env file + shell profile management, live key verification, and `--revert` support.
- Added Product Requirements Documents (PRDs) in `specs/triagem-editorial.md` and `specs/telemetria-e-relatorio.md` documenting the two progressive workshop features.
- Added `workshop.sh` progressive workshop runner and validator for Antigravity CLI (`agy`), enforcing sequential gates (`project.sh` + `deploy.sh` + `dataform.sh` prerequisite verification before unlocking Task 1, and full local + live Cloud Run/Dataform/BigQuery verification of Task 1 before unlocking Task 2) along with incremental deployment helper (`./workshop.sh deploy`).
- Added `--run` (`-r`) option to `dataform.sh` to execute a Dataform workflow invocation after compilation and materialize updated BigQuery tables, assertions, and views.
- Added `dataform.sh` to provision and configure the Google Cloud Dataform environment (enables `dataform.googleapis.com`, resolves the Cloud Run endpoint, creates/updates the Dataform repository with `defaultProject` overrides and optional external Git remote, grants BigQuery/Connection IAM roles to the Dataform service agent, syncs `definitions/` with a rendered `workflow_settings.yaml` setting `defaultProject` and `vars.cloudRunEndpoint`, creates a development workspace, configures a release config, and verifies compilation). Supports default verbose interactive mode and `--quiet` (`-q`) mode.

### Changed
- Updated `scripts/verify_security.sh` and `.github/workflows/ci.yml` to lint and enforce mandatory security controls on `agy.sh`.
- Updated `project.sh` to list all open billing accounts associated with the signed-in `gcloud` user and prompt the user to select which account to link (marking the newest GDP Credit account as `[recommended]`, with optional `--billing-account` / `BILLING_ACCOUNT_ID` selection and `--quiet` automatic fallback).
- Updated `scripts/verify_security.sh`, `.github/workflows/ci.yml`, and `.gitignore` to lint `workshop.sh` and `scripts/*.sh` and exclude `.workshop/` local state.
- Refactored `project.sh` to run in verbose interactive mode by default, explaining each modification and requesting confirmation before applying it, and added `--quiet` (`-q`) mode to run non-interactively while logging all modifications performed.
- Refactored `deploy.sh` into modular steps with a default verbose interactive mode that explains every planned modification and prompts for user confirmation before applying changes, and added `--quiet` (`-q`) mode to run non-interactively while logging all modifications performed.

### Removed
- Removed standalone BigQuery Studio SQL scripts (`sql/01_create_remote_function.sql`, `sql/02_evaluate_bbc_news.sql`) and their references in favor of the Dataform pipeline (`definitions/`).

### Fixed
- Fixed `dataform.sh` repository commit payload to use `commitMetadata.author.emailAddress` (instead of `email`) matching the Google Cloud Dataform API `CommitAuthor` schema.
- Fixed `deploy.sh` Cloud Run source deployment failures (`PERMISSION_DENIED` on new GCP projects where the default Cloud Build service account lacks IAM roles) by provisioning a dedicated least-privilege Cloud Build service account (`bbc-news-decisions-build-sa`), granting it the minimal build IAM roles (`roles/run.builder`, `roles/cloudbuild.builds.builder`, `roles/artifactregistry.writer`, `roles/logging.logWriter`, `roles/storage.objectViewer`, `roles/serviceusage.serviceUsageConsumer`), and passing `--build-service-account` to `gcloud run deploy`.
- Pruned nested `.venv` directories (such as `function/.venv`) in `scripts/verify_security.sh` so `certifi/cacert.pem` is not flagged as a forbidden secret file.
- Updated placeholder URL check in `scripts/verify_security.sh` to scan `definitions/` and `workflow_settings.yaml` instead of the removed `dataform/` directory.

## [0.1.0] - 2026-11-21

### Added
- Cloud Run HTTP function (`function/main.py`) implementing the BigQuery Remote Function batch wire protocol for `gemini-decision-1` (`choice`, `noul`, and `score` questions in a single forward pass).
- Reproducible Python 3.15 dependency management via `function/pyproject.toml` and `function/uv.lock`, plus `function/README.md`.
- Automated deployment script (`deploy.sh`) provisioning dedicated Cloud Run SA, Secret Manager, API key service restrictions, Cloud Run function, BigQuery dataset, Cloud Resource Connection, and `evaluate_article` Remote Function.
- BigQuery Studio SQL scripts (`sql/01_create_remote_function.sql`, `sql/02_evaluate_bbc_news.sql`) and Dataform project (`dataform/`) for stratified 50-article BBC News evaluation and accuracy/routing marts.
- Unit and security test suite (`function/tests/test_main.py`).
- Pre-release and live GCP security verification script (`scripts/verify_security.sh`), GitHub Actions CI workflow (`.github/workflows/ci.yml`), and `SECURITY.md`.

### Security
- Protected Gemini API key usage through dedicated least-privilege runtime SA (`bbc-news-decisions-sa`), exclusive Secret Manager IAM + numeric version pinning, `apikeys.googleapis.com` restriction to `generativelanguage.googleapis.com` only, and private Cloud Run (`--no-allow-unauthenticated`).
- Hardened `function/main.py` with explicit `GEMINI_API_KEY` validation, API key and bearer token redaction across logs/tracebacks/row errors, `POST`-only enforcement, payload/batch/article bounds, `requestId` sanitization, upstream `HttpOptions.timeout`, and defensive HTTP headers.
- Hardened `.gitignore` and `function/.gcloudignore` against secret, credential, and test leakage.
