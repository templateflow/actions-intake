# Container image that runs your code
FROM python:3.13.18-slim-bookworm

# git-annex (with S3 support), gh to open the Archive PR, and the shell tools of entrypoint.sh
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl gh git git-annex jq openssh-client \
    && rm -rf /var/lib/apt/lists/*

# tfmanager at a release tag; [content] adds nibabel for the image checks of validate
RUN python -m pip install --no-cache-dir \
        "datalad == 1.8.0" \
        "tfmanager[content] @ git+https://github.com/templateflow/python-manager.git@26.0.0rc14"

# Copies your code file from your action repository to the filesystem path `/` of the container
COPY entrypoint.sh /entrypoint.sh

# Code file to execute when the docker container starts up (`entrypoint.sh`)
ENTRYPOINT ["/entrypoint.sh"]
