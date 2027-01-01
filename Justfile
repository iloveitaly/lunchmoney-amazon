# Line recipes and [script] recipes both use zsh with strict mode.
set shell := ["zsh", "-euo", "pipefail", "-c"]
set script-interpreter := ["zsh", "-euo", "pipefail"]

# Ensure gh commands never trigger an interactive pager
export GH_PAGER := "cat"

# Set up the Python environment. mise creates and activates .venv when the shell is activated.
setup:
    [ -f mise.local.toml ] || cp mise.local.example.toml mise.local.toml
    uv venv --allow-existing && uv sync
    # Calling the CLI tool installs a .pth file into the virtualenv for nice tracebacks
    uv run beautiful-traceback
    # Keep IDE-specific rule files and ignore entries in sync with instructions.md
    if [ -f instructions.md ]; then uvx llm-ide-rules explode && uvx llm-ide-rules ignores all; fi

# Install this checkout globally in editable mode, including existing mise environments.
# Re-run after mise upgrades, which replace the editable installation.
[script]
install_editable:
    command -v jq >/dev/null
    metadata=$(uv run --no-project --python '>=3.13' python -c 'import json, tomllib; from pathlib import Path; p = tomllib.loads(Path("pyproject.toml").read_text())["project"]; print(json.dumps({"name": p["name"], "scripts": list(p.get("scripts", {}))}))')
    package=$(echo "$metadata" | jq -r '.name')
    # Python distribution names are normalized for uv/pipx environment directories.
    env_name=$(echo "$package" | tr '[:upper:]' '[:lower:]' | sed -E 's/[-_.]+/-/g')

    uv tool install --force --editable .

    if ! command -v mise >/dev/null; then
        echo "mise not on PATH; uv tool only"
    else
        installs=$(mise ls --json --installed "pipx:$package")
        echo "$installs" | jq -r '.[].install_path' | while IFS= read -r install_path; do
            [ -n "$install_path" ] || continue
            py=""
            for candidate in "$install_path/$env_name/bin/python" "$install_path/.mise-uv/.venv/bin/python"; do
                if [ -x "$candidate" ]; then
                    py="$candidate"
                    break
                fi
            done
            if [ -z "$py" ]; then
                echo "skip $install_path (no venv python)"
                continue
            fi
            echo "editable into mise env: $install_path"
            uv pip install --python "$py" --reinstall-package "$package" --editable .
        done
    fi

    echo "$metadata" | jq -r '.scripts[]' | while IFS= read -r cli; do
        command -v "$cli"
    done

# Switch stale mise backends, upgrade tool versions and python dependencies, and optionally bump pyproject.toml constraints
[script]
[arg("bump_constraints", long="bump-constraints", value="true", help="Bump pyproject.toml minimum constraints using uv-bump")]
upgrade bump_constraints="false":
    # A system-managed mise binary (for example /usr/local/bin/mise) cannot replace itself.
    # Keep going so tool and dependency upgrades still run.
    mise self-update --yes || echo "mise self-update skipped"
    # Upgrade keeps the backend recorded in mise.lock. Switch first so the bump installs from the registry's current backend.
    mise backends switch --yes
    mise upgrade --yes --local
    # Upgrade rewrites the current platform. Lock refreshes the other lockfile_platforms entries.
    mise lock
    uv sync --all-groups --all-extras -U

    # Re-explode local instructions.md. Do not re-download; download's default repo
    # is not the python-package-prompts repo this template copies from, and a
    # download would replace project-specific edits.
    if [ -f instructions.md ]; then uvx llm-ide-rules explode && uvx llm-ide-rules ignores all; fi

    if [ "{{bump_constraints}}" = "true" ]; then
        echo "Bumping pyproject.toml minimum constraints with uv-bump..."
        uvx uv-bump -v
    fi

# Run tests
test:
    uv run pytest -v

# python linting checks
[script]
lint FILES=".":
    set +e
    exit_code=0

    if [ -n "${CI:-}" ]; then
        # CI mode: GitHub-friendly output
        uv run ruff check --output-format=github {{FILES}} || exit_code=$?
        uv run ruff format --check {{FILES}} || exit_code=$?

        uv run ty check --output-format=github {{FILES}} || exit_code=$?
    else
        # Local mode: regular output
        uv run ruff check {{FILES}} || exit_code=$?
        uv run ruff format --check {{FILES}} || exit_code=$?
        uv run ty check {{FILES}} || exit_code=$?
    fi

    # Scan git history for secrets. `just gitleaks_baseline` writes .gitleaksignore.
    gitleaks git --no-banner --redact=20 || exit_code=$?

    if [ $exit_code -ne 0 ]; then
        echo "One or more linting checks failed"
        exit 1
    fi

# Write current gitleaks findings to .gitleaksignore
[script]
gitleaks_baseline:
    tmp=$(mktemp)
    # gitleaks exits 1 when it finds secrets; that's expected while baselining
    gitleaks git --no-banner --redact=20 --report-format json --report-path="$tmp" || true
    jq -r '(. // [])[] | .Fingerprint' "$tmp" | sort > .gitleaksignore
    rm -f "$tmp"
    echo "Wrote $(wc -l < .gitleaksignore | tr -d ' ') fingerprints to .gitleaksignore"

# Automatically fix linting errors
lint-fix:
    uv run ruff check . --fix
    uv run ruff format .

# Clean build artifacts and cache
clean:
    rm -rf *.egg-info .venv || true
    find . -type f -name "*.pyc" -delete
    find . -type d -name "__pycache__" -delete || true

# Update copier template
update_from_upstream_template:
    uv tool run --with jinja2_shell_extension \
        copier@latest update --vcs-ref=HEAD --trust --skip-tasks --skip-answered

# set publish permissions, update metadata, and protect master; all in one command
github_setup: github_repo_permissions_create github_repo_set_metadata github_ruleset_protect_master_create

GITHUB_PROTECT_MASTER_RULESET := """
{
  "name": "Protect master from force pushes",
  "target": "branch",
  "enforcement": "active",
  "conditions": {
    "ref_name": {
      "include": ["refs/heads/master"],
      "exclude": []
    }
  },
  "rules": [
    {
      "type": "non_fast_forward"
    }
  ]
}
"""

_github_repo:
  gh repo view --json nameWithOwner -q .nameWithOwner

# TODO this only supports deleting the single ruleset specified above
github_ruleset_protect_master_delete:
  repo=$(just _github_repo) && \
    ruleset_name=$(echo '{{GITHUB_PROTECT_MASTER_RULESET}}' | jq -r .name) && \
    ruleset_id=$(gh api repos/$repo/rulesets --jq ".[] | select(.name == \"$ruleset_name\") | .id") && \
    (([ -n "${ruleset_id}" ] || (echo "No ruleset found" && exit 0)) || gh api --method DELETE repos/$repo/rulesets/$ruleset_id)

# allow squash merges only: disable merge commits and rebase merges
github_enforce_squash_merge:
  gh api --method PATCH repos/$(just _github_repo) \
    -F allow_squash_merge=true \
    -F allow_merge_commit=false \
    -F allow_rebase_merge=false \
    -F delete_branch_on_merge=true

# adds github ruleset to prevent --force and other destructive actions on the github main branch
github_ruleset_protect_master_create: github_ruleset_protect_master_delete
  gh api --method POST repos/$(just _github_repo)/rulesets --input - <<< '{{GITHUB_PROTECT_MASTER_RULESET}}'

# Output logs of the last failed 'build' workflow for the current branch
[script]
github_last_build_failure:
    BRANCH=$(git branch --show-current)

    # 1. Fetch last 20 runs (to skip over 'Metadata Sync', 'Dependabot', etc.)
    JSON=$(gh run list -b "$BRANCH" -L 20 --json databaseId,conclusion,workflowName)

    # 2. Filter: Find the latest run where name contains "build" (case-insensitive)
    TARGET=$(echo "$JSON" | jq 'map(select(.workflowName | test("build"; "i"))) | .[0]')

    # 3. Handle case where no build run is found
    if [[ "$TARGET" == "null" ]]; then
        echo "No 'build' workflows found in the last 20 runs for $BRANCH."
        exit 0
    fi

    # 4. Extract Status and ID
    CONCLUSION=$(echo "$TARGET" | jq -r .conclusion)
    ID=$(echo "$TARGET" | jq -r .databaseId)

    # 5. Check Success vs Failure
    if [[ "$CONCLUSION" == "success" ]]; then
        echo "latest build succeeded"
    else
        gh run view "$ID" --log-failed
    fi

# Rerun only failed jobs for the last failed 'build' workflow for the current branch
[script]
github_rerun_failed:
    BRANCH=$(git branch --show-current)
    # Filter for runs on current branch with failure status, limit to most recent 20
    JSON=$(gh run list -b "$BRANCH" -s failure -L 20 --json databaseId,workflowName)
    # Find the latest failure where workflow name contains "build"
    ID=$(echo "$JSON" | jq -r 'map(select(.workflowName | test("build"; "i"))) | .[0].databaseId')

    if [[ "$ID" == "null" ]]; then
        echo "No failed 'build' workflows found for $BRANCH."
        exit 0
    fi

    echo "Rerunning failed jobs for run $ID..."
    gh run rerun "$ID" --failed

# Set GitHub Actions permissions for the repository to allow workflows to write and approve PR reviews
# This enables release-please to run without a personal access token
github_repo_permissions_create:
  repo_path=$(gh repo view --json nameWithOwner --jq '.nameWithOwner') && \
    gh api --method PUT "/repos/${repo_path}/actions/permissions/workflow" \
      -f default_workflow_permissions=write \
      -F can_approve_pull_request_reviews=true && \
    gh api "/repos/${repo_path}/actions/permissions/workflow"

github_repo_set_metadata:
  gh repo edit \
    --description "$(yq  '.project.description' pyproject.toml)" \
    --homepage "$(yq '.project.urls.Repository' pyproject.toml)" \
    --add-topic "$(yq '.project.keywords | join(",")' pyproject.toml)"
