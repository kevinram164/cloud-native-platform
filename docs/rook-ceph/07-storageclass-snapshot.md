# Phase 6 — StorageClass và VolumeSnapshot

> Trạng thái: **đã phê duyệt** (2026-12-19, snapshot-controller ở namespace riêng, smoke test trong Phase 6). Triển khai từng bước.
> Tiền đề: Phase 5 hoàn tất (`HEALTH_OK`, `ceph-rbd-pool` Ready, CSI RBD 2 ctrlplugin + 5 nodeplugin).

## 1. WHY — vì sao cần phase này

- Sau Phase 5, Ceph đã có pool nhưng **Kubernetes chưa thể dùng**: PVC chỉ được cấp phát qua StorageClass.
- Snapshot là nền tảng cho backup nhất quán và migrate dữ liệu (Phase 10). Driver RBD đã bật sidecar `csi-snapshotter` (v8.6.0), nhưng cụm **chưa có** CRD `snapshot.storage.k8s.io` và snapshot-controller → sidecar không làm gì được.
- Ràng buộc: **không đổi StorageClass hiện có, không đổi default StorageClass** (`nfs-csi` vẫn là default).

## 2. WHAT — thay đổi

| Thành phần | Phạm vi | Ghi chú |
|-----------|---------|---------|
| 6 CRD `snapshot.storage.k8s.io` + `groupsnapshot.storage.k8s.io` | Cluster | external-snapshotter **v8.6.0**, khớp sidecar `csi-snapshotter` v8.6.0 |
| `snapshot-controller` (Deployment 2 replica, RBAC) | ns riêng `snapshot-controller` (kustomize đổi namespace + subjects RBAC của upstream `kube-system`) | Image `registry.k8s.io/sig-storage/snapshot-controller:v8.6.0` (manifest upstream ở tag v8.6.0 vẫn ghi v8.5.0 → ghim tag qua kustomize) |
| StorageClass `ceph-rbd` | Cluster | **Retain**, expansion, ext4, Immediate, không default |
| StorageClass `ceph-rbd-test` | Cluster | **Delete** — chỉ cho kiểm thử Phase 7 |
| VolumeSnapshotClass `ceph-rbd-snapclass` | Cluster | `deletionPolicy: Retain` |
| VolumeSnapshotClass `ceph-rbd-snapclass-test` | Cluster | `deletionPolicy: Delete` |
| AppProject `storage` | Argo CD | + đích `snapshot-controller`; + whitelist `StorageClass`, `VolumeSnapshotClass` |

### 2.1 Tham số StorageClass

Theo ví dụ chính thức Rook v1.21.4 (`deploy/examples/csi/rbd/storageclass.yaml`), khác ở:

| Tham số | Giá trị | Lý do |
|---------|---------|-------|
| `pool` | `ceph-rbd-pool` | Pool tạo ở Phase 5 |
| `imageFeatures` | `layering,fast-diff,object-map,deep-flatten,exclusive-lock` | krbd hỗ trợ đủ từ kernel 5.4; node chạy 6.8. `fast-diff`/`object-map` giúp `du`, snapshot diff, clone nhanh |
| `reclaimPolicy` | `Retain` (`ceph-rbd`) | Xoá PVC nhầm không xoá RBD image; dọn PV thủ công |
| `volumeBindingMode` | `Immediate` | RBD không có topology (mọi worker truy cập được Ceph) |
| `fstype` | `ext4` | Rook khuyến cáo không dùng xfs khi có khả năng mount trên node chạy OSD |
| Secret CSI | `rook-csi-rbd-provisioner`, `rook-csi-rbd-node` | Rook tự sinh trong `rook-ceph`; **không** có secret nào trong Git |

Tham số StorageClass là **bất biến**: muốn đổi phải xoá và tạo lại StorageClass (PV đã có không bị ảnh hưởng).

### 2.2 File

```text
phase9-gitops-platform/environments/dev-k8s/
├── storage-appproject.yaml                                   (sửa)
├── argocd/applications/storage/
│   ├── 00-snapshot-controller.yaml                           (mới, wave -10)
│   └── 40-rook-ceph-storageclasses.yaml                      (mới, wave 10)
└── manifests/
    ├── snapshot-controller/kustomization.yaml                (mới)
    └── rook-ceph/storageclasses/
        ├── ceph-rbd.yaml                                     (mới, 2 StorageClass)
        └── ceph-rbd-snapclass.yaml                           (mới, 2 VolumeSnapshotClass)
```

Mọi object Ceph-facing có `Delete=false,Prune=false`; hai Application sync thủ công, không prune, không finalizer.

## 3. HOW — các bước

### Bước 0 — Kiểm tra trước (read-only)

```bash
TOOLS="kubectl -n rook-ceph exec deploy/rook-ceph-tools --"
$TOOLS ceph health                                         # HEALTH_OK (muted AUTH_INSECURE_*)
kubectl -n rook-ceph get cephblockpool ceph-rbd-pool       # Ready
kubectl -n rook-ceph get secret rook-csi-rbd-provisioner rook-csi-rbd-node
kubectl -n rook-ceph get clientprofiles.csi.ceph.io        # cần có "rook-ceph" (= clusterID)
kubectl get crd | grep -c snapshot.storage.k8s.io          # 0
kubectl get sc                                             # chỉ nfs-csi (default)
```

### Bước 1 — AppProject

```bash
cd ~/cloud-native-platform && git pull
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/storage-appproject.yaml -n argocd
kubectl -n argocd get appproject storage -o jsonpath='{.spec.destinations}{"\n"}{.spec.clusterResourceWhitelist}{"\n"}'
```

### Bước 2 — Snapshot CRD + controller

```bash
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/argocd/applications/storage/00-snapshot-controller.yaml
# Sync storage-snapshot-controller trên Argo CD UI
kubectl -n argocd get app storage-snapshot-controller           # Synced / Healthy
kubectl get crd | grep snapshot.storage.k8s.io                  # 6 CRD
kubectl -n snapshot-controller get deploy snapshot-controller -o wide   # 2/2
kubectl -n snapshot-controller get pods -l app.kubernetes.io/name=snapshot-controller -o wide
kubectl -n snapshot-controller logs deploy/snapshot-controller --tail=30
kubectl -n rook-ceph logs deploy/rook-ceph.rbd.csi.ceph.com-ctrlplugin -c csi-snapshotter --tail=20
```

Repo-server Argo CD phải tải được kustomize remote base từ `github.com/kubernetes-csi/external-snapshotter` (cùng đường ra Internet đang dùng để đọc repo platform).

### Bước 3 — StorageClass + VolumeSnapshotClass

```bash
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/argocd/applications/storage/40-rook-ceph-storageclasses.yaml
# Sync storage-rook-ceph-storageclasses trên Argo CD UI
kubectl get sc                      # ceph-rbd (Retain), ceph-rbd-test (Delete); nfs-csi vẫn (default)
kubectl get volumesnapshotclass     # ceph-rbd-snapclass (Retain), ceph-rbd-snapclass-test (Delete)
```

### Bước 4 — Smoke test (namespace tạm, StorageClass test)

Kiểm thử đầy đủ (fio, expansion, failure) thuộc Phase 7. Ở đây chỉ xác nhận provision → mount → snapshot → restore → xoá.

```bash
kubectl create ns ceph-smoke
cat <<'EOF' | kubectl -n ceph-smoke apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: smoke }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ceph-rbd-test
  resources: { requests: { storage: 1Gi } }
---
apiVersion: v1
kind: Pod
metadata: { name: smoke }
spec:
  containers:
    - name: c
      image: busybox:1.36
      command: ["sh", "-c", "echo hello-ceph > /data/f && sync && sleep 3600"]
      volumeMounts: [{ name: d, mountPath: /data }]
  volumes: [{ name: d, persistentVolumeClaim: { claimName: smoke } }]
EOF
kubectl -n ceph-smoke wait pod/smoke --for=condition=Ready --timeout=180s
kubectl -n ceph-smoke get pvc smoke                     # Bound
kubectl -n ceph-smoke exec smoke -- df -h /data         # /dev/rbdX ext4 ~1G

cat <<'EOF' | kubectl -n ceph-smoke apply -f -
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: { name: smoke-snap }
spec:
  volumeSnapshotClassName: ceph-rbd-snapclass-test
  source: { persistentVolumeClaimName: smoke }
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: smoke-restore }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ceph-rbd-test
  dataSource: { name: smoke-snap, kind: VolumeSnapshot, apiGroup: snapshot.storage.k8s.io }
  resources: { requests: { storage: 1Gi } }
EOF
kubectl -n ceph-smoke get volumesnapshot smoke-snap     # READYTOUSE true
kubectl -n ceph-smoke get pvc smoke-restore             # Bound
$TOOLS rbd ls -l ceph-rbd-pool                          # image csi-vol-*, snapshot/clone
```

Dọn dẹp (chỉ object trong `ceph-smoke`, tất cả dùng lớp `*-test` → `Delete`):

```bash
kubectl delete ns ceph-smoke
kubectl get pv | grep ceph-rbd-test                     # không còn
$TOOLS rbd ls ceph-rbd-pool                             # rỗng (có thể vài giây trễ do trash purge)
```

## 4. Tiêu chí chấp nhận

1. `storage-snapshot-controller`, `storage-rook-ceph-storageclasses`: Synced/Healthy.
2. 6 CRD snapshot; `snapshot-controller` 2/2 trên worker, log không lỗi; sidecar `csi-snapshotter` không còn báo thiếu CRD.
3. `kubectl get sc`: `nfs-csi (default)` **không đổi**; `ceph-rbd` Retain, `ceph-rbd-test` Delete, không cái nào default.
4. 2 VolumeSnapshotClass đúng `deletionPolicy`.
5. Smoke test: PVC Bound, mount ext4 trên `/dev/rbd*`, snapshot `readyToUse`, restore Bound; dọn sạch PV và RBD image.
6. Ceph vẫn `HEALTH_OK`; không PV/PVC hiện có nào thay đổi; Argo CD các app khác vẫn Synced/Healthy.

## 5. Rollback

| Trường hợp | Cách |
|-----------|------|
| StorageClass sai tham số, **chưa có PVC thật** | `kubectl delete sc ceph-rbd ceph-rbd-test`, sửa manifest, sync lại |
| StorageClass sai, **đã có PVC** | Không xoá PV/PVC. Xoá + tạo lại StorageClass chỉ ảnh hưởng PVC mới |
| snapshot-controller lỗi | Scale về 0 hoặc xoá Deployment; CRD giữ nguyên (không ảnh hưởng gì khi không có VolumeSnapshot) |
| Gỡ hoàn toàn snapshot | Chỉ khi **không** còn VolumeSnapshot/VolumeSnapshotContent: xoá VolumeSnapshotClass → controller → CRD (thủ công, có phê duyệt) |

Không có bước rollback nào đụng tới `nfs-csi`, PV/PVC hiện có hoặc dữ liệu Ceph.

## 6. Rủi ro

| Rủi ro | Mức | Giảm thiểu |
|--------|-----|-----------|
| Đặt snapshot-controller ngoài `kube-system` (khác mặc định upstream) | Thấp | Đã chọn có chủ đích để AppProject `storage` không có quyền ghi vào `kube-system`; render xác nhận không còn tham chiếu `kube-system`. Nếu sau này cài tool khác cũng mang snapshot-controller (Velero, chart khác) → không cài trùng |
| Remote base GitHub không tải được từ repo-server | Thấp | Vendor manifest vào repo nếu cần |
| Người dùng chọn nhầm `ceph-rbd-test` cho dữ liệu thật → mất khi xoá PVC | Trung bình | Tên có hậu tố `-test`; ghi rõ trong hướng dẫn; Phase 10 có thể chặn bằng policy |
| PV `Retain` tích tụ sau khi xoá PVC | Thấp | Runbook dọn PV `Released` có phê duyệt (Phase 7/8) |
| Dung lượng nhỏ (~150 GiB khả dụng) | Trung bình | Không đặt default; alert dung lượng ở Phase 8 |
