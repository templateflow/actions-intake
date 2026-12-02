# Intake pipeline action

This action finalizes the intake process

The submission is published as submitted: it must pass
`tfmgr validate --mode strict --level content` (from
[python-manager](https://github.com/templateflow/python-manager), at the tag the
`Dockerfile` pins). The validation report goes to the job summary and to the body of
the pull request on the Archive.

## Inputs

The action takes environment variables as inputs (`GITHUB_REPOSITORY`) and a secret access token (with write permissions to `templateflow/templateflow`)

## Example usage

```YAML
uses: actions/actions-intake@master
env:
  SSH_PRIVATE_KEY: ${{ secrets.SSH_PRIVATE_KEY }}
  GITHUB_USER: nipreps-bot
  GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
  AWS_ACCESS_KEY_ID: ${{ secrets.AWS_ACCESS_KEY_ID }}
  AWS_SECRET_ACCESS_KEY: ${{ secrets.AWS_SECRET_ACCESS_KEY }}
  GIN_TOKEN: ${{ secrets.GIN_TOKEN }}
with:
  name: NiPreps Bot
  email: nipreps@gmail.com
```
