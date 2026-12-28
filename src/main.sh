#!/bin/false
# SPDX-License-Identifier: Apache-2.0 OR MIT
# shellcheck shell=bash # not executable, must be called with `--noprofile --norc --posix`
set -CeEuo pipefail
IFS=$'\n\t'

g() {
  IFS=' '
  builtin local cmd="$*"
  IFS=$'\n\t'
  printf '::group::%s\n' "${cmd#retry }"
  "$@" 2>&1
  printf '::endgroup::\n'
}
bail() {
  printf '::error::checkout-action: %s\n' "$*"
  exit 1
}
warn() {
  printf '::warning::checkout-action: %s\n' "$*"
}
# Use binaries available at standard location to prevent path interception.
# See resolve_path in action.yml for more.
# NB: Sync with it.
resolve_path() {
  for dir in /bin /usr/bin /sbin /usr/sbin; do
    if [[ -x "${dir}/$1" ]]; then
      printf '%s/%s\n' "${dir}" "$1"
      return
    fi
  done
  if [[ -e /etc/NIXOS && -x /run/current-system/sw/bin/"$1" ]]; then
    printf '/run/current-system/sw/bin/%s\n' "$1"
  elif [[ -e /etc/NIXOS && -x /run/wrappers/bin/"$1" ]]; then
    printf '/run/wrappers/bin/%s\n' "$1"
  elif [[ -e /etc/nix && -x /root/.nix-profile/bin/"$1" ]]; then
    printf '/root/.nix-profile/bin/%s\n' "$1"
  fi
}

# ------------------------------------------------------------------------------
# Preparation

if [[ "${RUNNER_OS}" == Windows ]]; then
  # See action.yml.
  printf '' >|"${USERPROFILE}/.checkout-action-init"
fi

token="${INPUT_TOKEN}"
# This prevents tokens from being exposed to subprocesses via environment variables.
# Note that this does not prevent token leaks via reading `/proc/*/environ` on Linux or
# via `ps -Eww` on macOS. It only reduces the risk of leaks.
unset INPUT_TOKEN

# Ignore environment variables that will be ignored when running taint checks, setuid, or setgid.
# See https://perldoc.perl.org/perlrun#ENVIRONMENT
# NB: Sync with install-required-tools.sh.
unset PERLLIB PERL5LIB PERL5OPT PERLIO PERLIO_DEBUG PERL5DB PERL5SHELL PERL_HASH_SEED PERL_PERTURB_KEYS PERL_HASH_SEED_DEBUG PERL_USE_UNSAFE_INC PERL_INTERNAL_RAND_SEED PERL_RAND_SEED
# Do similar for Python.
# See
# - https://docs.python.org/3/using/cmdline.html#environment-variables
# - https://docs.python.org/2/using/cmdline.html#environment-variables
# NB: Sync with install-required-tools.sh.
unset PYTHONHOME PYTHONPATH PYTHONPLATLIBDIR PYTHONSTARTUP PYTHONINSPECT PYTHONHASHSEED PYTHONUSERBASE PYTHONHTTPSVERIFY
export PYTHONSAFEPATH=1
# Unset environment variables that specify CA certificates, unless they refer to
# system-wide ones (nixos/nix image sets them by default).
is_trusted_ca() {
  case "$1" in
    # `:` is a separator of multiple directories.
    *:* | */../* | */..) return 1 ;;
    /etc/* | /usr/lib/* | /usr/share/* | /nix/*) return 0 ;;
    *) return 1 ;;
  esac
}
for name in SSL_CERT_FILE SSL_CERT_DIR NIX_SSL_CERT_FILE; do
  if ! is_trusted_ca "${!name:-}"; then
    unset "${name}"
  fi
done
# Unset most environment variables that affect git, since many of them can be used to execute
# arbitrary commands (e.g., GIT_ASKPASS), redirect connections (e.g., GIT_PROXY_COMMAND), or leak
# environment variables to files (e.g., GIT_TRACE_REDACT).
# NB: Sync with Windows step in action.yml.
for name in "${!GIT_@}"; do
  case "${name}" in
    GIT_LFS_SKIP_SMUDGE) continue ;;
    GIT_SSL_CAINFO | GIT_SSL_CAPATH)
      if is_trusted_ca "${!name}"; then
        continue
      fi
      ;;
  esac
  unset "${name}"
done

sleep=$(resolve_path sleep)
if [[ -n "${sleep}" ]]; then
  sleep() { "${sleep}" "$1"; }
else
  # Fallback to non-sleep when sleep is unavailable at standard location.
  # bash read has -t option, but use non-sleep to match src/install-required-tools for now.
  sleep() { :; }
fi
retry() {
  builtin local delay status
  for delay in 0 1 2 4 8 16 32 64; do
    if [[ "${delay}" != 0 && -n "${sleep}" ]]; then
      printf >&2 '%s fetch failed, retrying in %s seconds...\n' "$2" "${delay}"
      sleep "${delay}"
    fi
    status=0
    "$@" || status=$?
    if [[ "${status}" == 0 ]]; then
      return 0
    fi
  done
  return "${status}"
}
git=$(resolve_path git)
case "${RUNNER_OS}" in
  Windows)
    if [[ -z "${git}" ]]; then
      git=$(builtin type -P git || :)
      case "${git}" in
        /mingw64/bin/git) ;;                        # x86_64 runner default
        /clangarm64/bin/git) ;;                     # aarch64 runner default
        '/c/Program Files/Git/bin/git') ;;          # MSYS2
        '/cygdrive/c/Program Files/Git/bin/git') ;; # Cygwin
        *)
          if [[ -x /mingw64/bin/git ]]; then
            git=/mingw64/bin/git
          elif [[ -x /clangarm64/bin/git ]]; then
            git=/clangarm64/bin/git
          elif [[ -x '/c/Program Files/Git/bin/git' ]]; then
            git='/c/Program Files/Git/bin/git'
          elif [[ -x '/cygdrive/c/Program Files/Git/bin/git' ]]; then
            git='/cygdrive/c/Program Files/Git/bin/git'
          elif [[ -x 'C:\Program Files\Git\bin\git.exe' ]]; then
            git='C:\Program Files\Git\bin\git.exe'
          elif [[ -z "${git}" ]]; then
            bail "this action requires git"
          elif [[ -n "${HAS_TOKEN}" ]]; then
            bail "git is unavailable at standard location; found ${git}; aborting due to security reasons because 'token' input option is set"
          else
            warn "git is unavailable at standard location; using ${git}, but this may be blocked for security reasons in the future"
          fi
          ;;
      esac
    fi
    ;;
  *)
    if [[ -z "${git}" ]]; then
      git=$(builtin type -P git || :)
      if [[ -z "${git}" ]]; then
        bail "this action requires git"
      elif [[ -n "${HAS_TOKEN}" ]]; then
        bail "git is unavailable at standard location; found ${git}; aborting due to security reasons because 'token' input option is set"
      else
        warn "git is unavailable at standard location; using ${git}, but this may be blocked for security reasons in the future"
      fi
    fi
    ;;
esac
if [[ -n "${HAS_TOKEN}" ]]; then
  od=$(resolve_path od)
  hexdump=$(resolve_path hexdump)
  if [[ -z "${od}" && -z "${hexdump}" ]]; then
    bail "neither od nor hexdump is unavailable at standard location; aborting due to security reasons because 'token' input option is set"
  fi
fi

# ------------------------------------------------------------------------------
# Output CPU information to make it easier to debug the runner issues.

hw_info() {
  IFS=' '
  builtin local cmd="$*"
  IFS=$'\n\t'
  printf '::group::Show hardware information (%s)\n' "${cmd#retry }"
  "$@" 2>&1 || :
  printf '::endgroup::\n'
}
case "${RUNNER_OS}" in
  Linux)
    lscpu=$(resolve_path lscpu)
    if [[ -n "${lscpu}" ]]; then
      hw_info "${lscpu}"
    fi
    ;;
  macOS) hw_info /usr/sbin/sysctl hw.optional machdep.cpu ;;
  Windows) hw_info 'C:\Windows\system32\systeminfo.exe' ;;
esac

# ------------------------------------------------------------------------------
# Checkout

# Since we currently do not support checking out other repositories, this should always be enforced.
# https://github.blog/security/application-security/improving-git-protocol-security-github/
export GIT_ALLOW_PROTOCOL=https:ssh

repository_url="${INPUT_SERVER_URL}/${INPUT_REPOSITORY}"
if [[ -n "${HAS_TOKEN}" ]]; then
  protocol="${INPUT_SERVER_URL%%://*}"
  hostname="${INPUT_SERVER_URL#*://}"
  hostname="${hostname%%/*}"
  # Sanitize inputs and runner-provided environment variables for credential helper which uses line-separated format.
  # Also sanitize encoded newline (%0a) and carriage return (\r, %0d) for old git affected by CVE-2020-5260/CVE-2024-52006.
  for c in $'\n' '%0a' '%0A' $'\r' '%0d' '%0D'; do
    if [[ "${protocol}" == *"${c}"* || "${hostname}" == *"${c}"* || "${token}" == *"${c}"* ]]; then
      bail "github.server_url and 'token' input option must not contain newline"
    fi
  done
fi

wd="${PWD}"

# Since we disable template at git init, they normally do nothing, and in compromised environments
# (or environments that were previously compromised and only incompletely repaired) they can lead to
# arbitrary code execution.
# maintenance.auto takes precedence over gc.auto that we set later.
common_args=(-c core.hooksPath=/dev/null -c core.fsmonitor=false -c maintenance.auto=false)
# hooksPath=/dev/null doesn't disable config-based hooks added in Git 2.54:
# https://github.blog/open-source/git/highlights-from-git-2-54/#h-config-based-hooks
# So, disable them individually. This is not resistant to TOCTOU attacks, but AFAIK,
# Git 2.54 unfortunately does not provide an appropriate mechanism to prevent them.
hooks=(
  # List from https://git-scm.com/docs/githooks
  # (Last checked: 2.54.0. am, receive-pack, send-email, fsmonitor, and p4 related hooks omitted.)
  # pre-commit # commit
  # pre-merge-commit # merge
  # prepare-commit-msg # commit
  # commit-msg # commit/merge
  # post-commit # commit
  # pre-rebase # rebase
  post-checkout # checkout/switch
  # post-merge # pull
  # pre-push # push
  reference-transaction # any ref update
  # pre-auto-gc # gc
  # post-rewrite # commit/rebase
  post-index-change # any index update
)
for hook in "${hooks[@]}"; do
  # git hook list fails on old version or on no hook available.
  names=$("${git}" "${common_args[@]}" hook list "${hook}" 2>/dev/null || :)
  if [[ -n "${names}" ]]; then
    while IFS= read -r name; do
      common_args+=(-c "hook.${name}.enabled=false")
    done <<<"${names}"
  fi
done

git_version=$("${git}" "${common_args[@]}" version)
git_version="${git_version#git version }"
printf 'git version: %s\n' "${git_version}"
printf 'bash version: %s\n' "${BASH_VERSION:-}"
# Fetching by object ID requires git 1.8.3.
case "${git_version}" in
  0.* | 1.[0-8] | 1.[0-7].* | 1.8.[0-2] | 1.8.[0-2][!0-9]*) bail "this action requires git 1.8.3+" ;;
esac
# Before Git 2.1.1, -c key= is parsed as a key without a value.
# We use local config to mitigate the impact of their absence, but using git 2.0+ is best.
case "${git_version}" in
  1.* | 2.0.* | 2.1.0 | 2.1.0[!0-9]*)
    if [[ -n "${HAS_TOKEN}" ]]; then
      warn "when using 'token' input option, it is recommended using git 2.1.1+ for security reasons"
    fi
    has_c_flag_with_empty_val=''
    ;;
  *) has_c_flag_with_empty_val=1 ;;
esac

# Disable template to avoid needless copy of sample hooks and reduce risk of hook injections in
# compromised environments. This option takes precedence, so there is no need to modify environment
# variables or configs: https://git-scm.com/docs/git-init#_template_directory
init_args=(init --template='')
case "${#INPUT_SHA}" in
  40) export GIT_DEFAULT_HASH=sha1 ;;
  64)
    export GIT_DEFAULT_HASH=sha256
    # --object-format=sha256 to prevent old Git without SHA-256 support which ignores
    # GIT_DEFAULT_HASH creates a SHA-1 repository.
    init_args+=(--object-format=sha256)
    ;;
  *) bail "invalid github.sha" ;;
esac
g "${git}" "${common_args[@]}" -c advice.defaultBranchName=false "${init_args[@]}"

if ! diagnosis=$(LC_ALL=C "${git}" "${common_args[@]}" rev-parse --git-dir 2>&1); then
  case "${diagnosis}" in
    *'detected dubious ownership'* | *'unsafe repository'*) ;;
    *) bail "${diagnosis}" ;;
  esac
  if ! "${git}" "${common_args[@]}" config --global --add safe.directory "${wd}"; then
    warn "could not set safe.directory globally; setting it only for this action"
    common_args+=(-c "safe.directory=${wd}")
  fi
fi

g "${git}" "${common_args[@]}" remote add origin "${repository_url}"

g "${git}" "${common_args[@]}" config --local gc.auto 0

# Disable askPass to prevent arbitrary code execution if authentication fails.
# Enforce sslVerify to ensure security of https.
# (GIT_ASKPASS and GIT_SSL_NO_VERIFY are already unset.)
fetch_args=(
  -c core.askPass=/dev/null
  -c "http.${repository_url}.sslVerify=true"
  -c "https.${repository_url}.sslVerify=true"
)
# Block URL manipulation via proxy.
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
if [[ -n "${has_c_flag_with_empty_val}" ]]; then
  fetch_args+=(
    -c "http.${repository_url}.proxy="
    -c "https.${repository_url}.proxy="
  )
else
  "${git}" "${common_args[@]}" config --local "http.${repository_url}.proxy" ''
  "${git}" "${common_args[@]}" config --local "https.${repository_url}.proxy" ''
fi
fetch_args+=(fetch --prune --no-recurse-submodules --depth=1)
case "${INPUT_FETCH_TAGS}" in
  true) fetch_args+=(--tags) ;;
  false | "") fetch_args+=(--no-tags) ;;
  *) bail "Invalid value for 'input.fetch-tags' (expected 'true' or 'false')" ;;
esac
fetch_refs=()
checkout_args=(checkout --force)
if [[ "${INPUT_REF}" == "refs/heads/"* ]]; then
  branch="${INPUT_REF#refs/heads/}"
  remote_ref="refs/remotes/origin/${branch}"
  fetch_refs+=("+${INPUT_SHA}:${remote_ref}")
  checkout_args+=(-B "${branch}" "${remote_ref}")
else
  fetch_refs+=("+${INPUT_SHA}:${INPUT_REF}")
  checkout_args+=("${INPUT_REF}")
fi

IFS=' '
cmd="${git} ${common_args[*]} ${fetch_args[*]} origin ${fetch_refs[*]}"
IFS=$'\n\t'
printf '::group::%s\n' "${cmd}"
retry_fetch() {
  builtin local delay status
  for delay in 0 1 2 4 8 16 32 64; do
    if [[ "${delay}" != 0 && -n "${sleep}" ]]; then
      printf >&2 'git fetch failed, retrying in %s seconds...\n' "${delay}"
      sleep "${delay}"
    fi
    status=0
    if [[ -n "${HAS_TOKEN}" ]]; then
      rand
      INPUT_TOKEN="${token}" \
        "$@" -c "url.${repository_url}.insteadOf=${rand}" \
        "${fetch_args[@]}" "${rand}" "${fetch_refs[@]}" 2>&1 || status=$?
    else
      "$@" "${fetch_args[@]}" origin "${fetch_refs[@]}" 2>&1 || status=$?
    fi
    if [[ "${status}" == 0 ]]; then
      return 0
    fi
  done
  return "${status}"
}
if [[ -n "${HAS_TOKEN}" ]]; then
  # In url.*.insteadOf, global/local config is preferred over -c when URL is
  # the same. (In most options, -c is preferred over global/local config when
  # URL is the same.)
  # So using a sufficiently long random value as URL placeholder and replacing
  # it with -c option, to mitigate the risk of token leaks caused by compromised
  # global/local config. Since there is a brief window between the command being
  # exposed in /proc/*/cmdline and the config being resolved, it is technically
  # possible for a malicious url.*.insteadOf to inject local/global config,
  # causing a malicious repository hosted on the same host to be checked out
  # (though this is hard because we specify SHA in refspec).
  # Anyway, thanks to credential helper's hostname verification, sending
  # credentials to a malicious host should be prevented.
  rand() {
    # od is probably the most common, but it isn't installed by default on OpenWrt.
    # NB: Sync with test in tools/ci/test-bash-func.sh.
    # Refs: https://stackoverflow.com/a/34329799
    if [[ -n "${od}" ]]; then
      rand=$("${od}" -vN64 -An -tx1 /dev/urandom)
      rand="${rand//[$'\n' ]/}"
      if [[ "${#rand}" -eq 128 ]]; then
        return
      fi
    fi
    if [[ -n "${hexdump}" ]]; then
      rand=$("${hexdump}" -vn64 -e ' /1 "%02x"' /dev/urandom)
      if [[ "${#rand}" -eq 128 ]]; then
        return
      fi
    fi
    bail "internal error: failed to generate random value"
  }
  # The first credential.helper= is needed to ignore existing credential helpers.
  if [[ -n "${has_c_flag_with_empty_val}" ]]; then
    first_credential_helper=(-c credential.helper=)
  else
    "${git}" "${common_args[@]}" config --local credential.helper ''
    first_credential_helper=()
  fi
  # https://git-scm.com/docs/gitcredentials#_custom_helpers
  # NB: Sync credential helper function with tools/ci/test-bash-func.sh.
  # shellcheck disable=SC2016
  INPUT_PROTOCOL="${protocol}" \
    INPUT_HOSTNAME="${hostname}" \
    retry_fetch "${git}" "${common_args[@]}" \
    ${first_credential_helper[@]+"${first_credential_helper[@]}"} \
    -c credential."${repository_url}".helper='!f() {
protocol=""
host=""
while IFS= read -r line || [ -n "${line}" ]; do
  case "${line}" in
    protocol=*) protocol="${line#protocol=}" ;;
    host=*) host="${line#host=}" ;;
  esac
done
if [ "${protocol}" = "${INPUT_PROTOCOL}" ] && [ "${host}" = "${INPUT_HOSTNAME}" ]; then
  printf "protocol=%s\nhost=%s\nusername=x-access-token\npassword=%s\n" "${INPUT_PROTOCOL}" "${INPUT_HOSTNAME}" "${INPUT_TOKEN}"
fi
}; f'
else
  retry_fetch "${git}" "${common_args[@]}"
fi
printf '::endgroup::\n'

if [[ -z "${has_c_flag_with_empty_val}" ]]; then
  "${git}" "${common_args[@]}" config --unset --local "http.${repository_url}.proxy"
  "${git}" "${common_args[@]}" config --unset --local "https.${repository_url}.proxy"
  if [[ -n "${HAS_TOKEN}" ]]; then
    "${git}" "${common_args[@]}" config --unset --local credential.helper
  fi
fi

g retry "${git}" "${common_args[@]}" "${checkout_args[@]}"
