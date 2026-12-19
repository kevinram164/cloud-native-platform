# Resource Sizing và Capacity Planning

| Mục | Giá trị |
|-----|---------|
| Trạng thái | Cập nhật ở Phase 4 (2026-12-19) theo phần cứng **thực tế**: 3 storage VM × 4 vCPU × **16 GB RAM** (Reserve all guest memory). Bản trước tính cho 8 GB đã thay thế |
| Ràng buộc | Data disk 3 × 150 GB, Ceph v20.2.4, Rook v1.21.4, host network |
| Lưu ý | CephFS đã hoãn → giai đoạn đầu **không có MDS**; số liệu MDS là dự phòng khi bật CephFS |

## 1. WHY — nguyên tắc đặt request/limit

Ceph daemon dùng RAM làm cache (BlueStore cache của OSD, RocksDB của MON). Khi một node gặp sự cố, các node còn lại phải **recovery/backfill**, lúc đó bộ nhớ OSD và MON tăng đúng lúc cluster yếu nhất. Limit quá thấp → OOM-kill OSD → thêm PG degraded → recovery kéo dài → vòng xoáy. Vì vậy:

1. Tổng **request** lọt vào allocatable của node (scheduler đảm bảo).
2. Ceph tự giới hạn cache **dưới** limit (`osd_memory_target`), để có khoảng đệm trước khi chạm limit.
3. Với 16 GB, tổng **limit** của mọi pod trên node vẫn nhỏ hơn allocatable → không overcommit RAM ở giai đoạn RBD-only.

Cách Ceph tính `osd_memory_target` trong Rook (mã nguồn Ceph `src/common/config.cc`): Rook truyền `POD_MEMORY_REQUEST`/`POD_MEMORY_LIMIT` vào pod OSD; Ceph đặt `osd_memory_target = min(request, limit × osd_memory_target_cgroup_limit_ratio)`, ratio mặc định 0.8. Giá trị thực kiểm tra ở Phase 5 bằng `ceph config show osd.0 osd_memory_target`.

## 2. Tài nguyên khả dụng trên một storage node (đo thực tế)

| Thành phần | Giá trị |
|-----------|--------:|
| RAM VM | 16 GB, **Reserve all guest memory (All locked)**, Limit Unlimited |
| `MemTotal` suy ra | ~15.6 GiB |
| `systemReserved` + `kubeReserved` | 256 MiB + 256 MiB (CPU 200m + 200m) |
| `evictionHard memory.available` | 200 MiB |
| **Allocatable** (`kubectl get node`) | **3600m CPU / 15647400Ki ≈ 14.9 GiB** |
| Đã request bởi 6 DaemonSet hệ thống | **180m CPU / 198 MiB** (limit 1 CPU / 1524 MiB) |
| Sử dụng thực của DaemonSet | ~0.4 GiB (cilium ≤ 229 MiB, envoy ≤ 30, kube-proxy ≤ 48, csi-nfs-node ≤ 40, node-exporter ≤ 25, fluent-bit ≤ 17) |

## 3. Request/limit theo thành phần

Không đặt **CPU limit** cho daemon Ceph (CFS throttling gây trễ heartbeat → OSD bị đánh dấu down giả). Chỉ đặt CPU request.

| Thành phần | Số lượng / node | CPU request | Mem request | Mem limit | Ghi chú |
|-----------|-----------------|------------:|------------:|----------:|---------|
| OSD | 1 | 1000m | **4 GiB** | **6 GiB** | `osd_memory_target` = min(4, 0.8 × 6 = 4.8) = **4 GiB** (= mặc định Ceph); đệm 2 GiB trước OOM cho recovery |
| MON | 1 | 500m | 1 GiB | 2 GiB | Mặc định chart Rook; Rook tối thiểu 1024 MB |
| MGR | 2 trên 2 node | 250m | 512 MiB | 1.5 GiB | Dashboard + prometheus module có thể tăng khi nhiều PG/pool; nâng limit từ 1 GiB mặc định |
| mgr-sidecar | theo MGR | 20m | 40 MiB | 100 MiB | |
| log-collector | 0 | — | — | — | **Tắt** (`logCollector.enabled: false`, LLD mục 5): daemon log ra stdout → fluent-bit |
| crash collector | 1 | 20m | 60 MiB | 60 MiB | |
| ceph-exporter | 1 | 20m | 50 MiB | 128 MiB | |
| OSD prepare job | 1 lần khi tạo OSD | 100m | 50 MiB | **không limit** | Rook khuyến nghị không limit (burst 1–2 GiB một lần) |
| MDS (khi bật CephFS) | 2 trên 2 node (1 active, 1 standby) | 250m | 1 GiB | 2 GiB | Rook suy ra `mds_cache_memory_limit` từ resource — xác minh khi bật |
| CSI node plugin Ceph | 0 | — | — | — | Không chạy trên storage node (`04-node-scheduling.md`) |
| Instana agent | 1 | 500m | 768 MiB | 768 MiB (CPU limit 1500m) | Đã quyết định cho chạy trên storage node (2026-12-19); thực đo ~550 MiB trên worker |

## 4. Ngân sách RAM theo node

Node "nặng nhất" = OSD + MON + MGR (2 trong 3 node có MGR).

| Kịch bản | Node có MGR | Node không MGR |
|----------|------------:|---------------:|
| Tổng **request** Ceph (4 + 1 + 0.5 + 0.04 + 0.06 + 0.05) | **≈ 5.65 GiB** | ≈ 5.1 GiB |
| + DaemonSet hệ thống 0.19 + Instana 0.75 | **≈ 6.6 GiB / 14.9 GiB (44%)** | ≈ 6.05 GiB |
| Tổng **limit** Ceph (6 + 2 + 1.5 + 0.1 + 0.06 + 0.125) + DaemonSet 1.5 + Instana 0.75 | **≈ 12.0 GiB < 14.9 GiB** → không overcommit | ≈ 10.4 GiB |
| Sử dụng **bình thường** ước tính (OSD ~4.2, MON ~0.6, MGR ~0.6, phụ trợ ~0.1, DaemonSet 0.4, Instana 0.55, OS/kubelet/containerd ~0.8) | **~7.3 GiB / 15.6 GiB (≈ 47%)** | ~6.7 GiB |
| **Recovery** ước tính (OSD ~5.0, MON ~1.5, MGR ~0.9, phụ trợ ~0.2, DaemonSet 0.4, Instana 0.6, OS ~0.8) | **~9.4 GiB (≈ 60%)** | ~8.5 GiB |
| Khi bật CephFS (+MDS 1 GiB request / 2 GiB limit) | request ≈ 7.6 GiB; limit ≈ 14.0 GiB (vẫn < allocatable) | |

Đánh giá: **đủ** cho RBD-only cả lúc bình thường lẫn recovery 1 node, còn đệm ~5.5 GiB. Không còn "tiêu chí bắt buộc nâng RAM" như bản 8 GB; thay bằng ngưỡng theo dõi:

| Tín hiệu | Hành động |
|----------|-----------|
| Bất kỳ daemon Ceph `OOMKilled` | Sự cố: điều tra, tăng limit OSD/MON, xem lại `osd_memory_target` |
| `node_memory_MemAvailable_bytes` storage node < 20% trong 15 phút | Cảnh báo: xem lại sizing trước khi onboard thêm |
| Kubelet evict pod trên storage node | Sự cố |
| Trước khi thêm OSD thứ 2/node, bật RGW, hoặc bật CephFS kèm onboard Wazuh/OpenSearch | Tính lại bảng này |

## 5. CPU

| Hạng mục | Giá trị |
|----------|--------:|
| Request Ceph trên node có MGR (1000 + 500 + 250 + 20 + 20 + 20) | **≈ 1.81 vCPU** |
| + DaemonSet 180m + Instana 500m | **≈ 2.49 / 3.6 vCPU allocatable (69%)** |
| Còn trống cho OSD prepare job (100m) / cleanup job khi thay đĩa | ~1.1 vCPU |
| Tải bình thường dự kiến | 0.3–0.8 vCPU |
| Recovery/benchmark | OSD có thể dùng 1.5–2 vCPU (không bị giới hạn vì không đặt CPU limit) |

Không dùng mặc định chart cho CPU: mặc định (OSD 1000m, MON 1000m, MGR 500m, mgr-sidecar 100m, crash 100m, …) cộng Instana 500m đưa node có MGR lên ~3.4/3.6 vCPU request, gần chạm trần và chặn OSD prepare job (mặc định 500m) khi thay đĩa.

Rủi ro chính nằm ở **host**: 12 vCPU storage thêm vào host 36 thread. Đo `%RDY` trong `esxtop` (> 5% mỗi vCPU là đáng lo) trước/sau Phase 5 và trong fio test Phase 7. Không đặt CPU limit/shares thấp cho storage VM.

## 6. Đĩa

### 6.1 OS disk 40 GB (root xfs 35.9G, swap đã tắt)

| Thành phần | Ước tính |
|-----------|---------:|
| Ubuntu + gói | ~4–5 GB |
| Image container (ceph v20.2.4 ~1.5 GB, cilium, kube-proxy, csi-nfs, node-exporter, fluent-bit, pause) | ~3–4 GB |
| `/var/lib/rook` (MON RocksDB, crash, log) | 0.5–2 GB bình thường; có thể **vài chục GB** nếu cluster unhealthy kéo dài |
| `/var/log`, journal | ~1–2 GB (đặt `SystemMaxUse=1G`) |
| Còn trống | ~24 GB |

Ceph cảnh báo khi đĩa chứa MON còn < 30% (`mon_data_avail_warn`) và dừng MON khi < 5%. Kubelet evict image khi `imagefs.available < 15%`. Cần alert dung lượng `/var/lib/rook` (Phase 8).

### 6.2 Data disk 150 GB

- Toàn bộ VMDK làm một OSD BlueStore (DB/WAL cùng đĩa — không có thiết bị nhanh riêng).
- Dung lượng khả dụng thực tế mỗi OSD ~147–149 GB.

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

- `ResourceQuota` cho mỗi namespace onboard: `ceph-rbd.storageclass.storage.k8s.io/requests.storage` (và `ceph-filesystem…` khi bật CephFS).
- Tổng request các quota ≤ 150% dung lượng khả dụng (~225 GiB) và theo dõi dung lượng **thật** bằng alert.

## 8. Tác động lên host ESXi

| Tài nguyên | Trước dự án | Thêm | Sau |
|-----------|------------:|-----:|----:|
| RAM đã dùng | 124.02 GB | **+48 GB** (3 × 16 GB, reservation 100%) | ~172 GB / 255.9 GB (**≈ 67%**) |
| CPU | 19.58 GHz (52%) | +tải Ceph (ước 1–3 GHz bình thường) | ~55–60%; recovery cao hơn |
| Datastore | 3 VM trên 3 datastore khác nhau (đã xác nhận); `npd-storage01` trên datastore3 | −190 GB mỗi datastore (40 OS + 150 data, thick; không có `.vswp` nhờ reservation 100%) | Cần ánh xạ VM → datastore thực tế để cập nhật % trống |

Host còn ~84 GB RAM trống sau khi thêm 3 VM. Memory reservation 100% nghĩa là HA admission/VM mới phải tính phần RAM này là đã khoá.

Một VM đang bật **Memory Hot Plug**: khuyến nghị tắt trước Phase 5 (cần power off VM — làm khi node chưa có daemon Ceph: `kubectl drain` → shutdown → bỏ tick → power on → `uncordon`). Lý do: hot-add RAM không cập nhật allocatable/`osd_memory_target` một cách có kiểm soát, và vNUMA bị tắt khi bật hot plug.

## 9. Đường mở rộng

| Cách | Dung lượng thêm (khả dụng) | Điều kiện |
|------|---------------------------:|-----------|
| Thêm 1 VMDK 150 GB mỗi storage node (OSD thứ 2) | +150 GB | Datastore đủ chỗ ≥ 20% trống; RAM: OSD thứ 2 cần thêm 4 GiB request → request node ≈ 10 GiB / 14.9 (vẫn vừa), limit vượt allocatable → hạ limit OSD về 5 GiB hoặc nâng VM lên 24 GB |
| Thêm storage node thứ 4 (1 × 150 GB) | +50 GB, và cluster có chỗ tái tạo bản sao thứ 3 khi mất 1 node | Cần datastore mới (chỉ còn datastore2, đã loại) |
| Tăng kích thước VMDK hiện có | Tuỳ | BlueStore expand trên OSD raw device phải kiểm chứng trên cluster test trước |
| Datastore/đĩa vật lý mới | Tuỳ | Phương án bền vững nhất |

## 10. Cần xác nhận

1. Bảng request/limit mục 3 (sẽ đưa vào values `rook-ceph-cluster` ở Phase 5).
2. Ánh xạ thực tế VM → datastore để cập nhật mục 8.
3. Danh sách ứng viên onboard ở mục 7.1 (chốt sau khi có `du` thật).
4. Tắt Memory Hot Plug trên VM đang bật trước Phase 5.
