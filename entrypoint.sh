#!/bin/bash

# Setting up #######################################################################
# Nothing here is interactive: never wait for an editor
export GIT_EDITOR=true
# DataLad (create-sibling-github --credential github) and gh read the token from these
export DATALAD_CREDENTIAL_GITHUB_TOKEN=${GITHUB_TOKEN}
export GH_TOKEN=${GITHUB_TOKEN}

# Pacify git
git config --global user.name "$1"
git config --global user.email "$2"

unset GITHUB_USER
unset GITHUB_TOKEN

# Create ~/.ssh folder
mkdir -p /root/.ssh
chmod 700 /root/.ssh

# Add trusted hosts
ssh-keyscan -t rsa -H github.com | install -m 600 /dev/stdin /root/.ssh/known_hosts
ssh-keyscan -t rsa -H gin.g-node.org >> /root/.ssh/known_hosts

# Start ssh agent
eval "$(ssh-agent -s)"

# Add key to ssh agent
ssh-add - <<< "${SSH_PRIVATE_KEY}"

# Pull down template
CFG_FILE=$( find $PWD -type f -name "${TEMPLATE_ID}.toml" )
GH_SUBMITTER=$( python -c "import toml; from pathlib import Path; print(toml.loads((Path('${CFG_FILE}')).read_text())['github']['user']);" )

if [[ "$GH_SUBMITTER" == "" ]]; then
    echo "Could not find submitter's GH username"
    exit 1
fi
pushd $HOME
# Never publish a template with missing data: the dataset must install, and every
# annexed file must have been retrieved (from the submission's GIN sibling)
if ! datalad install -g https://github.com/${GH_SUBMITTER}/${TEMPLATE_ID}; then
    echo "ERROR: could not install https://github.com/${GH_SUBMITTER}/${TEMPLATE_ID} with its data."
    echo "Is the submission's data published on GIN (datalad create-sibling-gin)?"
    exit 1
fi
if ! MISSING=$( git -C ${TEMPLATE_ID} annex find --not --in here ); then
    echo "ERROR: could not list the annexed files of ${TEMPLATE_ID}."
    exit 1
fi
if [[ -n "$MISSING" ]]; then
    echo "ERROR: could not retrieve the content of these files of ${TEMPLATE_ID}:"
    echo "$MISSING"
    echo "Is the submission's data published on GIN (datalad create-sibling-gin)?"
    exit 1
fi
datalad export-archive -d ${TEMPLATE_ID} $HOME/${TEMPLATE_ID}.tar.gz
popd

# Install TemplateFlow
datalad install git@github.com:templateflow/templateflow.git
pushd templateflow/
# Work on a new branch
git checkout -b "add/${TEMPLATE_ID}" origin/master
popd

####################################################################################
# Prepare intake ###################################################################
mkdir -p $HOME/tmp

pushd $HOME/tmp
tar xzvf $HOME/${TEMPLATE_ID}.tar.gz
find ${TEMPLATE_ID}/ -name "\.*" -exec rm -rf {} +

TEMPLATE_DESC=$( cat "${TEMPLATE_ID}/template_description.json" | jq -r ".Name" )
echo "Validating <${TEMPLATE_ID}> (${TEMPLATE_DESC})"
# The data are published as submitted: they must already follow the TemplateFlow rules.
# The report goes to the job summary and, if it passes, to the Archive PR.
tfmgr validate --mode strict --level content --format markdown \
               -o $HOME/validation.md ${TEMPLATE_ID}
VALIDATION_STATUS=$?
if [[ -s $HOME/validation.md ]]; then
    cat $HOME/validation.md
    if [[ -n "${GITHUB_STEP_SUMMARY}" ]]; then
        cat $HOME/validation.md >> "${GITHUB_STEP_SUMMARY}"
    fi
fi
if (( VALIDATION_STATUS != 0 )); then
    echo "ERROR: ${TEMPLATE_ID} does not follow the TemplateFlow rules (exit ${VALIDATION_STATUS})."
    echo "Run 'tfmgr validate --mode strict --level content' on the submission to list them."
    exit 1
fi
popd

pushd templateflow/
# Initialize the datalad sub-dataset
datalad create -c text2git -d . -D "${TEMPLATE_DESC}" ${TEMPLATE_ID}
cp .gitattributes ${TEMPLATE_ID}/.gitattributes

mkdir -p ./${TEMPLATE_ID}/.github/workflows
curl -sSL https://raw.githubusercontent.com/templateflow/gha-workflow-superdataset/main/update.yml \
     -o ./${TEMPLATE_ID}/.github/workflows/update-superdataset.yml
datalad save -d ./${TEMPLATE_ID} -m "chore: procedure + update superdataset action"

# Finally populate contents
mv $HOME/tmp/${TEMPLATE_ID}/* ./${TEMPLATE_ID}/
datalad save -d ./${TEMPLATE_ID} -m "chore: populate template contents"

####################################################################################

# Finish intake ####################################################################
echo "Publishing new template..."

# Create a GIN repo under templateflow/ org
# Hopefully handled by datalad after https://github.com/datalad/datalad/issues/5935
curl -v -H "Authorization: token ${GIN_TOKEN}" \
     https://gin.g-node.org/api/v1/org/templateflow/repos \
     -d name="${TEMPLATE_ID}" -d description="${TEMPLATE_DESC}"

# Prepare siblings
pushd ${TEMPLATE_ID}/
datalad siblings add -d . --name gin \
                 --pushurl git@gin.g-node.org:/templateflow/${TEMPLATE_ID}.git \
                 --url https://gin.g-node.org/templateflow/${TEMPLATE_ID}
git config --unset-all remote.gin.annex-ignore
datalad save -d . -m "chore: setup GIN sibling"
datalad push --to gin .
datalad siblings configure --name gin --as-common-datasrc gin-src
datalad push --to gin .

datalad create-sibling-github -d . --credential github --access-protocol ssh \
                              --publish-depends gin -s origin templateflow/${TEMPLATE_ID}
datalad save -d . -m "chore: setup GH sibling"
datalad push --to origin .

# Enable Amazon S3 public remote
git annex initremote s3 \
                     type=S3 \
                     encryption=none \
                     public=yes \
                     bucket=templateflow \
                     exporttree=yes \
                     versioning=yes \
                     "fileprefix=${TEMPLATE_ID}/" \
                     autoenable=true \
                     "publicurl=https://templateflow.s3.amazonaws.com/"
datalad save -d . -m "chore: setup s3 annex-remote"
git annex export master --to s3

datalad push --to gin .
datalad push --to origin .

# Ready!
popd
datalad save -m "add(${TEMPLATE_ID}): new template"

# Fixup submodule URL
sed -i -e "s+url = ./${TEMPLATE_ID}+url = https://github.com/templateflow/${TEMPLATE_ID}.git+g" .gitmodules
datalad save -m "fix(submodules): set the github repo url for new template ${TEMPLATE_ID}"

# Conclude
datalad push --to origin .

{
    echo "Name: ${TEMPLATE_DESC}"
    echo ""
    echo "## Validation"
    echo ""
    cat $HOME/validation.md
    echo ""
    echo "## Template description"
    echo ""
    echo '```JSON'
    cat ${TEMPLATE_ID}/template_description.json
    echo '```'
} > $HOME/pr-message.md

# Send PR
gh pr create --repo templateflow/templateflow --base master --head "add/${TEMPLATE_ID}" \
             --title "MRG: \`\`${TEMPLATE_ID}\`\`" --body-file $HOME/pr-message.md
