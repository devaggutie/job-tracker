#!/usr/bin/env bash
# EC2 user-data — paste this whole file into the launch wizard's "User data" field.
# Bootstraps Docker and clones the repo. Safe to re-run.
set -euo pipefail

exec > /var/log/job-tracker-userdata.log 2>&1

apt-get update
apt-get install -y git curl
curl -fsSL https://get.docker.com | sh
systemctl enable --now docker
usermod -aG docker ubuntu

mkdir -p /opt/job-tracker
if [ ! -d /opt/job-tracker/.git ]; then
  git clone https://github.com/devaggutie/job-tracker.git /opt/job-tracker
fi
