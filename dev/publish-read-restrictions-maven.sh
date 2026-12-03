#!/usr/bin/env bash
#
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements.  See the NOTICE file
# distributed with this work for additional information
# regarding copyright ownership.  The ASF licenses this file
# to you under the Apache License, Version 2.0 (the
# "License"); you may not use this file except in compliance
# with the License.  You may obtain a copy of the License at
#
#   http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing,
# software distributed under the License is distributed on an
# "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
# KIND, either express or implied.  See the License for the
# specific language governing permissions and limitations
# under the License.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
iceberg_home="$(cd "${script_dir}/.." >/dev/null 2>&1 && pwd)"
cd "${iceberg_home}"

group_id="com.datastrato"
group_path="com/datastrato"
upload_url="https://central.sonatype.com/api/v1/publisher/upload"
dry_run=0
version=""

usage() {
  echo "Usage: $0 --version VERSION [--dry-run]"
  echo
  echo "Builds all Iceberg Maven publications under ${group_id}, creates a signed"
  echo "Central Portal bundle, and uploads it as a user-managed deployment."
  echo "Artifact IDs use iceberg-* names; use a version such as experimental-1.13.1."
  echo "--dry-run skips the upload."
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || { echo "ERROR: --version requires a value" >&2; exit 1; }
      version="$2"
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -z "${version}" ]]; then
  echo "ERROR: --version is required" >&2
  exit 1
fi

if [[ ! "${version}" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ || "${version}" == *SNAPSHOT* ]]; then
  echo "ERROR: invalid Maven Central release version: ${version}" >&2
  exit 1
fi

require_tool() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERROR: required tool not found: $1" >&2; exit 1; }
}

require_env() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    echo "ERROR: required environment variable ${name} is not set" >&2
    exit 1
  fi
}

require_tool base64
require_tool curl
require_tool gpg
require_tool jar
require_tool python3

if command -v md5sum >/dev/null 2>&1; then
  md5_hex() { md5sum "$1" | cut -d' ' -f1; }
else
  require_tool md5
  md5_hex() { md5 -q "$1"; }
fi

if command -v sha1sum >/dev/null 2>&1; then
  sha1_hex() { sha1sum "$1" | cut -d' ' -f1; }
else
  require_tool shasum
  sha1_hex() { shasum -a 1 "$1" | cut -d' ' -f1; }
fi

require_env GPG_ID
require_env GPG_PASSPHRASE
if [[ "${dry_run}" -eq 0 ]]; then
  require_env CENTRAL_TOKEN_USERNAME
  require_env CENTRAL_TOKEN_PASSWORD
fi

tmp_repo="$(mktemp -d)"
cleanup() {
  rm -rf "${tmp_repo}"
  if [[ -n "${temporary_gnupg_home:-}" ]]; then
    rm -rf "${temporary_gnupg_home}"
  fi
}
trap cleanup EXIT

if [[ -n "${GPG_PRIVATE_KEY:-}" ]]; then
  temporary_gnupg_home="$(mktemp -d)"
  chmod 700 "${temporary_gnupg_home}"
  export GNUPGHOME="${temporary_gnupg_home}"
  printf '%s' "${GPG_PRIVATE_KEY}" | gpg --batch --import >/dev/null 2>&1 || {
    echo "ERROR: failed to import GPG_PRIVATE_KEY" >&2
    exit 1
  }
fi

gradle_publish() {
  ./gradlew \
    -Dmaven.repo.local="${tmp_repo}" \
    -PpublishGroup="${group_id}" \
    -PpublishVersion="${version}" \
    "$@" \
    -x test \
    --no-parallel \
    --no-build-cache \
    --no-configuration-cache
}

echo "==> Building all Iceberg publications (${group_id}:*:${version})"
gradle_publish \
  -DscalaVersion=2.12 \
  -DflinkVersions=1.20,2.1,2.2,2.3 \
  -DsparkVersions=3.5,4.0,4.1 \
  -DkafkaVersions=3 \
  publishApachePublicationToMavenLocal

echo "==> Building Spark 3.5 publications for Scala 2.13"
gradle_publish \
  -DscalaVersion=2.13 \
  -DflinkVersions= \
  -DsparkVersions=3.5 \
  -DkafkaVersions= \
  :iceberg-spark:iceberg-spark-3.5_2.13:publishApachePublicationToMavenLocal \
  :iceberg-spark:iceberg-spark-extensions-3.5_2.13:publishApachePublicationToMavenLocal \
  :iceberg-spark:iceberg-spark-runtime-3.5_2.13:publishApachePublicationToMavenLocal

group_dir="${tmp_repo}/${group_path}"
if [[ ! -d "${group_dir}" ]]; then
  echo "ERROR: Gradle did not produce artifacts under ${group_dir}" >&2
  exit 1
fi

find "${group_dir}" -type f \
  ! -name '*.jar' \
  ! -name '*.pom' \
  -delete

publication_count="$(find "${group_dir}" -type f -name '*.pom' | wc -l | tr -d ' ')"
echo "==> Prepared ${publication_count} Maven publications"

python3 "${script_dir}/validate-experimental-iceberg.py" "${group_dir}" "${version}"

echo "==> Signing and checksumming artifacts"
while IFS= read -r -d '' file; do
  printf '%s' "${GPG_PASSPHRASE}" | gpg \
    --batch \
    --yes \
    --pinentry-mode loopback \
    --passphrase-fd 0 \
    --local-user "${GPG_ID}" \
    --armor \
    --detach-sign \
    --output "${file}.asc" \
    "${file}"
  md5_hex "${file}" > "${file}.md5"
  sha1_hex "${file}" > "${file}.sha1"
done < <(find "${group_dir}" -type f -print0)

bundle_zip="${iceberg_home}/build/central-bundle-iceberg-${version}.zip"
mkdir -p "$(dirname "${bundle_zip}")"
if [[ -e "${bundle_zip}" ]]; then
  echo "ERROR: bundle already exists: ${bundle_zip}" >&2
  exit 1
fi

jar --create --file "${bundle_zip}" --no-manifest -C "${tmp_repo}" com
echo "==> Bundle created: ${bundle_zip}"

if [[ "${dry_run}" -eq 1 ]]; then
  echo "==> Dry run complete; no upload was performed"
  exit 0
fi

auth="$(printf '%s:%s' "${CENTRAL_TOKEN_USERNAME}" "${CENTRAL_TOKEN_PASSWORD}" | base64 | tr -d '\n')"
deployment_name="iceberg-${version}"

echo "==> Uploading a user-managed deployment"
deployment_id="$(curl --fail-with-body --silent --show-error \
  --request POST \
  --header "Authorization: Bearer ${auth}" \
  --form "bundle=@${bundle_zip}" \
  "${upload_url}?name=${deployment_name}&publishingType=USER_MANAGED")"

echo "==> Uploaded deployment: ${deployment_id}"
echo "Review validation results and click Publish at:"
echo "https://central.sonatype.com/publishing/deployments"
