# Container image that runs your code
FROM python:3.13.18-slim-bookworm

# git-annex, gh (GitHub API), and the shell tools of entrypoint.sh
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl gh git git-annex jq openssh-client \
    && rm -rf /var/lib/apt/lists/*

# tfmanager from PyPI; [content] adds nibabel for the image checks of validate
RUN python -m pip install --no-cache-dir "tfmanager[content] == 26.0.1"

# Copies your code file from your action repository to the filesystem path `/` of the container
COPY entrypoint.sh /entrypoint.sh

# Code file to execute when the docker container starts up (`entrypoint.sh`)
ENTRYPOINT ["/entrypoint.sh"]
