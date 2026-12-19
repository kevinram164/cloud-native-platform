# Phase 5 — Triển khai Rook-Ceph (operator, CSI drivers, CephCluster, pool)

| Mục | Giá trị |
|-----|---------|
| Trạng thái | **Đã soạn, đã render + dry-run; CHƯA cài**. Mỗi bước apply/sync cần phê duyệt riêng |
| Phiên bản | Rook v1.21.4, Ceph v20.2.4 (Tentacle), ceph-csi-operator v1.1.0, chart `ceph-csi-drivers` 1.1.1 |
| Cách triển khai | Argo CD multi-source (chart Helm chính thức + values trong repo), **sync thủ công**, không automated, không prune, không finalizer |
| Phụ thuộc | Phase 3 (node), Phase 4 (placement) |

## 1. WHY — vì sao làm theo cách này

- **Argo CD thay vì `helm install` tay**: cụm đang quản lý mọi platform component bằng Argo CD (mẫu multi-source `$values`). Dùng cùng cơ chế để Phase 9 chỉ cần thêm app-of-apps, không phải "nhận nuôi" Helm release.
- **Sync thủ công từng Application**: Ceph tạo OSD trên đĩa thật. Mỗi bước phải được quan sát xong (Healthy, HEALTH_OK) rồi mới sang bước sau; automated sync có thể chạy cả chuỗi khi bước trước chưa ổn.
- **Không prune, không finalizer**: xoá nhầm Application không được kéo theo CRD/CephCluster/pool (xoá CRD = xoá toàn bộ CR Ceph).
- **3 chart + 1 thư mục manifest**: tách vòng đời — operator/CRD nâng cấp độc lập với cluster; pool tách khỏi CephCluster.

## 2. WHAT — thành phần

| Thứ tự | Argo Application | Nguồn | Tạo ra |
|--------|------------------|-------|--------|
| 0 | AppProject `storage` | `environments/dev-k8s/storage-appproject.yaml` | Giới hạn đích `rook-ceph`, cluster-scoped chỉ Namespace/CRD/ClusterRole/ClusterRoleBinding |
| 1 | `storage-rook-ceph-operator` | chart `rook-ceph` v1.21.4 + `values/values-rook-ceph-operator.yaml` | Namespace `rook-ceph` (PSA privileged), 27 CRD, Rook operator, ceph-csi-operator |
| 2 | `storage-ceph-csi-drivers` | chart `ceph-csi-drivers` 1.1.1 + `values/values-ceph-csi-drivers.yaml` | `OperatorConfig`, `Driver` RBD (toleration `workload=ai`), RBAC |
| 3 | `storage-rook-ceph-cluster` | chart `rook-ceph-cluster` v1.21.4 + `values/values-rook-ceph-cluster.yaml` | CephCluster (3 MON, 2 MGR, 3 OSD by-id), toolbox, ServiceMonitor |
| 4 | `storage-rook-ceph-pools` | `manifests/rook-ceph/pools/` | CephBlockPool `ceph-rbd-pool` (size 3, min 2, failureDomain host) |

**Không** có trong Phase 5: StorageClass, VolumeSnapshotClass, snapshot-controller (Phase 6), PrometheusRule (Phase 8), CephFS (hoãn), RGW.

### 2.1 Kết quả kiểm chứng trước khi cài (2026-12-19)

| Kiểm tra | Kết quả |
|----------|---------|
| `helm template` 3 chart với values | OK. Kinds: operator (27 CRD, 24 ClusterRole, 8 ClusterRoleBinding, 2 Deployment, 1 NetworkPolicy cho ceph-csi-operator manager), drivers (`OperatorConfig`, 1 `Driver`, RBAC), cluster (`CephCluster`, toolbox) |
| StorageClass / annotation default | **Không có** trong output (đã ghi đè mặc định chart: `cephBlockPools: []`, `cephFileSystems: []`, `cephObjectStores: []`) |
| Image | `docker.io/rook/ceph:v1.21.4`, `quay.io/ceph/ceph:v20.2.4`, `quay.io/cephcsi/ceph-csi-operator:v1.1.0` — không `latest`. Image cephcsi/sidecar do operator chọn theo bản v1.1.0 (ghi lại thực tế sau cài) |
| CephCluster render | `useAllNodes/useAllDevices: false`, 3 device by-id, `placement.all` đúng, `cleanupPolicy.confirmation: ""`, `removeOSDsIfOutAndSafeToRemove: false`, `logCollector` tắt |
| Trùng tên tài nguyên cấp cụm | 0/63 CRD/ClusterRole/ClusterRoleBinding đã tồn tại; namespace `rook-ceph` chưa có |
| `kubectl apply --dry-run=server` AppProject + 4 Application | Hợp lệ, không tạo gì |
| YAML parse (values, pool, playbook, overlay Instana) | OK |

## 3. Cổng kiểm tra trước khi cài (Gate)

Tất cả phải đạt; ghi kết quả vào nhật ký quyết định.

| # | Kiểm tra | Lệnh | Đạt khi |
|---|----------|------|---------|
| G1 | Memory Hot Plug đã tắt trên cả 3 VM | vSphere UI | Không VM nào bật |
| G2 | Đĩa OSD vẫn sạch | `ansible-playbook playbooks/validate-storage.yml` (gọi `validate-disks.sh`, read-only) | `status=OK` cả 3 node |
| G3 | Port Ceph trống, nắm trạng thái firewall | `ansible-playbook playbooks/audit-firewall.yml --tags pre` | Assert pass; ghi lại ufw/nft/iptables |
| G4 | Storage node chỉ có DaemonSet | `kubectl get pods -A -o wide --field-selector spec.nodeName=npd-storage01` (×3) | 6 pod hệ thống (+ Instana nếu đã áp) |
| G5 | Cụm khoẻ | `kubectl get nodes`; Argo CD không app Degraded | 10 node Ready |
| G6 | File Phase 5 đã commit + push lên `main` | `git log origin/main -1` | Argo đọc được values (Argo lấy `$values` từ GitHub `main`) |
| G7 | Có cửa sổ bảo trì / người theo dõi | — | Đã thông báo |

## 4. HOW — các bước (mỗi bước: apply → sync thủ công → kiểm chứng)

`argocd app diff/sync` có thể thay bằng nút **App Diff / Sync** trên Argo CD UI.

### Bước 0 — AppProject

```bash
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/storage-appproject.yaml
kubectl -n argocd get appproject storage
```

### Bước 1 — Operator + CRD

```bash
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/argocd/applications/storage/10-rook-ceph-operator.yaml
argocd app diff storage-rook-ceph-operator          # review: only rook-ceph ns + CRDs/RBAC
argocd app sync storage-rook-ceph-operator
```

Kiểm chứng:

```bash
kubectl get ns rook-ceph --show-labels                       # pod-security enforce=privileged
kubectl get crd | grep -cE 'ceph.rook.io|csi.ceph.io'        # Rook + ceph-csi CRDs present
kubectl -n rook-ceph get deploy -o wide                      # rook-ceph-operator, ceph-csi-controller-manager 1/1
kubectl -n rook-ceph get pods -o wide                        # NOT on npd-storage0X
kubectl -n rook-ceph logs deploy/rook-ceph-operator --tail=50
```

### Bước 2 — CSI drivers

```bash
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/argocd/applications/storage/15-ceph-csi-drivers.yaml
argocd app sync storage-ceph-csi-drivers
```

Kiểm chứng:

```bash
kubectl -n rook-ceph get operatorconfigs.csi.ceph.com,drivers.csi.ceph.com
kubectl -n rook-ceph get drivers.csi.ceph.com rook-ceph.rbd.csi.ceph.com -o jsonpath='{.spec.nodePlugin.tolerations}'
```

Node plugin/controller có thể chưa lên đầy đủ cho tới khi CephCluster tạo `CephConnection` ở bước 3 — kiểm chứng DaemonSet ở bước 3.

### Bước 3 — CephCluster (tạo OSD trên đĩa thật)

Trước khi sync: chạy lại G2 nếu đã qua > 24 giờ.

```bash
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/argocd/applications/storage/20-rook-ceph-cluster.yaml
argocd app diff storage-rook-ceph-cluster           # verify storage.nodes = 3 by-id paths only
argocd app sync storage-rook-ceph-cluster
kubectl -n rook-ceph get cephcluster rook-ceph -w   # phase Progressing -> Ready (10-20 min)
```

Quan sát theo thứ tự: MON a/b/c → MGR a/b → `rook-ceph-osd-prepare-npd-storage0X` (Job) → OSD 0/1/2.

Kiểm chứng:

```bash
TOOLS="kubectl -n rook-ceph exec deploy/rook-ceph-tools --"
$TOOLS ceph status                 # HEALTH_OK (or WARN only for transient pg autoscale), 3 mons quorum, 3 osds up/in
$TOOLS ceph osd tree               # 3 hosts, 1 osd each
$TOOLS ceph osd metadata 0 | grep -E '"devices"|bluestore_bdev_dev_node|hostname'
$TOOLS ceph mon dump               # v2 addresses 10.100.1.131-133:3300
$TOOLS ceph config show osd.0 osd_memory_target      # expect 4294967296
kubectl -n rook-ceph get pods -o wide                # mon/mgr/osd/crash/exporter on storage nodes only
kubectl -n rook-ceph get ds                          # rbd nodeplugin DESIRED = 5 (worker01..05)
kubectl -n rook-ceph get pods -o wide | grep nodeplugin
ansible-playbook playbooks/audit-firewall.yml --tags post   # MON 3300 reachable from worker01
```

Nếu `osd-prepare` không tạo OSD: đọc log Job, **không** wipe đĩa — dừng và báo cáo.

### Bước 4 — Pool

Chỉ khi bước 3 HEALTH_OK, 3 OSD up/in.

```bash
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/argocd/applications/storage/30-rook-ceph-pools.yaml
argocd app sync storage-rook-ceph-pools
kubectl -n rook-ceph get cephblockpool ceph-rbd-pool        # phase Ready
$TOOLS ceph osd pool ls detail | grep -E 'ceph-rbd-pool|\.mgr'   # size 3 min_size 2
$TOOLS ceph osd pool autoscale-status
```

### Bước 5 — Dashboard (không expose)

```bash
kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n rook-ceph port-forward svc/rook-ceph-mgr-dashboard 8443:8443
# https://localhost:8443  user: admin — change password after first login; never put it in Git
```

### Bước 6 — Instana trên storage node (thay đổi riêng, phê duyệt riêng)

Theo `04-node-scheduling.md` mục 7. Có thể làm trước bước 0 hoặc sau bước 4.

## 5. Tiêu chí chấp nhận Phase 5

1. `ceph status`: HEALTH_OK, 3 MON quorum, 1 MGR active + 1 standby, 3 OSD up/in, mọi PG `active+clean`.
2. Mọi pod Ceph daemon chỉ trên `npd-storage01..03`; operator/CSI controller/toolbox trên worker01–04.
3. RBD node plugin Running trên đúng worker01–05.
4. OSD dùng đúng 3 đĩa by-id đã khai báo; OS disk không bị đụng.
5. `osd_memory_target` = 4 GiB; không pod Ceph nào `OOMKilled`/restart lặp.
6. Không StorageClass mới; `nfs-csi` vẫn là default; không PV/PVC hiện có thay đổi.
7. ServiceMonitor `rook-ceph-mgr`/`rook-ceph-exporter` được Prometheus scrape (target UP).
8. Dashboard chỉ truy cập qua port-forward.
9. Ứng dụng hiện có không bị ảnh hưởng (Argo CD các app khác vẫn Synced/Healthy).

## 6. Rollback

| Thời điểm | Cách | Ghi chú |
|-----------|------|---------|
| Sau bước 0–2 (chưa có CephCluster) | Xoá Application (không cascade), rồi `helm`-less cleanup: xoá namespace `rook-ceph` và CRD Rook/ceph-csi bằng tay | Chưa có dữ liệu; an toàn |
| Sau bước 3–4, **chưa có PVC ứng dụng** | Dừng ở trạng thái hiện tại và điều tra. Gỡ cluster theo runbook teardown chính thức của Rook (`ceph-teardown.md`) — có phê duyệt riêng | Teardown cần xoá `/var/lib/rook` và làm sạch đĩa OSD = **thao tác phá huỷ**, không tự động, không nằm trong Phase 5 |
| Bất kỳ lúc nào | **Không** đặt `cleanupPolicy.confirmation`, không xoá CRD, không `wipefs`/`sgdisk`/`dd` | |

Rollback không ảnh hưởng ứng dụng vì chưa có workload nào dùng Ceph (StorageClass tạo ở Phase 6).

## 7. Rủi ro

| Rủi ro | Mức | Giảm thiểu |
|--------|-----|-----------|
| OSD prepare nhận nhầm đĩa | Thấp | Chỉ khai báo by-id; `useAllDevices: false`; G2 ngay trước bước 3 |
| Chart mặc định tạo default StorageClass | Đã loại | Ghi đè `cephBlockPools: []`; đã kiểm chứng bằng render |
| CSI node plugin không lên worker05 | Thấp | Toleration ở `Driver` (đã render); kiểm chứng bước 3 |
| Firewall host chặn 3300/6800–7300 | Thấp (chưa thấy firewall bật — xác nhận ở G3) | `audit-firewall.yml` pre/post |
| Image pull chậm (ceph ~1.5 GB) trên 3 node | Trung bình | Kiên nhẫn; có thể pre-pull; không đổi tag |
| Một ESXi host / datastore chung phần cứng | Đã chấp nhận | Không tuyên bố physical HA |
| Argo CD xoá CRD nếu Application bị xoá kèm cascade | Thấp | Không finalizer; chỉ xoá bằng `argocd app delete --cascade=false` |
