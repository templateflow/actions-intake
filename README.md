# Intake pipeline action

This action adds a new template to the TemplateFlow Archive. It runs when a pull request that
adds `tpl-<ID>.toml` merges into the `tpl-intake` branch of
[templateflow/templateflow](https://github.com/templateflow/templateflow)
(`.github/workflows/build-submission.yaml` there). `tfmgr add`, from
[python-manager](https://github.com/templateflow/python-manager), opens those pull requests:

```toml
[github]
user = "<the contributor's GitHub login>"
commit = "<the commit to install>"  # optional; tfmgr add 26.0 does not write it
```

## What it does

1. It installs `github.com/<user>/tpl-<ID>` at the toml's `commit`. When the toml has none, the
   contributor's HEAD must be the commit the
   [intake preview](https://www.templateflow.org/intake-previews/) of that pull request showed
   (`templates["tpl-<ID>"]` in its `manifest.json`), or the intake stops.
2. It gets the annexed content (from the contributor's GIN) and validates the template:
   `tfmgr validate --mode strict --level content`. The report goes to the job summary and to the
   pull request on the Archive. The submission must not have a `.github` folder, submodules or a
   special remote named `s3`.
3. It creates `templateflow/tpl-<ID>` on GitHub and on GIN, and adds the sync workflow from
   [gha-workflow-superdataset](https://github.com/templateflow/gha-workflow-superdataset).
   `gin-src` becomes TemplateFlow's GIN, the only remote of that name, which gets the git
   history and the annexed content. The contributor's GIN stays a source of the data: `tfmgr
   add` up to 26.0.1 names it `gin-src`, and the intake renames it `gin-<user>` (later versions
   name it so already). A submission that records TemplateFlow's GIN as `gin-src` already is
   refused. Then the intake pushes to GitHub.
4. That push runs the sync ([actions-template](https://github.com/templateflow/actions-template)),
   which creates the template's S3 remote and exports it. The intake waits for that run (up to
   60 minutes).
5. If the sync succeeded, it opens the pull request (`MRG: tpl-<ID>`) that adds the template to
   the superdataset, with the sync run and the validation report. Otherwise it fails with the
   link to the run.

Nothing is created before step 3, and step 3 stops if either repository exists and has
content. When an intake fails after step 3, finish by hand: fix what failed, run the template's
sync again (`workflow_dispatch`), and open the pull request.

The image has git, git-annex, gh and tfmanager (from PyPI, at the version the `Dockerfile`
pins). It does not use DataLad: content that only a DataLad special remote can provide is not
retrieved, and the intake stops before creating anything.

## Inputs

The action reads its inputs from the environment, and stops if one is missing:

- `TEMPLATE_ID`: `tpl-<ID>`;
- `PR_NUMBER`: the merged pull request on templateflow/templateflow;
- `GITHUB_TOKEN`: a token that can create repositories in the templateflow organization, push
  branches to templateflow/templateflow, open pull requests and read Actions runs;
- `GIN_TOKEN`: a GIN token that can create repositories in the templateflow organization on GIN;
- `SSH_PRIVATE_KEY`: an SSH key registered on GIN, with push access to those repositories.

`name` and `email` set the git identity of the commit that adds the sync workflow.

## Example usage

```YAML
uses: templateflow/actions-intake@main
env:
  TEMPLATE_ID: tpl-Example
  PR_NUMBER: 123
  SSH_PRIVATE_KEY: ${{ secrets.TEMPLATEFLOW_SSH_KEY }}
  GITHUB_TOKEN: ${{ secrets.NIPREPS_BOT_PAT }}
  GIN_TOKEN: ${{ secrets.GIN_TOKEN }}
with:
  name: NiPreps Bot
  email: nipreps@gmail.com
```

## Testing

`ACTIONS_TEMPLATE=DIR tests/e2e/run.sh [WORKDIR]` runs the action offline with docker, where DIR
is a checkout of actions-template. GitHub and GIN are local repositories, a fake `gh` answers
GitHub's API, a small server stands for GIN's API, the previews' manifest and the sync workflow,
and S3 is a [moto](https://github.com/getmoto/moto) server; the containers have no outside
network. It covers an invalid toml, a contributor's HEAD that is not the reviewed commit, a full
intake (actions-template's sync runs on the new repository, and the test checks the S3 objects
and the pull request), a second intake of the same template, a failed sync, both namings of the
contributor's GIN remote, and a submission that records TemplateFlow's GIN already. CI runs it on
every pull request, with actions-template's `main`.
