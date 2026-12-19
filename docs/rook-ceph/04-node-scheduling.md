# Phase 4 — Node Labels, Taints và Lập lịch dành riêng cho Storage Node

| Mục | Giá trị |
|-----|---------|
| Trạng thái | **Đã phê duyệt** (2026-12-19). Label/taint đã áp từ Phase 3; Phase 4 **không thay đổi cụm** |
| Phạm vi | Ai được chạy trên storage node, ai không, và cấu hình nào đảm bảo điều đó cho Rook v1.21.4 / ceph-csi-operator v1.1.x |
| Phụ thuộc | Phase 3 (3 node `npd-storage01..03` đã join, Ready) |
| Đầu ra cho Phase 5 | Đoạn values placement/toleration cho 3 chart: `rook-ceph`, `ceph-csi-drivers`, `rook-ceph-cluster` |

## 1. WHY — vì sao cần storage node "dành riêng"

1. **Bảo vệ Ceph khỏi noisy neighbor.** OSD/MON nhạy với thiếu RAM và CPU steal: nếu pod ứng dụng chiếm RAM, kernel OOM-kill OSD → PG degraded → recovery → tải tăng thêm. Chỉ có 3 OSD nên mất 1 OSD là mất 1/3 cluster.
2. **Bảo vệ ứng dụng khỏi Ceph.** Recovery/backfill dùng nhiều CPU, mạng và I/O; để ứng dụng ở node khác giúp ứng dụng không bị ảnh hưởng.
3. **Vận hành rõ ràng.** Drain/bảo trì storage node chỉ ảnh hưởng Ceph (có PDB của Rook kiểm soát), không kéo theo ứng dụng.

Cơ chế Kubernetes dùng:

- **Taint** `dedicated=storage:NoSchedule` → đẩy **mọi** pod không có toleration ra khỏi storage node (chặn mặc định).
- **Label** `storage=ceph` + **nodeAffinity required** → kéo daemon Ceph **vào đúng** storage node. Toleration chỉ *cho phép* chạy trên node có taint; nó không *bắt buộc* pod tới đó. Vì vậy cần cả hai.

## 2. WHAT — trạng thái label/taint (đo thực tế 2026-12-19)

| Node | Label `storage` | Taint |
|------|-----------------|-------|
| `npd-storage01..03` | `ceph` (+ `node-role.kubernetes.io/storage=true`, `workload=storage`) | `dedicated=storage:NoSchedule` |
| `npd-master` | — | `node-role.kubernetes.io/control-plane:NoSchedule` |
| `npd-route` | — | `ingress=only:NoSchedule` |
| `npd-worker01..04` | — | không |
| `npd-worker05` | — | `workload=ai:NoSchedule` |

Taint của các node hiện có **không đổi** (đúng ràng buộc). Taint storage được đặt ngay lúc `kubeadm join` (Phase 3), nên không pod ứng dụng nào kịp lên node.

## 3. Kiểm tra toleration của DaemonSet hệ thống (trước khi có Ceph)

Đo bằng `kubectl get ds -A` và `kubectl get pods -A --field-selector spec.nodeName=npd-storage01`:

| DaemonSet | Namespace | Toleration | Trên storage node | Nhận xét |
|-----------|-----------|------------|-------------------|----------|
| `cilium` | kube-system | `operator: Exists` | Running | Bắt buộc — CNI |
| `cilium-envoy` | kube-system | `operator: Exists` | Running | |
| `kube-proxy` | kube-system | `operator: Exists` | Running | |
| `csi-nfs-node` | kube-system | `operator: Exists` | Running | Không cần trên storage node nhưng vô hại (60m CPU / 60Mi request); không sửa — ngoài phạm vi |
| `kube-prometheus-stack-prometheus-node-exporter` | monitoring | `operator: Exists` | Running | Cần cho giám sát RAM/disk storage node |
| `fluent-bit` | observability | `operator: Exists` | Running | Thu log Ceph daemon (stdout) |
| `instana-agent` | instana-agent | không | **Không** (4/4 trên worker01–04) | Đã chốt cho chạy trên storage node (mục 7), chưa áp dụng |
| `haproxy-ingress-kubernetes-ingress` | haproxy-ingress | `Equal` (ingress) + nodeSelector `ingress=yes` | Không | Đúng thiết kế |

Kết quả: 6 DaemonSet hệ thống chạy trên cả 3 storage node, 0 pod ứng dụng. Tổng request hiện tại trên mỗi storage node: **180m CPU / 198Mi RAM** (limit 1 CPU / 1524Mi).

## 4. Ma trận đặt pod Rook-Ceph

| Thành phần | Loại | Chạy ở | Cơ chế | Cấu hình tại |
|-----------|------|--------|--------|--------------|
| Rook operator | Deployment | worker01–04 | Không toleration → taint tự loại storage/master/route/worker05 | chart `rook-ceph`: `tolerations: []`, `nodeSelector: {}` (giữ mặc định) |
| ceph-csi-operator controller-manager | Deployment | worker01–04 | Như trên | subchart `ceph-csi-operator` (giữ mặc định) |
| MON ×3, MGR ×2, OSD ×3, OSD prepare job, crash collector, ceph-exporter, cleanup job | Deployment/Job | **storage01–03** | nodeAffinity required `storage In [ceph]` + toleration `dedicated=storage:NoSchedule` | `cephClusterSpec.placement.all` |
| MDS (khi bật CephFS) | Deployment | storage node | `placement` riêng trong `CephFilesystem.metadataServer` — **`placement.all` của CephCluster không áp cho MDS** | `cephFileSystems[].spec.metadataServer.placement` |
| Toolbox | Deployment | worker01–04 | Không toleration | `toolbox.tolerations: []` |
| CSI controller plugin RBD (provisioner, attacher, resizer, snapshotter) | Deployment ×2 | worker01–04 | Không toleration | chart `ceph-csi-drivers` |
| **CSI node plugin RBD** | DaemonSet | **worker01–05** | Toleration `workload=ai:NoSchedule` + nodeAffinity `storage NotIn [ceph]` | chart `ceph-csi-drivers`, **khai báo ở `drivers.rbd.nodePlugin`** (mục 5.2) |
| snapshot-controller (Phase 6) | Deployment | worker01–04 | Không toleration | manifest external-snapshotter |

### 4.1 Vì sao CSI node plugin chỉ chạy trên worker01–05

CSI node plugin phải có mặt trên **mọi node có pod mount Ceph volume**; thiếu plugin → pod kẹt `ContainerCreating` với lỗi `driver name rook-ceph.rbd.csi.ceph.com not found in the list of registered CSI drivers`.

| Node | Có pod dùng PVC? | Plugin? | Lý do |
|------|------------------|---------|-------|
| worker01–04 | Có | Có | Không taint |
| worker05 | Có (`ollama` có PVC, tolerate `workload=ai`) | **Có** | Cần toleration `workload=ai` |
| master | Không | Không | Control plane không chạy ứng dụng |
| route | Không (chỉ haproxy) | Không | |
| storage01–03 | Không (bị taint) | Không | Tiết kiệm RAM; nodeAffinity loại hẳn để phòng khi taint bị gỡ nhầm |

**Chọn toleration cụ thể thay vì `operator: Exists`** (thay đổi so với LLD bản đầu): `Exists` sẽ đưa plugin privileged lên cả master và route — không cần thiết và tăng bề mặt tấn công trên control plane. Đổi lại, **khi thêm node ứng dụng có taint mới**, phải bổ sung toleration vào `drivers.rbd.nodePlugin.tolerations` trước khi cho pod dùng Ceph PVC lên node đó. Điều này được đưa vào checklist onboard node.

### 4.2 Anti-affinity và phân bố trên storage node

- MON: `count: 3`, `allowMultiplePerNode: false`. Với host network, Rook tự thêm anti-affinity **required** theo hostname → mỗi node đúng 1 MON.
- MGR: `count: 2`, `allowMultiplePerNode: false` → 2 node khác nhau.
- OSD: 1 OSD/node do khai báo device tường minh theo node (`useAllNodes: false`, `useAllDevices: false`).
- Crash collector, ceph-exporter: Rook tạo 1 pod trên mỗi node có daemon Ceph, ghim theo hostname; toleration lấy từ `placement.all`.
- PDB: `disruptionManagement.managePodBudgets: true` — chỉ cho drain 1 host một lúc.

## 5. HOW — cấu hình (bản nháp cho Phase 5, **chưa apply**)

### 5.1 Ba chart Helm (phát hiện ở Phase 4)

Kiểm tra `helm pull rook-release/rook-ceph --version v1.21.4` và tài liệu Rook v1.21.4 (`Documentation/Helm-Charts/csi-drivers-chart.md`):

| Thứ tự | Chart | Phiên bản | Tạo ra |
|--------|-------|-----------|--------|
| 1 | `rook-release/rook-ceph` | v1.21.4 | CRD Rook, Rook operator, subchart `ceph-csi-operator` 1.1.0 (CRD `csi.ceph.io` + controller-manager) |
| 2 | `ceph-csi-operator/ceph-csi-drivers` | 1.1.1 | CR `OperatorConfig` + `Driver` (RBD), RBAC/ServiceAccount cho plugin |
| 3 | `rook-release/rook-ceph-cluster` | v1.21.4 | CephCluster, CephBlockPool, toolbox, ServiceMonitor |

Từ v1.21, toleration/affinity của CSI **không còn** nằm trong `rook-ceph-operator-config` (`CSI_PLUGIN_TOLERATIONS`… đã bỏ) mà nằm trong CR `OperatorConfig`/`Driver` của ceph-csi-operator. Thiếu chart thứ 2 thì CSI không provision/mount được. LLD mục 7.1 và 10 đã cập nhật theo.

Chọn `ceph-csi-drivers` **1.1.1** (bản Rook tài liệu dùng, sửa lỗi thụt dòng `volumes`/`configMapName` của 1.1.0); CRD do subchart 1.1.0 cài — tương thích cùng minor, xác minh bằng `helm template` + `kubectl apply --dry-run=server` ở Phase 5.

Render thử với values bên dưới (`helm template`): chỉ tạo `OperatorConfig`, 1 `Driver` (RBD), ServiceAccount/RBAC — **không tạo StorageClass hay VolumeSnapshotClass** (danh sách mặc định rỗng). StorageClass do Phase 6 quản lý riêng.

### 5.2 `ceph-csi-drivers` — CSI placement

Rủi ro đã kiểm chứng từ mã nguồn ceph-csi-operator v1.1.0 (`mergeDriverSpecs`: `if dest.Tolerations == nil { dest.Tolerations = src.Tolerations }`): template chart luôn render `tolerations: []` trong `Driver`; mảng rỗng **không phải nil** nên **ghi đè** toleration mặc định của `OperatorConfig`. Vì vậy toleration phải khai báo **trực tiếp ở `drivers.rbd`**, không chỉ ở `operatorConfig.driverSpecDefaults`. Tương tự với `controllerPlugin.replicas` (chart mặc định 1 ở cấp driver — phát hiện khi triển khai bước 2 Phase 5).

```yaml
# values-ceph-csi-drivers.yaml (draft — layered on Rook's recommended values for v1.21.4)
operatorConfig:
  namespace: rook-ceph
  driverSpecDefaults:
    imageSet:
      name: rook-csi-operator-image-set-configmap
    nodePlugin:
      priorityClassName: system-node-critical
    controllerPlugin:
      priorityClassName: system-cluster-critical
      replicas: 2

drivers:
  rbd:
    enabled: true
    name: rook-ceph.rbd.csi.ceph.com
    snapshotPolicy: volumeSnapshot
    nodePlugin:
      # Must be set on the Driver: an empty list here overrides OperatorConfig defaults.
      tolerations:
        - key: workload
          operator: Equal
          value: ai
          effect: NoSchedule
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: storage
                    operator: NotIn
                    values: ["ceph"]
    controllerPlugin:
      tolerations: []
  cephfs:
    enabled: false   # CephFS deferred
  nfs:
    enabled: false
  nvmeof:
    enabled: false
```

`snapshotPolicy: volumeSnapshot` cần CRD `snapshot.storage.k8s.io` + snapshot-controller (mục 8).

### 5.3 `rook-ceph-cluster` — placement daemon Ceph

```yaml
# values-rook-ceph-cluster.yaml (placement excerpt only — full file in Phase 5)
cephClusterSpec:
  placement:
    all:
      nodeAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          nodeSelectorTerms:
            - matchExpressions:
                - key: storage
                  operator: In
                  values: ["ceph"]
      tolerations:
        - key: dedicated
          operator: Equal
          value: storage
          effect: NoSchedule
  mon:
    count: 3
    allowMultiplePerNode: false
  mgr:
    count: 2
    allowMultiplePerNode: false
  priorityClassNames:
    mon: system-node-critical
    osd: system-node-critical
    mgr: system-cluster-critical

toolbox:
  enabled: true
  tolerations: []
  affinity: {}
```

Dùng `operator: Equal` + `value: storage` thay vì `Exists` để daemon Ceph chỉ chấp nhận đúng taint storage, không vô tình lên node có taint khác cùng key.

### 5.4 `rook-ceph` — operator

Giữ mặc định `tolerations: []`, `nodeSelector: {}`. Operator không cần chạy trên storage node; nó điều khiển daemon qua API server.

## 6. Kiểm chứng (read-only)

Ngay bây giờ (Phase 4):

```bash
kubectl get nodes -L storage,workload,node-role.kubernetes.io/storage
kubectl get nodes -o custom-columns='NAME:.metadata.name,TAINTS:.spec.taints[*].key,VAL:.spec.taints[*].value,EFF:.spec.taints[*].effect'
# Only DaemonSet pods may run on storage nodes
kubectl get pods -A -o wide --field-selector spec.nodeName=npd-storage01
kubectl get ds -A   # DESIRED/READY unchanged vs Phase 3 (10 nodes for cilium, kube-proxy, ...)
```

Sau Phase 5:

```bash
# Every Ceph daemon on a storage node
kubectl -n rook-ceph get pods -o wide -l 'app in (rook-ceph-mon,rook-ceph-mgr,rook-ceph-osd,rook-ceph-crashcollector,rook-ceph-exporter)'
# Operator / CSI controller / toolbox NOT on storage nodes
kubectl -n rook-ceph get pods -o wide | grep -E 'operator|ctrlplugin|tools'
# RBD node plugin on exactly worker01..05
kubectl -n rook-ceph get ds -o wide
kubectl -n rook-ceph get pods -o wide | grep nodeplugin
# Effective tolerations on the Driver (must not be empty)
kubectl -n rook-ceph get drivers.csi.ceph.io rook-ceph.rbd.csi.ceph.com -o jsonpath='{.spec.nodePlugin.tolerations}'
```

## 7. Quyết định: `instana-agent` chạy trên storage node (chốt 2026-12-19)

Người vận hành chọn **phương án B**: thêm toleration `dedicated=storage:NoSchedule` cho Instana host agent để có host view/APM đầy đủ trên storage node.

| Hạng mục | Giá trị |
|----------|---------|
| Quản lý bởi | Helm release `instana-agent` (chart `instana-agent` 2.2.25, mô hình operator: CR `InstanaAgent` → DaemonSet) |
| Thay đổi | Overlay `phase9-gitops-platform/instana/values-agent-tolerations-dev-k8s.yaml` (`agent.pod.tolerations`), `helm upgrade --reuse-values` |
| Chi phí mỗi storage node | Request 500m CPU / 768 MiB, limit 1500m / 768 MiB (đã cộng vào `03-resource-sizing.md`) |
| Tác động | Template DaemonSet đổi → **4 pod agent hiện có rolling restart** (`maxUnavailable: 1`), mất số liệu Instana vài phút mỗi node; ứng dụng không bị ảnh hưởng. Thêm 3 pod mới trên storage node |
| Phạm vi | Chỉ taint storage. `npd-worker05` (`workload=ai`) vẫn không có agent — ngoài phạm vi |
| Thời điểm | Trước Phase 5 (node còn trống, dễ quan sát) hoặc sau khi Ceph HEALTH_OK — cần phê duyệt riêng |
| Rollback | `helm rollback instana-agent <revision trước> -n instana-agent` (revision hiện tại: 5) |

Lệnh (chưa chạy):

```bash
helm -n instana-agent history instana-agent          # note current revision
helm upgrade instana-agent instana/instana-agent --version 2.2.25 -n instana-agent \
  --reuse-values -f phase9-gitops-platform/instana/values-agent-tolerations-dev-k8s.yaml
kubectl -n instana-agent rollout status ds/instana-agent --timeout=10m
kubectl -n instana-agent get pods -o wide | grep -E 'storage0[1-3]'   # expect 3 Running
```

Kiểm chứng render: `helm template` chart 2.2.25 với overlay sinh đúng `spec.agent.pod.tolerations` trong CR `InstanaAgent`.

## 8. Phát hiện ảnh hưởng Phase 6

Cụm **chưa có** CRD `volumesnapshots.snapshot.storage.k8s.io` và **chưa có** snapshot-controller (`kubectl get crd | grep snapshot` rỗng). `csi-nfs-controller` có sidecar `csi-snapshotter` nhưng không hoạt động vì thiếu CRD. Phase 6 phải cài CRD + snapshot-controller (external-snapshotter, tag cố định) trước VolumeSnapshotClass. Việc cài CRD là thay đổi cấp cụm; nó không đổi StorageClass hay PV hiện có, nhưng sidecar snapshotter của NFS sẽ bắt đầu watch CRD — không có `VolumeSnapshotClass` cho NFS nên không tạo snapshot nào.

## 9. Tác động, rollback, tiêu chí chấp nhận

**Tác động Phase 4:** không có thay đổi trên cụm (chỉ tài liệu, đo read-only).

**Rollback label/taint storage node** (chỉ khi huỷ dự án Ceph và **chưa có** daemon Ceph; nếu có Ceph thì gỡ taint sẽ cho ứng dụng tràn lên node OSD):

```bash
for n in npd-storage01 npd-storage02 npd-storage03; do
  kubectl taint nodes "$n" dedicated=storage:NoSchedule-
  kubectl label nodes "$n" storage- workload- node-role.kubernetes.io/storage-
done
```

Không bao giờ chạy lệnh trên với node khác ngoài `npd-storage0X`.

**Tiêu chí chấp nhận Phase 4:**

1. 3 storage node có đủ 3 label và đúng 1 taint `dedicated=storage:NoSchedule`; node hiện có không đổi taint. ✅ (đo 2026-12-19)
2. Chỉ pod DaemonSet hệ thống trên storage node; 0 pod ứng dụng. ✅
3. Cilium, kube-proxy, node-exporter, fluent-bit, csi-nfs-node Running trên storage node. ✅
4. Ma trận đặt pod (mục 4) và values nháp (mục 5) được phê duyệt. ✅ (2026-12-19)
5. Quyết định instana-agent được chốt. ✅ phương án B (2026-12-19)

## 10. Rủi ro

| Rủi ro | Mức | Giảm thiểu |
|--------|-----|-----------|
| Toleration CSI ở `OperatorConfig` bị `Driver` ghi đè → plugin không lên worker05 → pod ollama/AI không mount được Ceph PVC | Cao nếu bỏ sót | Khai báo ở `drivers.rbd.nodePlugin`; kiểm chứng mục 6 |
| Thêm node ứng dụng có taint mới mà quên toleration CSI | Trung bình | Checklist onboard node; alert pod `ContainerCreating` > 5 phút |
| Ai đó gỡ taint storage → ứng dụng lên node OSD | Trung bình | Chỉ cluster-admin; quản lý label/taint trong runbook; alert pod không thuộc `rook-ceph`/DaemonSet trên node `storage=ceph` (Phase 8) |
| `placement.all` không áp cho MDS | Thấp (CephFS hoãn) | Ghi rõ placement riêng khi bật CephFS |
| Phiên bản chart `ceph-csi-drivers` (1.1.1) lệch subchart operator (1.1.0) | Thấp | `helm template` + `kubectl apply --dry-run=server` ở Phase 5; ghim version |
