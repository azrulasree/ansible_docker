# syntax=docker/dockerfile:1
#
# Ansible control node in a container.
#
#   image   = tooling: ansible-core, collections, git, ssh, the deploy scripts
#   volume  = content: the git checkout of this repo (/workspace/repo)
#   secrets = ./secrets, mounted read-only
#
# Deploying new work therefore never needs an image rebuild: the poller does
# `git pull` inside the volume and re-runs the playbook. Rebuild only when you
# change Dockerfile, requirements.yml or scripts/.

FROM python:3.12-slim

ARG TZ=Etc/UTC
ARG USER_UID=1000
ARG USER_GID=1000

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    LANG=C.UTF-8 \
    TZ=${TZ} \
    REPO_DIR=/workspace/repo \
    CONTENT_DIR=/workspace/repo/ansible \
    ANSIBLE_CONFIG=/workspace/repo/ansible/ansible.cfg \
    ANSIBLE_COLLECTIONS_PATH=/home/ansible/.ansible/collections:/usr/share/ansible/collections \
    ANSIBLE_HOME=/home/ansible/.ansible

# ---------------------------------------------------------------
# OS tooling
#   git             -> pull / push the content repo
#   openssh-client  -> Linux hosts over ssh, git over ssh
#   sshpass         -> network devices that only accept password auth
#   jq / yq         -> status files and safe inventory edits
#   iputils/dns/iproute2 -> reachability debugging from inside the box
# ---------------------------------------------------------------
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        diffutils \
        dnsutils \
        file \
        git \
        iproute2 \
        iputils-ping \
        jq \
        less \
        nano \
        openssh-client \
        patch \
        procps \
        rsync \
        sshpass \
        tar \
        unzip \
        vim-tiny \
    && ln -fs /usr/share/zoneinfo/${TZ} /etc/localtime \
    && rm -rf /var/lib/apt/lists/*

# yq (mikefarah) is not in Debian; fetch a static binary.
RUN set -eux; \
    case "$(dpkg --print-architecture)" in \
        amd64) yq_arch=amd64 ;; \
        arm64) yq_arch=arm64 ;; \
        *) yq_arch=386 ;; \
    esac; \
    curl -fsSL -o /usr/local/bin/yq \
        "https://github.com/mikefarah/yq/releases/latest/download/yq_linux_${yq_arch}"; \
    chmod 0755 /usr/local/bin/yq; \
    yq --version

# ---------------------------------------------------------------
# Python tooling
#   paramiko  -> used by ansible.netcommon.network_cli for some devices
#   pywinrm   -> only if you later add Windows targets
# ---------------------------------------------------------------
RUN pip install --no-cache-dir \
        "ansible-core==2.18.*" \
        "ansible-lint==24.*" \
        "paramiko" \
        "netaddr" \
        "dnspython" \
        "jmespath" \
        "pywinrm"

# Non-root runner. Match USER_UID to the host user when bind-mounting the repo.
RUN groupadd --gid ${USER_GID} ansible \
    && useradd --uid ${USER_UID} --gid ${USER_GID} --create-home --shell /bin/bash ansible

# Collections are baked in: reproducible, and no galaxy call at deploy time.
# Every directory in ~/.ansible must belong to ansible, not just the leaf:
# `install -d` only chowns the directories it is given, and ansible-galaxy needs
# a writable ~/.ansible/tmp beside the collections dir it is installing into.
# After editing ansible/requirements.yml run: make build
COPY --chown=ansible:ansible ansible/requirements.yml /tmp/requirements.yml
RUN install -d -o ansible -g ansible -m 0755 \
        /home/ansible/.ansible \
        /home/ansible/.ansible/collections \
        /home/ansible/.ansible/tmp \
        /home/ansible/.ansible/cp \
    && su -s /bin/bash ansible -c \
        "ansible-galaxy collection install -r /tmp/requirements.yml \
            -p /home/ansible/.ansible/collections --force" \
    && su -s /bin/bash ansible -c \
        "ansible-galaxy collection list | grep -c ." >/dev/null

# Seed: a minimal checkout used to populate an empty content volume, and to add
# files that a newer image brings but your repo does not have yet.
COPY --chown=ansible:ansible ansible/ /opt/seed/project/ansible/
COPY --chown=ansible:ansible .ansible-lint /opt/seed/project/.ansible-lint
COPY --chown=ansible:ansible scripts/ /scripts/
RUN chmod 0755 /scripts/*.sh \
    && install -d -o ansible -g ansible -m 0755 /workspace/repo/ansible /workspace/backups

USER ansible
WORKDIR /workspace/repo/ansible

ENTRYPOINT ["/scripts/entrypoint.sh"]
CMD ["sleep", "infinity"]
