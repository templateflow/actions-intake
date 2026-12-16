#!/bin/bash
# Intake of a new template, run when a pull request adding tpl-<ID>.toml merges into the
# tpl-intake branch of templateflow/templateflow (.github/workflows/build-submission.yaml there):
#
# 1. read the toml, and choose the commit to install: the toml's commit, or else the
#    contributor's HEAD, which must be the commit the intake preview of that pull request showed;
# 2. clone the submission at that commit, get its annexed content, and validate it (strict,
#    image content included);
# 3. create templateflow/<ID> on GitHub and GIN, add the sync workflow, register TemplateFlow's
#    GIN as gin-src, push the content to GIN, then push to GitHub;
# 4. wait for the sync workflow (templateflow/actions-template), which that push runs: it creates
#    the S3 remote and exports the template;
# 5. if the sync succeeded, open the pull request that adds the template to the superdataset.
#
# Nothing is created before step 3, and step 3 stops if a repository exists with content.
set -euo pipefail

: "${TEMPLATE_ID:?TEMPLATE_ID (tpl-<ID>) is not set}"
: "${PR_NUMBER:?PR_NUMBER (the merged intake pull request) is not set}"
: "${GITHUB_TOKEN:?GITHUB_TOKEN is not set}"
: "${GIN_TOKEN:?GIN_TOKEN is not set}"
: "${SSH_PRIVATE_KEY:?SSH_PRIVATE_KEY (SSH key registered on GIN) is not set}"

TPL=${TEMPLATE_ID}
# These only change for offline tests
GIN_API=${GIN_API:-https://gin.g-node.org/api/v1}
PREVIEWS_URL=${PREVIEWS_URL:-https://www.templateflow.org/intake-previews}
CALLER_URL=${CALLER_URL:-https://raw.githubusercontent.com/templateflow/gha-workflow-superdataset/main/update.yml}
SYNC_TIMEOUT=${SYNC_TIMEOUT:-3600}
POLL_INTERVAL=${POLL_INTERVAL:-30}

UA=templateflow-actions-intake
ORG=templateflow
CALLER=.github/workflows/update-superdataset.yml
RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-${ORG}/templateflow}/actions/runs/${GITHUB_RUN_ID:-0}"
WORK="${HOME}/intake"
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}

# Push the git-annex branch (and other refs) to remote $1, merging in what landed there
# meanwhile: GIN records the content it receives in its own git-annex branch
push_annex_branch() {
    for _ in 1 2 3; do
        git push -q "$1" git-annex "${@:2}" && return 0
        git fetch -q "$1"
        git annex merge -q
    done
    return 1
}

die() {
    echo "::error::$*"
    printf '%s\n' "**Intake of ${TPL} stopped:** $*" >> "${SUMMARY}"
    exit 1
}

[[ "${TPL}" =~ ^tpl-[A-Za-z0-9]+$ ]] || die "TEMPLATE_ID '${TPL}' is not tpl-<alphanumeric ID>"
[[ "${PR_NUMBER}" =~ ^[1-9][0-9]*$ ]] || die "PR_NUMBER '${PR_NUMBER}' is not a pull request number"

# Setting up #######################################################################
export GIT_EDITOR=true
# gh reads its token from GH_TOKEN, and git gets it from the credential helper below
export GH_TOKEN=${GITHUB_TOKEN}
unset GITHUB_TOKEN

git config --global user.name "$1"
git config --global user.email "$2"
git config --global init.defaultBranch master
# GitHub over HTTPS, with the token (never written to disk)
# shellcheck disable=SC2016
git config --global credential.https://github.com.helper \
    '!f() { test "$1" = get && printf "username=x-access-token\npassword=%s\n" "${GH_TOKEN}"; }; f'
# GIN answers 403 to HTTPS requests from GitHub runners: route git and git-annex over SSH
git config --global url."git@gin.g-node.org:/".insteadOf "https://gin.g-node.org/"

mkdir -p "${HOME}/.ssh"
chmod 700 "${HOME}/.ssh"
ssh-keyscan -H gin.g-node.org | install -m 600 /dev/stdin "${HOME}/.ssh/known_hosts"
eval "$(ssh-agent -s)"
ssh-add - <<< "${SSH_PRIVATE_KEY}"

rm -rf "${WORK}"
mkdir -p "${WORK}"

# The toml #########################################################################
TOML="${GITHUB_WORKSPACE:-${PWD}}/${TPL}.toml"
[[ -f "${TOML}" ]] || die "${TPL}.toml is not in the tpl-intake branch"
# [github] user (required) and commit (optional): the format tfmgr add writes
read -r GH_USER PIN < <(python3 -I - "${TOML}" << 'PY'
import re
import sys
import tomllib

try:
    with open(sys.argv[1], 'rb') as f:
        data = tomllib.load(f)
except (OSError, tomllib.TOMLDecodeError) as exc:
    sys.exit(f'cannot read the toml: {exc}')
github = data.get('github')
if set(data) != {'github'} or not isinstance(github, dict):
    sys.exit('the toml must have one table, [github]')
if set(github) - {'user', 'commit'}:
    sys.exit(f'unknown keys in [github]: {sorted(set(github) - {"user", "commit"})}')
user = github.get('user')
if not isinstance(user, str) or not re.fullmatch(r'[A-Za-z0-9](?:-?[A-Za-z0-9]){0,38}', user):
    sys.exit('[github] user must be a GitHub login')
commit = github.get('commit', '-')
if commit != '-' and (not isinstance(commit, str) or not re.fullmatch(r'[0-9a-f]{40}', commit)):
    sys.exit('[github] commit must be a full commit SHA (40 hexadecimal digits)')
print(user, commit)
PY
) || die "${TPL}.toml is not valid (see the log)"
[[ -n "${GH_USER:-}" ]] || die "${TPL}.toml is not valid (see the log)"
[[ "${PIN}" == - ]] && PIN=""
SRC="https://github.com/${GH_USER}/${TPL}"
echo "Intake of ${TPL} from ${SRC} (templateflow/templateflow#${PR_NUMBER})"

# Nothing to do if the superdataset has the template already
echo "Cloning the superdataset ..."
git clone -q "https://github.com/${ORG}/templateflow.git" "${WORK}/superdataset"
if [[ -n "$(git -C "${WORK}/superdataset" ls-tree HEAD -- "${TPL}")" ]] \
    || git -C "${WORK}/superdataset" config -f .gitmodules --get "submodule.${TPL}.path" > /dev/null; then
    die "the superdataset has ${TPL} already"
fi

# The submission ###################################################################
echo "Cloning the submission ..."
git clone -q "${SRC}.git" "${WORK}/${TPL}" || die "cannot clone ${SRC}"
cd "${WORK}/${TPL}"
HEAD_SHA=$(git rev-parse HEAD)
if [[ -n "${PIN}" ]]; then
    COMMIT=${PIN}
    WHY="the commit of ${TPL}.toml"
    git cat-file -e "${COMMIT}^{commit}" 2> /dev/null || git fetch -q origin "${COMMIT}" \
        || die "${SRC} has no commit ${COMMIT} (the commit of ${TPL}.toml)"
else
    # tfmgr add 26.0.x writes no commit: install the commit the intake preview showed
    manifest=$(curl --fail -sS -A "${UA}" "${PREVIEWS_URL}/manifest.json") \
        || die "cannot read ${PREVIEWS_URL}/manifest.json"
    read -r preview_pr preview_commit < <(jq -r --arg t "${TPL}" \
        '.templates[$t] // {} | "\(.pr // "-") \(.commit // "-")"' <<< "${manifest}")
    if [[ "${preview_pr}" != "${PR_NUMBER}" || ! "${preview_commit}" =~ ^[0-9a-f]{40}$ ]]; then
        die "${TPL}.toml has no commit, and the intake previews show no preview of" \
            "templateflow/templateflow#${PR_NUMBER} for ${TPL}: there is no reviewed commit to install." \
            "Run tfmgr add again (it records the commit), or add commit = \"<sha>\" under [github]."
    fi
    if [[ "${HEAD_SHA}" != "${preview_commit}" ]]; then
        die "${TPL}.toml has no commit, and the head of ${SRC} (${HEAD_SHA}) is not the commit" \
            "the preview of templateflow/templateflow#${PR_NUMBER} showed (${preview_commit})." \
            "Add commit = \"${preview_commit}\" under [github] to install what was reviewed."
    fi
    COMMIT=${HEAD_SHA}
    WHY="the commit the intake preview showed"
fi
git checkout -q -B master "${COMMIT}"
echo "Installing ${COMMIT} (${WHY})"

# What the Archive cannot take as is
if [[ -n "$(git ls-tree "${COMMIT}" -- .github)" ]]; then
    die "the submission has a .github folder: remove it (the intake adds the Archive's workflow)"
fi
if [[ -n "$(git ls-tree -r "${COMMIT}" | awk '$1 == "160000"')" ]]; then
    die "the submission has submodules"
fi
if grep -q ' name=s3 ' <<< "$(git show origin/git-annex:remote.log 2> /dev/null || true)"; then
    die "the submission's git-annex branch has a special remote named s3; rename it" \
        "(git annex renameremote s3 <another name>): s3 names the Archive's export"
fi

echo "Retrieving annexed content ..."
# Auto-enables the submission's GIN (its gin-src)
git annex init -q "templateflow/actions-intake ${GITHUB_RUN_ID:-local}"
git annex get -q . || true
missing=$(git annex find --not --in here)
[[ -z "${missing}" ]] || die "could not retrieve the content of: $(tr '\n' ' ' <<< "${missing}")." \
    "Is the submission's data on GIN (tfmgr add uploads it)?"
# Every symbolic link must be an annexed file, with its content here
mkdir -p "$(git rev-parse --git-path annex/objects)"
objects=$(cd "$(git rev-parse --git-path annex/objects)" && pwd -P)
bad=()
while IFS= read -r -d '' link; do
    real=$(realpath -e -- "${link}" 2> /dev/null) || { bad+=("${link#./}"); continue; }
    [[ "${real}" == "${objects}/"* ]] || bad+=("${link#./}")
done < <(find . -path ./.git -prune -o -type l -print0)
(( ${#bad[@]} == 0 )) || die "symbolic links that are not annexed files: ${bad[*]}"

NAME=$(jq -r '.Name // empty' template_description.json 2> /dev/null || true)
echo "Validating ${TPL} (${NAME}) ..."
# The data are published as submitted: they must follow the TemplateFlow rules. --trusted opens
# the annexed images, whose links were checked above.
status=0
tfmgr validate --mode strict --level content --trusted --format markdown \
    -o "${WORK}/validation.md" "${WORK}/${TPL}" || status=$?
if [[ -s "${WORK}/validation.md" ]]; then
    cat "${WORK}/validation.md"
    cat "${WORK}/validation.md" >> "${SUMMARY}"
fi
(( status == 0 )) || die "${TPL} does not follow the TemplateFlow rules (tfmgr validate exit ${status})." \
    "Run 'tfmgr validate --mode strict --level content' on the submission to list the problems."

# The Archive's copy ###############################################################
echo "Adding the sync workflow ..."
mkdir -p .github/workflows
curl --fail -sS -A "${UA}" -o "${CALLER}" "${CALLER_URL}" || die "cannot download ${CALLER_URL}"
# Into git, whatever annex.largefiles the submission sets
git -c annex.gitaddtoannex=false add "${CALLER}"
git commit -q -m "chore: add the workflow that syncs the template with the Archive"
SHA=$(git rev-parse HEAD)
DATALAD_ID=$(git config -f .datalad/config --get datalad.dataset.id 2> /dev/null || true)

# gin-src must be TemplateFlow's GIN, and the only remote of that name (actions-template uses
# it). tfmgr add up to 26.0.1 names the contributor's GIN gin-src (later versions, gin-<login>):
# it keeps serving as a source, under a name of its own.
GIN_URL="https://gin.g-node.org/${ORG}/${TPL}"
# The newest remote.log line of each special remote, as "<uuid> <name> <location or ->"
special_remotes() {
    { git show git-annex:remote.log 2> /dev/null || true; } | awk '
        { t = 0
          for (i = 2; i <= NF; i++) if ($i ~ /^timestamp=/) { t = substr($i, 11); sub(/s$/, "", t); t += 0 }
          if (!($1 in ts) || t >= ts[$1]) { ts[$1] = t; line[$1] = $0 } }
        END {
            for (u in line) {
                n = split(line[u], f, " "); name = "-"; loc = "-"
                for (i = 2; i <= n; i++) {
                    if (f[i] ~ /^name=/) name = substr(f[i], 6)
                    else if (f[i] ~ /^location=/) loc = substr(f[i], 10)
                }
                print u, name, loc
            }
        }'
}
while read -r uuid location; do
    location=${location%/}
    if [[ "${location%.git}" == "${GIN_URL}" ]]; then
        die "the submission's git-annex branch records ${GIN_URL} already, as gin-src (${uuid})." \
            "Rename or remove that remote (git annex renameremote ${uuid} <another name>)."
    fi
    name="gin-${GH_USER}"
    n=1
    while special_remotes | awk -v n="${name}" '$2 == n { found = 1 } END { exit !found }'; do
        n=$((n + 1))
        name="gin-${GH_USER}-${n}"
    done
    echo "The submission's gin-src (${location}) becomes ${name}"
    git annex renameremote "${uuid}" "${name}" \
        || die "cannot rename the submission's special remote gin-src (${uuid}) to ${name}"
    if [[ "$(git config --get remote.gin-src.annex-uuid || true)" == "${uuid}" ]]; then
        git remote rename gin-src "${name}"
    fi
done < <(special_remotes | awk '$2 == "gin-src" { print $1, $3 }')
# A git remote gin-src that git-annex could not enable would block TemplateFlow's
if git remote get-url gin-src > /dev/null 2>&1; then
    git remote remove gin-src
fi

echo "Checking that templateflow/${TPL} does not exist on GitHub or GIN ..."
err="${WORK}/gh-error"
if gh api "repos/${ORG}/${TPL}" --jq .full_name > /dev/null 2> "${err}"; then
    [[ "$(gh api "repos/${ORG}/${TPL}/branches" --jq length)" == 0 ]] \
        || die "github.com/${ORG}/${TPL} exists and has content: nothing was changed." \
            "If it is from an earlier intake run, check it, then delete it or finish by hand."
    github=empty
elif grep -q 'HTTP 404' "${err}"; then
    github=none
else
    cat "${err}" >&2
    die "cannot read github.com/${ORG}/${TPL}"
fi
code=$(curl --fail -s -A "${UA}" -H "Authorization: token ${GIN_TOKEN}" -o "${WORK}/gin-repo.json" \
    -w '%{http_code}' "${GIN_API}/repos/${ORG}/${TPL}") || true
case "${code}" in
    200)
        [[ "$(jq -r .empty "${WORK}/gin-repo.json")" == true ]] \
            || die "gin.g-node.org/${ORG}/${TPL} exists and has content: nothing was changed." \
                "If it is from an earlier intake run, check it, then delete it or finish by hand."
        gin=empty ;;
    404) gin=none ;;
    *) die "cannot read gin.g-node.org/${ORG}/${TPL} (HTTP ${code})" ;;
esac

echo "Publishing to GIN ..."
if [[ "${gin}" == none ]]; then
    jq -n --arg name "${TPL}" --arg description "${NAME}" '{name: $name, description: $description}' \
        | curl --fail -sS -A "${UA}" -H "Authorization: token ${GIN_TOKEN}" \
            -H 'Content-Type: application/json' --data-binary @- -o /dev/null \
            "${GIN_API}/org/${ORG}/repos" || die "cannot create gin.g-node.org/${ORG}/${TPL}"
fi
git remote add gin "${GIN_URL}"
# The git-annex branch first: GIN initializes its annex when the branch is there
git push -q gin git-annex master
git annex copy -q --to gin .
# gin-src (the name every template uses) is how clones get the data from TemplateFlow's GIN
git annex initremote gin-src type=git location="${GIN_URL}" autoenable=true
push_annex_branch gin master || die "cannot push the git-annex branch to GIN"
missing=$(git annex find --not --in gin)
[[ -z "${missing}" ]] || die "GIN does not have: $(tr '\n' ' ' <<< "${missing}")"

echo "Publishing to GitHub ..."
if [[ "${github}" == none ]]; then
    gh api -X POST "orgs/${ORG}/repos" -f name="${TPL}" -f description="${NAME}" \
        -f homepage="https://www.templateflow.org" > /dev/null \
        || die "cannot create github.com/${ORG}/${TPL}"
fi
git remote add github "https://github.com/${ORG}/${TPL}.git"
# One push, so that the sync this push runs finds the git-annex branch
git push -q --atomic github master git-annex
gh api -X PATCH "repos/${ORG}/${TPL}" -f default_branch=master > /dev/null
echo "Published https://github.com/${ORG}/${TPL} at ${SHA}"

# The sync #########################################################################
echo "Waiting for the sync of ${SHA} (up to $(( SYNC_TIMEOUT / 60 )) min) ..."
deadline=$(( SECONDS + SYNC_TIMEOUT ))
run=""
while :; do
    # A failed request is retried at the next poll
    run=$(gh api "repos/${ORG}/${TPL}/actions/runs?head_sha=${SHA}&event=push" --jq "
        [.workflow_runs[] | select(.path == \"${CALLER}\")] | first
        | if . == null then \"\" else \"\(.status) \(.conclusion // \"-\") \(.html_url)\" end") || run=""
    [[ "${run}" == completed\ * ]] && break
    (( SECONDS < deadline )) || die "the sync of ${SHA} did not complete in" \
        "$(( SYNC_TIMEOUT / 60 )) min (${run:-no run found}): no MRG pull request." \
        "Once it succeeds, open the pull request by hand."
    sleep "${POLL_INTERVAL}"
done
read -r _ conclusion sync_url <<< "${run}"
printf '\nSync with GIN and S3: %s (%s)\n' "${sync_url}" "${conclusion}" | tee -a "${SUMMARY}"
[[ "${conclusion}" == success ]] || die "the sync ${sync_url} ended with ${conclusion}: no MRG pull" \
    "request. Fix the template, run the sync again (workflow_dispatch), then open the pull request by hand."

# The MRG pull request #############################################################
echo "Opening the pull request to the superdataset ..."
cd "${WORK}/superdataset"
git fetch -q origin master
git checkout -q -B "add/${TPL}" origin/master
git config -f .gitmodules "submodule.${TPL}.path" "${TPL}"
git config -f .gitmodules "submodule.${TPL}.url" "https://github.com/${ORG}/${TPL}"
if [[ -n "${DATALAD_ID}" ]]; then
    git config -f .gitmodules "submodule.${TPL}.datalad-id" "${DATALAD_ID}"
fi
git update-index --add --cacheinfo "160000,${SHA},${TPL}"
git add .gitmodules
git commit -q -m "add(${TPL}): new template"
git push -q origin "add/${TPL}" || die "cannot push the branch add/${TPL} to templateflow/templateflow"

{
    echo "Adds ${TPL} (${NAME}), accepted in templateflow/templateflow#${PR_NUMBER}."
    echo ""
    echo "- Submission: ${SRC} at ${COMMIT} (${WHY})"
    echo "- Template: https://github.com/${ORG}/${TPL} at ${SHA} (the submission and the sync workflow)"
    echo "- Data: ${GIN_URL}"
    echo "- Sync with GIN and export to S3: ${sync_url} (${conclusion})"
    echo "- Intake: ${RUN_URL}"
    echo ""
    echo "## Validation"
    echo ""
    cat "${WORK}/validation.md"
    echo ""
    echo "## Template description"
    echo ""
    echo '```JSON'
    git -C "${WORK}/${TPL}" show "${SHA}:template_description.json"
    echo '```'
} > "${WORK}/pr-message.md"

url=$(gh pr create --repo "${ORG}/templateflow" --base master --head "add/${TPL}" \
    --title "MRG: \`\`${TPL}\`\`" --body-file "${WORK}/pr-message.md")
printf 'Pull request to the superdataset: %s\n' "${url}" | tee -a "${SUMMARY}"
