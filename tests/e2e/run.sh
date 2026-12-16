#!/bin/bash
# Offline end-to-end test of entrypoint.sh, through its handoff to templateflow/actions-template.
# GitHub and GIN are local repositories under WORKDIR/mirrors (the test's git config rewrites
# the GitHub URLs, and an ssh stub runs GIN's commands locally); a fake gh answers GitHub's API;
# web.py stands for GIN's API, the intake previews' manifest and the sync workflow; S3 is a moto
# server. The containers share a docker network without outside access. When the intake pushes
# a new template, the test runs actions-template's sync on it, and gives the intake the result
# as the workflow run it waits for.
#
# Usage: ACTIONS_TEMPLATE=DIR tests/e2e/run.sh [WORKDIR]
#   DIR is a checkout of templateflow/actions-template. Needs docker. Exits with the number of
#   failed checks. E2E_IMAGE and E2E_SYNC_IMAGE name the images it builds.
# shellcheck disable=SC2016,SC2034,SC2329  # checks run through eval; helpers are called through check
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "${HERE}/../.." && pwd)
AT=$(cd "${ACTIONS_TEMPLATE:?ACTIONS_TEMPLATE (a checkout of templateflow/actions-template) is not set}" && pwd)
W=${1:-$(mktemp -d)}
mkdir -p "${W}"
W=$(cd "${W}" && pwd)
NET=ai-e2e-$$
S3=ai-e2e-s3-$$
WEB=ai-e2e-web-$$
IMG=${E2E_IMAGE:-actions-intake:e2e}
SYNC_IMG=${E2E_SYNC_IMAGE:-actions-template:e2e}
S3_IMG=actions-intake:e2e-s3
INTAKE_PATH=/harness/stubs:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
SYNC_PATH=/harness/stubs:/opt/miniconda/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CALLER=.github/workflows/update-superdataset.yml
failures=0
intake_pid=""
sync_rc=""

cleanup() {
    [[ -z "${intake_pid}" ]] || kill "${intake_pid}" 2> /dev/null || true
    docker rm -f "${S3}" "${WEB}" > /dev/null 2>&1 || true
    docker network rm "${NET}" > /dev/null 2>&1 || true
    # The containers write as root
    docker run --rm -v "${W}:/w" --entrypoint chown "${IMG}" -R "$(id -u):$(id -g)" /w > /dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Building images ..."
docker build -q -t "${IMG}" "${REPO}" > /dev/null
docker build -q -t "${SYNC_IMG}" "${AT}" > /dev/null
docker build -q -t "${S3_IMG}" "${HERE}/moto" > /dev/null
docker network create --internal "${NET}" > /dev/null
mkdir -p "${W}/mirrors/github" "${W}/mirrors/contrib" "${W}/mirrors/gin/templateflow" \
    "${W}/mirrors/gh/runs" "${W}/mirrors/web" "${W}/runs" "${W}/workspace"
docker run -d --rm --name "${S3}" --network "${NET}" --network-alias s3 "${S3_IMG}" > /dev/null
docker run -d --rm --name "${WEB}" --network "${NET}" --network-alias web -v "${HERE}:/harness:ro" \
    -v "${W}/mirrors:/mirrors" --entrypoint python3 "${IMG}" /harness/web.py > /dev/null

# Host-side helpers ------------------------------------------------------------------------
hgit() { git -c safe.directory='*' "$@"; }
gh_tip() { hgit --git-dir="${W}/mirrors/github/$1.git" rev-parse -q --verify master; }
sd() { hgit --git-dir="${W}/mirrors/github/templateflow.git" "$@"; }
logged() { grep -q -- "$2" "${W}/runs/$1.log"; }
gh_calls() { cat "${W}/mirrors/gh/calls.log" 2> /dev/null || true; }
check() {
    if "${@:2}"; then
        echo "  ok    $1"
    else
        echo "  FAIL  $1"
        failures=$((failures + 1))
    fi
}

# Run a bash script (read from stdin) in image $1, as a contributor
box() {
    docker run --rm -i --network "${NET}" -v "${HERE}:/harness:ro" -v "${W}/mirrors:/mirrors" \
        -e GIT_CONFIG_SYSTEM=/harness/gitconfig -e PATH="$2" \
        -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -e AWS_ENDPOINT_URL=http://s3:5000 \
        -e GIT_AUTHOR_NAME=Contributor -e GIT_AUTHOR_EMAIL=contributor@example.invalid \
        -e GIT_COMMITTER_NAME=Contributor -e GIT_COMMITTER_EMAIL=contributor@example.invalid \
        --entrypoint bash "$1" -euo pipefail -s
}
ibox() { box "${IMG}" "${INTAKE_PATH}"; }
sbox() { box "${SYNC_IMG}" "${SYNC_PATH}"; }

# The intake of template $2 (pull request $3), from the toml in the workspace, in the background:
# its exit code goes to $rc when finish_intake returns
start_intake() {
    step=$1
    mkdir -p "${W}/runs/${step}"
    docker run --rm --network "${NET}" -v "${HERE}:/harness:ro" -v "${W}/mirrors:/mirrors" \
        -v "${W}/workspace:/github/workspace:ro" -v "${W}/runs/${step}:/github/file_commands" \
        -w /github/workspace -e GITHUB_WORKSPACE=/github/workspace \
        -e GITHUB_STEP_SUMMARY=/github/file_commands/summary.md \
        -e GITHUB_REPOSITORY=templateflow/templateflow -e GITHUB_SERVER_URL=https://github.com \
        -e GITHUB_RUN_ID="${step}" -e GIT_CONFIG_SYSTEM=/harness/gitconfig -e PATH="${INTAKE_PATH}" \
        -e TEMPLATE_ID="$2" -e PR_NUMBER="$3" \
        -e GITHUB_TOKEN=dummy -e GIN_TOKEN=dummy -e SSH_PRIVATE_KEY=dummy \
        -e GIN_API=http://web:8000/gin/api/v1 -e PREVIEWS_URL=http://web:8000/previews \
        -e CALLER_URL=http://web:8000/caller/update.yml -e SYNC_TIMEOUT=300 -e POLL_INTERVAL=1 \
        "${IMG}" Harness harness@example.invalid > "${W}/runs/${step}.log" 2>&1 &
    intake_pid=$!
    started=${SECONDS}
}
finish_intake() {
    rc=0
    wait "${intake_pid}" || rc=$?
    intake_pid=""
    echo "== ${step} (exit ${rc}, $((SECONDS - started)) s; log: ${W}/runs/${step}.log)"
}
intake() { start_intake "$@"; finish_intake; }

# Wait until template $1 is on GitHub (master), or the intake ended; prints its tip
pushed() {
    local tip
    for _ in $(seq 300); do
        tip=$(gh_tip "$1" 2> /dev/null) && { echo "${tip}"; return 0; }
        kill -0 "${intake_pid}" 2> /dev/null || return 1
        sleep 1
    done
    return 1
}

# The workflow run of the sync of commit $2 of template $1, as the GitHub API shows it
run_record() {
    jq -n --arg tpl "$1" --arg status "$3" --arg conclusion "${4:-}" --arg path "${CALLER}" '{
        total_count: 1,
        workflow_runs: [{path: $path, status: $status,
                         conclusion: (if $conclusion == "" then null else $conclusion end),
                         html_url: "https://github.com/templateflow/\($tpl)/actions/runs/42"}]}' \
        > "${W}/mirrors/gh/runs/$2.json"
}

# actions-template's sync of commit $3 of template $2; its exit code goes to $sync_rc
run_sync() {
    local start=${SECONDS}
    mkdir -p "${W}/runs/$1"
    sync_rc=0
    docker run --rm --network "${NET}" -v "${HERE}:/harness:ro" -v "${W}/mirrors:/mirrors" \
        -v "${W}/runs/$1:/work" -w /work -e GIT_CONFIG_SYSTEM=/harness/gitconfig -e PATH="${SYNC_PATH}" \
        -e GITHUB_REPOSITORY="templateflow/$2" -e GITHUB_REF_NAME=master -e GITHUB_SHA="$3" \
        -e GITHUB_RUN_ID="$1" -e SECRET_KEY=dummy -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test \
        -e AWS_ENDPOINT_URL=http://s3:5000 -e S3_BASE_URL=http://s3:5000/templateflow \
        -e S3_REMOTE_PARAMS="host=s3 port=5000 protocol=http requeststyle=path" \
        "${SYNC_IMG}" Harness harness@example.invalid > "${W}/runs/$1.log" 2>&1 || sync_rc=$?
    echo "== $1 (exit ${sync_rc}, $((SECONDS - start)) s; log: ${W}/runs/$1.log)"
}

# Whether S3 serves every file of template $1 at its tip on GitHub (ETag = MD5 of the content)
read -r -d '' S3_CHECK << 'EOF' || true
git clone -q "/mirrors/github/${tpl}.git" /tmp/c
cd /tmp/c
bad=0
n=0
while IFS= read -r -d '' entry; do
    read -r mode _ sha <<< "${entry%%$'\t'*}"; path=${entry#*$'\t'}
    target=$(git cat-file blob "${sha}" | head -c 1024 | tr -d '\0')
    if [[ "${mode}" == 120000 && "${target}" == */annex/objects/*/MD5E-* ]]; then
        md5=$(sed -E 's/^MD5E-s[0-9]+--([0-9a-f]{32}).*$/\1/' <<< "${target##*/}")
    else
        md5=$(git cat-file blob "${sha}" | md5sum | cut -d' ' -f1)
    fi
    etag=$(curl -sI "http://s3:5000/templateflow/${tpl}/${path}" | tr -d '\r' | sed -n 's/^etag: "\(.*\)"$/\1/Ip')
    [[ "${etag}" == "${md5}" ]] || { echo "S3 does not serve ${path}" >&2; bad=1; }
    n=$((n + 1))
done < <(git ls-tree -r -z master)
(( n > 0 )) || { echo "No files in ${tpl}" >&2; exit 1; }
exit "${bad}"
EOF
s3_serves() { ibox <<< "tpl=$1"$'\n'"${S3_CHECK}"; }

# The newest remote.log line of each special remote of template $1 on GitHub, without timestamps
remotes() {
    hgit --git-dir="${W}/mirrors/github/$1.git" show git-annex:remote.log | awk '
        { t = $NF; sub(/^timestamp=/, "", t); sub(/s$/, "", t)
          if (!($1 in ts) || t + 0 >= ts[$1]) { ts[$1] = t + 0; $NF = ""; line[$1] = $0 } }
        END { for (u in line) print line[u] }'
}
# Whether template $1 has a special remote named $2 whose line has $3
has_remote() { remotes "$1" | grep -- " name=$2 " | grep -q -- " $3"; }
# Whether template $1 has exactly one special remote named gin-src
one_gin_src() { [[ "$(remotes "$1" | grep -c " name=gin-src ")" == 1 ]]; }
# One S3 remote, with the template's prefix and without public=
s3_remote_ok() {
    local lines
    lines=$(remotes "$1" | grep ' name=s3 ') || return 1
    [[ "$(wc -l <<< "${lines}")" == 1 && "${lines}" == *" fileprefix=$1/ "* && "${lines}" != *" public="* ]]
}

# Fixture -----------------------------------------------------------------------------------
echo "Creating the submissions, the bucket and the superdataset ..."
sbox << 'EOF'
aws s3api create-bucket --bucket templateflow --region us-east-1 > /dev/null
aws s3api put-bucket-versioning --bucket templateflow --versioning-configuration Status=Enabled
aws s3api put-bucket-policy --bucket templateflow --policy '{"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Principal": "*", "Action": ["s3:GetObject", "s3:HeadObject", "s3:ListBucket"], "Resource": ["arn:aws:s3:::templateflow", "arn:aws:s3:::templateflow/*"]}]}'
EOF
ibox << 'EOF'
# A submission as tfmgr add leaves it: a DataLad dataset on the contributor's GitHub, its data on
# the contributor's GIN, recorded as the special remote gin-src
# The contributor's GIN is the special remote $3: gin-src for tfmgr add up to 26.0.1, gin-<login> later
submission() {
    local user=$1 label=$2 tpl=tpl-$2 work=/mirrors/work/$1 remote=$3
    python3 /harness/fixture.py "${work}" "${label}"
    cd "${work}/${tpl}"
    git init -q
    printf '* annex.backend=MD5E\n**/.git* annex.largefiles=nothing\n* annex.largefiles=((mimeencoding=binary)and(largerthan=0))\n' > .gitattributes
    mkdir .datalad
    printf '[datalad "dataset"]\n\tid = %s\n' "$(cat /proc/sys/kernel/random/uuid)" > .datalad/config
    git annex init -q "${user}"
    git annex add -q . > /dev/null
    git add -A
    git commit -q -m "add(${tpl}): contents proposed with tfmgr add"
    git rev-parse HEAD > "/mirrors/${tpl}.reviewed"
    mkdir -p "/mirrors/gin/${user}"
    git init -q --bare "/mirrors/gin/${user}/${tpl}"
    git remote add gin "/mirrors/gin/${user}/${tpl}"
    git push -q gin master git-annex
    git annex copy -q --to gin . > /dev/null
    # DataLad's as-common-datasrc (git-annex reads the location through the ssh stub)
    git annex initremote -q "${remote}" type=git location="https://gin.g-node.org/${user}/${tpl}" autoenable=true
    push_gin
}
# git-annex writes to a local remote's git-annex branch when it copies there: merge it first
push_gin() { git fetch -q gin; git annex merge -q; git push -q gin master git-annex; }
publish() {
    mkdir -p "/mirrors/contrib/$1"
    git clone -q --bare . "/mirrors/contrib/$1/tpl-$2.git"
}
submission alice Fixture gin-src
# A change after the review: the intake must install the reviewed commit
python3 /harness/fixture.py /tmp/later Fixture 1
rm tpl-Fixture_res-1_T1w.nii.gz
cp /tmp/later/tpl-Fixture/tpl-Fixture_res-1_T1w.nii.gz .
git annex add -q . > /dev/null
git commit -q -m "a later change, not reviewed"
git annex copy -q --to gin . > /dev/null
push_gin
publish alice Fixture
submission bob Second gin-bob
publish bob Second
# A submission whose git-annex branch records TemplateFlow's GIN as gin-src already (its
# repository, made here to register the remote, is then removed)
submission carol Third gin-carol
git clone -q --bare . /mirrors/gin/templateflow/tpl-Third
git annex initremote -q gin-src type=git location=https://gin.g-node.org/templateflow/tpl-Third autoenable=true
rm -rf /mirrors/gin/templateflow/tpl-Third
push_gin
publish carol Third

# The superdataset, with another template
git init -q /tmp/superdataset
cd /tmp/superdataset
printf '[submodule "tpl-Other"]\n\tpath = tpl-Other\n\turl = https://github.com/templateflow/tpl-Other\n' > .gitmodules
git add .gitmodules
git update-index --add --cacheinfo "160000,$(cat /mirrors/tpl-Second.reviewed),tpl-Other"
git commit -q -m superdataset
git clone -q --bare /tmp/superdataset /mirrors/github/templateflow.git
EOF
FIXTURE=$(cat "${W}/mirrors/tpl-Fixture.reviewed")
SECOND=$(cat "${W}/mirrors/tpl-Second.reviewed")
printf 'name: Sync (the test copy of update.yml)\non: push\n' > "${W}/mirrors/web/update.yml"
jq -n --arg f "${FIXTURE}" --arg s "${SECOND}" '{collector: "test", templates: {
    "tpl-Fixture": {pr: 301, commit: $f, annex: null, missing: 0},
    "tpl-Second": {pr: 302, commit: $s, annex: null, missing: 0}}}' > "${W}/mirrors/web/manifest.json"
SD_MASTER=$(sd rev-parse master)

# Steps -------------------------------------------------------------------------------------
printf '[github]\nuser = "alice"\nbranch = "main"\n' > "${W}/workspace/tpl-Fixture.toml"
intake 1-invalid-toml tpl-Fixture 301
check "fails" test "${rc}" -ne 0
check "says why" eval 'logged 1-invalid-toml "unknown keys in \[github\]" && logged 1-invalid-toml "tpl-Fixture.toml is not valid"'

# tfmgr add 26.0 writes no commit: the contributor's HEAD must be what the preview showed
printf '[github]\nuser = "alice"\n' > "${W}/workspace/tpl-Fixture.toml"
intake 2-unreviewed tpl-Fixture 301
check "fails" test "${rc}" -ne 0
check "says why" logged 2-unreviewed "is not the commit the preview of templateflow/templateflow#301 showed (${FIXTURE})"
check "creates nothing" eval '[[ ! -e "${W}/mirrors/github/tpl-Fixture.git" && ! -e "${W}/mirrors/gin/templateflow/tpl-Fixture" && -z "$(gh_calls)" ]]'

printf '[github]\nuser = "alice"\ncommit = "%s"\n' "${FIXTURE}" > "${W}/workspace/tpl-Fixture.toml"
start_intake 3-intake tpl-Fixture 301
if tip=$(pushed tpl-Fixture); then
    run_record tpl-Fixture "${tip}" in_progress
    run_sync 3-sync tpl-Fixture "${tip}"
    run_record tpl-Fixture "${tip}" completed "$( (( sync_rc == 0 )) && echo success || echo failure)"
fi
finish_intake
tip=$(gh_tip tpl-Fixture || true)
check "succeeds" test "${rc}" -eq 0
check "installs the reviewed commit, not the contributor's later one" test "$(hgit --git-dir="${W}/mirrors/github/tpl-Fixture.git" rev-parse master^ 2> /dev/null)" = "${FIXTURE}"
check "adds the sync workflow" eval '[[ "$(hgit --git-dir="${W}/mirrors/github/tpl-Fixture.git" show "master:${CALLER}")" == "$(cat "${W}/mirrors/web/update.yml")" ]]'
check "makes master the default branch" test "$(hgit --git-dir="${W}/mirrors/github/tpl-Fixture.git" symbolic-ref HEAD)" = refs/heads/master
check "gin-src is TemplateFlow's GIN" has_remote tpl-Fixture gin-src "location=https://gin.g-node.org/templateflow/tpl-Fixture "
check "the contributor's GIN is gin-alice" has_remote tpl-Fixture gin-alice "location=https://gin.g-node.org/alice/tpl-Fixture "
check "there is one gin-src" one_gin_src tpl-Fixture
check "creates no S3 remote itself" eval '! logged 3-intake initremote\ s3'
check "the sync succeeds, as for a new template" eval '[[ "${sync_rc}" == 0 ]] && logged 3-sync "is a new template" && logged 3-sync "is not in the superdataset: its update is skipped"'
check "the sync creates the S3 remote" s3_remote_ok tpl-Fixture
check "S3 serves every file" s3_serves tpl-Fixture
check "waits for the sync" eval 'logged 3-intake "Sync with GIN and S3: https://github.com/templateflow/tpl-Fixture/actions/runs/42 (success)"'
check "opens the MRG pull request" eval 'gh_calls | grep -q "^pr create --repo templateflow/templateflow --base master --head add/tpl-Fixture "'
check "with the sync's run and result" eval 'grep -q "Sync with GIN and export to S3: https://github.com/templateflow/tpl-Fixture/actions/runs/42 (success)" "${W}/mirrors/gh/pr-body.md"'
check "and the intake pull request" grep -q "accepted in templateflow/templateflow#301" "${W}/mirrors/gh/pr-body.md"
check "the MRG branch registers the pushed commit" test "$(sd rev-parse add/tpl-Fixture:tpl-Fixture 2> /dev/null)" = "${tip}"
check "and the submodule" eval '[[ "$(sd config --blob add/tpl-Fixture:.gitmodules submodule.tpl-Fixture.url)" == https://github.com/templateflow/tpl-Fixture ]] && sd config --blob add/tpl-Fixture:.gitmodules submodule.tpl-Fixture.datalad-id > /dev/null'
check "leaves the superdataset's master alone" test "$(sd rev-parse master)" = "${SD_MASTER}"

posts=$(gh_calls | grep -c "POST" || true)
intake 4-again tpl-Fixture 301
check "a second intake fails" test "${rc}" -ne 0
check "says why" logged 4-again "github.com/templateflow/tpl-Fixture exists and has content"
check "changes nothing" eval '[[ "$(gh_calls | grep -c POST)" == "${posts}" && "$(gh_tip tpl-Fixture)" == "${tip}" ]]'

# No commit in the toml, and the contributor's HEAD is the reviewed one; the sync fails
printf '[github]\nuser = "bob"\n' > "${W}/workspace/tpl-Second.toml"
start_intake 5-sync-fails tpl-Second 302
if second_tip=$(pushed tpl-Second); then
    run_record tpl-Second "${second_tip}" completed failure
fi
finish_intake
check "fails" test "${rc}" -ne 0
check "installs the commit the preview showed" test "$(hgit --git-dir="${W}/mirrors/github/tpl-Second.git" rev-parse master^ 2> /dev/null)" = "${SECOND}"
check "says why, with the run" logged 5-sync-fails "the sync https://github.com/templateflow/tpl-Second/actions/runs/42 ended with failure: no MRG pull request"
check "opens no pull request" eval '! gh_calls | grep -q "add/tpl-Second"'
check "pushes no MRG branch" eval '! sd rev-parse -q --verify add/tpl-Second > /dev/null'
# tfmgr add after 26.0.1 names the contributor's GIN gin-<login>: nothing to rename
check "gin-src is TemplateFlow's GIN" has_remote tpl-Second gin-src "location=https://gin.g-node.org/templateflow/tpl-Second "
check "the contributor's gin-bob stays" eval 'has_remote tpl-Second gin-bob "location=https://gin.g-node.org/bob/tpl-Second " && one_gin_src tpl-Second && ! logged 5-sync-fails "becomes gin-"'

printf '[github]\nuser = "carol"\ncommit = "%s"\n' "$(cat "${W}/mirrors/tpl-Third.reviewed")" > "${W}/workspace/tpl-Third.toml"
posts=$(gh_calls | grep -c "POST" || true)
intake 6-gin-src-taken tpl-Third 303
check "fails" test "${rc}" -ne 0
check "says why" logged 6-gin-src-taken "records https://gin.g-node.org/templateflow/tpl-Third already, as gin-src"
check "creates nothing" eval '[[ "$(gh_calls | grep -c POST)" == "${posts}" && ! -e "${W}/mirrors/github/tpl-Third.git" && ! -e "${W}/mirrors/gin/templateflow/tpl-Third" ]]'

echo
echo "${failures} failed check(s)"
exit "${failures}"
