#!/usr/bin/env bash
# Phase 9 (NFS -> Ceph): copy one PVC into another PVC of the same namespace with a one-shot Job,
# then verify every file by md5. Runbook: docs/rook-ceph/11-migration.md section 5.
#
#   bash rook-ceph-copy-pvc.sh <namespace> <source-pvc> <target-pvc>            # checks + print Job (default)
#   bash rook-ceph-copy-pvc.sh <namespace> <source-pvc> <target-pvc> --apply    # create Job, wait, print log
#   ... --clean-target   empty the target PVC before copying (re-copy after the source changed)
#
# Refuses to run while any pod still mounts either PVC: stop the workload first.
# The source is mounted read-only and never modified. The Job is kept for its log.
set -euo pipefail

usage() { sed -n '2,10p' "$0"; exit 1; }
[[ $# -ge 3 ]] || usage
NS=$1 SRC=$2 DST=$3
shift 3
APPLY=false
CLEAN=false
TIMEOUT=7200
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=true ;;
    --clean-target) CLEAN=true ;;
    --timeout) TIMEOUT="$2"; shift ;;
    *) usage ;;
  esac
  shift
done

IMAGE=docker.io/library/busybox:1.37.0
JOB="pvc-copy-$(printf '%s' "$DST" | md5sum | cut -c1-8)"

fail() { echo "FAIL: $*" >&2; exit 1; }

for pvc in "$SRC" "$DST"; do
  phase=$(kubectl -n "$NS" get pvc "$pvc" -o jsonpath='{.status.phase}' 2>/dev/null) || fail "PVC $NS/$pvc not found"
  [[ $phase == Bound ]] || fail "PVC $NS/$pvc is $phase, not Bound"
done
src_sc=$(kubectl -n "$NS" get pvc "$SRC" -o jsonpath='{.spec.storageClassName}')
dst_sc=$(kubectl -n "$NS" get pvc "$DST" -o jsonpath='{.spec.storageClassName}')
[[ $dst_sc == ceph-rbd* ]] || fail "target $DST uses StorageClass '$dst_sc', expected ceph-rbd*"
[[ $src_sc != "$dst_sc" ]] || fail "source and target use the same StorageClass '$src_sc'"

users=$(kubectl -n "$NS" get pod -o json | jq -r --arg a "$SRC" --arg b "$DST" '
  .items[]
  | select(.status.phase == "Running" or .status.phase == "Pending")
  | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $a or .persistentVolumeClaim.claimName == $b))
  | .metadata.name')
[[ -z $users ]] || fail "pods still mount $SRC or $DST: $(echo $users)"

if kubectl -n "$NS" get job "$JOB" >/dev/null 2>&1; then
  fail "Job $NS/$JOB already exists (previous run). Read its log, then: kubectl -n $NS delete job $JOB"
fi

psa=$(kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')
[[ $psa != restricted ]] || fail "namespace $NS enforces Pod Security 'restricted'; the copy pod must run as root"

read -r -d '' COPY_SCRIPT <<'EOF' || true
set -eu
count() { cd "$1" && find . -path ./lost+found -prune -o -print | wc -l; }
need=$(du -sk /src | cut -f1)
avail=$(df -k /dst | awk 'NR==2 {print $4}')
echo "source: $(count /src) entries, ${need} KiB; target free: ${avail} KiB"
[ "$need" -lt "$avail" ] || { echo "FAIL: target too small"; exit 1; }
extra=$(find /dst -mindepth 1 -maxdepth 1 ! -name lost+found | wc -l)
if [ "$extra" -gt 0 ] && [ "$CLEAN_TARGET" = true ]; then
  echo "cleaning target: removing $extra top-level entries"
  find /dst -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf {} +
elif [ "$extra" -gt 0 ]; then
  echo "WARN: target not empty ($extra top-level entries), files will be overwritten"
fi
start=$(date +%s)
cp -a /src/. /dst/
echo "copied in $(( $(date +%s) - start ))s"
cd /src && find . -path ./lost+found -prune -o -type f -exec md5sum {} + > /tmp/src.md5
cd /dst
if ! md5sum -c /tmp/src.md5 > /tmp/check.txt 2>&1; then
  grep -v ': OK$' /tmp/check.txt | head -50
  echo VERIFY_FAILED
  exit 1
fi
echo "files verified: $(wc -l < /tmp/src.md5)"
n_src=$(count /src) n_dst=$(count /dst)
echo "entries: source $n_src, target $n_dst"
echo "root owner/mode: source $(stat -c '%u:%g %a' /src), target $(stat -c '%u:%g %a' /dst)"
if [ "$n_src" -ne "$n_dst" ]; then
  echo "target has entries the source does not (stale copy?): re-run with --clean-target"
  echo VERIFY_FAILED
  exit 1
fi
echo VERIFY_OK
EOF

MANIFEST=$(jq -n --arg ns "$NS" --arg job "$JOB" --arg src "$SRC" --arg dst "$DST" \
  --arg image "$IMAGE" --arg script "$COPY_SCRIPT" --arg clean "$CLEAN" '{
  apiVersion: "batch/v1", kind: "Job",
  metadata: {name: $job, namespace: $ns,
    labels: {"npd.io/migration": "nfs-to-ceph"},
    annotations: {"npd.io/source-pvc": $src, "npd.io/target-pvc": $dst}},
  spec: {backoffLimit: 0, template: {
    metadata: {labels: {"npd.io/migration": "nfs-to-ceph"}},
    spec: {
      restartPolicy: "Never",
      automountServiceAccountToken: false,
      securityContext: {runAsUser: 0, runAsGroup: 0, seccompProfile: {type: "RuntimeDefault"}},
      containers: [{name: "copy", image: $image, command: ["/bin/sh", "-c", $script],
        env: [{name: "CLEAN_TARGET", value: $clean}],
        securityContext: {allowPrivilegeEscalation: false},
        resources: {requests: {cpu: "100m", memory: "64Mi"}, limits: {memory: "512Mi"}},
        volumeMounts: [{name: "src", mountPath: "/src", readOnly: true}, {name: "dst", mountPath: "/dst"}]}],
      volumes: [{name: "src", persistentVolumeClaim: {claimName: $src, readOnly: true}},
                {name: "dst", persistentVolumeClaim: {claimName: $dst}}]}}}}')

echo "Checks OK: $NS/$SRC ($src_sc) -> $NS/$DST ($dst_sc), no pod mounts either PVC."
! $CLEAN || echo "--clean-target: the Job empties $NS/$DST before copying."
if ! $APPLY; then
  echo "Job that --apply would create:"
  echo "$MANIFEST" | kubectl create --dry-run=client -o yaml -f -
  exit 0
fi

echo "$MANIFEST" | kubectl create -f -
end=$((SECONDS + TIMEOUT))
result=timeout
while (( SECONDS < end )); do
  status=$(kubectl -n "$NS" get job "$JOB" -o jsonpath='{.status.succeeded}/{.status.failed}')
  case $status in
    1/*) result=succeeded; break ;;
    */1) result=failed; break ;;
  esac
  sleep 5
done
kubectl -n "$NS" logs "job/$JOB" || true
echo "Job $NS/$JOB: $result"
[[ $result == succeeded ]]
