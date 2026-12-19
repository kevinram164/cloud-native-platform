# Phase 1 — Resource Sizing và Capacity Planning

| Mục | Giá trị |
|-----|---------|
| Trạng thái | Bản thiết kế, chờ phê duyệt |
| Ràng buộc đã chốt | 3 storage VM × 4 vCPU × **8 GB RAM**, data disk 3 × 150 GB, Ceph v20.2.4 |
| Lưu ý | CephFS đã hoãn → giai đoạn đầu **không có MDS**; số liệu MDS bên dưới là phần dự phòng khi bật CephFS sau này (dư thêm ~0.5–1 GiB trên 2 node) |

## 1. WHY — vì sao phải tính kỹ với 8 GB

Ceph daemon dùng RAM làm cache (BlueStore cache của OSD, RocksDB của MON). Khi một node gặp sự cố, các node còn lại phải **recovery/backfill**, lúc đó bộ nhớ OSD và MON tăng đúng lúc cluster yếu nhất. Nếu limit quá thấp, kernel OOM-kill OSD → thêm PG degraded → recovery kéo dài hơn → vòng xoáy. Vì người vận hành đã chọn giữ 8 GB, tài liệu này đặt request/limit sao cho:

1. Tổng **request** luôn lọt vào allocatable của node (scheduler đảm bảo).
2. Ceph tự giới hạn cache **dưới** limit (osd/mon memory target), để có khoảng đệm trước khi chạm limit.
3. Có tiêu chí đo được để **bắt buộc** nâng RAM.

Cách Ceph tính `osd_memory_target` khi chạy trong Rook (theo mã nguồn Ceph `src/common/config.cc`): Rook truyền `POD_MEMORY_REQUEST` và `POD_MEMORY_LIMIT` vào pod OSD; Ceph đặt `osd_memory_target = min(request, limit × osd_memory_target_cgroup_limit_ratio)`, với ratio mặc định 0.8. Giá trị thực sẽ được kiểm tra ở Phase 5 bằng `ceph config show osd.0 osd_memory_target`.

## 2. Bộ nhớ khả dụng trên một storage node 8 GB

| Thành phần | Giá trị |
|-----------|--------:|
| RAM VM | 8 GB trong vSphere (= 8 GiB); `MemTotal` thực tế ~7.66 GiB (đo trên `npd-master`, cũng là VM 8 GB) |
| `systemReserved` | 256 MiB |
| `kubeReserved` | 256 MiB |
| `evictionHard memory.available` | 200 MiB |
| **Allocatable cho pod** | **~6.9 GiB** |

## 3. Request/limit theo thành phần

Không đặt **CPU limit** cho daemon Ceph (CFS throttling gây trễ heartbeat → OSD bị đánh dấu down giả). Chỉ đặt CPU request.

| Thành phần | Số lượng / node | CPU request | Mem request | Mem limit | Ghi chú |
|-----------|-----------------|------------:|------------:|----------:|---------|
| OSD | 1 trên mỗi node | 500m | **2 GiB** | **3 GiB** | `osd_memory_target` = min(2 GiB, 0.8 × 3 GiB) = **2 GiB**; đệm 1 GiB trước OOM. 2 GiB là mức tối thiểu Rook khuyến nghị |
| MON | 1 trên mỗi node | 250m | 1 GiB | 1.5 GiB | `mon_memory_target` = 1 GiB (cephConfig); Rook tối thiểu 1024 MB |
| MGR | 2 trên 2 node | 250m | 512 MiB | 1 GiB | Chỉ module pg_autoscaler, dashboard, prometheus |
| mgr-sidecar | theo MGR | 20m | 40 MiB | 100 MiB | Theo khuyến nghị Rook |
| MDS (nếu CephFS) | 2 trên 2 node (1 active, 1 standby nguội) | 250m | 512 MiB | 1 GiB | Rook tự suy ra `mds_cache_memory_limit` từ resource — xác minh giá trị thực ở Phase 5 |
| crash collector | 1 | 20m | 60 MiB | 60 MiB | Theo khuyến nghị Rook |
| ceph-exporter | 1 | 20m | 50 MiB | 128 MiB | Theo khuyến nghị Rook |
| OSD prepare job | 1 lần khi tạo OSD | 100m | 50 MiB | **không limit** | Rook khuyến nghị không limit (burst 1–2 GiB một lần) |
| DaemonSet hệ thống hiện có | 6 pod | — | ~0.4 GiB thực đo | — | Đo bằng `kubectl top`: cilium-agent ≤ 229 MiB, envoy ≤ 30, kube-proxy ≤ 48, csi-nfs-node ≤ 40, node-exporter ≤ 25, fluent-bit ≤ 17 |
| CSI node plugin Ceph | 0 | — | — | — | Không chạy trên storage node (LLD mục 3.2) |

## 4. Ngân sách RAM theo node

Node "nặng nhất" là node chạy đủ OSD + MON + MGR + MDS (với 3 node, 2 MGR và 2 MDS, ít nhất một node có cả hai).

| Kịch bản | Node nặng nhất | Node nhẹ nhất (OSD + MON) |
|----------|---------------:|--------------------------:|
| Tổng **request** (scheduler) | 2 + 1 + 0.5 + 0.04 + 0.5 + 0.06 + 0.05 ≈ **4.15 GiB** (60% allocatable) | ≈ 3.1 GiB |
| Sử dụng **bình thường** ước tính (OSD ~2.1, MON ~0.5, MGR ~0.5, MDS ~0.2, phụ trợ ~0.1, DaemonSet 0.4, OS/kubelet/containerd ~0.8) | **~4.6 GiB / 7.6 GiB (≈ 61%)** | ~3.9 GiB |
| **Recovery** ước tính (OSD ~2.6, MON ~1.0, MGR ~0.7, MDS ~0.5, còn lại như trên) | **~6.1 GiB (≈ 80%)** | ~4.9 GiB |
| Tổng **limit** (trần lý thuyết) | 3 + 1.5 + 1 + 0.1 + 1 + 0.06 + 0.13 ≈ 6.8 GiB + DaemonSet + OS ≈ 8 GiB | |

Đánh giá: **chạy được** ở trạng thái bình thường và recovery một node, nhưng không còn đệm nếu nhiều daemon cùng chạm limit. Nếu hoãn CephFS (không MDS), node nặng nhất giảm ~0.5–1 GiB.

### Tiêu chí bắt buộc nâng lên 12–16 GB

Nâng RAM (và tăng request/limit tương ứng) khi **bất kỳ** điều kiện nào xảy ra:

1. Bất kỳ daemon Ceph nào bị `OOMKilled`.
2. `node_memory_MemAvailable_bytes` của storage node < 15% trong 15 phút.
3. Kubelet evict pod trên storage node do memory pressure.
4. Trước khi onboard Wazuh Indexer, OpenSearch, vector DB hoặc thêm OSD thứ 2 trên mỗi node.
5. Trước khi bật RGW.

Nâng RAM VM trên ESXi cần tắt VM (trừ khi bật memory hot-add) → làm từng node một theo quy trình bảo trì (LLD mục 11).

## 5. CPU

| Hạng mục | Giá trị |
|----------|--------:|
| Request trên node nặng nhất | 500 + 250 + 250 + 20 + 250 + 20 + 20 ≈ **1.31 vCPU** / 4 vCPU (trừ reserved 0.4) |
| Tải bình thường dự kiến | 0.3–0.8 vCPU |
| Recovery/benchmark | OSD có thể dùng 1.5–2 vCPU |

Rủi ro chính nằm ở **host**: thêm 12 vCPU vào host 36 thread đang dùng 52% CPU, riêng VM K8s đã có 36 vCPU. Cần đo `%RDY` trong `esxtop` (ngưỡng tham khảo: > 5% mỗi vCPU là đáng lo) trước và sau khi thêm VM. Không đặt CPU limit/shares thấp cho storage VM.

## 6. Đĩa

### 6.1 OS disk 40 GB

| Thành phần | Ước tính |
|-----------|---------:|
| Ubuntu + gói | ~4–5 GB |
| Image container (ceph v20.2.4 ~1.5 GB, cilium, kube-proxy, csi-nfs, node-exporter, fluent-bit, pause) | ~3–4 GB |
| `/var/lib/rook` (MON RocksDB, crash, log) | 0.5–2 GB bình thường; có thể **vài chục GB** nếu cluster unhealthy kéo dài |
| `/var/log`, journal | ~1–2 GB (đặt `SystemMaxUse=1G`) |
| Còn trống | ~28 GB |

Ceph cảnh báo khi đĩa chứa MON còn < 30% (`mon_data_avail_warn`) và dừng MON khi < 5%. Kubelet evict image khi `imagefs.available < 15%`. 40 GB đủ cho vận hành bình thường; cần alert dung lượng `/var/lib/rook`.

### 6.2 Data disk 150 GB

- Toàn bộ VMDK làm một OSD BlueStore (DB/WAL cùng đĩa — không có thiết bị nhanh riêng).
- BlueStore giữ một phần cho metadata; dung lượng khả dụng thực tế mỗi OSD ~ 147–149 GB.

## 7. Capacity planning

| Chỉ số | GB |
|--------|---:|
| Raw (3 × 150) | 450 |
| Khả dụng lý thuyết (replica 3) | 150 |
| `nearfull` 85% | 127 |
| `backfillfull` 90% | 135 |
| `full` 95% (chặn ghi) | 142 |
| **Ngưỡng vận hành 70%** | **105** |

Cảnh báo: 70% (warning, lập kế hoạch mở rộng), 80% (critical, ngưng onboard), 85% (trùng nearfull, sự cố).

### 7.1 Ứng viên onboard vừa ngưỡng 105 GB

Dung lượng thật theo PVC chưa đo được (cần `du` trên NFS server); bảng dưới dùng dung lượng **cấp phát** làm trần trên.

| Workload | Cấp phát hiện tại | Ghi chú |
|----------|------------------:|---------|
| PostgreSQL (primary + read) | 2 GiB | DB banking, kong, keycloak… |
| Vault | 2 GiB | |
| Harbor DB + Redis + jobservice | 4 GiB | Registry 30 GiB ở lại NFS |
| RabbitMQ | 8 GiB | |
| Jenkins | 8 GiB | |
| Grafana + Alertmanager | 6 GiB | |
| Redis HA (3 × 20 GiB) | 60 GiB | Dữ liệu thật dự kiến nhỏ; có thể giảm kích thước PVC khi migrate |
| **Tổng cấp phát** | **90 GiB** | ≈ 86% ngưỡng 105 GB nếu PVC đầy — chấp nhận được vì dữ liệu thật thấp hơn nhiều, nhưng cần ResourceQuota |

Không onboard ở giai đoạn này: MinIO (200 GiB), Elasticsearch (50 GiB), Kafka (60 GiB), Harbor registry (30 GiB), Prometheus (20 GiB), Ollama (20 GiB), Wazuh/OpenSearch/MongoDB/Vector DB (chưa có).

### 7.2 Quản trị thin provisioning

- `ResourceQuota` cho mỗi namespace onboard: `ceph-rbd.storageclass.storage.k8s.io/requests.storage` và `ceph-filesystem.storageclass.storage.k8s.io/requests.storage`.
- Tổng request các quota ≤ 150% dung lượng khả dụng (~225 GiB) và theo dõi dung lượng **thật** bằng alert.

## 8. Tác động lên host ESXi

| Tài nguyên | Trước | Thêm | Sau |
|-----------|------:|-----:|----:|
| RAM đã dùng | 124.02 GB | +24 GB (reservation) | 148.02 GB / 255.9 GB (58%) |
| CPU | 19.58 GHz (52%) | +tải Ceph (ước 1–3 GHz bình thường) | ~55–60%; recovery cao hơn |
| datastore1 trống | 339.35 GB | −190 GB | 149.35 GB (24.2%) |
| datastore3 trống | 476.33 GB | −190 GB | 286.33 GB (38.4%) |
| datastore4 trống | 397.96 GB | −190 GB | 207.96 GB (21.8%) |
| datastore2 | không dùng | — | — |

Giả định: data disk thick provisioned, memory reservation 100% (không có `.vswp`). Cần đối chiếu **provisioned capacity** của mỗi datastore (thin disk của VM khác có thể phình).

## 9. Đường mở rộng

| Cách | Dung lượng thêm (khả dụng) | Điều kiện |
|------|---------------------------:|-----------|
| Thêm 1 VMDK 150 GB mỗi storage node (OSD thứ 2) | +150 GB | Datastore đủ chỗ ≥ 20% trống; RAM phải nâng (OSD thứ 2 cần thêm ≥ 3 GiB limit) |
| Thêm storage node thứ 4 (1 × 150 GB) | +50 GB, và cluster có chỗ tái tạo bản sao thứ 3 khi mất 1 node | Datastore thứ 4 — chỉ còn datastore2 (12.8% trống) → cần datastore mới |
| Tăng kích thước VMDK hiện có | Tuỳ | BlueStore expand trên OSD raw device phải kiểm chứng trên cluster test trước |
| Datastore/đĩa vật lý mới | Tuỳ | Phương án bền vững nhất |

## 10. Cần xác nhận

1. Chấp nhận tiêu chí bắt buộc nâng RAM ở mục 4.
2. Danh sách ứng viên onboard ở mục 7.1 (chốt sau khi có `du` thật).
3. Hoãn CephFS hay triển khai ngay.
