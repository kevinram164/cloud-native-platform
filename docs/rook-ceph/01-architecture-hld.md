# Phase 1 — High-Level Design: Rook-Ceph trên cụm npd-k8s

| Mục | Giá trị |
|-----|---------|
| Trạng thái | Bản thiết kế, chờ phê duyệt. Chưa thay đổi hạ tầng |
| Đầu vào | [`00-current-state-assessment.md`](./00-current-state-assessment.md) và nhật ký quyết định (mục 14) |
| Tài liệu liên quan | [`02-architecture-lld.md`](./02-architecture-lld.md), [`03-resource-sizing.md`](./03-resource-sizing.md), [`diagrams/`](./diagrams/) |

## 1. Mục tiêu và phạm vi

### WHY — vì sao cần Ceph

Toàn bộ 21 PVC hiện nằm trên một NFS server duy nhất (`10.100.1.180`). NFS là **một điểm lỗi duy nhất**: server dừng thì mọi database, registry, Jenkins, Vault cùng dừng. NFS cũng không có snapshot theo PVC, không thực sự giới hạn dung lượng theo PVC, và hiệu năng `fsync` thường kém cho database.

Rook-Ceph mang lại mô hình tương tự OpenShift Data Foundation (ODF): dữ liệu được nhân 3 bản trên 3 storage node, cấp phát động qua CSI, hỗ trợ RWO (RBD), RWX (CephFS), mở rộng volume, snapshot và metrics chuẩn Prometheus.

### WHAT — phạm vi

| Trong phạm vi | Ngoài phạm vi |
|---------------|---------------|
| 3 storage VM chuyên dụng, mỗi VM 1 OSD | VMware vSAN, thay đổi datastore hiện có |
| Ceph RBD (RWO) và CephFS (RWX) | Ceph RGW (S3) — đã có MinIO; chỉ thêm khi có nhu cầu S3 cụ thể |
| StorageClass mới, VolumeSnapshotClass, snapshot-controller | Đổi default StorageClass, xoá `nfs-csi` |
| Monitoring tích hợp Prometheus/Grafana hiện có | Prometheus stack mới |
| GitOps qua Argo CD | Tự động migrate dữ liệu production |
| Kế hoạch migration có chọn lọc từ NFS | Physical HA (chỉ có một host ESXi) |

### Quyết định đầu vào (đã phê duyệt)

| Hạng mục | Giá trị |
|----------|---------|
| Storage VM | 3 VM, 4 vCPU, **8 GB RAM** (chấp nhận rủi ro, có tiêu chí bắt buộc nâng — xem sizing), OS disk 40 GB |
| Data disk | **150 GB** mỗi VM, thick provisioned, mỗi VM nằm trọn trên một datastore: datastore1 / datastore3 / datastore4 |
| Phần mềm | Rook **v1.21.4**, Ceph **v20.2.4 Tentacle**, ceph-csi-operator (subchart của Rook) |
| Dung lượng | Raw 450 GB → khả dụng ~150 GB → vận hành tối đa ~105 GB |
| Mạng Ceph | **Host network** (IP VM), cần firewall host cho port Ceph |
| CephFS | **Hoãn** — giai đoạn đầu chỉ RBD (RWO); thêm CephFS/MDS khi có workload RWX cụ thể |
| Tên node | `npd-storage01..03` |

## 2. Kiến trúc tổng thể

### 2.1 Trước (hiện tại)

```mermaid
flowchart TB
  subgraph ESXI["ESXi 8.0.2 — 10.100.1.11 (1 host, 1 NIC vật lý)"]
    direction TB
    subgraph K8S["Cụm kubeadm npd-k8s (K8s v1.34.12, Cilium 1.16 VXLAN)"]
      M["npd-master<br/>control-plane"]
      R["npd-route<br/>HAProxy ingress"]
      W1["npd-worker01"]
      W2["npd-worker02<br/>monitor"]
      W3["npd-worker03"]
      W4["npd-worker04"]
      W5["npd-worker05<br/>AI (taint)"]
    end
    NFS[("NFS 10.100.1.180<br/>/shares/registry<br/>255/390 GiB")]
    OTHER["Các VM khác"]
  end
  W1 & W2 & W3 & W4 & W5 -- "csi-driver-nfs<br/>StorageClass nfs-csi (default)<br/>21 PVC RWO" --> NFS
```

### 2.2 Sau (mục tiêu)

```mermaid
flowchart TB
  subgraph ESXI["ESXi 8.0.2 — 10.100.1.11 (1 host, 1 NIC vật lý) — KHÔNG có physical HA"]
    direction TB
    subgraph K8S["Cụm kubeadm npd-k8s"]
      subgraph APP["Node ứng dụng (không đổi)"]
        M["npd-master"]
        R["npd-route"]
        W["npd-worker01..05<br/>Rook operator, CSI controller<br/>CSI node plugin (RBD/CephFS)"]
      end
      subgraph STO["Storage node — taint dedicated=storage:NoSchedule"]
        S1["npd-storage01<br/>MON · MGR · OSD.0<br/>(datastore1)"]
        S2["npd-storage02<br/>MON · MGR · MDS · OSD.1<br/>(datastore3)"]
        S3["npd-storage03<br/>MON · MDS · OSD.2<br/>(datastore4)"]
      end
    end
    NFS[("NFS 10.100.1.180<br/>giữ nguyên, nfs-csi vẫn là default")]
  end
  W -- "RBD (RWO) / CephFS (RWX)<br/>msgr2 :3300, OSD :6800-7300" --> S1 & S2 & S3
  S1 <-- "replication size 3<br/>failureDomain host" --> S2
  S2 <--> S3
  S1 <--> S3
  W -- "workload chưa migrate" --> NFS
```

Bản draw.io (có thể chỉnh sửa): [`diagrams/rook-ceph-architecture.drawio`](./diagrams/rook-ceph-architecture.drawio) — trang **Before** và **After**.

### 2.3 Thành phần

| Thành phần | Số lượng | Vị trí | Vai trò |
|-----------|---------:|--------|---------|
| Rook operator | 1 | Worker ứng dụng | Điều phối CephCluster, pool, filesystem; không nằm trên data path |
| ceph-csi-operator | 1 | Worker ứng dụng | Quản lý driver CSI (subchart của chart `rook-ceph` v1.21.4) |
| Ceph MON | 3 | Mỗi storage node 1 | Giữ cluster map, quorum (cần ≥ 2/3) |
| Ceph MGR | 2 (active + standby) | 2 storage node khác nhau | Metrics Prometheus, dashboard, pg_autoscaler |
| Ceph OSD | 3 | Mỗi storage node 1, trên data disk 150 GB | Lưu dữ liệu BlueStore |
| Ceph MDS | 2 (1 active + 1 standby nguội) | 2 storage node | Metadata cho CephFS |
| RBD/CephFS CSI controller (provisioner) | 2 replica mỗi loại | Worker ứng dụng | Tạo/xoá/mở rộng/snapshot volume |
| RBD/CephFS CSI node plugin | DaemonSet | Mọi node có pod dùng Ceph volume | Map/mount volume vào pod |
| Ceph dashboard | Module của MGR | Chỉ nội bộ (port-forward) | Quan sát |
| Toolbox | 1 | Worker ứng dụng | CLI `ceph`, `rbd` cho vận hành |
| ceph-exporter, crash collector | Theo node chạy daemon Ceph | Storage node | Metrics hiệu năng, thu thập crash |
| snapshot-controller + CRD | 1–2 replica | Worker ứng dụng | Điều kiện cho VolumeSnapshot |

Không triển khai: RGW, NFS-Ganesha của Ceph, RBD mirroring, stretch cluster.

## 3. Nguyên tắc thiết kế

1. **Tách biệt storage và ứng dụng**: Ceph daemon chỉ chạy trên 3 storage node; ứng dụng không được lập lịch lên storage node (taint). Lý do: OSD/MON rất nhạy với thiếu RAM/CPU; ứng dụng ăn tài nguyên sẽ làm Ceph chậm hoặc mất quorum.
2. **Chọn đĩa tường minh**: `useAllNodes: false`, `useAllDevices: false`, mỗi node khai báo đúng một device theo `/dev/disk/by-id/...` đã xác minh. Lý do: tránh Rook tự dùng nhầm đĩa OS hoặc đĩa khác.
3. **Không bao giờ tự xoá dữ liệu**: không đặt `cleanupPolicy`, pool/filesystem giữ khi xoá CR, StorageClass `Retain`, Argo CD không prune tài nguyên storage, không tự động wipe đĩa.
4. **Song song với NFS**: `nfs-csi` giữ nguyên và vẫn là default; Ceph chỉ được dùng khi workload chủ động chọn `ceph-rbd`/`ceph-filesystem`.
5. **Dung lượng là ràng buộc cứng**: mọi đợt onboard/migration phải qua capacity gate (mục 7).
6. **Replication không phải backup**: backup phải nằm ngoài Ceph, lý tưởng là ngoài host ESXi.

## 4. Mức độ sẵn sàng — Ceph chịu được gì và không chịu được gì

| Sự cố | Ảnh hưởng | Giải thích |
|-------|-----------|-----------|
| 1 pod OSD/MON/MGR/MDS restart | Không gián đoạn I/O (có thể chậm vài giây) | Còn 2/3 bản sao, MON còn quorum 2/3, MGR/MDS chuyển standby |
| 1 storage VM dừng (reboot, treo) | I/O **tiếp tục** ở trạng thái degraded | Pool size 3, min_size 2: mỗi PG còn 2 bản sao nên vẫn ghi được. **Không có node thứ 4 để tái tạo bản sao thứ 3** → cluster ở HEALTH_WARN tới khi VM trở lại |
| 1 data disk/datastore hỏng (nếu datastore độc lập về vật lý) | Như trên, đến khi thay đĩa và Ceph backfill | |
| 2 storage VM dừng cùng lúc | **I/O dừng** (PG dưới min_size), MON mất quorum | Dữ liệu vẫn còn nếu đĩa không hỏng; hoạt động lại khi VM trở lại |
| Các datastore cùng nằm trên một RAID/controller và controller hỏng | **Có thể mất toàn bộ dữ liệu Ceph** | Ba "failure domain" của Ceph thực chất cùng một phần cứng — chưa xác minh được ánh xạ vật lý |
| Host ESXi hỏng, mất điện, NIC vật lý hỏng | **Toàn bộ cụm K8s và Ceph dừng** | Chỉ có một host. Không có physical HA |
| Xoá nhầm dữ liệu trong ứng dụng, ransomware, lỗi logic | Lỗi được **nhân bản ngay** sang 3 bản | Đây là lý do replication không thay thế backup |

Kết luận cho người vận hành: thiết kế này bảo vệ trước lỗi **một VM/OS/pod/đĩa ảo**, tăng tính sẵn sàng so với một NFS VM đơn lẻ, nhưng **không** bảo vệ trước lỗi host vật lý hay lỗi phần cứng lưu trữ dùng chung.

## 5. Chi phí của replication

- **Dung lượng**: mỗi GB dữ liệu tốn 3 GB raw → 450 GB raw chỉ còn ~150 GB khả dụng.
- **Disk I/O**: mỗi lần ghi ứng dụng sinh 3 lần ghi trên 3 datastore (cộng metadata BlueStore và WAL); các datastore này đang phục vụ VM khác → có thể làm tăng latency cho toàn host.
- **CPU/RAM**: OSD tiêu tốn CPU cho checksum, replication, recovery; trên 4 vCPU/8 GB, recovery sau sự cố sẽ cạnh tranh tài nguyên với chính các daemon Ceph.
- **Mạng**: replication giữa VM trên cùng vSwitch không đi ra NIC vật lý, nhưng tiêu tốn CPU host.

## 6. Mạng

Đề xuất **Ceph dùng host network** (`network.provider: host`) thay vì pod network (Cilium VXLAN). Lý do:

- Tránh overhead đóng gói VXLAN trên node chỉ có 4 vCPU.
- Data path Ceph không phụ thuộc Cilium 1.16 (đã EOL, agent trên master restart 91 lần).
- Địa chỉ MON là IP node cố định, client kernel (RBD/CephFS) trên mọi node kết nối trực tiếp.

Đánh đổi: các cổng Ceph (3300, 6800–7300, 9283, 7000) mở trên IP node trong LAN `10.100.1.0/24`; NetworkPolicy của Kubernetes không áp dụng cho pod host network → cần firewall host (nftables/ufw) chỉ cho phép IP các node trong cụm. **Cấu hình mạng không đổi được sau khi tạo cluster** → đây là quyết định cần xác nhận trước Phase 5. Chi tiết cổng và firewall ở LLD mục 4.

## 7. Dung lượng và quản trị dung lượng

| Chỉ số | Giá trị |
|--------|--------:|
| Raw | 450 GB (3 × 150 GB) |
| Khả dụng lý thuyết (÷3) | 150 GB |
| Ceph `nearfull` (85% raw) | ~127 GB dữ liệu |
| Ngưỡng vận hành tối đa (70%) | **~105 GB dữ liệu** |
| Dữ liệu NFS hiện tại | 255 GiB → **không chuyển toàn bộ** |

Chính sách:

- Cảnh báo 70% / 80% / 85% raw; 85% trùng `nearfull`, Ceph chặn backfill ở 90% và chặn ghi ở 95%.
- RBD là thin provisioning: tổng dung lượng PVC có thể vượt dung lượng thật. Giới hạn tổng `requests.storage` của StorageClass Ceph bằng `ResourceQuota` theo namespace khi onboard workload.
- Capacity gate trước mỗi đợt onboard/migration: dữ liệu thật hiện tại + dữ liệu sẽ thêm ≤ 70% raw sau khi nhân 3.
- Đường mở rộng: thêm data disk (OSD mới) cho mỗi storage node hoặc thêm storage node; xem `03-resource-sizing.md` mục 6.

## 8. Phân loại workload theo loại storage

| Workload | Đề xuất | Lý do |
|----------|---------|-------|
| PostgreSQL, MongoDB | `ceph-rbd` | Block device, `fsync` thấp hơn NFS; RWO đủ; dữ liệu nhỏ |
| Redis (persistence), RabbitMQ | `ceph-rbd` | RWO mỗi pod; dữ liệu nhỏ |
| Vault | `ceph-rbd` | Dữ liệu nhỏ, cần độ bền cao |
| Jenkins | `ceph-rbd` | Một controller, RWO; JENKINS_HOME nhiều file nhỏ — RBD + ext4 nhanh hơn CephFS |
| Harbor DB, Redis, jobservice | `ceph-rbd` | RWO |
| Harbor registry (30Gi), MinIO (200Gi) | **Ở lại NFS** (giai đoạn này) | Vượt capacity; registry nhiều replica cần RWX hoặc nên dùng backend S3 |
| Elasticsearch, Wazuh Indexer, OpenSearch | `ceph-rbd` khi đủ capacity; hiện **ở lại NFS / chưa onboard** | Index lớn, ghi nhiều; tự nhân bản ở tầng ứng dụng → replica 3 của Ceph làm dung lượng ×3 nữa |
| Vector database | `ceph-rbd` (khi đủ capacity) | Ứng dụng RWO, I/O ngẫu nhiên |
| Kafka (60Gi), Prometheus (20Gi), Ollama (20Gi) | Ở lại NFS (giai đoạn này) | Capacity; Kafka tự nhân bản ở tầng ứng dụng |
| File chia sẻ nhiều pod (RWX) | `ceph-filesystem` | Duy nhất cần RWX |

CephFS không phải lựa chọn mặc định: với workload RWO, RBD đơn giản hơn, ít thành phần hơn (không cần MDS) và nhanh hơn cho file nhỏ.

## 9. Bảo mật

- Namespace `rook-ceph` cần PodSecurity `privileged` (OSD/CSI cần quyền host). Chỉ namespace này.
- Tách **AppProject `storage`** riêng trong Argo CD, chỉ cho phép namespace `rook-ceph` và các cluster resource cần thiết; không trộn vào AppProject `platform`.
- Dashboard chỉ truy cập qua `kubectl port-forward`; không tạo Ingress, không thêm vào f5-lb, không expose Internet.
- Toolbox chứa admin keyring → chỉ cluster-admin được `exec`.
- Ceph secret (keyring, CSI secret) chỉ nằm trong `rook-ceph`; không đưa vào Git.
- Xác thực cephx luôn bật; msgr2 bắt buộc (mặc định Rook 1.21). Mã hoá đường truyền tắt mặc định (traffic nằm trong vSwitch nội bộ, tiết kiệm CPU) — có thể bật sau.
- Firewall host trên storage node (khi dùng host network).

## 10. Monitoring

Dùng kube-prometheus-stack hiện có (selector `{}` nên tự nhận ServiceMonitor/PrometheusRule từ mọi namespace):

- ServiceMonitor cho MGR (module prometheus) và ceph-exporter, do Rook tạo.
- PrometheusRule của Ceph (health, OSD down, quorum, PG, capacity) + rule bổ sung 70/80/85% và lỗi CSI provisioning.
- Dashboard Grafana qua ConfigMap (sidecar hiện có).
- Instana agent hiện không chạy trên node có taint → quyết định ở Phase 4.

## 11. Backup và khôi phục

| Lớp | Bảo vệ trước | Ghi chú |
|-----|-------------|---------|
| Replication size 3 | Lỗi 1 VM/OSD | Không phải backup |
| VolumeSnapshot (RBD/CephFS) | Lỗi logic ngắn hạn, rollback nhanh trước thay đổi | Nằm **trong** Ceph — mất Ceph là mất snapshot |
| Backup mức ứng dụng (pg_dump, Vault snapshot, Redis RDB, JENKINS_HOME) | Mất dữ liệu, hỏng Ceph | Đích **ngoài Ceph** |
| Backup Kubernetes + volume (Velero + Kopia hoặc tương đương) | Khôi phục namespace/PVC | Đích S3 ngoài Ceph |
| Backup cấu hình Ceph (CephCluster CR, secret MON/keyring, `dataDirHostPath`) | Khôi phục cluster Ceph khi mất CR/secret | Lưu an toàn ngoài Git (secret) |

Đích backup lý tưởng nằm **ngoài host ESXi**. Chưa xác định được NFS server/MinIO có nằm ngoài host hay không → giữ là thông tin cần xác nhận. Chi tiết ở `12-backup-and-restore.md` và `13-disaster-recovery.md` (các phase sau).

## 12. GitOps

- Group mới `storage` trong `environments/dev-k8s/argocd/applications/` với app-of-apps riêng, **không auto-sync** cho tới khi được phê duyệt.
- Thứ tự: snapshot CRD/controller → Rook operator (+ CRD, ceph-csi-operator) → CephCluster → pool/filesystem → StorageClass/SnapshotClass → monitoring → test. Không chỉ dựa vào sync wave: dùng custom health check Lua cho `CephCluster` (Ready + HEALTH_OK/WARN), `CephBlockPool`, `CephFilesystem`.
- `prune: false`, annotation `argocd.argoproj.io/sync-options: Delete=false,Prune=false` trên CephCluster/pool/filesystem.

## 13. Rủi ro còn lại và cách chấp nhận

| Rủi ro | Trạng thái |
|--------|-----------|
| Không physical HA, 1 NIC | Chấp nhận (giới hạn hạ tầng), ghi rõ trong tài liệu |
| Ánh xạ datastore → đĩa vật lý chưa rõ | **Mở** — cần `esxcli` trước Phase 5 |
| RAM 8 GB | Chấp nhận có điều kiện; tiêu chí bắt buộc nâng RAM trong `03-resource-sizing.md` |
| Dung lượng 105 GB vận hành | Chấp nhận; migration có chọn lọc |
| Cilium 1.16 EOL | Giảm thiểu bằng host network cho Ceph; nâng Cilium ở track riêng |
| Không có backup tự động | **Mở** — phải giải quyết trước khi đưa dữ liệu production lên Ceph |

## 14. Cần xác nhận

1. ~~Mạng Ceph~~ — đã chốt **host network**.
2. ~~Tên node~~ — đã chốt `npd-storage01..03`.
3. ~~CephFS~~ — đã chốt **hoãn**; các phần CephFS/MDS trong tài liệu là thiết kế cho giai đoạn sau.
4. Đích backup ngoài Ceph/ngoài host ESXi.
