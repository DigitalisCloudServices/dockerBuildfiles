FROM alpine:3.24
# Trivy gate (fixable CRITICAL/HIGH): OS packages to the distribution's fixed versions (2026-12-11).
# hadolint ignore=DL3005,DL3018,DL3041
RUN if command -v apk >/dev/null 2>&1; then apk upgrade --no-cache; \
    elif command -v microdnf >/dev/null 2>&1; then microdnf -y upgrade --nodocs && microdnf clean all; \
    elif command -v apt-get >/dev/null 2>&1; then apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get -y upgrade && rm -rf /var/lib/apt/lists/*; fi

# ── Runtime dependencies ──────────────────────────────────────────────────────
# mysql-client   : mysqldump + mysql CLI (for DB access and backups)
# curl + jq      : Vault API calls
# openssl        : AES-256 archive encryption
# rclone         : optional upload of completed backup archives to remote storage
# msmtp          : lightweight SMTP client for email notifications
# tini           : clean PID 1 signal handling
# supercronic    : cron for containers. It runs jobs as the current user and logs
#                  each run to stderr. busybox crond cannot work here: it needs root
#                  to change identity for every job and only loads crontabs owned
#                  by root.
# bash           : backup/restore scripts require bash
# coreutils      : sha256sum, date, etc.
# busybox-extras : nslookup for network diagnostics
#
# The user must stay 100:101. Hosts give the mounted backup directories to those ids, so a change
# would leave existing archives unreadable and the directory unwritable. Alpine 3.24 hands the ids
# to klogd, which nothing here runs, so klogd is removed first.
RUN apk add --no-cache \
      bash \
      coreutils \
      curl \
      gettext \
      inotify-tools \
      jq \
      mysql-client \
      msmtp \
      openssl \
      rclone \
      supercronic \
      tini \
 && deluser klogd \
 && addgroup -S -g 101 admin \
 && adduser  -S -u 100 -G admin -s /bin/bash admin \
 && mkdir -p /var/spool/cron/crontabs \
 && chown admin:admin /var/spool/cron/crontabs \
 && chmod 700 /var/spool/cron/crontabs \
 && rm -f /etc/crontabs/root \
 && mkdir -p /opt/cron.d \
 && chown admin:admin /opt/cron.d \
 && mkdir -p /opt/admin/commands

# ── Copy admin scripts ────────────────────────────────────────────────────────
COPY scripts/ /opt/admin/scripts/
RUN chmod +x /opt/admin/scripts/*.sh \
 && chown -R admin:admin /opt/admin

# An application adds its own commands by mounting a directory at /opt/admin/commands. It comes last
# in PATH, so a command there cannot replace one of the image's tools.
ENV PATH="${PATH}:/opt/admin/commands"

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh \
 && find / -xdev -type f -perm /6000 -exec chmod a-s {} +

# Backup archives land here; mount a host path or named volume for persistence
VOLUME ["/backups"]

USER admin
WORKDIR /opt/admin

ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/entrypoint.sh"]
# Default: run scheduled backups.  Override CMD for one-off operations:
#   docker exec <container> /usr/local/bin/entrypoint.sh backup now
#   (a restore runs on the host, inside the primary's container: root logs in only there)
CMD ["schedule"]
