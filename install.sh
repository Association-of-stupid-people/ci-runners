#!/usr/bin/env bash
# Installs/updates every runner scale set in scale-sets/ (release name = file name) and the ci-<C>c-<G>g sets from
# CI_SIZES in config.env. Run after bootstrap.sh.
# Usage: sudo bash install.sh    (asks for the GitHub PAT when the secret is missing)
#        GH_PAT=... sudo -E bash install.sh    (automation, or a new arc-github token; lands in shell history)
set -euo pipefail
cd "$(dirname "$0")"
. ./versions.env
. ./config.env
# Not committed: settings that name private repos (SCALE_SET_URLS).
if [ -f ./config.local.env ]; then . ./config.local.env; fi
for s in ${CI_SIZES-}; do
  c=${s%%c*}; g=${s#*c}; g=${g%g}
  case "$s:$c:$g" in *c*g:[1-9]*:[1-9]*) ;; *) c=x ;; esac
  case "$c$g" in *[!0-9]*) echo "bad CI_SIZES entry: $s (<cores>c<GiB>g, e.g. \"2c2g 4c8g\")" >&2; exit 1 ;; esac
done
for p in ${SCALE_SET_URLS-}; do
  case "$p" in ?*=https://?*) ;; *) echo "bad SCALE_SET_URLS entry: $p (<scale set>=<URL>)" >&2; exit 1 ;; esac
  # A misspelt name only loses its own scale set (skipped below, without an entry); the others still install.
  [ -f "scale-sets/${p%%=*}.yaml" ] || echo "SCALE_SET_URLS: no scale-sets/${p%%=*}.yaml, entry ignored" >&2
done
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
NS=arc-runners

# The runner image runs as uid 1001; npm cache is shared by the bibg-light pods.
install -d -o 1001 -g 1001 /var/lib/bibg-ci/npm-cache
install -d /var/lib/bibg-ci/heavy-docker

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
# Secret <name> holds the token for <url>. Created when missing or empty (one with a token or GitHub App keys is
# kept); GH_PAT replaces the whole main secret arc-github (App keys too), and no other. Returns 1 when the secret is
# missing and no PAT is given (no terminal, or an empty answer). Any other failure exits: callers test the result,
# so set -e is off here.
ensure_pat() { # <secret name> <config url>
  local name=$1 url=$2 pat='' found verb=create hint="empty = skip what uses it"
  [ "$name" = arc-github ] && { pat=${GH_PAT:-}; hint=required; }
  if [ -z "$pat" ]; then
    # Counts the bytes of the stored credential without keeping it in a variable.
    found=$(kubectl -n "$NS" get secret "$name" --ignore-not-found \
      -o jsonpath='{.data.github_token}{.data.github_app_id}' | wc -c) ||
      { echo "cannot read secret $name" >&2; exit 1; }
    if [ "$found" -gt 0 ]; then
      # Older versions stored it with apply, which also left a copy of the token in the last-applied annotation.
      kubectl -n "$NS" annotate secret "$name" kubectl.kubernetes.io/last-applied-configuration- >/dev/null ||
        echo "warning: secret $name may still hold an old token in its last-applied annotation" >&2
      return 0
    fi
    # Prompt instead of an env var so the token stays out of shell history.
    if [ -t 0 ]; then
      read -rsp "GitHub PAT for $url (secret $name, $hint; which token: see README): " pat || pat=; echo
    else
      echo "no terminal to ask for the PAT of $url (secret $name); see usage" >&2
    fi
    [ -n "$pat" ] || return 1
  fi
  # Not apply: it would copy the token into the last-applied annotation, which dashboards that hide secret values
  # still show, and over an existing `kubectl create`d secret it merges, keeping App keys next to the token, which
  # ARC rejects. An existing secret is replaced whole.
  kubectl -n "$NS" get secret "$name" -o name >/dev/null 2>&1 && verb=replace
  # Via stdin so the token never shows up in the process list.
  printf %s "$pat" | kubectl -n "$NS" create secret generic "$name" --from-file=github_token=/dev/stdin \
    --dry-run=client -o yaml | kubectl "$verb" -f - || { echo "cannot store secret $name" >&2; exit 1; }
}
ensure_pat arc-github "$GITHUB_CONFIG_URL" || { echo "a PAT for $GITHUB_CONFIG_URL is required" >&2; exit 1; }
# BuildKit cache in the persistent bibg-heavy daemon is trimmed to this size.
kubectl -n "$NS" create configmap bibg-heavy-docker \
  --from-literal=daemon.json='{"builder":{"gc":{"enabled":true,"defaultKeepStorage":"40GB"}}}' \
  --dry-run=client -o yaml | kubectl apply -f -

CHART=oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set
for f in scale-sets/*.yaml; do
  name=$(basename "$f" .yaml)
  url=$GITHUB_CONFIG_URL entry=
  for p in ${SCALE_SET_URLS-}; do [ "${p%%=*}" = "$name" ] && { url=${p#*=}; entry=1; }; done
  secret=$(sed -n "s/^githubConfigSecret:[[:space:]]*[\"']*\([^[:space:]#\"']*\).*/\1/p" "$f")
  [ -n "$secret" ] || { echo "$f: githubConfigSecret is missing" >&2; exit 1; }
  # The main token registers runners at GITHUB_CONFIG_URL only, and a scale set's own token at its own URL only
  # (a misspelt or missing SCALE_SET_URLS entry must not move it to the main org).
  if [ "$url" != "$GITHUB_CONFIG_URL" ] && [ "$secret" = arc-github ]; then
    echo "$f: registered at $url, so it needs its own githubConfigSecret (not arc-github)" >&2; exit 1
  fi
  if [ "$url" = "$GITHUB_CONFIG_URL" ] && [ "$secret" != arc-github ]; then
    if [ -n "$entry" ]; then
      echo "skip $name: its SCALE_SET_URLS entry is GITHUB_CONFIG_URL, but its secret $secret is for another" \
        "org/repo" >&2
    else
      echo "skip $name: no SCALE_SET_URLS entry (its secret $secret is for another org/repo;" \
        "add $name=<URL> to SCALE_SET_URLS in config.local.env)" >&2
    fi
    continue
  fi
  # Without its PAT (automation run, empty answer) only this scale set is skipped; the others still get installed.
  ensure_pat "$secret" "$url" || { echo "skip $name: no PAT for $url" >&2; continue; }
  helm upgrade --install "$name" --namespace "$NS" --version "$ARC_VERSION" -f "$f" \
    --set githubConfigUrl="$url" "$CHART"
done

# Sized sets ci-<C>c-<G>g: request = limit for CPU and memory (Guaranteed QoS). maxRunners = how many pods of that
# size the node fits on its own; when sizes are mixed the scheduler keeps the extra pods Pending (their jobs wait)
# until cores and memory free up. 512 MiB / 500m are left for system pods (coredns, metrics-server, ...).
mem=$(kubectl get nodes -o jsonpath='{.items[0].status.allocatable.memory}')
mem_b=$(numfmt --from=auto "$mem")
alloc_mib=$(( mem_b / 1048576 - 512 ))
cpu=$(kubectl get nodes -o jsonpath='{.items[0].status.allocatable.cpu}')
case "$cpu" in *m) cpu_m=${cpu%m} ;; ''|*[!0-9]*) echo "unexpected allocatable cpu: $cpu" >&2; exit 1 ;; *) cpu_m=$(( cpu * 1000 )) ;; esac
cpu_m=$(( cpu_m - 500 ))
for s in ${CI_SIZES-}; do
  c=${s%%c*}; g=${s#*c}; g=${g%g}
  name="ci-${c}c-${g}g"
  max=$(( alloc_mib / (g * 1024) ))
  if [ $(( cpu_m / (c * 1000) )) -lt "$max" ]; then max=$(( cpu_m / (c * 1000) )); fi
  [ "$max" -ge 1 ] || { echo "skip $name: node has only ${cpu_m}m CPU / ${alloc_mib} MiB allocatable" >&2; continue; }
  # maxRunners and minRunners must stay --set (int): as a string maxRunners is dropped (= unlimited), and the chart compares
  # them with gt, which fails for a file value (float64) next to a --set value (int64).
  helm upgrade --install "$name" --namespace "$NS" --version "$ARC_VERSION" -f sized.yaml \
    --set githubConfigUrl="$GITHUB_CONFIG_URL" --set runnerScaleSetName="$name" --set maxRunners="$max" --set minRunners=0 \
    --set-string template.spec.resources.requests.cpu="$c" --set-string template.spec.resources.limits.cpu="$c" \
    --set-string template.spec.resources.requests.memory="${g}Gi" \
    --set-string template.spec.resources.limits.memory="${g}Gi" "$CHART"
done
kubectl -n arc-systems get pods
